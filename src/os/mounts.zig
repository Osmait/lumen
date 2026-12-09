//! Mount points, read from /proc/self/mountinfo: those whose file system
//! can hang a `stat` (network ones and FUSE), so the file index can stay
//! out of them, and every one under a folder, so it notices a file system
//! mounted or unmounted there.

const std = @import("std");
const linux = std.os.linux;
const os = @import("root.zig");
const log = std.log.scoped(.os);

/// mountinfo is a line per mount: a few hundred of them take ~50 KB.
const mountinfo_bytes_max = 4 << 20;

/// A mount point, and whether its file system can hang a call (`mayHang`).
pub const Mount = struct {
    path: []u8,
    slow: bool,
    /// The kernel's id of the mount: another file system mounted at the
    /// same point has another.
    id: u32,
};

/// Mount points at or below `under` whose file system can hang a `stat`:
/// network file systems and FUSE (sshfs, rclone), where a server that stops
/// answering blocks every call into the mount. Resolves symlinks on `under`
/// (such as `$HOME`) before matching against `/proc/self/mountinfo`, and
/// returns paths rooted under `under`. Empty when mountinfo cannot be read.
/// Free with `freeList`.
pub fn slowMounts(gpa: std.mem.Allocator, under: []const u8) std.mem.Allocator.Error![][]u8 {
    const mountinfo = try readMountinfo(gpa);
    defer gpa.free(mountinfo);
    return slowMountsIn(gpa, mountinfo, under);
}

/// `slowMounts` from `mountinfo` (`readMountinfo`): where file systems are
/// stacked on one point, the top one decides (`effectiveMounts`, MYP-737),
/// so a local disk automounted over an autofs point is not slow. Every list
/// of slow mounts is built this way, so they all agree (#76). Free with
/// `freeList`.
pub fn slowMountsIn(
    gpa: std.mem.Allocator,
    mountinfo: []const u8,
    under: []const u8,
) std.mem.Allocator.Error![][]u8 {
    const mounts = try mountsIn(gpa, mountinfo, under);
    defer freeMounts(gpa, mounts);
    return effectiveSlowPaths(gpa, under, mounts);
}

/// The slow ones of `effectiveMounts(under, mounts)`. Free with `freeList`.
fn effectiveSlowPaths(
    gpa: std.mem.Allocator,
    under: []const u8,
    mounts: []const Mount,
) std.mem.Allocator.Error![][]u8 {
    const effective = try effectiveMounts(gpa, under, mounts);
    defer freeMounts(gpa, effective);
    return slowPaths(gpa, effective);
}

/// The text of /proc/self/mountinfo, for `mountsIn`: read once, it can be
/// looked at under several folders. Empty when it cannot be read. The
/// caller frees it.
pub fn readMountinfo(gpa: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
    const fd = os.openRegular("/proc/self/mountinfo") catch return &.{};
    defer os.close(fd);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    // One byte past the limit tells a list longer than it.
    os.readUpTo(gpa, fd, &text, mountinfo_bytes_max + 1) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Part of the list would leave mounts out: none, as if unreadable.
        error.ReadFailed => return &.{},
    };
    if (text.items.len > mountinfo_bytes_max) {
        // Thousands of mounts (containers): the complete lines read are
        // still what they say, and leaving them out would leave the slow
        // mounts among them in. The cut last line is not one of them.
        log.warn("/proc/self/mountinfo is over {d} bytes: the mounts past them are not checked", .{
            mountinfo_bytes_max,
        });
        const last_newline = std.mem.findScalarLast(
            u8,
            text.items[0..mountinfo_bytes_max],
            '\n',
        ) orelse 0;
        text.shrinkRetainingCapacity(last_newline);
    }
    return text.toOwnedSlice(gpa);
}

/// Every mount point of `mountinfo` (`readMountinfo`) at or below `under`,
/// of any file system, in mountinfo's order (a mount stacked on another
/// comes after it). Resolves symlinks on `under` as `slowMounts` does.
/// Free with `freeMounts`.
pub fn mountsIn(
    gpa: std.mem.Allocator,
    mountinfo: []const u8,
    under: []const u8,
) std.mem.Allocator.Error![]Mount {
    var resolved_buffer: [4096]u8 = undefined;
    const resolved_under = resolvePath(under, &resolved_buffer) orelse under;
    return parseMounts(gpa, mountinfo, under, resolved_under);
}

/// Copies of the paths of the slow ones of `mounts`. Free with `freeList`.
pub fn slowPaths(gpa: std.mem.Allocator, mounts: []const Mount) std.mem.Allocator.Error![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |path| gpa.free(path);
        out.deinit(gpa);
    }
    for (mounts) |mount| {
        if (!mount.slow) continue;
        try out.ensureUnusedCapacity(gpa, 1);
        out.appendAssumeCapacity(try gpa.dupe(u8, mount.path));
    }
    return out.toOwnedSlice(gpa);
}

pub fn freeMounts(gpa: std.mem.Allocator, mounts: []const Mount) void {
    for (mounts) |mount| gpa.free(mount.path);
    gpa.free(mounts);
}

/// Resolves symlinks on `path` using `O_PATH` + `/proc/self/fd`, without libc.
/// Returns null if `path` does not exist or exceeds the buffer.
pub fn resolvePath(path: []const u8, buffer: *[4096]u8) ?[]const u8 {
    var path_buffer: [4096]u8 = undefined;
    const path_z = std.mem.printSentinel(&path_buffer, "{s}", .{path}, 0) catch return null;
    const open_res = linux.open(path_z, .{ .PATH = true, .CLOEXEC = true }, 0);
    if (linux.errno(open_res) != .SUCCESS) return null;
    const fd: i32 = @intCast(open_res);
    defer os.close(fd);
    var fd_path_buf: [64]u8 = undefined;
    const fd_path = std.mem.printSentinel(&fd_path_buf, "/proc/self/fd/{d}", .{fd}, 0) catch
        return null;
    const readlink_res = linux.readlink(fd_path, buffer, buffer.len);
    if (linux.errno(readlink_res) != .SUCCESS) return null;
    if (readlink_res == 0 or readlink_res >= buffer.len) return null;
    return buffer[0..readlink_res];
}

fn trimTrailingSlash(path: []const u8) []const u8 {
    if (path.len <= 1) return path;
    return std.mem.trimEnd(u8, path, "/");
}

/// Parses `mountinfo` into its mount points of any file system, matching
/// canonical mount points against `resolved_under` and mapping matches back
/// under `under` (so callers compare against the prefix they index).
fn parseMounts(
    gpa: std.mem.Allocator,
    mountinfo: []const u8,
    under: []const u8,
    resolved_under: []const u8,
) std.mem.Allocator.Error![]Mount {
    const under_clean = trimTrailingSlash(under);
    const resolved_clean = trimTrailingSlash(resolved_under);
    var out: std.ArrayList(Mount) = .empty;
    errdefer {
        for (out.items) |mount| gpa.free(mount.path);
        out.deinit(gpa);
    }
    var lines = std.mem.tokenizeScalar(u8, mountinfo, '\n');
    while (lines.next()) |line| {
        // A line reads "id parent dev root MOUNT options... - FSTYPE source options".
        const dash = std.mem.find(u8, line, " - ") orelse continue;
        var fields = std.mem.tokenizeScalar(u8, line[0..dash], ' ');
        const id = std.fmt.parseInt(u32, fields.next() orelse continue, 10) catch continue;
        for (0..3) |_| _ = fields.next();
        const escaped = fields.next() orelse continue;
        var tail = std.mem.tokenizeScalar(u8, line[dash + 3 ..], ' ');
        const slow = mayHang(tail.next() orelse continue);
        const mount = try unescapeMount(gpa, escaped) orelse continue;
        if (!isAtOrBelow(mount, resolved_clean)) {
            gpa.free(mount);
            continue;
        }
        const entry = if (std.mem.eql(u8, under_clean, resolved_clean))
            mount
        else blk: {
            defer gpa.free(mount);
            const suffix = if (std.mem.eql(u8, resolved_clean, "/"))
                (if (mount.len > 1) mount else "")
            else
                mount[resolved_clean.len..];
            break :blk if (std.mem.eql(u8, under_clean, "/"))
                try gpa.dupe(u8, if (suffix.len > 0) suffix else "/")
            else
                try std.mem.concat(gpa, u8, &.{ under_clean, suffix });
        };
        out.append(gpa, .{ .path = entry, .slow = slow, .id = id }) catch |err| {
            gpa.free(entry);
            return err;
        };
    }
    return out.toOwnedSlice(gpa);
}

/// `parseMounts`, the slow ones only, as `slowMountsIn` keeps them.
fn parseSlowMounts(
    gpa: std.mem.Allocator,
    mountinfo: []const u8,
    under: []const u8,
    resolved_under: []const u8,
) std.mem.Allocator.Error![][]u8 {
    const mounts = try parseMounts(gpa, mountinfo, under, resolved_under);
    defer freeMounts(gpa, mounts);
    return effectiveSlowPaths(gpa, under, mounts);
}

/// `path` is `root` itself or inside it ("/home/u" is below "/home", and
/// "/homework" is not).
pub fn isAtOrBelow(path: []const u8, root: []const u8) bool {
    if (!std.mem.startsWith(u8, path, root)) return false;
    if (path.len == root.len) return true;
    if (std.mem.endsWith(u8, root, "/")) return true;
    return path[root.len] == '/';
}

/// Links `reachesMount` follows before it gives up: the kernel's own limit.
const links_followed_max = 40;

/// Whether opening `path` (absolute) would touch a slow file system once
/// its links are followed: a link in the home to a network mount elsewhere
/// (`~/NAS -> /mnt/nas`) reads as a home path. A folder is on the deepest
/// of `mounts` at or above it (a local disk mounted inside a share is not
/// slow). Follows the links one component at a time, as the kernel does,
/// and never looks at a component on a slow one, so a dead server cannot
/// hang the check itself. `trusted` (the indexed root, canonical) and the
/// folders above it count as clear: they are walked to reach it anyway.
/// True as well when it cannot be told (a path too long, links in a loop):
/// the caller then leaves the file alone. A component that is not there
/// ends the walk: opening it fails at once.
pub fn reachesMount(path: []const u8, mounts: []const Mount, trusted: []const u8) bool {
    if (path.len == 0 or path[0] != '/') return true;
    // What the walk resolved so far, link-free; empty for "/".
    var resolved_buffer: [linux.PATH_MAX]u8 = undefined;
    var resolved_len: usize = 0;
    // What is left to walk.
    var rest_buffer: [linux.PATH_MAX]u8 = undefined;
    if (path.len > rest_buffer.len) return true;
    @memcpy(rest_buffer[0..path.len], path);
    var rest: []const u8 = rest_buffer[0..path.len];
    var links_followed: usize = 0;
    while (true) {
        rest = std.mem.trimStart(u8, rest, "/");
        if (rest.len == 0) return false;
        const component_end = std.mem.findScalar(u8, rest, '/') orelse rest.len;
        const component = rest[0..component_end];
        rest = rest[component_end..];
        if (std.mem.eql(u8, component, ".")) continue;
        if (std.mem.eql(u8, component, "..")) {
            // Resolved holds no link: its parent is the real one.
            const resolved = resolved_buffer[0..resolved_len];
            resolved_len = std.mem.findScalarLast(u8, resolved, '/') orelse 0;
            continue;
        }
        const parent_len = resolved_len;
        // The component, a separator before it and a NUL after it.
        if (resolved_len + component.len + 2 > resolved_buffer.len) return true;
        resolved_buffer[resolved_len] = '/';
        @memcpy(resolved_buffer[resolved_len + 1 ..][0..component.len], component);
        resolved_len += 1 + component.len;
        const candidate = resolved_buffer[0..resolved_len];
        if (!isAtOrBelow(trusted, candidate) and onSlow(candidate, mounts)) return true;
        resolved_buffer[resolved_len] = 0;
        const candidate_z = resolved_buffer[0..resolved_len :0];
        if (os.kindAt(linux.AT.FDCWD, candidate_z) != os.Kind.symlink) continue;
        links_followed += 1;
        if (links_followed > links_followed_max) return true;
        var target_buffer: [linux.PATH_MAX]u8 = undefined;
        const target_len = linux.readlink(candidate_z, &target_buffer, target_buffer.len);
        // Gone or changed since the stat: not known where it leads.
        if (linux.errno(target_len) != .SUCCESS) return true;
        if (target_len == 0 or target_len >= target_buffer.len) return true;
        const target = target_buffer[0..target_len];
        // The link gives way to its target, which a relative one reads
        // from the link's folder.
        resolved_len = if (target[0] == '/') 0 else parent_len;
        if (target.len + rest.len > target_buffer.len) return true;
        @memcpy(target_buffer[target.len..][0..rest.len], rest);
        const next = target_buffer[0 .. target.len + rest.len];
        @memcpy(rest_buffer[0..next.len], next);
        rest = rest_buffer[0..next.len];
    }
}

/// Whether the deepest of `mounts` at or above `path` is slow; of mounts
/// stacked on one point, the last (the one on top).
fn onSlow(path: []const u8, mounts: []const Mount) bool {
    var deepest_len: usize = 0;
    var slow = false;
    for (mounts) |mount| {
        if (mount.path.len < deepest_len or !isAtOrBelow(path, mount.path)) continue;
        deepest_len = mount.path.len;
        slow = mount.slow;
    }
    return slow;
}

pub fn freeList(gpa: std.mem.Allocator, list: []const []u8) void {
    for (list) |item| gpa.free(item);
    gpa.free(list);
}

/// Mount points at or below `root` that decide what an index holds, sorted by
/// path: one entry per mount point, using the top-most (last) mount stacked on
/// that point — matching `onSlow` and `mountsForLinks` (MYP-737) — and none
/// below a slow mount other than `root` itself. Free with `freeMounts`.
pub fn effectiveMounts(
    gpa: std.mem.Allocator,
    root: []const u8,
    mounts: []const Mount,
) std.mem.Allocator.Error![]Mount {
    const root_clean = std.mem.trimEnd(u8, root, "/");
    const Point = struct { slow: bool, id: u32 };
    var by_path: std.StringHashMapUnmanaged(Point) = .empty;
    defer by_path.deinit(gpa);
    try by_path.ensureTotalCapacity(gpa, @intCast(mounts.len));
    for (mounts) |mount| {
        const entry = by_path.getOrPutAssumeCapacity(mount.path);
        entry.value_ptr.* = .{ .slow = mount.slow, .id = mount.id };
    }
    var kept: std.ArrayList(Mount) = .empty;
    errdefer {
        for (kept.items) |mount| gpa.free(mount.path);
        kept.deinit(gpa);
    }
    var entries = by_path.iterator();
    next_mount: while (entries.next()) |entry| {
        const path = entry.key_ptr.*;
        var end = path.len;
        while (std.mem.findScalarLast(u8, path[0..end], '/')) |slash| {
            end = slash;
            const above = if (slash == 0) "/" else path[0..slash];
            if (std.mem.eql(u8, std.mem.trimEnd(u8, above, "/"), root_clean)) break;
            if (by_path.get(above)) |point| if (point.slow) continue :next_mount;
        }
        try kept.ensureUnusedCapacity(gpa, 1);
        const path_copy = try gpa.dupe(u8, path);
        const point = entry.value_ptr.*;
        const is_root = std.mem.eql(u8, std.mem.trimEnd(u8, path, "/"), root_clean);
        const id = if (point.slow and !is_root) 0 else point.id;
        kept.appendAssumeCapacity(.{ .path = path_copy, .slow = point.slow, .id = id });
    }
    std.mem.sort(Mount, kept.items, {}, struct {
        fn lessThan(_: void, a: Mount, b: Mount) bool {
            return std.mem.order(u8, a.path, b.path) == .lt;
        }
    }.lessThan);
    return kept.toOwnedSlice(gpa);
}

/// Slow mount paths under `root` (for `scan.Config.not_opened`, MYP-757).
/// Free with `freeList`.
pub fn slowPathsUnder(gpa: std.mem.Allocator, root: []const u8) std.mem.Allocator.Error![][]u8 {
    var resolved_buf: [linux.PATH_MAX]u8 = undefined;
    const resolved = resolvePath(root, &resolved_buf) orelse root;
    return slowMounts(gpa, resolved);
}

/// File systems whose calls may block for as long as a server takes to
/// answer: network ones, FUSE (any user program behind it), and autofs
/// mount points (touching them can trigger a blocking mount).
const fstypes_that_may_hang: std.StaticStringMap(void) = .initComptime(.{
    .{"autofs"}, .{"fuse"},      .{"nfs"},  .{"nfs4"},   .{"cifs"}, .{"smb3"},
    .{"smbfs"},  .{"9p"},        .{"ceph"}, .{"lustre"}, .{"afs"},  .{"davfs"},
    .{"ncpfs"},  .{"glusterfs"},
});

/// FUSE file systems report themselves as "fuse.<name>" ("fuse.sshfs").
/// Plain "fuseblk" is a local disk (ntfs-3g) and does not match.
const fuse_subtype_prefix = "fuse.";

fn mayHang(fstype: []const u8) bool {
    if (std.mem.startsWith(u8, fstype, fuse_subtype_prefix)) return true;
    return fstypes_that_may_hang.has(fstype);
}

/// mountinfo writes space, tab, newline and backslash as `\ooo`.
/// Null for a path longer than a path can be: cut, it would name another.
fn unescapeMount(gpa: std.mem.Allocator, escaped: []const u8) std.mem.Allocator.Error!?[]u8 {
    var unescaped: [4096]u8 = undefined;
    var unescaped_len: usize = 0;
    var escaped_index: usize = 0;
    while (escaped_index < escaped.len and unescaped_len < unescaped.len) : (unescaped_len += 1) {
        const rest = escaped[escaped_index..];
        if (rest[0] == '\\' and rest.len > 3) {
            if (std.fmt.parseInt(u8, rest[1..4], 8)) |byte| {
                unescaped[unescaped_len] = byte;
                escaped_index += 4;
                continue;
            } else |_| {}
        }
        unescaped[unescaped_len] = rest[0];
        escaped_index += 1;
    }
    if (escaped_index < escaped.len) return null;
    return try gpa.dupe(u8, unescaped[0..unescaped_len]);
}

test "slow mounts: escapes undone, only below the root" {
    const gpa = std.testing.allocator;
    const mount = (try unescapeMount(gpa, "/home/u/my\\040share")).?;
    defer gpa.free(mount);
    try std.testing.expectEqualStrings("/home/u/my share", mount);
    // Longer than a path can be: skipped, not cut into another path.
    const long = try gpa.alloc(u8, 5000);
    defer gpa.free(long);
    @memset(long, 'a');
    try std.testing.expect(try unescapeMount(gpa, long) == null);
    for ([_][]const u8{ "autofs", "fuse.sshfs", "nfs4" }) |fstype| try std.testing.expect(mayHang(fstype));
    for ([_][]const u8{ "fuseblk", "ext4", "btrfs", "tmpfs" }) |fstype| {
        try std.testing.expect(!mayHang(fstype));
    }
    const autofs_sample = "10 1 0:1 / /home/u/nas rw - autofs systemd-1 rw\n";
    const autofs_mounts = try parseSlowMounts(gpa, autofs_sample, "/home/u", "/home/u");
    defer freeList(gpa, autofs_mounts);
    try std.testing.expectEqual(@as(usize, 1), autofs_mounts.len);
    try std.testing.expectEqualStrings("/home/u/nas", autofs_mounts[0]);
    try std.testing.expect(isAtOrBelow("/home", "/home"));
    try std.testing.expect(isAtOrBelow("/home/u", "/home"));
    try std.testing.expect(isAtOrBelow("/home/u", "/home/"));
    try std.testing.expect(!isAtOrBelow("/homework", "/home"));
    // Whatever this machine mounts, nothing is outside what was asked for.
    const list = try slowMounts(gpa, "/home");
    defer freeList(gpa, list);
    for (list) |item| try std.testing.expect(std.mem.startsWith(u8, item, "/home"));
}

test "slow mounts: symlinked root resolves and maps mounts back under requested prefix" {
    const gpa = std.testing.allocator;
    var tree = try os.TestDir.init();
    defer tree.deinit();
    try tree.mkdir("real/sub");
    var real_buf: [4096]u8 = undefined;
    var link_buf: [4096]u8 = undefined;
    const real_path = try tree.path(&real_buf, "real");
    const link_path = try tree.path(&link_buf, "sym");
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.symlink(real_path, link_path)));

    var resolved_buf: [4096]u8 = undefined;
    const resolved_sym = resolvePath(link_path, &resolved_buf).?;
    const resolved_real = resolvePath(real_path, &real_buf).?;
    try std.testing.expectEqualStrings(resolved_real, resolved_sym);

    const sample =
        "10 1 0:1 / /data/home/u/nas rw - nfs4 server:/nas rw\n" ++
        "11 1 0:2 / /data/home/u/my\\040fuse rw - fuse.sshfs u@host: rw\n" ++
        "12 1 0:3 / /data/home/u2/nas rw - nfs4 server:/other rw\n" ++
        "13 1 0:4 / /data/home/u/local rw - ext4 /dev/sda1 rw\n" ++
        "14 1 0:5 / /data/home/u rw - nfs server:/home rw\n";

    const mapped = try parseSlowMounts(gpa, sample, "/home/u", "/data/home/u");
    defer freeList(gpa, mapped);
    // Sorted by path (`effectiveMounts`).
    try std.testing.expectEqual(@as(usize, 3), mapped.len);
    try std.testing.expectEqualStrings("/home/u", mapped[0]);
    try std.testing.expectEqualStrings("/home/u/my fuse", mapped[1]);
    try std.testing.expectEqualStrings("/home/u/nas", mapped[2]);

    // Trailing slash on `under` does not double slashes.
    const mapped_slash = try parseSlowMounts(gpa, sample, "/home/u/", "/data/home/u");
    defer freeList(gpa, mapped_slash);
    try std.testing.expectEqual(@as(usize, 3), mapped_slash.len);
    try std.testing.expectEqualStrings("/home/u", mapped_slash[0]);
    try std.testing.expectEqualStrings("/home/u/nas", mapped_slash[2]);
}

test "mounts: every mount under the root, slow or not, stacked ones in order" {
    const gpa = std.testing.allocator;
    const sample =
        "10 1 0:1 / /home/u/nas rw - autofs systemd-1 rw\n" ++
        "11 1 0:2 / /home/u/usb rw - exfat /dev/sdb1 rw\n" ++
        "12 1 0:3 / /home/u/nas rw - nfs4 server:/nas rw\n" ++
        "13 1 0:4 / /mnt/elsewhere rw - ext4 /dev/sdc1 rw\n" ++
        "14 1 0:5 / /home/u/disk rw - fuseblk /dev/sdd1 rw\n";
    const mounts = try parseMounts(gpa, sample, "/home/u", "/home/u");
    defer freeMounts(gpa, mounts);
    try std.testing.expectEqual(@as(usize, 4), mounts.len);
    try std.testing.expectEqualStrings("/home/u/nas", mounts[0].path);
    try std.testing.expect(mounts[0].slow);
    try std.testing.expectEqualStrings("/home/u/usb", mounts[1].path);
    try std.testing.expect(!mounts[1].slow);
    try std.testing.expectEqualStrings("/home/u/nas", mounts[2].path);
    try std.testing.expect(mounts[2].slow);
    try std.testing.expectEqualStrings("/home/u/disk", mounts[3].path);
    try std.testing.expect(!mounts[3].slow);
    try std.testing.expectEqual(@as(u32, 12), mounts[2].id);
    const slow = try slowPaths(gpa, mounts);
    defer freeList(gpa, slow);
    try std.testing.expectEqual(@as(usize, 2), slow.len);
}

test "mounts: links are followed to a mount without touching it" {
    var tree = try os.TestDir.init();
    defer tree.deinit();
    try tree.mkdir("home/sub");
    try tree.write("home/plain.txt", "x");
    try tree.write("mnt/nas/file.txt", "x");
    try tree.write("mnt/local/file.txt", "x");
    var nas_buffer: [4096]u8 = undefined;
    var resolved_buffer: [4096]u8 = undefined;
    const nas_length = resolvePath(try tree.path(&nas_buffer, "mnt/nas"), &resolved_buffer).?.len;
    const nas = resolved_buffer[0..nas_length];
    const mounts = [_]Mount{.{ .path = nas, .slow = true, .id = 1 }};
    var home_buffer: [4096]u8 = undefined;
    var home_resolved_buffer: [4096]u8 = undefined;
    const home_path = try tree.path(&home_buffer, "home");
    const home = resolvePath(home_path, &home_resolved_buffer).?;
    const links = [_][2][]const u8{
        // An absolute link, a relative one, one to another link, and a
        // relative one with ".." that only leaves the folder once followed.
        .{ "home/NAS", nas },
        .{ "home/relative", "../mnt/nas/file.txt" },
        .{ "home/chained", "NAS" },
        .{ "home/sub/up", "../../mnt/nas" },
        .{ "home/local", "../mnt/local/file.txt" },
        .{ "home/loop_a", "loop_b" },
        .{ "home/loop_b", "loop_a" },
        .{ "home/dangling", "nowhere" },
    };
    for (links) |link| {
        var link_buffer: [4096]u8 = undefined;
        var target_buffer: [4096]u8 = undefined;
        const target = try std.mem.printSentinel(&target_buffer, "{s}", .{link[1]}, 0);
        const result = linux.symlink(target, try tree.path(&link_buffer, link[0]));
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(result));
    }
    const cases = [_]struct { []const u8, bool }{
        .{ "home/NAS", true },
        .{ "home/NAS/file.txt", true },
        .{ "home/relative", true },
        .{ "home/chained/file.txt", true },
        .{ "home/sub/up/file.txt", true },
        .{ "home/sub/../NAS", true },
        .{ "home/local", false },
        .{ "home/plain.txt", false },
        .{ "home/sub", false },
        .{ "home/dangling", false },
        .{ "home/missing/deeper", false },
        // Not known where they lead: as if they reached one.
        .{ "home/loop_a", true },
    };
    for (cases) |case| {
        var path_buffer: [4096]u8 = undefined;
        const path = try tree.path(&path_buffer, case[0]);
        std.testing.expectEqual(case[1], reachesMount(path, &mounts, home)) catch |err| {
            std.debug.print("{s}\n", .{case[0]});
            return err;
        };
    }
    try std.testing.expect(reachesMount("relative/path", &mounts, home));
}

test "mounts: a root on a local disk inside a share is clear, the share is not" {
    var tree = try os.TestDir.init();
    defer tree.deinit();
    try tree.write("nas/local/home/plain.txt", "x");
    try tree.write("nas/share/file.txt", "x");
    var path_buffer: [4096]u8 = undefined;
    var nas_buffer: [4096]u8 = undefined;
    const nas_length = resolvePath(try tree.path(&path_buffer, "nas"), &nas_buffer).?.len;
    var local_buffer: [4096]u8 = undefined;
    const local_path = try tree.path(&path_buffer, "nas/local");
    const local_length = resolvePath(local_path, &local_buffer).?.len;
    // The share, and a local disk mounted inside it that holds the root.
    const mounts = [_]Mount{
        .{ .path = nas_buffer[0..nas_length], .slow = true, .id = 1 },
        .{ .path = local_buffer[0..local_length], .slow = false, .id = 2 },
    };
    var home_buffer: [4096]u8 = undefined;
    const home = resolvePath(try tree.path(&path_buffer, "nas/local/home"), &home_buffer).?;
    var link_buffer: [4096]u8 = undefined;
    const link = try tree.path(&link_buffer, "nas/local/home/share");
    const target = "../../share";
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.symlink(target, link)));

    const home_path = try tree.path(&path_buffer, "nas/local/home");
    try std.testing.expect(!reachesMount(home_path, &mounts, home));
    const plain = try tree.path(&path_buffer, "nas/local/home/plain.txt");
    try std.testing.expect(!reachesMount(plain, &mounts, home));
    try std.testing.expect(reachesMount(link, &mounts, home));
    const share_file = try tree.path(&path_buffer, "nas/local/home/share/file.txt");
    try std.testing.expect(reachesMount(share_file, &mounts, home));
}

test "effectiveMounts and onSlow agree when a local disk is stacked over autofs (MYP-737)" {
    const gpa = std.testing.allocator;
    var path_buf = "/home/u/data".*;
    const raw = [_]Mount{
        .{ .path = &path_buf, .slow = true, .id = 10 },
        .{ .path = &path_buf, .slow = false, .id = 11 },
    };
    const eff = try effectiveMounts(gpa, "/home/u", &raw);
    defer freeMounts(gpa, eff);
    try std.testing.expectEqual(@as(usize, 1), eff.len);
    try std.testing.expect(!eff[0].slow);
    try std.testing.expectEqual(@as(u32, 11), eff[0].id);
    try std.testing.expectEqual(eff[0].slow, onSlow("/home/u/data", &raw));
}

test "slowMountsIn: a local disk stacked over autofs is not slow, an autofs point alone is (#76)" {
    const gpa = std.testing.allocator;
    const sample =
        "10 1 0:1 / /nonexistent-lumen-test/u/data rw - autofs systemd-1 rw\n" ++
        "11 10 0:2 / /nonexistent-lumen-test/u/data rw - ext4 /dev/sdb1 rw\n" ++
        "12 1 0:3 / /nonexistent-lumen-test/u/nas rw - autofs systemd-1 rw\n";
    const list = try slowMountsIn(gpa, sample, "/nonexistent-lumen-test/u");
    defer freeList(gpa, list);
    try std.testing.expectEqual(@as(usize, 1), list.len);
    try std.testing.expectEqualStrings("/nonexistent-lumen-test/u/nas", list[0]);
}
