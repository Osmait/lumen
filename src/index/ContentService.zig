//! Keeps the content index current in the background.
//!
//! Text changes far less often than names, so this does not watch files: it
//! lists them again (~150 ms with ripgrep) on start, every few minutes and
//! when the window opens, and compares (path, mtime, size, ctime) with the
//! index.
//! What changed is read again and added to the index (`content.update`);
//! the rest is not touched. Once removed versions or segments pile up, it
//! is rebuilt whole (~1.1 s and ~270 MB for 49 k files). Like the name
//! index, the saved file is mapped at start so search works from the first
//! millisecond.
//!
//! PDFs and Office documents are indexed through their extracted text,
//! kept in a cache (`TextCache.zig`): extraction (a child process per
//! file) happens once per version of a document.

const std = @import("std");
const paths = @import("paths.zig");
const assert = std.debug.assert;
const Io = std.Io;
const content = @import("content.zig");
const content_list = @import("content_list.zig");
const extract = @import("extract.zig");
const TextCache = @import("TextCache.zig");
const Pool = @import("Pool.zig");
const Service = @import("Service.zig");
const sys = @import("os");

const log = std.log.scoped(.content);

const ContentService = @This();

gpa: std.mem.Allocator,
io: Io,
root: []const u8,
cache_path: [:0]u8,
text_cache: TextCache,
search_pool: *Pool,
build_pool: *Pool,
options: Options,
lock: Io.RwLock = .init,
/// The index in use, swapped under `lock`. A search takes a reference
/// (`Shared.acquire`) and lets the lock go before it reads any file: the
/// swap no longer waits for a query's reads (up to `candidates_budget_max`
/// files), nor does every reader queued behind it (`status`, the next
/// query).
index: ?*Shared = null,
/// Incremented each time `index` is published (0 while none is ready).
version: std.atomic.Value(u64) = .init(0),
stop: std.atomic.Value(bool) = .init(false),
wake: std.atomic.Value(u32) = .init(0),
thread: ?std.Thread = null,
/// Written by the service thread, read by any thread (`status`).
counters: Counters = .{},
/// The service thread's own state, read and written without the lock.
worker: Worker,

pub const Options = struct {
    refresh_interval_ns: u64 = 5 * 60 * std.time.ns_per_s,
    /// Opening the window asks for a refresh, at most this often.
    poke_interval_ns_min: u64 = 30 * std.time.ns_per_s,
    /// Rebuilt whole instead of updated past this share of removed
    /// documents (in percent), or this many segments added by updates
    /// (those of the whole build do not count: a large corpus has more
    /// than this from the start, and rebuilding gives them back).
    removed_percent_max: u8 = 20,
    segments_max: usize = 32,
    /// The name index over the same root: while it saw no name change that
    /// could matter, a check only looks at the files already indexed
    /// (edits in place) instead of listing them all with ripgrep (~0.45 s
    /// of CPU for 49 k). When it is null, every check lists.
    names: ?*Service = null,
    /// Listed at least this often anyway (a .gitignore edited in place
    /// changes what is listed without a name change).
    list_interval_ns: u64 = 30 * 60 * std.time.ns_per_s,
    /// Called on the worker thread right after a new index is published, so
    /// the UI can re-run a visible query against the newer version.
    on_published: ?OnPublished = null,
    /// Minimum backoff between extraction retries for transient failures (doubles per try).
    extract_retry_backoff_ns: u64 = 5 * 60 * std.time.ns_per_s,
    /// Backoff before retrying extractions once writing the text cache
    /// failed (full, read-only, no access).
    cache_write_backoff_ns: u64 = 10 * 60 * std.time.ns_per_s,
    /// Backoff before reading again a file whose read failed otherwise than
    /// denied (`EIO`, `ENOKEY`, `EMFILE`; doubles per failure).
    read_retry_backoff_ns: u64 = 5 * 60 * std.time.ns_per_s,
};

pub const OnPublished = struct {
    callback: *const fn (?*anyopaque) void,
    context: ?*anyopaque = null,
};

const extracted_bytes_max = content.extracted_bytes_max;
/// `readText` reads a file this much at a time, counting lines as it goes.
const text_read_bytes = 16 * 1024;

/// What the service thread counts and times, for `lumen --stats` and for
/// tests (`checks` counts finished checks). Only the service thread writes
/// them; any thread reads them through `status`, so they are atomics.
pub const Counters = struct {
    building: std.atomic.Value(bool) = .init(false),
    builds: std.atomic.Value(u32) = .init(0),
    /// Of the builds, the ones that only added what changed.
    updates: std.atomic.Value(u32) = .init(0),
    /// Checks that listed every file (the others only looked at indexed
    /// ones).
    listings: std.atomic.Value(u32) = .init(0),
    checks: std.atomic.Value(u32) = .init(0),
    /// True when the latest full listing attempt failed.
    list_failed: std.atomic.Value(bool) = .init(false),
    /// Documents whose text was extracted (a child process each).
    extractions: std.atomic.Value(u32) = .init(0),
    /// When the last check started, for the rate limit of `poke`.
    check_ns_last: std.atomic.Value(u64) = .init(0),
    list_ns_last: std.atomic.Value(u64) = .init(0),
    /// The last check that looked at indexed files only.
    stat_ns_last: std.atomic.Value(u64) = .init(0),
    build_ns_last: std.atomic.Value(u64) = .init(0),
    extract_ns_last: std.atomic.Value(u64) = .init(0),
};

/// Maximum extraction attempts for a document whose tool keeps being killed
/// (`error.ToolKilled`: its CPU or memory limit) before caching an empty
/// marker until the document changes. A wall-clock `Timeout` never counts
/// for it: a loaded machine, not the document, which gets more time on
/// each attempt instead (`extract.wallMs`).
const extract_retries_max: u8 = 3;

const RetryEntry = struct {
    doc: content.DocIn,
    attempts: u8,
    /// Separate count of `error.ToolKilled` failures so transient `Timeout` or
    /// `ToolMissing` errors never trigger the permanent empty cache marker
    /// (MYP-755).
    kills: u8 = 0,
    next_retry_ns: u64,
    /// Its re-extraction failed (`Diff.reextract`): the document is still
    /// in the index, and is tried again through `reextract` while its text
    /// is missing, never added a second time.
    indexed: bool = false,
};

/// State only the service thread reads or writes, so it needs no lock and no
/// atomics. Every function that touches it asserts the thread
/// (`assertWorkerThread`).
const Worker = struct {
    /// The service thread, set by `run` before its first check.
    thread_id: ?std.Thread.Id = null,
    /// Mount points below the root that can hang a call (NFS, sshfs, FUSE),
    /// read at the start of each check (`refresh`), in its arena: documents
    /// there are neither listed nor stat'ed, so they leave the index and
    /// are never read or extracted.
    slow_mounts: []const []const u8 = &.{},
    /// `names.nameChanges()` when files were last listed.
    listed_name_changes: ?u64 = null,
    listed_at_ns: u64 = 0,
    /// The index in use could not be saved: retried on the next check even
    /// if nothing changed.
    unsaved: bool = false,
    /// Updating the index in use failed its checks (its file was written
    /// to by another process after it was mapped): the next build is whole,
    /// or every check would fail the same update again.
    rebuild_whole: bool = false,
    /// A modified non-indexed file or queue overflow required a full listing
    /// whose refresh has not finished yet; kept until `commitListing`.
    relist_pending: bool = false,
    /// Documents whose extraction failed in passing (a timeout, a missing
    /// tool, memory): left out of the index (or kept at their previously
    /// indexed version when `indexed` is true, e.g. re-extractions and
    /// replaced documents) with attempt counts and exponential backoff so a
    /// pathological file does not thrash forever. In `retry_arena`.
    retry: []RetryEntry = &.{},
    retry_arena: std.heap.ArenaAllocator,
    /// Monotonic deadline until which writing the text cache failed.
    cache_unwritable_until_ns: u64 = 0,
    /// Files the builds could not read (the index marks them removed), left
    /// out of what a listing adds while they stay as they were: one
    /// root-owned 0600 file under $HOME made every listing an update (two
    /// fsyncs, a new version, another removed row). A denied one waits for
    /// a change; one that failed otherwise (EIO on a bad sector, ENOKEY in a
    /// locked fscrypt folder, EMFILE) is read again after a backoff
    /// (`Unreadable.retry_at_ns`). Paths owned by `ContentService.gpa`.
    unreadable: std.ArrayList(Unreadable) = .empty,
    /// Modified files that made a check list every file and that the
    /// listing left out all the same (a .gitignore'd log a dev server
    /// appends to, a build's output): writing to them again does not list
    /// again (ripgrep, ~0.45 s of CPU each time). Forgotten once a listing
    /// has them. At most `unlisted_max`, paths owned by
    /// `ContentService.gpa`.
    unlisted: std.StringHashMapUnmanaged(void) = .empty,
};

/// The most modified-but-unlisted paths remembered (`Worker.unlisted`);
/// past it they are forgotten, and listed again once each.
const unlisted_max = 1024;

/// A file a build could not read, as it was then. For denied entries
/// (`retry_at_ns == null`), `(mode, uid, gid)` is tracked so content-only
/// writes to an unreadable log do not force repeated ripgrep listings and
/// failed reads until permissions or ownership change (MYP-754).
const Unreadable = struct {
    path: []const u8,
    mtime: i64,
    size: u64,
    ctime: i64,
    mode: u32 = 0,
    uid: u32 = 0,
    gid: u32 = 0,
    /// Null when the read was denied: left out until permissions/ownership change.
    /// Otherwise, read again once this monotonic time has passed (or the
    /// file changed): the error may have passed (EMFILE) or not (EIO).
    retry_at_ns: ?u64 = null,
    /// Reads of this version that failed otherwise than denied, which the
    /// backoff doubles with.
    attempts: u8 = 0,

    fn sameVersion(entry: Unreadable, doc: content.DocIn) bool {
        return entry.mtime == doc.mtime and entry.size == doc.size and entry.ctime == doc.ctime;
    }

    fn sameAccess(entry: Unreadable, path: []const u8) bool {
        if (entry.mode == 0) return false;
        const access = readAccess(path) orelse return false;
        return entry.mode == access.mode and entry.uid == access.uid and entry.gid == access.gid;
    }
};

const FileAccess = struct { mode: u32, uid: u32, gid: u32 };

fn readAccess(path: []const u8) ?FileAccess {
    var path_buf: paths.Buffer = undefined;
    const path_z = std.mem.printSentinel(&path_buf, "{s}", .{path}, 0) catch return null;
    var stx: std.os.linux.Statx = undefined;
    const result = std.os.linux.statx(
        std.os.linux.AT.FDCWD,
        path_z.ptr,
        std.os.linux.AT.SYMLINK_NOFOLLOW | std.os.linux.AT.NO_AUTOMOUNT,
        .{ .MODE = true, .UID = true, .GID = true },
        &stx,
    );
    if (std.os.linux.errno(result) != .SUCCESS) return null;
    return .{ .mode = stx.mode, .uid = stx.uid, .gid = stx.gid };
}

/// The documents a build could not read, by doc id (`content.TextReader`).
const ReadFailures = struct {
    /// `EACCES`, `EPERM`: until the file changes.
    denied: std.ArrayList(u32) = .empty,
    /// Any other error: maybe gone by the next read.
    unavailable: std.ArrayList(u32) = .empty,

    fn deinit(failures: *ReadFailures, gpa: std.mem.Allocator) void {
        failures.denied.deinit(gpa);
        failures.unavailable.deinit(gpa);
    }
};

/// The thread pools it borrows: they must outlive the service.
pub const Pools = struct { search: *Pool, build: *Pool };

pub const StartError = std.mem.Allocator.Error || std.Thread.SpawnError;

pub fn start(
    gpa: std.mem.Allocator,
    io: Io,
    root: []const u8,
    cache_dir: []const u8,
    pools: Pools,
) StartError!*ContentService {
    return startWith(gpa, io, root, cache_dir, pools, .{});
}

/// Starts the background thread. Borrows the pools, which must outlive it.
/// Thread-safe once started.
pub fn startWith(
    gpa: std.mem.Allocator,
    io: Io,
    root: []const u8,
    cache_dir: []const u8,
    pools: Pools,
    options: Options,
) StartError!*ContentService {
    const service = try gpa.create(ContentService);
    errdefer gpa.destroy(service);
    const root_copy = try gpa.dupe(u8, root);
    errdefer gpa.free(root_copy);
    const cache_path = try gpa.printSentinel("{s}/content.idx", .{cache_dir}, 0);
    errdefer gpa.free(cache_path);
    var text_cache: TextCache = try .init(gpa, cache_dir);
    errdefer text_cache.deinit(gpa);
    service.* = .{
        .gpa = gpa,
        .io = io,
        .root = root_copy,
        .cache_path = cache_path,
        .text_cache = text_cache,
        .search_pool = pools.search,
        .build_pool = pools.build,
        .options = options,
        .worker = .{ .retry_arena = .init(gpa) },
    };
    // Older versions made it 0755: the cache holds the text of the user's
    // documents, so close it before anything else.
    sys.makePrivate(cache_dir);
    // Absent or unreadable: built from scratch by the first refresh.
    if (content.Index.open(service.cache_path)) |opened| {
        // Out of memory: built from scratch, as if there were none.
        if (Shared.create(gpa, opened, 1) catch null) |shared| {
            service.index = shared;
            service.version.store(1, .release);
        }
    } else |_| {}
    errdefer if (service.index) |shared| shared.release();
    service.thread = try std.Thread.spawn(.{}, run, .{service});
    // A thread without a name works the same; only `top` shows it.
    service.thread.?.setName(io, "lm-content") catch {};
    return service;
}

pub fn shutdown(service: *ContentService) void {
    service.stop.store(true, .release);
    service.poke();
    if (service.thread) |thread| thread.join();
    if (service.index) |shared| shared.release();
    service.worker.retry_arena.deinit();
    for (service.worker.unreadable.items) |entry| service.gpa.free(entry.path);
    service.worker.unreadable.deinit(service.gpa);
    service.forgetUnlisted();
    service.worker.unlisted.deinit(service.gpa);
    service.gpa.free(service.root);
    service.gpa.free(service.cache_path);
    service.text_cache.deinit(service.gpa);
    service.gpa.destroy(service);
}

/// An index and the references to it: the service's own, and one per
/// search reading it. The last one let go frees it.
const Shared = struct {
    index: content.Index,
    version: std.atomic.Value(u64),
    gpa: std.mem.Allocator,
    refs: std.atomic.Value(u32) = .init(1),

    /// Takes `index`; on error it is freed.
    fn create(
        gpa: std.mem.Allocator,
        index: content.Index,
        version: u64,
    ) std.mem.Allocator.Error!*Shared {
        const shared = gpa.create(Shared) catch |err| {
            var dropped = index;
            dropped.deinit(gpa);
            return err;
        };
        shared.* = .{ .index = index, .version = .init(version), .gpa = gpa };
        return shared;
    }

    /// Under `ContentService.lock` (shared at least): the index cannot be
    /// swapped and let go meanwhile.
    fn acquire(shared: *Shared) void {
        const before = shared.refs.fetchAdd(1, .monotonic);
        assert(before > 0);
    }

    fn release(shared: *Shared) void {
        const before = shared.refs.fetchSub(1, .acq_rel);
        assert(before > 0);
        if (before != 1) return;
        const gpa = shared.gpa;
        shared.index.deinit(gpa);
        gpa.destroy(shared);
    }
};

/// The index in use, for the service thread (the only one that swaps it)
/// or under `lock`.
fn current(service: *const ContentService) ?*content.Index {
    const shared = service.index orelse return null;
    return &shared.index;
}

/// The current index version (0 when no index is ready yet). Thread-safe.
pub fn indexVersion(service: *const ContentService) u64 {
    return service.version.load(.acquire);
}

/// The window opened: check for changes soon (rate-limited).
pub fn poke(service: *ContentService) void {
    _ = service.wake.fetchAdd(1, .release);
    service.io.futexWake(u32, &service.wake.raw, 1);
}

pub const Status = struct {
    docs: usize,
    building: bool,
    ready: bool,
    extracted: usize = 0,
    segments: usize = 0,
    index_bytes: usize = 0,
    builds: u32 = 0,
    updates: u32 = 0,
    listings: u32 = 0,
    checks: u32 = 0,
    list_failed: bool = false,
    /// Documents whose text was extracted (a child process each).
    extractions: u32 = 0,
    list_ns_last: u64 = 0,
    stat_ns_last: u64 = 0,
    build_ns_last: u64 = 0,
    extract_ns_last: u64 = 0,
};

pub fn status(service: *ContentService) Status {
    service.lock.lockSharedUncancelable(service.io);
    defer service.lock.unlockShared(service.io);
    const index: ?*const content.Index = service.current();
    return .{
        .docs = if (index) |present| present.live() else 0,
        .building = service.counters.building.load(.acquire),
        .ready = index != null,
        .extracted = if (index) |present| present.extractedCount() else 0,
        .segments = if (index) |present| present.segments_count else 0,
        .index_bytes = if (index) |present| present.bytes.len else 0,
        .builds = service.counters.builds.load(.acquire),
        .updates = service.counters.updates.load(.acquire),
        .listings = service.counters.listings.load(.acquire),
        .checks = service.counters.checks.load(.acquire),
        .list_failed = service.counters.list_failed.load(.acquire),
        .extractions = service.counters.extractions.load(.acquire),
        .list_ns_last = service.counters.list_ns_last.load(.monotonic),
        .stat_ns_last = service.counters.stat_ns_last.load(.monotonic),
        .build_ns_last = service.counters.build_ns_last.load(.monotonic),
        .extract_ns_last = service.counters.extract_ns_last.load(.monotonic),
    };
}

pub const Hit = struct {
    path: []const u8,
    line: u32,
    count: u32,
    snippet: []const u8,
    mtime: i64,
    size: u64,
    extracted: bool,
};

/// Files whose text contains every word of `query` (3+ letters needed).
/// Everything returned lives in `arena`.
pub fn search(
    service: *ContentService,
    arena: std.mem.Allocator,
    query: []const u8,
    limit: usize,
    out: *std.ArrayList(Hit),
) std.mem.Allocator.Error!void {
    _ = try service.searchUntil(arena, query, limit, null, out);
}

/// `search`, cut short once `stop` is set (a newer query waits): reading
/// files to verify them stops at the next one, and the hits found so far
/// are returned. Until then it holds the search pool and the index.
/// Returns the index version searched (0 when no index is ready yet).
pub fn searchUntil(
    service: *ContentService,
    arena: std.mem.Allocator,
    query: []const u8,
    limit: usize,
    stop: ?*const std.atomic.Value(bool),
    out: *std.ArrayList(Hit),
) std.mem.Allocator.Error!u64 {
    return service.searchUntilWith(arena, query, limit, stop, null, out);
}

/// Like `searchUntil`, also reporting whether `candidates_budget_max` stopped
/// verification while matching or higher-scoring candidates may still remain.
pub fn searchUntilWith(
    service: *ContentService,
    arena: std.mem.Allocator,
    query: []const u8,
    limit: usize,
    stop: ?*const std.atomic.Value(bool),
    truncated_out: ?*bool,
    out: *std.ArrayList(Hit),
) std.mem.Allocator.Error!u64 {
    if (truncated_out) |flag| flag.* = false;
    out.clearRetainingCapacity();
    // A reference, not the lock, keeps the index while files are read.
    const shared, const version = blk: {
        service.lock.lockSharedUncancelable(service.io);
        defer service.lock.unlockShared(service.io);
        const shared = service.index orelse return 0;
        const version = shared.version.load(.acquire);
        shared.acquire();
        break :blk .{ shared, version };
    };
    defer shared.release();
    const index = &shared.index;
    var matches: std.ArrayList(content.Match) = .empty;
    try content.search(
        index,
        service.gpa,
        arena,
        service.search_pool,
        query,
        .{
            .limit = limit,
            .text_path = pathOf,
            .text_context = service,
            .stop = stop,
            .truncated = truncated_out,
        },
        &matches,
    );
    for (matches.items) |match| try out.append(arena, .{
        .path = try arena.dupe(u8, index.path(match.doc)),
        .line = match.line,
        .count = match.count,
        .snippet = match.snippet,
        .mtime = index.mtimes[match.doc],
        .size = index.sizes[match.doc],
        .extracted = index.sources[match.doc] == @backingInt(content.Source.extracted),
    });
    return version;
}

/// The file holding a document's text, for verification (see PathFn).
fn pathOf(context: *anyopaque, doc: content.DocIn, path_buffer: []u8) ?[:0]const u8 {
    const service: *ContentService = @ptrCast(@alignCast(context));
    switch (doc.source) {
        .plain => return std.mem.printSentinel(path_buffer, "{s}", .{doc.path}, 0) catch null,
        .extracted => return service.text_cache.path(path_buffer, doc),
    }
}

/// The first `lines` lines of a hit's text (for the preview), in `arena`;
/// null if it cannot be read. Reads no further than that: the preview runs
/// on the UI thread, and a match near the top of a 4 MB extraction needs a
/// few KB of it. `mtime` and `size` are the document's as the hit has them
/// (`Hit.mtime`, `Hit.size`): they key the text cache, and taking them from
/// the hit spares the UI thread a stat.
pub fn readText(
    service: *ContentService,
    arena: std.mem.Allocator,
    path: []const u8,
    mtime: i64,
    size: u64,
    source: content.Source,
    lines: u32,
) ?[]const u8 {
    var path_buffer: paths.Buffer = undefined;
    const doc_path = std.mem.printSentinel(&path_buffer, "{s}", .{path}, 0) catch return null;
    var text_path_buffer: paths.Buffer = undefined;
    const text_path: [:0]const u8 = if (source == .extracted)
        service.text_cache.path(&text_path_buffer, .{
            .path = path,
            .mtime = mtime,
            .size = size,
            .source = .extracted,
        }) orelse return null
    else
        doc_path;
    const fd = sys.openRegular(text_path) catch return null;
    defer sys.close(fd);
    const text_bytes_max: usize = switch (source) {
        .plain => content.text_bytes_max,
        .extracted => extracted_bytes_max,
    };
    var text: std.ArrayList(u8) = .empty;
    var lines_seen: u32 = 0;
    while (text.items.len < text_bytes_max and lines_seen < lines) {
        text.ensureUnusedCapacity(arena, text_read_bytes) catch return null;
        const spare = text.unusedCapacitySlice();
        const bytes_wanted = @min(spare.len, text_bytes_max - text.items.len);
        const bytes_read = std.os.linux.read(fd, spare.ptr, bytes_wanted);
        switch (std.os.linux.errno(bytes_read)) {
            .SUCCESS => if (bytes_read == 0) break,
            .INTR => continue,
            else => break,
        }
        lines_seen += @intCast(std.mem.count(u8, spare[0..bytes_read], "\n"));
        text.items.len += bytes_read;
    }
    return text.items;
}

/// Text of a document: the file itself, or its cached extraction.
fn textOf(
    context: *anyopaque,
    doc: content.DocIn,
    text: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
) std.mem.Allocator.Error!content.ReadOutcome {
    const service: *ContentService = @ptrCast(@alignCast(context));
    return switch (doc.source) {
        .plain => content.readPlain(gpa, doc.path, text),
        .extracted => service.text_cache.read(gpa, doc, text),
    };
}

/// How many bytes the cached text of an extracted document has (0: none
/// yet), so that building reads no more of them at once than memory allows.
fn cachedTextBytes(context: *anyopaque, doc: content.DocIn) u64 {
    const service: *ContentService = @ptrCast(@alignCast(context));
    return service.text_cache.size(doc);
}

/// What `extractMissing` leaves: the documents to index, and those to try
/// again at the next check.
const ExtractOutcome = struct {
    docs: []content.DocIn,
    retry: []RetryEntry,
};

/// `RetryEntry`s by document version, in a check's arena: looked up for
/// every document missing its text, a linear search was O(documents *
/// retries), ~10^8 comparisons with thousands of PDFs and no pdftotext.
const PriorRetries = std.HashMapUnmanaged(
    TextCache.Version,
    RetryEntry,
    TextCache.Version.Context,
    std.hash_map.default_max_load_percentage,
);

/// The first entry of `retry` for each version (what a linear search
/// found); null when out of memory.
fn priorRetries(arena: std.mem.Allocator, retry: []const RetryEntry) ?PriorRetries {
    var prior: PriorRetries = .empty;
    prior.ensureTotalCapacity(arena, @intCast(retry.len)) catch return null;
    for (retry) |entry| {
        const slot = prior.getOrPutAssumeCapacity(.of(entry.doc));
        if (!slot.found_existing) slot.value_ptr.* = entry;
    }
    return prior;
}

/// Extracts what is missing from the text cache, on the background pool
/// (a PDF takes 10-40 ms, a whole book up to ~0.7 s). Documents that cannot
/// be extracted (a corrupt file, or repeatedly hitting ToolKilled)
/// get an empty cache file so they do not thrash every refresh. Unwritable
/// caches (full, read-only, no access) pause extraction for `cache_write_backoff_ns`.
/// `indexed`: `docs` are in the index already (`Diff.reextract`), which
/// the retry entries left say (`RetryEntry.indexed`). The documents in
/// `replaced` are extracted again though a text is cached under their key:
/// it is the text of the file they replaced.
fn extractMissing(
    service: *ContentService,
    arena: std.mem.Allocator,
    docs: []content.DocIn,
    indexed: bool,
    replaced: ?*const Replaced,
) ?ExtractOutcome {
    const now_ns = sys.monotonicNs();
    const cache_blocked = now_ns < service.worker.cache_unwritable_until_ns;
    var missing: std.ArrayList(usize) = .empty;
    var prev_attempts: std.ArrayList(u8) = .empty;
    var prev_kills: std.ArrayList(u8) = .empty;
    var deferred: std.ArrayList(RetryEntry) = .empty;
    var deferred_indices: std.ArrayList(usize) = .empty;
    var path_buffer: paths.Buffer = undefined;
    const prior_retries = priorRetries(arena, service.worker.retry) orelse {
        log.warn("extracting documents: out of memory", .{});
        return null;
    };
    for (docs, 0..) |doc, doc_index| {
        if (doc.source != .extracted) continue;
        const text_path = service.text_cache.path(&path_buffer, doc) orelse continue;
        const is_replaced = if (replaced) |by_path| by_path.contains(doc.path) else false;
        if (!is_replaced) {
            if (sys.exists(text_path)) continue;
            // Cached by an older version under another name: renamed, not
            // extracted again (an upgrade found no index to sweep by).
            if (service.text_cache.adoptLegacy(doc)) continue;
        }
        // A file that replaced the one that failed under the same key (only
        // its ctime differs) starts with no attempts and no backoff.
        const prior_any = prior_retries.get(.of(doc));
        const same_file = prior_any != null and prior_any.?.doc.ctime == doc.ctime;
        const prior = if (same_file) prior_any else null;
        const attempts: u8 = if (prior) |p| p.attempts else 0;
        const kills: u8 = if (prior) |p| p.kills else 0;
        const waiting_backoff = prior != null and now_ns < prior.?.next_retry_ns;
        if (cache_blocked or waiting_backoff) {
            const wait_until = if (waiting_backoff)
                prior.?.next_retry_ns
            else
                service.worker.cache_unwritable_until_ns;
            deferred.append(arena, .{
                .doc = doc,
                .attempts = attempts,
                .kills = kills,
                .next_retry_ns = wait_until,
            }) catch {
                log.warn("extracting documents: out of memory", .{});
                return null;
            };
            deferred_indices.append(arena, doc_index) catch {
                log.warn("extracting documents: out of memory", .{});
                return null;
            };
            continue;
        }
        missing.append(arena, doc_index) catch {
            log.warn("extracting documents: out of memory", .{});
            return null;
        };
        prev_attempts.append(arena, attempts) catch {
            log.warn("extracting documents: out of memory", .{});
            return null;
        };
        prev_kills.append(arena, kills) catch {
            log.warn("extracting documents: out of memory", .{});
            return null;
        };
    }
    if (missing.items.len == 0 and deferred.items.len == 0) {
        return .{ .docs = docs, .retry = &.{} };
    }
    const failed = arena.alloc(?ExtractContext.Failure, missing.items.len) catch {
        log.warn("extracting documents: out of memory", .{});
        return null;
    };
    @memset(failed, null);
    if (missing.items.len > 0) {
        service.text_cache.ensureDirectory();
        var context: ExtractContext = .{
            .service = service,
            .docs = docs,
            .missing = missing.items,
            .attempts = prev_attempts.items,
            .failed = failed,
        };
        service.build_pool.run(missing.items.len, &context, ExtractContext.extractOne);
        if (service.stop.load(.acquire)) return null;
    }
    const finished_ns = if (missing.items.len > 0) sys.monotonicNs() else now_ns;
    const outcome = service.leaveOut(
        arena,
        docs,
        missing.items,
        prev_attempts.items,
        prev_kills.items,
        failed,
        deferred.items,
        deferred_indices.items,
        finished_ns,
    ) orelse return null;
    for (outcome.retry) |*entry| entry.indexed = indexed;
    return outcome;
}

/// What the build pool's workers share while `extractMissing` runs.
const ExtractContext = struct {
    const Failure = struct { err: anyerror, cache_write: bool = false };

    service: *ContentService,
    docs: []const content.DocIn,
    /// Positions in `docs` of the documents to extract.
    missing: []const usize,
    /// One per `missing`: how many times its extraction failed before.
    attempts: []const u8,
    /// One per `missing`: set when extracting or caching failed.
    failed: []?Failure,
    cache_unwritable: std.atomic.Value(bool) = .init(false),

    fn extractOne(context: *ExtractContext, missing_index: usize) void {
        const service = context.service;
        if (service.stop.load(.acquire)) return;
        if (context.cache_unwritable.load(.acquire)) {
            context.failed[missing_index] = .{ .err = error.NoSpace, .cache_write = true };
            return;
        }
        const doc = context.docs[context.missing[missing_index]];
        var text_path_buffer: paths.Buffer = undefined;
        var source_path_buffer: paths.Buffer = undefined;
        const text_path = service.text_cache.path(&text_path_buffer, doc) orelse return;
        const kind = extract.kindOf(doc.path) orelse return;
        const source_path = std.mem.printSentinel(
            &source_path_buffer,
            "{s}",
            .{doc.path},
            0,
        ) catch return;
        const text = extract.extractText(
            service.gpa,
            service.io,
            source_path,
            kind,
            extracted_bytes_max,
            &service.stop,
            extract.wallMs(context.attempts[missing_index]),
        ) catch |err| switch (err) {
            // For good: an empty text, so that it is not tried again until
            // the document changes. Do not cache "" on NotFound/NotRegular
            // (a renamed folder would otherwise adopt that 0-byte marker on
            // the next check and leave the document empty forever, MYP-776).
            error.ToolFailed => "",
            else => {
                context.failed[missing_index] = .{ .err = err };
                return;
            },
        };
        defer if (text.len > 0) service.gpa.free(text);
        sys.writeFileAtomic(text_path, text) catch |err| {
            log.warn("caching text of {s}: {t}", .{ doc.path, err });
            // The same folder and names for every document: the next
            // write would fail as well (full, read-only, gone).
            context.cache_unwritable.store(true, .release);
            context.failed[missing_index] = .{ .err = err, .cache_write = true };
            return;
        };
        _ = service.counters.extractions.fetchAdd(1, .release);
    }
};

/// Drops failed/deferred documents from `docs` (unless permanently marked
/// empty after `extract_retries_max`) and produces updated `RetryEntry` rows.
fn leaveOut(
    service: *ContentService,
    arena: std.mem.Allocator,
    docs: []content.DocIn,
    missing: []const usize,
    prev_attempts: []const u8,
    prev_kills: []const u8,
    failed: []const ?ExtractContext.Failure,
    deferred: []const RetryEntry,
    deferred_indices: []const usize,
    now_ns: u64,
) ?ExtractOutcome {
    service.assertWorkerThread();
    assert(missing.len == failed.len);
    assert(missing.len == prev_attempts.len);
    assert(missing.len == prev_kills.len);
    assert(deferred.len == deferred_indices.len);
    const dropped = arena.alloc(bool, docs.len) catch {
        logOutOfMemory("setting documents aside to retry");
        return null;
    };
    @memset(dropped, false);

    var retry: std.ArrayList(RetryEntry) = .empty;
    var failed_first: ?usize = null;
    var failed_new_count: usize = 0;
    var cache_path_buffer: paths.Buffer = undefined;

    for (failed, missing, prev_attempts, prev_kills, 0..) |maybe_failure, doc_index, prev, prev_kill, missing_index| {
        const failure = maybe_failure orelse continue;
        const doc = docs[doc_index];
        if (failure.err == error.NotFound or failure.err == error.NotRegular) {
            // Disappeared (e.g. folder renamed mid-extraction, MYP-776) or
            // no longer a regular file: drop without caching "" or retrying.
            dropped[doc_index] = true;
            continue;
        }
        if (failure.err == error.Cancelled) {
            dropped[doc_index] = true;
            retry.append(arena, .{
                .doc = doc,
                .attempts = prev,
                .kills = prev_kill,
                .next_retry_ns = now_ns,
            }) catch {
                logOutOfMemory("setting documents aside to retry");
                return null;
            };
            continue;
        }
        if (failure.cache_write) {
            service.worker.cache_unwritable_until_ns =
                now_ns +| service.options.cache_write_backoff_ns;
            dropped[doc_index] = true;
            failed_new_count += 1;
            if (failed_first == null) failed_first = missing_index;
            retry.append(arena, .{
                .doc = doc,
                .attempts = prev,
                .kills = prev_kill,
                .next_retry_ns = now_ns +| service.options.cache_write_backoff_ns,
            }) catch {
                logOutOfMemory("setting documents aside to retry");
                return null;
            };
            continue;
        }
        const next_attempts: u8 = prev +| 1;
        const next_kills: u8 = if (failure.err == error.ToolKilled) prev_kill +| 1 else prev_kill;
        // Only ToolKilled counts toward the permanent empty cap (MYP-755):
        // Timeout and ToolMissing reflect machine load or missing tools.
        const permanent_tool_fail = failure.err == error.ToolKilled and
            next_kills >= extract_retries_max;
        if (permanent_tool_fail) {
            if (service.text_cache.path(&cache_path_buffer, doc)) |text_path| {
                if (sys.writeFileAtomic(text_path, "")) |_| {
                    log.warn(
                        "extraction of {s} failed {d} times ({t}); caching empty until modified",
                        .{ doc.path, next_kills, failure.err },
                    );
                    continue;
                } else |_| {
                    service.worker.cache_unwritable_until_ns =
                        now_ns +| service.options.cache_write_backoff_ns;
                }
            }
        }
        dropped[doc_index] = true;
        failed_new_count += 1;
        if (failed_first == null) failed_first = missing_index;
        const shift: u3 = @intCast(@min(next_attempts - 1, 4));
        const delay = service.options.extract_retry_backoff_ns <<| shift;
        retry.append(arena, .{
            .doc = doc,
            .attempts = next_attempts,
            .kills = next_kills,
            .next_retry_ns = now_ns +| delay,
        }) catch {
            logOutOfMemory("setting documents aside to retry");
            return null;
        };
    }

    if (failed_first) |first| {
        if (failed_new_count + deferred.len != service.worker.retry.len) {
            log.warn(
                "extracting {d} documents failed for now ({s}: {t}), will retry",
                .{ failed_new_count, docs[missing[first]].path, failed[first].?.err },
            );
        }
    }

    for (deferred, deferred_indices) |entry, doc_index| {
        dropped[doc_index] = true;
        retry.append(arena, entry) catch {
            logOutOfMemory("setting documents aside to retry");
            return null;
        };
    }

    var kept_count: usize = 0;
    for (docs, dropped) |doc, doc_dropped| {
        if (doc_dropped) continue;
        docs[kept_count] = doc;
        kept_count += 1;
    }
    return .{ .docs = docs[0..kept_count], .retry = retry.items };
}

/// Persists the entries of `parts` in `worker.retry_arena` once a refresh
/// finishes, in place of the list before: each part is what the refresh
/// left of it (extracted again, or still waiting out its backoff,
/// `Diff.waiting`), so none is forgotten with its attempt count. Copied
/// into a new arena first: out of memory, the list before stays.
fn commitRetry(service: *ContentService, parts: []const []const RetryEntry) void {
    service.assertWorkerThread();
    var fresh_arena: std.heap.ArenaAllocator = .init(service.gpa);
    const copy = copyRetries(fresh_arena.allocator(), parts) catch {
        fresh_arena.deinit();
        logOutOfMemory("keeping the documents to retry");
        return;
    };
    service.worker.retry_arena.deinit();
    service.worker.retry_arena = fresh_arena;
    service.worker.retry = copy;
}

fn copyRetries(
    arena: std.mem.Allocator,
    parts: []const []const RetryEntry,
) std.mem.Allocator.Error![]RetryEntry {
    var count: usize = 0;
    for (parts) |entries| count += entries.len;
    const copy = try arena.alloc(RetryEntry, count);
    var next: usize = 0;
    for (parts) |entries| for (entries) |entry| {
        copy[next] = entry;
        copy[next].doc.path = try arena.dupe(u8, entry.doc.path);
        next += 1;
    };
    return copy;
}

fn logOutOfMemory(what: []const u8) void {
    log.warn("{s}: out of memory, tried again at the next check", .{what});
}

/// How the listed documents differ from the index: ids whose document
/// changed or is gone, documents to index (changed or new), and indexed
/// documents whose cached extracted text vanished and needs re-extraction.
const Diff = struct {
    gone: []u32,
    added: []content.DocIn,
    /// Unchanged indexed documents whose extracted text is missing from the
    /// cache. Once extracted again they are indexed again as well
    /// (`reindexReextracted`): the new text need not be the one their
    /// postings came from (`TextCache.retryFailed`, a cache key suffix
    /// bumped, an extractor upgraded before the cache was cleaned).
    reextract: []content.DocIn = &.{},
    /// One per `reextract`: its id in the index.
    reextract_ids: []const u32 = &.{},
    /// Documents to retry that still wait out their backoff, as they were
    /// (`indexedChanges`): kept for the next check.
    waiting: []const RetryEntry = &.{},
    /// Of `gone`, the ids whose document is in `added` again as another
    /// file under the same text cache key (`replacedUnderSameKey`).
    replaced: []const u32 = &.{},
    /// Phase 2 of the initial startup build (`publishReady`, MYP-738): segments
    /// produced here belong to the whole build, not incremental updates.
    initial_build: bool = false,
};

/// Called on the service thread, the only one that replaces the index, so
/// it can read it without the lock.
fn diff(
    service: *ContentService,
    arena: std.mem.Allocator,
    docs: []content.DocIn,
) std.mem.Allocator.Error!Diff {
    service.assertWorkerThread();
    const index = service.current() orelse return .{ .gone = &.{}, .added = docs };
    var ids: std.StringHashMapUnmanaged(u32) = .empty;
    try ids.ensureTotalCapacity(arena, @intCast(index.live()));
    for (0..index.docs_count) |doc_index| {
        const id: u32 = @intCast(doc_index);
        if (index.removed(id)) continue;
        try ids.put(arena, index.path(id), id);
    }
    var unreadable: std.StringHashMapUnmanaged(Unreadable) = .empty;
    for (service.worker.unreadable.items) |entry| try unreadable.put(arena, entry.path, entry);
    const now_ns = sys.monotonicNs();
    const seen = try arena.alloc(bool, index.docs_count);
    @memset(seen, false);
    var gone: std.ArrayList(u32) = .empty;
    var added: std.ArrayList(content.DocIn) = .empty;
    var reextract: std.ArrayList(content.DocIn) = .empty;
    var reextract_ids: std.ArrayList(u32) = .empty;
    var replaced: std.ArrayList(u32) = .empty;
    for (docs) |doc| {
        if (ids.get(doc.path)) |id| {
            seen[id] = true;
            if (unchanged(index, id, doc)) {
                if (doc.source == .extracted and !service.textCached(doc)) {
                    try reextract.append(arena, doc);
                    try reextract_ids.append(arena, id);
                }
                continue;
            }
            try gone.append(arena, id);
            if (replacedUnderSameKey(index.docIn(id), doc)) try replaced.append(arena, id);
        } else if (unreadable.get(doc.path)) |entry| {
            if (stillUnreadable(entry, doc, now_ns)) continue;
        }
        try added.append(arena, doc);
    }
    for (0..index.docs_count) |doc_index| {
        const id: u32 = @intCast(doc_index);
        if (index.removed(id)) continue;
        if (seen[id]) continue;
        try gone.append(arena, id);
    }
    return .{
        .gone = gone.items,
        .added = added.items,
        .reextract = reextract.items,
        .reextract_ids = reextract_ids.items,
        .replaced = replaced.items,
    };
}

/// Whether `doc` is the file a build could not read, unchanged since and
/// not due to be read again: reading it would fail again.
fn stillUnreadable(entry: Unreadable, doc: content.DocIn, now_ns: u64) bool {
    const retry_at_ns = entry.retry_at_ns orelse {
        // Denied: stay suppressed across content writes while mode/uid/gid
        // are unchanged (MYP-754).
        return entry.sameVersion(doc) or entry.sameAccess(doc.path);
    };
    if (!entry.sameVersion(doc)) return false;
    return now_ns < retry_at_ns;
}

/// Records the plain files the build of `input` could not read: denied
/// ones until they change, the others (`ReadFailures.unavailable`) until a
/// backoff that doubles each time the same version fails again. Without
/// it, a `.txt` on a bad sector was added by every listing: an update,
/// two fsyncs and another removed row each time.
fn commitUnreadable(
    service: *ContentService,
    arena: std.mem.Allocator,
    input: BuildInput,
    failures: *const ReadFailures,
) void {
    service.assertWorkerThread();
    const gpa = service.gpa;
    const added: []const content.DocIn, const first_id = switch (input) {
        .whole => |docs| .{ docs, 0 },
        .update => |changed| .{ changed.added, service.current().?.docs_count - changed.added.len },
    };
    const entries = &service.worker.unreadable;
    // The entries of the files read again, for their attempts. Out of
    // memory, one is forgotten: its backoff starts over, nothing worse.
    var read_again: std.StringHashMapUnmanaged(Unreadable) = .empty;
    defer {
        var dropped = read_again.valueIterator();
        while (dropped.next()) |entry| gpa.free(entry.path);
    }
    var kept_count: usize = 0;
    for (entries.items) |entry| {
        const is_read_again = input == .whole or for (added) |doc| {
            if (std.mem.eql(u8, doc.path, entry.path)) break true;
        } else false;
        if (is_read_again) {
            const slot = read_again.getOrPut(arena, entry.path) catch null;
            if (slot == null or slot.?.found_existing) {
                gpa.free(entry.path);
            } else {
                slot.?.value_ptr.* = entry;
            }
            continue;
        }
        entries.items[kept_count] = entry;
        kept_count += 1;
    }
    entries.shrinkRetainingCapacity(kept_count);
    for (failures.denied.items) |id| {
        assert(id >= first_id and id - first_id < added.len);
        const doc = added[id - first_id];
        if (doc.source == .extracted) continue;
        // Out of memory: read again by the next listing, nothing worse.
        service.addUnreadable(doc, null, 0) catch return;
    }
    const now_ns = sys.monotonicNs();
    for (failures.unavailable.items) |id| {
        assert(id >= first_id and id - first_id < added.len);
        const doc = added[id - first_id];
        // Its cached text could not be read: read again by the next listing.
        if (doc.source == .extracted) continue;
        const before = read_again.get(doc.path);
        const failed_before = before != null and before.?.retry_at_ns != null and
            before.?.sameVersion(doc);
        // Read before it was due (a whole build reads every file): that
        // failure does not count, the wait stays as it was.
        if (failed_before and now_ns < before.?.retry_at_ns.?) {
            service.addUnreadable(doc, before.?.retry_at_ns, before.?.attempts) catch return;
            continue;
        }
        const attempts: u8 = if (failed_before) before.?.attempts +| 1 else 1;
        const shift: u3 = @intCast(@min(attempts - 1, 4));
        const delay_ns = service.options.read_retry_backoff_ns <<| shift;
        service.addUnreadable(doc, now_ns +| delay_ns, attempts) catch return;
    }
}

fn addUnreadable(
    service: *ContentService,
    doc: content.DocIn,
    retry_at_ns: ?u64,
    attempts: u8,
) std.mem.Allocator.Error!void {
    const entries = &service.worker.unreadable;
    try entries.ensureUnusedCapacity(service.gpa, 1);
    const owned = try service.gpa.dupe(u8, doc.path);
    const access = if (retry_at_ns == null) readAccess(doc.path) else null;
    entries.appendAssumeCapacity(.{
        .path = owned,
        .mtime = doc.mtime,
        .size = doc.size,
        .ctime = doc.ctime,
        .mode = if (access) |a| a.mode else 0,
        .uid = if (access) |a| a.uid else 0,
        .gid = if (access) |a| a.gid else 0,
        .retry_at_ns = retry_at_ns,
        .attempts = attempts,
    });
}

/// Whether `doc` is the version of document `id` that the index holds.
fn unchanged(index: *const content.Index, id: u32, doc: content.DocIn) bool {
    if (index.mtimes[id] != doc.mtime) return false;
    if (index.sizes[id] != doc.size) return false;
    if (index.ctimes[id] != doc.ctime) return false;
    return index.sources[id] == @backingInt(doc.source);
}

/// Whether `doc` is another file than the version `indexed` was, under the
/// same text cache key (mtime and size): replaced by one that kept both,
/// which only its ctime tells (a `chmod` looks the same, and costs an
/// extraction). Its text is extracted again over the cached one
/// (`extractMissing`), which stays until then: deleted first, a failed
/// extraction took the document out of the search (`keepReplaced`).
fn replacedUnderSameKey(indexed: content.DocIn, doc: content.DocIn) bool {
    if (doc.source != .extracted or indexed.source != .extracted) return false;
    if (indexed.mtime != doc.mtime or indexed.size != doc.size) return false;
    return indexed.ctime != doc.ctime;
}

const ListingStamp = struct {
    name_changes: ?u64,
    listed_at_ns: u64,
};

/// Every file to index, listed by ripgrep; `name_changes` is what the name
/// index said before listing, so a change during the listing lists again
/// next time. Recorded in `listed` and committed to `worker` only once the
/// refresh succeeds.
fn listAll(
    service: *ContentService,
    arena: std.mem.Allocator,
    name_changes: ?u64,
    listed: *?ListingStamp,
) ?[]content.DocIn {
    service.assertWorkerThread();
    const start_ns = sys.monotonicNs();
    const docs = content_list.list(arena, service.gpa, service.io, service.root, .{
        .documents = true,
        .stop = &service.stop,
        .not_under = service.worker.slow_mounts,
    }) catch |err| {
        if (err != error.Canceled) {
            log.warn("listing files: {t}", .{err});
            service.counters.list_failed.store(true, .release);
        }
        return null;
    };
    service.counters.list_failed.store(false, .release);
    service.counters.list_ns_last.store(sys.monotonicNs() - start_ns, .monotonic);
    _ = service.counters.listings.fetchAdd(1, .release);
    listed.* = .{ .name_changes = name_changes, .listed_at_ns = start_ns };
    return docs;
}

fn commitListing(service: *ContentService, listed: ?ListingStamp) void {
    service.assertWorkerThread();
    const stamp = listed orelse return;
    service.worker.listed_name_changes = stamp.name_changes;
    service.worker.listed_at_ns = stamp.listed_at_ns;
    service.worker.relist_pending = false;
}

/// Changes to the files already indexed, without listing: edits in place
/// (mtime, size), and files gone or out of bounds; and the documents to
/// retry. New files need a name change, which makes the next check list.
/// Paths point into the index, which outlives the refresh, or `arena`.
fn indexedChanges(
    service: *ContentService,
    arena: std.mem.Allocator,
) std.mem.Allocator.Error!Diff {
    service.assertWorkerThread();
    const index = service.current().?;
    var gone: std.ArrayList(u32) = .empty;
    var added: std.ArrayList(content.DocIn) = .empty;
    var reextract: std.ArrayList(content.DocIn) = .empty;
    var reextract_ids: std.ArrayList(u32) = .empty;
    var replaced: std.ArrayList(u32) = .empty;
    var path_buffer: paths.Buffer = undefined;
    for (0..index.docs_count) |doc_index| {
        const id: u32 = @intCast(doc_index);
        if (index.removed(id)) continue;
        const doc = index.docIn(id);
        // On a mount that can hang: out of the index, without a stat.
        if (content_list.underAny(doc.path, service.worker.slow_mounts)) {
            try gone.append(arena, id);
            continue;
        }
        const path = std.mem.printSentinel(&path_buffer, "{s}", .{doc.path}, 0) catch continue;
        const stat_now = content_list.stat(path, switch (doc.source) {
            .extracted => .document,
            .plain => .text,
        });
        if (stat_now) |stat| {
            const same = stat.mtime == doc.mtime and
                stat.size == doc.size and
                stat.ctime == doc.ctime;
            // Its extracted text gone from the cache (a cleaner emptied it,
            // `retryFailed`, a cache key suffix bumped): extracted again,
            // then indexed again (`reindexReextracted`).
            if (same) {
                if (doc.source == .extracted and !service.textCached(doc)) {
                    try reextract.append(arena, .{
                        .path = try arena.dupe(u8, doc.path),
                        .mtime = doc.mtime,
                        .size = doc.size,
                        .source = doc.source,
                        .ctime = doc.ctime,
                    });
                    try reextract_ids.append(arena, id);
                }
                continue;
            }
        }
        try gone.append(arena, id);
        // Gone, or out of bounds now: only removed.
        const stat = stat_now orelse continue;
        const now: content.DocIn = .{
            .path = doc.path,
            .mtime = stat.mtime,
            .size = stat.size,
            .source = doc.source,
            .ctime = stat.ctime,
        };
        if (replacedUnderSameKey(doc, now)) try replaced.append(arena, id);
        try added.append(arena, now);
    }
    // Not in the index (`extractMissing` left them out): as they are now,
    // respecting retry backoff unless the file changed on disk.
    const now_ns = sys.monotonicNs();
    var waiting: std.ArrayList(RetryEntry) = .empty;
    for (service.worker.retry) |entry| {
        // Still in the index: back in `reextract` above while its text is
        // missing. Added as well, the path had two live documents.
        if (entry.indexed) continue;
        const doc = entry.doc;
        if (content_list.underAny(doc.path, service.worker.slow_mounts)) continue;
        const path = std.mem.printSentinel(&path_buffer, "{s}", .{doc.path}, 0) catch continue;
        const stat = content_list.stat(path, .document) orelse continue;
        const same_version = stat.mtime == doc.mtime and stat.size == doc.size;
        if (same_version and (now_ns < entry.next_retry_ns or
            now_ns < service.worker.cache_unwritable_until_ns))
        {
            try waiting.append(arena, entry);
            continue;
        }
        try added.append(arena, .{
            .path = try arena.dupe(u8, doc.path),
            .mtime = stat.mtime,
            .size = stat.size,
            .source = .extracted,
            .ctime = stat.ctime,
        });
    }
    return .{
        .gone = gone.items,
        .added = added.items,
        .reextract = reextract.items,
        .reextract_ids = reextract_ids.items,
        .waiting = waiting.items,
        .replaced = replaced.items,
    };
}

/// Whether the extracted text of `doc` is in the text cache.
fn textCached(service: *ContentService, doc: content.DocIn) bool {
    var text_path_buffer: paths.Buffer = undefined;
    const text_path = service.text_cache.path(&text_path_buffer, doc) orelse return false;
    return sys.exists(text_path);
}

/// The service thread is the only one that replaces the index and the only
/// one that touches `worker`: what it does without the lock relies on that.
fn assertWorkerThread(service: *const ContentService) void {
    assert(service.worker.thread_id.? == std.Thread.getCurrentId());
}

/// Mount points strictly below `root` that can hang a call, in `arena`;
/// none when they cannot be read. A root that is such a mount itself (a
/// home on NFS) is still indexed: leaving it out would leave nothing.
fn slowMountsBelow(arena: std.mem.Allocator, root: []const u8) []const []const u8 {
    const mounts = sys.slowMounts(arena, root) catch return &.{};
    var below: std.ArrayList([]const u8) = .empty;
    for (mounts) |mount| {
        if (std.mem.eql(
            u8,
            std.mem.trimEnd(u8, mount, "/"),
            std.mem.trimEnd(u8, root, "/"),
        )) continue;
        below.append(arena, mount) catch return below.items;
    }
    return below.items;
}

fn refresh(service: *ContentService) void {
    service.assertWorkerThread();
    service.counters.check_ns_last.store(sys.monotonicNs(), .release);
    // Counted when done, so `checks` going up means its result is visible.
    defer _ = service.counters.checks.fetchAdd(1, .release);
    var arena_state: std.heap.ArenaAllocator = .init(service.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    service.worker.slow_mounts = slowMountsBelow(arena, service.root);
    defer service.worker.slow_mounts = &.{};
    if (service.current()) |index| {
        if (index.damaged()) service.worker.rebuild_whole = true;
    }
    const name_changes = if (service.options.names) |names| names.nameChanges() else null;
    var docs: ?[]content.DocIn = null;
    var listed: ?ListingStamp = null;
    const changed = service.changes(arena, name_changes, &docs, &listed) orelse return;
    if (service.stop.load(.acquire)) return;
    // content.idx truncated under its mapping (it reads as zeros where it
    // lost pages): rebuilt whole, not updated.
    const damaged = if (service.current()) |index| index.damaged() else false;
    if (damaged) service.worker.rebuild_whole = true;
    if (service.index != null and
        !damaged and
        changed.gone.len == 0 and
        changed.added.len == 0 and
        changed.reextract.len == 0)
    {
        return service.finishUnbuilt(listed, null);
    }

    service.counters.building.store(true, .release);
    defer service.counters.building.store(false, .release);
    defer @import("root.zig").trimHeap();
    service.rebuild(arena, .{
        .changed = changed,
        .docs = docs,
        .listed = listed,
        .name_changes = name_changes,
    });
}

/// What a check found, for `rebuild`.
const Found = struct {
    changed: Diff,
    /// Every file, when the check listed them.
    docs: ?[]content.DocIn,
    listed: ?ListingStamp,
    name_changes: ?u64,
};

/// The part of a check that builds a new index from what it found:
/// extracts the texts missing, then updates the index or builds it whole.
fn rebuild(service: *ContentService, arena: std.mem.Allocator, found: Found) void {
    service.assertWorkerThread();
    var changed = found.changed;
    var docs = found.docs;
    var listed = found.listed;
    // Judged before the documents re-extracted join `gone` (below): after a
    // whole text cache was cleaned, this update may take out many rows, and
    // the garbage they leave makes the next check build whole.
    var whole = service.wantsWhole(changed);
    // A whole build indexes every file: they must be listed.
    if (whole and docs == null) {
        docs = service.listAll(arena, found.name_changes, &listed) orelse return;
        changed = service.diff(arena, docs.?) catch return logOutOfMemory("comparing the listing");
    }
    // The first build: what needs no extraction is searchable meanwhile.
    if (whole and service.index == null) {
        if (service.publishReady(arena, docs.?)) |pending| {
            whole = false;
            changed = .{ .gone = &.{}, .added = pending, .initial_build = true };
        }
    }
    service.adoptMoved(arena, changed);
    const replaced = service.replacedByPath(arena, changed.replaced) orelse return;
    const start_ns = sys.monotonicNs();
    const to_extract = if (whole) docs.? else changed.added;
    const extracted = service.extractMissing(arena, to_extract, false, &replaced) orelse return;
    const kept = service.keepReplaced(arena, &replaced, extracted, &changed, whole) orelse return;
    if (whole) docs = kept else changed.added = kept;
    // What failed to re-extract keeps its attempts and backoff, and stays
    // in the index as it was; what was extracted again is indexed again.
    var reextract_retry: []const RetryEntry = &.{};
    if (!whole and changed.reextract.len > 0) {
        // A copy: `extractMissing` compacts what it is given in place, and
        // `changed.reextract` must stay in step with `reextract_ids`.
        const to_reextract = arena.dupe(content.DocIn, changed.reextract) catch
            return logOutOfMemory("extracting documents again");
        const reextracted = service.extractMissing(arena, to_reextract, true, null) orelse
            return;
        reextract_retry = reextracted.retry;
        reindexReextracted(arena, &changed, reextracted.docs) catch
            return logOutOfMemory("indexing documents extracted again");
    }
    service.counters.extract_ns_last.store(sys.monotonicNs() - start_ns, .monotonic);
    if (service.stop.load(.acquire)) return;
    // A whole build listed every file: `changed.waiting` is empty and what
    // still waits is in `extracted.retry`.
    const retry = [_][]const RetryEntry{ extracted.retry, reextract_retry, changed.waiting };
    // Only documents to retry, which failed again.
    if (!whole and changed.gone.len == 0 and changed.added.len == 0) {
        return service.finishUnbuilt(listed, &retry);
    }
    const input: BuildInput = if (whole) .{ .whole = docs.? } else .{ .update = changed };
    if (!service.buildAndPublish(arena, input, changed, &retry)) return;
    service.commitListing(listed);
    // A whole build listed every file as well.
    if (listed != null) service.sweepText(.{ .delete = true });
}

/// Puts the unchanged documents whose text was extracted again through an
/// update (#77): `extracted` is what `extractMissing` left of a copy of
/// `changed.reextract`, in its order. Each is taken out under its id and
/// added back as it is, so its postings come from the text cached now,
/// not the one indexed before (none, after `TextCache.retryFailed`; the
/// text of an older extractor, after a cache key suffix was bumped). Its
/// text stays: `TextCache.dropStale` keeps the versions added again.
fn reindexReextracted(
    arena: std.mem.Allocator,
    changed: *Diff,
    extracted: []const content.DocIn,
) std.mem.Allocator.Error!void {
    assert(changed.reextract.len == changed.reextract_ids.len);
    if (extracted.len == 0) return;
    const gone = try arena.alloc(u32, changed.gone.len + extracted.len);
    const added = try arena.alloc(content.DocIn, changed.added.len + extracted.len);
    @memcpy(gone[0..changed.gone.len], changed.gone);
    @memcpy(added[0..changed.added.len], changed.added);
    var next: usize = 0;
    for (changed.reextract, changed.reextract_ids) |doc, id| {
        if (next == extracted.len) break;
        if (!std.mem.eql(u8, doc.path, extracted[next].path)) continue;
        gone[changed.gone.len + next] = id;
        added[changed.added.len + next] = extracted[next];
        next += 1;
    }
    assert(next == extracted.len);
    changed.gone = gone;
    changed.added = added;
}

/// The end of a check that built no index: what it listed and what is left
/// to retry (`retry`, when it extracted) are kept, and an index that could
/// not be saved before is saved.
fn finishUnbuilt(
    service: *ContentService,
    listed: ?ListingStamp,
    retry: ?[]const []const RetryEntry,
) void {
    service.commitListing(listed);
    if (retry) |parts| service.commitRetry(parts);
    if (service.worker.unsaved) service.retrySave();
    if (listed != null) service.sweepText(.{ .delete = true });
}

/// Builds the next index from `input` and puts it in use; false (logged)
/// when it could not be built. `changed` says which texts the documents
/// taken out leave behind (`TextCache.dropStale`). `retry`, when set,
/// becomes the list to retry (`commitRetry`).
fn buildAndPublish(
    service: *ContentService,
    arena: std.mem.Allocator,
    input: BuildInput,
    changed: Diff,
    retry: ?[]const []const RetryEntry,
) bool {
    const start_ns = sys.monotonicNs();
    var failures: ReadFailures = .{};
    defer failures.deinit(service.gpa);
    const built = service.buildNext(input, &failures) orelse return false;
    if (input == .whole) service.worker.rebuild_whole = false;
    const next_version = service.version.load(.monotonic) + 1;
    const fresh = Shared.create(service.gpa, built, next_version) catch {
        log.warn("building the content index: out of memory", .{});
        return false;
    };
    service.counters.build_ns_last.store(sys.monotonicNs() - start_ns, .monotonic);
    _ = service.counters.builds.fetchAdd(1, .release);
    if (input == .update) _ = service.counters.updates.fetchAdd(1, .release);

    const old = blk: {
        service.lock.lockUncancelable(service.io);
        defer service.lock.unlock(service.io);
        const old = service.index;
        service.index = fresh;
        service.version.store(next_version, .release);
        break :blk old;
    };
    // Before the old index goes: the paths of documents only stat'ed
    // (`indexedChanges`) point into it, and copying them after it was
    // unmapped read freed memory.
    if (retry) |parts| service.commitRetry(parts);
    service.commitUnreadable(arena, input, &failures);
    if (service.options.on_published) |hook| hook.callback(hook.context);
    if (old) |old_shared| {
        // The service's reference: a search still reading it keeps it
        // until it is done.
        service.text_cache.dropStale(service.gpa, &old_shared.index, changed.gone, changed.added);
        old_shared.release();
    }
    return true;
}

/// The first build, while documents wait for their text (a child process
/// each: minutes for a few thousand PDFs, with no result meanwhile, not
/// even from plain text): the others (plain text, texts cached already)
/// are indexed and published first. Returns the documents left, for the
/// caller to extract and add as an update; null when there is nothing to
/// split, or the build failed (the caller builds everything whole then).
fn publishReady(
    service: *ContentService,
    arena: std.mem.Allocator,
    docs: []const content.DocIn,
) ?[]content.DocIn {
    service.assertWorkerThread();
    assert(service.index == null);
    var ready: std.ArrayList(content.DocIn) = .empty;
    var pending: std.ArrayList(content.DocIn) = .empty;
    ready.ensureTotalCapacity(arena, docs.len) catch return null;
    pending.ensureTotalCapacity(arena, docs.len) catch return null;
    for (docs) |doc| {
        const has_text = doc.source == .plain or
            service.textCached(doc) or
            service.text_cache.adoptLegacy(doc);
        if (has_text) ready.appendAssumeCapacity(doc) else pending.appendAssumeCapacity(doc);
    }
    if (ready.items.len == 0 or pending.items.len == 0) return null;
    const nothing_taken_out: Diff = .{ .gone = &.{}, .added = &.{} };
    const input: BuildInput = .{ .whole = ready.items };
    if (!service.buildAndPublish(arena, input, nothing_taken_out, null)) return null;
    return pending.items;
}

/// `Diff.replaced` by path, for `extractMissing` and `keepReplaced`.
const Replaced = std.StringHashMapUnmanaged(u32);

/// Null when out of memory (logged).
fn replacedByPath(service: *ContentService, arena: std.mem.Allocator, ids: []const u32) ?Replaced {
    var replaced: Replaced = .empty;
    if (ids.len == 0) return replaced;
    const index = service.current().?;
    replaced.ensureTotalCapacity(arena, @intCast(ids.len)) catch {
        logOutOfMemory("comparing the documents");
        return null;
    };
    for (ids) |id| replaced.putAssumeCapacity(index.path(id), id);
    return replaced;
}

/// What `extractMissing` left out of the documents replaced under the same
/// text cache key (`replaced`): while the text of the version indexed is
/// still cached, that version stays in the index, under the ctime it has
/// there (so the next check tries again), rather than leave the search
/// until a retry works (a timeout on a busy machine, a full disk). Its
/// retry entry says it is indexed. Returns the documents to index (those
/// of `outcome`, and for a whole build these versions as well); null when
/// out of memory (logged).
fn keepReplaced(
    service: *ContentService,
    arena: std.mem.Allocator,
    replaced: *const Replaced,
    outcome: ExtractOutcome,
    changed: *Diff,
    whole: bool,
) ?[]content.DocIn {
    if (replaced.count() == 0) return outcome.docs;
    const index = service.current().?;
    var indexed: std.ArrayList(content.DocIn) = .empty;
    var indexed_ids: std.AutoHashMapUnmanaged(u32, void) = .empty;
    for (outcome.retry) |*entry| {
        const id = replaced.get(entry.doc.path) orelse continue;
        if (!service.textCached(entry.doc)) continue;
        entry.indexed = true;
        var version = entry.doc;
        version.ctime = index.ctimes[id];
        indexed.append(arena, version) catch return keepReplacedOutOfMemory();
        indexed_ids.put(arena, id, {}) catch return keepReplacedOutOfMemory();
    }
    if (indexed.items.len == 0) return outcome.docs;
    if (whole) {
        const docs_count = outcome.docs.len + indexed.items.len;
        const docs = arena.alloc(content.DocIn, docs_count) catch return keepReplacedOutOfMemory();
        @memcpy(docs[0..outcome.docs.len], outcome.docs);
        @memcpy(docs[outcome.docs.len..], indexed.items);
        return docs;
    }
    // An update: the version indexed is not taken out.
    var gone_count: usize = 0;
    for (changed.gone) |id| {
        if (indexed_ids.contains(id)) continue;
        changed.gone[gone_count] = id;
        gone_count += 1;
    }
    changed.gone = changed.gone[0..gone_count];
    return outcome.docs;
}

fn keepReplacedOutOfMemory() ?[]content.DocIn {
    logOutOfMemory("keeping the documents replaced");
    return null;
}

/// What a document taken out by a check could have moved to, by
/// `movedKey`.
const MovedFrom = struct {
    id: u32,
    gone_count: u32 = 1,
    added_count: u32 = 0,
};

/// The identity of a file version apart from its folder, in `arena`: what
/// each file keeps when its folder is renamed, its name included, and so
/// its kind of document (a `mv` of the file itself changes its ctime).
/// Files copied or unpacked together can share all of it, so a key is
/// only trusted when one document went and one came with it
/// (`adoptMoved`). Null when out of memory.
fn movedKey(arena: std.mem.Allocator, doc: content.DocIn) ?[]const u8 {
    const name_start = if (std.mem.findScalarLast(u8, doc.path, '/')) |slash| slash + 1 else 0;
    return std.fmt.allocPrint(arena, "{d}-{d}-{d}/{s}", .{
        doc.mtime,
        doc.size,
        doc.ctime,
        doc.path[name_start..],
    }) catch null;
}

/// Gives each document `changed` adds the text cached for one it takes
/// out that is the same file in another folder (`movedKey`): renaming a
/// folder of PDFs extracted every one of them again (~38 s for 274) and
/// deleted the texts it had (`dropStale`). A key more than one document
/// went or came with is left alone: two files of the same name, size and
/// times (copied with `cp -a` into two folders) could get each other's
/// text. Before `extractMissing`; out of memory, they are extracted again.
fn adoptMoved(service: *ContentService, arena: std.mem.Allocator, changed: Diff) void {
    service.assertWorkerThread();
    const index = service.current() orelse return;
    if (changed.gone.len == 0 or changed.added.len == 0) return;
    if (index.damaged()) return;
    var moved_from: std.StringHashMapUnmanaged(MovedFrom) = .empty;
    for (changed.gone) |id| {
        if (index.sources[id] != @backingInt(content.Source.extracted)) continue;
        const key = movedKey(arena, index.docIn(id)) orelse return;
        const slot = moved_from.getOrPut(arena, key) catch return;
        if (slot.found_existing) {
            slot.value_ptr.gone_count += 1;
        } else {
            slot.value_ptr.* = .{ .id = id };
        }
    }
    if (moved_from.count() == 0) return;
    // Keys of the added documents, in their order (null: not extracted).
    const added_keys = arena.alloc(?[]const u8, changed.added.len) catch return;
    for (changed.added, added_keys) |doc, *added_key| {
        added_key.* = null;
        if (doc.source != .extracted) continue;
        const key = movedKey(arena, doc) orelse return;
        const candidate = moved_from.getPtr(key) orelse continue;
        candidate.added_count += 1;
        added_key.* = key;
    }
    for (changed.added, added_keys) |doc, added_key| {
        const candidate = moved_from.get(added_key orelse continue).?;
        if (candidate.gone_count != 1 or candidate.added_count != 1) continue;
        const from = index.docIn(candidate.id);
        if (std.mem.eql(u8, from.path, doc.path)) continue;
        if (service.textCached(doc)) continue;
        _ = service.text_cache.adoptMoved(from, doc);
    }
}

/// What changed since the index was built: every file listed again (no
/// index yet, names created or removed, modified unindexed file became
/// eligible, or the listing is old), or only the indexed ones checked. A
/// listing is left in `docs`.
fn changes(
    service: *ContentService,
    arena: std.mem.Allocator,
    name_changes: ?u64,
    docs: *?[]content.DocIn,
    listed: *?ListingStamp,
) ?Diff {
    const start_ns = sys.monotonicNs();
    if (service.listingReason(name_changes, start_ns) != null) {
        if (service.options.names) |names| _ = names.takeModified(arena) catch {};
        if (service.listAll(arena, name_changes, listed)) |listed_docs| {
            docs.* = listed_docs;
            service.noteUnlisted(arena, listed_docs, &.{});
            return service.diff(arena, listed_docs) catch {
                logOutOfMemory("comparing the listing");
                return null;
            };
        }
        if (service.index == null or service.stop.load(.acquire)) return null;
        return service.indexedChanges(arena) catch {
            logOutOfMemory("checking the indexed files");
            return null;
        };
    }
    if (service.options.names) |names| {
        const modified = names.takeModified(arena) catch null;
        var relisted: std.ArrayList([]const u8) = .empty;
        if (modified != null and service.shouldRelistForModified(arena, modified.?, &relisted)) {
            service.worker.relist_pending = true;
            if (service.listAll(arena, name_changes, listed)) |listed_docs| {
                docs.* = listed_docs;
                service.noteUnlisted(arena, listed_docs, relisted.items);
                return service.diff(arena, listed_docs) catch {
                    logOutOfMemory("comparing the listing");
                    return null;
                };
            }
            if (service.stop.load(.acquire)) return null;
        }
    }
    const changed = service.indexedChanges(arena) catch {
        logOutOfMemory("checking the indexed files");
        return null;
    };
    service.counters.stat_ns_last.store(sys.monotonicNs() - start_ns, .monotonic);
    return changed;
}

/// True if an in-place modification queue overflowed or includes a file not
/// currently live in the index that is now eligible (e.g. a >1 MiB log file
/// truncated into indexable bounds), and that the last listing that it made
/// did not leave out (`Worker.unlisted`). Those files are put in `relisted`
/// (paths of `modified`), for `noteUnlisted`.
/// One pass over the documents for every modified path, as a set: a pass
/// per path was O(documents) each. Out of memory: true, as if overflowed.
fn shouldRelistForModified(
    service: *const ContentService,
    arena: std.mem.Allocator,
    modified: Service.Modified,
    relisted: *std.ArrayList([]const u8),
) bool {
    if (modified.overflow) return true;
    const index = service.current() orelse return true;
    if (modified.paths.len == 0) return false;
    // Not indexed (live) yet: what is left once the documents went by.
    var unindexed: std.StringHashMapUnmanaged(void) = .empty;
    unindexed.ensureTotalCapacity(arena, @intCast(modified.paths.len)) catch return true;
    for (modified.paths) |mod_path| unindexed.putAssumeCapacity(mod_path, {});
    for (0..index.docs_count) |doc_index| {
        if (unindexed.count() == 0) return false;
        const id: u32 = @intCast(doc_index);
        if (index.removed(id)) continue;
        _ = unindexed.remove(index.path(id));
    }
    var left = unindexed.keyIterator();
    while (left.next()) |mod_path| {
        if (service.worker.unlisted.contains(mod_path.*)) continue;
        if (service.isStillDenied(mod_path.*)) continue;
        if (!content_list.eligible(service.root, mod_path.*, service.worker.slow_mounts)) continue;
        relisted.append(arena, mod_path.*) catch return true;
    }
    return relisted.items.len > 0;
}

fn isStillDenied(service: *const ContentService, path: []const u8) bool {
    for (service.worker.unreadable.items) |entry| {
        if (entry.retry_at_ns != null) continue;
        if (!std.mem.eql(u8, entry.path, path)) continue;
        return entry.sameAccess(path);
    }
    return false;
}

/// After a listing, `docs`: remembers which of `relisted` (the modified
/// files that made it, `shouldRelistForModified`) it left out, and forgets
/// the files remembered before that it has now. Out of memory, nothing new
/// is remembered: they are listed again.
fn noteUnlisted(
    service: *ContentService,
    arena: std.mem.Allocator,
    docs: []const content.DocIn,
    relisted: []const []const u8,
) void {
    service.assertWorkerThread();
    const gpa = service.gpa;
    const unlisted = &service.worker.unlisted;
    if (relisted.len == 0 and unlisted.count() == 0) return;
    var wanted: std.StringHashMapUnmanaged(void) = .empty;
    wanted.ensureTotalCapacity(arena, @intCast(relisted.len)) catch return;
    for (relisted) |path| wanted.putAssumeCapacity(path, {});
    for (docs) |doc| {
        _ = wanted.remove(doc.path);
        if (unlisted.fetchRemove(doc.path)) |entry| gpa.free(entry.key);
    }
    var left = wanted.keyIterator();
    while (left.next()) |path| {
        if (unlisted.count() >= unlisted_max) service.forgetUnlisted();
        const owned = gpa.dupe(u8, path.*) catch return;
        const slot = unlisted.getOrPut(gpa, owned) catch {
            gpa.free(owned);
            return;
        };
        if (slot.found_existing) gpa.free(owned);
    }
}

fn forgetUnlisted(service: *ContentService) void {
    var paths_left = service.worker.unlisted.keyIterator();
    while (paths_left.next()) |path| service.gpa.free(path.*);
    service.worker.unlisted.clearRetainingCapacity();
}

/// Why every file must be listed again rather than only the indexed ones
/// looked at.
const ListingReason = enum {
    no_index,
    damaged,
    modified_relist,
    names_unknown,
    names_changed,
    listing_stale,
};

fn listingReason(
    service: *const ContentService,
    name_changes: ?u64,
    now_ns: u64,
) ?ListingReason {
    service.assertWorkerThread();
    const index = service.current() orelse return .no_index;
    if (index.damaged()) return .damaged;
    if (service.worker.relist_pending) return .modified_relist;
    const name_changes_now = name_changes orelse return .names_unknown;
    const name_changes_listed = service.worker.listed_name_changes orelse return .names_unknown;
    if (name_changes_now != name_changes_listed) return .names_changed;
    const listing_age_ns = now_ns - service.worker.listed_at_ns;
    if (listing_age_ns >= service.options.list_interval_ns) return .listing_stale;
    return null;
}

/// What updates may leave behind in the file (old doc tables, merged
/// segments) before the index is rebuilt whole, in percent of what is in use.
const garbage_percent_max = 30;

/// Whole when there is nothing to update, or when what updates leave
/// behind (removed versions, small segments, unused bytes) has piled up.
fn wantsWhole(service: *const ContentService, changed: Diff) bool {
    const index = service.current() orelse return true;
    if (service.worker.rebuild_whole) return true;
    return garbagePiledUp(index, changed, service.options);
}

fn garbagePiledUp(index: *const content.Index, changed: Diff, options: Options) bool {
    // Not the documents replaced under the same text cache key: while
    // extracting them again fails or waits, they stay as they are
    // (`keepReplaced`), and counted, a small index was rebuilt whole at
    // every check meanwhile.
    const gone_count = changed.gone.len -| changed.replaced.len;
    const removed_count = index.docs_removed_count + gone_count;
    const docs_count = index.docs_count + changed.added.len;
    if (removed_count * 100 > docs_count * options.removed_percent_max) return true;
    const segments_added = index.segments_count -| index.whole_segments_count;
    if (segments_added >= options.segments_max) return true;
    return @as(u128, index.bytes.len) * 100 >
        @as(u128, index.bytes_live) * (100 + garbage_percent_max);
}

/// What the next index is made from.
const BuildInput = union(enum) {
    /// Every document, indexed from scratch.
    whole: []const content.DocIn,
    /// The index in use, with the documents of `Diff.gone` taken out and
    /// those of `Diff.added` put in.
    update: Diff,
};

/// How `buildNext` gets the next index to the cache file.
const BuildStrategy = enum {
    /// Every document, into a new file.
    build_whole,
    /// Only what changed, after the file the index is mapped from.
    append_to_mapped_file,
    /// The index with what changed, into a new file: the index in use is
    /// not mapped from the file (it was built in memory, or not saved).
    rewrite_file,
};

fn buildStrategy(service: *const ContentService, input: BuildInput) BuildStrategy {
    service.assertWorkerThread();
    if (input == .whole) return .build_whole;
    const index = service.current().?;
    if (index.backing != .mapped) return .rewrite_file;
    if (service.worker.unsaved) return .rewrite_file;
    return .append_to_mapped_file;
}

/// The next index, from `input`. Written to the cache file as it grows and
/// served mapped (clean page cache, never the whole index in heap); an
/// update is appended to the file the index is mapped from, or the file
/// rewritten if it is not that one any more. When the file cannot be
/// written, built in memory instead. Null (logged) when it cannot be built.
fn buildNext(
    service: *ContentService,
    input: BuildInput,
    failures: *ReadFailures,
) ?content.Index {
    service.assertWorkerThread();
    if (input == .update) assert(service.index != null);
    const reader: content.TextReader = .{
        .read = textOf,
        .context = service,
        .extracted_bytes = cachedTextBytes,
        .stop = &service.stop,
        .denied = &failures.denied,
        .unavailable = &failures.unavailable,
        .count_as_whole = input == .update and input.update.initial_build,
    };
    if (std.mem.findScalarLast(u8, service.cache_path, '/')) |slash| {
        // The save below fails and says so; the index is served from memory.
        sys.mkdirP(service.cache_path[0..slash]) catch |err| {
            log.warn("{s}: {t}", .{ service.cache_path[0..slash], err });
        };
    }
    const strategy = service.buildStrategy(input);
    if (service.buildNextToFile(strategy, input, reader)) |fresh| {
        if (fresh.backing == .mapped) service.worker.unsaved = false;
        return fresh;
    } else |err| switch (err) {
        // Shutting down: the index on disk stays the last finished one.
        error.Cancelled => return null,
        error.OutOfMemory => {
            log.warn("building the content index: out of memory", .{});
            return null;
        },
        // Building it in memory instead would not make it smaller.
        error.IndexTooLarge => {
            log.err("building the content index: too many documents or paths for u32 ids", .{});
            return null;
        },
        // The index in use changed in its mapping since it was parsed
        // (`content.Index.segmentAt`): an update in memory would fail the
        // same way. Rebuilt whole on the next check.
        error.BadIndex => if (input == .update) {
            log.warn("updating the content index: its file changed underneath, rebuilding it", .{});
            service.worker.rebuild_whole = true;
            return null;
        } else {
            log.warn("writing the content index: {t}", .{err});
            service.worker.unsaved = true;
        },
        // Not written (a full disk, a read-only cache): built in memory and
        // served from there; saving is retried on the next check.
        else => {
            log.warn("writing the content index: {t}", .{err});
            service.worker.unsaved = true;
        },
    }
    return service.buildNextInMemory(input, reader) catch |err| {
        log.warn("building the content index: {t}", .{err});
        return null;
    };
}

fn buildNextToFile(
    service: *ContentService,
    strategy: BuildStrategy,
    input: BuildInput,
    reader: content.TextReader,
) content.FileError!content.Index {
    const gpa = service.gpa;
    const pool = service.build_pool;
    const path = service.cache_path;
    const changed = switch (input) {
        .whole => |docs| {
            assert(strategy == .build_whole);
            return content.buildFile(gpa, pool, docs, reader, path, null);
        },
        .update => |changed| changed,
    };
    const index = service.current().?;
    switch (strategy) {
        .build_whole => unreachable,
        .append_to_mapped_file => {
            const appended = content.appendFile(
                gpa,
                pool,
                index,
                changed.gone,
                changed.added,
                reader,
                path,
                null,
            ) catch |err| switch (err) {
                // Appending pushed the doc table past u32 offsets (4 GiB):
                // rewrite the file from offset 64 instead of wedging updates.
                error.IndexTooLarge => null,
                else => return err,
            };
            if (appended) |fresh| return fresh;
            // The file is not the one the index was mapped from any more (or
            // grew past 4 GiB): rewritten instead.
        },
        .rewrite_file => {},
    }
    return content.updateFile(gpa, pool, index, changed.gone, changed.added, reader, path, null);
}

/// `buildNext` when the cache file could not be written: the next index in
/// memory, served from there until a save succeeds (`retrySave`).
fn buildNextInMemory(
    service: *ContentService,
    input: BuildInput,
    reader: content.TextReader,
) content.BuildError!content.Index {
    return switch (input) {
        .whole => |docs| content.build(service.gpa, service.build_pool, docs, reader, null),
        .update => |changed| content.update(
            service.gpa,
            service.build_pool,
            service.current().?,
            changed.gone,
            changed.added,
            reader,
            null,
        ),
    };
}

fn retrySave(service: *ContentService) void {
    service.assertWorkerThread();
    service.lock.lockSharedUncancelable(service.io);
    defer service.lock.unlockShared(service.io);
    const index = service.current() orelse return;
    // Its file truncated under the mapping: saved, the zeros would be read
    // back as an index. The next check rebuilds it whole instead.
    if (index.damaged()) return;
    index.save(service.cache_path) catch |err| {
        log.warn("saving the content index: {t}", .{err});
        return;
    };
    service.worker.unsaved = false;
}

/// Sweeps the text cache of what the index in use does not refer to
/// (`TextCache.sweep`), on the service thread: the one that writes the
/// cache. On start only renaming what older versions named otherwise:
/// texts extracted for documents a shutdown kept from being indexed are
/// kept, for the first check to index. Deleting once a check listed every
/// file and indexed what was extracted: what is left then is no
/// document's (gone, or the old version of an edited one).
fn sweepText(service: *ContentService, options: TextCache.SweepOptions) void {
    service.assertWorkerThread();
    const index = service.current() orelse return;
    service.text_cache.sweep(service.gpa, index, options);
}

fn run(service: *ContentService) void {
    service.worker.thread_id = std.Thread.getCurrentId();
    // A saved index is a photo: always check it on start.
    // `seen` is read before refreshing: a poke that lands during a refresh
    // still counts afterwards (it may come after the listing).
    var seen = service.wake.load(.acquire);
    // What a crash or SIGKILL in the middle of writing the index left: each
    // run writes under its own pid, so nothing else deletes it.
    sys.removeAbandonedTemporaries(service.cache_path);
    // Before the check, which would extract again what is cached under the
    // older naming, and extracts what failed before for reasons fixed since.
    service.text_cache.retryFailed();
    service.sweepText(.{ .delete = false });
    service.refresh();
    // A poke that came within `poke_interval_ns_min` of the last check:
    // answered once that much time has passed. Dropped, a file edited and
    // looked for 15 s after the window last opened was not found for
    // minutes (MYP-554).
    var poke_pending = false;
    while (!service.stop.load(.acquire)) {
        // Sleep until the next periodic check, or the held poke's; `poke`
        // and `shutdown` wake the thread sooner. The wait's only error is
        // cancelation, which never comes (this thread is joined, never
        // canceled); waking early for any reason is harmless, since the
        // loop looks at `stop` and the clock either way.
        const since_check_ns = sys.monotonicNs() - service.counters.check_ns_last.load(.acquire);
        const refresh_due_ns = service.options.refresh_interval_ns -| since_check_ns;
        const poke_due_ns = service.options.poke_interval_ns_min -| since_check_ns;
        const due_ns = if (poke_pending) @min(refresh_due_ns, poke_due_ns) else refresh_due_ns;
        service.io.futexWaitTimeout(u32, &service.wake.raw, seen, .{ .duration = .{
            .raw = .fromNanoseconds(@max(due_ns, std.time.ns_per_s)),
            .clock = .awake,
        } }) catch {};
        if (service.stop.load(.acquire)) return;
        const since_ns = sys.monotonicNs() - service.counters.check_ns_last.load(.acquire);
        const wake_now = service.wake.load(.acquire);
        if (wake_now != seen) poke_pending = true;
        seen = wake_now;
        const refresh_due = since_ns >= service.options.refresh_interval_ns;
        if (refresh_due or (poke_pending and since_ns >= service.options.poke_interval_ns_min)) {
            poke_pending = false;
            service.refresh();
        }
    }
}

// ---------------------------------------------------------------- tests

const testing = std.testing;
const linux = std.os.linux;
const TestTree = sys.TestDir;

fn haveTool(name: []const u8) bool {
    const result = std.process.run(testing.allocator, testing.io, .{
        .argv = &.{ name, "--version" },
    }) catch return false;
    testing.allocator.free(result.stdout);
    testing.allocator.free(result.stderr);
    return true;
}

const Fixture = struct {
    root: TestTree,
    cache: TestTree,
    search_pool: *Pool,
    build_pool: *Pool,
    arena_state: std.heap.ArenaAllocator,
    hits: std.ArrayList(Hit) = .empty,

    fn init(fixture: *Fixture) !void {
        if (!haveTool("rg")) return error.SkipZigTest;
        fixture.root = try TestTree.init();
        errdefer fixture.root.deinit();
        fixture.cache = try TestTree.init();
        errdefer fixture.cache.deinit();
        fixture.search_pool = try Pool.create(testing.allocator, testing.io, 1);
        errdefer fixture.search_pool.destroy();
        fixture.build_pool = try Pool.create(testing.allocator, testing.io, 1);
        fixture.arena_state = .init(testing.allocator);
        fixture.hits = .empty;
    }

    fn deinit(fixture: *Fixture) void {
        fixture.arena_state.deinit();
        fixture.build_pool.destroy();
        fixture.search_pool.destroy();
        fixture.cache.deinit();
        fixture.root.deinit();
    }

    /// Refreshes only when poked (no rate limit) and once at start.
    fn start(fixture: *Fixture) !*ContentService {
        // Small trees: one edit is a large share, so updates are allowed
        // whatever the share (the compaction test sets its own).
        return fixture.startWith(.{
            .refresh_interval_ns = std.math.maxInt(u64),
            .poke_interval_ns_min = 0,
            .removed_percent_max = 100,
        });
    }

    fn startWith(fixture: *Fixture, options: Options) !*ContentService {
        return ContentService.startWith(
            testing.allocator,
            testing.io,
            fixture.root.absolute,
            fixture.cache.absolute,
            .{ .search = fixture.search_pool, .build = fixture.build_pool },
            options,
        );
    }

    fn find(fixture: *Fixture, service: *ContentService, query: []const u8) ![]Hit {
        try service.search(fixture.arena_state.allocator(), query, 10, &fixture.hits);
        return fixture.hits.items;
    }
};

fn waitChecks(service: *ContentService, checks: u32) !void {
    for (0..2000) |_| {
        if (service.status().checks >= checks) return;
        sys.sleepUs(5_000);
    }
    return error.Timeout;
}

/// What the window does on open, then waits for that check to finish.
fn pokeAndWait(service: *ContentService) !void {
    const checks_before = service.status().checks;
    service.poke();
    try waitChecks(service, checks_before + 1);
}

/// Moves a file's mtime away from "now" (`setMtime` sets whole seconds, `nsec = 0`).
fn setMtime(path: [:0]const u8, mtime_s: i64) !void {
    const time: linux.timespec = .{ .sec = mtime_s, .nsec = 0 };
    const times = [2]linux.timespec{ time, time };
    const result = linux.utimensat(linux.AT.FDCWD, path, &times, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(result));
}

/// Files in the text cache whose name starts with `prefix`, excluding dot-names
/// (`TextCache.retryFailed`'s markers) and `CACHEDIR.TAG`.
fn countText(service: *ContentService, prefix: []const u8) !usize {
    var text_dir_buffer: paths.Buffer = undefined;
    const directory = service.text_cache.directory;
    const text_dir = try std.mem.printSentinel(&text_dir_buffer, "{s}", .{directory}, 0);
    const fd = try sys.openDir(text_dir);
    defer sys.close(fd);
    var iterator: sys.DirIter = .{ .fd = fd };
    var count: usize = 0;
    while (try iterator.next()) |entry| {
        if (entry.name[0] == '.') continue;
        if (std.mem.eql(u8, entry.name, "CACHEDIR.TAG")) continue;
        count += @intFromBool(std.mem.startsWith(u8, entry.name, prefix));
    }
    return count;
}

test "content service: finds, follows edits and deletions, rebuilds only on change, reuses the saved index" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.root.write("notes/alpha.txt", "the quick zanzibar fox\n");
    try fixture.root.write("other.md", "unrelated words here\n");

    {
        const service = try fixture.start();
        defer service.shutdown();
        try waitChecks(service, 1);
        var status_now = service.status();
        try testing.expect(status_now.ready);
        try testing.expect(!status_now.building);
        try testing.expectEqual(@as(usize, 2), status_now.docs);
        try testing.expectEqual(@as(u32, 1), status_now.builds);

        var hits = try fixture.find(service, "zanzibar");
        try testing.expectEqual(@as(usize, 1), hits.len);
        try testing.expect(std.mem.endsWith(u8, hits[0].path, "/notes/alpha.txt"));
        try testing.expect(!hits[0].extracted);
        try testing.expectEqual(@as(u32, 1), hits[0].line);
        const text = service.readText(
            fixture.arena_state.allocator(),
            hits[0].path,
            hits[0].mtime,
            hits[0].size,
            .plain,
            std.math.maxInt(u32),
        ).?;
        try testing.expectEqualStrings("the quick zanzibar fox\n", text);

        // Nothing changed: listed again, not rebuilt.
        try pokeAndWait(service);
        status_now = service.status();
        try testing.expectEqual(@as(u32, 2), status_now.checks);
        try testing.expectEqual(@as(u32, 1), status_now.builds);

        // Edited: new words found, old ones gone.
        var path_buffer: paths.Buffer = undefined;
        const alpha = try fixture.root.path(&path_buffer, "notes/alpha.txt");
        try fixture.root.write("notes/alpha.txt", "the slow kilimanjaro tortoise\n");
        const edited = sys.nowSeconds() - 100;
        try setMtime(alpha, edited);
        try pokeAndWait(service);
        try testing.expectEqual(@as(u32, 2), service.status().builds);
        try testing.expectEqual(@as(u32, 1), service.status().updates);
        hits = try fixture.find(service, "kilimanjaro");
        try testing.expectEqual(@as(usize, 1), hits.len);
        try testing.expectEqual(edited * std.time.ns_per_s, hits[0].mtime);
        try testing.expectEqual(@as(usize, 0), (try fixture.find(service, "zanzibar")).len);

        // Deleted: out of the index.
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.unlink(alpha)));
        try pokeAndWait(service);
        status_now = service.status();
        try testing.expectEqual(@as(u32, 3), status_now.builds);
        try testing.expectEqual(@as(u32, 2), status_now.updates);
        try testing.expectEqual(@as(usize, 1), status_now.docs);
        try testing.expectEqual(@as(usize, 0), (try fixture.find(service, "kilimanjaro")).len);
        try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "unrelated")).len);
    }

    // Restarted on the same cache: the saved index serves at once, and the
    // start-up check finds nothing to rebuild.
    const service = try fixture.start();
    defer service.shutdown();
    try testing.expect(service.status().ready);
    try testing.expectEqual(@as(usize, 1), service.status().docs);
    try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "unrelated")).len);
    try waitChecks(service, 1);
    try testing.expectEqual(@as(u32, 0), service.status().builds);
}

test "content service: a cache it cannot write still serves from memory, and saves later" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.root.write("a.txt", "an unwritable cache lemur\n");
    // A directory where the index file goes: renaming the temporary onto it fails.
    var saved_buffer: paths.Buffer = undefined;
    const saved = try fixture.cache.path(&saved_buffer, "content.idx");
    try testing.expect(linux.errno(linux.mkdir(saved, 0o700)) == .SUCCESS);
    const service = try fixture.start();
    defer service.shutdown();
    try waitChecks(service, 1);
    try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "lemur")).len);
    try testing.expect(!sys.isRegular(saved));
    // Writable again: the next check saves it, though nothing changed.
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.rmdir(saved)));
    try pokeAndWait(service);
    try testing.expect(sys.isRegular(saved));
    try testing.expectEqual(@as(u32, 1), service.status().builds);
}

test "content service: with the name index, checks without name changes only look at indexed files" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.root.write("a.txt", "first apricot\n");
    var names_path_buffer: paths.Buffer = undefined;
    const names_path = try fixture.cache.path(&names_path_buffer, "files.idx");
    const root = fixture.root.absolute;
    const names = try Service.start(testing.allocator, testing.io, root, names_path);
    defer names.shutdown();
    _ = try Service.waitNames(names, null);
    const service = try fixture.startWith(.{
        .refresh_interval_ns = std.math.maxInt(u64),
        .poke_interval_ns_min = 0,
        .removed_percent_max = 100,
        .names = names,
    });
    defer service.shutdown();
    try waitChecks(service, 1);
    try testing.expectEqual(@as(u32, 1), service.status().listings);

    // Edited in place (no name change): seen without listing.
    var path_buffer: paths.Buffer = undefined;
    try fixture.root.write("a.txt", "second banana\n");
    try setMtime(try fixture.root.path(&path_buffer, "a.txt"), sys.nowSeconds() - 100);
    try pokeAndWait(service);
    var status_now = service.status();
    try testing.expectEqual(@as(u32, 1), status_now.listings);
    try testing.expectEqual(@as(u32, 1), status_now.updates);
    try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "banana")).len);
    try testing.expectEqual(@as(usize, 0), (try fixture.find(service, "apricot")).len);

    // A new file is a name change: the next check lists.
    const before = names.nameChanges().?;
    try fixture.root.write("b.txt", "third cherry\n");
    _ = try Service.waitNames(names, before);
    try pokeAndWait(service);
    status_now = service.status();
    try testing.expectEqual(@as(u32, 2), status_now.listings);
    try testing.expectEqual(@as(usize, 2), status_now.docs);
    try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "cherry")).len);
}

test "content service: a poke within the rate limit is answered once it passes (MYP-554)" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.root.write("a.txt", "first apricot\n");
    const service = try fixture.startWith(.{
        .refresh_interval_ns = std.math.maxInt(u64),
        .poke_interval_ns_min = std.time.ns_per_s,
        .removed_percent_max = 100,
    });
    defer service.shutdown();
    try waitChecks(service, 1);
    var path_buffer: paths.Buffer = undefined;
    try fixture.root.write("a.txt", "second banana\n");
    try setMtime(try fixture.root.path(&path_buffer, "a.txt"), sys.nowSeconds() - 100);
    // Right after the first check: held until the limit passes, not dropped.
    service.poke();
    try waitChecks(service, 2);
    try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "banana")).len);
}

test "content service: only segments added by updates count toward a whole rebuild" {
    var index = try @import("content_testing.zig").smallIndex(testing.allocator);
    defer index.deinit(testing.allocator);
    try testing.expectEqual(index.segments_count, index.whole_segments_count);
    const options: Options = .{ .segments_max = index.segments_count, .removed_percent_max = 100 };
    const one_edit: Diff = .{ .gone = &.{}, .added = &.{} };
    // As many segments as the limit, all the whole build's: an edit is
    // appended, as it would be for a smaller corpus.
    try testing.expect(!garbagePiledUp(&index, one_edit, options));
    // A file from before the count was kept: all are taken as added.
    index.whole_segments_count = 0;
    try testing.expect(garbagePiledUp(&index, one_edit, options));
}

test "content service: rebuilt whole once removed versions pile up" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    for (0..10) |i| {
        var name_buffer: [32]u8 = undefined;
        try fixture.root.write(try std.mem.print(&name_buffer, "n{d}.txt", .{i}), "plain words\n");
    }
    const service = try fixture.startWith(.{
        .refresh_interval_ns = std.math.maxInt(u64),
        .poke_interval_ns_min = 0,
        .removed_percent_max = 20,
    });
    defer service.shutdown();
    try waitChecks(service, 1);
    var path_buffer: paths.Buffer = undefined;
    // One of ten edited: updated.
    try fixture.root.write("n0.txt", "first edit marmalade\n");
    try setMtime(try fixture.root.path(&path_buffer, "n0.txt"), sys.nowSeconds() - 100);
    try pokeAndWait(service);
    try testing.expectEqual(@as(u32, 1), service.status().updates);
    // Three more: 4 removed of 14 is past 20 %, so rebuilt whole.
    for (1..4) |i| {
        var name_buffer: [32]u8 = undefined;
        const name = try std.mem.print(&name_buffer, "n{d}.txt", .{i});
        try fixture.root.write(name, "later edit quokka\n");
        try setMtime(try fixture.root.path(&path_buffer, name), sys.nowSeconds() - 50);
    }
    try pokeAndWait(service);
    const status_now = service.status();
    try testing.expectEqual(@as(u32, 3), status_now.builds);
    try testing.expectEqual(@as(u32, 1), status_now.updates);
    try testing.expectEqual(@as(usize, 10), status_now.docs);
    try testing.expectEqual(@as(usize, 3), (try fixture.find(service, "quokka")).len);
    try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "marmalade")).len);
    // Whole again: nothing removed is left.
    service.lock.lockSharedUncancelable(service.io);
    defer service.lock.unlockShared(service.io);
    try testing.expectEqual(@as(usize, 0), service.index.?.index.docs_removed_count);
}

test "content service: Office documents are extracted once per version" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    if (!haveTool("zip") or !haveTool("unzip")) return error.SkipZigTest;
    // Staged outside the root, so document.xml is not indexed as plain text.
    var stage = try TestTree.init();
    defer stage.deinit();
    try stage.write("[Content_Types].xml", "<?xml version=\"1.0\"?><Types/>");

    var path_buffer: paths.Buffer = undefined;
    const report = try fixture.root.path(&path_buffer, "docs/report.docx");
    try fixture.root.mkdir("docs");
    const zipDoc = struct {
        fn run(tree: *TestTree, out: [:0]const u8, word: []const u8) !void {
            var xml_buffer: [512]u8 = undefined;
            try tree.write("word/document.xml", try std.mem.print(&xml_buffer,
                \\<?xml version="1.0" encoding="UTF-8"?><w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body><w:p><w:r><w:t>Minutes about the {s} project</w:t></w:r></w:p></w:body></w:document>
            , .{word}));
            // Zip would add to an old one.
            const unlinked = linux.errno(linux.unlink(out));
            try testing.expect(unlinked == .SUCCESS or unlinked == .NOENT);
            const result = try std.process.run(testing.allocator, testing.io, .{
                .argv = &.{ "zip", "-q", "-X", "-r", out, "." },
                .cwd = .{ .path = tree.absolute },
            });
            testing.allocator.free(result.stdout);
            testing.allocator.free(result.stderr);
            try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
        }
    }.run;
    try zipDoc(&stage, report, "wombat");
    try setMtime(report, sys.nowSeconds() - 200);
    // Not a zip: extraction fails, leaving an empty text so it is not retried.
    try fixture.root.write("docs/broken.docx", "garbage, not a zip");

    var hash_hex: [32]u8 = undefined;
    var prefix_buffer: [40]u8 = undefined;
    const prefix = try std.mem.print(
        &prefix_buffer,
        "{s}-",
        .{TextCache.pathHashHex(&hash_hex, report)},
    );
    const mtime_second = sys.nowSeconds() - 100;

    {
        const service = try fixture.start();
        defer service.shutdown();
        try waitChecks(service, 1);
        var status_now = service.status();
        try testing.expectEqual(@as(usize, 2), status_now.docs);
        try testing.expectEqual(@as(usize, 2), status_now.extracted);
        try testing.expectEqual(@as(u32, 2), status_now.extractions);
        try testing.expectEqual(@as(usize, 2), try countText(service, ""));
        try testing.expectEqual(@as(usize, 1), try countText(service, prefix));

        var hits = try fixture.find(service, "wombat");
        try testing.expectEqual(@as(usize, 1), hits.len);
        try testing.expectEqualStrings(report, hits[0].path);
        try testing.expect(hits[0].extracted);
        const text = service.readText(
            fixture.arena_state.allocator(),
            hits[0].path,
            hits[0].mtime,
            hits[0].size,
            .extracted,
            std.math.maxInt(u32),
        ).?;
        try testing.expectEqualStrings("Minutes about the wombat project", text);
        // Asked as plain text, the zip is not the text.
        const raw = service.readText(
            fixture.arena_state.allocator(),
            hits[0].path,
            hits[0].mtime,
            hits[0].size,
            .plain,
            std.math.maxInt(u32),
        );
        if (raw) |zip| try testing.expect(std.mem.find(u8, zip, "wombat") == null);

        // Unchanged: neither extracted nor rebuilt again (the broken one too).
        try pokeAndWait(service);
        status_now = service.status();
        try testing.expectEqual(@as(u32, 2), status_now.extractions);
        try testing.expectEqual(@as(u32, 1), status_now.builds);

        // A new version: extracted once more, the old version's text dropped.
        try zipDoc(&stage, report, "platypus");
        try setMtime(report, mtime_second);
        try pokeAndWait(service);
        status_now = service.status();
        try testing.expectEqual(@as(u32, 3), status_now.extractions);
        try testing.expectEqual(@as(u32, 2), status_now.builds);
        try testing.expectEqual(@as(usize, 1), try countText(service, prefix));
        var name_buffer: [64]u8 = undefined;
        const name = try std.mem.print(&name_buffer, "{s}{d}-", .{ prefix, mtime_second * std.time.ns_per_s });
        try testing.expectEqual(@as(usize, 1), try countText(service, name));
        try testing.expectEqual(@as(usize, 0), (try fixture.find(service, "wombat")).len);
        hits = try fixture.find(service, "platypus");
        try testing.expectEqual(@as(usize, 1), hits.len);
        try testing.expect(hits[0].extracted);

        // Edited again within the same second (the same mtime, another
        // size): the old text was reused, then the current one deleted as
        // the old version's.
        try zipDoc(&stage, report, "echidna, and a much longer sentence");
        try setMtime(report, mtime_second);
        try pokeAndWait(service);
        try testing.expectEqual(@as(u32, 4), service.status().extractions);
        try testing.expectEqual(@as(usize, 0), (try fixture.find(service, "platypus")).len);
        try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "echidna")).len);
        try testing.expectEqual(@as(usize, 1), try countText(service, prefix));
    }

    // Texts no document refers to: a version never indexed (a crash in
    // between), the old naming, a write cut short. Swept on start.
    try fixture.cache.write("text/0123456789abcdef-1700000000-99.txt", "stale");
    try fixture.cache.write("text/0123456789abcdef-1700000000.txt", "old name");
    try fixture.cache.write("text/0123456789abcdef-1-2.txt.tmp", "half");
    // Unversioned document (e.g. .odt) keeps legacy Wyhash rename on start without
    // re-extracting, while .docx uses -v2 and drops unversioned legacy caches.
    var odt_stage = try TestTree.init();
    defer odt_stage.deinit();
    try odt_stage.write("mimetype", "application/vnd.oasis.opendocument.text");
    try odt_stage.write(
        "content.xml",
        "<?xml version=\"1.0\"?><office:document-content><text:p>quokka notes</text:p></office:document-content>",
    );
    var odt_path_buffer: paths.Buffer = undefined;
    const odt_report = try fixture.root.path(&odt_path_buffer, "docs/notes.odt");
    {
        const res = try std.process.run(testing.allocator, testing.io, .{
            .argv = &.{ "zip", "-q", "-X", "-r", odt_report, "." },
            .cwd = .{ .path = odt_stage.absolute },
        });
        testing.allocator.free(res.stdout);
        testing.allocator.free(res.stderr);
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, res.term);
    }
    try setMtime(odt_report, mtime_second);
    {
        const s0 = try fixture.start();
        defer s0.shutdown();
        try waitChecks(s0, 1);
    }

    var now_name_buffer: paths.Buffer = undefined;
    var old_name_buffer: paths.Buffer = undefined;
    const odt_size = sys.info(odt_report).?.size;
    var odt_hash_hex: [32]u8 = undefined;
    const now_name = try std.mem.printSentinel(&now_name_buffer, "{s}/text/{s}-{d}-{d}.txt", .{
        fixture.cache.absolute,
        TextCache.pathHashHex(&odt_hash_hex, odt_report),
        mtime_second * std.time.ns_per_s,
        odt_size,
    }, 0);
    const old_name = try std.mem.printSentinel(&old_name_buffer, "{s}/text/{x:0>16}-{d}.txt", .{
        fixture.cache.absolute,
        std.hash.Wyhash.hash(0, odt_report),
        mtime_second,
    }, 0);
    try sys.rename(now_name, old_name);

    // Restarted: the extracted text is reused, nothing is extracted again.
    // (The .odt text is found once renamed: the start's sweep, then the check.)
    const service = try fixture.start();
    defer service.shutdown();
    try waitChecks(service, 1);
    try testing.expectEqual(@as(u32, 0), service.status().extractions);
    try testing.expectEqual(@as(u32, 0), service.status().builds);
    try testing.expectEqual(@as(usize, 0), try countText(service, "0123456789abcdef-"));
    // All three documents' texts stay (the broken one's is empty).
    try testing.expectEqual(@as(usize, 3), try countText(service, ""));
    try testing.expect(sys.exists(now_name));
    try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "echidna")).len);
    try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "quokka")).len);

    // Deleted: its text goes with it.
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.unlink(report)));
    try pokeAndWait(service);
    try testing.expectEqual(@as(usize, 0), try countText(service, prefix));
    try testing.expectEqual(@as(usize, 2), service.status().docs);
}

test "content service: a document whose extraction failed in passing is left out, and retried with cap and backoff" {
    var tree = try TestTree.init();
    defer tree.deinit();
    var cache_dir = try TestTree.init();
    defer cache_dir.deinit();
    try tree.write("a.pdf", "not really a pdf");
    try tree.write("b.txt", "plain words here");
    var path_buffer: paths.Buffer = undefined;
    const pdf = try tree.path(&path_buffer, "a.pdf");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pool = try Pool.create(testing.allocator, testing.io, 0);
    defer pool.destroy();
    var service: ContentService = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .root = tree.absolute,
        .cache_path = undefined,
        .text_cache = try TextCache.init(testing.allocator, cache_dir.absolute),
        .search_pool = pool,
        .build_pool = pool,
        .options = .{ .extract_retry_backoff_ns = 0, .cache_write_backoff_ns = 60 * std.time.ns_per_s },
        .worker = .{
            .thread_id = std.Thread.getCurrentId(),
            .retry_arena = .init(testing.allocator),
        },
    };
    defer service.text_cache.deinit(testing.allocator);
    defer service.worker.retry_arena.deinit();
    const docs = content_list.list(arena, testing.allocator, testing.io, tree.absolute, .{
        .documents = true,
    }) catch |err| switch (err) {
        // Without ripgrep.
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    try testing.expectEqual(@as(usize, 2), docs.len);
    try testing.expectEqualStrings(pdf, docs[0].path);

    // Timed out attempt 1: left out and queued for retry.
    const now = sys.monotonicNs();
    const first = service.leaveOut(
        arena,
        docs,
        &.{0},
        &.{0},
        &.{0},
        &[_]?ExtractContext.Failure{.{ .err = error.Timeout }},
        &.{},
        &.{},
        now,
    ).?;
    service.commitRetry(&.{first.retry});
    const kept = first.docs;
    try testing.expectEqual(@as(usize, 1), kept.len);
    try testing.expect(std.mem.endsWith(u8, kept[0].path, "/b.txt"));
    try testing.expectEqual(@as(usize, 1), service.worker.retry.len);
    try testing.expectEqual(@as(u8, 1), service.worker.retry[0].attempts);
    try testing.expectEqualStrings(pdf, service.worker.retry[0].doc.path);
    const reader: content.TextReader = .{ .read = textOf, .context = &service };
    service.index = try Shared.create(
        testing.allocator,
        try content.build(testing.allocator, pool, kept, reader, null),
        1,
    );
    defer service.index.?.release();

    // With future backoff, indexedChanges defers instead of looping every refresh.
    service.worker.retry[0].next_retry_ns = sys.monotonicNs() + 60 * std.time.ns_per_s;
    const deferred_changes = try service.indexedChanges(arena);
    try testing.expectEqual(@as(usize, 0), deferred_changes.added.len);

    // Once backoff expires, indexedChanges schedules retry again.
    service.worker.retry[0].next_retry_ns = 0;
    const changes_found = try service.indexedChanges(arena);
    try testing.expectEqual(@as(usize, 0), changes_found.gone.len);
    try testing.expectEqual(@as(usize, 1), changes_found.added.len);
    try testing.expectEqualStrings(pdf, changes_found.added[0].path);
    try testing.expectEqual(content.Source.extracted, changes_found.added[0].source);

    // Timeouts are retried with backoff, never cached empty: the wall clock
    // says how loaded the machine was.
    const second = service.leaveOut(
        arena,
        changes_found.added,
        &.{0},
        &.{1},
        &.{0},
        &[_]?ExtractContext.Failure{.{ .err = error.Timeout }},
        &.{},
        &.{},
        now,
    ).?;
    try testing.expectEqual(@as(usize, 1), second.retry.len);
    try testing.expectEqual(@as(u8, 2), second.retry[0].attempts);
    try testing.expectEqual(@as(u8, 0), second.retry[0].kills);
    const timed_out = service.leaveOut(
        arena,
        changes_found.added,
        &.{0},
        &.{extract_retries_max + 4},
        &.{0},
        &[_]?ExtractContext.Failure{.{ .err = error.Timeout }},
        &.{},
        &.{},
        now,
    ).?;
    try testing.expectEqual(@as(usize, 1), timed_out.retry.len);
    try testing.expectEqual(@as(usize, 0), timed_out.docs.len);
    try testing.expect(!service.textCached(changes_found.added[0]));
    // Each attempt gets more time, up to 4x.
    try testing.expect(extract.wallMs(1) > extract.wallMs(0));
    try testing.expectEqual(4 * extract.wallMs(0), extract.wallMs(extract_retries_max + 4));

    // MYP-755: prior timeouts do NOT count toward the ToolKilled cap: after 2
    // timeouts, a single ToolKilled must still retry rather than cache empty.
    const first_kill = service.leaveOut(
        arena,
        changes_found.added,
        &.{0},
        &.{2},
        &.{0},
        &[_]?ExtractContext.Failure{.{ .err = error.ToolKilled }},
        &.{},
        &.{},
        now,
    ).?;
    try testing.expectEqual(@as(usize, 1), first_kill.retry.len);
    try testing.expectEqual(@as(u8, 1), first_kill.retry[0].kills);
    try testing.expect(!service.textCached(changes_found.added[0]));

    // The tool killed by its limits (CPU, memory) up to extract_retries_max:
    // an empty text cached, not retried.
    const third = service.leaveOut(
        arena,
        changes_found.added,
        &.{0},
        &.{2},
        &.{extract_retries_max - 1},
        &[_]?ExtractContext.Failure{.{ .err = error.ToolKilled }},
        &.{},
        &.{},
        now,
    ).?;
    service.commitRetry(&.{third.retry});
    try testing.expectEqual(@as(usize, 0), service.worker.retry.len);
    try testing.expectEqual(@as(usize, 1), third.docs.len);
    try testing.expect(service.textCached(changes_found.added[0]));

    // Cache write failures (ENOSPC) arm cache_unwritable_until_ns without burning attempts.
    const enospc = service.leaveOut(
        arena,
        changes_found.added,
        &.{0},
        &.{0},
        &.{0},
        &[_]?ExtractContext.Failure{.{ .err = error.NoSpace, .cache_write = true }},
        &.{},
        &.{},
        now,
    ).?;
    try testing.expect(service.worker.cache_unwritable_until_ns > now);
    try testing.expectEqual(@as(usize, 1), enospc.retry.len);
    try testing.expectEqual(@as(u8, 0), enospc.retry[0].attempts);
}

test "content service: a failed re-extraction is retried in place, and retries waiting their backoff are kept" {
    var tree = try TestTree.init();
    defer tree.deinit();
    var cache_dir = try TestTree.init();
    defer cache_dir.deinit();
    try tree.write("a.pdf", "not really a pdf");
    try tree.write("b.txt", "plain words here");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pool = try Pool.create(testing.allocator, testing.io, 0);
    defer pool.destroy();
    var service: ContentService = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .root = tree.absolute,
        .cache_path = undefined,
        .text_cache = try TextCache.init(testing.allocator, cache_dir.absolute),
        .search_pool = pool,
        .build_pool = pool,
        .options = .{},
        .worker = .{
            .thread_id = std.Thread.getCurrentId(),
            .retry_arena = .init(testing.allocator),
        },
    };
    defer service.text_cache.deinit(testing.allocator);
    defer service.worker.retry_arena.deinit();
    const docs = content_list.list(arena, testing.allocator, testing.io, tree.absolute, .{
        .documents = true,
    }) catch |err| switch (err) {
        // Without ripgrep.
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    try testing.expectEqual(@as(usize, 2), docs.len);
    const pdf = docs[0];
    try testing.expectEqual(content.Source.extracted, pdf.source);
    var text_path_buffer: paths.Buffer = undefined;
    const text_path = service.text_cache.path(&text_path_buffer, pdf).?;
    try sys.writeFileAtomic(text_path, "extracted words");
    const reader: content.TextReader = .{ .read = textOf, .context = &service };
    service.index = try Shared.create(
        testing.allocator,
        try content.build(testing.allocator, pool, docs, reader, null),
        1,
    );
    defer service.index.?.release();

    // A cleaner deleted its text, and extracting it again failed: retried later.
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.unlink(text_path)));
    const missing = try service.indexedChanges(arena);
    try testing.expectEqual(@as(usize, 0), missing.added.len);
    try testing.expectEqual(@as(usize, 1), missing.reextract.len);
    service.commitRetry(&.{&.{.{
        .doc = pdf,
        .attempts = 1,
        .next_retry_ns = sys.monotonicNs() + 60 * std.time.ns_per_s,
        .indexed = true,
    }}});
    // Waiting its backoff: left out of what is extracted, kept with its attempts.
    const reextracted = service.extractMissing(arena, missing.reextract, true, null).?;
    try testing.expectEqual(@as(usize, 0), reextracted.docs.len);
    try testing.expectEqual(@as(usize, 1), reextracted.retry.len);
    try testing.expect(reextracted.retry[0].indexed);
    try testing.expectEqual(@as(u8, 1), reextracted.retry[0].attempts);
    // Another file under the same key (only its ctime differs) does not
    // wait out the backoff of the one it replaced.
    if (haveTool("pdftotext")) {
        var replacement = missing.reextract[0];
        replacement.ctime += 1;
        var replacements = [_]content.DocIn{replacement};
        const fresh = service.extractMissing(arena, &replacements, true, null).?;
        try testing.expectEqual(@as(usize, 0), fresh.retry.len);
        try testing.expectEqual(@as(usize, 1), fresh.docs.len);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.unlink(text_path)));
    }

    // Backoff over: tried again through `reextract`, never added as a second
    // document of the same path (which then deleted the text both shared).
    service.worker.retry[0].next_retry_ns = 0;
    const due = try service.indexedChanges(arena);
    try testing.expectEqual(@as(usize, 0), due.gone.len);
    try testing.expectEqual(@as(usize, 0), due.added.len);
    try testing.expectEqual(@as(usize, 1), due.reextract.len);

    // A document left out of the index, waiting its backoff, survives a
    // refresh that built something else.
    try tree.write("c.pdf", "not really a pdf either");
    var c_buffer: paths.Buffer = undefined;
    const c_path = try tree.path(&c_buffer, "c.pdf");
    const c_stat = content_list.stat(c_path, .document).?;
    service.commitRetry(&.{&.{.{
        .doc = .{ .path = c_path, .mtime = c_stat.mtime, .size = c_stat.size, .source = .extracted },
        .attempts = 2,
        .next_retry_ns = sys.monotonicNs() + 60 * std.time.ns_per_s,
    }}});
    const waiting = try service.indexedChanges(arena);
    try testing.expectEqual(@as(usize, 0), waiting.added.len);
    try testing.expectEqual(@as(usize, 1), waiting.waiting.len);
    service.commitRetry(&.{ &.{}, &.{}, waiting.waiting });
    try testing.expectEqual(@as(usize, 1), service.worker.retry.len);
    try testing.expectEqualStrings(c_path, service.worker.retry[0].doc.path);
    try testing.expectEqual(@as(u8, 2), service.worker.retry[0].attempts);
}

test "a shared index outlives the service's reference while a search holds one" {
    const gpa = testing.allocator;
    const pool = try Pool.create(gpa, testing.io, 1);
    defer pool.destroy();
    const Empty = struct {
        fn read(
            _: *anyopaque,
            _: content.DocIn,
            _: *std.ArrayList(u8),
            _: std.mem.Allocator,
        ) std.mem.Allocator.Error!content.ReadOutcome {
            return .none;
        }
    };
    var unused: u8 = 0;
    const reader: content.TextReader = .{ .read = Empty.read, .context = &unused };
    const docs = [_]content.DocIn{.{ .path = "/a", .mtime = 1, .size = 1 }};
    const shared = try Shared.create(gpa, try content.build(gpa, pool, &docs, reader, null), 1);
    // A search takes its reference, then the service swaps and lets go of
    // its own: the index stays readable (testing.allocator would report a
    // use after free) until the search is done.
    shared.acquire();
    shared.release();
    try testing.expectEqual(@as(usize, 1), shared.index.docs_count);
    try testing.expectEqualStrings("/a", shared.index.path(0));
    shared.release();
}

test "content service: indexVersion advances on publish and searchUntil reports the version searched" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const PublishTracker = struct {
        count: std.atomic.Value(u32) = .init(0),
        fn onPublished(context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            _ = self.count.fetchAdd(1, .release);
        }
    };
    var tracker: PublishTracker = .{};

    // Start with a file whose extraction/listing is initially absent: simulate
    // version 0 before the first publish using an unstarted struct, then a live
    // service transitioning from initial publish (v1) to edit where file stops matching (v2).
    var empty_service: ContentService = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .root = fixture.root.absolute,
        .cache_path = undefined,
        .text_cache = undefined,
        .search_pool = fixture.search_pool,
        .build_pool = fixture.build_pool,
        .options = .{},
        .worker = .{ .retry_arena = .init(testing.allocator) },
    };
    defer empty_service.worker.retry_arena.deinit();
    var hits: std.ArrayList(Hit) = .empty;
    try testing.expectEqual(@as(u64, 0), empty_service.indexVersion());
    try testing.expectEqual(@as(u64, 0), try empty_service.searchUntil(
        fixture.arena_state.allocator(),
        "ephemeral",
        10,
        null,
        &hits,
    ));
    try testing.expectEqual(@as(usize, 0), hits.items.len);

    try fixture.root.write("doc.txt", "unique ephemeral token\n");
    var path_buffer: paths.Buffer = undefined;
    const doc_path = try fixture.root.path(&path_buffer, "doc.txt");
    try setMtime(doc_path, sys.nowSeconds() - 200);

    const service = try fixture.startWith(.{
        .refresh_interval_ns = std.math.maxInt(u64),
        .poke_interval_ns_min = 0,
        .removed_percent_max = 100,
        .on_published = .{ .callback = &PublishTracker.onPublished, .context = &tracker },
    });
    defer service.shutdown();
    try waitChecks(service, 1);

    try testing.expectEqual(@as(u64, 1), service.indexVersion());
    try testing.expectEqual(@as(u32, 1), tracker.count.load(.acquire));
    const v1 = try service.searchUntil(fixture.arena_state.allocator(), "ephemeral", 10, null, &hits);
    try testing.expectEqual(@as(u64, 1), v1);
    try testing.expectEqual(@as(usize, 1), hits.items.len);

    // File is edited so it no longer matches "ephemeral".
    try fixture.root.write("doc.txt", "completely different words\n");
    try setMtime(doc_path, sys.nowSeconds() - 100);
    try pokeAndWait(service);

    try testing.expectEqual(@as(u64, 2), service.indexVersion());
    try testing.expectEqual(@as(u32, 2), tracker.count.load(.acquire));
    const v2 = try service.searchUntil(fixture.arena_state.allocator(), "ephemeral", 10, null, &hits);
    try testing.expectEqual(@as(u64, 2), v2);
    try testing.expectEqual(@as(usize, 0), hits.items.len);
}

test "content service: missing cached text is re-extracted and kept instead of dropped as stale" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    if (!haveTool("zip") or !haveTool("unzip")) return error.SkipZigTest;

    var stage = try TestTree.init();
    defer stage.deinit();
    try stage.write("[Content_Types].xml", "<?xml version=\"1.0\"?><Types/>");
    try stage.write(
        "word/document.xml",
        \\<?xml version="1.0" encoding="UTF-8"?><w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body><w:p><w:r><w:t>Minutes about the okapi project</w:t></w:r></w:p></w:body></w:document>
        ,
    );

    var path_buffer: paths.Buffer = undefined;
    const report = try fixture.root.path(&path_buffer, "report.docx");
    const zip_res = try std.process.run(testing.allocator, testing.io, .{
        .argv = &.{ "zip", "-q", "-X", "-r", report, "." },
        .cwd = .{ .path = stage.absolute },
    });
    testing.allocator.free(zip_res.stdout);
    testing.allocator.free(zip_res.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, zip_res.term);
    try setMtime(report, sys.nowSeconds() - 200);

    const service = try fixture.start();
    defer service.shutdown();
    try waitChecks(service, 1);
    try testing.expectEqual(@as(u32, 1), service.status().extractions);
    try testing.expectEqual(@as(u32, 1), service.status().builds);
    try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "okapi")).len);

    // Simulate a cache cleaner deleting the cached .txt file while report.docx is unchanged.
    const stat = content_list.stat(report, .document).?;
    var cache_path_buf: paths.Buffer = undefined;
    const cached_txt = service.text_cache.path(&cache_path_buf, .{
        .path = report,
        .mtime = stat.mtime,
        .size = stat.size,
        .source = .extracted,
    }).?;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.unlink(cached_txt)));
    try testing.expect(!sys.exists(cached_txt));
    const version_before = service.indexVersion();

    // Poke: re-extracted, then indexed again from that text as an update
    // (#77), which must NOT delete cached_txt as the text of a version gone.
    try pokeAndWait(service);
    try testing.expectEqual(@as(u32, 2), service.status().extractions);
    try testing.expectEqual(@as(u32, 2), service.status().builds);
    try testing.expectEqual(@as(u32, 1), service.status().updates);
    try testing.expect(service.indexVersion() > version_before);
    try testing.expect(sys.exists(cached_txt));
    try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "okapi")).len);

    // Next poke: cached text is back, so nothing is extracted or built again.
    try pokeAndWait(service);
    try testing.expectEqual(@as(u32, 2), service.status().extractions);
    try testing.expectEqual(@as(u32, 2), service.status().builds);
    try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "okapi")).len);
}

test "content service: a document indexed with an empty text is searchable once its text is extracted again" {
    // #77: re-extraction only refilled the text cache, so a document indexed
    // with no postings (an extraction that failed for a reason fixed since,
    // `TextCache.retryFailed`) stayed unsearchable until the file changed.
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    if (!haveTool("zip") or !haveTool("unzip")) return error.SkipZigTest;
    var odt_buffer: paths.Buffer = undefined;
    const odt = try fixture.root.path(&odt_buffer, "doc.odt");
    try writeOdt(odt, "quokkaword");
    try setMtime(odt, sys.nowSeconds() - 200);
    var text_path_buffer: paths.Buffer = undefined;
    var text_path: [:0]const u8 = undefined;
    {
        const service = try fixture.start();
        defer service.shutdown();
        try waitChecks(service, 1);
        try testing.expectEqual(@as(u32, 1), service.status().extractions);
        try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "quokkaword")).len);
        const stat = content_list.stat(odt, .document).?;
        text_path = service.text_cache.path(&text_path_buffer, .{
            .path = odt,
            .mtime = stat.mtime,
            .size = stat.size,
            .source = .extracted,
        }).?;
    }
    // An extraction that failed (an empty text), and no index: rebuilt from
    // that text, the document is indexed with no postings.
    try sys.writeFileAtomic(text_path, "");
    // Empty texts deleted once already (`TextCache.retryFailed`): kept.
    try fixture.cache.write("text/.failures-retried-v1", "");
    var index_buffer: paths.Buffer = undefined;
    const index_path = try fixture.cache.path(&index_buffer, "content.idx");
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.unlink(index_path)));
    {
        const service = try fixture.start();
        defer service.shutdown();
        try waitChecks(service, 1);
        try testing.expectEqual(@as(u32, 0), service.status().extractions);
        try testing.expectEqual(@as(usize, 0), (try fixture.find(service, "quokkaword")).len);
    }
    // A version that fixed the failure deletes the empty texts once on start.
    var marker_buffer: paths.Buffer = undefined;
    const marker = try fixture.cache.path(&marker_buffer, "text/.failures-retried-v1");
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.unlink(marker)));
    const service = try fixture.start();
    defer service.shutdown();
    try waitChecks(service, 1);
    try testing.expectEqual(@as(u32, 1), service.status().extractions);
    try testing.expect((sys.info(text_path) orelse return error.TestUnexpectedResult).size > 0);
    try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "quokkaword")).len);
    // Still found by later checks, which extract and build nothing more.
    const builds = service.status().builds;
    try pokeAndWait(service);
    try testing.expectEqual(@as(u32, 1), service.status().extractions);
    try testing.expectEqual(builds, service.status().builds);
    try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "quokkaword")).len);
}

test "content service: an upgrade with an unreadable index reuses texts cached under older names" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    if (!haveTool("zip") or !haveTool("unzip")) return error.SkipZigTest;

    var stage = try TestTree.init();
    defer stage.deinit();
    try stage.write("mimetype", "application/vnd.oasis.opendocument.text");
    try stage.write(
        "content.xml",
        "<?xml version=\"1.0\"?><office:document-content><text:p>wombat notes</text:p></office:document-content>",
    );
    var path_buffer: paths.Buffer = undefined;
    const notes = try fixture.root.path(&path_buffer, "notes.odt");
    const zip_res = try std.process.run(testing.allocator, testing.io, .{
        .argv = &.{ "zip", "-q", "-X", "-r", notes, "." },
        .cwd = .{ .path = stage.absolute },
    });
    testing.allocator.free(zip_res.stdout);
    testing.allocator.free(zip_res.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, zip_res.term);
    const mtime_second = sys.nowSeconds() - 200;
    try setMtimeNs(notes, @intCast(mtime_second), 123_456_789);
    {
        const first = try fixture.start();
        defer first.shutdown();
        try waitChecks(first, 1);
        try testing.expectEqual(@as(u32, 1), first.status().extractions);
    }

    // What the version before named it (mtime in whole seconds), and an
    // index of an older format: nothing to sweep by on start.
    const size = sys.info(notes).?.size;
    var hash_hex: [32]u8 = undefined;
    var now_buffer: paths.Buffer = undefined;
    var old_buffer: paths.Buffer = undefined;
    const now_name = try std.mem.printSentinel(&now_buffer, "{s}/text/{s}-{d}-{d}.txt", .{
        fixture.cache.absolute,
        TextCache.pathHashHex(&hash_hex, notes),
        mtime_second * std.time.ns_per_s + 123_456_789,
        size,
    }, 0);
    const old_name = try std.mem.printSentinel(&old_buffer, "{s}/text/{s}-{d}-{d}.txt", .{
        fixture.cache.absolute,
        TextCache.pathHashHex(&hash_hex, notes),
        mtime_second,
        size,
    }, 0);
    try sys.rename(now_name, old_name);
    var index_buffer: paths.Buffer = undefined;
    const index_path = try fixture.cache.path(&index_buffer, "content.idx");
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.unlink(index_path)));

    const service = try fixture.start();
    defer service.shutdown();
    try waitChecks(service, 1);
    try testing.expectEqual(@as(u32, 0), service.status().extractions);
    try testing.expect(sys.exists(now_name));
    try testing.expect(!sys.exists(old_name));
    try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "wombat")).len);
}

test "content service: a text cache folder deleted while running is made again" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    if (!haveTool("zip") or !haveTool("unzip")) return error.SkipZigTest;

    var stage = try TestTree.init();
    defer stage.deinit();
    try stage.write("[Content_Types].xml", "<?xml version=\"1.0\"?><Types/>");
    try stage.write(
        "word/document.xml",
        \\<?xml version="1.0" encoding="UTF-8"?><w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body><w:p><w:r><w:t>Minutes about the tapir project</w:t></w:r></w:p></w:body></w:document>
        ,
    );
    var path_buffer: paths.Buffer = undefined;
    const report = try fixture.root.path(&path_buffer, "report.docx");
    const zip_res = try std.process.run(testing.allocator, testing.io, .{
        .argv = &.{ "zip", "-q", "-X", "-r", report, "." },
        .cwd = .{ .path = stage.absolute },
    });
    testing.allocator.free(zip_res.stdout);
    testing.allocator.free(zip_res.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, zip_res.term);
    try setMtime(report, sys.nowSeconds() - 200);

    const service = try fixture.startWith(.{
        .refresh_interval_ns = std.math.maxInt(u64),
        .poke_interval_ns_min = 0,
        .removed_percent_max = 100,
        .cache_write_backoff_ns = 0,
    });
    defer service.shutdown();
    try waitChecks(service, 1);
    try testing.expectEqual(@as(u32, 1), service.status().extractions);
    try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "tapir")).len);

    // A cleaner empties the cache, folder and all.
    const rm_res = try std.process.run(testing.allocator, testing.io, .{
        .argv = &.{ "rm", "-rf", service.text_cache.directory },
    });
    testing.allocator.free(rm_res.stdout);
    testing.allocator.free(rm_res.stderr);
    var directory_buffer: paths.Buffer = undefined;
    const directory = try std.mem.printSentinel(
        &directory_buffer,
        "{s}",
        .{service.text_cache.directory},
        0,
    );
    try testing.expect(!sys.exists(directory));

    try pokeAndWait(service);
    try testing.expect(sys.exists(directory));
    try testing.expectEqual(@as(u32, 2), service.status().extractions);
    try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "tapir")).len);
    // Cached again: not extracted on the next check.
    try pokeAndWait(service);
    try testing.expectEqual(@as(u32, 2), service.status().extractions);
}

test "content service: file truncated below text_bytes_max is indexed promptly via CLOSE_WRITE" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    // Create a >1 MiB file so the initial build excludes it.
    var log_buf: paths.Buffer = undefined;
    const log_path = try fixture.root.path(&log_buf, "huge.log");
    try fixture.root.write("huge.log", "initially too big\n");
    {
        const fd_res = linux.open(log_path, .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(fd_res));
        const fd: i32 = @intCast(fd_res);
        defer sys.close(fd);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.ftruncate(fd, content.text_bytes_max + 100)));
    }

    var names_path_buffer: paths.Buffer = undefined;
    const names_path = try fixture.cache.path(&names_path_buffer, "files.idx");
    const names = try Service.start(testing.allocator, testing.io, fixture.root.absolute, names_path);
    defer names.shutdown();
    _ = try Service.waitNames(names, null);

    const service = try fixture.startWith(.{
        .refresh_interval_ns = std.math.maxInt(u64),
        .poke_interval_ns_min = 0,
        .list_interval_ns = 30 * 60 * std.time.ns_per_s,
        .removed_percent_max = 100,
        .names = names,
    });
    defer service.shutdown();
    try waitChecks(service, 1);
    try testing.expectEqual(@as(usize, 0), service.status().docs);

    // Edit in-place (same inode) shrinking below text_bytes_max -> IN_CLOSE_WRITE triggers indexing.
    try fixture.root.write("huge.log", "truncated capybara log line\n");
    // Give inotify thread a moment to drain IN_CLOSE_WRITE.
    var indexed = false;
    for (0..100) |_| {
        try pokeAndWait(service);
        if ((try fixture.find(service, "capybara")).len == 1) {
            indexed = true;
            break;
        }
        sys.sleepUs(10_000);
    }
    try testing.expect(indexed);
}

test "content service: text extracted but not indexed before a restart is reused" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var cache: TextCache = try .init(testing.allocator, fixture.cache.absolute);
    defer cache.deinit(testing.allocator);
    // Not PDFs: extracting either would fail. Their texts are cached under
    // their keys, as an extraction leaves them.
    const Cached = struct {
        fn write(text_cache: TextCache, tree: *TestTree, name: []const u8, text: []const u8) !void {
            try tree.write(name, "not really a pdf");
            var path_buffer: paths.Buffer = undefined;
            const path = try tree.path(&path_buffer, name);
            const stat = content_list.stat(path, .document).?;
            var text_path_buffer: paths.Buffer = undefined;
            const text_path = text_cache.path(&text_path_buffer, .{
                .path = path,
                .mtime = stat.mtime,
                .size = stat.size,
                .source = .extracted,
            }).?;
            try sys.writeFileAtomic(text_path, text);
        }
    };
    try Cached.write(cache, &fixture.root, "docs/a.pdf", "alpha aardwolf minutes");
    {
        const service = try fixture.start();
        defer service.shutdown();
        try waitChecks(service, 1);
        try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "aardwolf")).len);
    }
    // What a shutdown in the middle of extracting a batch leaves: its texts
    // cached, the index on disk without them.
    try Cached.write(cache, &fixture.root, "docs/b.pdf", "beta bushbaby minutes");
    const service = try fixture.start();
    defer service.shutdown();
    try waitChecks(service, 1);
    try testing.expectEqual(@as(u32, 0), service.status().extractions);
    try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "bushbaby")).len);
    try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "aardwolf")).len);
    // Once listed and indexed, what no document refers to is deleted.
    try fixture.cache.write("text/0123456789abcdef-1700000000-99.txt", "stale");
    try pokeAndWait(service);
    try testing.expectEqual(@as(usize, 0), try countText(service, "0123456789abcdef-"));
    try testing.expectEqual(@as(usize, 2), try countText(service, ""));
}

test "content service: a cached text that cannot be read is read again later, not indexed empty" {
    if (linux.geteuid() == 0) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var cache: TextCache = try .init(testing.allocator, fixture.cache.absolute);
    defer cache.deinit(testing.allocator);
    try fixture.root.write("docs/a.pdf", "not really a pdf");
    var path_buffer: paths.Buffer = undefined;
    const path = try fixture.root.path(&path_buffer, "docs/a.pdf");
    const stat = content_list.stat(path, .document).?;
    var text_path_buffer: paths.Buffer = undefined;
    const text_path = cache.path(&text_path_buffer, .{
        .path = path,
        .mtime = stat.mtime,
        .size = stat.size,
        .source = .extracted,
    }).?;
    try sys.writeFileAtomic(text_path, "gamma galago minutes");
    // EACCES here; EMFILE or EIO as well.
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.chmod(text_path, 0)));
    const service = try fixture.start();
    defer service.shutdown();
    try waitChecks(service, 1);
    try testing.expectEqual(@as(usize, 0), (try fixture.find(service, "galago")).len);
    try testing.expectEqual(@as(usize, 0), service.status().docs);
    // Readable again (the sweep after that listing may have deleted it:
    // then it would be extracted again).
    try sys.writeFileAtomic(text_path, "gamma galago minutes");
    try pokeAndWait(service);

    try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "galago")).len);
    try testing.expectEqual(@as(u32, 0), service.status().extractions);
}

test "content service: writing to a file the listing leaves out lists again once, not every time" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    // ripgrep reads .ignore files outside a repository too.
    try fixture.root.write(".ignore", "logs/\n");
    try fixture.root.write("logs/app.log", "first line of the log\n");
    try fixture.root.write("notes.txt", "plain notes about otters\n");
    var names_path_buffer: paths.Buffer = undefined;
    const names_path = try fixture.cache.path(&names_path_buffer, "files.idx");
    const names = try Service.start(testing.allocator, testing.io, fixture.root.absolute, names_path);
    defer names.shutdown();
    _ = try Service.waitNames(names, null);
    const service = try fixture.startWith(.{
        .refresh_interval_ns = std.math.maxInt(u64),
        .poke_interval_ns_min = 0,
        .removed_percent_max = 100,
        .names = names,
    });
    defer service.shutdown();
    try waitChecks(service, 1);
    try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "otters")).len);
    const listings_start = service.status().listings;
    // Written in place: not indexed, so a check lists every file to look
    // for it, once.
    var listed_again = false;
    for (0..100) |_| {
        try fixture.root.write("logs/app.log", "another line of the log\n");
        try pokeAndWait(service);
        if (service.status().listings > listings_start) {
            listed_again = true;
            break;
        }
        sys.sleepUs(10_000);
    }
    try testing.expect(listed_again);
    // Left out by that listing: writing to it again lists nothing.
    sys.sleepUs(50_000);
    try pokeAndWait(service);
    const listings_after = service.status().listings;
    for (0..10) |_| {
        try fixture.root.write("logs/app.log", "yet another line of the log\n");
        sys.sleepUs(10_000);
        try pokeAndWait(service);
    }
    try testing.expectEqual(listings_after, service.status().listings);
    try testing.expectEqual(@as(usize, 0), (try fixture.find(service, "another")).len);
}

test "content service: initial listing failure reports list_failed without becoming ready" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var missing_buf: paths.Buffer = undefined;
    const missing_root = try fixture.cache.path(&missing_buf, "missing-root");
    const service = try ContentService.startWith(testing.allocator, testing.io, missing_root, fixture.cache.absolute, .{
        .search = fixture.search_pool,
        .build = fixture.build_pool,
    }, .{
        .refresh_interval_ns = std.math.maxInt(u64),
    });
    defer service.shutdown();

    try waitChecks(service, 1);
    const s = service.status();
    try testing.expect(!s.ready);
    try testing.expect(s.list_failed);
}

test "content service: unreadable plain file stays retryable after chmod and detects sub-second edits" {
    if (linux.geteuid() == 0) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var p1_buf: paths.Buffer = undefined;
    var p2_buf: paths.Buffer = undefined;
    const secret_path = try fixture.root.path(&p1_buf, "secret.txt");
    const subsec_path = try fixture.root.path(&p2_buf, "subsec.txt");
    try fixture.root.write("secret.txt", "confidential aardvark token\n");
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.chmod(secret_path, 0o000)));
    errdefer _ = linux.chmod(secret_path, 0o644);
    try fixture.root.write("subsec.txt", "cat_word\n");
    try setMtimeNs(subsec_path, 1_700_000_100, 200_000_000);

    const service = try fixture.start();
    defer {
        _ = linux.chmod(secret_path, 0o644);
        service.shutdown();
    }
    try waitChecks(service, 1);
    // subsec_path is indexed; secret_path was unreadable so it must not be cached empty as live.
    try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "cat_word")).len);
    try testing.expectEqual(@as(usize, 0), (try fixture.find(service, "aardvark")).len);

    // Chmod preserves mtime and size, yet listing sees secret_path is not live and reads it.
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.chmod(secret_path, 0o644)));
    // Same second and identical size ("cat_word\n" -> "dog_word\n"), different nsec.
    try fixture.root.write("subsec.txt", "dog_word\n");
    try setMtimeNs(subsec_path, 1_700_000_100, 800_000_000);
    try pokeAndWait(service);

    try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "aardvark")).len);
    try testing.expectEqual(@as(usize, 0), (try fixture.find(service, "cat_word")).len);
    try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "dog_word")).len);
}

test "content service: an unreadable file costs one read per version, not an update per listing" {
    if (linux.geteuid() == 0) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var path_buffer: paths.Buffer = undefined;
    const locked = try fixture.root.path(&path_buffer, "locked.txt");
    try fixture.root.write("other.txt", "readable okapi words\n");
    try fixture.root.write("locked.txt", "root owned aardvark words\n");
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.chmod(locked, 0o000)));

    const service = try fixture.start();
    defer {
        _ = linux.chmod(locked, 0o644);
        service.shutdown();
    }
    try waitChecks(service, 1);
    try testing.expectEqual(@as(u32, 1), service.status().builds);
    try testing.expectEqual(@as(usize, 1), service.status().docs);
    // Every check lists (no name index): none builds again for it.
    const version = service.indexVersion();
    try pokeAndWait(service);
    try pokeAndWait(service);
    try testing.expectEqual(@as(u32, 1), service.status().builds);
    try testing.expectEqual(version, service.indexVersion());

    // Edited (as root would, without changing permissions/ownership): still
    // suppressed so frequent writes to an unreadable log do not rebuild on
    // every check (MYP-754).
    try setMtimeNs(locked, 1_700_000_000, 0);
    try pokeAndWait(service);
    try testing.expectEqual(@as(u32, 1), service.status().builds);
    try pokeAndWait(service);
    try testing.expectEqual(@as(u32, 1), service.status().builds);

    // Made readable: chmod changes neither mtime nor size, only the ctime.
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.chmod(locked, 0o644)));
    try pokeAndWait(service);
    try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "aardvark")).len);
}

/// Replaces `name` in `tree` with a new file holding `data` (renamed over
/// it, as an editor or `cp` through a temporary would), then gives it the
/// mtime it had: the same size and mtime, to the nanosecond.
fn replaceKeepingMtime(tree: *const TestTree, name: []const u8, data: []const u8) !void {
    var path_buffer: paths.Buffer = undefined;
    const path = try tree.path(&path_buffer, name);
    var statx: linux.Statx = undefined;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.statx(
        linux.AT.FDCWD,
        path,
        0,
        .{ .MTIME = true, .SIZE = true },
        &statx,
    )));
    try testing.expectEqual(statx.size, data.len);
    var temporary_buffer: paths.Buffer = undefined;
    var temporary_name_buffer: paths.Buffer = undefined;
    const temporary_name = try std.mem.print(&temporary_name_buffer, "{s}.new", .{name});
    try tree.write(temporary_name, data);
    const temporary = try tree.path(&temporary_buffer, temporary_name);
    try setMtimeNs(temporary, @intCast(statx.mtime.sec), @intCast(statx.mtime.nsec));
    try sys.rename(temporary, path);
}

test "content service: a file replaced keeping its size and mtime is indexed again" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.root.write("notes.txt", "the otterword is here\n");
    var path_buffer: paths.Buffer = undefined;
    try setMtimeNs(try fixture.root.path(&path_buffer, "notes.txt"), 1_700_000_000, 123_456_789);
    {
        const service = try fixture.start();
        defer service.shutdown();
        try waitChecks(service, 1);
        try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "otterword")).len);
    }

    // While it was not running: found on start.
    try replaceKeepingMtime(&fixture.root, "notes.txt", "the zebraword is here\n");
    const service = try fixture.start();
    defer service.shutdown();
    try waitChecks(service, 1);
    try testing.expectEqual(@as(usize, 0), (try fixture.find(service, "otterword")).len);
    try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "zebraword")).len);

    // While it runs.
    try replaceKeepingMtime(&fixture.root, "notes.txt", "the lemurword is here\n");
    try pokeAndWait(service);
    try testing.expectEqual(@as(usize, 0), (try fixture.find(service, "zebraword")).len);
    try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "lemurword")).len);

    // An extracted document: its cached text is keyed by mtime and size,
    // and must not be reused.
    if (!haveTool("zip") or !haveTool("unzip")) return;
    var stage = try TestTree.init();
    defer stage.deinit();
    const odt_text = "<?xml version=\"1.0\"?><office:document-content><text:p>{s} notes</text:p></office:document-content>";
    var xml_buffer: [256]u8 = undefined;
    try stage.write("mimetype", "application/vnd.oasis.opendocument.text");
    try stage.write("a/mimetype", "application/vnd.oasis.opendocument.text");
    try stage.write("content.xml", try std.mem.print(&xml_buffer, odt_text, .{"wombat"}));
    try stage.write("a/content.xml", try std.mem.print(&xml_buffer, odt_text, .{"walrus"}));
    var odt_buffer: paths.Buffer = undefined;
    const odt = try fixture.root.path(&odt_buffer, "doc.odt");
    var other_buffer: paths.Buffer = undefined;
    const other = try fixture.root.path(&other_buffer, "doc.odt.new");
    var a_buffer: paths.Buffer = undefined;
    // Stored, not deflated: both zips the same size.
    for ([_][]const u8{ stage.absolute, try stage.path(&a_buffer, "a") }, [_][]const u8{ odt, other }) |folder, zip_path| {
        const result = try std.process.run(testing.allocator, testing.io, .{
            .argv = &.{ "zip", "-0", "-q", "-X", zip_path, "mimetype", "content.xml" },
            .cwd = .{ .path = folder },
        });
        testing.allocator.free(result.stdout);
        testing.allocator.free(result.stderr);
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    }
    try setMtimeNs(odt, 1_700_000_000, 0);
    try pokeAndWait(service);
    try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "wombat")).len);
    var walrus_buffer: paths.Buffer = undefined;
    const walrus_zip = try readAll(other, &walrus_buffer);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.unlink(other)));
    try replaceKeepingMtime(&fixture.root, "doc.odt", walrus_zip);
    try pokeAndWait(service);
    try testing.expectEqual(@as(usize, 0), (try fixture.find(service, "wombat")).len);
    try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "walrus")).len);
}

fn readAll(path: [:0]const u8, buffer: []u8) ![]const u8 {
    const fd = try sys.openRegular(path);
    defer sys.close(fd);
    const bytes_read = linux.read(fd, buffer.ptr, buffer.len);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(bytes_read));
    try testing.expect(bytes_read < buffer.len);
    return buffer[0..bytes_read];
}

fn setMtimeNs(path: [*:0]const u8, sec: isize, nsec: isize) !void {
    const times = [2]linux.timespec{
        .{ .sec = sec, .nsec = nsec },
        .{ .sec = sec, .nsec = nsec },
    };
    const rc = linux.utimensat(linux.AT.FDCWD, path, &times, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
}

test "content service: shutdown cancellation does not poison TextCache with empty file" {
    var tree = try TestTree.init();
    defer tree.deinit();
    var cache_dir = try TestTree.init();
    defer cache_dir.deinit();
    try tree.write("doc.pdf", "not a pdf");
    var path_buffer: paths.Buffer = undefined;
    const pdf = try tree.path(&path_buffer, "doc.pdf");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pool = try Pool.create(testing.allocator, testing.io, 0);
    defer pool.destroy();
    var service: ContentService = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .root = tree.absolute,
        .cache_path = undefined,
        .text_cache = try TextCache.init(testing.allocator, cache_dir.absolute),
        .search_pool = pool,
        .build_pool = pool,
        .options = .{ .extract_retry_backoff_ns = 0 },
        .worker = .{
            .thread_id = std.Thread.getCurrentId(),
            .retry_arena = .init(testing.allocator),
        },
    };
    defer service.text_cache.deinit(testing.allocator);
    defer service.worker.retry_arena.deinit();
    const doc_stat = content_list.stat(pdf, .document).?;
    var docs = [_]content.DocIn{.{
        .path = pdf,
        .mtime = doc_stat.mtime,
        .size = doc_stat.size,
        .source = .extracted,
    }};
    service.commitRetry(&.{&.{.{
        .doc = docs[0],
        .attempts = extract_retries_max - 1,
        .next_retry_ns = 0,
    }}});

    // Cancellation via leaveOut must not count toward permanent_tool_fail.
    const cancelled_out = service.leaveOut(
        arena,
        &docs,
        &.{0},
        &.{extract_retries_max - 1},
        &.{extract_retries_max - 1},
        &[_]?ExtractContext.Failure{.{ .err = error.Cancelled }},
        &.{},
        &.{},
        sys.monotonicNs(),
    ).?;
    try testing.expect(!service.textCached(docs[0]));
    try testing.expectEqual(@as(usize, 0), cancelled_out.docs.len);
    try testing.expectEqual(@as(u8, extract_retries_max - 1), cancelled_out.retry[0].attempts);

    // Setting stop during extractMissing returns null before leaveOut can poison TextCache.
    service.stop.store(true, .release);
    try testing.expect(service.extractMissing(arena, &docs, false, null) == null);
    try testing.expect(!service.textCached(docs[0]));
}

test "content service: searchUntilWith returns the index version captured before searching" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.root.write("doc1.txt", "unique ephemeral token\n");
    try fixture.root.write("doc2.txt", "unique ephemeral token\n");

    const service = try fixture.startWith(.{
        .refresh_interval_ns = std.math.maxInt(u64),
        .poke_interval_ns_min = 0,
    });
    defer service.shutdown();
    try waitChecks(service, 1);
    try testing.expectEqual(@as(u64, 1), service.indexVersion());

    const Gate = struct {
        entered: std.atomic.Value(bool) = .init(false),
        release: std.atomic.Value(bool) = .init(false),
        pool: *Pool,

        fn hold(ctx: *@This(), item: usize) void {
            if (item == 0) {
                ctx.entered.store(true, .release);
                while (!ctx.release.load(.acquire)) sys.sleepUs(1_000);
            }
        }

        fn run(ctx: *@This()) void {
            ctx.pool.run(2, ctx, hold);
        }
    };
    var gate: Gate = .{ .pool = service.search_pool };
    const blocker = try std.Thread.spawn(.{}, Gate.run, .{&gate});
    errdefer {
        gate.release.store(true, .release);
        blocker.join();
    }
    while (!gate.entered.load(.acquire)) sys.sleepUs(1_000);

    const SearchJob = struct {
        service: *ContentService,
        version: u64 = 999,
        hits_count: usize = 0,

        fn run(job: *@This()) void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            var hits: std.ArrayList(Hit) = .empty;
            job.version = job.service.searchUntil(
                arena_state.allocator(),
                "ephemeral",
                10,
                null,
                &hits,
            ) catch 999;
            job.hits_count = hits.items.len;
        }
    };
    var job: SearchJob = .{ .service = service };
    const searcher = try std.Thread.spawn(.{}, SearchJob.run, .{&job});

    // Wait until searchUntilWith holds a Shared ref and is blocked in pool.run.
    while (true) {
        service.lock.lockSharedUncancelable(service.io);
        const refs = service.index.?.refs.load(.acquire);
        service.lock.unlockShared(service.io);
        if (refs >= 2) break;
        sys.sleepUs(1_000);
    }

    // Mutate version in-place like a concurrent re-extraction would.
    service.lock.lockUncancelable(service.io);
    service.index.?.version.store(2, .release);
    service.version.store(2, .release);
    service.lock.unlock(service.io);

    gate.release.store(true, .release);
    blocker.join();
    searcher.join();

    try testing.expectEqual(@as(u64, 1), job.version);
    try testing.expectEqual(@as(usize, 2), job.hits_count);
}

test "content service: unreadable subdirectory does not stall initial build or updates" {
    if (linux.geteuid() == 0) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try fixture.root.write("ok/note.txt", "initial chameleon word\n");
    try fixture.root.write("locked/secret.txt", "forbidden word\n");
    var locked_buf: paths.Buffer = undefined;
    const locked = try fixture.root.path(&locked_buf, "locked");
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.chmod(locked, 0o000)));
    defer _ = linux.chmod(locked, 0o700);

    var note_buf: paths.Buffer = undefined;
    const note = try fixture.root.path(&note_buf, "ok/note.txt");
    try setMtime(note, sys.nowSeconds() - 200);

    const service = try fixture.start();
    defer service.shutdown();
    try waitChecks(service, 1);

    const s = service.status();
    try testing.expect(s.ready);
    try testing.expect(!s.list_failed);
    try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "chameleon")).len);
    try testing.expectEqual(@as(usize, 0), (try fixture.find(service, "forbidden")).len);

    try fixture.root.write("ok/note.txt", "updated pangolin word\n");
    try setMtime(note, sys.nowSeconds() - 100);
    try pokeAndWait(service);
    try testing.expectEqual(@as(usize, 0), (try fixture.find(service, "chameleon")).len);
    try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "pangolin")).len);
}

test "content service: editing .ignore bumps name_changes so excluded files disappear" {
    const gpa = testing.allocator;
    var tmp = try sys.TestDir.init();
    defer tmp.deinit();
    var root_buf: paths.Buffer = undefined;
    var cache_buf: paths.Buffer = undefined;
    var files_idx_buf: paths.Buffer = undefined;
    try tmp.mkdir("root");
    try tmp.mkdir("cache");
    const root_dir = try tmp.path(&root_buf, "root");
    const cache_dir = try tmp.path(&cache_buf, "cache");
    const files_idx = try std.mem.print(&files_idx_buf, "{s}/files.idx", .{cache_dir});

    try tmp.write("root/.ignore", "");
    try tmp.write("root/waterbird.txt", "violetcormorant lives by the shore\n");

    const file_service = try Service.start(gpa, testing.io, root_dir, files_idx);
    defer file_service.shutdown();
    const deadline_ns = sys.monotonicNs() + 5 * std.time.ns_per_s;
    while (file_service.nameChanges() == null) {
        if (sys.monotonicNs() > deadline_ns) return error.Timeout;
        sys.sleepUs(2_000);
    }

    const content_service = try ContentService.startWith(
        gpa,
        testing.io,
        root_dir,
        cache_dir,
        file_service.contentPools(),
        .{ .names = file_service, .poke_interval_ns_min = 0 },
    );
    defer content_service.shutdown();
    try waitChecks(content_service, 1);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var hits: std.ArrayList(Hit) = .empty;
    defer hits.deinit(arena);
    _ = try content_service.searchUntil(arena, "violetcormorant", 10, null, &hits);
    try testing.expectEqual(@as(usize, 1), hits.items.len);

    const before_changes = file_service.nameChanges().?;
    try tmp.write("root/.ignore", "waterbird.txt\n");
    const wait_until_ns = sys.monotonicNs() + 5 * std.time.ns_per_s;
    while (true) {
        if (file_service.nameChanges()) |now_changes| {
            if (now_changes > before_changes) break;
        }
        if (sys.monotonicNs() > wait_until_ns) return error.Timeout;
        sys.sleepUs(2_000);
    }

    try pokeAndWait(content_service);
    _ = try content_service.searchUntil(arena, "violetcormorant", 10, null, &hits);
    try testing.expectEqual(@as(usize, 0), hits.items.len);
}

test "content service: diff tolerates truncated flags and listingReason tracks relist_pending" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const gpa = testing.allocator;
    const pool = fixture.build_pool;
    var docs = [_]content.DocIn{
        .{ .path = "/a.txt", .mtime = 1, .size = 5 },
        .{ .path = "/b.txt", .mtime = 1, .size = 5 },
    };
    const Empty = struct {
        fn read(
            _: *anyopaque,
            _: content.DocIn,
            _: *std.ArrayList(u8),
            _: std.mem.Allocator,
        ) std.mem.Allocator.Error!content.ReadOutcome {
            return .none;
        }
    };
    var unused: u8 = 0;
    var idx = try content.build(gpa, pool, &docs, .{ .read = Empty.read, .context = &unused }, null);

    // Simulate zero-filled MAP_PRIVATE flags making live() (0) smaller than actual non-removed docs (2).
    idx.docs_removed_count = 2;
    @memset(@constCast(idx.flags), 0);

    const shared = Shared.create(gpa, idx, 1) catch |err| {
        idx.deinit(gpa);
        return err;
    };
    var svc: ContentService = .{
        .gpa = gpa,
        .io = testing.io,
        .root = fixture.root.absolute,
        .cache_path = undefined,
        .text_cache = undefined,
        .search_pool = fixture.search_pool,
        .build_pool = fixture.build_pool,
        .options = .{},
        .worker = .{
            .thread_id = std.Thread.getCurrentId(),
            .retry_arena = .init(gpa),
            .listed_name_changes = 1,
            .listed_at_ns = sys.monotonicNs(),
        },
        .index = shared,
    };
    defer {
        for (svc.worker.unreadable.items) |entry| gpa.free(entry.path);
        svc.worker.unreadable.deinit(gpa);
        svc.worker.retry_arena.deinit();
        shared.release();
        svc.index = null;
    }

    const arena = fixture.arena_state.allocator();
    const diff_res = try svc.diff(arena, &docs);
    try testing.expectEqual(@as(usize, 0), diff_res.gone.len);
    try testing.expectEqual(@as(usize, 0), diff_res.added.len);

    // listingReason must detect relist_pending and commitListing must clear it.
    svc.worker.relist_pending = true;
    try testing.expectEqual(ListingReason.modified_relist, svc.listingReason(1, svc.worker.listed_at_ns).?);
    svc.commitListing(.{ .name_changes = 1, .listed_at_ns = svc.worker.listed_at_ns });
    try testing.expect(!svc.worker.relist_pending);
    try testing.expectEqual(@as(?ListingReason, null), svc.listingReason(1, svc.worker.listed_at_ns));

    // commitUnreadable records a denied read without a deadline.
    var failures: ReadFailures = .{};
    defer failures.deinit(gpa);
    try failures.denied.append(gpa, 1);
    svc.commitUnreadable(arena, .{ .whole = &docs }, &failures);
    try testing.expectEqual(@as(usize, 1), svc.worker.unreadable.items.len);
    try testing.expectEqualStrings("/b.txt", svc.worker.unreadable.items[0].path);
    try testing.expectEqual(@as(?u64, null), svc.worker.unreadable.items[0].retry_at_ns);
}

test "content service: a file whose read keeps failing is read again after a backoff, not by every listing" {
    // MYP-690: a .txt on a bad sector (EIO) or in a locked fscrypt folder
    // (ENOKEY) was added by every listing, an update each time.
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const gpa = testing.allocator;
    var docs = [_]content.DocIn{
        .{ .path = "/a.txt", .mtime = 1, .size = 5 },
        .{ .path = "/bad.txt", .mtime = 1, .size = 5 },
    };
    const Empty = struct {
        fn read(
            _: *anyopaque,
            _: content.DocIn,
            _: *std.ArrayList(u8),
            _: std.mem.Allocator,
        ) std.mem.Allocator.Error!content.ReadOutcome {
            return .none;
        }
    };
    var unused: u8 = 0;
    const reader: content.TextReader = .{ .read = Empty.read, .context = &unused };
    const built = try content.build(gpa, fixture.build_pool, docs[0..1], reader, null);
    const shared = try Shared.create(gpa, built, 1);
    const backoff_ns = 60 * std.time.ns_per_s;
    var service: ContentService = .{
        .gpa = gpa,
        .io = testing.io,
        .root = fixture.root.absolute,
        .cache_path = undefined,
        .text_cache = undefined,
        .search_pool = fixture.search_pool,
        .build_pool = fixture.build_pool,
        .options = .{ .read_retry_backoff_ns = backoff_ns },
        .worker = .{
            .thread_id = std.Thread.getCurrentId(),
            .retry_arena = .init(gpa),
        },
        .index = shared,
    };
    defer {
        for (service.worker.unreadable.items) |entry| gpa.free(entry.path);
        service.worker.unreadable.deinit(gpa);
        service.worker.retry_arena.deinit();
        shared.release();
    }
    const arena = fixture.arena_state.allocator();
    var failures: ReadFailures = .{};
    defer failures.deinit(gpa);
    try failures.unavailable.append(gpa, 1);

    // The build could not read it: left out of the listings while it waits.
    var before_ns = sys.monotonicNs();
    service.commitUnreadable(arena, .{ .whole = &docs }, &failures);
    try testing.expectEqual(@as(usize, 1), service.worker.unreadable.items.len);
    var entry = service.worker.unreadable.items[0];
    try testing.expectEqualStrings("/bad.txt", entry.path);
    try testing.expectEqual(@as(u8, 1), entry.attempts);
    try testing.expect(entry.retry_at_ns.? >= before_ns + backoff_ns);
    try testing.expectEqual(@as(usize, 0), (try service.diff(arena, &docs)).added.len);

    // Due: read again; failing again, it waits twice as long.
    service.worker.unreadable.items[0].retry_at_ns = 0;
    const due = try service.diff(arena, &docs);
    try testing.expectEqual(@as(usize, 1), due.added.len);
    try testing.expectEqualStrings("/bad.txt", due.added[0].path);
    before_ns = sys.monotonicNs();
    service.commitUnreadable(arena, .{ .whole = &docs }, &failures);
    try testing.expectEqual(@as(usize, 1), service.worker.unreadable.items.len);
    entry = service.worker.unreadable.items[0];
    try testing.expectEqual(@as(u8, 2), entry.attempts);
    try testing.expect(entry.retry_at_ns.? >= before_ns + 2 * backoff_ns);
    try testing.expectEqual(@as(usize, 0), (try service.diff(arena, &docs)).added.len);

    // Read again before it was due (a whole build reads every file): the
    // wait stays as it was.
    service.commitUnreadable(arena, .{ .whole = &docs }, &failures);
    try testing.expectEqual(@as(usize, 1), service.worker.unreadable.items.len);
    try testing.expectEqual(@as(u8, 2), service.worker.unreadable.items[0].attempts);
    try testing.expectEqual(entry.retry_at_ns, service.worker.unreadable.items[0].retry_at_ns);

    // Changed meanwhile: read again at once, and its count starts over.
    var edited = docs;
    edited[1].mtime = 2;
    try testing.expectEqual(@as(usize, 1), (try service.diff(arena, &edited)).added.len);
    service.commitUnreadable(arena, .{ .whole = &edited }, &failures);
    try testing.expectEqual(@as(u8, 1), service.worker.unreadable.items[0].attempts);
}

test "content service: content.idx deleted while running is written again, not built in the heap" {
    // MYP-707: a cleaner emptied ~/.cache, then a file was edited. Appending
    // to the gone file failed, and the whole index was built in memory.
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.root.write("a.txt", "the first quetzalword\n");
    const service = try fixture.start();
    defer service.shutdown();
    try waitChecks(service, 1);
    var saved_buffer: paths.Buffer = undefined;
    const saved = try fixture.cache.path(&saved_buffer, "content.idx");
    try testing.expect(sys.isRegular(saved));

    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.unlink(saved)));
    var path_buffer: paths.Buffer = undefined;
    try fixture.root.write("a.txt", "the second axolotlword\n");
    try setMtime(try fixture.root.path(&path_buffer, "a.txt"), sys.nowSeconds() - 100);
    try pokeAndWait(service);
    try testing.expectEqual(@as(u32, 1), service.status().updates);
    try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "axolotlword")).len);
    try testing.expect(sys.isRegular(saved));
    service.lock.lockSharedUncancelable(service.io);
    defer service.lock.unlockShared(service.io);
    try testing.expectEqual(.mapped, service.current().?.backing);
}

/// Writes an OpenDocument text at `out` whose text is `word` and "notes",
/// stored rather than deflated: two of them with words of one length have
/// the same size.
fn writeOdt(out: [:0]const u8, word: []const u8) !void {
    var stage = try TestTree.init();
    defer stage.deinit();
    var xml_buffer: [256]u8 = undefined;
    try stage.write("mimetype", "application/vnd.oasis.opendocument.text");
    try stage.write("content.xml", try std.mem.print(
        &xml_buffer,
        "<?xml version=\"1.0\"?><office:document-content><text:p>{s} notes</text:p></office:document-content>",
        .{word},
    ));
    const unlinked = linux.errno(linux.unlink(out));
    try testing.expect(unlinked == .SUCCESS or unlinked == .NOENT);
    const result = try std.process.run(testing.allocator, testing.io, .{
        .argv = &.{ "zip", "-0", "-q", "-X", out, "mimetype", "content.xml" },
        .cwd = .{ .path = stage.absolute },
    });
    testing.allocator.free(result.stdout);
    testing.allocator.free(result.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
}

test "content service: a folder of documents renamed keeps their texts instead of extracting them again" {
    // MYP-708: the text cache is keyed by path, and `mv ~/Documents ~/Docs`
    // extracted every document again, then deleted the texts it had.
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    if (!haveTool("zip") or !haveTool("unzip")) return error.SkipZigTest;
    try fixture.root.mkdir("papers");
    var odt_buffer: paths.Buffer = undefined;
    try writeOdt(try fixture.root.path(&odt_buffer, "papers/doc.odt"), "quokka");
    const service = try fixture.start();
    defer service.shutdown();
    try waitChecks(service, 1);
    try testing.expectEqual(@as(u32, 1), service.status().extractions);

    var from_buffer: paths.Buffer = undefined;
    var to_buffer: paths.Buffer = undefined;
    try sys.rename(
        try fixture.root.path(&from_buffer, "papers"),
        try fixture.root.path(&to_buffer, "archive"),
    );
    try pokeAndWait(service);
    try testing.expectEqual(@as(u32, 1), service.status().extractions);
    const hits = try fixture.find(service, "quokka");
    try testing.expectEqual(@as(usize, 1), hits.len);
    try testing.expect(std.mem.endsWith(u8, hits[0].path, "/archive/doc.odt"));
    try testing.expect(hits[0].extracted);
    try testing.expectEqual(@as(usize, 1), try countText(service, ""));
}

test "content service: a document replaced under the same mtime and size keeps its text until extracting again works" {
    // MYP-724: its cached text was deleted before extracting the new file,
    // and when that failed for now the document left the search.
    if (linux.geteuid() == 0) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    if (!haveTool("zip") or !haveTool("unzip")) return error.SkipZigTest;
    var odt_buffer: paths.Buffer = undefined;
    const odt = try fixture.root.path(&odt_buffer, "doc.odt");
    try writeOdt(odt, "wombat");
    try setMtimeNs(odt, 1_700_000_000, 0);
    var stage = try TestTree.init();
    defer stage.deinit();
    var other_buffer: paths.Buffer = undefined;
    const other = try stage.path(&other_buffer, "other.odt");
    try writeOdt(other, "walrus");
    var walrus_buffer: paths.Buffer = undefined;
    const walrus_zip = try readAll(other, &walrus_buffer);

    const service = try fixture.startWith(.{
        .refresh_interval_ns = std.math.maxInt(u64),
        .poke_interval_ns_min = 0,
        .cache_write_backoff_ns = 0,
    });
    defer service.shutdown();
    try waitChecks(service, 1);
    try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "wombat")).len);
    const builds = service.status().builds;

    // Replaced, and its text cannot be written for now (a full disk).
    try replaceKeepingMtime(&fixture.root, "doc.odt", walrus_zip);
    var text_dir_buffer: paths.Buffer = undefined;
    const text_dir = try fixture.cache.path(&text_dir_buffer, "text");
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.chmod(text_dir, 0o500)));
    defer _ = linux.chmod(text_dir, 0o700);
    try pokeAndWait(service);
    try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "wombat")).len);
    try testing.expectEqual(@as(usize, 1), try countText(service, ""));
    // Nothing to build meanwhile: in an index of one document, counted as
    // removed, it was rebuilt whole at every check.
    try pokeAndWait(service);
    try testing.expectEqual(builds, service.status().builds);

    // Writable again: extracted at the next check, the old text replaced.
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.chmod(text_dir, 0o700)));
    try pokeAndWait(service);
    try testing.expectEqual(@as(usize, 0), (try fixture.find(service, "wombat")).len);
    try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "walrus")).len);
    try testing.expectEqual(@as(usize, 1), try countText(service, ""));
}

/// What each publish showed, recorded by `on_published`.
const Publishes = struct {
    service: std.atomic.Value(?*ContentService) = .init(null),
    count: usize = 0,
    docs: [4]usize = @splat(0),
    extracted: [4]usize = @splat(0),

    fn record(context: ?*anyopaque) void {
        const publishes: *Publishes = @ptrCast(@alignCast(context.?));
        // Set once `startWith` returns, which the first check may beat.
        const service = for (0..2000) |_| {
            if (publishes.service.load(.acquire)) |service| break service;
            sys.sleepUs(1_000);
        } else return;
        if (publishes.count == publishes.docs.len) return;
        const status_now = service.status();
        publishes.docs[publishes.count] = status_now.docs;
        publishes.extracted[publishes.count] = status_now.extracted;
        publishes.count += 1;
    }
};

test "content service: the first build publishes plain text before extracting documents" {
    // MYP-728: with no index, nothing could be found, not even plain text,
    // until every PDF had been extracted (minutes for a few thousand).
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    if (!haveTool("zip") or !haveTool("unzip")) return error.SkipZigTest;
    try fixture.root.write("a.txt", "plain kiwiword here\n");
    var odt_buffer: paths.Buffer = undefined;
    try writeOdt(try fixture.root.path(&odt_buffer, "doc.odt"), "quokka");
    {
        var publishes: Publishes = .{};
        const service = try fixture.startWith(.{
            .refresh_interval_ns = std.math.maxInt(u64),
            .poke_interval_ns_min = 0,
            .on_published = .{ .callback = Publishes.record, .context = &publishes },
        });
        publishes.service.store(service, .release);
        defer service.shutdown();
        try waitChecks(service, 1);
        // The plain file alone first, then the document added by an update.
        try testing.expectEqual(@as(usize, 2), publishes.count);
        try testing.expectEqual(@as(usize, 1), publishes.docs[0]);
        try testing.expectEqual(@as(usize, 0), publishes.extracted[0]);
        try testing.expectEqual(@as(usize, 2), publishes.docs[1]);
        try testing.expectEqual(@as(usize, 1), publishes.extracted[1]);
        try testing.expectEqual(@as(u32, 2), service.status().builds);
        try testing.expectEqual(@as(u32, 1), service.status().updates);
        try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "kiwiword")).len);
        try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "quokka")).len);
    }

    // Restarted with every text cached: one whole build again.
    var saved_buffer: paths.Buffer = undefined;
    const saved = try fixture.cache.path(&saved_buffer, "content.idx");
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.unlink(saved)));
    const restarted = try fixture.start();
    defer restarted.shutdown();
    try waitChecks(restarted, 1);
    try testing.expectEqual(@as(u32, 1), restarted.status().builds);
    try testing.expectEqual(@as(u32, 0), restarted.status().extractions);
    try testing.expectEqual(@as(usize, 1), (try fixture.find(restarted, "quokka")).len);
}

test "content service: a failed extraction found without listing outlives the index it came from" {
    // A check that only stat'ed the indexed files takes their paths from
    // the index in use. Their retry entries were copied once that index
    // had been let go (unmapped), reading freed memory.
    if (linux.geteuid() == 0) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    if (!haveTool("zip") or !haveTool("unzip")) return error.SkipZigTest;
    var odt_buffer: paths.Buffer = undefined;
    const odt = try fixture.root.path(&odt_buffer, "doc.odt");
    try writeOdt(odt, "wombat");
    var stage = try TestTree.init();
    defer stage.deinit();
    var other_buffer: paths.Buffer = undefined;
    const other = try stage.path(&other_buffer, "other.odt");
    try writeOdt(other, "walrus");
    var walrus_buffer: paths.Buffer = undefined;
    const walrus_zip = try readAll(other, &walrus_buffer);
    var names_path_buffer: paths.Buffer = undefined;
    const names_path = try fixture.cache.path(&names_path_buffer, "files.idx");
    const root = fixture.root.absolute;
    const names = try Service.start(testing.allocator, testing.io, root, names_path);
    defer names.shutdown();
    _ = try Service.waitNames(names, null);
    const service = try fixture.startWith(.{
        .refresh_interval_ns = std.math.maxInt(u64),
        .poke_interval_ns_min = 0,
        .removed_percent_max = 100,
        .names = names,
    });
    defer service.shutdown();
    try waitChecks(service, 1);
    try testing.expectEqual(@as(usize, 1), (try fixture.find(service, "wombat")).len);

    // Edited in place (no name change, so no listing), and its text
    // cannot be written: taken out of the index, kept to retry.
    var text_dir_buffer: paths.Buffer = undefined;
    const text_dir = try fixture.cache.path(&text_dir_buffer, "text");
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.chmod(text_dir, 0o500)));
    defer _ = linux.chmod(text_dir, 0o700);
    try fixture.root.write("doc.odt", walrus_zip);
    try setMtime(odt, sys.nowSeconds() - 100);
    const listings = service.status().listings;
    try pokeAndWait(service);
    try testing.expectEqual(listings, service.status().listings);
    try testing.expectEqual(@as(usize, 0), (try fixture.find(service, "wombat")).len);
    try testing.expectEqual(@as(u32, 1), service.status().updates);
}

test "content service: a moved document takes a cached text only when nothing else shares its name, size and times" {
    // Files copied with `cp -a` or unpacked together can share name, mtime,
    // size and (coarse) ctime: one could get another one's text.
    var cache_dir = try TestTree.init();
    defer cache_dir.deinit();
    const gpa = testing.allocator;
    const pool = try Pool.create(gpa, testing.io, 0);
    defer pool.destroy();
    const extracted: content.DocIn = .{
        .path = "",
        .mtime = 1_700_000_000_000_000_000,
        .size = 100,
        .source = .extracted,
        .ctime = 1_700_000_000_000_000_001,
    };
    var indexed: [3]content.DocIn = @splat(extracted);
    indexed[0].path = "/home/u/one/report.pdf";
    indexed[1].path = "/home/u/two/report.pdf";
    indexed[2].path = "/home/u/three/notes.pdf";
    const Empty = struct {
        fn read(
            _: *anyopaque,
            _: content.DocIn,
            _: *std.ArrayList(u8),
            _: std.mem.Allocator,
        ) std.mem.Allocator.Error!content.ReadOutcome {
            return .none;
        }
    };
    var unused: u8 = 0;
    const reader: content.TextReader = .{ .read = Empty.read, .context = &unused };
    const shared = try Shared.create(gpa, try content.build(gpa, pool, &indexed, reader, null), 1);
    var service: ContentService = .{
        .gpa = gpa,
        .io = testing.io,
        .root = "/home/u",
        .cache_path = undefined,
        .text_cache = try TextCache.init(gpa, cache_dir.absolute),
        .search_pool = pool,
        .build_pool = pool,
        .options = .{},
        .worker = .{
            .thread_id = std.Thread.getCurrentId(),
            .retry_arena = .init(gpa),
        },
        .index = shared,
    };
    defer {
        service.text_cache.deinit(gpa);
        service.worker.retry_arena.deinit();
        shared.release();
    }
    var path_buffer: paths.Buffer = undefined;
    try sys.writeFile(service.text_cache.path(&path_buffer, indexed[0]).?, "first words");
    try sys.writeFile(service.text_cache.path(&path_buffer, indexed[1]).?, "second words");
    try sys.writeFile(service.text_cache.path(&path_buffer, indexed[2]).?, "third words");
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Both report.pdf moved: which text is whose cannot be told, both are
    // extracted again. notes.pdf alone has its key: it keeps its text.
    var moved: [3]content.DocIn = @splat(extracted);
    moved[0].path = "/home/u/new/one/report.pdf";
    moved[1].path = "/home/u/new/two/report.pdf";
    moved[2].path = "/home/u/new/three/notes.pdf";
    var all_gone = [_]u32{ 0, 1, 2 };
    service.adoptMoved(arena, .{ .gone = &all_gone, .added = &moved });
    try testing.expect(!service.textCached(moved[0]));
    try testing.expect(!service.textCached(moved[1]));
    try testing.expectEqual(@as(u64, "third words".len), service.text_cache.size(moved[2]));

    // One of them moved, and another file of that name, size and times
    // came: neither is trusted.
    var arrived: [2]content.DocIn = @splat(extracted);
    arrived[0].path = "/home/u/elsewhere/report.pdf";
    arrived[1].path = "/home/u/copy/report.pdf";
    var first_gone = [_]u32{0};
    service.adoptMoved(arena, .{ .gone = &first_gone, .added = &arrived });
    try testing.expect(!service.textCached(arrived[0]));
    try testing.expect(!service.textCached(arrived[1]));

    // One went and one came: the same file, its text kept.
    service.adoptMoved(arena, .{ .gone = &first_gone, .added = arrived[0..1] });
    try testing.expectEqual(@as(u64, "first words".len), service.text_cache.size(arrived[0]));
}
