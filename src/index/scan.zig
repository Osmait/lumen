//! Parallel scan of the directory tree.
//!
//!   1. Zero `stat()`: `getdents64` already says what is a directory (d_type).
//!   2. Level by level (BFS); each level read in parallel and merged in
//!      order, so ids are deterministic, parents come before children and the
//!      parent array ends up sorted (what `Store.children` relies on);
//!      each folder's entries are sorted by name (`Store.findChild`).
//!   3. Symlinks are not followed, not even a folder swapped for one between
//!      two levels (opened with O_NOFOLLOW); only a root may be a link.
//!   4. Caches are detected, not guessed: dirs with a suspicious name are
//!      skipped only if they hold a CACHEDIR.TAG.
//!
//! The Rust version measured raw getdents64 7% faster than std's read_dir and
//! dropped it for being `unsafe`; in Zig it is the natural API.

const std = @import("std");
const paths = @import("paths.zig");
const assert = std.debug.assert;
const store_mod = @import("store.zig");
const Store = store_mod.Store;
const Builder = store_mod.Builder;
const Pool = @import("Pool.zig");
const Watcher = @import("Watcher.zig");
const sys = @import("os");

pub const Config = struct {
    roots: []const []const u8,
    /// Directory names never opened. "a/b" means "b inside a dir ending in a".
    skip: []const []const u8 = &skip_default,
    /// Opened only if they do not contain CACHEDIR.TAG.
    cachedir_probe: []const []const u8 = &.{
        "target",
        "build",
        ".cache",
        "Cache",
        "cache",
        "dist",
    },
    depth_max: u16 = std.math.maxInt(u16),
    /// Whether a root may be a link to a folder ($HOME often is). Nothing
    /// below a root is ever followed; a folder that appeared after the scan
    /// is scanned as a root, and must not be followed either.
    follow_roots: bool = true,
    /// Stops after the level that passes this many entries (and says so in
    /// `Stats.truncated`): past it the caller rescans instead.
    entries_max: usize = std.math.maxInt(usize),
    /// Directories (absolute paths) indexed but never opened: mount points
    /// whose file system can hang a call (NFS, sshfs, FUSE: `sys.slowMounts`).
    /// A dead server blocked a pool worker in `readDir`, the rescan with it,
    /// and the daemon's exit after it.
    not_opened: []const []const u8 = &.{},
};

pub const skip_default = [_][]const u8{
    ".git",               "node_modules",   "__pycache__",     ".mypy_cache",
    ".pytest_cache",      ".ruff_cache",    ".gradle",         ".rustup",
    ".venv",              "site-packages",  ".cargo/registry", ".Trash",
    ".local/share/Trash", ".zig-cache",     "zig-cache",
    // Package caches: read-only copies of other people's code.
          "go/pkg/mod",
    ".npm/_cacache",      ".m2/repository", "zig-pkg",
};

pub const Stats = struct {
    files: u64 = 0,
    directories: u64 = 0,
    errors: u64 = 0,
    elapsed_ns: u64 = 0,
    /// Stopped at `Config.entries_max`: the store holds part of the tree.
    truncated: bool = false,
};

/// A folder to read: its entry, its path, and the root it is below (an
/// index into the scan's `Roots`).
const Frontier = struct { id: u32, path: [:0]u8, hidden: bool, root: u16 };

/// The roots of a scan, opened once: the folders below one are opened from
/// it, through no link (`sys.openDirBeneath`). -1: not opened, by path then.
const Roots = struct {
    const roots_max = 16;
    fds: [roots_max]i32 = @splat(-1),
    paths: [roots_max][]const u8 = undefined,

    fn open(config: *const Config) Roots {
        assert(config.roots.len <= roots_max);
        var roots: Roots = .{};
        for (config.roots, 0..) |root, i| {
            roots.paths[i] = root;
            var path_buffer: paths.Buffer = undefined;
            const path = std.mem.printSentinel(&path_buffer, "{s}", .{root}, 0) catch continue;
            const open_root = if (config.follow_roots) &sys.openDir else &sys.openDirNoFollow;
            roots.fds[i] = open_root(path) catch -1;
        }
        return roots;
    }

    fn close(roots: *const Roots) void {
        for (roots.fds) |fd| if (fd >= 0) sys.close(fd);
    }
};

/// One directory's entries: a shared name buffer instead of one allocation
/// per file.
const Batch = struct {
    names: std.ArrayList(u8) = .empty,
    ends: std.ArrayList(u32) = .empty,
    flags: std.ArrayList(u8) = .empty,
    errors: u64 = 0,
    access_denied: bool = false,
    /// Memory ran out while reading or sorting it: part of the folder is
    /// missing, so the whole scan fails (`scan` returns OutOfMemory) rather
    /// than index it as if that were all.
    out_of_memory: bool = false,
    /// Stopped at `Config.entries_max` entries: the scan is truncated.
    over_cap: bool = false,

    fn deinit(batch: *Batch, gpa: std.mem.Allocator) void {
        batch.names.deinit(gpa);
        batch.ends.deinit(gpa);
        batch.flags.deinit(gpa);
    }
};

const LevelContext = struct {
    gpa: std.mem.Allocator,
    config: *const Config,
    frontier: []const Frontier,
    batches: []Batch,
    /// The roots' level, with `Config.follow_roots`.
    follow: bool,
    roots: *const Roots,
};

/// One level of the walk: how deep its entries are, and whether the
/// folders among them are read next.
const Level = struct { depth: u16, descend: bool };

/// Adds what one level's folders hold to the index, and the folders among
/// it to `next` (when the walk descends from this level).
fn addLevel(
    gpa: std.mem.Allocator,
    builder: *Builder,
    frontier: []const Frontier,
    batches: []const Batch,
    level: Level,
    next: *std.ArrayList(Frontier),
    stats: *Stats,
) std.mem.Allocator.Error!void {
    for (frontier, batches) |parent, *batch| {
        stats.errors += batch.errors;
        var start: usize = 0;
        for (batch.ends.items, batch.flags.items) |end, flags_read| {
            const name = batch.names.items[start..end];
            start = end;
            // Hidden is inherited: everything under a dot-dir is noise
            // even if its own name has no dot.
            const flags = if (parent.hidden) flags_read | store_mod.flag_hidden else flags_read;
            const id = try builder.push(gpa, name, parent.id, flags, level.depth);
            if (flags & store_mod.flag_dir == 0) {
                stats.files += 1;
                continue;
            }
            stats.directories += 1;
            if (!level.descend) continue;
            const separator = paths.separatorAfter(parent.path);
            const child = try gpa.printSentinel("{s}{s}{s}", .{ parent.path, separator, name }, 0);
            errdefer gpa.free(child);
            try next.append(gpa, .{
                .id = id,
                .path = child,
                .hidden = flags & store_mod.flag_hidden != 0,
                .root = parent.root,
            });
        }
    }
}

/// Scans `config.roots`. With a watcher, each directory is watched *before*
/// it is read: a change is then either in the read or arrives as an event,
/// never lost in between (scanning first and arming later leaves a blind
/// window as long as the arming).
pub fn scan(
    gpa: std.mem.Allocator,
    pool: *Pool,
    config: *const Config,
    watcher: ?*Watcher,
    stats: ?*Stats,
) std.mem.Allocator.Error!Store {
    return scanImpl(gpa, pool, config, watcher, stats, null);
}

/// Like `scan`, also appending copies of directories skipped due to `EACCES`
/// (either during `readDir` or `inotify_add_watch`) to `unreadable`.
pub fn scanCollectingUnreadable(
    gpa: std.mem.Allocator,
    pool: *Pool,
    config: *const Config,
    watcher: ?*Watcher,
    stats: ?*Stats,
    unreadable: *std.ArrayList([]u8),
) std.mem.Allocator.Error!Store {
    return scanImpl(gpa, pool, config, watcher, stats, unreadable);
}

/// The folders `scanImpl` found unreadable, and the same paths as a set:
/// deduplicated by a linear search, thousands of them (rootless podman's
/// storage) cost tens of millions of comparisons per rescan.
const Unreadable = struct {
    list: ?*std.ArrayList([]u8),
    /// Keys are `list`'s own strings.
    seen: std.StringHashMapUnmanaged(void) = .empty,

    fn init(gpa: std.mem.Allocator, list: ?*std.ArrayList([]u8)) std.mem.Allocator.Error!Unreadable {
        var unreadable: Unreadable = .{ .list = list };
        const items: []const []u8 = if (list) |some| some.items else &.{};
        try unreadable.seen.ensureTotalCapacity(gpa, @intCast(items.len));
        for (items) |path| unreadable.seen.putAssumeCapacity(path, {});
        return unreadable;
    }

    fn deinit(unreadable: *Unreadable, gpa: std.mem.Allocator) void {
        unreadable.seen.deinit(gpa);
    }

    fn record(unreadable: *Unreadable, gpa: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error!void {
        const list = unreadable.list orelse return;
        if (unreadable.seen.contains(path)) return;
        try unreadable.seen.ensureUnusedCapacity(gpa, 1);
        try list.ensureUnusedCapacity(gpa, 1);
        const copy = try gpa.dupe(u8, path);
        list.appendAssumeCapacity(copy);
        unreadable.seen.putAssumeCapacity(copy, {});
    }
};

fn scanImpl(
    gpa: std.mem.Allocator,
    pool: *Pool,
    config: *const Config,
    watcher: ?*Watcher,
    stats: ?*Stats,
    unreadable: ?*std.ArrayList([]u8),
) std.mem.Allocator.Error!Store {
    const start_ns = sys.monotonicNs();
    var totals: Stats = .{};
    var builder: Builder = .empty;
    errdefer builder.deinit(gpa);

    var unreadable_set: Unreadable = try .init(gpa, unreadable);
    defer unreadable_set.deinit(gpa);
    var frontier: std.ArrayList(Frontier) = .empty;
    defer freeFrontier(gpa, &frontier);
    try addRoots(gpa, &builder, config.roots, &frontier, &totals);
    const roots: Roots = .open(config);
    defer roots.close();

    var depth: u16 = 1;
    while (frontier.items.len > 0 and depth <= config.depth_max) : (depth +|= 1) {
        const follow = depth == 1 and config.follow_roots;
        if (watcher) |inotify| {
            const placement: Watcher.Placement = if (follow) .root else .below_root;
            for (frontier.items) |folder| {
                const watched = try inotify.watchTrackingAccess(
                    gpa,
                    folder.path,
                    folder.id,
                    placement,
                );
                if (!watched) try unreadable_set.record(gpa, folder.path);
            }
        }
        const batches = try readLevel(gpa, pool, config, frontier.items, follow, &roots);
        defer freeBatches(gpa, batches);
        for (frontier.items, batches) |folder, batch| {
            // A folder read in part must not pass for the whole of it.
            if (batch.out_of_memory) return error.OutOfMemory;
            if (batch.access_denied) try unreadable_set.record(gpa, folder.path);
            if (batch.over_cap) totals.truncated = true;
        }

        var next: std.ArrayList(Frontier) = .empty;
        errdefer freeFrontier(gpa, &next);
        const level: Level = .{ .depth = depth, .descend = depth < config.depth_max };
        try addLevel(gpa, &builder, frontier.items, batches, level, &next, &totals);
        freeFrontier(gpa, &frontier);
        frontier = next;
        if (totals.truncated or builder.len() > config.entries_max) {
            totals.truncated = true;
            break;
        }
    }

    totals.elapsed_ns = sys.monotonicNs() - start_ns;
    if (stats) |stats_out| stats_out.* = totals;
    return builder.finish(gpa);
}

/// Level 0: the roots, whose "name" is their absolute path. Each becomes a
/// folder of `frontier`.
fn addRoots(
    gpa: std.mem.Allocator,
    builder: *Builder,
    roots: []const []const u8,
    frontier: *std.ArrayList(Frontier),
    totals: *Stats,
) std.mem.Allocator.Error!void {
    for (roots, 0..) |root, root_index| {
        const id = try builder.push(gpa, root, store_mod.no_parent, store_mod.flag_dir, 0);
        totals.directories += 1;
        // Copied first: copied inside the append's argument, it leaked when
        // the append ran out of memory.
        const path = try gpa.dupeSentinel(u8, root, 0);
        errdefer gpa.free(path);
        try frontier.append(gpa, .{
            .id = id,
            .path = path,
            .hidden = false,
            .root = @intCast(root_index),
        });
    }
}

/// Frees the paths of `frontier`'s folders and the list itself.
fn freeFrontier(gpa: std.mem.Allocator, frontier: *std.ArrayList(Frontier)) void {
    for (frontier.items) |folder| gpa.free(folder.path);
    frontier.deinit(gpa);
}

/// Reads every folder of `frontier` on the pool, into one batch each, in
/// the frontier's order. The caller owns the batches: `freeBatches`.
fn readLevel(
    gpa: std.mem.Allocator,
    pool: *Pool,
    config: *const Config,
    frontier: []const Frontier,
    follow: bool,
    roots: *const Roots,
) std.mem.Allocator.Error![]Batch {
    const batches = try gpa.alloc(Batch, frontier.len);
    for (batches) |*batch| batch.* = .{};
    var context: LevelContext = .{
        .gpa = gpa,
        .config = config,
        .frontier = frontier,
        .batches = batches,
        .follow = follow,
        .roots = roots,
    };
    pool.run(frontier.len, &context, readLevelCallback);
    return batches;
}

fn freeBatches(gpa: std.mem.Allocator, batches: []Batch) void {
    for (batches) |*batch| batch.deinit(gpa);
    gpa.free(batches);
}

/// One folder of `readLevel`, on a pool thread.
fn readLevelCallback(context: *LevelContext, i: usize) void {
    const batch = &context.batches[i];
    const follow = context.follow;
    const folder = context.frontier[i];
    const fd = openFolder(context.roots, folder, follow) catch |err| {
        batch.errors += 1;
        if (err == error.Access) batch.access_denied = true;
        return;
    };
    defer sys.close(fd);
    readDir(context.gpa, fd, folder.path, context.config, batch) catch |err| {
        batch.errors += 1;
        if (err == error.Access) batch.access_denied = true;
        if (err == error.OutOfMemory) {
            batch.out_of_memory = true;
            return;
        }
    };
    if (batch.out_of_memory) return;
    sortBatch(context.gpa, batch) catch {
        // Unsorted, `Store.findChild` would miss names: nothing at all.
        batch.deinit(context.gpa);
        batch.* = .{ .errors = batch.errors + 1, .out_of_memory = true };
    };
}

/// Orders one folder's entries by name, so that `Store.findChild` (once
/// per inotify event, under the lock) is a binary search instead of a walk
/// over every sibling (100k names per event in a folder of 100k files).
fn sortBatch(gpa: std.mem.Allocator, batch: *Batch) std.mem.Allocator.Error!void {
    const names_count = batch.ends.items.len;
    if (names_count < 2) return;
    const Order = struct {
        batch: *const Batch,
        fn name(order: @This(), i: u32) []const u8 {
            const start = if (i == 0) 0 else order.batch.ends.items[i - 1];
            return order.batch.names.items[start..order.batch.ends.items[i]];
        }
        fn lessThan(order: @This(), a: u32, b: u32) bool {
            return switch (std.mem.order(u8, order.name(a), order.name(b))) {
                .lt => true,
                .gt => false,
                .eq => a < b,
            };
        }
    };
    const order: Order = .{ .batch = batch };
    var strictly_increasing = true;
    for (1..names_count) |i| {
        const prev = order.name(@intCast(i - 1));
        const curr = order.name(@intCast(i));
        if (std.mem.order(u8, prev, curr) != .lt) {
            strictly_increasing = false;
            break;
        }
    }
    if (strictly_increasing) return;
    const permutation = try gpa.alloc(u32, names_count);
    defer gpa.free(permutation);
    for (permutation, 0..) |*position, i| position.* = @intCast(i);
    std.mem.sort(u32, permutation, order, Order.lessThan);
    var sorted: Batch = .{
        .errors = batch.errors,
        .access_denied = batch.access_denied,
        .out_of_memory = batch.out_of_memory,
        .over_cap = batch.over_cap,
    };
    errdefer sorted.deinit(gpa);
    try sorted.names.ensureTotalCapacity(gpa, batch.names.items.len);
    try sorted.ends.ensureTotalCapacity(gpa, names_count);
    try sorted.flags.ensureTotalCapacity(gpa, names_count);
    var prev_name: ?[]const u8 = null;
    for (permutation) |i| {
        const entry_name = order.name(i);
        if (prev_name) |prev| {
            if (std.mem.eql(u8, prev, entry_name)) continue;
        }
        prev_name = entry_name;
        sorted.names.appendSliceAssumeCapacity(entry_name);
        sorted.ends.appendAssumeCapacity(@intCast(sorted.names.items.len));
        sorted.flags.appendAssumeCapacity(batch.flags.items[i]);
    }
    batch.deinit(gpa);
    batch.* = sorted;
}

/// Opens `folder` for reading: a root by its path (followed when
/// `follow`), any other folder from its root through no symbolic link
/// (`sys.openDirBeneath`), or by its path refusing a link as the last
/// component when its root could not be opened.
fn openFolder(roots: *const Roots, folder: Frontier, follow: bool) sys.Error!i32 {
    const root_fd = roots.fds[folder.root];
    const root_path = roots.paths[folder.root];
    const is_root = folder.path.len <= root_path.len;
    if (is_root) return if (follow) sys.openDir(folder.path) else sys.openDirNoFollow(folder.path);
    if (root_fd < 0) return sys.openDirNoFollow(folder.path);
    assert(std.mem.startsWith(u8, folder.path, root_path));
    const relative = std.mem.trimStart(u8, folder.path[root_path.len..], "/");
    // A suffix of a terminated path is terminated.
    const relative_z: [*:0]const u8 = @ptrCast(relative.ptr);
    return sys.openDirBeneath(root_fd, relative_z, folder.path);
}

fn readDir(
    gpa: std.mem.Allocator,
    fd: i32,
    path: [:0]const u8,
    config: *const Config,
    batch: *Batch,
) !void {
    var entries: sys.DirIter = .{ .fd = fd };
    while (try entries.next()) |entry| {
        // One folder of millions was read whole before the scan's cap was
        // looked at, after the level.
        if (batch.ends.items.len >= config.entries_max) {
            batch.over_cap = true;
            return;
        }
        var kind = entry.kind;
        if (kind == sys.Kind.unknown) {
            var name_buffer: [std.os.linux.NAME_MAX + 1]u8 = undefined;
            const name_z = std.mem.printSentinel(&name_buffer, "{s}", .{entry.name}, 0) catch continue;
            kind = sys.kindAt(fd, name_z);
        }
        var flags: u8 = 0;
        // Dot-dirs and caches are noise: searchable, ranked low, and the
        // flag is inherited by everything below ("~/orca/skein-zig-pkg-cache"
        // READMEs outranked the user's own).
        if (hiddenByName(entry.name, kind == sys.Kind.directory)) flags |= store_mod.flag_hidden;
        if (kind == sys.Kind.symlink) flags |= store_mod.flag_symlink;
        // A skipped directory is still indexed (searchable), just not opened.
        const descend = kind == sys.Kind.directory and shouldDescendAt(fd, path, entry.name, config);
        if (descend) flags |= store_mod.flag_dir;
        // A link to a folder is not looked through: the stat could hang.
        if (kind == sys.Kind.directory) flags |= store_mod.flag_folder;
        // All three or none: `ends` and `flags` are read in step.
        try batch.names.ensureUnusedCapacity(gpa, entry.name.len);
        try batch.ends.ensureUnusedCapacity(gpa, 1);
        try batch.flags.ensureUnusedCapacity(gpa, 1);
        batch.names.appendSliceAssumeCapacity(entry.name);
        batch.ends.appendAssumeCapacity(@intCast(batch.names.items.len));
        batch.flags.appendAssumeCapacity(flags);
    }
}

/// A name with this in it, in any case, is hidden: "cache", "Cache",
/// "ShaderCache", "__pycache__".
const hidden_word = "cache";

/// Whether `name` hides itself and what is below it: a dot-name, or a
/// folder (`is_folder`) that says "cache". The scan sets `flag_hidden` by
/// it, and so does `Live` for what appears after the scan. A file that says
/// "cache" is the user's own (`cache.rs`, `LRUCache.java`): ranked below any
/// fuzzy match when the word counted for files too.
pub fn hiddenByName(name: []const u8, is_folder: bool) bool {
    assert(name.len > 0);
    if (name[0] == '.') return true;
    return is_folder and std.ascii.findIgnoreCase(name, hidden_word) != null;
}

/// Whether `path` ends in the whole components `tail`: "/x/a" ends in "a",
/// "/x/ba" does not.
fn endsWithComponents(path: []const u8, tail: []const u8) bool {
    if (!std.mem.endsWith(u8, path, tail)) return false;
    if (path.len == tail.len) return true;
    return path[path.len - tail.len - 1] == '/';
}

/// Whether directory `name` in `parent` is opened, or only indexed: the
/// `skip` rules, and caches marked by a CACHEDIR.TAG. The scan decides by
/// it, and so does `Live` for a directory created after the scan.
pub fn shouldDescend(parent: []const u8, name: []const u8, config: *const Config) bool {
    return shouldDescendAt(null, parent, name, config);
}

fn shouldDescendAt(
    parent_fd: ?i32,
    parent: []const u8,
    name: []const u8,
    config: *const Config,
) bool {
    if (config.not_opened.len > 0) {
        var full_path_buffer: paths.Buffer = undefined;
        const full_path = std.mem.print(&full_path_buffer, "{s}{s}{s}", .{
            parent,
            paths.separatorAfter(parent),
            name,
        }) catch return false;
        for (config.not_opened) |mount| {
            if (std.mem.eql(u8, std.mem.trimEnd(u8, mount, "/"), full_path)) return false;
        }
    }
    for (config.skip) |rule| {
        if (std.mem.findScalarLast(u8, rule, '/')) |slash| {
            // "a/b": a directory `b` inside one whose path ends in `a`.
            const rule_name = rule[slash + 1 ..];
            const rule_parent = rule[0..slash];
            if (!std.mem.eql(u8, rule_name, name)) continue;
            if (endsWithComponents(parent, rule_parent)) return false;
        } else {
            if (std.mem.eql(u8, rule, name)) return false;
        }
    }
    for (config.cachedir_probe) |probe| {
        if (!std.mem.eql(u8, probe, name)) continue;
        // One fd-relative NOFOLLOW stat inside the opened directory, so
        // symlinks cannot escape to a slow mount.
        const child_fd: i32 = if (parent_fd) |pfd| blk: {
            const linux = std.os.linux;
            var name_buf: [linux.NAME_MAX + 1]u8 = undefined;
            const name_z = std.mem.printSentinel(&name_buf, "{s}", .{name}, 0) catch return true;
            const res = linux.openat(pfd, name_z, .{
                .ACCMODE = .RDONLY,
                .DIRECTORY = true,
                .NOFOLLOW = true,
                .CLOEXEC = true,
                .NONBLOCK = true,
            }, 0);
            if (linux.errno(res) != .SUCCESS) return true;
            break :blk @intCast(res);
        } else blk: {
            var dir_buf: paths.Buffer = undefined;
            const dir_z = std.mem.printSentinel(
                &dir_buf,
                "{s}{s}{s}",
                .{ parent, paths.separatorAfter(parent), name },
                0,
            ) catch return true;
            break :blk sys.openDirNoFollow(dir_z) catch return true;
        };
        defer sys.close(child_fd);
        if (sys.existsAtNoFollow(child_fd, "CACHEDIR.TAG")) return false;
    }
    return true;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const ScanTree = struct {
    temporary: testing.TmpDir,
    /// The temp dir's absolute path is `root_path[0..root_length]` (a
    /// length, not a slice: the struct is returned by value).
    root_path: paths.Buffer = undefined,
    root_length: usize = 0,

    fn init() !ScanTree {
        var tree: ScanTree = .{ .temporary = testing.tmpDir(.{}) };
        tree.root_length = (try sys.tmpDirAbs(&tree.temporary, &tree.root_path)).len;
        return tree;
    }

    fn path(tree: *const ScanTree, path_buffer: []u8, relative: []const u8) [:0]const u8 {
        const directory = tree.root_path[0..tree.root_length];
        const parts = .{ directory, relative };
        return std.mem.printSentinel(path_buffer, "{s}/{s}", parts, 0) catch unreachable;
    }

    fn file(tree: *const ScanTree, relative: []const u8) void {
        var path_buffer: paths.Buffer = undefined;
        const file_path = tree.path(&path_buffer, relative);
        const parent_length = std.mem.findScalarLast(u8, file_path, '/') orelse 0;
        sys.mkdirP(file_path[0..parent_length]) catch unreachable;
        sys.writeFile(file_path, "x") catch unreachable;
    }

    fn scanOf(
        tree: *const ScanTree,
        root: []const u8,
        config_template: Config,
        stats: ?*Stats,
    ) !Store {
        const pool = try Pool.create(testing.allocator, testing.io, 2);
        defer pool.destroy();
        var path_buffer: paths.Buffer = undefined;
        const roots = [_][]const u8{tree.path(&path_buffer, root)};
        var config = config_template;
        config.roots = &roots;
        return scan(testing.allocator, pool, &config, null, stats);
    }

    /// Entries named `name` anywhere in `store`.
    fn named(store: *const Store, name: []const u8) usize {
        var count: usize = 0;
        for (0..store.len()) |i| {
            count += @intFromBool(std.mem.eql(u8, store.name(@intCast(i)), name));
        }
        return count;
    }
};

test "scan: \"cache\" hides folders and what is below them, not files" {
    var tree = try ScanTree.init();
    defer tree.temporary.cleanup();
    tree.file("r/src/cache.rs");
    tree.file("r/src/LRUCache.java");
    tree.file("r/src/calc_helper.rs");
    tree.file("r/notes/coach_schedule.md");
    tree.file("r/ShaderCache/blob.rs");
    tree.file("r/.dotdir/plain.rs");
    tree.file("r/.cache.rs");
    // Not opened when it has a CACHEDIR.TAG; this one has none.
    tree.file("r/pkg/cache/inside.rs");
    var store = try tree.scanOf("r", .{ .roots = &.{}, .cachedir_probe = &.{} }, null);
    defer store.deinit(testing.allocator);
    const hidden_names = [_][]const u8{ "ShaderCache", "blob.rs", ".dotdir", "plain.rs", ".cache.rs", "cache", "inside.rs" };
    const shown_names = [_][]const u8{ "cache.rs", "LRUCache.java", "calc_helper.rs", "coach_schedule.md", "src", "pkg" };
    var seen: usize = 0;
    for (0..store.len()) |i| {
        const id: u32 = @intCast(i);
        const hidden = store.flags()[id] & store_mod.flag_hidden != 0;
        for (hidden_names) |name| if (std.mem.eql(u8, store.name(id), name)) {
            try testing.expect(hidden);
            seen += 1;
        };
        for (shown_names) |name| if (std.mem.eql(u8, store.name(id), name)) {
            try testing.expect(!hidden);
            seen += 1;
        };
    }
    try testing.expectEqual(hidden_names.len + shown_names.len, seen);
    try testing.expect(hiddenByName(".x", false));
    try testing.expect(hiddenByName("__pycache__", true));
    try testing.expect(!hiddenByName("cache.rs", false));

    // The file named as the query comes first.
    const pool = try Pool.create(testing.allocator, testing.io, 1);
    defer pool.destroy();
    var engine: @import("search.zig").Engine = .empty;
    defer engine.deinit(testing.allocator);
    var hits: std.ArrayList(@import("search.zig").Hit) = .empty;
    defer hits.deinit(testing.allocator);
    try engine.search(testing.allocator, pool, &store, "cache", .{ .limit = 10, .recency = false }, &hits);
    try testing.expectEqualStrings("cache.rs", store.name(hits.items[0].id));
}

test "scan: a folder it does not open is still a folder" {
    var tree = try ScanTree.init();
    defer tree.temporary.cleanup();
    tree.file("r/app/node_modules/left-pad/index.js");
    tree.file("r/app/main.js");
    var store = try tree.scanOf("r", .{ .roots = &.{} }, null);
    defer store.deinit(testing.allocator);
    // Skipped (not opened, nothing below it indexed), but shown as a folder.
    try testing.expectEqual(0, ScanTree.named(&store, "left-pad"));
    for (0..store.len()) |i| {
        const id: u32 = @intCast(i);
        if (std.mem.eql(u8, store.name(id), "node_modules")) {
            try testing.expect(!store.isDir(id));
            try testing.expect(store.isFolder(id));
        }
        if (std.mem.eql(u8, store.name(id), "main.js")) try testing.expect(!store.isFolder(id));
        if (std.mem.eql(u8, store.name(id), "app")) try testing.expect(store.isFolder(id));
    }
}

test "scan: a root may be a link, nothing below one is followed" {
    var tree = try ScanTree.init();
    defer tree.temporary.cleanup();
    tree.file("real/inside.txt");
    tree.file("other/secret.txt");
    var target_buffer: paths.Buffer = undefined;
    var link_buffer: paths.Buffer = undefined;
    const linux = std.os.linux;
    const home = linux.symlink(tree.path(&target_buffer, "real"), tree.path(&link_buffer, "home"));
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(home));
    const to_other = tree.path(&link_buffer, "real/to_other");
    const inside = linux.symlink(tree.path(&target_buffer, "other"), to_other);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(inside));

    var store = try tree.scanOf("home", .{ .roots = &.{} }, null);
    defer store.deinit(testing.allocator);
    try testing.expectEqual(1, ScanTree.named(&store, "inside.txt"));
    // The link inside is an entry, not a folder.
    const link = store.findChild(0, "to_other").?;
    try testing.expect(!store.isDir(link));
    try testing.expect(store.flags()[link] & store_mod.flag_symlink != 0);
    try testing.expectEqual(0, ScanTree.named(&store, "secret.txt"));

    // Not even the root, when it is a folder that appeared after the scan.
    var stats: Stats = .{};
    var unfollowed = try tree.scanOf("home", .{ .roots = &.{}, .follow_roots = false }, &stats);
    defer unfollowed.deinit(testing.allocator);
    try testing.expectEqual(1, unfollowed.len());
    try testing.expectEqual(1, stats.errors);
}

test "slow mount points are indexed but not opened" {
    const not_opened = [_][]const u8{"/home/u/nas"};
    const config: Config = .{ .roots = &.{}, .cachedir_probe = &.{}, .not_opened = &not_opened };
    try std.testing.expect(!shouldDescend("/home/u", "nas", &config));
    try std.testing.expect(shouldDescend("/home/u", "nasty", &config));
    try std.testing.expect(shouldDescend("/home/u/x", "nas", &config));
}

test "skip rules with a parent match it as whole components" {
    const config: Config = .{ .roots = &.{}, .skip = &.{"a/b"}, .cachedir_probe = &.{} };
    try std.testing.expect(!shouldDescend("/x/a", "b", &config));
    try std.testing.expect(!shouldDescend("a", "b", &config));
    // Its parent only ends in the letter: not the rule's "a".
    try std.testing.expect(shouldDescend("/x/ba", "b", &config));
    try std.testing.expect(shouldDescend("/x/a", "c", &config));
}

test "scan: each folder's entries come sorted by name" {
    var tree = try ScanTree.init();
    defer tree.temporary.cleanup();
    const names = [_][]const u8{ "zeta", "Alpha", "mid.rs", "beta", "_x", "Zeta", "a" };
    for (names) |name| {
        var relative: [256]u8 = undefined;
        tree.file(try std.mem.print(&relative, "r/{s}", .{name}));
        tree.file(try std.mem.print(&relative, "r/sub/{s}", .{name}));
    }
    var store = try tree.scanOf("r", .{ .roots = &.{} }, null);
    defer store.deinit(testing.allocator);
    const sub = store.findChild(0, "sub").?;
    for ([_]u32{ 0, sub }) |directory| {
        const range = store.children(directory);
        var id = range.lo + 1;
        while (id < range.hi) : (id += 1) {
            try testing.expect(std.mem.order(u8, store.name(id - 1), store.name(id)) == .lt);
        }
        for (names) |name| {
            const child = store.findChild(directory, name).?;
            try testing.expectEqualStrings(name, store.name(child));
        }
    }
}

test "scan: stops past entries_max and says so" {
    var tree = try ScanTree.init();
    defer tree.temporary.cleanup();
    tree.file("r/a/b/c/d/deep.txt");
    tree.file("r/one.txt");
    tree.file("r/two.txt");
    var stats: Stats = .{};
    var store = try tree.scanOf("r", .{ .roots = &.{}, .entries_max = 3 }, &stats);
    defer store.deinit(testing.allocator);
    try testing.expect(stats.truncated);
    // The root and its three entries.
    try testing.expectEqual(4, store.len());
    var all_stats: Stats = .{};
    var all = try tree.scanOf("r", .{ .roots = &.{} }, &all_stats);
    defer all.deinit(testing.allocator);
    try testing.expect(!all_stats.truncated);
    try testing.expectEqual(1, ScanTree.named(&all, "deep.txt"));
}

test "scan: one folder over entries_max stops being read at the cap" {
    var tree = try ScanTree.init();
    defer tree.temporary.cleanup();
    var name_buffer: [32]u8 = undefined;
    for (0..40) |i| tree.file(try std.mem.print(&name_buffer, "r/many/f{d}.txt", .{i}));
    var stats: Stats = .{};
    var store = try tree.scanOf("r", .{ .roots = &.{}, .entries_max = 10 }, &stats);
    defer store.deinit(testing.allocator);
    try testing.expect(stats.truncated);
    // Not the 40 files: the folder stopped at the cap.
    try testing.expect(store.len() <= 1 + 1 + 10);
}

test "sortBatch preserves errors, access_denied, out_of_memory, and over_cap and deduplicates names" {
    const gpa = std.testing.allocator;
    var batch: Batch = .{
        .errors = 2,
        .access_denied = true,
        .out_of_memory = true,
        .over_cap = true,
    };
    defer batch.deinit(gpa);
    // Unsorted entries with duplicates so sortBatch reorders and deduplicates.
    for ([_][]const u8{ "zeta", "alpha", "alpha" }, [_]u8{ 0, store_mod.flag_dir, 0 }) |n, flag| {
        try batch.names.appendSlice(gpa, n);
        try batch.ends.append(gpa, @intCast(batch.names.items.len));
        try batch.flags.append(gpa, flag);
    }

    try sortBatch(gpa, &batch);

    try std.testing.expectEqual(@as(u64, 2), batch.errors);
    try std.testing.expect(batch.access_denied);
    try std.testing.expect(batch.out_of_memory);
    try std.testing.expect(batch.over_cap);
    try std.testing.expectEqual(@as(usize, 2), batch.ends.items.len);
    try std.testing.expectEqualStrings("alpha", batch.names.items[0..batch.ends.items[0]]);
    try std.testing.expectEqualStrings("zeta", batch.names.items[batch.ends.items[0]..batch.ends.items[1]]);

    // Sorted duplicate names must also be deduplicated (cannot bypass via fast path).
    var ordered_dups: Batch = .{};
    defer ordered_dups.deinit(gpa);
    for ([_][]const u8{ "a", "a", "b" }) |n| {
        try ordered_dups.names.appendSlice(gpa, n);
        try ordered_dups.ends.append(gpa, @intCast(ordered_dups.names.items.len));
        try ordered_dups.flags.append(gpa, 0);
    }
    try sortBatch(gpa, &ordered_dups);
    try std.testing.expectEqual(@as(usize, 2), ordered_dups.ends.items.len);
    try std.testing.expectEqualStrings("a", ordered_dups.names.items[0..ordered_dups.ends.items[0]]);
    try std.testing.expectEqualStrings("b", ordered_dups.names.items[ordered_dups.ends.items[0]..ordered_dups.ends.items[1]]);
}

test "scan: fd-relative kindAt and CACHEDIR.TAG check do not follow symlinks" {
    var tree = try ScanTree.init();
    defer tree.temporary.cleanup();
    tree.file("r/cache/CACHEDIR.TAG");
    tree.file("r/cache/skipped.txt");
    tree.file("r/build/CACHEDIR.TAG");
    // Replace r/build/CACHEDIR.TAG with a symlink to test NOFOLLOW behavior:
    // the tag symlink itself exists at entry level and must still mark cache,
    // without following the target.
    var tag_buf: paths.Buffer = undefined;
    const tag_path = tree.path(&tag_buf, "r/build/CACHEDIR.TAG");
    const linux = std.os.linux;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.unlink(tag_path)));
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.symlink("/nonexistent/target", tag_path)));
    tree.file("r/build/inside.txt");

    var root_buf: paths.Buffer = undefined;
    const root_fd = try sys.openDirNoFollow(tree.path(&root_buf, "r"));
    defer sys.close(root_fd);
    try testing.expectEqual(sys.Kind.directory, sys.kindAt(root_fd, "cache"));
    const build_fd = try sys.openDirNoFollow(tree.path(&root_buf, "r/build"));
    defer sys.close(build_fd);
    try testing.expectEqual(sys.Kind.symlink, sys.kindAt(build_fd, "CACHEDIR.TAG"));

    var store = try tree.scanOf("r", .{ .roots = &.{} }, null);
    defer store.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), ScanTree.named(&store, "skipped.txt"));
    try testing.expectEqual(@as(usize, 0), ScanTree.named(&store, "inside.txt"));
}

test "scan: the roots leak nothing when memory runs out at any step" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn addBoth(gpa: std.mem.Allocator) !void {
            var builder: Builder = .empty;
            defer builder.deinit(gpa);
            var frontier: std.ArrayList(Frontier) = .empty;
            defer freeFrontier(gpa, &frontier);
            var totals: Stats = .{};
            const roots: []const []const u8 = &.{ "/first/root", "/second/root" };
            try addRoots(gpa, &builder, roots, &frontier, &totals);
            try testing.expectEqual(2, frontier.items.len);
        }
    }.addBoth, .{});
}
