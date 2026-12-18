//! Cascaded fuzzy search over the index.
//!
//! Measured in the Rust version over 941k entries, worst query "ca":
//!   mask only ........ 0.12 ms
//!   mask + cheap ..... 1.70 ms
//!   mask + nucleo ... 16.80 ms
//! so each layer filters what the next could not afford:
//!
//!   1. Incremental refinement: "carg" -> "cargo" only rescans the hits of
//!      "carg" (a longer query matches a subset).
//!   2. Mask prefilter: one AND rejects names missing a query character.
//!   3. Cheap score (`cheap.zig`, one greedy pass), keeping a top-K per
//!      chunk.
//!   4. Fine score (`fine.zig`, fzf-style alignment) over the finalists only.
//!   + Recency: mtime of the head of the list breaks ties among equals.

const std = @import("std");
const paths = @import("paths.zig");
const assert = std.debug.assert;
const store_mod = @import("store.zig");
const Store = store_mod.Store;
const Pool = @import("Pool.zig");
const cheap = @import("cheap.zig");
const fine = @import("fine.zig");
const sys = @import("os");
const fold = @import("core").fold;
const recency = @import("recency.zig");

/// Candidates one pool task scores.
const chunk_entries = 8192;
/// Candidates a chunk keeps on the first pass, in multiples of its share
/// of the finalists. A real home is not spread evenly: on a 1.5M-entry one
/// (182 chunks), "c" sifted 58 chunks again with 2, 14 with 8 and 5 with
/// 16; 8 was the fastest, the larger first pass costing more than the
/// chunks it saves (MYP-187).
const share_factor = 8;
/// Finalists that reach the fine scorer, in multiples of `limit`: the
/// global top by cheap score (`Engine.sift`). Names the fine scorer ranks
/// higher but the cheap one lower can still miss it: on `zig build perf`'s
/// home (1M names built from 24 words, full of near-ties, ~1,100 folders
/// named `handler-N`), "hndlr" finds none of the right 60 with 16, all with
/// 32; 64 keeps twice that margin for ~0.3 ms more per query.
const finalist_factor = 64;
/// Recency `stat`s per round, in multiples of `limit` (`byRecency`).
const recency_factor = 16;
/// The least `limit` finalists and recency stats are counted from: the
/// factors above were measured for the Files view's 60. The root view asks
/// for 5, and with 320 finalists its top was not the Files view's first
/// 5 for the same query ("hndlr" found none of them on `zig build perf`'s
/// home).
const limit_counted_min = 60;
/// Candidate sets larger than this are not cached for refinement.
const cache_entries_max = 100_000;
/// Shorter queries are not cached: with one or two letters almost every
/// name matches.
const cache_query_bytes_min = 3;
/// mtimes an engine keeps between keystrokes (`Engine.mtimes`); past it,
/// the next query starts over.
const mtimes_kept_max = 16_384;
/// How long kept mtimes are trusted: a file edited meanwhile gets its
/// bonus a little late, never for longer than this.
const mtimes_kept_s = 60;
/// What `Engine.mtimes` keeps for a file with no mtime to read (gone, a
/// path too long, under a slow mount): no bonus.
const no_mtime = std.math.minInt(i64);
/// Ceiling of the recency bonus; bounds how many results need a `stat`.
pub const recency_max = recency.bonus_max;
/// Longest query, in bytes once spaces are dropped: the longest file name.
pub const query_bytes_max = 255;

comptime {
    // Two limits, not one: the fine scorer's is the smaller, and a query
    // between the two is still searched, ranked by its cheap score alone.
    assert(fine.query_letters_max <= query_bytes_max);
}

pub const Hit = struct { id: u32, score: i32 };

pub const Options = struct {
    /// Hits wanted, best first.
    limit: usize,
    /// Recent files rank higher (costs a statx per finalist).
    recency: bool = true,
    /// Folders whose files get no recency, never stat'ed: mounts that can
    /// hang (`sys.slowMounts`). A search runs on the UI thread with the
    /// index locked, and a stat on an NFS or sshfs mount whose server went
    /// away blocks until it answers.
    no_stat: []const []const u8 = &.{},
};

const Pair = struct {
    score: i32,
    id: u32,

    /// Higher score first, then lower id: a total order, so results are
    /// deterministic.
    fn better(pair: Pair, other: Pair) bool {
        return pair.score > other.score or (pair.score == other.score and pair.id < other.id);
    }

    /// `better` as one number: `a.better(b)` exactly when `a.rank() >
    /// b.rank()`. The score's sign bit flipped sorts it as unsigned; the id
    /// inverted puts the lower id higher.
    fn rank(pair: Pair) u64 {
        const score_bits: u32 = @bitCast(pair.score);
        const score_key: u64 = score_bits ^ 0x8000_0000;
        return score_key << 32 | (std.math.maxInt(u32) - pair.id);
    }
};

/// Remembers the previous query's candidates to refine them on the next
/// keystroke. Not thread-safe: the owner serializes searches (Service holds
/// its lock).
pub const Engine = struct {
    pub const empty: Engine = .{};

    last_query: std.ArrayList(u8) = .empty,
    last_candidates: std.ArrayList(u32) = .empty,
    cache_valid: bool = false,
    /// The mtime `byRecency` read for each id (or `no_mtime`), kept while
    /// each query extends the one before: "car", "carg", "cargo" bring up
    /// the same files, and each keystroke stat'ed them all again, on the
    /// UI thread, with the index locked (#94).
    mtimes: std.AutoHashMapUnmanaged(u32, i64) = .empty,
    /// The folded query `mtimes` was read for, and when it started.
    mtimes_query: std.ArrayList(u8) = .empty,
    mtimes_since_s: i64 = 0,

    pub fn deinit(engine: *Engine, gpa: std.mem.Allocator) void {
        engine.last_query.deinit(gpa);
        engine.last_candidates.deinit(gpa);
        engine.mtimes.deinit(gpa);
        engine.mtimes_query.deinit(gpa);
        engine.* = undefined;
    }

    /// Forgets what the last searches left: ids mean other entries now.
    pub fn reset(engine: *Engine) void {
        engine.last_query.clearRetainingCapacity();
        engine.last_candidates.clearRetainingCapacity();
        engine.cache_valid = false;
        engine.mtimes.clearRetainingCapacity();
        engine.mtimes_query.clearRetainingCapacity();
    }

    /// Keeps `mtimes` for `query_folded` if it extends the query they were
    /// read for (or is that query), not too long ago; else starts over.
    /// Out of memory, it starts over next time: they are only a cache.
    fn keepMtimesFor(
        engine: *Engine,
        gpa: std.mem.Allocator,
        query_folded: []const u8,
        now_s: i64,
    ) void {
        const keep = engine.mtimes_query.items.len > 0 and
            std.mem.startsWith(u8, query_folded, engine.mtimes_query.items) and
            now_s -| engine.mtimes_since_s < mtimes_kept_s and
            now_s >= engine.mtimes_since_s and
            engine.mtimes.count() < mtimes_kept_max;
        if (!keep) {
            engine.mtimes.clearRetainingCapacity();
            engine.mtimes_since_s = now_s;
        }
        engine.mtimes_query.clearRetainingCapacity();
        engine.mtimes_query.appendSlice(gpa, query_folded) catch {
            // With no query to extend, the next search starts over.
            engine.mtimes.clearRetainingCapacity();
        };
    }

    /// Whether `query_folded` only narrows the last query, so that its
    /// candidates are a subset of the cached ones: "espa" -> "españ"
    /// ("espan" extends "espa"), and "Carg" -> "cargo".
    fn refines(engine: *const Engine, query_folded: []const u8) bool {
        if (!engine.cache_valid) return false;
        const last = engine.last_query.items;
        if (last.len == 0) return false;
        if (query_folded.len <= last.len) return false;
        return std.mem.startsWith(u8, query_folded, last);
    }

    /// Top `limit` hits for `query`, appended to `out` (cleared first).
    pub fn search(
        engine: *Engine,
        gpa: std.mem.Allocator,
        pool: *Pool,
        store: *const Store,
        query: []const u8,
        options: Options,
        out: *std.ArrayList(Hit),
    ) std.mem.Allocator.Error!void {
        const limit = options.limit;
        out.clearRetainingCapacity();
        var query_packed_buffer: [query_bytes_max]u8 = undefined;
        const query_packed = packQuery(query, &query_packed_buffer);
        if (query_packed.len == 0 or limit == 0 or store.len() == 0) {
            engine.reset();
            return;
        }
        // Everything below compares folded bytes: "Español" -> "espanol".
        var query_folded_buffer: [query_bytes_max]u8 = undefined;
        const query_folded = fold.foldInto(&query_folded_buffer, query_packed);
        const query_mask = store_mod.charMask(query_folded);
        // With 1-2 letters almost everything matches: caching half a million
        // ids would not speed anything up.
        const cacheable = query_folded.len >= cache_query_bytes_min;

        // On folded queries (see `refines`).
        const refine = engine.refines(query_folded);

        var sifted = try engine.sift(gpa, pool, store, query_folded, query_mask, .{
            .limit = limit,
            .refine = refine,
            .cacheable = cacheable,
        });
        defer sifted.deinit(gpa);
        const finalists = &sifted.finalists;

        // Layer 4: the fine scorer ranks, with no volume pressure left. In
        // blocks on the pool: the UI's 60 results make 3840 finalists, ~1.2
        // ms on one core.
        var hits: std.ArrayList(Pair) = .empty;
        defer hits.deinit(gpa);
        try hits.resize(gpa, finalists.items.len);
        var fine_context: FineContext = .{
            .store = store,
            .query_folded = query_folded,
            .finalists = finalists.items,
            .hits = hits.items,
        };
        pool.runBlocks(finalists.items.len, fine_block_entries, &fine_context, FineContext.block);
        std.mem.sort(Pair, hits.items, {}, lessThan);

        if (options.recency) {
            const now_s = sys.nowSeconds();
            engine.keepMtimesFor(gpa, query_folded, now_s);
            try byRecency(gpa, pool, store, hits.items, limit, .{
                .now = now_s,
                .no_stat = options.no_stat,
                .mtimes = &engine.mtimes,
            });
        }

        const take = @min(limit, hits.items.len);
        try out.ensureTotalCapacity(gpa, take);
        for (hits.items[0..take]) |hit| {
            out.appendAssumeCapacity(.{ .id = hit.id, .score = hit.score });
        }
        assertRanked(out.items, store, limit);

        if (cacheable and !sifted.overflow) {
            engine.remember(gpa, query_folded, sifted.candidates.items);
        } else engine.cache_valid = false;
    }

    /// Keeps `candidates`, the matches of `query_folded`, to refine on the
    /// next keystroke. Out of memory, nothing is kept: the next keystroke
    /// sifts the whole index, and this one still returns its hits (failing
    /// here left the Files view without rows over a cache it can do
    /// without).
    fn remember(
        engine: *Engine,
        gpa: std.mem.Allocator,
        query_folded: []const u8,
        candidates: []const u32,
    ) void {
        assert(candidates.len <= cache_entries_max);
        // Invalid until both are in: a failed append must not leave the
        // previous query's flag on a half-written cache.
        engine.cache_valid = false;
        engine.last_query.clearRetainingCapacity();
        engine.last_query.appendSlice(gpa, query_folded) catch return;
        engine.last_candidates.clearRetainingCapacity();
        engine.last_candidates.appendSlice(gpa, candidates) catch return;
        engine.cache_valid = true;
    }

    const SiftOptions = struct {
        /// Hits the search returns; `limit * finalist_factor` finalists
        /// are kept (`limit_counted_min` at least).
        limit: usize,
        /// Sift the last query's candidates instead of the whole store.
        refine: bool,
        /// Keep every match as the next keystroke's candidates.
        cacheable: bool,
    };

    const Sifted = struct {
        /// The best `limit * finalist_factor` by cheap score.
        finalists: std.ArrayList(Pair) = .empty,
        /// Every entry that matched, for refining the next keystroke.
        candidates: std.ArrayList(u32) = .empty,
        /// Some chunk ran out of memory, or the chunks matched more than
        /// `cache_entries_max` in all: `candidates` is incomplete.
        overflow: bool = false,

        fn deinit(sifted: *Sifted, gpa: std.mem.Allocator) void {
            sifted.finalists.deinit(gpa);
            sifted.candidates.deinit(gpa);
        }

        /// The chunks' matches together, for the cache. Out of memory,
        /// none: the search goes on without a cache.
        fn gatherCandidates(
            sifted: *Sifted,
            gpa: std.mem.Allocator,
            partials: []const Partial,
        ) void {
            for (partials) |*partial| {
                sifted.candidates.appendSlice(gpa, partial.candidates.items) catch {
                    sifted.candidates.clearAndFree(gpa);
                    sifted.overflow = true;
                    return;
                };
            }
            // The chunks counted them as they kept them (`siftChunk`).
            assert(sifted.candidates.items.len <= cache_entries_max);
        }
    };

    /// Layers 2 and 3 over the index (or the last query's candidates when
    /// refining), chunk by chunk on the pool, then the chunks' tops merged.
    fn sift(
        engine: *const Engine,
        gpa: std.mem.Allocator,
        pool: *Pool,
        store: *const Store,
        query_folded: []const u8,
        query_mask: u64,
        options: SiftOptions,
    ) std.mem.Allocator.Error!Sifted {
        const limit = options.limit;
        const refine = options.refine;
        const cacheable = options.cacheable;
        const keep = @max(limit, limit_counted_min) * finalist_factor;
        const source_count: usize = if (refine) engine.last_candidates.items.len else store.len();
        const chunks_count = @max(std.math.divCeil(usize, source_count, chunk_entries) catch 1, 1);
        const partials = try gpa.alloc(Partial, chunks_count);
        defer {
            for (partials) |*partial| partial.deinit(gpa);
            gpa.free(partials);
        }
        for (partials) |*partial| partial.* = .{};
        // First pass: each chunk keeps its share. Cheap, and exact unless
        // the best names crowd a few chunks: the scanner writes a home
        // level by level, so the shallow ones, which `adjust` favors, come
        // first (MYP-185).
        var context: SiftContext = .{
            .gpa = gpa,
            .store = store,
            .ids = if (refine) engine.last_candidates.items else null,
            .query_mask = query_mask,
            .query_folded = query_folded,
            .kept_max = @min(keep, @max(limit, share_factor * (std.math.divCeil(
                usize,
                keep,
                chunks_count,
            ) catch keep))),
            .candidates_max = if (cacheable) cache_entries_max else 0,
            .partials = partials,
            // Refined candidates came from a sift that left the roots out.
            .skip_before = if (refine) 0 else store.rootsCount(),
        };
        pool.runBlocks(source_count, chunk_entries, &context, siftChunkCallback);
        try checkPartials(partials);

        var sifted: Sifted = .{};
        errdefer sifted.deinit(gpa);
        for (partials) |*partial| sifted.overflow = sifted.overflow or partial.overflow;
        if (cacheable and !sifted.overflow) sifted.gatherCandidates(gpa, partials);
        try mergeTops(gpa, partials, keep, &sifted.finalists);
        try siftCrowded(pool, &context, source_count, keep, &sifted);
        return sifted;
    }
};

/// The second pass of `Engine.sift`, over the chunks that dropped a name
/// ranked above the merged top's last: every name of the true top ranks at
/// least that, so these chunks are the only ones that could have lost one.
/// They keep everything from there on, up to `keep`.
fn siftCrowded(
    pool: *Pool,
    context: *SiftContext,
    source_count: usize,
    keep: usize,
    sifted: *Engine.Sifted,
) std.mem.Allocator.Error!void {
    const floor = if (sifted.finalists.items.len == keep)
        worst(sifted.finalists.items).rank()
    else
        0;
    var crowded_count: usize = 0;
    for (context.partials) |*partial| crowded_count += @intFromBool(partial.cut > floor);
    if (crowded_count == 0) return;
    const chunks = try context.gpa.alloc(u32, crowded_count);
    defer context.gpa.free(chunks);
    var chunk_count: usize = 0;
    for (context.partials, 0..) |*partial, chunk_index| {
        if (partial.cut <= floor) continue;
        chunks[chunk_count] = @intCast(chunk_index);
        chunk_count += 1;
    }
    assert(chunk_count == crowded_count);
    context.kept_max = keep;
    context.floor = floor;
    context.candidates_max = 0;
    // Only these chunks: dispatching all ~180 for most to return at once
    // cost more than sifting the few that work.
    const crowded: Crowded = .{
        .context = context,
        .chunks = chunks,
        .source_count = source_count,
    };
    pool.run(chunks.len, &crowded, Crowded.one);
    try checkPartials(context.partials);
    for (context.partials) |*partial| sifted.overflow = sifted.overflow or partial.overflow;
    try mergeTops(context.gpa, context.partials, keep, &sifted.finalists);
}

/// The chunks `siftCrowded` sifts again, one pool task each.
const Crowded = struct {
    context: *SiftContext,
    chunks: []const u32,
    source_count: usize,

    fn one(crowded: *const Crowded, index: usize) void {
        const start = @as(usize, crowded.chunks[index]) * chunk_entries;
        assert(start < crowded.source_count);
        const end = @min(start + chunk_entries, crowded.source_count);
        siftChunkCallback(crowded.context, start, end);
    }
};

/// The best `keep` of the chunks' tops, in `finalists` (cleared first).
fn mergeTops(
    gpa: std.mem.Allocator,
    partials: []const Partial,
    keep: usize,
    finalists: *std.ArrayList(Pair),
) std.mem.Allocator.Error!void {
    finalists.clearRetainingCapacity();
    for (partials) |*partial| try finalists.appendSlice(gpa, partial.top.items);
    if (finalists.items.len > keep) {
        selectTop(finalists.items, keep);
        finalists.shrinkRetainingCapacity(keep);
    }
}

/// Spaces separate words but are not part of what is matched: "cargo toml"
/// becomes "cargotoml", a subsequence of "Cargo.toml" (the Rust version
/// matched the space literally, so multi-word queries found nothing).
/// Longer than `query_bytes_max`: nothing (no name can match it).
fn packQuery(query: []const u8, query_packed: *[query_bytes_max]u8) []const u8 {
    var packed_count: usize = 0;
    for (query) |byte| {
        if (byte == ' ' or byte == '\t') continue;
        if (packed_count == query_packed.len) return query_packed[0..0];
        query_packed[packed_count] = byte;
        packed_count += 1;
    }
    return query_packed[0..packed_count];
}

/// What `Engine.search` returns: at most `limit` hits of `store`, best
/// first, the recency bonus included (`byRecency` re-sorts the head, and
/// nothing below its cut can climb past it).
fn assertRanked(hits: []const Hit, store: *const Store, limit: usize) void {
    assert(hits.len <= limit);
    for (hits) |hit| assert(hit.id < store.len());
    if (hits.len > 1) {
        for (hits[0 .. hits.len - 1], hits[1..]) |better, worse| {
            assert(better.score >= worse.score);
        }
    }
}

fn lessThan(_: void, a: Pair, b: Pair) bool {
    return Pair.better(a, b);
}

const Partial = struct {
    top: std.ArrayList(Pair) = .empty,
    candidates: std.ArrayList(u32) = .empty,
    /// `candidates` is not all of the chunk's matches.
    overflow: bool = false,
    /// The top ran out of memory: the chunk's best may be missing from it,
    /// and the search fails rather than return the others as the best.
    out_of_memory: bool = false,
    /// Every pair the chunk dropped ranks below this `Pair.rank`; 0 when
    /// it dropped none.
    cut: u64 = 0,

    fn deinit(partial: *Partial, gpa: std.mem.Allocator) void {
        partial.top.deinit(gpa);
        partial.candidates.deinit(gpa);
    }
};

const SiftContext = struct {
    gpa: std.mem.Allocator,
    store: *const Store,
    /// Candidate ids when refining; null = every entry.
    ids: ?[]const u32,
    query_mask: u64,
    query_folded: []const u8,
    /// Pairs each chunk keeps, at most.
    kept_max: usize,
    /// Matches kept for refining the next keystroke, in all chunks; 0 =
    /// none.
    candidates_max: usize,
    /// Matches the chunks done so far kept, for `candidates_max`.
    candidates_count: std.atomic.Value(usize) = .init(0),
    partials: []Partial,
    /// The `Pair.rank` a pair needs to be kept at all.
    floor: u64 = 0,
    /// Positions below this are not scored: the roots, which come first
    /// and whose name is their whole path ("/home/me" matched "hos",
    /// "osm" and "meos", with a folder's bonus and no depth).
    skip_before: usize = 0,
};

fn siftChunkCallback(context: *SiftContext, start: usize, end: usize) void {
    const chunk_index = start / chunk_entries;
    // Out of memory: the chunk's candidates are incomplete too, so they
    // must not be refined on the next keystroke as if they were all of them.
    siftChunk(context, chunk_index, start, end) catch {
        context.partials[chunk_index].out_of_memory = true;
        context.partials[chunk_index].overflow = true;
    };
}

/// Fails when a chunk's top ran out of memory (`Partial.out_of_memory`).
fn checkPartials(partials: []const Partial) std.mem.Allocator.Error!void {
    for (partials) |*partial| if (partial.out_of_memory) return error.OutOfMemory;
}

/// Layers 2 and 3 over one chunk: mask, cheap score, local top-K. Only what
/// can still fight for the chunk's top-K is pushed (the Rust profile showed
/// unselective queries spending their time pushing entries to throw away
/// 99.98% of them).
fn siftChunk(
    context: *SiftContext,
    chunk_index: usize,
    start: usize,
    end: usize,
) std.mem.Allocator.Error!void {
    const partial = &context.partials[chunk_index];
    partial.top.clearRetainingCapacity();
    partial.cut = 0;
    const masks = context.store.masks();
    const query_folded = context.query_folded;
    const kept_max = context.kept_max;
    const compact_at = kept_max * 2;
    // Both grow as they come: room for the whole top up front was 60 KB for
    // each of ~130 chunks per keystroke on the second pass, when a
    // selective query keeps a handful.

    // A `Pair.rank`, raised as the top fills.
    var threshold = context.floor;
    // The matches are kept for refining only while the chunks before kept
    // no more than `candidates_max` in all. Past it nothing is cached, yet
    // every chunk kept all of its matches, each list grown on the pool, to
    // be copied together and thrown away on every keystroke of a short
    // query ("con" on a home of 1.6 M names: ~180 lists, 1 MB).
    const counting = context.candidates_max > 0;
    var collect = counting and
        context.candidates_count.load(.monotonic) <= context.candidates_max;
    if (counting and !collect) partial.overflow = true;

    var position = @max(start, context.skip_before);
    while (position < end) : (position += 1) {
        const id: u32 = if (context.ids) |ids| ids[position] else @intCast(position);
        if (masks[id] & context.query_mask != context.query_mask) continue;
        const name = context.store.name(id);
        const cheap_score = cheap.scoreMasked(name, query_folded, masks[id]) orelse continue;
        const pair: Pair = .{ .score = adjust(context.store, id, cheap_score), .id = id };
        // `>=`: the floor's own pair is still in the top.
        if (pair.rank() >= threshold) {
            try partial.top.append(context.gpa, pair);
            if (partial.top.items.len == compact_at) threshold = compact(partial, kept_max);
        }
        if (collect) partial.candidates.append(context.gpa, id) catch {
            // Out of memory: no cache, but the hits all the same.
            collect = false;
            partial.overflow = true;
            partial.candidates.clearAndFree(context.gpa);
        };
    }
    if (partial.top.items.len > kept_max) _ = compact(partial, kept_max);
    if (collect) {
        const kept_count = partial.candidates.items.len;
        const before_count = context.candidates_count.fetchAdd(kept_count, .monotonic);
        if (before_count + kept_count > context.candidates_max) {
            partial.overflow = true;
            partial.candidates.clearAndFree(context.gpa);
        }
    }
}

/// Cuts `partial`'s top to its best `kept_max` and returns the rank of the
/// worst: what a pair needs from now on to be kept.
fn compact(partial: *Partial, kept_max: usize) u64 {
    assert(partial.top.items.len > kept_max);
    selectTop(partial.top.items, kept_max);
    partial.top.shrinkRetainingCapacity(kept_max);
    const cut = worst(partial.top.items).rank();
    assert(cut >= partial.cut);
    partial.cut = cut;
    return cut;
}

fn worst(items: []const Pair) Pair {
    var result = items[0];
    for (items[1..]) |item| if (Pair.better(result, item)) {
        result = item;
    };
    return result;
}

/// Reorders `items` so its first `count` are the best `count` (in any
/// order): quickselect, linear on average.
fn selectTop(items: []Pair, count: usize) void {
    if (count == 0 or count >= items.len) return;
    var lo: usize = 0;
    var hi: usize = items.len - 1;
    const target = count - 1;
    while (lo < hi) {
        // Median of three as the pivot.
        const mid = lo + (hi - lo) / 2;
        if (Pair.better(items[mid], items[lo])) std.mem.swap(Pair, &items[mid], &items[lo]);
        if (Pair.better(items[hi], items[lo])) std.mem.swap(Pair, &items[hi], &items[lo]);
        if (Pair.better(items[hi], items[mid])) std.mem.swap(Pair, &items[hi], &items[mid]);
        const pivot = items[mid];
        var i = lo;
        var j = hi;
        while (i <= j) {
            while (Pair.better(items[i], pivot)) i += 1;
            while (Pair.better(pivot, items[j])) j -= 1;
            if (i <= j) {
                std.mem.swap(Pair, &items[i], &items[j]);
                i += 1;
                if (j == 0) break;
                j -= 1;
            }
        }
        if (target <= j) hi = j else if (target >= i) lo = i else return;
    }
}

/// What the entry's metadata adds to its cheap score (`adjust`).
const metadata_weight = struct {
    const directory = 15;
    /// Taken from a hidden entry on top of the whole recency bonus, so that
    /// a cache touched every day still ranks below a plain file.
    const hidden_beyond_recency = 60;
    /// Taken per level of depth: twelve levels down is rarely what you
    /// were after.
    const per_depth = 3;
};

/// The fine score counts this many times the cheap one in the final score.
const fine_weight = 4;

comptime {
    // A hidden entry with the full recency bonus still loses to the same
    // name unhidden and not recent.
    assert(metadata_weight.hidden_beyond_recency > 0);
}

/// Metadata adjustments, shared by the cascade and the exhaustive reference
/// (the Rust version learned to keep them in one place the hard way).
fn adjust(store: *const Store, id: u32, cheap_score: i32) i32 {
    const entry_flags = store.flags()[id];
    var score = cheap_score;
    const folder_flags = store_mod.flag_dir | store_mod.flag_folder;
    if (entry_flags & folder_flags != 0) score += metadata_weight.directory;
    if (entry_flags & store_mod.flag_hidden != 0) {
        score -= recency_max + metadata_weight.hidden_beyond_recency;
    }
    return score - @as(i32, store.depths()[id]) * metadata_weight.per_depth;
}

/// Finalists per pool task for the fine scorer and the recency stats.
const fine_block_entries = 256;
const recency_block_entries = 64;

const FineContext = struct {
    store: *const Store,
    query_folded: []const u8,
    finalists: []const Pair,
    hits: []Pair,

    fn block(context: *FineContext, start: usize, end: usize) void {
        for (context.finalists[start..end], context.hits[start..end]) |finalist, *hit| {
            const name = context.store.name(finalist.id);
            const fine_score = fine.score(name, context.query_folded) orelse 0;
            hit.* = .{ .score = fine_score * fine_weight + finalist.score, .id = finalist.id };
        }
    }
};

/// What `byRecency` needs besides the hits.
const Recency = struct {
    now: i64,
    no_stat: []const []const u8,
    /// mtimes read already (`Engine.mtimes`); those read now are added.
    mtimes: *std.AutoHashMapUnmanaged(u32, i64),
};

const RecencyContext = struct {
    store: *const Store,
    hits: []Pair,
    recency: *const Recency,
    /// The mtime found for each of `hits`, for `Recency.mtimes`.
    mtimes: []i64,

    /// On the pool: `recency.mtimes` is only read here, never written.
    fn block(context: *RecencyContext, start: usize, end: usize) void {
        var path_buffer: paths.Buffer = undefined;
        for (context.hits[start..end], context.mtimes[start..end]) |*hit, *mtime| {
            mtime.* = context.recency.mtimes.get(hit.id) orelse
                readMtime(context, hit.id, &path_buffer);
            if (mtime.* == no_mtime) continue;
            // Saturating: an mtime is whatever the file system says.
            hit.score += recency.bonus(context.recency.now -| mtime.*);
        }
    }
};

/// Without this the thousands of "Cargo.toml" tie and their order is
/// arbitrary; the mtime decides which one you meant. A stat costs ~1 us so
/// only the head of `hits` (sorted) is checked: with the bonus capped at
/// `recency_max`, nothing below `cut - recency_max` can climb into the top
/// `limit`. The cut comes from position `limit`, not further down.
/// In rounds of stats (960 for the UI's 60, on the pool), the head sorted
/// again after each and the cut taken again: it only rises, and the next
/// hits are stat'ed while they could still reach it. Capped at one round,
/// a `notes.md` edited a moment ago below a thousand older ones (the same
/// name, ids in scan order) never got its bonus, nor a place in the top.
/// The mtimes of ids read before (`Recency.mtimes`, kept while the query
/// is refined) are not read again.
fn byRecency(
    gpa: std.mem.Allocator,
    pool: *Pool,
    store: *const Store,
    hits: []Pair,
    limit: usize,
    options: Recency,
) std.mem.Allocator.Error!void {
    if (hits.len == 0) return;
    const cut_position = @min(limit, hits.len) - 1;
    const round_max = @max(limit, limit_counted_min) * recency_factor;
    const mtimes = try gpa.alloc(i64, @min(round_max, hits.len));
    defer gpa.free(mtimes);
    // `hits[0..stated]` have their bonus, sorted again; the rest have none.
    var stated: usize = 0;
    while (stated < hits.len) {
        // The first round stats the whole top (`round_max >= limit`): from
        // then on the cut is with bonuses.
        const floor = hits[cut_position].score -| recency_max;
        var round_end = stated;
        while (round_end < hits.len and round_end - stated < round_max and
            hits[round_end].score >= floor) round_end += 1;
        if (round_end == stated) break;
        const round_hits = hits[stated..round_end];
        var recency_context: RecencyContext = .{
            .store = store,
            .hits = round_hits,
            .recency = &options,
            .mtimes = mtimes[0..round_hits.len],
        };
        pool.runBlocks(round_hits.len, recency_block_entries, &recency_context, RecencyContext.block);
        // Kept for the next keystroke, up to a bound: one that does not
        // fit (or finds no memory) is read again then.
        for (round_hits, recency_context.mtimes) |hit, mtime| {
            if (options.mtimes.count() >= mtimes_kept_max) break;
            options.mtimes.put(gpa, hit.id, mtime) catch break;
        }
        stated = round_end;
        std.mem.sort(Pair, hits[0..stated], {}, lessThan);
    }
}

/// Entry `id`'s mtime, or `no_mtime`. The bonus it gives is coarse on
/// purpose: today vs this month vs old.
fn readMtime(context: *const RecencyContext, id: u32, path_buffer: *paths.Buffer) i64 {
    const path = context.store.path(id, path_buffer[0 .. path_buffer.len - 1]) orelse return no_mtime;
    if (path.len == 0) return no_mtime;
    for (context.recency.no_stat) |folder| if (paths.isUnder(path, folder)) return no_mtime;
    path_buffer[path.len] = 0;
    return sys.mtime(path_buffer[0..path.len :0]) orelse no_mtime;
}

/// Reference: scores every entry with the fine scorer, no cascade, no cuts.
/// Defines the correct answer the cascade's recall is measured against.
pub fn searchExhaustive(
    gpa: std.mem.Allocator,
    store: *const Store,
    query: []const u8,
    limit: usize,
    out: *std.ArrayList(Hit),
) std.mem.Allocator.Error!void {
    out.clearRetainingCapacity();
    var query_packed_buffer: [query_bytes_max]u8 = undefined;
    const query_packed = packQuery(query, &query_packed_buffer);
    if (query_packed.len == 0) return;
    var query_folded_buffer: [query_bytes_max]u8 = undefined;
    const query_folded = fold.foldInto(&query_folded_buffer, query_packed);
    const query_mask = store_mod.charMask(query_folded);
    var all: std.ArrayList(Pair) = .empty;
    defer all.deinit(gpa);
    const roots_count = store.rootsCount();
    for (store.masks(), 0..) |mask, i| {
        if (mask & query_mask != query_mask) continue;
        const id: u32 = @intCast(i);
        // The cascade leaves the roots out (`SiftContext.skip_before`).
        if (id < roots_count) continue;

        const cheap_score = cheap.scoreMasked(store.name(id), query_folded, mask) orelse continue;
        const fine_score = fine.score(store.name(id), query_folded) orelse 0;
        const score = fine_score * fine_weight + adjust(store, id, cheap_score);
        try all.append(gpa, .{ .score = score, .id = id });
    }
    std.mem.sort(Pair, all.items, {}, lessThan);
    for (all.items[0..@min(limit, all.items.len)]) |hit| try out.append(gpa, .{
        .id = hit.id,
        .score = hit.score,
    });
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "selectTop keeps the best k; rank orders as better" {
    var prng = std.Random.DefaultPrng.init(7);
    const random = prng.random();
    var items: [500]Pair = undefined;
    for (&items, 0..) |*item, i| item.* = .{
        .score = random.intRangeAtMost(i32, -50, 50),
        .id = @intCast(i),
    };
    var sorted = items;
    std.mem.sort(Pair, &sorted, {}, lessThan);
    for (sorted[0 .. sorted.len - 1], sorted[1..]) |better, worse| {
        try testing.expect(better.rank() > worse.rank());
    }
    const extremes = [_]Pair{
        .{ .score = std.math.maxInt(i32), .id = 0 },
        .{ .score = 1, .id = std.math.maxInt(u32) },
        .{ .score = 0, .id = 0 },
        .{ .score = -1, .id = 0 },
        .{ .score = std.math.minInt(i32), .id = std.math.maxInt(u32) },
    };
    for (extremes[0 .. extremes.len - 1], extremes[1..]) |better, worse| {
        try testing.expect(better.better(worse) and better.rank() > worse.rank());
    }
    selectTop(&items, 37);
    std.mem.sort(Pair, items[0..37], {}, lessThan);
    try testing.expectEqualSlices(Pair, sorted[0..37], items[0..37]);
}

fn synthetic(gpa: std.mem.Allocator, directories_count: usize) !Store {
    var builder: store_mod.Builder = .empty;
    const words = [_][]const u8{
        "cargo", "config", "main", "readme", "notes", "src", "test", "build", "lib", "index", "photo", "draft",
        "Configuración",
        "español",
        "ÑANDÚ",
        "über",
        "AñoNuevo",
    };
    const extensions = [_][]const u8{ ".toml", ".rs", ".md", ".zig", ".json", ".png", "" };
    var prng = std.Random.DefaultPrng.init(42);
    const random = prng.random();
    const root = try builder.push(gpa, "/r", store_mod.no_parent, store_mod.flag_dir, 0);
    // Level 1 dirs, then files under each: BFS order, parents sorted.
    var directories: std.ArrayList(u32) = .empty;
    defer directories.deinit(gpa);
    for (0..directories_count) |i| {
        var name_text: [32]u8 = undefined;
        const entry_name = try std.mem.print(&name_text, "{s}{d}", .{
            words[random.uintLessThan(usize, words.len)],
            i,
        });
        try directories.append(gpa, try builder.push(gpa, entry_name, root, store_mod.flag_dir, 1));
    }
    for (directories.items) |directory| {
        for (0..40) |_| {
            var name_text: [48]u8 = undefined;
            const entry_name = try std.mem.print(&name_text, "{s}_{s}{s}", .{
                words[random.uintLessThan(usize, words.len)],
                words[random.uintLessThan(usize, words.len)],
                extensions[random.uintLessThan(usize, extensions.len)],
            });
            _ = try builder.push(gpa, entry_name, directory, 0, 2);
        }
    }
    return builder.finish(gpa);
}

test "cascade matches the exhaustive reference (recall 100%)" {
    const gpa = testing.allocator;
    // About 82k entries: several chunks.
    var store = try synthetic(gpa, 2000);
    defer store.deinit(gpa);
    const pool = try Pool.create(gpa, testing.io, 3);
    defer pool.destroy();
    var engine: Engine = .empty;
    defer engine.deinit(gpa);
    var got: std.ArrayList(Hit) = .empty;
    defer got.deinit(gpa);
    var want: std.ArrayList(Hit) = .empty;
    defer want.deinit(gpa);

    // Typed letter by letter, so refinement is exercised too.
    const queries = [_][]const u8{
        "c",
        "ca",
        "car",
        "carg",
        "cargo",
        "cargo.t",
        "m",
        "mai",
        "main.rs",
        "rdm",
        "cfg",
        "photo_d",
        "zz",
        "photo draft",
        "cargo toml",
    } ++
        // Accents and case, both ways, typed letter by letter.
        [_][]const u8{
            "e",        "es",            "esp",      "espa",
            "españ",
            "español",
            "espanol_", "configuracion",
            "CONFIGURACIÓN",
            "configuración.md",
            "nandu",
            "Ñandú",
            "uber",     "an",            "anonuevo",
            "ÜBER_ÑAN",
        };
    for (queries) |query| {
        try engine.search(gpa, pool, &store, query, .{ .limit = 20, .recency = false }, &got);
        try searchExhaustive(gpa, &store, query, 20, &want);
        try testing.expectEqual(want.items.len, got.items.len);
        for (want.items, got.items) |wanted, found| {
            try testing.expectEqual(wanted.score, found.score);
        }
    }
}

/// A home in the order the scanner writes it (level by level, each
/// folder's names sorted): 100 `handler-N` folders and two shallow files
/// first, then 24k deeper files. The shallow files rank first but score
/// below the folders cheaply, and all of them land in the first chunk.
fn scanOrdered(gpa: std.mem.Allocator) !Store {
    return scanOrderedWith(gpa, 100, 240);
}

/// `scanOrdered` with `folders_count` folders of `files_count` files each.
fn scanOrderedWith(gpa: std.mem.Allocator, comptime folders_count: usize, files_count: usize) !Store {
    var builder: store_mod.Builder = .empty;
    const root = try builder.push(gpa, "/r", store_mod.no_parent, store_mod.flag_dir, 0);
    var folder_names: [folders_count][16]u8 = undefined;
    var sorted: [folders_count][]const u8 = undefined;
    for (&folder_names, &sorted, 0..) |*text, *entry_name, i| {
        entry_name.* = try std.mem.print(text, "handler-{d}", .{i});
    }
    std.mem.sort([]const u8, &sorted, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    var folders: [folders_count]u32 = undefined;
    const folder_flags = store_mod.flag_dir | store_mod.flag_folder;
    for (sorted, &folders) |entry_name, *folder| {
        folder.* = try builder.push(gpa, entry_name, root, folder_flags, 1);
    }
    _ = try builder.push(gpa, "handler_readme.ts", root, 0, 1);
    _ = try builder.push(gpa, "handler_readme.zig", root, 0, 1);
    for (folders) |folder| {
        for (0..files_count) |i| {
            var text: [32]u8 = undefined;
            const entry_name = try std.mem.print(&text, "notes_{d:0>3}.md", .{i});
            _ = try builder.push(gpa, entry_name, folder, 0, 2);
        }
    }
    return builder.finish(gpa);
}

test "shallow files crowded into the first chunk still reach the finalists" {
    const gpa = testing.allocator;
    var store = try scanOrdered(gpa);
    defer store.deinit(gpa);
    try testing.expect(store.len() > 2 * chunk_entries);
    const pool = try Pool.create(gpa, testing.io, 3);
    defer pool.destroy();
    var engine: Engine = .empty;
    defer engine.deinit(gpa);
    var got: std.ArrayList(Hit) = .empty;
    defer got.deinit(gpa);
    var want: std.ArrayList(Hit) = .empty;
    defer want.deinit(gpa);
    try searchExhaustive(gpa, &store, "hndlr", 2, &want);
    for (want.items) |hit| try testing.expect(!store.isFolder(hit.id));
    try engine.search(gpa, pool, &store, "hndlr", .{ .limit = 2, .recency = false }, &got);
    try testing.expectEqual(want.items.len, got.items.len);
    for (want.items, got.items) |wanted, found| try testing.expectEqual(wanted, found);
}

test "a search for a few hits ranks them as one for many does" {
    const gpa = testing.allocator;
    // More `handler-N` folders, which the cheap score puts first, than a
    // search for 5 kept finalists (320) when they were counted from its
    // limit: the two files that rank first were left out.
    var store = try scanOrderedWith(gpa, 1000, 2);
    defer store.deinit(gpa);
    const pool = try Pool.create(gpa, testing.io, 3);
    defer pool.destroy();
    var engine: Engine = .empty;
    defer engine.deinit(gpa);
    var got: std.ArrayList(Hit) = .empty;
    defer got.deinit(gpa);
    var want: std.ArrayList(Hit) = .empty;
    defer want.deinit(gpa);
    for ([_]usize{ 1, 2, 5, 60 }) |limit| {
        for ([_][]const u8{ "hndlr", "hdlr", "handler_r" }) |query| {
            engine.reset();
            try searchExhaustive(gpa, &store, query, limit, &want);
            try engine.search(gpa, pool, &store, query, .{ .limit = limit, .recency = false }, &got);
            try testing.expectEqual(want.items.len, got.items.len);
            for (want.items, got.items) |wanted, found| try testing.expectEqual(wanted, found);
        }
    }
    try searchExhaustive(gpa, &store, "hndlr", 2, &want);
    for (want.items) |hit| try testing.expect(!store.isFolder(hit.id));
}

test "the root is not a result: its name is its whole path" {
    const gpa = testing.allocator;
    var builder: store_mod.Builder = .empty;
    const root = try builder.push(gpa, "/home/osmait", store_mod.no_parent, store_mod.flag_dir, 0);
    const folder_flags = store_mod.flag_dir | store_mod.flag_folder;
    const documents = try builder.push(gpa, "Documents", root, folder_flags, 1);
    const project = try builder.push(gpa, "proj", root, folder_flags, 1);
    _ = try builder.push(gpa, "informe_semestral.pdf", documents, 0, 2);
    const source = try builder.push(gpa, "src", project, folder_flags, 2);
    _ = try builder.push(gpa, "main.rs", source, 0, 3);
    var store = try builder.finish(gpa);
    defer store.deinit(gpa);
    const pool = try Pool.create(gpa, testing.io, 1);
    defer pool.destroy();
    var got: std.ArrayList(Hit) = .empty;
    defer got.deinit(gpa);
    for ([_][]const u8{ "mai", "hos", "osm", "meos", "eit", "/home" }) |query| {
        var engine: Engine = .empty;
        defer engine.deinit(gpa);
        try engine.search(gpa, pool, &store, query, .{ .limit = 10, .recency = false }, &got);
        for (got.items) |hit| try testing.expect(hit.id != root);
        try searchExhaustive(gpa, &store, query, 10, &got);
        for (got.items) |hit| try testing.expect(hit.id != root);
    }
    try testing.expectEqualStrings("main.rs", try topName(gpa, pool, &store, "mai"));
    try testing.expectEqualStrings("", try topName(gpa, pool, &store, "hos"));
}

test "recency: a recent file below more look-alikes than one round of stats still ranks first" {
    const gpa = testing.allocator;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    var directory_buffer: paths.Buffer = undefined;
    const directory = try sys.tmpDirAbs(&temporary, &directory_buffer);
    var path_buffer: paths.Buffer = undefined;
    try sys.mkdirP(try std.mem.printSentinel(&path_buffer, "{s}/z/deep", .{directory}, 0));
    try sys.writeFile(try std.mem.printSentinel(&path_buffer, "{s}/z/deep/notes.md", .{directory}, 0), "x");
    // 1,200 `notes.md` one level up, none of them on disk (no bonus), more
    // than the stats of one round (60 * 16).
    const copies = 1200;
    var builder: store_mod.Builder = .empty;
    const root = try builder.push(gpa, directory, store_mod.no_parent, store_mod.flag_dir, 0);
    const folder_flags = store_mod.flag_dir | store_mod.flag_folder;
    var first_folder: u32 = undefined;
    for (0..copies) |i| {
        var name_buffer: [16]u8 = undefined;
        const folder = try builder.push(gpa, try std.mem.print(&name_buffer, "d{d}", .{i}), root, folder_flags, 1);
        if (i == 0) first_folder = folder;
    }
    const z = try builder.push(gpa, "z", root, folder_flags, 1);
    for (0..copies) |i| _ = try builder.push(gpa, "notes.md", first_folder + @as(u32, @intCast(i)), 0, 2);
    const deep = try builder.push(gpa, "deep", z, folder_flags, 2);
    const recent = try builder.push(gpa, "notes.md", deep, 0, 3);
    var store = try builder.finish(gpa);
    defer store.deinit(gpa);
    const pool = try Pool.create(gpa, testing.io, 2);
    defer pool.destroy();
    var engine: Engine = .empty;
    defer engine.deinit(gpa);
    var got: std.ArrayList(Hit) = .empty;
    defer got.deinit(gpa);
    try engine.search(gpa, pool, &store, "notes.md", .{ .limit = 60 }, &got);
    try testing.expectEqual(@as(usize, 60), got.items.len);
    try testing.expectEqual(recent, got.items[0].id);
    try testing.expect(got.items[0].score > got.items[1].score);
}

fn smallStore(gpa: std.mem.Allocator, names: []const []const u8) !Store {
    var builder: store_mod.Builder = .empty;
    const root = try builder.push(gpa, "/r", store_mod.no_parent, store_mod.flag_dir, 0);
    for (names) |name| _ = try builder.push(gpa, name, root, 0, 1);
    return builder.finish(gpa);
}

fn topName(
    gpa: std.mem.Allocator,
    pool: *Pool,
    store: *const Store,
    query: []const u8,
) ![]const u8 {
    var engine: Engine = .empty;
    defer engine.deinit(gpa);
    var got: std.ArrayList(Hit) = .empty;
    defer got.deinit(gpa);
    try engine.search(gpa, pool, store, query, .{ .limit = 10, .recency = false }, &got);
    if (got.items.len == 0) return "";
    return store.name(got.items[0].id);
}

test "accents and case fold both ways in name search" {
    const gpa = testing.allocator;
    var store = try smallStore(gpa, &.{
        "notes.md",    "espanol.txt", "configuration.txt",
        "Configuración.md",
        "español-viejo.txt",
        "Ñandú.png",
        "config.toml",
        "3×4.md",
        "x.md",
    });
    defer store.deinit(gpa);
    const pool = try Pool.create(gpa, testing.io, 1);
    defer pool.destroy();
    try testing.expectEqualStrings("espanol.txt", try topName(gpa, pool, &store, "español"));
    try testing.expectEqualStrings("espanol.txt", try topName(gpa, pool, &store, "ESPANOL"));
    try testing.expectEqualStrings("español-viejo.txt", try topName(
        gpa,
        pool,
        &store,
        "espanol viejo",
    ));
    for ([_][]const u8{ "configuracion", "CONFIGURACIÓN" }) |query| {
        try testing.expectEqualStrings("Configuración.md", try topName(gpa, pool, &store, query));
    }
    try testing.expectEqualStrings("Ñandú.png", try topName(gpa, pool, &store, "nandu"));
    // A symbol is not a letter: "×" is not an "x".
    try testing.expectEqualStrings("x.md", try topName(gpa, pool, &store, "x"));
    try testing.expectEqualStrings("3×4.md", try topName(gpa, pool, &store, "3×4"));
    var got: std.ArrayList(Hit) = .empty;
    defer got.deinit(gpa);
    try searchExhaustive(gpa, &store, "x", 10, &got);
    for (got.items) |hit| try testing.expect(!std.mem.eql(u8, store.name(hit.id), "3×4.md"));
    try searchExhaustive(gpa, &store, "×", 10, &got);
    try testing.expectEqual(@as(usize, 1), got.items.len);
    try testing.expectEqualStrings("3×4.md", store.name(got.items[0].id));
}

test "a 100-character name is found and ranked first by its full name" {
    const gpa = testing.allocator;
    const long = "a_rather_long_file_name_that_someone_typed_in_full_to_find_it_again_quickly_2026_final_version_2.txt";
    try testing.expectEqual(@as(usize, 100), long.len);
    var store = try smallStore(gpa, &.{
        "notes.md",
        long ++ ".bak",
        "x" ++ long,
        long,
        "a_rather_long_file_name.txt",
    });
    defer store.deinit(gpa);
    const pool = try Pool.create(gpa, testing.io, 1);
    defer pool.destroy();
    try testing.expectEqualStrings(long, try topName(gpa, pool, &store, long));
    var upper: [long.len]u8 = undefined;
    try testing.expectEqualStrings(long, try topName(
        gpa,
        pool,
        &store,
        std.ascii.upperString(&upper, long),
    ));
    // Longer than any file name: nothing, not a crash.
    try testing.expectEqualStrings("", try topName(gpa, pool, &store, long ++ long ++ long));
}

test "recency: nothing under a slow mount is stat'ed" {
    const gpa = testing.allocator;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    var directory_buffer: paths.Buffer = undefined;
    const directory = try sys.tmpDirAbs(&temporary, &directory_buffer);
    var path_buffer: paths.Buffer = undefined;
    const note_path = try std.mem.printSentinel(
        &path_buffer,
        "{s}/recent_note.txt",
        .{directory},
        0,
    );
    try sys.writeFile(note_path, "x");
    var builder: store_mod.Builder = .empty;
    const root = try builder.push(gpa, directory, store_mod.no_parent, store_mod.flag_dir, 0);
    _ = try builder.push(gpa, "recent_note.txt", root, 0, 1);
    var store = try builder.finish(gpa);
    defer store.deinit(gpa);
    const pool = try Pool.create(gpa, testing.io, 1);
    defer pool.destroy();
    var engine: Engine = .empty;
    defer engine.deinit(gpa);
    var got: std.ArrayList(Hit) = .empty;
    defer got.deinit(gpa);

    try engine.search(gpa, pool, &store, "recent_note", .{ .limit = 5, .recency = false }, &got);
    const plain = got.items[0].score;
    engine.reset();
    try engine.search(gpa, pool, &store, "recent_note", .{ .limit = 5 }, &got);
    try testing.expectEqual(plain + recency_max, got.items[0].score);
    engine.reset();
    const slow = &.{directory};
    try engine.search(gpa, pool, &store, "recent_note", .{ .limit = 5, .no_stat = slow }, &got);
    try testing.expectEqual(plain, got.items[0].score);
}

test "recency: a refined query reuses the mtimes read, another one reads them again" {
    const gpa = testing.allocator;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    var directory_buffer: paths.Buffer = undefined;
    const directory = try sys.tmpDirAbs(&temporary, &directory_buffer);
    var builder: store_mod.Builder = .empty;
    const root = try builder.push(gpa, directory, store_mod.no_parent, store_mod.flag_dir, 0);
    _ = try builder.push(gpa, "late_note.txt", root, 0, 1);
    var store = try builder.finish(gpa);
    defer store.deinit(gpa);
    const pool = try Pool.create(gpa, testing.io, 2);
    defer pool.destroy();
    var engine: Engine = .empty;
    defer engine.deinit(gpa);
    var plain_engine: Engine = .empty;
    defer plain_engine.deinit(gpa);
    var got: std.ArrayList(Hit) = .empty;
    defer got.deinit(gpa);
    const Bonus = struct {
        /// The recency bonus `engine` gives the file for `query`.
        fn of(
            searched: *Engine,
            plain: *Engine,
            searched_store: *const Store,
            searching_pool: *Pool,
            query: []const u8,
            hits: *std.ArrayList(Hit),
        ) !i32 {
            try plain.search(gpa, searching_pool, searched_store, query, .{ .limit = 5, .recency = false }, hits);
            const plain_score = hits.items[0].score;
            try searched.search(gpa, searching_pool, searched_store, query, .{ .limit = 5 }, hits);
            return hits.items[0].score - plain_score;
        }
    };

    // Not on disk yet: no mtime, no bonus.
    try testing.expectEqual(0, try Bonus.of(&engine, &plain_engine, &store, pool, "late_no", &got));
    var path_buffer: paths.Buffer = undefined;
    try sys.writeFile(try std.mem.printSentinel(&path_buffer, "{s}/late_note.txt", .{directory}, 0), "x");
    // The next keystrokes, and the same query again: not read again.
    try testing.expectEqual(0, try Bonus.of(&engine, &plain_engine, &store, pool, "late_not", &got));
    try testing.expectEqual(0, try Bonus.of(&engine, &plain_engine, &store, pool, "late_not", &got));
    // A query that does not extend the last one reads it again.
    try testing.expectEqual(recency_max, try Bonus.of(&engine, &plain_engine, &store, pool, "late_n", &got));
    // So does any query once the ids may mean other files.
    try testing.expectEqual(recency_max, try Bonus.of(&engine, &plain_engine, &store, pool, "late_note", &got));
    engine.reset();
    try testing.expectEqual(0, engine.mtimes.count());
}

test "past candidates_max matches in all, the chunks stop keeping them" {
    const gpa = testing.allocator;
    var builder: store_mod.Builder = .empty;
    const root = try builder.push(gpa, "/r", store_mod.no_parent, store_mod.flag_dir, 0);
    for (0..4 * chunk_entries) |i| {
        var name_text: [32]u8 = undefined;
        _ = try builder.push(gpa, try std.mem.print(&name_text, "match_{d}", .{i}), root, 0, 1);
    }
    var store = try builder.finish(gpa);
    defer store.deinit(gpa);
    const chunks_count = try std.math.divCeil(usize, store.len(), chunk_entries);
    const partials = try gpa.alloc(Partial, chunks_count);
    defer {
        for (partials) |*partial| partial.deinit(gpa);
        gpa.free(partials);
    }
    for (partials) |*partial| partial.* = .{};
    var context: SiftContext = .{
        .gpa = gpa,
        .store = &store,
        .ids = null,
        .query_mask = store_mod.charMask("match"),
        .query_folded = "match",
        .kept_max = 10,
        .candidates_max = chunk_entries + chunk_entries / 2,
        .partials = partials,
        .skip_before = store.rootsCount(),
    };
    // In order, as one worker takes them.
    var start: usize = 0;
    while (start < store.len()) : (start += chunk_entries) {
        siftChunkCallback(&context, start, @min(start + chunk_entries, store.len()));
    }
    // The first chunk keeps its matches (all but the root); the second goes
    // past the cap and drops its own; the others keep none at all.
    try testing.expect(!partials[0].overflow);
    try testing.expectEqual(chunk_entries - 1, partials[0].candidates.items.len);
    for (partials[1..]) |*partial| {
        try testing.expect(partial.overflow);
        try testing.expectEqual(0, partial.candidates.capacity);
        // The top is kept all the same.
        try testing.expect(partial.top.items.len > 0);
    }
}

test "a search that cannot keep its matches for the next keystroke still has its hits" {
    const gpa = testing.allocator;
    var store = try synthetic(gpa, 50);
    defer store.deinit(gpa);
    const pool = try Pool.create(gpa, testing.io, 0);
    defer pool.destroy();
    const options: Options = .{ .limit = 10, .recency = false };
    var want: std.ArrayList(Hit) = .empty;
    defer want.deinit(gpa);
    try searchExhaustive(gpa, &store, "cargo", options.limit, &want);
    try testing.expect(want.items.len > 0);

    // Memory runs out at each allocation in turn: a search fails, or
    // returns all of its hits. Out of memory keeping its matches for the
    // next keystroke, it goes without them.
    var uncached_count: usize = 0;
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = fail_index });
        var engine: Engine = .empty;
        defer engine.deinit(failing.allocator());
        var got: std.ArrayList(Hit) = .empty;
        defer got.deinit(failing.allocator());
        engine.search(failing.allocator(), pool, &store, "cargo", options, &got) catch continue;
        try testing.expectEqual(want.items.len, got.items.len);
        for (want.items, got.items) |wanted, found| {
            try testing.expectEqual(wanted.score, found.score);
        }
        if (!failing.has_induced_failure) break;
        try testing.expect(!engine.cache_valid);
        uncached_count += 1;
    }
    try testing.expect(uncached_count > 0);
}

test "the chunks' matches gathered out of memory leave no cache, not a failed search" {
    const gpa = testing.allocator;
    var partials = [_]Partial{ .{}, .{} };
    defer for (&partials) |*partial| partial.deinit(gpa);
    try partials[0].candidates.appendSlice(gpa, &.{ 1, 2, 3 });
    // More than the first list's spare room: gathering it allocates again.
    for (4..1004) |id| try partials[1].candidates.append(gpa, @intCast(id));
    for ([_]usize{ 0, 1 }) |fail_index| {
        var failing: std.testing.FailingAllocator = .init(gpa, .{
            .fail_index = fail_index,
            .resize_fail_index = 0,
        });
        var sifted: Engine.Sifted = .{};
        defer sifted.deinit(failing.allocator());
        sifted.gatherCandidates(failing.allocator(), &partials);
        try testing.expect(sifted.overflow);
        try testing.expectEqual(0, sifted.candidates.items.len);
    }
    var sifted: Engine.Sifted = .{};
    defer sifted.deinit(gpa);
    sifted.gatherCandidates(gpa, &partials);
    try testing.expect(!sifted.overflow);
    try testing.expectEqual(1003, sifted.candidates.items.len);
}
