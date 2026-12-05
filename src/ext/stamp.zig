//! Whether the extension files changed since they were loaded: a hash of
//! the stat of init.lua and the .lua files beside it, of each extension's
//! .lua files and of the style's. The window computes it on the main
//! thread each time it opens and reloads the host when it differs, so it
//! reads no file contents and a bounded number of folder entries.

const std = @import("std");
const os = @import("os");

/// Changes when init.lua or a .lua file beside it, or any .lua file in an
/// extension's folder or non-hidden subfolders is added, removed or edited:
/// then the files are reloaded. `style`: the style in use; edits to the
/// others' files change nothing.
pub fn stamp(config_dir: []const u8, style: []const u8) u64 {
    return stampIn(config_dir, style, homeDir());
}

fn homeDir() ?[]const u8 {
    const raw = std.c.getenv("HOME") orelse return null;
    const slice = std.mem.span(raw);
    return if (slice.len > 0) slice else null;
}

/// Like `stamp`, with an explicit `home_dir` (for tests).
pub fn stampIn(config_dir: []const u8, style: []const u8, home_dir: ?[]const u8) u64 {
    var hasher: std.hash.Wyhash = .init(0);
    var path_buffer: [4096]u8 = undefined;
    if (std.mem.printSentinel(&path_buffer, "{s}", .{config_dir}, 0)) |folder| {
        // The modules init.lua may `require` beside it, but not the
        // folders there: extensions/ is hashed below, and of styles/ only
        // the style in use.
        hashLua(&hasher, folder, 1);
    } else |_| {
        // A config folder that long cannot hold a file anyway.
    }
    hashFolders(&hasher, config_dir, "extensions");
    hasher.update(style);
    if (style.len > 0 and !std.mem.eql(u8, style, ".") and !std.mem.eql(u8, style, "..") and
        std.mem.findScalar(u8, style, '/') == null)
    {
        if (std.mem.printSentinel(
            &path_buffer,
            "{s}/styles/{s}",
            .{ config_dir, style },
            0,
        )) |style_dir| {
            hashLua(&hasher, style_dir, stamp_depth_max);
        } else |_| {}
        // The built-in Omarchy style follows Omarchy's active theme file;
        // hashing its statx lets the next window open pick up theme changes
        // even without a theme-set hook (MYP-768).
        if (std.mem.eql(u8, style, "omarchy")) {
            if (home_dir) |home| {
                if (std.mem.printSentinel(
                    &path_buffer,
                    "{s}/.local/state/omarchy/current/theme/colors.toml",
                    .{home},
                    0,
                )) |colors_path| {
                    hashFile(&hasher, colors_path);
                } else |_| {}
            }
        }
    }
    return hasher.final();
}

/// The most entries `stamp` reads from one folder. It runs each time the
/// window opens, on the main thread: a folder of a million files (a
/// mistaken copy into extensions/) must not hold the window that long.
/// Past it, edits to the files left out do not reload anything.
const stamp_entries_max = 1024;
const stamp_depth_max = 8;

/// The `.lua` files in `folder` and its non-hidden subdirectories, `folder`
/// itself being level 1 of `depth_max`. Each file is hashed on its own and
/// the hashes summed: readdir's order is the file system's, and hashing in
/// it made the same files stamp differently (a reload for nothing).
fn hashLua(hasher: *std.hash.Wyhash, folder: [:0]const u8, depth_max: usize) void {
    hasher.update(folder);
    // init.lua by name, whatever `stamp_entries_max` leaves out: on btrfs
    // readdir lists files in the order they were made, and a checkout (or
    // an editor's save, a new file renamed over it) put it after a folder
    // of a thousand icons.
    var init_buffer: [4096]u8 = undefined;
    if (std.mem.printSentinel(&init_buffer, "{s}/init.lua", .{folder}, 0)) |path| {
        hashFile(hasher, path);
    } else |_| {}
    var entries_seen: usize = 0;
    const files_sum = hashLuaDir(folder, 0, depth_max, &entries_seen);
    hasher.update(std.mem.asBytes(&files_sum));
}

/// What `hashLua` sums for `folder` (`depth` 0 is the config folder, an
/// extension's or the style's own): its files first, then its subfolders
/// above `depth_max`, so the `.lua` files beside a big subfolder are never
/// the ones `stamp_entries_max` leaves out.
fn hashLuaDir(folder: [:0]const u8, depth: usize, depth_max: usize, entries_seen: *usize) u64 {
    if (entries_seen.* >= stamp_entries_max) return 0;
    // The extension's own folder may be a link (to where it is written);
    // links below it are not followed.
    const opened = if (depth == 0) os.openDir(folder.ptr) else os.openDirNoFollow(folder.ptr);
    const fd = opened catch return 0;
    defer os.close(fd);
    var iter: os.DirIter = .{ .fd = fd };
    var sum: u64 = 0;
    var entries_here: usize = 0;
    var has_subfolders = false;
    while (iter.next() catch null) |entry| {
        if (entries_seen.* >= stamp_entries_max) break;
        entries_seen.* += 1;
        entries_here += 1;
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        // Hashed by `hashLua` already.
        if (depth == 0 and std.mem.eql(u8, entry.name, "init.lua")) continue;
        var path_buffer: [4096]u8 = undefined;
        const path = std.mem.printSentinel(
            &path_buffer,
            "{s}/{s}",
            .{ folder, entry.name },
            0,
        ) catch continue;
        if (isFolder(entry, path)) {
            has_subfolders = true;
            continue;
        }
        if (!std.mem.endsWith(u8, entry.name, ".lua")) continue;
        var file_hasher: std.hash.Wyhash = .init(0);
        hashFile(&file_hasher, path);
        sum +%= file_hasher.final();
    }
    if (!has_subfolders or depth + 1 >= depth_max or entries_seen.* >= stamp_entries_max) {
        return sum;
    }
    // Again from the start, for the subfolders among the entries read.
    const linux = std.os.linux;
    if (linux.errno(linux.lseek(fd, 0, linux.SEEK.SET)) != .SUCCESS) return sum;
    iter = .{ .fd = fd };
    var index: usize = 0;
    while (index < entries_here and entries_seen.* < stamp_entries_max) : (index += 1) {
        const entry = (iter.next() catch null) orelse break;
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        var path_buffer: [4096]u8 = undefined;
        const path = std.mem.printSentinel(
            &path_buffer,
            "{s}/{s}",
            .{ folder, entry.name },
            0,
        ) catch continue;
        if (!isFolder(entry, path)) continue;
        var dir_hasher: std.hash.Wyhash = .init(0);
        dir_hasher.update(path);
        const sub_sum = hashLuaDir(path, depth + 1, depth_max, entries_seen);
        dir_hasher.update(std.mem.asBytes(&sub_sum));
        sum +%= dir_hasher.final();
    }
    return sum;
}

fn isFolder(entry: os.DirIter.Entry, path: [:0]const u8) bool {
    return switch (entry.kind) {
        os.Kind.directory => true,
        os.Kind.unknown => if (os.info(path)) |entry_info| entry_info.is_dir else false,
        else => false,
    };
}

/// The .lua files in each folder of <config>/<kind>.
fn hashFolders(hasher: *std.hash.Wyhash, config_dir: []const u8, kind: []const u8) void {
    var top_buffer: [4096]u8 = undefined;
    const top = std.mem.printSentinel(&top_buffer, "{s}/{s}", .{ config_dir, kind }, 0) catch
        return;
    const fd = os.openDir(top.ptr) catch return;
    defer os.close(fd);
    var iter: os.DirIter = .{ .fd = fd };
    var folders_sum: u64 = 0;
    var entries_count: usize = 0;
    while (iter.next() catch null) |entry| : (entries_count += 1) {
        if (entries_count == stamp_entries_max) break;
        var folder_buffer: [4096]u8 = undefined;
        const folder = std.mem.printSentinel(
            &folder_buffer,
            "{s}/{s}",
            .{ top, entry.name },
            0,
        ) catch continue;
        // Summed, as in `hashLua`: the folders' order is readdir's too.
        var folder_hasher: std.hash.Wyhash = .init(0);
        hashLua(&folder_hasher, folder, stamp_depth_max);
        folders_sum +%= folder_hasher.final();
    }
    hasher.update(std.mem.asBytes(&folders_sum));
}

fn hashFile(hasher: *std.hash.Wyhash, path: [:0]const u8) void {
    hasher.update(path);
    const file_stamp = os.Stamp.of(path.ptr);
    hasher.update(std.mem.asBytes(&.{ file_stamp.mtime_s, file_stamp.size, file_stamp.inode }));
    hasher.update(std.mem.asBytes(&file_stamp.mtime_subsecond_ns));
}

test "stamp tracks nested lua modules and ignores directory symlinks" {
    var test_dir = try os.TestDir.init();
    defer test_dir.deinit();
    try test_dir.write("extensions/demo/init.lua", "return {}\n");
    try test_dir.write("extensions/demo/helper/init.lua", "return { v = 1 }\n");

    const before = stamp(test_dir.absolute, "");
    try test_dir.write("extensions/demo/helper/init.lua", "return { v = 22 }\n");
    const after = stamp(test_dir.absolute, "");
    try std.testing.expect(before != after);

    // Symlink cycle inside extension folder must not loop infinitely.
    var link_buf: [4096]u8 = undefined;
    const link_path = try test_dir.path(&link_buf, "extensions/demo/helper/loop");
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.symlink("..", link_path)));
    _ = stamp(test_dir.absolute, "");
}

test "stamp sees the modules beside init.lua, not the other styles' files" {
    var test_dir = try os.TestDir.init();
    defer test_dir.deinit();
    try test_dir.write("init.lua", "require('mine')\n");
    try test_dir.write("mine.lua", "return 1\n");
    try test_dir.write("styles/other/init.lua", "return nil\n");

    const before = stamp(test_dir.absolute, "");
    try test_dir.write("mine.lua", "return 22\n");
    const after_module = stamp(test_dir.absolute, "");
    try std.testing.expect(before != after_module);
    try test_dir.write("added.lua", "return 3\n");
    const after_added = stamp(test_dir.absolute, "");
    try std.testing.expect(after_added != after_module);
    // Only the style in use counts, and only from styles/.
    try test_dir.write("styles/other/init.lua", "return 4444\n");
    try std.testing.expectEqual(after_added, stamp(test_dir.absolute, ""));
}

test "stamp sees an extension's own .lua files past a big folder beside them" {
    var test_dir = try os.TestDir.init();
    defer test_dir.deinit();
    // Made first, so readdir lists them first where it keeps that order.
    var name_buffer: [64]u8 = undefined;
    for (0..stamp_entries_max + 100) |number| {
        const name = try std.fmt.bufPrint(&name_buffer, "extensions/demo/assets/{d}.svg", .{number});
        try test_dir.write(name, "<svg/>");
    }
    try test_dir.write("extensions/demo/init.lua", "return {}\n");
    try test_dir.write("extensions/demo/util.lua", "return 1\n");

    const before = stamp(test_dir.absolute, "");
    try test_dir.write("extensions/demo/init.lua", "return { edited = true }\n");
    const after_init = stamp(test_dir.absolute, "");
    try std.testing.expect(before != after_init);
    try test_dir.write("extensions/demo/util.lua", "return 22\n");
    try std.testing.expect(stamp(test_dir.absolute, "") != after_init);
}

test "stamp follows an extension folder that is a link" {
    var test_dir = try os.TestDir.init();
    defer test_dir.deinit();
    try test_dir.write("code/demo/init.lua", "return {}\n");
    try test_dir.write("code/demo/lib/helper.lua", "return 1\n");
    try test_dir.mkdir("extensions");
    var target_buffer: [4096]u8 = undefined;
    const target = try test_dir.path(&target_buffer, "code/demo");
    var link_buffer: [4096]u8 = undefined;
    const link = try test_dir.path(&link_buffer, "extensions/demo");
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.symlink(target, link)));

    const before = stamp(test_dir.absolute, "");
    try test_dir.write("code/demo/init.lua", "return { edited = true }\n");
    const after_init = stamp(test_dir.absolute, "");
    try std.testing.expect(before != after_init);
    try test_dir.write("code/demo/lib/helper.lua", "return 22\n");
    try std.testing.expect(stamp(test_dir.absolute, "") != after_init);
}

test "hashLuaDir stops descending subfolders once entries_seen hits stamp_entries_max" {
    var test_dir = try os.TestDir.init();
    defer test_dir.deinit();
    try test_dir.write("root/sub/nested.lua", "return 1\n");
    var name_buf: [64]u8 = undefined;
    for (0..stamp_entries_max) |i| {
        const name = try std.fmt.bufPrint(&name_buf, "root/f_{d}.txt", .{i});
        try test_dir.write(name, "x");
    }
    var root_buf: [4096]u8 = undefined;
    const root_path = try test_dir.path(&root_buf, "root");
    var seen_first: usize = 0;
    const sum_first = hashLuaDir(root_path, 0, stamp_depth_max, &seen_first);
    try std.testing.expectEqual(@as(usize, stamp_entries_max), seen_first);

    // Modifying root/sub/nested.lua must neither change sum nor increment seen_first.
    try test_dir.write("root/sub/nested.lua", "return 99999\n");
    var seen_second: usize = 0;
    const sum_second = hashLuaDir(root_path, 0, stamp_depth_max, &seen_second);
    try std.testing.expectEqual(@as(usize, stamp_entries_max), seen_second);
    try std.testing.expectEqual(sum_first, sum_second);
}

test "stampIn tracks Omarchy colors.toml when style is omarchy (MYP-768)" {
    var test_dir = try os.TestDir.init();
    defer test_dir.deinit();
    try test_dir.write(".local/state/omarchy/current/theme/colors.toml", "background = \"#111111\"\n");

    const before_omarchy = stampIn(test_dir.absolute, "omarchy", test_dir.absolute);
    const before_other = stampIn(test_dir.absolute, "raycast", test_dir.absolute);

    try test_dir.write(".local/state/omarchy/current/theme/colors.toml", "background = \"#222222\" # changed\n");
    const after_omarchy = stampIn(test_dir.absolute, "omarchy", test_dir.absolute);
    const after_other = stampIn(test_dir.absolute, "raycast", test_dir.absolute);

    try std.testing.expect(before_omarchy != after_omarchy);
    try std.testing.expectEqual(before_other, after_other);
}
