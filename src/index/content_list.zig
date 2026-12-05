//! What the content index covers: text under $HOME that `rg --files` lists
//! (it honours .gitignore, skips hidden files) and that is at most
//! `content.text_bytes_max` bytes, plus PDFs and Office documents (text extracted).
//! ripgrep resolves every .gitignore of a home directory in ~70 ms.

const std = @import("std");
const paths = @import("paths.zig");
const linux = std.os.linux;
const content = @import("content.zig");
const extract = @import("extract.zig");
const sys = @import("os");

/// Package caches and build output: other people's code, or generated.
/// Globs with a slash need `**/` to match below the search root.
const excludes = [_][]const u8{
    "!**/node_modules/**", "!**/.git/**",    "!**/go/pkg/**", "!**/zig-pkg/**",
    "!**/.zig-cache/**",   "!**/zig-out/**", "!**/target/**", "!**/*cache*/**",
    "!**/vendor/**",       "!**/dist/**",    "!**/build/**",  "!**/site-packages/**",
    "!*.min.js",           "!*.map",         "!*.lock",       "!*-lock.json",
    "!*.svg",
};

pub const ListError = std.process.RunError || std.mem.Allocator.Error || error{Failed};

/// A hung network or FUSE mount under the root must not hang the content
/// service forever: ripgrep gets this long, then the current index stays.
const list_timeout_ns = 60 * std.time.ns_per_s;
/// How often a running listing looks at `stop` and the deadline.
const list_poll_ms = 100;
/// The least free room in the buffer before each read of ripgrep's output.
const list_read_bytes_min = 64;
/// The most a listing may print: paths of a few million files.
const list_output_bytes_max = 256 << 20;
/// Documents above this (PDF, Office) are not extracted: a book-sized PDF
/// gives far more text than `content.extracted_bytes_max` keeps.
const document_bytes_max = 64 << 20;

pub const ListOptions = struct {
    /// Also documents whose text is extracted (PDF, Office), not only
    /// plain text files.
    documents: bool,
    /// Once it is set, the listing is given up (error.Canceled) within
    /// ~0.1 s. Shutting down waited for ripgrep, up to its minute.
    stop: ?*const std.atomic.Value(bool) = null,
    /// Mount points below the root whose file system can hang a call (NFS,
    /// sshfs, FUSE: `sys.slowMounts`): ripgrep is told to skip them and
    /// nothing below them is stat'ed. A dead server hung the listing until
    /// ripgrep's timeout, and every stat after it.
    not_under: []const []const u8 = &.{},
};

/// Whether `path` is one of `mounts` or below one.
pub fn underAny(path: []const u8, mounts: []const []const u8) bool {
    for (mounts) |mount| {
        if (sys.isAtOrBelow(path, mount)) return true;
    }
    return false;
}

/// `-g !/<mount>` for each of `mounts` below `root`, as ripgrep globs
/// (anchored at the root it lists, special characters escaped).
fn excludeMounts(
    arena: std.mem.Allocator,
    argv: *std.ArrayList([]const u8),
    root: []const u8,
    mounts: []const []const u8,
) std.mem.Allocator.Error!void {
    for (mounts) |mount| {
        if (mount.len <= root.len or !sys.isAtOrBelow(mount, root)) continue;
        const relative = std.mem.trimStart(u8, mount[root.len..], "/");
        var glob: std.ArrayList(u8) = .empty;
        try glob.appendSlice(arena, "!/");
        for (relative) |byte| {
            if (std.mem.findScalar(u8, "*?[]{}\\!", byte) != null) try glob.append(arena, '\\');
            try glob.append(arena, byte);
        }
        try argv.appendSlice(arena, &.{ "-g", glob.items });
    }
}

/// Documents to index, sorted by path (stable doc ids between builds).
/// Paths are owned by `arena`.
pub fn list(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    options: ListOptions,
) ListError![]content.DocIn {
    var argv: std.ArrayList([]const u8) = .empty;
    // --no-ignore-parent: ignore files above the root are not about it (and
    // a checkout's .gitignore patterns like `build/` would hit any dir
    // with that name below).
    // --null: paths end in NUL, the one byte a path cannot contain (a file
    // name with a newline was split into two bogus paths and never indexed).
    try argv.appendSlice(arena, &.{
        "rg",
        "--no-config",
        "--files",
        "--null",
        "--no-ignore-parent",
    });
    for (excludes) |glob| try argv.appendSlice(arena, &.{ "-g", glob });
    try excludeMounts(arena, &argv, root, options.not_under);
    // Run inside the root and list ".": rg matches globs against the path it
    // prints, so with the root as argument a root below any excluded name
    // (a home in /srv/build, the tests' .zig-cache/tmp) listed nothing.
    try argv.append(arena, ".");
    const listing = try runLister(gpa, io, argv.items, root, options.stop);
    defer gpa.free(listing);

    const separator = paths.separatorAfter(root);
    var docs: std.ArrayList(content.DocIn) = .empty;
    var lines = std.mem.tokenizeScalar(u8, listing, 0);
    var path_buffer: paths.Buffer = undefined;
    while (lines.next()) |line| {
        const path_relative = if (std.mem.startsWith(u8, line, "./")) line[2..] else line;
        const path_z = std.mem.printSentinel(
            &path_buffer,
            "{s}{s}{s}",
            .{ root, separator, path_relative },
            0,
        ) catch continue;
        const path: []const u8 = path_z;
        const kind: Kind = if (documentKind(path)) .document else .text;
        if (kind == .document and !options.documents) continue;
        if (kind == .text and binaryByName(path)) continue;
        if (underAny(path, options.not_under)) continue;
        const file_stat = stat(path_z, kind) orelse continue;
        try docs.append(arena, .{
            .path = try arena.dupe(u8, path),
            .mtime = file_stat.mtime,
            .size = file_stat.size,
            .source = switch (kind) {
                .document => .extracted,
                .text => .plain,
            },
            .ctime = file_stat.ctime,
        });
    }
    std.mem.sort(content.DocIn, docs.items, {}, struct {
        fn lt(_: void, a: content.DocIn, b: content.DocIn) bool {
            return std.mem.order(u8, a.path, b.path) == .lt;
        }
    }.lt);
    return docs.items;
}

const StderrClassifier = struct {
    saw_line: bool = false,
    all_benign_walk_errors: bool = true,

    fn consumeComplete(classifier: *StderrClassifier, reader: *std.Io.Reader) void {
        while (true) {
            const buffered = reader.buffered();
            const nl = std.mem.findScalar(u8, buffered, '\n') orelse break;
            classifier.classifyLine(buffered[0..nl]);
            reader.toss(nl + 1);
        }
    }

    fn finish(classifier: *StderrClassifier, reader: *std.Io.Reader) void {
        classifier.consumeComplete(reader);
        const tail = reader.buffered();
        if (tail.len > 0) {
            classifier.classifyLine(tail);
            reader.toss(tail.len);
        }
    }

    fn classifyLine(classifier: *StderrClassifier, raw: []const u8) void {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) return;
        classifier.saw_line = true;
        if (!isBenignWalkError(line)) classifier.all_benign_walk_errors = false;
    }

    fn ok(classifier: StderrClassifier) bool {
        return classifier.saw_line and classifier.all_benign_walk_errors;
    }
};

/// Whether a line ripgrep wrote to stderr is about something below the root
/// it lists ("."), not the root itself or its flags: a folder it cannot
/// read (any errno: EACCES, EIO on a failing disk, ESTALE...) or an ignore
/// file with a glob it cannot parse (`rg: ./p/.gitignore: line 2: error
/// parsing glob ...`). Either only leaves part of the tree out; the rest of
/// the listing is good.
fn isBenignWalkError(line: []const u8) bool {
    if (std.mem.eql(u8, line, "rg: .") or std.mem.startsWith(u8, line, "rg: .: ")) return false;
    const below_root = "rg: ./";
    if (std.mem.startsWith(u8, line, below_root) and line.len > below_root.len) return true;
    const benign = [_][]const u8{
        "(os error 13)",
        "(os error 1)",
        "(os error 2)",
        "(os error 20)",
        "(os error 40)",
    };
    for (benign) |needle| {
        if (std.mem.find(u8, line, needle) != null) return true;
    }
    return false;
}

/// What `argv` (ripgrep, run in `root`) prints, read in slices of 100 ms so
/// that `stop` and the deadline are looked at while it runs.
fn runLister(
    gpa: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    root: []const u8,
    stop: ?*const std.atomic.Value(bool),
) ListError![]u8 {
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = root },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);
    var streams: std.Io.File.MultiReader.Buffer(2) = undefined;
    var reader: std.Io.File.MultiReader = undefined;
    reader.init(gpa, io, streams.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer reader.deinit();
    var stderr_classifier: StderrClassifier = .{};
    const deadline_ns = sys.monotonicNs() + list_timeout_ns;
    const poll_timeout: std.Io.Timeout = .{
        .duration = .{ .raw = .fromMilliseconds(list_poll_ms), .clock = .awake },
    };
    while (true) {
        reader.fill(list_read_bytes_min, poll_timeout) catch |err| switch (err) {
            error.EndOfStream => break,
            error.Timeout => {},
            else => |other| return other,
        };
        stderr_classifier.consumeComplete(reader.reader(1));
        if (stop) |stop_flag| if (stop_flag.load(.acquire)) return error.Canceled;
        if (sys.monotonicNs() >= deadline_ns) return error.Timeout;
        if (reader.reader(0).buffered().len > list_output_bytes_max) return error.StreamTooLong;
        if (reader.reader(1).buffered().len > list_output_bytes_max) return error.StreamTooLong;
    }
    try reader.checkAnyError();
    stderr_classifier.finish(reader.reader(1));
    if (child.id) |pid| {
        if (!waitListerExit(pid, deadline_ns, stop)) {
            if (stop) |stop_flag| if (stop_flag.load(.acquire)) return error.Canceled;
            return error.Timeout;
        }
    }
    const term = try child.wait(io);
    // rg --files exits 0 when files are found and 1 when none match; exit 2
    // is accepted only when every stderr line is about something below the
    // root (an unreadable directory, an ignore file's bad glob), never a root
    // or flag error.
    switch (term) {
        .exited => |code| switch (code) {
            0, 1 => {},
            2 => if (!stderr_classifier.ok()) return error.Failed,
            else => return error.Failed,
        },
        else => return error.Failed,
    }
    return reader.toOwnedSlice(0);
}

fn waitListerExit(
    pid: linux.pid_t,
    deadline_ns: u64,
    stop: ?*const std.atomic.Value(bool),
) bool {
    return sys.waitExitCancelable(pid, deadline_ns, stop, list_poll_ms);
}

/// Times in nanoseconds. The ctime tells a file replaced by one with the
/// same mtime and size, and a `chmod`, which leave the mtime as it was.
pub const Stat = struct { mtime: i64, size: u64, ctime: i64 };

/// What a listed file is indexed as: its own bytes, or extracted text.
/// Their size bounds differ.
pub const Kind = enum { text, document };

/// A listed file's times and size, or null if it is not one to index (any
/// more): not a regular file (symlinks are not followed, avoiding slow mounts
/// and matching `scan.zig`/`Watcher.zig`), or a size out of bounds for its `kind`.
pub fn stat(path: [*:0]const u8, kind: Kind) ?Stat {
    var statx: linux.Statx = undefined;
    const result = linux.statx(
        linux.AT.FDCWD,
        path,
        linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT,
        .{ .TYPE = true, .SIZE = true, .MTIME = true, .CTIME = true },
        &statx,
    );
    if (linux.errno(result) != .SUCCESS) return null;
    if (statx.mode & linux.S.IFMT != linux.S.IFREG) return null;
    switch (kind) {
        // Shorter than a trigram: no query can find anything in it.
        .text => {
            if (statx.size > content.text_bytes_max) return null;
            if (statx.size < content.trigram_chars) return null;
        },
        .document => if (statx.size > document_bytes_max) return null,
    }
    return .{
        .mtime = nanoseconds(statx.mtime),
        .size = statx.size,
        .ctime = nanoseconds(statx.ctime),
    };
}

fn nanoseconds(time: linux.statx_timestamp) i64 {
    return std.math.add(
        i64,
        std.math.mul(i64, time.sec, std.time.ns_per_s) catch std.math.maxInt(i64),
        @as(i64, time.nsec),
    ) catch std.math.maxInt(i64);
}

pub fn documentKind(path: []const u8) bool {
    // The extractor's own test: a document it refuses (an Office lock file,
    // `~$x.docx`) was listed as extracted, never extracted, and checked
    // again on every refresh.
    return extract.kindOf(path) != null;
}

/// True if `path` under `root` passes content-index filtering and size/type
/// limits right now: what a listing would have, but for the ignore files
/// (.gitignore) it cannot know of without ripgrep.
pub fn eligible(root: []const u8, path: []const u8, not_under: []const []const u8) bool {
    if (underAny(path, not_under)) return false;
    const relative = if (sys.isAtOrBelow(path, root))
        std.mem.trimStart(u8, path[root.len..], "/")
    else
        path;
    var base_parts = std.mem.tokenizeScalar(u8, relative, '/');
    while (base_parts.next()) |part| {
        if (part.len > 0 and part[0] == '.') return false;
    }
    // A write to target/, build/ or node_modules/ made every check list
    // every file, to find it left out again.
    if (excluded(relative)) return false;
    const kind: Kind = if (documentKind(path)) .document else .text;
    if (kind == .text and binaryByName(path)) return false;
    var path_buffer: paths.Buffer = undefined;
    const path_z = std.mem.printSentinel(&path_buffer, "{s}", .{path}, 0) catch return false;
    return stat(path_z, kind) != null;
}

/// Whether the listing's `excludes` leave out `relative` (a path from the
/// root, as ripgrep matches them): a `!**/<dirs>/**` glob, folders in a
/// row among those above it; any other (no slash), its name or that of a
/// folder above it, which ripgrep does not go into.
pub fn excluded(relative: []const u8) bool {
    const name = std.Io.Dir.path.basename(relative);
    const folders = relative[0 .. relative.len - name.len];
    for (excludes) |glob| {
        const pattern = glob[1..];
        if (std.mem.startsWith(u8, pattern, "**/") and std.mem.endsWith(u8, pattern, "/**")) {
            if (foldersMatch(folders, pattern["**/".len .. pattern.len - "/**".len])) return true;
            continue;
        }
        var components = std.mem.tokenizeScalar(u8, relative, '/');
        while (components.next()) |component| {
            if (globMatch(pattern, component)) return true;
        }
    }
    return false;
}

/// Whether some folders in a row of `folders` ("a/b/c/", the folders above
/// a file) match the components of `pattern` ("go/pkg"), each a glob.
fn foldersMatch(folders: []const u8, pattern: []const u8) bool {
    var starts = std.mem.tokenizeScalar(u8, folders, '/');
    while (starts.peek() != null) : (_ = starts.next()) {
        var here = starts;
        var wanted = std.mem.tokenizeScalar(u8, pattern, '/');
        const matched = while (wanted.next()) |want| {
            const folder = here.next() orelse break false;
            if (!globMatch(want, folder)) break false;
        } else true;
        if (matched) return true;
    }
    return false;
}

/// `text` against a glob of literal bytes and `*` (any run of bytes).
fn globMatch(pattern: []const u8, text: []const u8) bool {
    var p: usize = 0;
    var t: usize = 0;
    // Where the last `*` was, and the text it is taken to cover up to.
    var star: ?usize = null;
    var star_text: usize = 0;
    while (t < text.len) {
        if (p < pattern.len and pattern[p] == '*') {
            star = p;
            star_text = t;
            p += 1;
        } else if (p < pattern.len and pattern[p] == text[t]) {
            p += 1;
            t += 1;
        } else if (star) |star_at| {
            p = star_at + 1;
            star_text += 1;
            t = star_text;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

/// Obviously binary by extension: skips opening them at all.
fn binaryByName(path: []const u8) bool {
    const extensions = [_][]const u8{
        ".png",
        ".jpg",
        ".jpeg",
        ".gif",
        ".webp",
        ".ico",
        ".mp4",
        ".mkv",
        ".mp3",
        ".ogg",
        ".wav",
        ".zip",
        ".gz",
        ".xz",
        ".zst",
        ".tar",
        ".so",
        ".o",
        ".a",
        ".wasm",
        ".ttf",
        ".otf",
        ".woff",
        ".woff2",
        ".blend",
        ".uasset",
        ".umap",
        ".exe",
        ".dll",
        ".class",
        ".jar",
        ".pyc",
        ".db",
        ".sqlite",
        ".bin",
        ".iso",
        ".avif",
        ".heic",
        ".psd",
        ".dds",
        ".ktx",
        ".glb",
        ".fbx",
        ".mov",
    };
    for (extensions) |extension| if (std.ascii.endsWithIgnoreCase(path, extension)) return true;
    return false;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const TestTree = sys.TestDir;

/// `list` of the whole tree, or SkipZigTest without ripgrep.
fn listTree(arena: std.mem.Allocator, tree: *const TestTree, documents: bool) ![]content.DocIn {
    return list(
        arena,
        testing.allocator,
        testing.io,
        tree.absolute,
        .{ .documents = documents },
    ) catch |err| switch (err) {
        error.FileNotFound => error.SkipZigTest,
        else => err,
    };
}

test "list: what is indexed and what is excluded" {
    var tree = try TestTree.init();
    defer tree.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = "some text\n";
    const keep = [_][]const u8{
        "notes.md",
        "src/main.zig",
        "src/deep/er/lib.rs",
        "about-cache.txt", // "cache" in a file name, not a dir: kept.
        "proj/kept.txt",
        "three.txt", // Written with exactly 3 bytes below.
        "exactly_max.log", // Exactly content.text_bytes_max bytes below.
    };
    for (keep) |name| try tree.write(name, text);
    try tree.write("three.txt", "abc");
    const docs = [_][]const u8{ "papers/a.pdf", "reports/b.docx" };
    for (docs) |name| try tree.write(name, "not really a document");

    const drop = [_][]const u8{
        "node_modules/pkg/index.js",
        "web/node_modules/pkg/index.js",
        "repo/.git/config.txt",
        // Nested: `!go/pkg/mod` (no `**/`) once excluded nothing and all of
        // ~/go got indexed.
        "home/me/go/pkg/mod/github.com/x/y.go",
        "go/pkg/mod/top.go",
        "a/zig-pkg/dep/build.zig",
        "a/.zig-cache/o/x.zig",
        "a/zig-out/bin/x.txt",
        "rust/target/debug/out.rs",
        "a/vendor/lib.go",
        "a/dist/app.js",
        "a/build/gen.c",
        "x/pip_cache_dir/pkg.py",
        "y/cache/data.txt",
        "web/app.min.js",
        "web/bundle.js.map",
        "Cargo.lock",
        "web/package-lock.json",
        "img/logo.svg",
        ".hidden.txt",
        ".config/app/settings.toml",
        "proj/ignored.txt", // in proj/.gitignore (proj is a repo)
        "proj/gen/out.txt", // `gen/` is in proj/.gitignore.
        "two.txt", // 2 bytes.
        "empty.txt",
        "img/photo.png",
        "big.log", // > text_bytes_max.
    };
    for (drop) |name| try tree.write(name, text);
    try tree.write("two.txt", "ab");
    try tree.write("empty.txt", "");
    // A .gitignore applies inside a git repo only (rg's default; outside a
    // repo it is ignored, which in a home directory is what users expect).
    try tree.mkdir("proj/.git");
    try tree.write("proj/.gitignore", "ignored.txt\ngen/\n");
    // Sizes without writing the bytes: sparse files.
    var path_buffer: paths.Buffer = undefined;
    const sparse = [_]struct { name: []const u8, size: i64 }{
        .{ .name = "big.log", .size = content.text_bytes_max + 1 },
        .{ .name = "exactly_max.log", .size = content.text_bytes_max },
    };
    for (sparse) |file| {
        const flags: linux.O = .{ .ACCMODE = .WRONLY, .CLOEXEC = true };
        const result = linux.open(try tree.path(&path_buffer, file.name), flags, 0);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(result));
        const fd: i32 = @intCast(result);
        defer sys.close(fd);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.ftruncate(fd, file.size)));
    }

    const got = try listTree(arena, &tree, true);

    var want: std.ArrayList([]const u8) = .empty;
    for (keep ++ docs) |name| try want.append(
        arena,
        try arena.print("{s}/{s}", .{ tree.absolute, name }),
    );
    std.mem.sort([]const u8, want.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    var got_paths: std.ArrayList([]const u8) = .empty;
    for (got) |doc| try got_paths.append(arena, doc.path);
    const joined_want = try std.mem.join(arena, "\n", want.items);
    const joined_got = try std.mem.join(arena, "\n", got_paths.items);
    try testing.expectEqualStrings(joined_want, joined_got);

    // `eligible` (a modified file not indexed: list again?) agrees, but for
    // the .gitignore, which only ripgrep reads.
    for (keep ++ docs) |name| {
        try testing.expect(eligible(tree.absolute, try tree.path(&path_buffer, name), &.{}));
    }
    for (drop) |name| {
        if (std.mem.startsWith(u8, name, "proj/")) continue;
        const is = eligible(tree.absolute, try tree.path(&path_buffer, name), &.{});
        if (is) std.debug.print("eligible but not listed: {s}\n", .{name});
        try testing.expect(!is);
    }

    const now = sys.nowSeconds();
    for (got) |doc| {
        try testing.expectEqual(documentKind(doc.path), doc.source == .extracted);
        const mtime_s = @divFloor(doc.mtime, std.time.ns_per_s);
        try testing.expect(mtime_s > now - 3600);
        try testing.expect(mtime_s <= now + 1);
        const info = sys.info(try std.mem.printSentinel(&path_buffer, "{s}", .{doc.path}, 0)).?;
        try testing.expectEqual(info.size, doc.size);
        try testing.expectEqual(info.mtime, mtime_s);
    }
    for (got) |doc| {
        if (!std.mem.endsWith(u8, doc.path, "/exactly_max.log")) continue;
        try testing.expectEqual(@as(u64, content.text_bytes_max), doc.size);
    }

    // Without documents: the same minus the PDF and the docx.
    const plain = try listTree(arena, &tree, false);
    try testing.expectEqual(got.len - docs.len, plain.len);
    for (plain) |doc| try testing.expect(doc.source == .plain);
}

test "excluded: the listing's globs, by folders and by name" {
    for ([_][]const u8{
        "node_modules/a.js",
        "w/node_modules/p/a.js",
        "me/go/pkg/mod/x.go",
        "a/pip_cache/x.txt",
        "a/b/target/c/d.rs",
        "x.min.js",
        "a/b.lock",
        "a/x.lock/c.txt",
    }) |path| try testing.expect(excluded(path));
    for ([_][]const u8{
        "notes.md",
        "about-cache.txt",
        "target.txt",
        "go/pkgs/x.go",
        "pkg/go/x.go",
        "a/min.js",
        "a/targets/b.rs",
        "build",
    }) |path| try testing.expect(!excluded(path));
    try testing.expect(globMatch("*cache*", "pip_cache_dir"));
    try testing.expect(globMatch("*-lock.json", "package-lock.json"));
    try testing.expect(!globMatch("*-lock.json", "package-lock.jsonx"));
    try testing.expect(globMatch("*", ""));
    try testing.expect(!globMatch("a*b", "acbd"));
}

test "list: a root below an excluded name still lists" {

    // Globs are matched against the path rg prints: with the root as rg's
    // argument, a root like this one (.zig-cache/tmp/...) or /srv/build/me
    // listed nothing.
    var tree = try TestTree.init();
    defer tree.deinit();
    try tree.write("build/target/node_modules/me/note.txt", "x");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const root_nested = try arena_state.allocator().print(
        "{s}/build/target/node_modules/me/",
        .{tree.absolute},
    );
    const got = list(
        arena_state.allocator(),
        testing.allocator,
        testing.io,
        root_nested,
        .{ .documents = true },
    ) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    try testing.expectEqual(@as(usize, 0), got.len); // 1 byte: too small.
    try tree.write("build/target/node_modules/me/note.txt", "hello");
    const again = try list(arena_state.allocator(), testing.allocator, testing.io, root_nested, .{
        .documents = true,
    });
    try testing.expectEqual(@as(usize, 1), again.len);
    // A trailing slash on the root does not double it.
    try testing.expect(std.mem.endsWith(u8, again[0].path, "/me/note.txt"));
    try testing.expect(std.mem.find(u8, again[0].path, "//") == null);
}

test "list: file names with newlines and invalid UTF-8 come back whole" {
    var tree = try TestTree.init();
    defer tree.deinit();
    try tree.write("line1\nline2.txt", "newline in the name");
    try tree.write("bad-\xff\xfe.txt", "not utf-8 in the name");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const got = list(
        arena_state.allocator(),
        testing.allocator,
        testing.io,
        tree.absolute,
        .{ .documents = true },
    ) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expect(std.mem.endsWith(u8, got[0].path, "/bad-\xff\xfe.txt"));
    try testing.expect(std.mem.endsWith(u8, got[1].path, "/line1\nline2.txt"));
}

test "listing gives up soon after stop is set" {
    var tree = try TestTree.init();
    defer tree.deinit();
    var stop: std.atomic.Value(bool) = .init(false);
    const setter = try std.Thread.spawn(.{}, struct {
        fn later(stop_flag: *std.atomic.Value(bool)) void {
            sys.sleepUs(100_000);
            stop_flag.store(true, .release);
        }
    }.later, .{&stop});
    defer setter.join();
    // A lister stuck on a hung mount: silent, alive.
    const start_ns = sys.monotonicNs();
    try testing.expectError(error.Canceled, runLister(
        testing.allocator,
        testing.io,
        &.{ "sh", "-c", "exec sleep 30" },
        tree.absolute,
        &stop,
    ));
    try testing.expect(sys.monotonicNs() - start_ns < 5 * std.time.ns_per_s);
    // A failing lister (exit 2) must not be mistaken for an empty tree.
    try testing.expectError(error.Failed, runLister(
        testing.allocator,
        testing.io,
        &.{ "sh", "-c", "exit 2" },
        tree.absolute,
        null,
    ));
}

test "documentKind" {
    try testing.expect(documentKind("/a/b.PDF"));
    try testing.expect(documentKind("x.docx"));
    try testing.expect(documentKind("x.odp"));
    try testing.expect(!documentKind("x.doc"));
    try testing.expect(!documentKind("pdf"));
}

test "slow mounts below the root become anchored, escaped ripgrep excludes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var argv: std.ArrayList([]const u8) = .empty;
    const mounts = [_][]const u8{ "/home/u/nas", "/home/u/we[i]rd", "/home/u", "/mnt/elsewhere" };
    try excludeMounts(arena, &argv, "/home/u", &mounts);
    // The root itself and mounts outside it give no exclude.
    try std.testing.expectEqual(@as(usize, 4), argv.items.len);
    try std.testing.expectEqualStrings("!/nas", argv.items[1]);
    try std.testing.expectEqualStrings("!/we\\[i\\]rd", argv.items[3]);
    try std.testing.expect(underAny("/home/u/nas/a.txt", &mounts));
    try std.testing.expect(!underAny("/home/u2/a.txt", mounts[0..2]));
}

test "stat does not follow symlinks" {
    var tree = try TestTree.init();
    defer tree.deinit();
    try tree.write("real.txt", "hello world");
    var path_buffer: paths.Buffer = undefined;
    var link_buffer: paths.Buffer = undefined;
    const real_path = try tree.path(&path_buffer, "real.txt");
    const link_path = try tree.path(&link_buffer, "link.txt");
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.symlink(real_path, link_path)));

    try testing.expect(stat(real_path, .text) != null);
    try testing.expect(stat(link_path, .text) == null);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const got = try listTree(arena_state.allocator(), &tree, true);
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqualStrings(real_path, got[0].path);
}

test "runLister rejects exit 2 on root or flag errors but list keeps readable files beside chmod 000" {
    var tree = try TestTree.init();
    defer tree.deinit();

    try testing.expectError(error.Failed, runLister(
        testing.allocator,
        testing.io,
        &.{ "sh", "-c", "printf 'rg: .: Permission denied (os error 13)\\n' >&2; exit 2" },
        tree.absolute,
        null,
    ));
    try testing.expectError(error.Failed, runLister(
        testing.allocator,
        testing.io,
        &.{ "sh", "-c", "printf 'rg: unrecognized flag\\n' >&2; exit 2" },
        tree.absolute,
        null,
    ));

    if (linux.geteuid() == 0) return error.SkipZigTest;
    try tree.write("ok/a.txt", "hello world\n");
    try tree.write("locked/hidden.txt", "secret text\n");
    var locked_buf: paths.Buffer = undefined;
    const locked = try tree.path(&locked_buf, "locked");
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.chmod(locked, 0o000)));
    defer _ = linux.chmod(locked, 0o700);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const got = try listTree(arena_state.allocator(), &tree, true);
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expect(std.mem.endsWith(u8, got[0].path, "/ok/a.txt"));
}

test "runLister keeps exit 2 for warnings about ignore files and other errors below the root" {
    var tree = try TestTree.init();
    defer tree.deinit();
    const listing = try runLister(
        testing.allocator,
        testing.io,
        &.{
            "sh", "-c",
            \\printf './ok/a.txt\0'
            \\printf "rg: ./locked: Permission denied (os error 13)\n" >&2
            \\printf "rg: ./proj/.gitignore: line 2: error parsing glob 'a{b': unclosed alternate group\n" >&2
            \\printf "rg: ./nas/x: Input/output error (os error 5)\n" >&2
            \\exit 2
        },
        tree.absolute,
        null,
    );
    defer testing.allocator.free(listing);
    try testing.expectEqualStrings("./ok/a.txt\x00", listing);

    if (linux.geteuid() == 0) return error.SkipZigTest;
    try tree.write("ok/a.txt", "hello world\n");
    try tree.write("proj/notes.txt", "some notes here\n");
    try tree.write("proj/.gitignore", "*.log\nbuild-{debug\n");
    try tree.mkdir("proj/.git");
    try tree.write("locked/hidden.txt", "secret text\n");
    var locked_buf: paths.Buffer = undefined;
    const locked = try tree.path(&locked_buf, "locked");
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.chmod(locked, 0o000)));
    defer _ = linux.chmod(locked, 0o700);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const got = try listTree(arena_state.allocator(), &tree, true);
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expect(std.mem.endsWith(u8, got[0].path, "/ok/a.txt"));
    try testing.expect(std.mem.endsWith(u8, got[1].path, "/proj/notes.txt"));
}

test "excluded covers site-packages and build/cache directories (MYP-777)" {
    try testing.expect(excluded("venv/lib/python3.12/site-packages/foo.py"));
    try testing.expect(excluded("proj/build/out.txt"));
    try testing.expect(excluded("proj/dist/app.js"));
    try testing.expect(excluded("proj/zig-out/bin/lumen"));
    try testing.expect(excluded("proj/vendor/lib.go"));
    try testing.expect(excluded("proj/mycache/tmp.txt"));
    try testing.expect(!excluded("proj/src/main.zig"));
}
