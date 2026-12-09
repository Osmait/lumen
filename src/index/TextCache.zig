//! The extracted text of PDFs and Office documents, cached on disk so that
//! extraction (a child process per file, `extract.zig`) happens once per
//! version of a document: `<directory>/<hash of path>-<mtime>-<size>.txt`. An
//! empty file stands for a document that cannot be extracted, so it is not
//! tried again until it changes.
//!
//! The content service is the only writer, on its own thread; building and
//! verification read the files from any thread.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;
const paths = @import("paths.zig");
const sys = @import("os");
const content = @import("content.zig");
const extract = @import("extract.zig");
const DocIn = content.DocIn;
const Index = content.Index;

const log = std.log.scoped(.content);

const TextCache = @This();

/// The folder the texts are in, owned.
directory: []u8,

/// Room for a name: 32 hex chars of SHA-256 (128 bits), an mtime and a size
/// (20 digits each at most), two dashes and `.txt`.
const name_bytes_max = 96;

comptime {
    assert(32 + 1 + 20 + 1 + 20 + ".txt".len <= name_bytes_max);
}

/// First 128 bits of SHA-256(path) as 32 lowercase hex digits.
pub fn pathHashHex(out: *[32]u8, file_path: []const u8) []const u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(file_path, &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0..16], .lower);
    out.* = hex;
    return out;
}

/// The cache in `<cache_dir>/text`, created if missing and made private
/// (it holds the text of the user's documents). If it cannot be created,
/// nothing is cached: each document is extracted again when it is needed.
pub fn init(gpa: std.mem.Allocator, cache_dir: []const u8) std.mem.Allocator.Error!TextCache {
    const directory = try gpa.print("{s}/text", .{cache_dir});
    sys.mkdirP(directory) catch |err| {
        log.warn("{s}: {t}, extracted text is not cached", .{ directory, err });
    };
    // Older versions made it 0755.
    sys.makePrivate(directory);
    writeCacheDirTag(directory);
    return .{ .directory = directory };
}

const cachedir_tag_name = "CACHEDIR.TAG";
const cachedir_tag = "Signature: 8a477f597d28d172789f06886806bc55\n# Created by Lumen text cache.\n";

/// Marks the text cache folder so tools that honor CACHEDIR.TAG can skip it.
fn writeCacheDirTag(directory: []const u8) void {
    var tag_buf: paths.Buffer = undefined;
    const tag_path = std.mem.printSentinel(&tag_buf, "{s}/{s}", .{ directory, cachedir_tag_name }, 0) catch return;
    if (sys.exists(tag_path)) return;
    sys.writeFileAtomic(tag_path, cachedir_tag) catch {};
}

/// Creates the folder again, private, if it is gone: a cleaner that empties
/// ~/.cache while the service runs left every text write failing with
/// ENOENT until a restart. Before writing texts.
pub fn ensureDirectory(cache: TextCache) void {
    var directory_buffer: paths.Buffer = undefined;
    const directory = std.mem.printSentinel(&directory_buffer, "{s}", .{cache.directory}, 0) catch
        return;
    if (sys.exists(directory)) return;
    sys.mkdirP(directory) catch |err| {
        log.warn("{s}: {t}, extracted text is not cached", .{ directory, err });
        return;
    };
    sys.makePrivate(directory);
}

pub fn deinit(cache: *TextCache, gpa: std.mem.Allocator) void {
    gpa.free(cache.directory);
    cache.* = undefined;
}

/// Where a document version's extracted text is cached. Keyed by size as
/// well as mtime (in nanoseconds; whole seconds before, see `legacyName`):
/// an edit within the same mtime tick reused the old text, and dropping
/// the old version's text then deleted it.
pub fn path(cache: TextCache, path_buffer: []u8, doc: DocIn) ?[:0]const u8 {
    var name_buffer: [name_bytes_max]u8 = undefined;
    const name = nameOf(&name_buffer, doc);
    return std.mem.printSentinel(path_buffer, "{s}/{s}", .{ cache.directory, name }, 0) catch null;
}

fn nameOf(name_buffer: *[name_bytes_max]u8, doc: DocIn) []const u8 {
    var hash_hex: [32]u8 = undefined;
    return std.mem.print(
        name_buffer,
        "{s}-{d}-{d}{s}.txt",
        .{ pathHashHex(&hash_hex, doc.path), doc.mtime, doc.size, suffixOf(doc) },
    ) catch unreachable;
}

/// Bump xlsx and docx cache key suffix (-v2) so stale entries re-extract
/// with inlineStr worksheet text and docx header/footer support; xlsx -v3:
/// shared strings stored after sheets past the cap were left out; xlsx
/// -v4: the text results of formulas (`t="str"` cells) were left out.
fn suffixOf(doc: DocIn) []const u8 {
    return switch (extract.kindOf(doc.path) orelse .pdf) {
        .xlsx => "-v4",
        .docx => "-v2",
        else => "",
    };
}

/// How many names older versions cached a text under (`legacyName`).
const legacy_names_count = 3;

/// The name `which` (below `legacy_names_count`) an older version cached
/// the text of `doc` under, null when that one is not to be reused: the
/// SHA-256 name with the mtime in whole seconds (before nanoseconds), then
/// Wyhash names with and without size. xlsx and docx texts from before
/// `-v2` miss inlineStr / headers & footers, and xlsx ones from before
/// `-v4` maybe their shared strings or formula results: never reused.
fn legacyName(name_buffer: *[name_bytes_max]u8, doc: DocIn, which: usize) ?[]const u8 {
    if (extract.kindOf(doc.path) == .xlsx) return null;
    const mtime_s = @divFloor(doc.mtime, std.time.ns_per_s);
    const suffix = suffixOf(doc);
    const legacy_hash = std.hash.Wyhash.hash(0, doc.path);
    var hash_hex: [32]u8 = undefined;
    return switch (which) {
        0 => std.mem.print(
            name_buffer,
            "{s}-{d}-{d}{s}.txt",
            .{ pathHashHex(&hash_hex, doc.path), mtime_s, doc.size, suffix },
        ) catch unreachable,
        1 => if (suffix.len > 0) null else std.mem.print(
            name_buffer,
            "{x:0>16}-{d}-{d}.txt",
            .{ legacy_hash, mtime_s, doc.size },
        ) catch unreachable,
        2 => if (suffix.len > 0) null else std.mem.print(
            name_buffer,
            "{x:0>16}-{d}.txt",
            .{ legacy_hash, mtime_s },
        ) catch unreachable,
        else => unreachable,
    };
}

/// Gives the text of `doc` its current name when an older version cached
/// it under another (`legacyName`): true when it is there now. Called
/// before extracting, so it needs no index: a version that changed the
/// names changed the index format as well, and the index it finds on start
/// is not readable, so `sweep` had nothing to rename by and every document
/// was extracted again.
pub fn adoptLegacy(cache: TextCache, doc: DocIn) bool {
    var current_buffer: paths.Buffer = undefined;
    const current = cache.path(&current_buffer, doc) orelse return false;
    for (0..legacy_names_count) |which| {
        var name_buffer: [name_bytes_max]u8 = undefined;
        const name = legacyName(&name_buffer, doc, which) orelse continue;
        var legacy_buffer: paths.Buffer = undefined;
        const legacy = std.mem.printSentinel(
            &legacy_buffer,
            "{s}/{s}",
            .{ cache.directory, name },
            0,
        ) catch continue;
        if (std.mem.eql(u8, legacy, current)) continue;
        // RENAME_NOREPLACE: never clobber a text already at its name; the
        // older one is dropped then.
        const result = linux.renameat2(
            linux.AT.FDCWD,
            legacy,
            linux.AT.FDCWD,
            current,
            .{ .NOREPLACE = true },
        );
        switch (linux.errno(result)) {
            .SUCCESS => return true,
            .EXIST => {
                _ = linux.unlink(legacy);
                return true;
            },
            .NOENT => {},
            else => |errno| log.warn("renaming {s}: {t}", .{ legacy, errno }),
        }
    }
    return false;
}

/// Gives `to` the text cached for `from`, the same file found under
/// another path (its folder renamed): true when `to` has a text now. A
/// hard link: the index in use still finds the text under `from`'s name
/// until the next one is published, and `dropStale` deletes that name
/// then. A text `to` has already is never replaced.
pub fn adoptMoved(cache: TextCache, from: DocIn, to: DocIn) bool {
    var from_buffer: paths.Buffer = undefined;
    const from_path = cache.path(&from_buffer, from) orelse return false;
    // Never adopt an empty failure marker across a move: let the new path be
    // extracted fresh (MYP-776).
    const from_info = sys.info(from_path) orelse return false;
    if (from_info.size == 0) return false;
    var to_buffer: paths.Buffer = undefined;
    const to_path = cache.path(&to_buffer, to) orelse return false;
    const link_result = linux.linkat(linux.AT.FDCWD, from_path, linux.AT.FDCWD, to_path, 0);
    switch (linux.errno(link_result)) {
        .SUCCESS, .EXIST => return true,
        // Never extracted, or deleted: extracted for `to`.
        .NOENT => return false,
        // No hard links on this file system: renamed, and missed by the
        // index in use until the next one is published.
        else => {},
    }
    const result = linux.renameat2(
        linux.AT.FDCWD,
        from_path,
        linux.AT.FDCWD,
        to_path,
        .{ .NOREPLACE = true },
    );
    switch (linux.errno(result)) {
        .SUCCESS, .EXIST => return true,
        // Never extracted, or deleted: extracted for `to`.
        .NOENT => return false,
        else => |errno| {
            log.warn("renaming {s}: {t}", .{ from_path, errno });
            return false;
        },
    }
}

/// Reads the cached text of `doc` into `text`, up to `content.extracted_bytes_max`
/// bytes: `.none` when there is none (not extracted yet, or nothing to
/// extract), `.unavailable` when it is there but could not be read (EMFILE,
/// EIO, EACCES): the document is tried again later, never indexed as one
/// with no text, which it stayed until it changed.
pub fn read(
    cache: TextCache,
    gpa: std.mem.Allocator,
    doc: DocIn,
    text: *std.ArrayList(u8),
) std.mem.Allocator.Error!content.ReadOutcome {
    var path_buffer: paths.Buffer = undefined;
    const text_path = cache.path(&path_buffer, doc) orelse return .none;
    text.clearRetainingCapacity();
    const fd = sys.openRegular(text_path) catch |err| switch (err) {
        // Not extracted, or gone since (extracted again: `textCached`).
        error.NotFound, error.NotRegular, error.NameTooLong => return .none,
        else => return .unavailable,
    };
    defer sys.close(fd);
    sys.readUpTo(gpa, fd, text, content.extracted_bytes_max) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Part of the text is not the document's text.
        error.ReadFailed => return .unavailable,
    };
    return if (text.items.len > 0) .text else .none;
}

/// In the folder once the empty texts cached before it were deleted
/// (`retryFailed`). A dot-name: no cached text has one, and `sweep` leaves
/// it alone.
const failures_retried_name = ".failures-retried-v1";

/// Deletes, once, the empty texts (documents that could not be extracted,
/// kept from being tried again until they changed) that older versions
/// cached: they came from failures fixed since, so they are extracted
/// again. unzip's warning exit (a zip with bytes before it), a docx whose
/// main part is not `word/document.xml`, a PDF timing out three times on a
/// loaded machine. Texts that were extracted stay, under their names.
pub fn retryFailed(cache: TextCache) void {
    var marker_buffer: paths.Buffer = undefined;
    const marker = std.mem.printSentinel(
        &marker_buffer,
        "{s}/{s}",
        .{ cache.directory, failures_retried_name },
        0,
    ) catch return;
    if (sys.exists(marker)) return;
    var directory_buffer: paths.Buffer = undefined;
    const directory = std.mem.printSentinel(&directory_buffer, "{s}", .{cache.directory}, 0) catch
        return;
    const fd = sys.openDir(directory) catch return;
    defer sys.close(fd);
    var iterator: sys.DirIter = .{ .fd = fd };
    while (iterator.next() catch return) |entry| {
        if (entry.kind == linux.DT.DIR) continue;
        if (!std.mem.endsWith(u8, entry.name, ".txt")) continue;
        var name_buffer: [256]u8 = undefined;
        const name = std.mem.printSentinel(&name_buffer, "{s}", .{entry.name}, 0) catch continue;
        var statx: linux.Statx = undefined;
        const stat_result = linux.statx(fd, name, linux.AT.SYMLINK_NOFOLLOW, .{ .SIZE = true }, &statx);
        if (linux.errno(stat_result) != .SUCCESS or statx.size != 0) continue;
        // Left behind, the marker is not written: tried again on the next start.
        switch (linux.errno(linux.unlinkat(fd, name, 0))) {
            .SUCCESS, .NOENT => {},
            else => |errno| {
                log.warn("deleting {s}/{s}: {t}", .{ directory, name, errno });
                return;
            },
        }
    }
    sys.writeFileAtomic(marker, "") catch |err| {
        log.warn("{s}: {t}", .{ marker, err });
    };
}

/// How many bytes the cached text of `doc` has (0: none yet).
pub fn size(cache: TextCache, doc: DocIn) u64 {
    var path_buffer: paths.Buffer = undefined;
    const text_path = cache.path(&path_buffer, doc) orelse return 0;
    const info = sys.info(text_path) orelse return 0;
    return info.size;
}

/// A document version: what a cached text is for (`path`), and what a
/// hash set or map of versions is keyed by.
pub const Version = struct {
    path: []const u8,
    mtime: i64,
    size: u64,

    pub fn of(doc: DocIn) Version {
        return .{ .path = doc.path, .mtime = doc.mtime, .size = doc.size };
    }

    pub const Context = struct {
        pub fn hash(_: Context, key: Version) u64 {
            var hasher: std.hash.Wyhash = .init(0);
            hasher.update(key.path);
            hasher.update(std.mem.asBytes(&key.mtime));
            hasher.update(std.mem.asBytes(&key.size));
            return hasher.final();
        }

        pub fn eql(_: Context, a: Version, b: Version) bool {
            return a.mtime == b.mtime and a.size == b.size and std.mem.eql(u8, a.path, b.path);
        }
    };

    pub const Set = std.HashMapUnmanaged(Version, void, Context, std.hash_map.default_max_load_percentage);
};

/// Deletes the cached text of document versions that are gone (edited or
/// deleted): it is keyed by mtime, so each edit otherwise left the old
/// text in the cache for good. Versions in `kept` share the same key (e.g.
/// a re-extracted document) and are never removed. `kept` is looked up as
/// a set (O(gone x kept) when it was a list); out of memory, nothing is
/// deleted: the next whole build's sweep does it.
pub fn dropStale(
    cache: TextCache,
    gpa: std.mem.Allocator,
    old: *const Index,
    gone: []const u32,
    kept: []const DocIn,
) void {
    var kept_set: Version.Set = .empty;
    defer kept_set.deinit(gpa);
    kept_set.ensureTotalCapacity(gpa, @intCast(kept.len)) catch return;
    for (kept) |doc| {
        if (doc.source == .extracted) kept_set.putAssumeCapacity(.of(doc), {});
    }
    var path_buffer: paths.Buffer = undefined;
    for (gone) |id| {
        if (old.sources[id] != @backingInt(content.Source.extracted)) continue;
        const stale = old.docIn(id);
        if (kept_set.contains(.of(stale))) continue;
        const text_path = cache.path(&path_buffer, stale) orelse continue;
        // Left behind, it is deleted by the next whole build's sweep.
        const result = linux.unlink(text_path);
        switch (linux.errno(result)) {
            .SUCCESS, .NOENT => {},
            else => |errno| log.warn("deleting {s}: {t}", .{ text_path, errno }),
        }
    }
}

pub const SweepOptions = struct {
    /// Whether texts no live document refers to are deleted, or only those
    /// under older names renamed. Only once files were listed and what was
    /// extracted put in `index`: on start, the texts extracted for a batch
    /// that a shutdown or a crash kept from being indexed were deleted, and
    /// every one of them extracted again (MYP-571).
    delete: bool,
};

/// Deletes the cached texts no live document of `index` refers to: what
/// `dropStale` cannot know of, versions extracted and never indexed (out
/// of memory, or deleted before they could be), half-written ones. A text
/// cached under a name an older version used (`legacyName`) is renamed
/// instead, not extracted again. Dotfiles and CACHEDIR.TAG are kept.
/// Nothing is touched when `index` is damaged: its file truncated under the
/// mapping reads as zeros, no document looks extracted, and every text was
/// deleted.
pub fn sweep(
    cache: TextCache,
    gpa: std.mem.Allocator,
    index: *const Index,
    options: SweepOptions,
) void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const keep = namesKept(arena_state.allocator(), index) catch return;
    // After reading the doc table: reading it is what finds the damage.
    if (index.damaged()) return;
    var directory_buffer: paths.Buffer = undefined;
    const directory = std.mem.printSentinel(&directory_buffer, "{s}", .{cache.directory}, 0) catch
        return;
    const fd = sys.openDir(directory) catch return;
    defer sys.close(fd);
    var iterator: sys.DirIter = .{ .fd = fd };
    while (iterator.next() catch return) |entry| {
        if (entry.kind == linux.DT.DIR) continue;
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        if (std.mem.eql(u8, entry.name, cachedir_tag_name)) continue;
        var name_buffer: [256]u8 = undefined;
        const name = std.mem.printSentinel(&name_buffer, "{s}", .{entry.name}, 0) catch continue;
        const name_wanted = keep.get(entry.name) orelse {
            if (!options.delete) continue;
            // Left behind, it is tried again by the next sweep.
            const result = linux.unlinkat(fd, name, 0);
            switch (linux.errno(result)) {
                .SUCCESS, .NOENT => {},
                else => |errno| log.warn("deleting {s}/{s}: {t}", .{ directory, name, errno }),
            }
            continue;
        };
        if (std.mem.eql(u8, name_wanted, entry.name)) continue;
        var wanted_buffer: [name_bytes_max]u8 = undefined;
        const target = std.mem.printSentinel(
            &wanted_buffer,
            "{s}",
            .{name_wanted},
            0,
        ) catch continue;
        // RENAME_NOREPLACE: never clobber a fresher cached entry already at
        // `target`. If one already exists, unlink the obsolete legacy file.
        const result = linux.renameat2(fd, name, fd, target, .{ .NOREPLACE = true });
        switch (linux.errno(result)) {
            .SUCCESS => {},
            .EXIST => _ = linux.unlinkat(fd, name, 0),
            else => |errno| log.warn("renaming {s}/{s}: {t}", .{ directory, name, errno }),
        }
    }
}

/// The names in the cache that live documents of `index` use, each mapped
/// to the name it should have: itself, or for the names older versions
/// used (`legacyName`), the current one.
fn namesKept(
    arena: std.mem.Allocator,
    index: *const Index,
) std.mem.Allocator.Error!std.StringHashMapUnmanaged([]const u8) {
    var keep: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (0..index.docs_count) |doc_index| {
        const id: u32 = @intCast(doc_index);
        if (!index.extractedLive(id)) continue;
        const doc = index.docIn(id);
        var name_buffer: [name_bytes_max]u8 = undefined;
        const name = try arena.dupe(u8, nameOf(&name_buffer, doc));
        try keep.put(arena, name, name);
        for (0..legacy_names_count) |which| {
            var legacy_buffer: [name_bytes_max]u8 = undefined;
            const legacy = legacyName(&legacy_buffer, doc, which) orelse continue;
            // Already kept as a current name (an mtime of 0 gives the
            // same name in seconds): it stays where it is.
            if (keep.contains(legacy)) continue;
            try keep.put(arena, try arena.dupe(u8, legacy), name);
        }
    }
    return keep;
}

test "xlsx and docx use versioned cache keys while other docs keep legacy rename compatibility" {
    const testing = std.testing;
    var buf: [name_bytes_max]u8 = undefined;
    const xlsx_name = nameOf(&buf, .{ .path = "/tmp/book.xlsx", .mtime = 10, .size = 20, .source = .extracted });
    try testing.expect(std.mem.endsWith(u8, xlsx_name, "-10-20-v4.txt"));
    var docx_buf: [name_bytes_max]u8 = undefined;
    const docx_name = nameOf(&docx_buf, .{ .path = "/tmp/doc.docx", .mtime = 10, .size = 20, .source = .extracted });
    try testing.expect(std.mem.endsWith(u8, docx_name, "-10-20-v2.txt"));
    var odt_buf: [name_bytes_max]u8 = undefined;
    const odt_name = nameOf(&odt_buf, .{ .path = "/tmp/doc.odt", .mtime = 10, .size = 20, .source = .extracted });
    try testing.expect(std.mem.endsWith(u8, odt_name, "-10-20.txt"));
}

test "texts cached under older names are renamed without an index, before extracting" {
    const testing = std.testing;
    var cache_dir = try sys.TestDir.init();
    defer cache_dir.deinit();
    var cache: TextCache = try .init(testing.allocator, cache_dir.absolute);
    defer cache.deinit(testing.allocator);
    const mtime_ns: i64 = 1_700_000_000_123_456_789;
    const pdf: DocIn = .{ .path = "/home/u/a.pdf", .mtime = mtime_ns, .size = 4242, .source = .extracted };
    const odt: DocIn = .{ .path = "/home/u/b.odt", .mtime = mtime_ns, .size = 7, .source = .extracted };
    const docx: DocIn = .{ .path = "/home/u/c.docx", .mtime = mtime_ns, .size = 9, .source = .extracted };
    const xlsx: DocIn = .{ .path = "/home/u/d.xlsx", .mtime = mtime_ns, .size = 5, .source = .extracted };
    var hash_hex: [32]u8 = undefined;
    var name_buffer: paths.Buffer = undefined;
    // SHA-256 with the mtime in seconds (before nanoseconds), -v2 kept.
    try cache_dir.write(try std.mem.print(&name_buffer, "text/{s}-1700000000-4242.txt", .{
        pathHashHex(&hash_hex, pdf.path),
    }), "pdf words");
    try cache_dir.write(try std.mem.print(&name_buffer, "text/{s}-1700000000-9-v2.txt", .{
        pathHashHex(&hash_hex, docx.path),
    }), "docx words");
    // Wyhash without size.
    try cache_dir.write(try std.mem.print(&name_buffer, "text/{x:0>16}-1700000000.txt", .{
        std.hash.Wyhash.hash(0, odt.path),
    }), "odt words");
    // An xlsx from before -v4: extracted again.
    try cache_dir.write(try std.mem.print(&name_buffer, "text/{s}-1700000000123456789-5-v3.txt", .{
        pathHashHex(&hash_hex, xlsx.path),
    }), "xlsx words");

    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    for ([_]DocIn{ pdf, docx, odt }, [_][]const u8{ "pdf words", "docx words", "odt words" }) |doc, want| {
        try testing.expect(cache.adoptLegacy(doc));
        try testing.expectEqual(.text, try cache.read(testing.allocator, doc, &text));
        try testing.expectEqualStrings(want, text.items);
        // Moved, not copied: nothing left under the older name.
        try testing.expect(!cache.adoptLegacy(doc));
    }
    try testing.expect(!cache.adoptLegacy(xlsx));
    try testing.expectEqual(@as(u64, 0), cache.size(xlsx));
}

test "TextCache sweep preserves CACHEDIR.TAG while deleting orphaned text" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var cache_dir = try sys.TestDir.init();
    defer cache_dir.deinit();
    var cache: TextCache = try .init(gpa, cache_dir.absolute);
    defer cache.deinit(gpa);

    const pool = try @import("Pool.zig").create(gpa, testing.io, 0);
    defer pool.destroy();
    const TestDocs = @import("content_testing.zig").TestDocs;
    var test_docs: TestDocs = .{ .texts = &.{} };
    var index = try content.build(gpa, pool, &.{}, .{
        .read = TestDocs.readText,
        .context = &test_docs,
    }, null);
    defer index.deinit(gpa);

    var tag_buffer: paths.Buffer = undefined;
    const tag_path = try cache_dir.path(&tag_buffer, "text/CACHEDIR.TAG");
    try testing.expect(sys.exists(tag_path));
    const orphan: DocIn = .{ .path = "/home/u/orphan.pdf", .mtime = 1, .size = 2, .source = .extracted };
    var orphan_buffer: paths.Buffer = undefined;
    const orphan_path = cache.path(&orphan_buffer, orphan).?;
    try sys.writeFile(orphan_path, "orphaned text");

    cache.sweep(gpa, &index, .{ .delete = true });

    try testing.expect(!sys.exists(orphan_path));
    try testing.expect(sys.exists(tag_path));
}

test "sweep renames a text named with the mtime in seconds instead of deleting it" {
    const testing = std.testing;
    var cache_dir = try sys.TestDir.init();
    defer cache_dir.deinit();
    var cache: TextCache = try .init(testing.allocator, cache_dir.absolute);
    defer cache.deinit(testing.allocator);
    const docs = [_]DocIn{.{
        .path = "/home/u/a.pdf",
        .mtime = 1_700_000_000_123_456_789,
        .size = 4242,
        .source = .extracted,
    }};
    const pool = try @import("Pool.zig").create(testing.allocator, testing.io, 0);
    defer pool.destroy();
    const NoText = struct {
        fn read(_: *anyopaque, _: DocIn, _: *std.ArrayList(u8), _: std.mem.Allocator) std.mem.Allocator.Error!content.ReadOutcome {
            return .none;
        }
    };
    var context: u8 = 0;
    var index = try content.build(testing.allocator, pool, &docs, .{
        .read = NoText.read,
        .context = &context,
    }, null);
    defer index.deinit(testing.allocator);
    var hash_hex: [32]u8 = undefined;
    var name_buffer: paths.Buffer = undefined;
    try cache_dir.write(try std.mem.print(&name_buffer, "text/{s}-1700000000-4242.txt", .{
        pathHashHex(&hash_hex, docs[0].path),
    }), "pdf words");
    // Renamed on start already, when nothing is deleted.
    cache.sweep(testing.allocator, &index, .{ .delete = false });
    try testing.expectEqual(@as(u64, "pdf words".len), cache.size(docs[0]));
    cache.sweep(testing.allocator, &index, .{ .delete = true });
    try testing.expectEqual(@as(u64, "pdf words".len), cache.size(docs[0]));
}

test "adoptMoved: the new path gets the text, the old name stays for the index in use" {
    const testing = std.testing;
    var cache_dir = try sys.TestDir.init();
    defer cache_dir.deinit();
    var cache: TextCache = try .init(testing.allocator, cache_dir.absolute);
    defer cache.deinit(testing.allocator);
    const from: DocIn = .{
        .path = "/home/u/a/doc.pdf",
        .mtime = 7,
        .size = 9,
        .source = .extracted,
    };
    var to = from;
    to.path = "/home/u/b/doc.pdf";
    try testing.expect(!cache.adoptMoved(from, to));
    var path_buffer: paths.Buffer = undefined;
    try sys.writeFile(cache.path(&path_buffer, from).?, "pdf words");
    try testing.expect(cache.adoptMoved(from, to));
    try testing.expectEqual(@as(u64, "pdf words".len), cache.size(from));
    try testing.expectEqual(@as(u64, "pdf words".len), cache.size(to));
    // A text it has already is kept.
    try sys.writeFileAtomic(cache.path(&path_buffer, to).?, "newer");
    try testing.expect(cache.adoptMoved(from, to));
    try testing.expectEqual(@as(u64, "newer".len), cache.size(to));
}

test "sweep deletes nothing while the index file is truncated under its mapping" {
    // MYP-694: `cp`/`rsync --inplace` over content.idx during a long
    // extraction. The doc table then read as zeros: no live extracted
    // document, and every cached text was deleted.
    const testing = std.testing;
    const gpa = testing.allocator;
    var cache_dir = try sys.TestDir.init();
    defer cache_dir.deinit();
    var cache: TextCache = try .init(gpa, cache_dir.absolute);
    defer cache.deinit(gpa);
    // Enough documents for the doc table to run past the first page.
    const docs_count = 2000;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs = try arena.alloc(DocIn, docs_count);
    for (docs, 0..) |*doc, i| doc.* = .{
        .path = try std.fmt.allocPrint(arena, "/home/u/doc{d:0>4}.pdf", .{i}),
        .mtime = 1_700_000_000_000_000_000 + @as(i64, @intCast(i)),
        .size = 100,
        .source = .extracted,
    };
    const pool = try @import("Pool.zig").create(gpa, testing.io, 0);
    defer pool.destroy();
    const NoText = struct {
        fn read(
            _: *anyopaque,
            _: DocIn,
            _: *std.ArrayList(u8),
            _: std.mem.Allocator,
        ) std.mem.Allocator.Error!content.ReadOutcome {
            return .none;
        }
    };
    var context: u8 = 0;
    const reader: content.TextReader = .{ .read = NoText.read, .context = &context };
    var built = try content.build(gpa, pool, docs, reader, null);
    defer built.deinit(gpa);
    var index_path_buffer: paths.Buffer = undefined;
    const index_path = try cache_dir.path(&index_path_buffer, "content.idx");
    try built.save(index_path);
    var mapped = try Index.open(index_path);
    defer mapped.deinit(gpa);
    try testing.expect(mapped.bytes.len > 4096);
    var path_buffer: paths.Buffer = undefined;
    for ([_]usize{ 0, docs_count - 1 }) |i| {
        try sys.writeFile(cache.path(&path_buffer, docs[i]).?, "pdf words");
    }

    try sys.writeFile(index_path, built.bytes[0..4096]);
    cache.sweep(gpa, &mapped, .{ .delete = true });
    try testing.expect(mapped.damaged());
    try testing.expectEqual(@as(u64, "pdf words".len), cache.size(docs[0]));
    try testing.expectEqual(@as(u64, "pdf words".len), cache.size(docs[docs_count - 1]));
}

test "read: a cached text that cannot be read is unavailable, not empty" {
    const testing = std.testing;
    var cache_dir = try sys.TestDir.init();
    defer cache_dir.deinit();
    var cache: TextCache = try .init(testing.allocator, cache_dir.absolute);
    defer cache.deinit(testing.allocator);
    const doc: DocIn = .{ .path = "/home/u/a.pdf", .mtime = 1, .size = 2, .source = .extracted };
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try testing.expectEqual(.none, try cache.read(testing.allocator, doc, &text));
    var path_buffer: paths.Buffer = undefined;
    const text_path = cache.path(&path_buffer, doc).?;
    try sys.writeFile(text_path, "");
    try testing.expectEqual(.none, try cache.read(testing.allocator, doc, &text));
    try sys.writeFile(text_path, "words");
    try testing.expectEqual(.text, try cache.read(testing.allocator, doc, &text));
    // Not readable (EACCES here; EMFILE, EIO): not "nothing to extract"
    // for good.
    if (linux.geteuid() == 0) return error.SkipZigTest;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.chmod(text_path, 0)));
    try testing.expectEqual(.unavailable, try cache.read(testing.allocator, doc, &text));
}

test "retryFailed: empty texts cached before are deleted once, others kept" {
    const testing = std.testing;

    var cache_dir = try sys.TestDir.init();
    defer cache_dir.deinit();
    var cache: TextCache = try .init(testing.allocator, cache_dir.absolute);
    defer cache.deinit(testing.allocator);
    const failed: DocIn = .{ .path = "/home/u/a.odt", .mtime = 1, .size = 2, .source = .extracted };
    const good: DocIn = .{ .path = "/home/u/b.pdf", .mtime = 1, .size = 2, .source = .extracted };
    var path_buffer: paths.Buffer = undefined;
    try sys.writeFile(cache.path(&path_buffer, failed).?, "");
    try sys.writeFile(cache.path(&path_buffer, good).?, "words");
    cache.retryFailed();
    try testing.expect(!sys.exists(cache.path(&path_buffer, failed).?));
    try testing.expectEqual(@as(u64, "words".len), cache.size(good));
    // Once: an empty text cached since stays.
    try sys.writeFile(cache.path(&path_buffer, failed).?, "");
    cache.retryFailed();
    try testing.expect(sys.exists(cache.path(&path_buffer, failed).?));
    // The marker is no text: a sweep leaves it alone.
    var no_docs: [0]DocIn = .{};
    const pool = try @import("Pool.zig").create(testing.allocator, testing.io, 0);
    defer pool.destroy();
    const NoText = struct {
        fn read(_: *anyopaque, _: DocIn, _: *std.ArrayList(u8), _: std.mem.Allocator) std.mem.Allocator.Error!content.ReadOutcome {
            return .none;
        }
    };
    var context: u8 = 0;
    var index = try content.build(testing.allocator, pool, &no_docs, .{
        .read = NoText.read,
        .context = &context,
    }, null);
    defer index.deinit(testing.allocator);
    cache.sweep(testing.allocator, &index, .{ .delete = true });
    try testing.expect(!sys.exists(cache.path(&path_buffer, failed).?));
    var marker_buffer: paths.Buffer = undefined;
    try testing.expect(sys.exists(try std.mem.printSentinel(
        &marker_buffer,
        "{s}/{s}",
        .{ cache.directory, failures_retried_name },
        0,
    )));
}

test "adoptMoved refuses to adopt a 0-byte cached failure marker (MYP-776)" {
    const testing = std.testing;
    var test_dir: sys.TestDir = try .init();
    defer test_dir.deinit();
    var cache = try init(testing.allocator, test_dir.absolute);
    defer cache.deinit(testing.allocator);

    const from: DocIn = .{ .path = "/a/doc.odt", .mtime = 10, .size = 200, .source = .extracted };
    const to: DocIn = .{ .path = "/b/doc.odt", .mtime = 10, .size = 200, .source = .extracted };
    var from_buf: paths.Buffer = undefined;
    var to_buf: paths.Buffer = undefined;
    try sys.writeFile(cache.path(&from_buf, from).?, "");
    try testing.expect(!cache.adoptMoved(from, to));
    try testing.expect(!sys.exists(cache.path(&to_buf, to).?));

    try sys.writeFile(cache.path(&from_buf, from).?, "extracted text");
    try testing.expect(cache.adoptMoved(from, to));
    try testing.expect(sys.exists(cache.path(&to_buf, to).?));
}
