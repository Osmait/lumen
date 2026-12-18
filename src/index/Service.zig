//! Background service: keeps the index current without searches waiting on
//! anything (port of `service.rs`).
//!
//!   1. The index is searchable at once (a mapped snapshot, or empty on the
//!      very first run) and a rescan is always requested on start: a saved
//!      index is a photo, and nobody watched while Lumen was off. The photo
//!      is opened and checked on the service's thread (`loadSnapshot`), not
//!      the caller's; searches wait for it.
//!   2. Watches are armed by the rescan as it reads each folder
//!      (`scan.zig`): nothing changes unseen between a read and its watch.
//!   3. Waiting for events happens on the inotify fd *without* the lock.
//!   4. Rescans build outside the lock on half the cores; only the swap is
//!      locked (microseconds), and the old index is freed after unlocking.
//!   5. A file system mounted or unmounted under the root has the folder it
//!      is on read again (`refreshMounts`): its watch is on the folder
//!      underneath, which inotify says nothing about.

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
const content_list = @import("content_list.zig");

const Service = @This();

const log = std.log.scoped(.files);

/// Pause before reading the new folders a batch of events left unread:
/// without it the thread re-takes the lock at once and a reader can starve
/// (149 ms measured when watches were armed in batches the same way).
const scans_yield_us = 300;
/// Cap on distinct modified file paths queued between content refreshes.
const modified_paths_max = 64;
/// A rescan asked for soon after the last one waits, twice as long as the
/// previous wait, from 1 s up to a minute. Under heavy churn every rescan
/// overflowed the queue while it ran and asked for the next one at once: a
/// loop rewriting the index file.
const backoff_min_ns = 1 * std.time.ns_per_s;
const backoff_max_ns = 60 * std.time.ns_per_s;
/// After a watch-limit rescan that watched no more of the folders left
/// unwatched, under the same limit, the probe waits this long before it
/// asks again, twice as long each time it again changed nothing (#80):
/// another program may free its watches at any time, so the wait ends.
const watch_limit_retry_min_ns = 15 * std.time.ns_per_min;
const watch_limit_retry_max_ns = 4 * std.time.ns_per_hour;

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
/// Mount points at or below the root, as `effectiveMounts` keeps them,
/// read again before every full scan and whenever the mount table changes
/// (`refreshMounts`). Service thread only, like the scans.
mounts: []sys.Mount = &.{},
/// What `config.not_opened` points at: the slow ones of `mounts`. Service
/// thread only, like the scans.
slow_mounts: [][]u8 = &.{},
/// For links that lead out of the root (`onSlowMount`), under the lock:
/// the mounts anywhere that decide whether a folder is slow
/// (`mountsForLinks`), and the root's canonical path.
link_mounts: []sys.Mount = &.{},
root_canonical: []u8 = &.{},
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
/// The service thread's own: the last rescan the watch-limit probe asked
/// for (`probeWatchLimitRecovery`).
watch_limit_attempt: ?WatchLimitAttempt = null,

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
    // Empty until the thread maps the saved one (`loadSnapshot`).
    var empty: store_mod.Builder = .empty;
    var base = try empty.finish(gpa);
    service.live = Live.init(gpa, base, &service.config, service.scan_pool) catch |err| {
        base.deinit(gpa);
        return err;
    };
    // A saved index is a photo: nobody watched while Lumen was off. The
    // rescan this asks for is the thread's first work, and it arms the
    // watches.
    service.live.pending_resync = true;
    // Nothing can fail past this point: the lists are not freed on error.
    service.refreshMounts(.lists_only);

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
    sys.freeMounts(service.gpa, service.mounts);
    sys.freeList(service.gpa, service.slow_mounts);
    sys.freeMounts(service.gpa, service.link_mounts);
    service.gpa.free(service.root_canonical);
    service.gpa.free(service.roots[0]);
    service.gpa.free(service.cache_path);
}

/// What `refreshMounts` does besides reading the lists again.
const MountsRefresh = enum {
    /// The thread is not running yet, or a full scan follows.
    lists_only,
    /// The mount table changed: the folders where a file system came or
    /// went are read again (`Live.reread`).
    reread,
};

/// The lists the service keeps on mounts (see `mounts`), read together.
const MountLists = struct {
    mounts: []sys.Mount = &.{},
    slow: [][]u8 = &.{},
    /// `slow` without the root (`Live.slowMountsBelow`): `live.slow_mounts`.
    slow_below: [][]u8 = &.{},
    link_mounts: []sys.Mount = &.{},
    root_canonical: []u8 = &.{},

    fn deinit(lists: MountLists, gpa: std.mem.Allocator) void {
        sys.freeMounts(gpa, lists.mounts);
        sys.freeList(gpa, lists.slow);
        sys.freeList(gpa, lists.slow_below);
        sys.freeMounts(gpa, lists.link_mounts);
        gpa.free(lists.root_canonical);
    }
};

const ReadMountsError = std.mem.Allocator.Error || error{MountinfoUnreadable};

/// Reads /proc/self/mountinfo once, into what `refreshMounts` puts in place.
fn readMounts(service: *const Service) ReadMountsError!MountLists {
    const gpa = service.gpa;
    const root = service.roots[0];
    const mountinfo = try sys.readMountinfo(gpa);
    defer gpa.free(mountinfo);
    // It lists "/" at least: empty, it could not be read, and every mount
    // would seem to have gone.
    if (mountinfo.len == 0) return error.MountinfoUnreadable;
    var lists: MountLists = .{};
    errdefer lists.deinit(gpa);
    const under_root = try sys.mountsIn(gpa, mountinfo, root);
    defer sys.freeMounts(gpa, under_root);
    lists.mounts = try effectiveMounts(gpa, root, under_root);
    lists.slow = try sys.slowPaths(gpa, lists.mounts);
    // The root itself left out: no recency under the mounts below it only.
    lists.slow_below = try Live.slowMountsBelow(gpa, &service.roots, lists.slow);
    // Mountinfo's paths are canonical: so must the root's be.
    var resolved_buffer: [4096]u8 = undefined;
    const resolved_root = sys.resolvePath(root, &resolved_buffer) orelse root;
    lists.root_canonical = try gpa.dupe(u8, resolved_root);
    lists.link_mounts = try mountsForLinks(gpa, mountinfo, resolved_root);
    return lists;
}

/// Reads the mounts again into `config.not_opened`, and into the lists
/// searches and previews read, under the lock: a share mounted since must
/// not be stat'ed on the UI thread. With `.reread`, the folders where a
/// file system came or went are read again; only those, so an automount
/// coming and going, or a container's FUSE mount, no longer rescans the
/// whole home.
fn refreshMounts(service: *Service, refresh: MountsRefresh) void {
    const gpa = service.gpa;
    // Out of memory or unreadable: the lists read before stay.
    var lists = service.readMounts() catch return;
    // Once swapped, the old lists.
    defer lists.deinit(gpa);
    var changed: []const []const u8 = &.{};
    var changed_unknown = false;
    if (refresh == .reread) {
        changed = mountsChanged(gpa, service.mounts, lists.mounts) catch blk: {
            changed_unknown = true;
            break :blk &.{};
        };
    }
    defer gpa.free(changed);
    service.lock.lockUncancelable(service.io);
    defer service.lock.unlock(service.io);
    std.mem.swap([]sys.Mount, &service.mounts, &lists.mounts);
    std.mem.swap([][]u8, &service.slow_mounts, &lists.slow);
    service.config.not_opened = service.slow_mounts;
    std.mem.swap([][]u8, &service.live.slow_mounts, &lists.slow_below);
    std.mem.swap([]sys.Mount, &service.link_mounts, &lists.link_mounts);
    std.mem.swap([]u8, &service.root_canonical, &lists.root_canonical);
    if (changed_unknown) {
        service.live.pending_resync = true;
        return;
    }
    service.rereadMountsLocked(changed);
}

/// Reads again the folders `mountsChanged` returned, with the lock held.
/// The root itself mounted or unmounted: a rescan.
fn rereadMountsLocked(service: *Service, changed: []const []const u8) void {
    // A rescan reads them all anyway.
    if (service.live.pending_resync) return;
    const root = std.mem.trimEnd(u8, service.roots[0], "/");
    var names_changed = false;
    for (changed) |path| {
        if (std.mem.eql(u8, std.mem.trimEnd(u8, path, "/"), root)) {
            service.live.pending_resync = true;
            return;
        }
        const reread = service.live.reread(path) catch |err| {
            log.warn("reading {s} again: {t}", .{ path, err });
            service.live.pending_resync = true;
            return;
        };
        if (reread and !service.underHidden(path)) names_changed = true;
    }
    if (names_changed) _ = service.name_changes.fetchAdd(1, .release);
}

/// What of `mounts` (mountinfo's, at or below `root`) decides what the
/// index holds, sorted by path: one entry per mount point, slow if any
/// file system mounted there is (an automount point and the share it
/// mounts), else with the id of the one on top, and none below a slow one
/// but the root (never opened, so never seen). Mounts stacked or nested on
/// a share then come and go without a change; the root keeps its id, as it
/// is opened whatever it is. Free with `sys.freeMounts`.
const effectiveMounts = sys.effectiveMounts;

/// The mount points whose folder must be read again going from `old` to
/// `new` (both `effectiveMounts`): those that came, went, changed kind or,
/// local, have another file system on top, but none below another one of
/// them (reading that one reads it). The
/// paths are those of `old` and `new`; the caller frees the slice.
fn mountsChanged(
    gpa: std.mem.Allocator,
    old: []const sys.Mount,
    new: []const sys.Mount,
) std.mem.Allocator.Error![]const []const u8 {
    var changed: std.ArrayList([]const u8) = .empty;
    errdefer changed.deinit(gpa);
    for (new) |mount| {
        const before = findMount(old, mount.path);
        const same = if (before) |old_mount|
            old_mount.slow == mount.slow and old_mount.id == mount.id
        else
            false;
        if (!same) try changed.append(gpa, mount.path);
    }
    for (old) |mount| {
        if (findMount(new, mount.path) == null) try changed.append(gpa, mount.path);
    }
    var kept_count: usize = 0;
    next_path: for (changed.items) |path| {
        for (changed.items) |other| {
            const below_other = !std.mem.eql(u8, path, other) and sys.isAtOrBelow(path, other);
            if (below_other) continue :next_path;
        }
        changed.items[kept_count] = path;
        kept_count += 1;
    }
    changed.shrinkRetainingCapacity(kept_count);
    return changed.toOwnedSlice(gpa);
}

fn findMount(mounts: []const sys.Mount, path: []const u8) ?sys.Mount {
    for (mounts) |mount| {
        if (std.mem.eql(u8, mount.path, path)) return mount;
    }
    return null;
}

/// The mounts anywhere that decide whether a folder is slow
/// (`sys.reachesMount`): the slow ones, and those below a slow one (a local
/// disk inside a share is clear). The one the root is on counts as clear:
/// a home on NFS keeps its previews (see `Live.slowMountsBelow`). Free with
/// `sys.freeMounts`.
fn mountsForLinks(
    gpa: std.mem.Allocator,
    mountinfo: []const u8,
    resolved_root: []const u8,
) std.mem.Allocator.Error![]sys.Mount {
    const all = try sys.mountsIn(gpa, mountinfo, "/");
    defer sys.freeMounts(gpa, all);
    // The root's: the deepest at or above it, the last of those stacked.
    var root_mount: ?usize = null;
    for (all, 0..) |mount, index| {
        if (!sys.isAtOrBelow(resolved_root, mount.path)) continue;
        if (root_mount) |deepest| if (mount.path.len < all[deepest].path.len) continue;
        root_mount = index;
    }
    var kept: std.ArrayList(sys.Mount) = .empty;
    errdefer {
        for (kept.items) |mount| gpa.free(mount.path);
        kept.deinit(gpa);
    }
    for (all, 0..) |mount, index| {
        // A local one stacked on a slow one at the same point (a disk
        // behind an automount) is kept too: the one on top decides.
        const at_or_below_slow = for (all) |other| {
            if (other.slow and sys.isAtOrBelow(mount.path, other.path)) break true;
        } else false;
        if (!at_or_below_slow) continue;
        const slow = mount.slow and index != root_mount;
        try kept.ensureUnusedCapacity(gpa, 1);
        const path = try gpa.dupe(u8, mount.path);
        kept.appendAssumeCapacity(.{ .path = path, .slow = slow, .id = mount.id });
    }
    return kept.toOwnedSlice(gpa);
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

/// Whether `path` is on a mount that can hang a stat (`sys.slowMounts`),
/// or leads to one through a link (`~/NAS -> /mnt/nas`, indexed as a file
/// of the home): the UI thread must not read or stat it.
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
    // A stat per folder of the path, none on such a mount: microseconds,
    // and the lock keeps the list in place meanwhile.
    return sys.reachesMount(path, service.link_mounts, service.root_canonical);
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
    // One thread searches (the UI's FileSearch worker, or the UI thread
    // without it), so readers never queue behind each other.
    service.lock.lockUncancelable(service.io);
    defer service.lock.unlock(service.io);
    try service.live.search(arena, service.search_pool, query, .{ .limit = limit }, out);
}

pub const Status = struct {
    entries: usize,
    watches: usize,
    unwatched: u32 = 0,
    /// A rescan is due or running: its watches are not all armed yet.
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
    service.refreshMounts(.lists_only);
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

/// `name_changes`, or null while it cannot be trusted: a rescan pending or
/// running (its watches are not all armed yet), or directories left
/// unwatched (the inotify limit).
pub fn nameChanges(service: *Service) ?u64 {
    service.lock.lockSharedUncancelable(service.io);
    defer service.lock.unlockShared(service.io);
    if (service.live.unwatched() > 0 or service.live.pending_resync) return null;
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
            return !service.underHiddenOrExcluded(directory, "");
        },
        .unmounted => return false,
        .overflow => return true,
    };
    if (name.len > 0 and name[0] == '.' and !isIgnoreFile(name)) return false;
    const directory = service.live.pathOf(.fromRaw(parent), &path_buffer) orelse return true;
    // Ignore files (.gitignore, .ignore, .rgignore) matter whenever their
    // containing folder is not hidden or excluded.
    const check_name = if (isIgnoreFile(name)) "" else name;
    return !service.underHiddenOrExcluded(directory, check_name);
}

/// Whether `directory` (or `directory`/`name`) is below a hidden component or
/// excluded by `content_list.excluded` (build/, dist/, zig-out/, vendor/,
/// *cache*, site-packages/, etc., MYP-777).
fn underHiddenOrExcluded(service: *const Service, directory: []const u8, name: []const u8) bool {
    if (service.underHidden(directory)) return true;
    const root = service.roots[0];
    const rel_dir = if (std.mem.startsWith(u8, directory, root))
        std.mem.trimStart(u8, directory[root.len..], "/")
    else
        directory;
    var rel_buf: paths.Buffer = undefined;
    const relative = if (name.len == 0)
        // Add a trailing placeholder so `content_list.excluded` checks the
        // folder's own name as a folder component too (e.g. `build/`).
        (std.mem.print(&rel_buf, "{s}/_", .{rel_dir}) catch return false)
    else if (rel_dir.len == 0)
        name
    else
        (std.mem.print(&rel_buf, "{s}/{s}", .{ rel_dir, name }) catch return false);
    return content_list.excluded(relative);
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
    service.refreshMounts(.lists_only);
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
        // It watched every folder: a later run into the limit starts over (#80).
        if (service.live.unwatched() == 0) service.watch_limit_attempt = null;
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
    var saw_unmount = false;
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
            if (change == .unmounted) {
                saw_unmount = true;
                if (service.mountinfo_fd == null) service.live.pending_resync = true;
                continue;
            }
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
        if (!service.live.scansPending()) {
            const due = service.rescanDue();
            if (!saw_unmount or service.mountinfo_fd == null) return due;
        } else {
            scans = service.live.takeScans();
            entries_max = service.live.limits.delta_entries_max;
        }
    }
    if (saw_unmount and service.mountinfo_fd != null) {
        // Reread only the unmounted folder(s) instead of a full rescan (MYP-736).
        service.refreshMounts(.reread);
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
    if (service.live.retry_dirs.len == 0 and service.live.unwatched() == 0) {
        service.retry_backoff_ns = 0;
        service.next_retry_ns = 0;
        // Every folder is watched: a later run into the limit starts over.
        service.watch_limit_attempt = null;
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

/// Copies `live.retry_dirs` into `copies`; false when memory ran out.
fn copyRetryDirs(
    service: *Service,
    scratch: std.mem.Allocator,
    copies: *std.ArrayList([]u8),
) bool {
    service.lock.lockSharedUncancelable(service.io);
    defer service.lock.unlockShared(service.io);
    for (service.live.retry_dirs) |dir| {
        const copy = scratch.dupe(u8, dir) catch return false;
        copies.append(scratch, copy) catch {
            scratch.free(copy);
            return false;
        };
    }
    return true;
}

fn advanceRetryBackoffLocked(service: *Service) void {
    const min_ns = service.live.limits.retry_dir_min_ns;
    const max_ns = service.live.limits.retry_dir_max_ns;
    service.retry_backoff_ns = std.math.clamp(service.retry_backoff_ns *| 2, min_ns, max_ns);
    service.next_retry_ns = sys.monotonicNs() +| service.retry_backoff_ns;
}

/// Why `probeRetryDirs` asks for a rescan.
const Recovery = enum {
    none,
    /// A permission-denied folder can be read now.
    dirs_readable,
    /// The folders left unwatched at the inotify watch limit may fit now:
    /// worth a rescan, but not one sooner than the normal backoff allows.
    watch_limit,

    /// Whether the rescan it asks for goes at once, past the normal backoff:
    /// only for a folder readable again after a rescan that did not fail.
    /// At the watch limit, rescans must not come any sooner (#80).
    fn skipsBackoff(recovery: Recovery, last_rescan_failed: bool) bool {
        return switch (recovery) {
            .none, .watch_limit => false,
            .dirs_readable => !last_rescan_failed,
        };
    }
};

/// Probes permission-denied folders outside the lock. Says whether any
/// recovered readability, or the watch limit may let the unwatched folders
/// be watched, and a rescan is due. `scratch` holds the copies of their
/// paths probed without the lock (`service.gpa`; tests make it run out).
fn probeRetryDirs(service: *Service, scratch: std.mem.Allocator) Recovery {
    var copy_list: std.ArrayList([]u8) = .empty;
    defer {
        for (copy_list.items) |dir| scratch.free(dir);
        copy_list.deinit(scratch);
    }
    if (!service.copyRetryDirs(scratch, &copy_list)) {
        // Out of memory: wait as after a failed probe, or the next wait
        // ends at once and this runs again, at 100% CPU.
        service.lock.lockUncancelable(service.io);
        defer service.lock.unlock(service.io);
        service.advanceRetryBackoffLocked();
        return .none;
    }
    if (copy_list.items.len == 0) {
        return if (service.probeWatchLimitRecovery()) .watch_limit else .none;
    }
    var path_buf: paths.Buffer = undefined;
    var still_locked: std.ArrayList([]u8) = .empty;
    defer still_locked.deinit(scratch);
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
            return .dirs_readable;
        } else |err| switch (err) {
            error.NotFound, error.IsLink => {},
            else => still_locked.append(scratch, dir) catch {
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
    if (service.live.retry_dirs.len == 0 and service.live.unwatched() == 0) {
        service.retry_backoff_ns = 0;
        service.next_retry_ns = 0;
    } else {
        service.advanceRetryBackoffLocked();
    }
    return .none;
}

/// What the watch-limit probe last rescanned for: how many folders were
/// unwatched then, under which `max_user_watches`, when, and how long a
/// probe that sees no progress since waits before it asks again.
const WatchLimitAttempt = struct {
    unwatched: u32,
    max_user_watches: ?u64,
    at_ns: u64,
    wait_ns: u64,

    /// The attempt a probe at `now_ns` makes after `last`: the wait doubles
    /// when it comes only because the last one's ran out, and starts over
    /// on progress or a changed limit.
    fn next(
        last: ?WatchLimitAttempt,
        unwatched: u32,
        max_user_watches: ?u64,
        now_ns: u64,
    ) WatchLimitAttempt {
        const wait_ns = if (last) |attempt|
            if (attempt.noProgress(unwatched, max_user_watches))
                std.math.clamp(attempt.wait_ns *| 2, watch_limit_retry_min_ns, watch_limit_retry_max_ns)
            else
                watch_limit_retry_min_ns
        else
            watch_limit_retry_min_ns;
        return .{
            .unwatched = unwatched,
            .max_user_watches = max_user_watches,
            .at_ns = now_ns,
            .wait_ns = wait_ns,
        };
    }

    /// Whether as many folders are still unwatched since, under the same limit.
    fn noProgress(attempt: WatchLimitAttempt, unwatched: u32, max_user_watches: ?u64) bool {
        return std.meta.eql(attempt.max_user_watches, max_user_watches) and
            unwatched >= attempt.unwatched;
    }
};

/// When directories went unwatched due to inotify's watch limit (`ENOSPC`),
/// probes whether they may fit now, so a rescan can re-watch them and
/// restore `nameChanges()` (MYP-764). One free watch is not enough: each
/// rescan drops every watch and re-arms them all, and at the limit that
/// meant a full scan and a rewrite of files.idx a minute (#80).
fn probeWatchLimitRecovery(service: *Service) bool {
    service.lock.lockSharedUncancelable(service.io);
    const unwatched = service.live.unwatched();
    const watches = service.live.watcher.count();
    service.lock.unlockShared(service.io);
    if (unwatched == 0) {
        service.watch_limit_attempt = null;
        return false;
    }
    const max_user_watches = maxUserWatches();
    const now_ns = sys.monotonicNs();
    const last = service.watch_limit_attempt;
    const recovered = watchLimitMayFit(unwatched, watches, max_user_watches, last, now_ns) and
        service.watchFree();
    if (recovered) service.watch_limit_attempt = .next(last, unwatched, max_user_watches, now_ns);
    service.lock.lockUncancelable(service.io);
    defer service.lock.unlock(service.io);
    service.advanceRetryBackoffLocked();
    return recovered;
}

/// Whether a rescan may now watch the `unwatched` folders the last one left
/// unwatched at the watch limit, at `now_ns`:
/// - never when ours alone do not fit under `max_user_watches` (null:
///   unreadable): a rescan stops at the same place;
/// - not when the last rescan the probe asked for watched no more of them,
///   under the same limit, until that attempt's wait runs out: other
///   programs hold the rest, and a free watch here and there is no
///   evidence, but they may let theirs go later (MYP-764).
/// `unwatched` only grows until the next rescan: an unwatched folder
/// deleted since still counts, so both checks may err on the side of no
/// rescan. The wait running out bounds that for the second; for the first,
/// any rescan that comes for another reason counts afresh.
fn watchLimitMayFit(
    unwatched: u32,
    watches: usize,
    max_user_watches: ?u64,
    last_attempt: ?WatchLimitAttempt,
    now_ns: u64,
) bool {
    if (unwatched == 0) return false;
    if (max_user_watches) |max| {
        if (@as(u64, watches) +| unwatched > max) return false;
    }
    if (last_attempt) |attempt| {
        if (attempt.noProgress(unwatched, max_user_watches) and
            now_ns -| attempt.at_ns < attempt.wait_ns) return false;
    }
    return true;
}

/// `fs.inotify.max_user_watches`; null when it cannot be read.
fn maxUserWatches() ?u64 {
    var text: [32]u8 = undefined;
    const read = sys.readHead("/proc/sys/fs/inotify/max_user_watches", &text);
    return std.fmt.parseInt(u64, std.mem.trim(u8, read, " \n"), 10) catch null;
}

/// Whether a fresh inotify instance can watch the root: with no watch free,
/// none of the unwatched folders fits either.
fn watchFree(service: *const Service) bool {
    const linux = std.os.linux;
    const probe_fd_res = linux.inotify_init1(linux.IN.NONBLOCK | linux.IN.CLOEXEC);
    if (linux.errno(probe_fd_res) != .SUCCESS) return false;
    const probe_fd: i32 = @intCast(probe_fd_res);
    defer sys.close(probe_fd);
    var root_buf: paths.Buffer = undefined;
    const root_z = std.mem.printSentinel(&root_buf, "{s}", .{service.roots[0]}, 0) catch return false;
    const wd = linux.inotify_add_watch(probe_fd, root_z.ptr, linux.IN.DELETE_SELF);
    return linux.errno(wd) == .SUCCESS;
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
        // A pending rescan goes first: it arms the watches, and applying
        // events to an index about to be replaced is wasted work.
        service.lock.lockSharedUncancelable(service.io);
        const resync = service.live.pending_resync;
        service.lock.unlockShared(service.io);
        if (resync) {
            service.rescan();
            continue;
        }

        // Wait for events without holding the index.
        service.lock.lockSharedUncancelable(service.io);
        const fd = service.live.watcher.fd;
        const scans_pending = service.live.scansPending();
        service.lock.unlockShared(service.io);
        if (scans_pending) {
            // New folders the last batch's rounds left unread are not
            // watched yet: what is written in them now comes with no
            // event, so waiting for one could leave them unread for good.
            // Read now, after a pause that lets searches in.
            sys.sleepUs(scans_yield_us);
            _ = arena_state.reset(.retain_capacity);
            if (service.applyEvents(arena_state.allocator())) service.rescan();
            continue;
        }
        const retry_ms = service.retryWaitMs();
        switch (sys.waitServiceEvents(fd, service.wake_fd, service.mountinfo_fd, retry_ms)) {
            .ready => {},
            .mounts_changed => {
                service.refreshMounts(.reread);
                continue;
            },
            .woken, .timed_out => {
                if (retry_ms >= 0 and !service.stop.load(.acquire) and
                    sys.monotonicNs() >= service.next_retry_ns)
                {
                    switch (service.probeRetryDirs(service.gpa)) {
                        .none => {},
                        .dirs_readable, .watch_limit => |recovery| {
                            if (recovery.skipsBackoff(service.last_rescan_failed)) {
                                service.last_rescan_end_ns = null;
                                service.backoff_ns = 0;
                            }
                            service.rescan();
                        },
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
    while (service.status().rescanning) sys.sleepUs(5_000);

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

/// Waits until the thread has nothing pending: no rescan due or running.
fn settle(service: *Service) !void {
    for (0..wait_tries) |_| {
        const status_now = service.status();
        if (!status_now.rescanning) return;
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
        try testing.expectEqual(Recovery.dirs_readable, service.probeRetryDirs(gpa));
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
    try testing.expectEqual(Recovery.dirs_readable, service.probeRetryDirs(gpa));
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

/// A mount point, whether it is slow and its id, as mountinfo lists them.
const MountSpec = struct { path: []const u8, slow: bool, id: u32 = 1 };

fn mountsFrom(arena: std.mem.Allocator, specs: []const MountSpec) ![]sys.Mount {
    const mounts = try arena.alloc(sys.Mount, specs.len);
    for (specs, mounts) |spec, *mount| {
        mount.* = .{ .path = try arena.dupe(u8, spec.path), .slow = spec.slow, .id = spec.id };
    }
    return mounts;
}

/// The folders `refreshMounts` reads again when mountinfo's list under
/// "/home/u" goes from `before` to `after`, sorted and joined by spaces.
fn changedBetween(
    arena: std.mem.Allocator,
    before: []const MountSpec,
    after: []const MountSpec,
) ![]const u8 {
    const root = "/home/u";
    const old = try effectiveMounts(arena, root, try mountsFrom(arena, before));
    const new = try effectiveMounts(arena, root, try mountsFrom(arena, after));
    const changed = try mountsChanged(arena, old, new);
    const sorted = try arena.dupe([]const u8, changed);
    std.mem.sort([]const u8, sorted, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    return std.mem.join(arena, " ", sorted);
}

test "service: mounts stacked or nested on a share change nothing, others are read again" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const nas_automount: MountSpec = .{ .path = "/home/u/nas", .slow = true, .id = 10 };
    const nas_share: MountSpec = .{ .path = "/home/u/nas", .slow = true, .id = 11 };
    const usb: MountSpec = .{ .path = "/home/u/usb", .slow = false, .id = 20 };
    // An automount mounting its share on the same point, and unmounting it
    // when idle.
    try testing.expectEqualStrings("", try changedBetween(arena, &.{nas_automount}, &.{
        nas_automount,
        nas_share,
    }));
    try testing.expectEqualStrings("", try changedBetween(arena, &.{ nas_automount, nas_share }, &.{
        nas_automount,
    }));
    // A share mounted below another: never opened, never seen.
    try testing.expectEqualStrings("", try changedBetween(arena, &.{nas_automount}, &.{
        nas_automount,
        .{ .path = "/home/u/nas/share", .slow = true },
        .{ .path = "/home/u/nas/share/disk", .slow = false },
    }));
    // The same list in another order.
    try testing.expectEqualStrings("", try changedBetween(arena, &.{ usb, nas_automount }, &.{
        nas_automount,
        usb,
    }));
    // A local disk mounted and unmounted (MYP-710), and a container's FUSE
    // mount: only that folder.
    try testing.expectEqualStrings("/home/u/usb", try changedBetween(arena, &.{}, &.{usb}));
    try testing.expectEqualStrings("/home/u/usb", try changedBetween(arena, &.{usb}, &.{}));
    try testing.expectEqualStrings(
        "/home/u/.local/merged",
        try changedBetween(arena, &.{usb}, &.{
            usb,
            .{ .path = "/home/u/.local/merged", .slow = true },
        }),
    );
    // One inside another that came with it: the outer one is read whole.
    try testing.expectEqualStrings("/home/u/usb", try changedBetween(arena, &.{}, &.{
        usb,
        .{ .path = "/home/u/usb/inner", .slow = false },
    }));
    try testing.expectEqualStrings("/home/u/usb/inner", try changedBetween(arena, &.{usb}, &.{
        usb,
        .{ .path = "/home/u/usb/inner", .slow = false },
    }));
    // A slow file system replacing a local one.
    try testing.expectEqualStrings("/home/u/usb", try changedBetween(arena, &.{usb}, &.{
        usb,
        .{ .path = "/home/u/usb", .slow = true },
    }));
    // A local disk mounted over another, and taken off again: other files.
    const other_disk: MountSpec = .{ .path = "/home/u/usb", .slow = false, .id = 21 };
    try testing.expectEqualStrings("/home/u/usb", try changedBetween(arena, &.{usb}, &.{
        usb,
        other_disk,
    }));
    try testing.expectEqualStrings("/home/u/usb", try changedBetween(arena, &.{
        usb,
        other_disk,
    }, &.{usb}));
    // A home that is a share itself is still opened: what is below it counts.
    try testing.expectEqualStrings("/home/u/nas", try changedBetween(arena, &.{
        .{ .path = "/home/u", .slow = true },
    }, &.{ .{ .path = "/home/u", .slow = true }, nas_share }));
    // And another share mounted over it shows other files: a rescan.
    const home_share: MountSpec = .{ .path = "/home/u", .slow = true, .id = 30 };
    try testing.expectEqualStrings("/home/u", try changedBetween(arena, &.{home_share}, &.{
        home_share,
        .{ .path = "/home/u", .slow = true, .id = 31 },
    }));
}

test "service: links are told slow by the deepest mount, the root's own one clear" {
    const gpa = testing.allocator;
    const mountinfo =
        "1 0 0:1 / / rw - ext4 /dev/sda1 rw\n" ++
        "2 1 0:2 / /nas rw - nfs4 server:/nas rw\n" ++
        "3 2 0:3 / /nas/local rw - ext4 /dev/sdb1 rw\n" ++
        "4 3 0:4 / /nas/local/share rw - cifs //host/share rw\n" ++
        "5 1 0:5 / /home rw - nfs4 server:/home rw\n";
    // A root on a local disk inside a share: the share stays slow.
    const below_share = try mountsForLinks(gpa, mountinfo, "/nas/local/home");
    defer sys.freeMounts(gpa, below_share);
    try testing.expectEqual(@as(usize, 4), below_share.len);
    try testing.expectEqualStrings("/nas", below_share[0].path);
    try testing.expect(below_share[0].slow);
    try testing.expectEqualStrings("/nas/local", below_share[1].path);
    try testing.expect(!below_share[1].slow);
    try testing.expect(below_share[2].slow);
    try testing.expectEqualStrings("/home", below_share[3].path);
    try testing.expect(below_share[3].slow);
    // A home on NFS: its own share is clear, the others are not.
    const on_share = try mountsForLinks(gpa, mountinfo, "/home/u");
    defer sys.freeMounts(gpa, on_share);
    try testing.expectEqual(@as(usize, 4), on_share.len);
    try testing.expect(on_share[0].slow);
    try testing.expectEqualStrings("/home", on_share[3].path);
    try testing.expect(!on_share[3].slow);
}

test "service: a local disk on a slow mount point is clear to links" {
    const gpa = testing.allocator;
    // A disk behind a systemd automount, and a home disk mounted over a
    // share.
    const mountinfo =
        "1 0 0:1 / / rw - ext4 /dev/sda1 rw\n" ++
        "2 1 0:2 / /mnt/usb rw - autofs systemd-1 rw\n" ++
        "3 2 0:3 / /mnt/usb rw - ext4 /dev/sdb1 rw\n" ++
        "4 1 0:4 / /home rw - nfs4 server:/home rw\n" ++
        "5 4 0:5 / /home rw - ext4 /dev/sdc1 rw\n";
    const mounts = try mountsForLinks(gpa, mountinfo, "/home/u");
    defer sys.freeMounts(gpa, mounts);
    try testing.expectEqual(@as(usize, 4), mounts.len);
    for (mounts, [_]u32{ 2, 3, 4, 5 }, [_]bool{ true, false, true, false }) |mount, id, slow| {
        try testing.expectEqual(id, mount.id);
        try testing.expectEqual(slow, mount.slow);
    }
}

test "service: what links are told by runs out of memory cleanly" {
    const mountinfo =
        "1 0 0:1 / / rw - ext4 /dev/sda1 rw\n" ++
        "2 1 0:2 / /nas rw - nfs4 server:/nas rw\n" ++
        "3 2 0:3 / /nas/local rw - ext4 /dev/sdb1 rw\n";
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator, text: []const u8) !void {
            sys.freeMounts(gpa, try mountsForLinks(gpa, text, "/home/u"));
        }
    }.run, .{mountinfo});
}

test "service: a link in the root to a slow mount elsewhere is on a slow mount" {
    const gpa = testing.allocator;
    const linux = std.os.linux;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    var directory_buffer: paths.Buffer = undefined;
    const directory = try temporaryPath(&temporary, &directory_buffer);
    try makeDirectory(directory, "root");
    var root_buffer: paths.Buffer = undefined;
    const root = try std.mem.print(&root_buffer, "{s}/root", .{directory});
    var nas_buffer: paths.Buffer = undefined;
    const nas = try std.mem.printSentinel(&nas_buffer, "{s}/mnt/nas", .{directory}, 0);
    try sys.mkdirP(nas);
    try touch(nas, "shared.txt");
    try touch(root, "plain.txt");
    var local_buffer: paths.Buffer = undefined;
    const local = try std.mem.printSentinel(&local_buffer, "{s}/mnt/local.txt", .{directory}, 0);
    try sys.writeFile(local, "x");
    for ([_][2][:0]const u8{ .{ "NAS", nas }, .{ "local_link", local } }) |link| {
        var link_buffer: paths.Buffer = undefined;
        const link_path = try std.mem.printSentinel(&link_buffer, "{s}/{s}", .{ root, link[0] }, 0);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.symlink(link[1], link_path)));
    }
    var index_path_buffer: paths.Buffer = undefined;
    const index_path = try std.mem.print(&index_path_buffer, "{s}/files.idx", .{directory});
    const service = try Service.start(gpa, testing.io, root, index_path);
    defer service.shutdown();
    try settle(service);

    // As `refreshMounts` lists a share mounted there.
    var resolved_buffer: [4096]u8 = undefined;
    const nas_resolved = sys.resolvePath(nas, &resolved_buffer).?;
    const link_mounts = try gpa.alloc(sys.Mount, 1);
    const nas_copy = gpa.dupe(u8, nas_resolved) catch |err| {
        gpa.free(link_mounts);
        return err;
    };
    link_mounts[0] = .{ .path = nas_copy, .slow = true, .id = 1 };
    service.lock.lockUncancelable(service.io);
    sys.freeMounts(gpa, service.link_mounts);
    service.link_mounts = link_mounts;
    service.lock.unlock(service.io);

    var path_buffer: paths.Buffer = undefined;
    const cases = [_]struct { []const u8, bool }{
        .{ "NAS", true },
        .{ "NAS/shared.txt", true },
        .{ "local_link", false },
        .{ "plain.txt", false },
    };
    for (cases) |case| {
        const path = try std.mem.print(&path_buffer, "{s}/{s}", .{ root, case[0] });
        try testing.expectEqual(case[1], service.onSlowMount(path));
    }
}

test "service: one free watch alone does not rescan for the folders left at the watch limit (#80)" {
    const min_ns = watch_limit_retry_min_ns;
    const at_ns = 5 * std.time.ns_per_hour;
    const limit_attempt: WatchLimitAttempt = .{
        .unwatched = 50,
        .max_user_watches = 1000,
        .at_ns = at_ns,
        .wait_ns = min_ns,
    };
    const soon_ns = at_ns + std.time.ns_per_min;
    // Nothing unwatched: nothing to rescan for.
    try testing.expect(!watchLimitMayFit(0, 900, 1000, null, soon_ns));
    // Ours alone are over the limit: a rescan stops at the same place.
    try testing.expect(!watchLimitMayFit(50, 980, 1000, null, soon_ns));
    try testing.expect(watchLimitMayFit(50, 900, 1000, null, soon_ns));
    try testing.expect(watchLimitMayFit(50, 900, null, null, soon_ns));
    // The last one watched no more of them, under the same limit.
    try testing.expect(!watchLimitMayFit(50, 900, 1000, limit_attempt, soon_ns));
    try testing.expect(!watchLimitMayFit(60, 890, 1000, limit_attempt, soon_ns));
    var unreadable_limit = limit_attempt;
    unreadable_limit.max_user_watches = null;
    try testing.expect(!watchLimitMayFit(50, 900, null, unreadable_limit, soon_ns));
    // It watched more of them, or the limit was raised since (MYP-764).
    try testing.expect(watchLimitMayFit(20, 930, 1000, limit_attempt, soon_ns));
    try testing.expect(watchLimitMayFit(50, 900, 4000, limit_attempt, soon_ns));
    try testing.expect(watchLimitMayFit(50, 900, null, limit_attempt, soon_ns));
    // Other programs may let their watches go later: the veto runs out.
    try testing.expect(!watchLimitMayFit(50, 900, 1000, limit_attempt, at_ns + min_ns - 1));
    try testing.expect(watchLimitMayFit(50, 900, 1000, limit_attempt, at_ns + min_ns));
    try testing.expect(watchLimitMayFit(60, 890, 1000, limit_attempt, at_ns + min_ns));
    // But never past ours not fitting at all.
    try testing.expect(!watchLimitMayFit(50, 980, 1000, limit_attempt, at_ns + min_ns));
}

test "service: each watch-limit attempt that changed nothing waits twice as long, up to a cap (#80)" {
    const min_ns = watch_limit_retry_min_ns;
    const first: WatchLimitAttempt = .next(null, 50, 1000, 0);
    try testing.expectEqual(min_ns, first.wait_ns);
    // Its wait ran out with as many unwatched: the next one waits longer.
    const second: WatchLimitAttempt = .next(first, 50, 1000, min_ns);
    try testing.expectEqual(2 * min_ns, second.wait_ns);
    try testing.expectEqual(min_ns, second.at_ns);
    try testing.expect(!watchLimitMayFit(50, 900, 1000, second, min_ns + min_ns));
    try testing.expect(watchLimitMayFit(50, 900, 1000, second, min_ns + 2 * min_ns));
    var attempt = second;
    for (0..20) |_| attempt = .next(attempt, 50, 1000, attempt.at_ns + attempt.wait_ns);
    try testing.expectEqual(@as(u64, watch_limit_retry_max_ns), attempt.wait_ns);
    // Progress, or a changed limit, starts the wait over.
    try testing.expectEqual(min_ns, WatchLimitAttempt.next(attempt, 49, 1000, 0).wait_ns);
    try testing.expectEqual(min_ns, WatchLimitAttempt.next(attempt, 50, 2000, 0).wait_ns);
}

test "service: only a readable folder after a good rescan skips the rescan backoff (#80)" {
    try testing.expect(Recovery.dirs_readable.skipsBackoff(false));
    try testing.expect(!Recovery.dirs_readable.skipsBackoff(true));
    try testing.expect(!Recovery.watch_limit.skipsBackoff(false));
    try testing.expect(!Recovery.watch_limit.skipsBackoff(true));
    try testing.expect(!Recovery.none.skipsBackoff(false));
}

test "service: the watch-limit probe asks for one rescan, not one per probe (#80)" {
    const gpa = testing.allocator;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    var directory_buffer: paths.Buffer = undefined;
    const directory = try temporaryPath(&temporary, &directory_buffer);
    try makeDirectory(directory, "root");
    var root_buffer: paths.Buffer = undefined;
    const root = try std.mem.print(&root_buffer, "{s}/root", .{directory});
    var index_path_buffer: paths.Buffer = undefined;
    const index_path = try std.mem.print(&index_path_buffer, "{s}/files.idx", .{directory});
    const service = try Service.start(gpa, testing.io, root, index_path);
    defer service.shutdown();
    try settle(service);
    // This machine is at its own watch limit: nothing to tell.
    if (!service.watchFree()) return error.SkipZigTest;
    const watches = watches: {
        service.lock.lockSharedUncancelable(service.io);
        defer service.lock.unlockShared(service.io);
        break :watches service.live.watcher.count();
    };
    if (maxUserWatches()) |max| if (max < watches + 3) return error.SkipZigTest;

    // Due in an hour, and every probe waits an hour: the thread leaves it alone.
    const hour_ns = std.time.ns_per_hour;
    service.lock.lockUncancelable(service.io);
    service.live.watcher.unwatched = 3;
    service.live.limits.retry_dir_min_ns = hour_ns;
    service.live.limits.retry_dir_max_ns = hour_ns;
    service.retry_backoff_ns = hour_ns;
    service.next_retry_ns = sys.monotonicNs() + hour_ns;
    service.lock.unlock(service.io);
    defer {
        service.lock.lockUncancelable(service.io);
        service.live.watcher.unwatched = 0;
        service.lock.unlock(service.io);
    }

    try testing.expectEqual(Recovery.watch_limit, service.probeRetryDirs(gpa));
    // That rescan left as many unwatched: a free watch is no reason for another.
    try testing.expectEqual(Recovery.none, service.probeRetryDirs(gpa));
    try testing.expectEqual(Recovery.none, service.probeRetryDirs(gpa));

    // Until that attempt's wait runs out: then once more, and a wait again.
    // (The monotonic clock may start at boot: a wait of 1 ns from 0 is over.)
    service.watch_limit_attempt.?.at_ns = 0;
    service.watch_limit_attempt.?.wait_ns = 1;
    try testing.expectEqual(Recovery.watch_limit, service.probeRetryDirs(gpa));
    try testing.expectEqual(watch_limit_retry_min_ns, service.watch_limit_attempt.?.wait_ns);
    try testing.expectEqual(Recovery.none, service.probeRetryDirs(gpa));

    // Every folder got watched (the wait for events sees it), and later as
    // many went unwatched again: that is a new run into the limit.
    service.lock.lockUncancelable(service.io);
    service.live.watcher.unwatched = 0;
    service.lock.unlock(service.io);
    try testing.expectEqual(@as(i32, -1), service.retryWaitMs());
    try testing.expectEqual(@as(?WatchLimitAttempt, null), service.watch_limit_attempt);
    service.lock.lockUncancelable(service.io);
    service.live.watcher.unwatched = 3;
    service.lock.unlock(service.io);
    try testing.expectEqual(Recovery.watch_limit, service.probeRetryDirs(gpa));
    try testing.expectEqual(watch_limit_retry_min_ns, service.watch_limit_attempt.?.wait_ns);
}

test "service: a probe of unreadable folders that runs out of memory still waits" {
    const gpa = testing.allocator;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    var directory_buffer: paths.Buffer = undefined;
    const directory = try temporaryPath(&temporary, &directory_buffer);
    try makeDirectory(directory, "root");
    var root_buffer: paths.Buffer = undefined;
    const root = try std.mem.print(&root_buffer, "{s}/root", .{directory});
    var index_path_buffer: paths.Buffer = undefined;
    const index_path = try std.mem.print(&index_path_buffer, "{s}/files.idx", .{directory});
    const service = try Service.start(gpa, testing.io, root, index_path);
    defer service.shutdown();
    try settle(service);

    // Due in an hour: the thread leaves it alone meanwhile.
    const hour_ns = std.time.ns_per_hour;
    service.lock.lockUncancelable(service.io);
    try service.live.addRetryDir(root);
    service.retry_backoff_ns = 1 * std.time.ns_per_s;
    service.next_retry_ns = sys.monotonicNs() + hour_ns;
    service.lock.unlock(service.io);

    var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = 0 });
    try testing.expectEqual(Recovery.none, service.probeRetryDirs(failing.allocator()));
    try testing.expect(failing.has_induced_failure);
    // Waits twice as long as before, from now: not at once, again and again.
    service.lock.lockSharedUncancelable(service.io);
    defer service.lock.unlockShared(service.io);
    try testing.expectEqual(2 * std.time.ns_per_s, service.retry_backoff_ns);
    try testing.expect(service.next_retry_ns < sys.monotonicNs() + hour_ns / 2);
}
