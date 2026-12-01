//! Background service: keeps the index current without searches waiting on
//! anything (port of `service.rs`).
//!
//!   1. The index is searchable at once (a mapped snapshot, or empty on the
//!      very first run) and a rescan is always requested on start: a saved
//!      index is a photo, and nobody watched while Lumen was off. The photo
//!      is opened and checked on the service's thread (`loadSnapshot`), not
//!      the caller's; searches wait for it.
//!   2. Watches are armed in batches, releasing the lock between batches.
//!   3. Waiting for events happens on the inotify fd *without* the lock.
//!   4. Rescans build outside the lock on half the cores; only the swap is
//!      locked (microseconds), and the old index is freed after unlocking.

const std = @import("std");
const paths = @import("paths.zig");
const Io = std.Io;
const assert = std.debug.assert;
const store_mod = @import("store.zig");
const Store = store_mod.Store;
const scan = @import("scan.zig");
const engine = @import("search.zig");
const Pool = @import("Pool.zig");
const Watcher = @import("Watcher.zig");
const Live = @import("Live.zig");
const ContentService = @import("ContentService.zig");
const sys = @import("os");

const Service = @This();

const log = std.log.scoped(.files);

/// Watches per batch: ~2.3 us each, so a search waits ~4.6 ms at worst.
const arm_batch_watches = 2_000;
/// Pause between arming batches: without it the thread re-takes the lock at
/// once and a reader can starve for the whole arming (149 ms measured).
const arm_yield_us = 300;
/// Cap on distinct modified file paths queued between content refreshes.
const modified_paths_max = 64;
/// A rescan asked for soon after the last one waits, twice as long as the
/// previous wait, from 1 s up to a minute. Under heavy churn every rescan
/// overflowed the queue while it ran and asked for the next one at once: a
/// loop rewriting the index file.
const backoff_min_ns = 1 * std.time.ns_per_s;
const backoff_max_ns = 60 * std.time.ns_per_s;

gpa: std.mem.Allocator,
io: Io,
live: Live,
lock: Io.RwLock = .init,
stop: std.atomic.Value(bool) = .init(false),
/// An eventfd written by `shutdown`: the thread waits on inotify and this,
/// with no timeout (it used to wake every 100 ms to look at `stop`). Null
/// when none could be made: the thread then waits at most 100 ms at a time
/// on inotify, to look at `stop`.
wake_fd: ?i32 = null,
mountinfo_fd: ?i32 = null,
thread: ?std.Thread = null,
/// Set once the thread has put the saved index in place (`loadSnapshot`),
/// or found none: searches wait for it, so the first one still finds the
/// photo.
snapshot_loaded: Io.Event = .unset,
search_pool: *Pool,
scan_pool: *Pool,
/// Lent to the content index (`ContentService.Pools`), never used here.
/// It had the two above: its verification and extraction hold a pool for
/// seconds (an extractor may run 15 s), and the UI's name search, or the
/// event thread holding the lock it waits on, queued behind them (950 ms
/// measured).
content_search_pool: *Pool,
content_build_pool: *Pool,
config: scan.Config,
/// What `config.not_opened` points at: mount points under the root that
/// can hang a call, read again before every full scan (`refreshSlowMounts`).
/// Service thread only, like the scans.
slow_mounts: [][]u8 = &.{},
roots: [1][]const u8,
cache_path: [:0]u8,
/// Names created, removed or moved outside hidden files and directories,
/// and anything uncertain (a queue overflow, a rescan): the content service
/// lists files again only when this moved. Idle, a home sees name changes
/// all the time, but in .cache and .config (120 in 90 s, none elsewhere).
name_changes: std.atomic.Value(u64) = .init(0),
/// Bounded paths of files whose contents were modified in-place (`CLOSE_WRITE`),
/// drained by `ContentService` to notice files whose size crossed indexability bounds.
modified_paths: std.ArrayList([]u8) = .empty,
modified_overflow: bool = false,
/// For `lumen --stats`, read from other threads.
rescans: std.atomic.Value(u32) = .init(0),
rescan_ns_last: std.atomic.Value(u64) = .init(0),
/// The service thread's own: when the last rescan ended, and how long the
/// last one asked for soon after it waited (see `backoff_min_ns`).
last_rescan_end_ns: ?u64 = null,
backoff_ns: u64 = 0,
/// Exponential backoff for retrying permission-denied folders (`retry_dirs`).
retry_backoff_ns: u64 = 0,
next_retry_ns: u64 = 0,
last_rescan_failed: bool = false,

pub const StartError = std.mem.Allocator.Error || std.Thread.SpawnError ||
    Watcher.CreateError;

/// Starts on `root`, mapping `cache_path` if it exists. Thread-safe once
/// started: searches and `status` may come from any thread.
pub fn start(
    gpa: std.mem.Allocator,
    io: Io,
    root: []const u8,
    cache_path: []const u8,
) StartError!*Service {
    const service = try gpa.create(Service);
    errdefer gpa.destroy(service);
    try service.init(gpa, io, root, cache_path);
    errdefer service.deinit();
    service.thread = try std.Thread.spawn(.{}, run, .{service});
    // A thread without a name works the same; only `top` shows it.
    service.thread.?.setName(io, "lm-files") catch {};
    return service;
}

/// Fills `service` in place, with no thread yet. In place because the
/// fields point at each other: `config` at `roots`, and `live` at `config`. On
/// error nothing is left to free.
fn init(
    service: *Service,
    gpa: std.mem.Allocator,
    io: Io,
    root: []const u8,
    cache_path: []const u8,
) StartError!void {
    const root_copy = try gpa.dupe(u8, root);
    errdefer gpa.free(root_copy);
    const cache = try gpa.dupeSentinel(u8, cache_path, 0);
    errdefer gpa.free(cache);
    const pools: Pools = try .create(gpa, io);
    errdefer pools.destroy();

    service.* = .{
        .gpa = gpa,
        .io = io,
        // Set right below: Live keeps a pointer to `config`, and reads it
        // while it starts, so `config` must be in its place first.
        .live = undefined,
        .search_pool = pools.search,
        .scan_pool = pools.scan,
        .content_search_pool = pools.content_search,
        .content_build_pool = pools.content_build,
        .roots = .{root_copy},
        .config = .{ .roots = &service.roots },
        .cache_path = cache,
    };
    service.refreshSlowMounts(false);
    errdefer sys.freeList(gpa, service.slow_mounts);
    // Empty until the thread maps the saved one (`loadSnapshot`).
    var empty: store_mod.Builder = .empty;
    var base = try empty.finish(gpa);
    service.live = Live.initUnarmed(gpa, base, &service.config, service.scan_pool) catch |err| {
        base.deinit(gpa);
        return err;
    };
    // A saved index is a photo: nobody watched while Lumen was off.
    service.live.pending_resync = true;

    const linux = std.os.linux;
    const event_fd = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    // Without one, `pause` looks at `stop` every 100 ms instead.
    if (linux.errno(event_fd) == .SUCCESS) service.wake_fd = @intCast(event_fd);
    const mountinfo_res = linux.open("/proc/self/mountinfo", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(mountinfo_res) == .SUCCESS) service.mountinfo_fd = @intCast(mountinfo_res);
}

/// The pools the content index runs on, lent for the service's lifetime.
pub fn contentPools(service: *const Service) ContentService.Pools {
    return .{ .search = service.content_search_pool, .build = service.content_build_pool };
}

/// Frees what `init` made. The thread must have stopped (or never started).
fn deinit(service: *Service) void {
    if (service.mountinfo_fd) |mountinfo_fd| sys.close(mountinfo_fd);
    if (service.wake_fd) |wake_fd| sys.close(wake_fd);
    service.live.deinit();
    const pools: Pools = .{
        .search = service.search_pool,
        .scan = service.scan_pool,
        .content_search = service.content_search_pool,
        .content_build = service.content_build_pool,
    };
    pools.destroy();
    for (service.modified_paths.items) |path| service.gpa.free(path);
    service.modified_paths.deinit(service.gpa);
    sys.freeList(service.gpa, service.slow_mounts);
    service.gpa.free(service.roots[0]);
    service.gpa.free(service.cache_path);
}

fn mountListContainsAll(haystack: []const []const u8, needles: []const []const u8) bool {
    for (needles) |needle| {
        var found = false;
        for (haystack) |item| {
            if (std.mem.eql(u8, needle, item)) {
                found = true;
                break;
            }
        }
        if (!found) return false;
    }
    return true;
}

fn mountListsEqual(left: []const []const u8, right: []const []const u8) bool {
    return left.len == right.len and
        mountListContainsAll(left, right) and
        mountListContainsAll(right, left);
}

/// Reads the slow mounts under the root again (mounted or unmounted since)
/// into `config.not_opened`, and when `sync_live` is true also updates
/// `live.slow_mounts` under lock so hot-mounted slow filesystems never stall
/// statx on the UI thread.
fn refreshSlowMounts(service: *Service, sync_live: bool) void {
    const mounts = sys.slowMounts(service.gpa, service.roots[0]) catch return;
    if (!sync_live) {
        sys.freeList(service.gpa, service.slow_mounts);
        service.slow_mounts = mounts;
        service.config.not_opened = mounts;
        return;
    }
    if (mountListsEqual(service.slow_mounts, mounts)) {
        sys.freeList(service.gpa, mounts);
        return;
    }
    // The root itself left out: no recency under the mounts below it only.
    const live_mounts = Live.slowMountsBelow(service.gpa, &service.roots, mounts) catch {
        sys.freeList(service.gpa, mounts);
        return;
    };
    var old_service_mounts: [][]u8 = &.{};
    var old_live_mounts: [][]u8 = &.{};
    {
        service.lock.lockUncancelable(service.io);
        defer service.lock.unlock(service.io);
        old_service_mounts = service.slow_mounts;
        service.slow_mounts = mounts;
        service.config.not_opened = mounts;
        old_live_mounts = service.live.slow_mounts;
        service.live.slow_mounts = live_mounts;
        service.live.pending_resync = true;
    }
    sys.freeList(service.gpa, old_service_mounts);
    sys.freeList(service.gpa, old_live_mounts);
}

/// The four pools a service owns. Two are its own; the content ones it only
/// lends (see `content_search_pool`).
const Pools = struct {
    search: *Pool,
    scan: *Pool,
    content_search: *Pool,
    content_build: *Pool,

    const CreateError = Pool.CreateError;

    fn create(gpa: std.mem.Allocator, io: Io) CreateError!Pools {
        const search_pool = try Pool.create(gpa, io, Pool.allCores());
        errdefer search_pool.destroy();
        const scan_pool = try Pool.create(gpa, io, Pool.halfCores());
        errdefer scan_pool.destroy();
        const content_search_pool = try Pool.create(gpa, io, Pool.allCores());
        errdefer content_search_pool.destroy();
        const content_build_pool = try Pool.create(gpa, io, Pool.halfCores());
        search_pool.nameThreads("lm-search");
        scan_pool.nameThreads("lm-scan");
        content_search_pool.nameThreads("lm-csearch");
        content_build_pool.nameThreads("lm-cbuild");
        return .{
            .search = search_pool,
            .scan = scan_pool,
            .content_search = content_search_pool,
            .content_build = content_build_pool,
        };
    }

    fn destroy(pools: Pools) void {
        pools.search.destroy();
        pools.scan.destroy();
        pools.content_search.destroy();
        pools.content_build.destroy();
    }
};

/// Stops the thread, saves what was learned if needed, frees everything.
/// The flush is what makes today's files still be there tomorrow.
pub fn shutdown(service: *Service) void {
    service.stop.store(true, .release);
    if (service.wake_fd) |wake_fd| {
        // An eventfd takes exactly one u64, the amount to add.
        const one: u64 = 1;
        const written = std.os.linux.write(wake_fd, std.mem.asBytes(&one), @sizeOf(u64));
        // Unwoken, the thread waits on inotify until the next event.
        const errno = std.os.linux.errno(written);
        if (errno != .SUCCESS) log.warn("waking the file index thread: {t}", .{errno});
    }
    if (service.thread) |thread| thread.join();
    if (service.live.dirty or service.live.pending_resync) service.saveOnShutdown();
    service.deinit();
    service.gpa.destroy(service);
}

/// Whether `path` is on a mount that can hang a stat (`sys.slowMounts`,
/// under the indexed root): the UI thread must not read or stat it.
pub fn onSlowMount(service: *Service, path: []const u8) bool {
    service.lock.lockSharedUncancelable(service.io);
    defer service.lock.unlockShared(service.io);
    const root = std.mem.trimEnd(u8, service.roots[0], "/");
    for (service.live.slow_mounts) |mount| {
        // A root that is such a mount itself (a home on NFS) is still
        // previewed: only what is mounted below it is not.
        if (std.mem.eql(u8, std.mem.trimEnd(u8, mount, "/"), root)) continue;
        if (sys.isAtOrBelow(path, mount)) return true;
    }
    return false;
}

/// Top `limit` files for `query`; paths live in `arena`.
pub fn search(
    service: *Service,
    arena: std.mem.Allocator,
    query: []const u8,
    limit: usize,
    out: *std.ArrayList(Live.Hit),
) std.mem.Allocator.Error!void {
    service.snapshot_loaded.waitUncancelable(service.io);
    // Exclusive, not shared: a search mutates the engines' refinement cache.
    // Only the UI thread searches, so readers never queue behind each other.
    service.lock.lockUncancelable(service.io);
    defer service.lock.unlock(service.io);
    try service.live.search(arena, service.search_pool, query, .{ .limit = limit }, out);
}

pub const Status = struct {
    entries: usize,
    watches: usize,
    unwatched: u32 = 0,
    armed: bool,
    rescanning: bool,
    index_bytes: usize = 0,
    rescans: u32 = 0,
    rescan_ns_last: u64 = 0,
};

pub fn status(service: *Service) Status {
    service.lock.lockSharedUncancelable(service.io);
    defer service.lock.unlockShared(service.io);
    return .{
        .entries = service.live.entriesLive(),
        .watches = service.live.watcher.count(),
        .unwatched = service.live.unwatched(),
        .armed = service.live.fullyArmed(),
        .rescanning = service.live.pending_resync,
        .index_bytes = service.live.indexBytes(),
        .rescans = service.rescans.load(.monotonic),
        .rescan_ns_last = service.rescan_ns_last.load(.monotonic),
    };
}

/// What `shutdown` saves: a fresh scan, written to the cache. Nothing
/// watches it and nothing adopts it: the service is torn down right after.
fn saveOnShutdown(service: *Service) void {
    const gpa = service.gpa;
    // As `rescan` does: the list read on start would let this scan walk
    // an sshfs or NFS mounted since, and hang the exit on a dead server.
    // The thread has stopped: nothing else reads the list.
    service.refreshSlowMounts(false);
    var base = Live.scanSaved(
        gpa,
        service.scan_pool,
        &service.config,
        null,
        service.cache_path,
    ) catch |err| {
        log.warn("saving the file index: {t}", .{err});
        return;
    };
    base.deinit(gpa);
}

fn prepareCompaction(service: *Service) !Live.Replaced {
    const pool = service.scan_pool;
    return Live.prepareCompaction(service.gpa, pool, &service.config, service.cache_path);
}

fn freeReplaced(gpa: std.mem.Allocator, old: Live.Replaced) void {
    old.deinit(gpa);
}

/// `name_changes`, or null while it cannot be trusted: watches not all
/// armed yet, directories left unwatched (the inotify limit), or rescan pending.
pub fn nameChanges(service: *Service) ?u64 {
    service.lock.lockSharedUncancelable(service.io);
    defer service.lock.unlockShared(service.io);
    if (!service.live.fullyArmed() or service.live.unwatched() > 0 or service.live.pending_resync) {
        return null;
    }
    return service.name_changes.load(.acquire);
}

pub const Modified = struct {
    paths: [][]u8,
    overflow: bool,
};

/// Returns modified non-hidden file paths accumulated since the last call
/// (strings allocated in `arena`) and clears the queue. Thread-safe.
pub fn takeModified(service: *Service, arena: std.mem.Allocator) std.mem.Allocator.Error!Modified {
    service.lock.lockUncancelable(service.io);
    defer service.lock.unlock(service.io);
    const overflow = service.modified_overflow;
    const items = service.modified_paths.items;
    var out = try arena.alloc([]u8, items.len);
    var count: usize = 0;
    // Out of memory, the queue is left as it was: nothing is freed or
    // cleared before every path is copied.
    for (items) |p| {
        out[count] = try arena.dupe(u8, p);
        count += 1;
    }
    for (items) |p| service.gpa.free(p);
    service.modified_paths.clearRetainingCapacity();
    service.modified_overflow = false;
    return .{ .paths = out[0..count], .overflow = overflow };
}

fn recordModifiedLocked(service: *Service, parent: u32, name: []const u8) void {
    if (service.modified_overflow) return;
    var dir_buf: paths.Buffer = undefined;
    const directory = service.live.pathOf(.fromRaw(parent), &dir_buf) orelse {
        service.modified_overflow = true;
        return;
    };
    const sep = paths.separatorAfter(directory);
    var full_buf: paths.Buffer = undefined;
    const full = std.mem.print(&full_buf, "{s}{s}{s}", .{ directory, sep, name }) catch {
        service.modified_overflow = true;
        return;
    };
    for (service.modified_paths.items) |existing| {
        if (std.mem.eql(u8, existing, full)) return;
    }
    if (service.modified_paths.items.len >= modified_paths_max) {
        service.modified_overflow = true;
        return;
    }
    const copy = service.gpa.dupe(u8, full) catch {
        service.modified_overflow = true;
        return;
    };
    service.modified_paths.append(service.gpa, copy) catch {
        service.gpa.free(copy);
        service.modified_overflow = true;
    };
}

fn isIgnoreFile(name: []const u8) bool {
    return std.mem.eql(u8, name, ".ignore") or
        std.mem.eql(u8, name, ".gitignore") or
        std.mem.eql(u8, name, ".rgignore");
}

/// Whether a change may concern the content index (see `name_changes`).
/// Under the lock, before the change is applied (its parent id resolves).
fn concernsContent(service: *Service, change: Watcher.Change) bool {
    var path_buffer: paths.Buffer = undefined;
    const parent: u32, const name: []const u8 = switch (change) {
        .created => |created| .{ created.parent, created.name },
        .modified => |modified| .{ modified.parent, modified.name },
        .removed => |removed| .{ removed.parent, removed.name },
        // A watched folder deleted or moved away: by its own path, so a
        // `trash1234` of Firefox's cache leaving does not list every file.
        .dir_gone => |raw_id| {
            const directory = service.live.pathOf(.fromRaw(raw_id), &path_buffer) orelse
                return true;
            return !service.underHidden(directory);
        },
        .overflow => return true,
    };
    if (name.len > 0 and name[0] == '.' and !isIgnoreFile(name)) return false;
    const directory = service.live.pathOf(.fromRaw(parent), &path_buffer) orelse return true;
    return !service.underHidden(directory);
}

/// Whether a component of `path` below the root starts with a dot.
fn underHidden(service: *const Service, path: []const u8) bool {
    const root = service.roots[0];
    const in_root = std.mem.startsWith(u8, path, root);
    const relative = if (in_root) path[root.len..] else path;
    var parts = std.mem.tokenizeScalar(u8, relative, '/');
    while (parts.next()) |part| {
        if (part[0] == '.') return true;
    }
    return false;
}

/// How long a rescan asked for `since_ns` after the last one ended waits,
/// `previous_ns` being the previous wait: nothing after a quiet minute,
/// else twice that.
fn backoffFor(previous_ns: u64, since_ns: u64) u64 {
    if (since_ns >= backoff_max_ns) return 0;
    return std.math.clamp(previous_ns *| 2, backoff_min_ns, backoff_max_ns);
}

/// Sleeps `duration_ns`, or less if `shutdown` is called: false then.
fn pause(service: *Service, duration_ns: u64) bool {
    const deadline_ns = sys.monotonicNs() +| duration_ns;
    while (!service.stop.load(.acquire)) {
        const left_ns = deadline_ns -| sys.monotonicNs();
        if (left_ns == 0) return true;
        // `shutdown` writes the eventfd and nothing reads it: once written
        // it stays readable. Without one, a look at `stop` every 100 ms.
        const slice_ms: i32 = @intCast(@min(left_ns / std.time.ns_per_ms + 1, 100));
        if (service.wake_fd) |wake_fd| {
            _ = sys.waitReadable(wake_fd, slice_ms);
        } else {
            sys.sleepUs(@as(u64, @intCast(slice_ms)) * std.time.us_per_ms);
        }
    }
    return false;
}

fn rescan(service: *Service) void {
    if (service.last_rescan_end_ns) |end_ns| {
        const since_ns = sys.monotonicNs() -| end_ns;
        service.backoff_ns = backoffFor(service.backoff_ns, since_ns);
        if (service.backoff_ns > since_ns) {
            // Stopping: the request stays, `shutdown` rescans.
            if (!service.pause(service.backoff_ns - since_ns)) return;
        }
    }
    const start_ns = sys.monotonicNs();
    service.refreshSlowMounts(true);
    // Record end time even on failure so backoff throttles repeated failing rescans.
    defer {
        service.last_rescan_end_ns = sys.monotonicNs();
        @import("root.zig").trimHeap();
    }
    // Free existing inotify watches before scanning/arming a replacement so
    // rebuilding an N-watch tree near max_user_watches never needs 2*N watches.
    const empty_watcher = Watcher.create(service.gpa) catch |err| {
        log.warn("rescan: {t}", .{err});
        service.last_rescan_failed = true;
        service.lock.lockUncancelable(service.io);
        service.live.pending_resync = true;
        service.lock.unlock(service.io);
        return;
    };
    const old_watcher = blk: {
        service.lock.lockUncancelable(service.io);
        defer service.lock.unlock(service.io);
        service.live.pending_resync = true;
        const previous = service.live.watcher;
        service.live.watcher = empty_watcher;
        service.live.arm_cursor = null;
        service.live.stats.watches = 0;
        break :blk previous;
    };
    old_watcher.destroy(service.gpa);

    const fresh = service.prepareCompaction() catch |err| {
        log.warn("rescan: {t}", .{err});
        service.last_rescan_failed = true;
        return;
    };
    const old = blk: {
        service.lock.lockUncancelable(service.io);
        defer service.lock.unlock(service.io);
        const adopted = service.live.adopt(fresh) catch |err| break :blk err;
        _ = service.name_changes.fetchAdd(1, .release);
        service.rescan_ns_last.store(sys.monotonicNs() -| start_ns, .monotonic);
        _ = service.rescans.fetchAdd(1, .monotonic);
        break :blk adopted;
    };
    // Outside the lock: dropping the old store/mounts is outside query latency.
    if (old) |replaced| {
        service.last_rescan_failed = false;
        freeReplaced(service.gpa, replaced);
    } else |err| {
        log.warn("rescan: {t}", .{err});
        service.last_rescan_failed = true;
        freeReplaced(service.gpa, fresh);
    }
}

/// Drains and applies what inotify reported; true if a rescan is due.
fn applyEvents(service: *Service, arena: std.mem.Allocator) bool {
    var scans: Live.Scans = .empty;
    var entries_max: usize = 0;
    {
        service.lock.lockUncancelable(service.io);
        defer service.lock.unlock(service.io);
        var changes: std.ArrayList(Watcher.Change) = .empty;
        // Events drained from the kernel and then lost would leave the
        // index wrong for good: a failure asks for a rescan instead.
        service.live.watcher.drain(arena, &changes) catch |err| {
            log.warn("reading file events: {t}", .{err});
            service.live.pending_resync = true;
        };
        var bumped_names = false;
        for (changes.items) |change| {
            if (!service.concernsContent(change)) continue;
            if (change == .modified and !isIgnoreFile(change.modified.name)) {
                service.recordModifiedLocked(change.modified.parent, change.modified.name);
                continue;
            }
            if (!bumped_names) {
                _ = service.name_changes.fetchAdd(1, .release);
                bumped_names = true;
            }
        }
        _ = service.live.apply(changes.items) catch |err| {
            log.warn("applying file events: {t}", .{err});
            service.live.pending_resync = true;
        };
        if (!service.live.scansPending()) return service.rescanDue();
        scans = service.live.takeScans();
        entries_max = service.live.limits.delta_entries_max;
    }
    var round: usize = 0;
    while (round < new_directory_rounds_max) : (round += 1) {
        service.addNewDirectories(arena, &scans, entries_max);
        if (scans.items.len == 0) break;
    }
    // Directories still to read (created as fast as they are read) wait
    // for the next batch of events; they are in `live.scans`.
    if (scans.items.len > 0) {
        service.lock.lockUncancelable(service.io);
        defer service.lock.unlock(service.io);
        service.live.scans = scans;
    }
    service.lock.lockSharedUncancelable(service.io);
    defer service.lock.unlockShared(service.io);
    return service.rescanDue();
}

/// Rounds of `addNewDirectories` per batch of events: each reads the
/// directories the round before found inside the ones it added.
const new_directory_rounds_max = 8;

/// Reads the new directories in `scans` and adds them, then lists each
/// once more now that it is watched: what was created between the read and
/// the watch came with no event. Directories found by that second look are
/// left in `scans` for the next round. Both reads run without the lock: a
/// large tree moved in held it, and every search with it, for as long as
/// reading took.
fn addNewDirectories(
    service: *Service,
    arena: std.mem.Allocator,
    scans: *Live.Scans,
    entries_max: usize,
) void {
    Live.readScans(service.gpa, service.scan_pool, &service.config, scans.items, entries_max);
    var rechecks = blk: {
        service.lock.lockUncancelable(service.io);
        defer service.lock.unlock(service.io);
        service.live.addScans(scans) catch |err| {
            log.warn("applying file events: {t}", .{err});
            service.live.pending_resync = true;
        };
        scans.* = .empty;
        break :blk service.live.takeRechecks();
    };
    defer Live.freeRechecks(service.gpa, &rechecks);
    if (rechecks.items.len == 0) return;
    const read_whole = Live.readRechecks(arena, rechecks.items, entries_max);
    service.lock.lockUncancelable(service.io);
    defer service.lock.unlock(service.io);
    if (!read_whole) {
        service.live.pending_resync = true;
        return;
    }
    const added = service.live.applyRechecks(rechecks.items) catch |err| blk: {
        log.warn("applying file events: {t}", .{err});
        service.live.pending_resync = true;
        break :blk false;
    };
    if (added) _ = service.name_changes.fetchAdd(1, .release);
    scans.* = service.live.takeScans();
}

/// Called with the lock held.
fn rescanDue(service: *const Service) bool {
    if (service.live.pending_resync) return true;
    // Another process truncated files.idx under its mapping: the pages it
    // lost read as zeros, and the next save replaces it.
    if (service.live.base.damaged()) return true;
    return service.live.needsCompaction();
}

fn retryWaitMs(service: *Service) i32 {
    service.lock.lockSharedUncancelable(service.io);
    defer service.lock.unlockShared(service.io);
    if (service.live.retry_dirs.len == 0) {
        service.retry_backoff_ns = 0;
        service.next_retry_ns = 0;
        return -1;
    }
    const min_ns = service.live.limits.retry_dir_min_ns;
    const now_ns = sys.monotonicNs();
    if (service.retry_backoff_ns == 0) {
        service.retry_backoff_ns = min_ns;
        service.next_retry_ns = now_ns +| service.retry_backoff_ns;
    }
    const left_ns = service.next_retry_ns -| now_ns;
    const left_ms = (left_ns + std.time.ns_per_ms - 1) / std.time.ns_per_ms;
    return @intCast(@min(left_ms, @as(u64, std.math.maxInt(i32))));
}

fn dupeDirList(gpa: std.mem.Allocator, dirs: []const []const u8) std.mem.Allocator.Error![][]u8 {
    const kept = try gpa.alloc([]u8, dirs.len);
    var filled: usize = 0;
    errdefer {
        for (kept[0..filled]) |entry| gpa.free(entry);
        gpa.free(kept);
    }
    for (dirs) |dir| {
        kept[filled] = try gpa.dupe(u8, dir);
        filled += 1;
    }
    return kept;
}

fn advanceRetryBackoffLocked(service: *Service) void {
    const min_ns = service.live.limits.retry_dir_min_ns;
    const max_ns = service.live.limits.retry_dir_max_ns;
    service.retry_backoff_ns = std.math.clamp(service.retry_backoff_ns *| 2, min_ns, max_ns);
    service.next_retry_ns = sys.monotonicNs() +| service.retry_backoff_ns;
}

/// Probes permission-denied folders outside the lock. Returns true if any
/// recovered readability and requires a rescan.
fn probeRetryDirs(service: *Service) bool {
    var copy_list: std.ArrayList([]u8) = .empty;
    defer {
        for (copy_list.items) |dir| service.gpa.free(dir);
        copy_list.deinit(service.gpa);
    }
    {
        service.lock.lockSharedUncancelable(service.io);
        defer service.lock.unlockShared(service.io);
        for (service.live.retry_dirs) |dir| {
            const copy = service.gpa.dupe(u8, dir) catch return false;
            copy_list.append(service.gpa, copy) catch {
                service.gpa.free(copy);
                return false;
            };
        }
    }
    if (copy_list.items.len == 0) return false;
    var path_buf: paths.Buffer = undefined;
    var still_locked: std.ArrayList([]u8) = .empty;
    defer still_locked.deinit(service.gpa);
    var list_complete = true;
    for (copy_list.items) |dir| {
        const dir_z = std.mem.printSentinel(&path_buf, "{s}", .{dir}, 0) catch continue;
        if (sys.openDirNoFollow(dir_z)) |fd| {
            sys.close(fd);
            // Advance backoff before returning so a failing rescan waits with
            // backoff rather than polling immediately at 100% CPU.
            service.lock.lockUncancelable(service.io);
            defer service.lock.unlock(service.io);
            service.advanceRetryBackoffLocked();
            return true;
        } else |err| switch (err) {
            error.NotFound, error.IsLink => {},
            else => still_locked.append(service.gpa, dir) catch {
                list_complete = false;
                break;
            },
        }
    }
    // Keep only folders that are still present and denied, and advance backoff.
    service.lock.lockUncancelable(service.io);
    defer service.lock.unlock(service.io);
    if (list_complete) {
        if (dupeDirList(service.gpa, still_locked.items)) |kept| {
            sys.freeList(service.gpa, service.live.retry_dirs);
            service.live.retry_dirs = kept;
        } else |_| {}
    }
    if (service.live.retry_dirs.len == 0) {
        service.retry_backoff_ns = 0;
        service.next_retry_ns = 0;
    } else {
        service.advanceRetryBackoffLocked();
    }
    return false;
}

/// Maps the index the last run saved in place of the empty one `init` left.
/// Here, not in `start`: opening checks the whole file (`Store.parse` reads
/// most of it: ~20 ms warm and ~45 ms cold for 1.6 M entries, 70 MB), and
/// the daemon's UI thread, and its socket with it, waited on that.
fn loadSnapshot(service: *Service) void {
    defer service.snapshot_loaded.set(service.io);
    if (service.stop.load(.acquire)) return;
    var snapshot = Store.open(service.cache_path) catch return;
    const graves = snapshot.len() - snapshot.liveCount();
    {
        service.lock.lockUncancelable(service.io);
        defer service.lock.unlock(service.io);
        // Nothing was applied to the empty index: a rescan always comes
        // first (`pending_resync`), and it replaces this one too.
        assert(service.live.base.len() == 0);
        std.mem.swap(Store, &service.live.base, &snapshot);
        service.live.graves = graves;
        service.live.engine_base.reset();
    }
    // The empty one.
    snapshot.deinit(service.gpa);
}

fn run(service: *Service) void {
    service.loadSnapshot();
    var arena_state: std.heap.ArenaAllocator = .init(service.gpa);
    defer arena_state.deinit();
    while (!service.stop.load(.acquire)) {
        // A pending rescan goes first: arming watches on an index about to be
        // replaced is wasted work.
        service.lock.lockSharedUncancelable(service.io);
        const resync = service.live.pending_resync;
        service.lock.unlockShared(service.io);
        if (resync) {
            service.rescan();
            continue;
        }

        // Phase 1: finish arming, yielding the index between batches.
        service.lock.lockUncancelable(service.io);
        const more = service.live.armProgress(arm_batch_watches);
        service.lock.unlock(service.io);
        if (more) {
            sys.sleepUs(arm_yield_us);
            continue;
        }

        // Phase 2: wait for events without holding the index.
        service.lock.lockSharedUncancelable(service.io);
        const fd = service.live.watcher.fd;
        const scans_pending = service.live.scansPending();
        service.lock.unlockShared(service.io);
        if (scans_pending) {
            // New folders the last batch's rounds left unread are not
            // watched yet: what is written in them now comes with no
            // event, so waiting for one could leave them unread for good.
            // Read now, after a pause that lets searches in.
            sys.sleepUs(arm_yield_us);
            _ = arena_state.reset(.retain_capacity);
            if (service.applyEvents(arena_state.allocator())) service.rescan();
            continue;
        }
        const retry_ms = service.retryWaitMs();
        switch (sys.waitServiceEvents(fd, service.wake_fd, service.mountinfo_fd, retry_ms)) {
            .ready => {},
            .mounts_changed => {
                service.refreshSlowMounts(true);
                continue;
            },
            .woken, .timed_out => {
                if (retry_ms >= 0 and !service.stop.load(.acquire) and
                    sys.monotonicNs() >= service.next_retry_ns)
                {
                    if (service.probeRetryDirs()) {
                        if (!service.last_rescan_failed) {
                            service.last_rescan_end_ns = null;
                            service.backoff_ns = 0;
                        }
                        service.rescan();
                    }
                }
                continue;
            },
            .failed => {
                // Avoid busy-spinning if poll fails permanently (e.g. closed watcher fd).
                if (!service.stop.load(.acquire)) sys.sleepUs(100 * std.time.us_per_ms);
                continue;
            },
        }

        _ = arena_state.reset(.retain_capacity);
        if (service.applyEvents(arena_state.allocator())) service.rescan();
    }
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn touch(directory: []const u8, name: []const u8) !void {
    var path_buffer: paths.Buffer = undefined;
    const path = try std.mem.printSentinel(&path_buffer, "{s}/{s}", .{ directory, name }, 0);
    try sys.writeFile(path, "x");
}

/// Ceilings, not expectations: the whole test suite runs at once, every
/// test with its own thread pool, and a loaded machine is slow.
const wait_tries = 1000;

fn waitFor(service: *Service, arena: std.mem.Allocator, query: []const u8, want: bool) !bool {
    var hits: std.ArrayList(Live.Hit) = .empty;
    for (0..wait_tries) |_| {
        try service.search(arena, query, 10, &hits);
        if ((hits.items.len > 0) == want) return true;
        sys.sleepUs(10_000);
    }
    return false;
}

test "live: new, nested and deleted files show up without a rescan" {
    const gpa = testing.allocator;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    var temporary_path_buffer: paths.Buffer = undefined;
    const temporary_path = try sys.tmpDirAbs(&temporary, &temporary_path_buffer);
    try touch(temporary_path, "first_note.md");

    var index_path_buffer: paths.Buffer = undefined;
    const index_name = .{ temporary_path, temporary.sub_path };
    const index_path = try std.mem.printSentinel(
        &index_path_buffer,
        "{s}/../lumen-test-{s}.idx",
        index_name,
        0,
    );
    // Deferred before the shutdown, so it runs after it: the shutdown saves
    // the index again.
    defer {
        const unlinked = std.os.linux.errno(std.os.linux.unlink(index_path));
        assert(unlinked == .SUCCESS or unlinked == .NOENT);
    }
    const service = try Service.start(gpa, testing.io, temporary_path, index_path);
    defer service.shutdown();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The initial rescan finds what was there.
    try testing.expect(try waitFor(service, arena, "first_note", true));
    while (!service.status().armed or service.status().rescanning) sys.sleepUs(5_000);

    // A new file arrives through inotify.
    try touch(temporary_path, "zebra_quarterly.txt");
    try testing.expect(try waitFor(service, arena, "zebra_quarterly", true));

    // A new directory with content inside (scanned whole on creation).
    try makeDirectory(temporary_path, "fresh_dir");
    var directory_buffer: paths.Buffer = undefined;
    const sub = try std.mem.printSentinel(&directory_buffer, "{s}/fresh_dir", .{temporary_path}, 0);
    try touch(sub, "inner_walrus.txt");
    try testing.expect(try waitFor(service, arena, "inner_walrus", true));

    // Deleting the base file and the delta file removes both.
    try deleteFile(temporary_path, "first_note.md");
    try testing.expect(try waitFor(service, arena, "first_note", false));
    try deleteFile(sub, "inner_walrus.txt");
    try testing.expect(try waitFor(service, arena, "inner_walrus", false));
}

const temporaryPath = sys.tmpDirAbs;

/// Waits until the thread has nothing pending: armed and not rescanning.
fn settle(service: *Service) !void {
    for (0..wait_tries) |_| {
        const status_now = service.status();
        if (status_now.armed and !status_now.rescanning) return;
        sys.sleepUs(20_000);
    }
    return error.NeverSettled;
}

fn has(service: *Service, arena: std.mem.Allocator, query: []const u8, suffix: []const u8) !bool {
    var hits: std.ArrayList(Live.Hit) = .empty;
    try service.search(arena, query, 50, &hits);
    for (hits.items) |hit| {
        if (std.mem.endsWith(u8, hit.path, suffix)) return true;
    }
    return false;
}

fn waitHas(
    service: *Service,
    arena: std.mem.Allocator,
    query: []const u8,
    suffix: []const u8,
) !bool {
    for (0..wait_tries) |_| {
        if (try has(service, arena, query, suffix)) return true;
        sys.sleepUs(10_000);
    }
    return false;
}

fn makeDirectory(directory: []const u8, name: []const u8) !void {
    var path_buffer: paths.Buffer = undefined;
    const path = try std.mem.printSentinel(&path_buffer, "{s}/{s}", .{ directory, name }, 0);
    const linux = std.os.linux;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mkdir(path, 0o755)));
}

fn deleteFile(directory: []const u8, name: []const u8) !void {
    var path_buffer: paths.Buffer = undefined;
    const path = try std.mem.printSentinel(&path_buffer, "{s}/{s}", .{ directory, name }, 0);
    const linux = std.os.linux;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.unlink(path)));
}

test "service: a flooded queue ends in a rescan that finds everything" {
    const gpa = testing.allocator;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    var queued_text: [32]u8 = undefined;
    const queued_read = sys.readHead("/proc/sys/fs/inotify/max_queued_events", &queued_text);
    const queued_trimmed = std.mem.trim(u8, queued_read, " \n");
    const queued_max = std.fmt.parseInt(usize, queued_trimmed, 10) catch 16384;
    if (queued_max > 100_000) return error.SkipZigTest;

    var directory_buffer: paths.Buffer = undefined;
    const directory = try temporaryPath(&temporary, &directory_buffer);
    try makeDirectory(directory, "root");
    var root_buffer: paths.Buffer = undefined;
    const root = try std.mem.print(&root_buffer, "{s}/root", .{directory});
    try makeDirectory(root, "flood");
    var index_path_buffer: paths.Buffer = undefined;
    const service = try Service.start(gpa, testing.io, root, try std.mem.print(
        &index_path_buffer,
        "{s}/files.idx",
        .{directory},
    ));
    defer service.shutdown();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try settle(service);
    const rescans = service.status().rescans;

    // Holding the index stalls the thread before it drains: the queue
    // overflows for real.
    var file_path_buffer: paths.Buffer = undefined;
    const flood = try std.mem.print(&file_path_buffer, "{s}/flood", .{root});
    const files_count = queued_max + 1_000;
    service.lock.lockUncancelable(service.io);
    for (0..files_count) |i| {
        var name_text: [32]u8 = undefined;
        touch(flood, try std.mem.print(&name_text, "n{d:0>5}.txt", .{i})) catch |err| {
            service.lock.unlock(service.io);
            return err;
        };
    }
    service.lock.unlock(service.io);

    for (0..2_000) |_| {
        if (service.status().rescans > rescans) break;
        sys.sleepUs(5_000);
    }
    try settle(service);
    service.lock.lockSharedUncancelable(service.io);
    const resyncs = service.live.stats.resyncs;
    service.lock.unlockShared(service.io);
    try testing.expect(resyncs >= 1);
    try testing.expect(service.status().entries >= files_count + 2);
    try testing.expect(try has(service, arena, "n00000", "/flood/n00000.txt"));
    try testing.expect(try has(service, arena, "n08191", "/flood/n08191.txt"));
    var last: [32]u8 = undefined;
    try testing.expect(try has(
        service,
        arena,
        try std.mem.print(&last, "n{d:0>5}", .{files_count - 1}),
        try arena.print("/flood/n{d:0>5}.txt", .{files_count - 1}),
    ));
}

test "service: files created while the first rescan runs are not lost" {
    const gpa = testing.allocator;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    var directory_buffer: paths.Buffer = undefined;
    const directory = try temporaryPath(&temporary, &directory_buffer);
    try makeDirectory(directory, "root");
    var root_buffer: paths.Buffer = undefined;
    const root = try std.mem.print(&root_buffer, "{s}/root", .{directory});
    // Enough to keep the scan busy a few levels deep.
    for (0..40) |i| {
        var sub_buffer: paths.Buffer = undefined;
        const sub = try std.mem.print(&sub_buffer, "{s}/d{d}", .{ root, i });
        try sys.mkdirP(sub);
        var deeper_buffer: paths.Buffer = undefined;
        try sys.mkdirP(try std.mem.print(&deeper_buffer, "{s}/deep/deeper", .{sub}));
        for (0..40) |j| {
            var name_text: [32]u8 = undefined;
            try touch(sub, try std.mem.print(&name_text, "old_{d}.txt", .{j}));
        }
    }
    var index_path_buffer: paths.Buffer = undefined;
    const service = try Service.start(gpa, testing.io, root, try std.mem.print(
        &index_path_buffer,
        "{s}/files.idx",
        .{directory},
    ));
    defer service.shutdown();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Right away, while the thread scans: before, during and after each
    // directory is read.
    const files_count = 200;
    for (0..files_count) |i| {
        var deeper_buffer: paths.Buffer = undefined;
        var name_text: [32]u8 = undefined;
        try touch(
            try std.mem.print(&deeper_buffer, "{s}/d{d}/deep/deeper", .{ root, i % 40 }),
            try std.mem.print(&name_text, "late_{d}.txt", .{i}),
        );
    }
    try settle(service);
    for (0..files_count) |i| {
        const query = try arena.print("late_{d}", .{i});
        const want = try arena.print("/d{d}/deep/deeper/late_{d}.txt", .{ i % 40, i });
        try testing.expect(try waitHas(service, arena, query, want));
    }
}

test "service: shutdown saves what was learned and the next start maps it" {
    const gpa = testing.allocator;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    var directory_buffer: paths.Buffer = undefined;
    const directory = try temporaryPath(&temporary, &directory_buffer);
    try makeDirectory(directory, "root");
    var root_buffer: paths.Buffer = undefined;
    const root = try std.mem.print(&root_buffer, "{s}/root", .{directory});
    try touch(root, "Cargo.toml");
    var index_path_buffer: paths.Buffer = undefined;
    const index_path = try std.mem.printSentinel(
        &index_path_buffer,
        "{s}/files.idx",
        .{directory},
        0,
    );
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    {
        const service = try Service.start(gpa, testing.io, root, index_path);
        defer service.shutdown();
        try settle(service);
        try touch(root, "de_la_sesion.rs");
        try testing.expect(try waitHas(service, arena, "de_la_sesion", "/de_la_sesion.rs"));
        // Learned through inotify only: in the delta, not yet in the file.
        service.lock.lockSharedUncancelable(service.io);
        const dirty = service.live.dirty;
        service.lock.unlockShared(service.io);
        try testing.expect(dirty);
    }

    // The file alone has it.
    var saved = try Store.open(index_path);
    defer saved.deinit(gpa);
    const pool = try Pool.create(gpa, testing.io, 0);
    defer pool.destroy();
    var engine_saved: engine.Engine = .empty;
    defer engine_saved.deinit(gpa);
    var hits: std.ArrayList(engine.Hit) = .empty;
    defer hits.deinit(gpa);
    const options: engine.Options = .{ .limit = 10, .recency = false };
    try engine_saved.search(gpa, pool, &saved, "de_la_sesion", options, &hits);
    var path_buffer: paths.Buffer = undefined;
    try testing.expect(hits.items.len > 0);
    const top_path = saved.path(hits.items[0].id, &path_buffer).?;
    try testing.expect(std.mem.endsWith(u8, top_path, "/de_la_sesion.rs"));

    // And a new start finds it on its first search, before any rescan.
    const service_again = try Service.start(gpa, testing.io, root, index_path);
    defer service_again.shutdown();
    try testing.expect(try has(service_again, arena, "de_la_sesion", "/de_la_sesion.rs"));
}

/// Waits until `nameChanges` differs from `from` (or, `from` null, is known).
pub fn waitNames(service: *Service, from: ?u64) error{NoNameChange}!u64 {
    for (0..wait_tries) |_| {
        if (service.nameChanges()) |changes| {
            if (from == null or changes != from.?) return changes;
        }
        sys.sleepUs(10_000);
    }
    return error.NoNameChange;
}

test "service: name changes are counted outside hidden files and folders" {
    const gpa = testing.allocator;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    var directory_buffer: paths.Buffer = undefined;
    const directory = try temporaryPath(&temporary, &directory_buffer);
    try makeDirectory(directory, "root");
    var root_buffer: paths.Buffer = undefined;
    const root = try std.mem.print(&root_buffer, "{s}/root", .{directory});
    try makeDirectory(root, ".hidden");
    var hidden_buffer: paths.Buffer = undefined;
    const hidden = try std.mem.print(&hidden_buffer, "{s}/.hidden", .{root});
    try makeDirectory(hidden, "trash1234");
    var index_path_buffer: paths.Buffer = undefined;
    const index_path = try std.mem.printSentinel(
        &index_path_buffer,
        "{s}/files.idx",
        .{directory},
        0,
    );

    const service = try Service.start(gpa, testing.io, root, index_path);
    defer service.shutdown();
    try settle(service);
    const before = try waitNames(service, null);
    try touch(root, ".dotfile");
    try touch(hidden, "inside.txt");
    // A watched hidden folder going away is no name change either.
    var trash_buffer: paths.Buffer = undefined;
    const trash = try std.mem.printSentinel(&trash_buffer, "{s}/trash1234", .{hidden}, 0);
    try testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.rmdir(trash)));
    sys.sleepUs(300_000);
    try testing.expectEqual(before, service.nameChanges().?);
    try touch(root, "visible.txt");
    _ = try waitNames(service, before);
}

test "service: the delta threshold triggers a compaction" {
    const gpa = testing.allocator;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    var directory_buffer: paths.Buffer = undefined;
    const directory = try temporaryPath(&temporary, &directory_buffer);
    try makeDirectory(directory, "root");
    var root_buffer: paths.Buffer = undefined;
    const root = try std.mem.print(&root_buffer, "{s}/root", .{directory});
    var index_path_buffer: paths.Buffer = undefined;
    const service = try Service.start(gpa, testing.io, root, try std.mem.print(
        &index_path_buffer,
        "{s}/files.idx",
        .{directory},
    ));
    defer service.shutdown();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try settle(service);

    service.lock.lockUncancelable(service.io);
    service.live.limits.delta_entries_max = 3;
    service.lock.unlock(service.io);
    const rescans = service.status().rescans;
    for (0..5) |i| {
        var name_text: [32]u8 = undefined;
        try touch(root, try std.mem.print(&name_text, "umbral_{d}.txt", .{i}));
    }
    for (0..wait_tries) |_| {
        if (service.status().rescans > rescans) break;
        sys.sleepUs(20_000);
    }
    try settle(service);
    try testing.expect(service.status().rescans > rescans);
    for (0..5) |i| {
        const query = try arena.print("umbral_{d}", .{i});
        const want = try arena.print("/umbral_{d}.txt", .{i});
        try testing.expect(try waitHas(service, arena, query, want));
    }
    service.lock.lockSharedUncancelable(service.io);
    const delta_live = service.live.delta.store.liveCount();
    service.lock.unlockShared(service.io);
    try testing.expect(delta_live < 5);
}

test "service: rescans asked for in a row wait longer each time" {
    const second = std.time.ns_per_s;
    // The first one, and any after a quiet minute: at once.
    try testing.expectEqual(0, backoffFor(0, std.math.maxInt(u64)));
    try testing.expectEqual(0, backoffFor(8 * second, 61 * second));
    // In a row: 1, 2, 4... seconds, never past a minute.
    var wait: u64 = 0;
    for ([_]u64{ 1, 2, 4, 8, 16, 32, 60, 60 }) |want| {
        wait = backoffFor(wait, 0);
        try testing.expectEqual(want * second, wait);
    }
}

test "service: unreadable folders are retried and watched once accessible" {
    const gpa = testing.allocator;
    const linux = std.os.linux;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    var directory_buffer: paths.Buffer = undefined;
    const directory = try temporaryPath(&temporary, &directory_buffer);
    try makeDirectory(directory, "root");
    var root_buffer: paths.Buffer = undefined;
    const root = try std.mem.print(&root_buffer, "{s}/root", .{directory});
    try makeDirectory(root, "locked");
    var locked_buffer: paths.Buffer = undefined;
    const locked = try std.mem.printSentinel(&locked_buffer, "{s}/locked", .{root}, 0);
    try touch(locked, "existing_secret.txt");

    var index_path_buffer: paths.Buffer = undefined;
    const index_path = try std.mem.printSentinel(&index_path_buffer, "{s}/files.idx", .{directory}, 0);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    if (linux.geteuid() != 0) {
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.chmod(locked, 0o000)));
        defer _ = linux.chmod(locked, 0o755);

        const service = try Service.start(gpa, testing.io, root, index_path);
        defer service.shutdown();
        service.lock.lockUncancelable(service.io);
        service.live.limits.retry_dir_min_ns = 25 * std.time.ns_per_ms;
        service.live.limits.retry_dir_max_ns = 100 * std.time.ns_per_ms;
        service.lock.unlock(service.io);

        try settle(service);
        try testing.expect(!(try has(service, arena, "existing_secret", "existing_secret.txt")));
        service.lock.lockSharedUncancelable(service.io);
        const retry_count = service.live.retry_dirs.len;
        service.lock.unlockShared(service.io);
        try testing.expectEqual(@as(usize, 1), retry_count);

        // Restore permissions and wait for automatic discovery without restarting Service.
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.chmod(locked, 0o755)));
        try testing.expect(try waitHas(service, arena, "existing_secret", "/locked/existing_secret.txt"));
        // Watch must also be armed on `locked` so subsequent writes show up live.
        try touch(locked, "after_recover.txt");
        try testing.expect(try waitHas(service, arena, "after_recover", "/locked/after_recover.txt"));
    } else {
        // Under UID 0, chmod 0000 is still readable; verify probeRetryDirs drops a deleted
        // path cleanly and triggers recovery when an injected path exists.
        const service = try Service.start(gpa, testing.io, root, index_path);
        defer service.shutdown();
        try settle(service);
        service.lock.lockUncancelable(service.io);
        try service.live.addRetryDir(locked);
        service.lock.unlock(service.io);
        try testing.expect(service.probeRetryDirs());
    }
}

test "service: dupeDirList frees cleanly on OOM at any allocation" {
    const dirs = [_][]const u8{ "/tmp/one", "/tmp/two", "/tmp/three" };
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn runCheck(gpa: std.mem.Allocator) !void {
            const copy = try dupeDirList(gpa, &dirs);
            defer sys.freeList(gpa, copy);
            try testing.expectEqual(dirs.len, copy.len);
            for (dirs, copy) |want, got| try testing.expectEqualStrings(want, got);
        }
    }.runCheck, .{});
}

test "service: probeRetryDirs advances backoff on recovery and nameChanges respects pending_resync" {
    const gpa = testing.allocator;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    var directory_buffer: paths.Buffer = undefined;
    const directory = try temporaryPath(&temporary, &directory_buffer);
    try makeDirectory(directory, "root");
    var root_buffer: paths.Buffer = undefined;
    const root = try std.mem.print(&root_buffer, "{s}/root", .{directory});
    try makeDirectory(root, "ok");
    var ok_buffer: paths.Buffer = undefined;
    const ok_dir = try std.mem.print(&ok_buffer, "{s}/ok", .{root});
    var index_path_buffer: paths.Buffer = undefined;
    const index_path = try std.mem.printSentinel(&index_path_buffer, "{s}/files.idx", .{directory}, 0);

    const service = try Service.start(gpa, testing.io, root, index_path);
    defer service.shutdown();
    try settle(service);

    // While pending_resync is true, nameChanges returns null so content listing waits.
    service.lock.lockUncancelable(service.io);
    service.live.pending_resync = true;
    service.lock.unlock(service.io);
    try testing.expect(service.nameChanges() == null);

    service.lock.lockUncancelable(service.io);
    service.live.pending_resync = false;
    try service.live.addRetryDir(ok_dir);
    service.retry_backoff_ns = 10 * std.time.ns_per_ms;
    service.next_retry_ns = 0;
    service.lock.unlock(service.io);

    // When probeRetryDirs succeeds, it must advance retry_backoff_ns and next_retry_ns.
    try testing.expect(service.probeRetryDirs());
    try testing.expectEqual(@as(u64, 1 * std.time.ns_per_s), service.retry_backoff_ns);
    try testing.expect(service.next_retry_ns > 0);

    // Clear injected retry_dirs and wake the loop via an inotify event so wake_fd stays clean.
    try makeDirectory(root, "extra");
    var extra_buffer: paths.Buffer = undefined;
    const extra_dir = try std.mem.print(&extra_buffer, "{s}/extra", .{root});
    try makeDirectory(extra_dir, "nested");
    const rescans_before = service.rescans.load(.monotonic);
    service.lock.lockUncancelable(service.io);
    sys.freeList(gpa, service.live.retry_dirs);
    service.live.retry_dirs = &.{};
    service.live.pending_resync = true;
    service.lock.unlock(service.io);
    try touch(root, "wake_rescan.txt");
    const deadline_ns = sys.monotonicNs() + 5 * std.time.ns_per_s;
    while (service.rescans.load(.monotonic) == rescans_before) {
        if (sys.monotonicNs() > deadline_ns) return error.Timeout;
        sys.sleepUs(2_000);
    }
    try settle(service);
    try testing.expect(!service.last_rescan_failed);
    const st = service.status();
    try testing.expectEqual(@as(u32, 0), st.unwatched);
    try testing.expect(st.watches >= 4);
    try testing.expectEqual(service.live.watcher.count(), st.watches);
}

test "service: mountListsEqual ignores mountinfo reordering and detects unmounts" {
    const a: []const []const u8 = &.{ "/mnt/one", "/mnt/two" };
    const reordered: []const []const u8 = &.{ "/mnt/two", "/mnt/one" };
    const unmounted: []const []const u8 = &.{"/mnt/one"};
    try testing.expect(mountListsEqual(a, reordered));
    try testing.expect(!mountListsEqual(a, unmounted));
}
