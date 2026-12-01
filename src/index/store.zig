//! Path arena: struct-of-arrays with the same format in RAM and on disk.
//!
//! A path is not stored whole. Every entry points at its parent directory
//! (another entry), so `/home/user/Projects/x/Cargo.toml` costs "Cargo.toml"
//! plus 4 bytes. Paths are rebuilt by walking up, only for what is shown.
//!
//! The whole index is one byte buffer with the arrays laid out back to back,
//! hottest first (`masks`, scanned on every keystroke). Saving writes the
//! buffer; loading is an `mmap`: no parsing, no copy.

const std = @import("std");
const paths = @import("paths.zig");
const builtin = @import("builtin");
const assert = std.debug.assert;
const linux = std.os.linux;
const sys = @import("os");
const format = @import("format.zig");
const alignUp = format.alignUp;
const Bytes = format.Bytes;
const BytesConst = format.BytesConst;
const corpusEntry = format.corpusEntry;
const fold = @import("core").fold;

pub const no_parent: u32 = std.math.maxInt(u32);
pub const flag_dir: u8 = 1 << 0;
pub const flag_symlink: u8 = 1 << 1;
pub const flag_hidden: u8 = 1 << 2;
/// A directory, opened or not. `flag_dir` is the structure's bit: a folder
/// whose children follow (the scan went in). A folder it only indexed
/// (node_modules, .git, a cache) has this one alone, and showed as a file.
pub const flag_folder: u8 = 1 << 3;

/// 02: masks are built from folded names (accents and case, `core.fold`).
/// 03: each directory's children are sorted by name (`findChild`).
/// 04: `flag_folder` marks every directory, not only those opened.
/// 05: masks fold NFD combining diacritics onto their base letter (`core.fold`).
const magic = "LUMIDX05";

/// The first bytes of the file. The arrays after it are read in place, in
/// the host's byte order, and so is this: the format is little-endian, and
/// so must the host be (asserted).
const Header = extern struct {
    magic: [8]u8,
    entries_count: u64,
    names_size: u64,

    comptime {
        assert(builtin.cpu.arch.endian() == .little);
        assert(@sizeOf(Header) == 3 * @sizeOf(u64));
        assert(@offsetOf(Header, "entries_count") == 8);
        assert(@offsetOf(Header, "names_size") == 16);
    }

    fn encode(header: Header) [@sizeOf(Header)]u8 {
        assert(std.mem.eql(u8, &header.magic, magic));
        return std.mem.toBytes(header);
    }

    fn decode(bytes: *const [@sizeOf(Header)]u8) Header {
        return std.mem.bytesToValue(Header, bytes);
    }
};

/// The bits of a name's mask, in order: a bit per letter (both cases), per
/// digit and per common symbol of file names, then the rest of the bytes
/// (UTF-8 included) shared among the bits left, and `mask_non_ascii` last.
const mask_letter_first = 0;
const mask_digit_first = mask_letter_first + ('z' - 'a' + 1);
const mask_symbols = "._- +#@~";
const mask_symbol_first = mask_digit_first + ('9' - '0' + 1);
const mask_other_first = mask_symbol_first + mask_symbols.len;
const mask_non_ascii_bit = @bitSizeOf(u64) - 1;
const mask_other_count = mask_non_ascii_bit - mask_other_first;

comptime {
    // The bits found in a file are part of the format: these are the
    // positions files.idx was written with.
    assert(mask_digit_first == 26);
    assert(mask_symbol_first == 36);
    assert(mask_other_first == 44);
    assert(mask_other_count == 19);
}

/// Byte -> bit (0..63) for the mask prefilter, built at compile time.
pub const char_bit: [256]u6 = blk: {
    @setEvalBranchQuota(256 * mask_symbols.len * 8);
    var table: [256]u6 = undefined;
    for (0..256) |i| {
        const byte: u8 = @intCast(i);
        table[i] = switch (byte) {
            'a'...'z' => @intCast(mask_letter_first + (byte - 'a')),
            'A'...'Z' => @intCast(mask_letter_first + (byte - 'A')),
            '0'...'9' => @intCast(mask_digit_first + (byte - '0')),
            else => if (std.mem.findScalar(u8, mask_symbols, byte)) |symbol|
                @intCast(mask_symbol_first + symbol)
            else
                @intCast(mask_other_first + byte % mask_other_count),
        };
    }
    break :blk table;
};

/// Set when the name has a byte >= 0x80 (before folding). The cheap scorer
/// lowercases pure ASCII names in place, without looking for bytes to fold.
/// Also correct as a query bit: a query that still has such a byte after
/// folding only matches names that have it.
pub const mask_non_ascii: u64 = 1 << mask_non_ascii_bit;

/// 64-bit set of the characters present in `name`, folded: "español" sets
/// the bit of 'n', so the query "espanol" passes the prefilter (and the
/// other way round). Plus `mask_non_ascii`, which is why a query's mask
/// must be taken from the folded query.
pub fn charMask(name: []const u8) u64 {
    var mask: u64 = 0;
    // ASCII as is (`char_bit` already maps A-Z like a-z): one pass, as fast
    // as before folding, for nearly every name.
    for (name, 0..) |byte, i| {
        if (!std.ascii.isAscii(byte)) {
            return mask | mask_non_ascii | foldedMask(name[i -| 1..]);
        }
        mask |= @as(u64, 1) << char_bit[byte];
    }
    return mask;
}

fn foldedMask(name: []const u8) u64 {
    var mask: u64 = 0;
    var i: usize = 0;
    while (i < name.len) mask |= @as(u64, 1) << char_bit[fold.step(name, &i)];
    return mask;
}

/// Offset of each array inside the buffer. Computed the same way when
/// building and when mapping, which is what makes both formats one.
const Layout = struct {
    entries_count: usize,
    names_size: usize,
    masks_offset: usize,
    name_offsets_offset: usize,
    parents_offset: usize,
    depths_offset: usize,
    name_sizes_offset: usize,
    flags_offset: usize,
    names_offset: usize,
    size_total: usize,

    fn init(entries_count: usize, names_size: usize) Layout {
        // Widest first, so every array stays aligned whatever the count.
        const masks_offset = @sizeOf(Header);
        const name_offsets_offset = masks_offset + entries_count * @sizeOf(u64);
        const parents_offset = name_offsets_offset + entries_count * @sizeOf(u32);
        const depths_offset = parents_offset + entries_count * @sizeOf(u32);
        const name_sizes_offset = depths_offset + entries_count * @sizeOf(u16);
        const flags_offset = name_sizes_offset + entries_count * @sizeOf(u16);
        const names_offset = alignUp(flags_offset + entries_count * @sizeOf(u8));
        const layout: Layout = .{
            .entries_count = entries_count,
            .names_size = names_size,
            .masks_offset = masks_offset,
            .name_offsets_offset = name_offsets_offset,
            .parents_offset = parents_offset,
            .depths_offset = depths_offset,
            .name_sizes_offset = name_sizes_offset,
            .flags_offset = flags_offset,
            .names_offset = names_offset,
            .size_total = names_offset + names_size,
        };
        assert(layout.flags_offset + entries_count == @sizeOf(Header) + entries_count * entry_size);
        return layout;
    }
};

/// Immutable path index: built with `Builder` or mapped with `open`.
pub const Store = struct {
    bytes: Bytes,
    backing: format.Backing,
    layout: Layout,

    /// Whether its file was truncated under it (`format.damaged`).
    pub fn damaged(store: *const Store) bool {
        return format.damaged(store.bytes, store.backing);
    }

    pub fn deinit(store: *Store, gpa: std.mem.Allocator) void {
        format.release(store.bytes, store.backing, gpa);
        store.* = undefined;
    }

    pub fn len(store: *const Store) u32 {
        return @intCast(store.layout.entries_count);
    }

    fn column(store: *const Store, comptime T: type, offset: usize) []T {
        const items: [*]T = @ptrCast(@alignCast(store.bytes.ptr + offset));
        return items[0..store.layout.entries_count];
    }

    pub fn masks(store: *const Store) []u64 {
        return store.column(u64, store.layout.masks_offset);
    }
    pub fn parents(store: *const Store) []u32 {
        return store.column(u32, store.layout.parents_offset);
    }
    pub fn depths(store: *const Store) []u16 {
        return store.column(u16, store.layout.depths_offset);
    }
    pub fn flags(store: *const Store) []u8 {
        return store.column(u8, store.layout.flags_offset);
    }

    /// Checked again on every use, not only by `validate`: a private mapping
    /// still shows what others write to the file afterwards (pages not yet
    /// copied), and a bad offset read past the buffer.
    pub fn name(store: *const Store, id: u32) []const u8 {
        assert(id < store.layout.entries_count);
        const name_offset = store.column(u32, store.layout.name_offsets_offset)[id];
        const name_size = store.column(u16, store.layout.name_sizes_offset)[id];
        if (@as(usize, name_offset) + name_size > store.layout.names_size) return "";
        const start = store.layout.names_offset + name_offset;
        return store.bytes[start .. start + name_size];
    }

    /// A folder the scan went into: its children follow (`children`).
    pub fn isDir(store: *const Store, id: u32) bool {
        assert(id < store.layout.entries_count);
        return store.flags()[id] & flag_dir != 0;
    }

    /// A folder, gone into or only indexed: what a hit shows as one.
    pub fn isFolder(store: *const Store, id: u32) bool {
        assert(id < store.layout.entries_count);
        return store.flags()[id] & (flag_dir | flag_folder) != 0;
    }

    /// Absolute path of `id`, written into `out`; null if it does not fit
    /// (PATH_MAX is 4096, a deeper tree is possible) or its parents do not
    /// lead to a root. Two passes up the parent chain: one to measure, one
    /// to fill from the end. Both are bounded, for the same reason as
    /// `name`: a parent cycle written to the file after it was checked
    /// made the first one spin forever.
    pub fn path(store: *const Store, id: u32, out: []u8) ?[]const u8 {
        const parents_all = store.parents();
        const entries_count = store.layout.entries_count;
        var path_size: usize = 0;
        var entry = id;
        var steps: usize = 0;
        while (true) : (steps += 1) {
            if (entry >= entries_count) return null;
            if (steps >= entries_count) return null;
            path_size += store.name(entry).len;
            const parent = parents_all[entry];
            if (parent == no_parent) break;
            if (parent >= entries_count) return null;
            path_size += paths.separatorAfter(store.name(parent)).len;
            if (path_size > out.len) return null;
            entry = parent;
        }
        if (path_size > out.len) return null;
        var end = path_size;
        entry = id;
        for (0..steps + 1) |_| {
            const entry_name = store.name(entry);
            if (entry_name.len > end) return null;
            @memcpy(out[end - entry_name.len .. end], entry_name);
            end -= entry_name.len;
            const parent = parents_all[entry];
            if (parent == no_parent) {
                // The file changed between the two passes otherwise.
                if (end != 0) return null;
                return out[0..path_size];
            }
            if (parent >= entries_count) return null;
            const separator = paths.separatorAfter(store.name(parent));
            if (end < separator.len) return null;
            end -= separator.len;
            @memcpy(out[end..][0..separator.len], separator);
            entry = parent;
        }
        return null;
    }

    /// Deletes an entry without rebuilding: its mask becomes 0, and a
    /// non-empty query (at least one bit) can never pass `mask & q == q`.
    /// Free on the hot path. On a mapping this writes copy-on-write pages;
    /// the file on disk is untouched.
    pub fn tombstone(store: *Store, id: u32) void {
        assert(id < store.layout.entries_count);
        store.masks()[id] = 0;
        assert(store.isTombstoned(id));
    }

    pub fn isTombstoned(store: *const Store, id: u32) bool {
        assert(id < store.layout.entries_count);
        return store.masks()[id] == 0;
    }

    /// Roots come first, with `no_parent`.
    pub fn rootsCount(store: *const Store) u32 {
        var roots_count: u32 = 0;
        for (store.parents()) |parent| {
            if (parent != no_parent) break;
            roots_count += 1;
        }
        return roots_count;
    }

    /// Range of the direct children of `directory`. The level-by-level scan leaves
    /// the parent array non-decreasing, so children are contiguous and a
    /// binary search finds them with zero extra memory. Valid only for
    /// stores built by `scan`. Parents written out of order to the file
    /// after `validate` (`rsync --inplace` restoring ~/.cache) give a range
    /// that may hold other folders' entries (`findChild` checks), never a
    /// bad one: both searches take the same steps until they meet
    /// `directory`, so `lo <= hi` whatever the array holds.
    pub fn children(store: *const Store, directory: u32) struct { lo: u32, hi: u32 } {
        assert(directory < store.layout.entries_count);
        const from = store.rootsCount();
        const tail = store.parents()[from..];
        const lo = from + lowerBound(tail, directory);
        const hi = from + upperBound(tail, directory);
        if (lo > hi) return .{ .lo = @intCast(lo), .hi = @intCast(lo) };
        assert(hi <= store.layout.entries_count);
        return .{ .lo = @intCast(lo), .hi = @intCast(hi) };
    }

    /// Child of `directory` named `child_name`: two binary searches, one for
    /// the children and one among them by name (scan-built stores only: the
    /// scan sorts each directory's entries).
    pub fn findChild(store: *const Store, directory: u32, child_name: []const u8) ?u32 {
        const range = store.children(directory);
        var lo = range.lo;
        var hi = range.hi;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            switch (std.mem.order(u8, store.name(mid), child_name)) {
                .lt => lo = mid + 1,
                .gt => hi = mid,
                .eq => {
                    // Not when the file changed after `validate` (see `children`).
                    if (store.parents()[mid] != directory) return null;
                    return if (store.isTombstoned(mid)) null else mid;
                },
            }
        }
        return null;
    }

    pub fn liveCount(store: *const Store) usize {
        var live_count: usize = 0;
        for (store.masks()) |mask| live_count += @intFromBool(mask != 0);
        return live_count;
    }

    /// Writes the buffer as is to `path_z`, atomically (a temporary file,
    /// then rename: a crash midway never leaves a corrupt index in place).
    pub fn save(store: *const Store, path_z: [:0]const u8) sys.Error!void {
        try sys.writeFileAtomic(path_z, store.bytes);
    }

    /// Writes atomically and maps the exact inode written so concurrent
    /// writers replacing `path_z` cannot swap the backing store after save.
    pub fn saveAndMap(store: *const Store, path_z: [:0]const u8) (sys.Error || error{BadIndex})!Store {
        const bytes = try sys.writeFileAtomicMapped(path_z, store.bytes);
        errdefer sys.unmap(bytes);
        return parse(bytes, .mapped);
    }

    /// Maps an index file. PROT_WRITE with MAP_PRIVATE is copy-on-write, so
    /// tombstones never reach the file.
    pub fn open(path_z: [:0]const u8) (sys.Error || error{BadIndex})!Store {
        const bytes = try sys.mapPrivate(path_z);
        errdefer sys.unmap(bytes);
        return parse(bytes, .mapped);
    }

    /// Checks that `bytes` is a well-formed index and wraps it without copying.
    /// `backing` says how `deinit` releases it (munmap, or free with the
    /// allocator it is given).
    ///
    /// The file comes from disk, so it may be truncated (disk full during a
    /// save), from another version, or garbage. Everything a later access
    /// trusts is checked here, once, in linear passes (~1 ms for 1M entries):
    /// the header and layout fit the buffer exactly, every name lies inside
    /// the names blob, and every parent is `no_parent` (roots, first) or an
    /// earlier entry, so walking up from any entry ends at a root.
    pub fn parse(bytes: Bytes, backing: format.Backing) error{BadIndex}!Store {
        const layout = try validate(bytes);
        if (format.damaged(bytes, backing)) return error.BadIndex;
        return .{ .bytes = bytes, .backing = backing, .layout = layout };
    }
};

/// Bytes per entry across all the arrays: mask, name offset, parent, depth,
/// name size and flags.
const entry_size = @sizeOf(u64) + @sizeOf(u32) + @sizeOf(u32) + @sizeOf(u16) + @sizeOf(u16) +
    @sizeOf(u8);

comptime {
    assert(entry_size == 21);
}

fn validate(bytes: BytesConst) error{BadIndex}!Layout {
    if (bytes.len < @sizeOf(Header)) return error.BadIndex;
    const header = Header.decode(bytes[0..@sizeOf(Header)]);
    if (!std.mem.eql(u8, &header.magic, magic)) return error.BadIndex;
    // Bound both before any arithmetic on them, so the layout cannot
    // overflow. Ids are u32 and `no_parent` is reserved.
    if (header.entries_count > (bytes.len - @sizeOf(Header)) / entry_size) return error.BadIndex;
    if (header.entries_count >= no_parent) return error.BadIndex;
    if (header.names_size > bytes.len) return error.BadIndex;
    const layout = Layout.init(@intCast(header.entries_count), @intCast(header.names_size));
    if (layout.size_total != bytes.len) return error.BadIndex;

    const entries_count = layout.entries_count;
    const name_offsets = viewConst(u32, bytes, layout.name_offsets_offset, entries_count);
    const name_sizes = viewConst(u16, bytes, layout.name_sizes_offset, entries_count);
    for (name_offsets, name_sizes) |name_offset, name_size| {
        if (@as(u64, name_offset) + name_size > layout.names_size) return error.BadIndex;
    }
    const parents = viewConst(u32, bytes, layout.parents_offset, entries_count);
    var roots_count: usize = 0;
    while (roots_count < entries_count and parents[roots_count] == no_parent) roots_count += 1;
    for (parents[roots_count..], roots_count..) |parent, id| {
        // Also rejects a `no_parent` after the roots.
        if (parent >= id) return error.BadIndex;
    }
    // `children` and `findChild` binary-search what the scan leaves: the
    // parents in order, each folder's names sorted. A file without them made
    // those searches find the wrong entries (and `tombstoneBaseTree` hide
    // them).
    const names = bytes[layout.names_offset..][0..layout.names_size];
    var id = roots_count + 1;
    while (id < entries_count) : (id += 1) {
        const parent = parents[id];
        const parent_before = parents[id - 1];
        if (parent < parent_before) return error.BadIndex;
        if (parent != parent_before) continue;
        const offset_before = name_offsets[id - 1];
        const size_before = name_sizes[id - 1];
        const offset = name_offsets[id];
        const size = name_sizes[id];
        if (@as(u64, offset_before) + size_before > layout.names_size) return error.BadIndex;
        if (@as(u64, offset) + size > layout.names_size) return error.BadIndex;
        const name_before = names[offset_before..][0..size_before];
        const name = names[offset..][0..size];
        if (std.mem.order(u8, name_before, name) == .gt) return error.BadIndex;
    }
    return layout;
}

fn viewConst(comptime T: type, bytes: BytesConst, offset: usize, count: usize) []const T {
    const items: [*]const T = @ptrCast(@alignCast(bytes.ptr + offset));
    return items[0..count];
}

/// The first position in `sorted` whose value is not below `value`.
fn lowerBound(sorted: []const u32, value: u32) usize {
    var lo: usize = 0;
    var hi: usize = sorted.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (sorted[mid] < value) lo = mid + 1 else hi = mid;
    }
    return lo;
}

/// The first position in `sorted` whose value is above `value`.
fn upperBound(sorted: []const u32, value: u32) usize {
    var lo: usize = 0;
    var hi: usize = sorted.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (sorted[mid] <= value) lo = mid + 1 else hi = mid;
    }
    return lo;
}

/// Collects entries, then lays them out in the final buffer.
pub const Builder = struct {
    pub const empty: Builder = .{};

    names: std.ArrayList(u8) = .empty,
    name_offsets: std.ArrayList(u32) = .empty,
    name_sizes: std.ArrayList(u16) = .empty,
    parents: std.ArrayList(u32) = .empty,
    flags: std.ArrayList(u8) = .empty,
    masks: std.ArrayList(u64) = .empty,
    depths: std.ArrayList(u16) = .empty,

    pub fn deinit(builder: *Builder, gpa: std.mem.Allocator) void {
        inline for (.{
            "names",
            "name_offsets",
            "name_sizes",
            "parents",
            "flags",
            "masks",
            "depths",
        }) |column| @field(builder, column).deinit(gpa);
        // Reusable: `finish` leaves an empty builder.
        builder.* = .empty;
    }

    pub fn len(builder: *const Builder) u32 {
        return @intCast(builder.name_offsets.items.len);
    }

    pub fn name(builder: *const Builder, id: u32) []const u8 {
        assert(id < builder.len());
        const offset = builder.name_offsets.items[id];
        return builder.names.items[offset..][0..builder.name_sizes.items[id]];
    }

    /// Absolute path of `id`, written into `out`; null if `id` is out of
    /// bounds, does not fit `out`, or its parent chain does not reach a root.
    pub fn path(builder: *const Builder, id: u32, out: []u8) ?[]const u8 {
        const entries_count = builder.len();
        const parents_all = builder.parents.items;
        var path_size: usize = 0;
        var entry = id;
        var steps: usize = 0;
        while (true) : (steps += 1) {
            if (entry >= entries_count) return null;
            if (steps >= entries_count) return null;
            path_size += builder.name(entry).len;
            const parent = parents_all[entry];
            if (parent == no_parent) break;
            if (parent >= entries_count) return null;
            path_size += paths.separatorAfter(builder.name(parent)).len;
            if (path_size > out.len) return null;
            entry = parent;
        }
        if (path_size > out.len) return null;
        var end = path_size;
        entry = id;
        for (0..steps + 1) |_| {
            const entry_name = builder.name(entry);
            if (entry_name.len > end) return null;
            @memcpy(out[end - entry_name.len .. end], entry_name);
            end -= entry_name.len;
            const parent = parents_all[entry];
            if (parent == no_parent) {
                if (end != 0) return null;
                return out[0..path_size];
            }
            if (parent >= entries_count) return null;
            const separator = paths.separatorAfter(builder.name(parent));
            if (end < separator.len) return null;
            end -= separator.len;
            @memcpy(out[end..][0..separator.len], separator);
            entry = parent;
        }
        return null;
    }

    /// Adds an entry under `parent` (an earlier entry, or `no_parent` for a
    /// root). A name longer than a u16 can measure is cut (Linux names stop
    /// at 255 bytes; a root is a whole path, at most 4096). Atomic on OOM:
    /// all 7 columns stay the same length if any reservation fails.
    pub fn push(
        builder: *Builder,
        gpa: std.mem.Allocator,
        entry_name: []const u8,
        parent: u32,
        flags: u8,
        depth: u16,
    ) std.mem.Allocator.Error!u32 {
        const id = builder.len();
        assert(id < no_parent);
        // The pair of `validate`'s check, except for the delta's scaffolding
        // roots, which come after other entries.
        if (parent != no_parent) assert(parent < id);
        const short = entry_name[0..@min(entry_name.len, std.math.maxInt(u16))];
        if (builder.names.items.len + short.len > std.math.maxInt(u32)) {
            return error.OutOfMemory;
        }
        try builder.name_offsets.ensureUnusedCapacity(gpa, 1);
        try builder.names.ensureUnusedCapacity(gpa, short.len);
        try builder.name_sizes.ensureUnusedCapacity(gpa, 1);
        try builder.parents.ensureUnusedCapacity(gpa, 1);
        try builder.flags.ensureUnusedCapacity(gpa, 1);
        try builder.masks.ensureUnusedCapacity(gpa, 1);
        try builder.depths.ensureUnusedCapacity(gpa, 1);
        builder.name_offsets.appendAssumeCapacity(@intCast(builder.names.items.len));
        builder.names.appendSliceAssumeCapacity(short);
        builder.name_sizes.appendAssumeCapacity(@intCast(short.len));
        builder.parents.appendAssumeCapacity(parent);
        builder.flags.appendAssumeCapacity(flags);
        builder.masks.appendAssumeCapacity(charMask(short));
        builder.depths.appendAssumeCapacity(depth);
        return id;
    }

    /// Scaffolding: rebuilds paths but never shows up (mask 0, like a
    /// tombstone; `path()` does not look at masks).
    pub fn pushStructural(
        builder: *Builder,
        gpa: std.mem.Allocator,
        entry_name: []const u8,
        parent: u32,
        flags: u8,
        depth: u16,
    ) std.mem.Allocator.Error!u32 {
        const id = try builder.push(gpa, entry_name, parent, flags, depth);
        builder.masks.items[id] = 0;
        return id;
    }

    pub fn tombstone(builder: *Builder, id: u32) void {
        builder.masks.items[id] = 0;
    }

    /// Builds a `Store` snapshot without emptying the builder. On error the
    /// builder is left as it was.
    pub fn toStore(builder: *const Builder, gpa: std.mem.Allocator) std.mem.Allocator.Error!Store {
        const layout = Layout.init(builder.len(), builder.names.items.len);
        assert(layout.entries_count < no_parent);
        assert(layout.names_size <= std.math.maxInt(u32));
        const bytes = try gpa.alignedAlloc(u8, .@"8", layout.size_total);
        @memset(bytes, 0);
        const header: Header = .{
            .magic = magic.*,
            .entries_count = layout.entries_count,
            .names_size = layout.names_size,
        };
        @memcpy(bytes[0..@sizeOf(Header)], &header.encode());
        put(bytes, layout.masks_offset, builder.masks.items);
        put(bytes, layout.name_offsets_offset, builder.name_offsets.items);
        put(bytes, layout.parents_offset, builder.parents.items);
        put(bytes, layout.depths_offset, builder.depths.items);
        put(bytes, layout.name_sizes_offset, builder.name_sizes.items);
        put(bytes, layout.flags_offset, builder.flags.items);
        put(bytes, layout.names_offset, builder.names.items);
        return .{ .bytes = bytes, .backing = .heap, .layout = layout };
    }

    /// Builds the store and empties the builder. On error the builder is
    /// left as it was.
    pub fn finish(builder: *Builder, gpa: std.mem.Allocator) std.mem.Allocator.Error!Store {
        const built = try builder.toStore(gpa);
        builder.deinit(gpa);
        return built;
    }
};

fn put(destination: []u8, offset: usize, column: anytype) void {
    const source = std.mem.sliceAsBytes(column);
    @memcpy(destination[offset .. offset + source.len], source);
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn sample(gpa: std.mem.Allocator) !Store {
    var builder: Builder = .empty;
    const root = try builder.push(gpa, "/home/u", no_parent, flag_dir, 0);
    const project = try builder.push(gpa, "proj", root, flag_dir, 1);
    // Each folder's names sorted, as the scan leaves them (`validate`).
    _ = try builder.push(gpa, "readme.md", root, 0, 1);
    _ = try builder.push(gpa, "Cargo.toml", project, 0, 2);
    _ = try builder.push(gpa, "src", project, flag_dir, 2);
    return builder.finish(gpa);
}

test "char_bit gives every byte the bit files.idx 03 was written with" {
    for (0..256) |i| {
        const byte: u8 = @intCast(i);
        const written: u6 = switch (byte) {
            'a'...'z' => @intCast(byte - 'a'),
            'A'...'Z' => @intCast(byte - 'A'),
            '0'...'9' => @intCast(26 + (byte - '0')),
            '.' => 36,
            '_' => 37,
            '-' => 38,
            ' ' => 39,
            '+' => 40,
            '#' => 41,
            '@' => 42,
            '~' => 43,
            else => @intCast(44 + byte % 19),
        };
        try testing.expectEqual(written, char_bit[byte]);
    }
}

test "paths are rebuilt from parents" {
    var store = try sample(testing.allocator);
    defer store.deinit(testing.allocator);
    var path_buffer: [256]u8 = undefined;
    try testing.expectEqualStrings("/home/u/proj/Cargo.toml", store.path(3, &path_buffer).?);
    try testing.expectEqualStrings("/home/u", store.path(0, &path_buffer).?);
}

test "children by binary search and tombstones" {
    var store = try sample(testing.allocator);
    defer store.deinit(testing.allocator);
    // What `children` needs; `parse` refuses a file without it.
    _ = try Store.parse(store.bytes, .mapped);
    const range = store.children(1);
    try testing.expectEqual(@as(u32, 3), range.lo);
    try testing.expectEqual(@as(u32, 5), range.hi);
    try testing.expectEqual(@as(?u32, 4), store.findChild(1, "src"));
    store.tombstone(4);
    try testing.expectEqual(@as(?u32, null), store.findChild(1, "src"));
    try testing.expectEqual(@as(usize, 4), store.liveCount());
}

test "findChild: a binary search among a directory's sorted children" {
    const gpa = testing.allocator;
    var builder: Builder = .empty;
    const root = try builder.push(gpa, "/r", no_parent, flag_dir, 0);
    const subdirectory = try builder.push(gpa, "a", root, flag_dir, 1);
    const names = [_][]const u8{ "Z", "b", "c.txt", "d", "e", "f", "g" };
    for (names) |child_name| _ = try builder.push(gpa, child_name, root, 0, 1);
    for (names) |child_name| _ = try builder.push(gpa, child_name, subdirectory, 0, 2);
    var store = try builder.finish(gpa);
    defer store.deinit(gpa);
    for (names) |child_name| {
        const id = store.findChild(root, child_name).?;
        try testing.expectEqualStrings(child_name, store.name(id));
        try testing.expectEqual(root, store.parents()[id]);
        const nested = store.findChild(subdirectory, child_name).?;
        try testing.expectEqual(subdirectory, store.parents()[nested]);
    }
    try testing.expectEqual(@as(?u32, null), store.findChild(root, "c"));
    try testing.expectEqual(@as(?u32, null), store.findChild(root, "zz"));
    store.tombstone(store.findChild(subdirectory, "e").?);
    try testing.expectEqual(@as(?u32, null), store.findChild(subdirectory, "e"));
}

test "a mapping written to after it was checked never hangs or reads out of bounds" {
    // What `validate` accepted, changed underneath (a private mapping shows
    // writes to pages it has not copied yet).
    var store = try sample(testing.allocator);
    defer store.deinit(testing.allocator);
    var path_buffer: [256]u8 = undefined;
    const parents = store.parents();
    // proj -> Cargo.toml -> proj: a cycle.
    parents[1] = 3;
    try testing.expectEqual(@as(?[]const u8, null), store.path(3, &path_buffer));
    // Out of range.
    parents[1] = 99;
    try testing.expectEqual(@as(?[]const u8, null), store.path(3, &path_buffer));
    parents[1] = 0;
    // `src` handed to the root: the search among proj's children meets an
    // entry of another folder, and finds nothing rather than crashing.
    parents[4] = 0;
    try testing.expectEqual(@as(?u32, null), store.findChild(1, "src"));
    const range = store.children(1);
    try testing.expect(range.lo <= range.hi);
    parents[4] = 1;
    try testing.expectEqual(@as(?u32, 4), store.findChild(1, "src"));
    store.column(u32, store.layout.name_offsets_offset)[2] = std.math.maxInt(u32);
    try testing.expectEqualStrings("", store.name(2));
    try testing.expectEqualStrings("/home/u/proj/Cargo.toml", store.path(3, &path_buffer).?);
    // Too long for the buffer: no path, not an empty one.
    try testing.expectEqual(@as(?[]const u8, null), store.path(3, path_buffer[0..10]));
}

test "save and map give the same index; tombstones stay in memory" {
    var store = try sample(testing.allocator);
    defer store.deinit(testing.allocator);
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    var directory_buffer: paths.Buffer = undefined;
    const directory = try sys.tmpDirPath(&temporary, &directory_buffer);
    var index_path_buffer: paths.Buffer = undefined;
    const index_path = try std.mem.printSentinel(&index_path_buffer, "{s}/idx", .{directory}, 0);
    try store.save(index_path);

    var mapped = try Store.open(index_path);
    defer mapped.deinit(testing.allocator);
    try testing.expectEqual(store.len(), mapped.len());
    var path_buffer: [256]u8 = undefined;
    try testing.expectEqualStrings("/home/u/proj/Cargo.toml", mapped.path(3, &path_buffer).?);
    mapped.tombstone(3);

    var again = try Store.open(index_path);
    defer again.deinit(testing.allocator);
    try testing.expect(!again.isTombstoned(3));
}

test "files.idx truncated by another process while mapped: no crash, marked damaged" {
    // MYP-556: `cp copy.idx files.idx` truncates the file in place, and
    // `name` or `path` of an entry past the new end was a SIGBUS.
    const gpa = testing.allocator;
    var builder: Builder = .empty;
    const root = try builder.push(gpa, "/home/u", no_parent, flag_dir, 0);
    var name_buffer: [16]u8 = undefined;
    const entries_count = 20_000;
    for (0..entries_count) |i| {
        const entry_name = try std.mem.print(&name_buffer, "f{d:0>6}", .{i});
        _ = try builder.push(gpa, entry_name, root, 0, 1);
    }
    var store = try builder.finish(gpa);
    defer store.deinit(gpa);
    var test_dir = try sys.TestDir.init();
    defer test_dir.deinit();
    var index_path_buffer: paths.Buffer = undefined;
    const index_path = try test_dir.path(&index_path_buffer, "files.idx");
    const last: u32 = entries_count;

    var path_buffer: [256]u8 = undefined;

    // The start-up snapshot, mapped as it is on disk.
    try store.save(index_path);
    var opened = try Store.open(index_path);
    defer opened.deinit(gpa);
    try testing.expectEqualStrings("/home/u/f019999", opened.path(last, &path_buffer).?);
    try sys.writeFile(index_path, store.bytes[0..4096]);
    // Reads as zeros past the end now: whatever comes back, no crash.
    std.mem.doNotOptimizeAway(opened.name(last));
    std.mem.doNotOptimizeAway(opened.path(last, &path_buffer));
    std.mem.doNotOptimizeAway(opened.findChild(0, "f010000"));
    std.mem.doNotOptimizeAway(opened.liveCount());
    try testing.expect(opened.damaged());

    // What a rescan maps: the same on a file system that cannot clone; on
    // one that can, the truncation does not reach it.
    var saved = try store.saveAndMap(index_path);
    defer saved.deinit(gpa);
    try sys.writeFile(index_path, store.bytes[0..4096]);
    std.mem.doNotOptimizeAway(saved.name(last));
    std.mem.doNotOptimizeAway(saved.path(last, &path_buffer));
    std.mem.doNotOptimizeAway(saved.findChild(0, "f010000"));
    std.mem.doNotOptimizeAway(saved.liveCount());
}

test "mask prefilter" {
    const query_mask = charMask("cgo");
    try testing.expect(charMask("Cargo.toml") & query_mask == query_mask);
    try testing.expect(charMask("README") & query_mask != query_mask);
}

test "mask prefilter folds accents and case, both ways" {
    // Same letters; only the original's non-ASCII marker differs.
    try testing.expectEqual(charMask("espanol.txt") | mask_non_ascii, charMask("español.txt"));
    try testing.expectEqual(charMask("configuracion") | mask_non_ascii, charMask("CONFIGURACIÓN"));
    try testing.expect(charMask("español.txt") & charMask("espanol") == charMask("espanol"));
    // Queries are folded first (as `search` does): "ñu" -> "nu".
    var query_folded: [8]u8 = undefined;
    const query_mask = charMask(fold.foldInto(&query_folded, "ñu"));
    try testing.expect(charMask("Ñandú") & query_mask == query_mask);
    try testing.expect(charMask("nandu") & query_mask == query_mask);
    // A symbol is not a letter: "×" does not set the bit of 'x'.
    try testing.expect(charMask("3×4") & charMask("x") != charMask("x"));
    try testing.expect(charMask("español") & mask_non_ascii != 0);
    try testing.expect(charMask("espanol") & mask_non_ascii == 0);
    // NFD combining diacritic attached to a preceding ASCII letter folds identically to NFC.
    try testing.expectEqual(charMask("café.pdf"), charMask("cafe\u{0301}.pdf"));
    try testing.expectEqual(charMask("acción"), charMask("accio\u{0301}n"));
    for (0..256) |byte| try testing.expect(char_bit[byte] != 63);
}

test "Store.parse rejects a mapped index truncated into mapguard zero pages" {
    const gpa = testing.allocator;
    var test_dir = testing.tmpDir(.{});
    defer test_dir.cleanup();
    var dir_buf: paths.Buffer = undefined;
    const dir = try sys.tmpDirAbs(&test_dir, &dir_buf);
    var path_buf: paths.Buffer = undefined;
    const path = try std.mem.printSentinel(&path_buf, "{s}/files.idx", .{dir}, 0);

    const page = std.heap.pageSize();
    var builder: Builder = .empty;
    defer builder.deinit(gpa);
    const root_id = try builder.push(gpa, "/root", no_parent, flag_dir, 0);
    var i: usize = 0;
    while (Layout.init(builder.len(), builder.names.items.len).size_total < page * 2) : (i += 1) {
        var name_buf: [32]u8 = undefined;
        const child_name = try std.mem.print(&name_buf, "file_{d:0>5}.txt", .{i});
        _ = try builder.push(gpa, child_name, root_id, 0, 1);
    }
    var built = try builder.finish(gpa);
    defer built.deinit(gpa);
    try built.save(path);

    const bytes = try sys.mapPrivate(path);
    defer sys.unmap(bytes);
    // Truncate past the first page so pass 2 of validate() hits mapguard zeros in `names`.
    try sys.writeFile(path, built.bytes[0..page]);
    try testing.expectError(error.BadIndex, Store.parse(bytes, .mapped));
}

// ------------------------------------------------- corrupt indexes, fuzzing

/// Touches everything a reader of a store may touch: must never crash on a
/// store that `parse` accepted.
fn exercise(store: *const Store) void {
    var path_buffer: [512]u8 = undefined;
    var sum: usize = store.rootsCount() + store.liveCount();
    for (0..store.len()) |i| {
        const id: u32 = @intCast(i);
        const path_length = if (store.path(id, &path_buffer)) |path| path.len else 0;
        sum +%= store.name(id).len + path_length + @intFromBool(store.isDir(id));
        const range = store.children(id);
        assert(range.lo <= range.hi);
        assert(range.hi <= store.len());
        if (store.findChild(id, "x")) |child| sum +%= child;
    }
    std.mem.doNotOptimizeAway(sum);
}

fn sampleBytes(gpa: std.mem.Allocator) !Bytes {
    const store = try sample(gpa);
    // Owned by the caller now.
    return store.bytes;
}

test "corrupt indexes are rejected, not trusted" {
    const gpa = testing.allocator;
    const good = try sampleBytes(gpa);
    defer gpa.free(good);
    _ = try Store.parse(good, .heap);

    const bad = try gpa.alignedAlloc(u8, .@"8", good.len);
    defer gpa.free(bad);
    const layout = (try Store.parse(good, .heap)).layout;

    // Truncated anywhere (a save interrupted by a full disk), or empty.
    for (0..good.len) |cut| try testing.expectError(
        error.BadIndex,
        Store.parse(good[0..cut], .heap),
    );

    // Wrong magic (another version).
    @memcpy(bad, good);
    bad[7] = '1';
    try testing.expectError(error.BadIndex, Store.parse(bad, .heap));

    // Entry count so large the layout arithmetic would overflow.
    @memcpy(bad, good);
    std.mem.writeInt(u64, bad[8..16], std.math.maxInt(u64), .little);
    try testing.expectError(error.BadIndex, Store.parse(bad, .heap));
    std.mem.writeInt(u64, bad[8..16], std.math.maxInt(u64) / 8 + 1, .little);
    try testing.expectError(error.BadIndex, Store.parse(bad, .heap));

    // Names blob length that does not match the file.
    @memcpy(bad, good);
    std.mem.writeInt(u64, bad[16..24], std.math.maxInt(u64), .little);
    try testing.expectError(error.BadIndex, Store.parse(bad, .heap));

    // A name past the end of the names blob.
    @memcpy(bad, good);
    const name_offset_bad: u32 = @intCast(layout.names_size - 3);
    const name_offset_at = layout.name_offsets_offset + 4 * 2;
    std.mem.writeInt(u32, bad[name_offset_at..][0..4], name_offset_bad, .little);
    try testing.expectError(error.BadIndex, Store.parse(bad, .heap));
    @memcpy(bad, good);
    const name_size_bad = std.math.maxInt(u16);
    std.mem.writeInt(u16, bad[layout.name_sizes_offset + 2 * 4 ..][0..2], name_size_bad, .little);
    try testing.expectError(error.BadIndex, Store.parse(bad, .heap));

    // A parent out of range, a cycle (path() would loop forever), a parent
    // after its child, and a root that is not at the start.
    for ([_]struct { id: usize, parent: u32 }{
        .{ .id = 3, .parent = 99 },
        .{ .id = 1, .parent = 1 },
        .{ .id = 1, .parent = 3 },
        .{ .id = 2, .parent = no_parent },
    }) |corruption| {
        @memcpy(bad, good);
        const parent_at = layout.parents_offset + 4 * corruption.id;
        std.mem.writeInt(u32, bad[parent_at..][0..4], corruption.parent, .little);
        try testing.expectError(error.BadIndex, Store.parse(bad, .heap));
    }
    // Parents each before their child, but out of order: `children` would
    // binary-search them.
    @memcpy(bad, good);
    std.mem.writeInt(u32, bad[layout.parents_offset + 4 * 4 ..][0..4], 0, .little);
    try testing.expectError(error.BadIndex, Store.parse(bad, .heap));

    // A folder's names out of order ("src" before "Cargo.toml"): `findChild`
    // would miss them.
    @memcpy(bad, good);
    const offsets_at = layout.name_offsets_offset;
    const sizes_at = layout.name_sizes_offset;
    for ([_]struct { usize, usize }{ .{ offsets_at, 4 }, .{ sizes_at, 2 } }) |column| {
        const at, const width = column;
        var third: [4]u8 = undefined;
        @memcpy(third[0..width], bad[at + width * 3 ..][0..width]);
        @memcpy(bad[at + width * 3 ..][0..width], bad[at + width * 4 ..][0..width]);
        @memcpy(bad[at + width * 4 ..][0..width], third[0..width]);
    }
    try testing.expectError(error.BadIndex, Store.parse(bad, .heap));
}

test "a truncated index file fails to open" {
    const gpa = testing.allocator;
    const good = try sampleBytes(gpa);
    defer gpa.free(good);
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    var directory_buffer: paths.Buffer = undefined;
    const directory = try sys.tmpDirPath(&temporary, &directory_buffer);
    var index_path_buffer: paths.Buffer = undefined;
    const index_path = try std.mem.printSentinel(&index_path_buffer, "{s}/idx", .{directory}, 0);
    try sys.writeFile(index_path, good[0 .. good.len - 5]);
    try testing.expectError(error.BadIndex, Store.open(index_path));
    try sys.writeFile(index_path, "not an index at all, just text");
    try testing.expectError(error.BadIndex, Store.open(index_path));
}

test "random byte flips never crash" {
    const gpa = testing.allocator;
    const good = try sampleBytes(gpa);
    defer gpa.free(good);
    const bad = try gpa.alignedAlloc(u8, .@"8", good.len);
    defer gpa.free(bad);
    var prng = std.Random.DefaultPrng.init(17);
    const random = prng.random();
    var accepted: usize = 0;
    for (0..20_000) |_| {
        @memcpy(bad, good);
        for (0..random.intRangeAtMost(usize, 1, 4)) |_| {
            bad[random.uintLessThan(usize, bad.len)] = random.int(u8);
        }
        const cut_short = random.uintLessThan(u8, 8) == 0;
        const cut = if (cut_short) random.uintAtMost(usize, bad.len) else bad.len;
        if (Store.parse(bad[0..cut], .heap)) |store| {
            exercise(&store);
            accepted += 1;
        } else |_| {}
    }
    // Flips in masks, depths, flags and names are harmless: many pass.
    try testing.expect(accepted > 0);
}

fn fuzzParse(_: void, smith: *testing.Smith) anyerror!void {
    var input: [1024]u8 align(format.alignment_bytes) = undefined;
    const bytes = input[0..smith.slice(&input)];
    // Often give it a plausible header, so the fuzzer gets past the magic
    // and the length check to the per-entry ones.
    if (bytes.len >= @sizeOf(Header) and smith.value(bool)) {
        @memcpy(bytes[0..8], magic);
        const entries_fit = (bytes.len - @sizeOf(Header)) / entry_size;
        const entries_count = smith.valueRangeAtMost(u32, 0, @intCast(entries_fit));
        const fixed = Layout.init(entries_count, 0).size_total;
        std.mem.writeInt(u64, bytes[8..16], entries_count, .little);
        std.mem.writeInt(u64, bytes[16..24], bytes.len -| fixed, .little);
    }
    if (Store.parse(bytes, .heap)) |store| exercise(&store) else |_| {}
}

test "fuzz: parsing arbitrary bytes never crashes" {
    const gpa = testing.allocator;
    const good = try sampleBytes(gpa);
    defer gpa.free(good);
    const seed = try corpusEntry(gpa, good);
    defer gpa.free(seed);
    try testing.fuzz({}, fuzzParse, .{ .corpus = &.{ seed, "\x08\x00\x00\x00" ++ magic } });
}

fn fuzzBuilt(_: void, smith: *testing.Smith) anyerror!void {
    const gpa = testing.allocator;
    var builder: Builder = .empty;
    defer builder.deinit(gpa);
    const roots = smith.valueRangeAtMost(u8, 1, 3);
    for (0..roots) |_| _ = try builder.push(gpa, "/r", no_parent, flag_dir, 0);

    var parent: u32 = 0;
    while (parent < builder.len() and builder.len() < 300 and !smith.eosWeightedSimple(15, 1)) : (parent += 1) {
        const count = smith.valueRangeAtMost(u8, 0, 6);
        if (count == 0) continue;
        var child_names: [6][]u8 = undefined;
        var stored: usize = 0;
        defer for (child_names[0..stored]) |s| gpa.free(s);
        var name_letters: [40]u8 = undefined;
        for (0..count) |_| {
            const raw = name_letters[0..smith.slice(&name_letters)];
            child_names[stored] = try gpa.dupe(u8, raw);
            stored += 1;
        }
        std.mem.sort([]u8, child_names[0..stored], {}, struct {
            fn lessThan(_: void, a: []u8, b: []u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lessThan);
        const depth = builder.depths.items[parent] +| 1;
        for (child_names[0..stored], 0..) |entry_name, idx| {
            if (idx > 0 and std.mem.eql(u8, child_names[idx - 1], entry_name)) continue;
            if (builder.len() >= 300) break;
            _ = try builder.push(gpa, entry_name, parent, smith.value(u8), depth);
        }
    }
    var built = try builder.finish(gpa);
    defer built.deinit(gpa);
    // What the builder writes, the validator must accept, unchanged.
    const parsed = try Store.parse(built.bytes, .heap);
    var path_built: paths.Buffer = undefined;
    var path_parsed: paths.Buffer = undefined;
    for (0..built.len()) |i| try testing.expectEqualStrings(
        built.path(@intCast(i), &path_built) orelse "",
        parsed.path(@intCast(i), &path_parsed) orelse "",
    );
    exercise(&parsed);
}

test "fuzz: every index the builder writes is accepted" {
    try testing.fuzz({}, fuzzBuilt, .{
        .corpus = &.{
            "\x02\x01\x03a\x02b\x04c\x01d\x03e",
            "\x01\x04alpha\x03beta\x05gamma\x02delta",
        },
    });
}

test "Builder.push keeps all columns aligned on OOM and Builder.path resolves entries" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 10 });
    for (0..12) |fail_at| {
        failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_at });
        const allocator = failing.allocator();
        var builder: Builder = .empty;
        defer builder.deinit(allocator);
        _ = builder.push(allocator, "/root", no_parent, flag_dir, 0) catch {};
        if (builder.len() > 0) {
            _ = builder.push(allocator, "child", 0, 0, 1) catch {};
        }
        const n = builder.len();
        try testing.expectEqual(n, @as(u32, @intCast(builder.name_offsets.items.len)));
        try testing.expectEqual(n, @as(u32, @intCast(builder.name_sizes.items.len)));
        try testing.expectEqual(n, @as(u32, @intCast(builder.parents.items.len)));
        try testing.expectEqual(n, @as(u32, @intCast(builder.flags.items.len)));
        try testing.expectEqual(n, @as(u32, @intCast(builder.masks.items.len)));
        try testing.expectEqual(n, @as(u32, @intCast(builder.depths.items.len)));
    }

    var builder: Builder = .empty;
    defer builder.deinit(testing.allocator);
    const root_id = try builder.push(testing.allocator, "/home", no_parent, flag_dir, 0);
    const sub_id = try builder.push(testing.allocator, "docs", root_id, flag_dir, 1);
    const file_id = try builder.push(testing.allocator, "a.txt", sub_id, 0, 2);
    var path_buffer: paths.Buffer = undefined;
    try testing.expectEqualStrings("/home/docs/a.txt", builder.path(file_id, &path_buffer).?);
    try testing.expect(builder.path(99, &path_buffer) == null);
    var snapshot = try builder.toStore(testing.allocator);
    defer snapshot.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 3), builder.len());
    try testing.expectEqualStrings("/home/docs/a.txt", snapshot.path(file_id, &path_buffer).?);
}
