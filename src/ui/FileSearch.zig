//! File-name searches off the UI thread.
//!
//! A file search takes the file index's lock exclusively (it updates the
//! engines' refinement caches), and the thread that applies inotify events
//! holds the same lock while it applies a batch; the search then stats up
//! to a thousand files for their recency. On the UI thread every keystroke
//! of the Files view, and of the root view from three letters, waited for
//! all of it, longer the busier the disk (#94). Here the UI posts the latest
//! query and keeps typing; one worker runs the newest query (stale ones in
//! between are skipped) and hands the result back on the GTK main loop.

const std = @import("std");
const index = @import("index");
const core = @import("core");
const os = @import("os");
const MainLoopQueue = @import("../sys/MainLoopQueue.zig").MainLoopQueue;

const FileSearch = @This();

const log = std.log.scoped(.file_search);

/// Longer queries are cut to this many bytes (the index packs them into
/// fewer still); compare results against `clip(query)`, not the query typed.
pub const query_bytes_max = 1024;

gpa: std.mem.Allocator,
io: std.Io,
service: *index.Service,
on_result: Callback,
/// Handed back to `on_result` with each result.
context: ?*anyopaque,
thread: std.Thread = undefined,
lock: std.Io.Mutex = .init,
deliveries: MainLoopQueue(*Result) = undefined,
/// Bumped by every `submit`; the worker sleeps on it.
generation: std.atomic.Value(u32) = .init(0),
stop: std.atomic.Value(bool) = .init(false),
query: core.FixedStr(query_bytes_max) = .{},
limit: usize = 0,
query_start_ns: u64 = 0,

/// Owned by the receiver of `Callback`, which frees it with `destroy`.
pub const Result = struct {
    /// The request it answers; also the worker's futex word (`submit` bumps
    /// it and wakes the worker on it).
    generation: u32,
    /// When the keystroke that asked for it happened (latency stats).
    start_ns: u64,
    search_ns: u64,
    query: []const u8,
    /// Hits asked for at most.
    limit: usize,
    /// Best first; the paths live in `arena`.
    hits: []index.Live.Hit,
    /// Why the search stopped short (then `hits` is empty).
    err: ?std.mem.Allocator.Error = null,
    arena: std.heap.ArenaAllocator,

    pub fn destroy(result: *Result, gpa: std.mem.Allocator) void {
        result.arena.deinit();
        gpa.destroy(result);
    }
};

/// Called on the GTK main loop; takes ownership of `result`.
pub const Callback = *const fn (result: *Result, context: ?*anyopaque) void;

pub const StartError = std.mem.Allocator.Error || std.Thread.SpawnError;

/// The part of `query` a search runs: whole UTF-8 characters, at most
/// `query_bytes_max` bytes.
pub fn clip(query: []const u8) []const u8 {
    return query[0..core.utf8.floorBoundary(query, query_bytes_max)];
}

/// Starts the worker. `service` must outlive it.
pub fn start(
    gpa: std.mem.Allocator,
    io: std.Io,
    service: *index.Service,
    on_result: Callback,
    context: ?*anyopaque,
) StartError!*FileSearch {
    const file_search = try gpa.create(FileSearch);
    errdefer gpa.destroy(file_search);
    file_search.* = .{
        .gpa = gpa,
        .io = io,
        .service = service,
        .on_result = on_result,
        .context = context,
    };
    file_search.deliveries = .{
        .gpa = gpa,
        .io = io,
        .stop = &file_search.stop,
        .context = file_search,
        .deliver_fn = &deliver,
        .destroy_fn = &destroyResult,
    };
    file_search.thread = try std.Thread.spawn(.{}, run, .{file_search});
    // The name only shows in tools like top: a thread without one works.
    file_search.thread.setName(io, "lm-fsearch") catch {};
    return file_search;
}

/// Stops and joins the worker (after the search under way, if any), and
/// cancels any results still queued on the GTK main loop. Main thread only.
pub fn shutdown(file_search: *FileSearch) void {
    {
        file_search.lock.lockUncancelable(file_search.io);
        defer file_search.lock.unlock(file_search.io);
        file_search.stop.store(true, .release);
        _ = file_search.generation.fetchAdd(1, .release);
    }
    file_search.io.futexWake(u32, &file_search.generation.raw, 1);
    file_search.thread.join();
    file_search.deliveries.drain();
    file_search.gpa.destroy(file_search);
}

/// Bumps `counter` with wraparound, skipping 0 (which `Inflight.forget()`
/// reserves as its cleared sentinel).
fn nextGeneration(counter: *std.atomic.Value(u32)) u32 {
    while (true) {
        const current = counter.load(.monotonic);
        var next = current +% 1;
        if (next == 0) next = 1;
        if (counter.cmpxchgWeak(current, next, .release, .monotonic) == null) return next;
    }
}

/// Asks for the best `limit` files for `clip(query)`; returns its
/// generation. Results of older generations still in flight should be
/// dropped by the receiver. Thread-safe.
pub fn submit(file_search: *FileSearch, query: []const u8, limit: usize, start_ns: u64) u32 {
    const generation = blk: {
        file_search.lock.lockUncancelable(file_search.io);
        defer file_search.lock.unlock(file_search.io);
        file_search.query.set(clip(query));
        file_search.limit = limit;
        file_search.query_start_ns = start_ns;
        break :blk nextGeneration(&file_search.generation);
    };
    file_search.io.futexWake(u32, &file_search.generation.raw, 1);
    return generation;
}

fn run(file_search: *FileSearch) void {
    var seen: u32 = 0;
    while (true) {
        while (file_search.generation.load(.acquire) == seen) {
            if (file_search.stop.load(.acquire)) break;
            file_search.io.futexWaitUncancelable(u32, &file_search.generation.raw, seen);
        }
        if (file_search.stop.load(.acquire)) return;

        const result = file_search.gpa.create(Result) catch {
            // Drop this query rather than spin on it: the next keystroke
            // asks again.
            seen = file_search.generation.load(.acquire);
            log.warn("file search: out of memory", .{});
            continue;
        };
        result.* = .{
            .generation = 0,
            .start_ns = 0,
            .search_ns = 0,
            .query = "",
            .limit = 0,
            .hits = &.{},
            .arena = .init(file_search.gpa),
        };
        seen = file_search.takeQuery(result);

        const now_ns = os.monotonicNs();
        var hits: std.ArrayList(index.Live.Hit) = .empty;
        if (result.err == null) {
            file_search.service.search(
                result.arena.allocator(),
                result.query,
                result.limit,
                &hits,
            ) catch |err| {
                result.err = err;
                hits = .empty;
            };
        }
        result.search_ns = os.monotonicNs() - now_ns;
        result.hits = hits.items;
        // A newer query arrived meanwhile, or shutdown began: drop it.
        const superseded = file_search.generation.load(.acquire) != seen;
        if (file_search.stop.load(.acquire) or superseded) {
            result.destroy(file_search.gpa);
            continue;
        }
        if (!file_search.deliveries.post(result) and file_search.stop.load(.acquire)) return;
    }
}

fn destroyResult(gpa: std.mem.Allocator, result: *Result) void {
    result.destroy(gpa);
}

fn deliver(context: *anyopaque, result: *Result) void {
    const file_search: *FileSearch = @ptrCast(@alignCast(context));
    file_search.on_result(result, file_search.context);
}

/// The query asked for, into `result` (its generation, start, text, limit);
/// the generation it is, which the worker has now seen.
fn takeQuery(file_search: *FileSearch, result: *Result) u32 {
    const arena = result.arena.allocator();
    file_search.lock.lockUncancelable(file_search.io);
    defer file_search.lock.unlock(file_search.io);
    const seen = file_search.generation.load(.acquire);
    result.generation = seen;
    result.start_ns = file_search.query_start_ns;
    result.limit = file_search.limit;
    result.query = arena.dupe(u8, file_search.query.slice()) catch |err| blk: {
        result.err = err;
        break :blk "";
    };
    return seen;
}

test "nextGeneration wraps u32 without overflowing or hitting sentinel 0" {
    var counter: std.atomic.Value(u32) = .init(std.math.maxInt(u32) - 1);
    try std.testing.expectEqual(std.math.maxInt(u32), nextGeneration(&counter));
    try std.testing.expectEqual(@as(u32, 1), nextGeneration(&counter));
    try std.testing.expectEqual(@as(u32, 2), nextGeneration(&counter));
}

const testing = std.testing;
const glib = @import("glib");

/// Takes the results the worker delivers on the main loop.
const Probe = struct {
    results: std.ArrayList(*Result) = .empty,

    fn onResult(result: *Result, context: ?*anyopaque) void {
        const probe: *Probe = @ptrCast(@alignCast(context.?));
        probe.results.append(testing.allocator, result) catch result.destroy(testing.allocator);
    }

    /// Pumps the main loop until the result of `generation` comes (10 s
    /// at most); the others delivered meanwhile are dropped (stale).
    fn waitFor(probe: *Probe, generation: u32) !*Result {
        const until_ns = os.monotonicNs() + 10 * std.time.ns_per_s;
        while (true) {
            while (probe.results.pop()) |result| {
                if (result.generation == generation) return result;
                result.destroy(testing.allocator);
            }
            if (os.monotonicNs() > until_ns) return error.Timeout;
            if (!glib.loop.iterate(false)) {
                _ = std.os.linux.poll(&[0]std.os.linux.pollfd{}, 0, 1);
            }
        }
    }

    /// Pumps the main loop for `ms`.
    fn pump(probe: *Probe, ms: u64) void {
        _ = probe;
        const until_ns = os.monotonicNs() + ms * std.time.ns_per_ms;
        while (os.monotonicNs() < until_ns) {
            if (!glib.loop.iterate(false)) {
                _ = std.os.linux.poll(&[0]std.os.linux.pollfd{}, 0, 1);
            }
        }
    }

    fn deinit(probe: *Probe) void {
        for (probe.results.items) |result| result.destroy(testing.allocator);
        probe.results.deinit(testing.allocator);
    }
};

fn hasName(hits: []const index.Live.Hit, name: []const u8) bool {
    for (hits) |hit| {
        if (std.mem.endsWith(u8, hit.path, name) and hit.path[hit.path.len - name.len - 1] == '/') return true;
    }
    return false;
}

test "the worker answers from the index, the newest query only, and shuts down clean" {
    const gpa = testing.allocator;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try os.tmpDirAbs(&temporary, &root_buffer);
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    for ([_][]const u8{ "zebra_report.txt", "zebra_notes.md", "other.txt" }) |name| {
        try os.writeFile(try std.mem.printSentinel(&path_buffer, "{s}/{s}", .{ root, name }, 0), "x");
    }
    var index_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const index_path = try std.mem.printSentinel(
        &index_buffer,
        "{s}/../lumen-test-{s}.idx",
        .{ root, temporary.sub_path },
        0,
    );
    defer _ = std.os.linux.unlink(index_path);
    const service = try index.Service.start(gpa, testing.io, root, index_path);
    defer service.shutdown();

    var probe: Probe = .{};
    defer probe.deinit();
    const file_search = try start(gpa, testing.io, service, &Probe.onResult, &probe);
    var stopped = false;
    defer if (!stopped) file_search.shutdown();

    // The first scan finds them (asked again until it has).
    const answer = for (0..200) |_| {
        const result = try probe.waitFor(file_search.submit("zebra", 10, 7));
        if (hasName(result.hits, "zebra_report.txt") and hasName(result.hits, "zebra_notes.md")) break result;
        result.destroy(gpa);
        os.sleepUs(20_000);
    } else return error.TestUnexpectedResult;
    defer answer.destroy(gpa);
    try testing.expectEqualStrings("zebra", answer.query);
    try testing.expectEqual(@as(usize, 10), answer.limit);
    try testing.expectEqual(@as(u64, 7), answer.start_ns);
    try testing.expect(!hasName(answer.hits, "other.txt"));

    // Typed fast: whatever comes of the others is older than the last,
    // which answers for its own query and limit.
    var last_generation: u32 = 0;
    for ([_][]const u8{ "z", "ze", "zeb", "zebr", "zebra", "zebra_r" }) |typed| {
        last_generation = file_search.submit(typed, 1, 0);
    }
    const last = try probe.waitFor(last_generation);
    defer last.destroy(gpa);
    try testing.expectEqualStrings("zebra_r", last.query);
    try testing.expectEqual(@as(usize, 1), last.hits.len);
    try testing.expect(hasName(last.hits, "zebra_report.txt"));
    probe.pump(20);
    for (probe.results.items) |result| try testing.expect(result.generation != last_generation);

    // A query asked right before shutting down is not delivered.
    _ = file_search.submit("zebra", 10, 0);
    stopped = true;
    file_search.shutdown();
    const delivered = probe.results.items.len;
    probe.pump(20);
    try testing.expectEqual(delivered, probe.results.items.len);
}
