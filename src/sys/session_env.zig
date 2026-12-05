//! The environment the daemon runs with, which every program it starts
//! inherits (apps, terminals, `lumen.exec`, the extension host): the
//! session's, not that of the terminal it was started or restarted from
//! (MYP-564). Fixed once, as the daemon starts:
//!
//!   - What describes a terminal or a shell (TERM, TMUX, KITTY_*, an
//!     activated virtualenv and its PATH entry, SHLVL, OLDPWD) is dropped:
//!     the daemon is attached to none, and a terminal it opens sets its own.
//!     PWD becomes $HOME, the folder the daemon works from.
//!   - A HYPRLAND_INSTANCE_SIGNATURE whose compositor is gone (a tmux
//!     server older than the login) is replaced by the running instance's,
//!     with that instance's WAYLAND_DISPLAY; one missing (a systemd user
//!     service) is set from the instance that owns WAYLAND_DISPLAY.
//!
//! Variables the session itself exported cannot be told from what a shell
//! added (an edited PATH, EDITOR): those stay as they were.
//!
//! The process environment cannot be edited in place: Zig keeps the block
//! the process started with, and unsetenv shifts that very array under it
//! (its next spawn would read past the end). So the daemon runs itself
//! again with the fixed environment (`reexecInSession`), before GTK starts.

const std = @import("std");
const linux = std.os.linux;
const os = @import("os");

const log = std.log.scoped(.session);

/// Dropped by name: the terminal or the shell the daemon was started from.
const terminal_names = [_][]const u8{
    "TERM",     "COLORTERM",           "TERM_PROGRAM",              "TERM_PROGRAM_VERSION",
    "TERMINFO", "VTE_VERSION",         "WINDOWID",                  "SHLVL",
    "OLDPWD",   "TMUX",                "STY",                       "WINDOW",
    "ZELLIJ",   "VIRTUAL_ENV",         "VIRTUAL_ENV_PROMPT",        "INSIDE_EMACS",
    "NVIM",     "NVIM_LISTEN_ADDRESS",
    // GLib sets these on what it launches: the terminal's .desktop file.
    "GIO_LAUNCHED_DESKTOP_FILE", "GIO_LAUNCHED_DESKTOP_FILE_PID",
};

/// Dropped by prefix: a terminal's or a multiplexer's own variables.
const terminal_prefixes = [_][]const u8{
    "TMUX_",    "ZELLIJ_", "KITTY_", "WEZTERM_", "ALACRITTY_", "GHOSTTY_",
    "KONSOLE_", "VSCODE_",
};

fn fromTerminal(name: []const u8) bool {
    for (terminal_names) |dropped| {
        if (std.mem.eql(u8, name, dropped)) return true;
    }
    for (terminal_prefixes) |prefix| {
        if (std.mem.startsWith(u8, name, prefix)) return true;
    }
    return false;
}

/// A running Hyprland instance: its folder under $XDG_RUNTIME_DIR/hypr
/// answered on its socket.
pub const Instance = struct {
    signature: []const u8,
    /// The Wayland socket it serves (its hyprland.lock), if read.
    wayland_display: ?[]const u8,
    /// When it started (the signature's second field), 0 if unknown.
    started_s: u64,
};

const signature_name = "HYPRLAND_INSTANCE_SIGNATURE";

/// The Hyprland instance the environment should name, and the
/// WAYLAND_DISPLAY to go with it (null: leave it).
const Choice = struct { signature: []const u8, wayland_display: ?[]const u8 };

fn chooseHyprland(entries: []const []const u8, live: []const Instance) ?Choice {
    const current = get(entries, signature_name);
    if (current) |signature| for (live) |instance| {
        if (std.mem.eql(u8, instance.signature, signature)) return null;
    };
    // The instance that owns our Wayland socket is our compositor.
    if (get(entries, "WAYLAND_DISPLAY")) |display| for (live) |instance| {
        const served = instance.wayland_display orelse continue;
        if (std.mem.eql(u8, served, display)) return .{ .signature = instance.signature, .wayland_display = null };
    };
    // Neither named nor found by its socket: not under Hyprland, as far as
    // can be told.
    if (current == null) return null;
    // A stale one: the newest running instance (a login after the one it
    // names), with its socket.
    var newest: ?Instance = null;
    for (live) |instance| {
        if (newest == null or instance.started_s > newest.?.started_s) newest = instance;
    }
    const chosen = newest orelse return null;
    return .{ .signature = chosen.signature, .wayland_display = chosen.wayland_display };
}

/// The session's environment for `entries` ("NAME=value"), given the
/// Hyprland instances running; null when `entries` is it already. In
/// `arena`.
pub fn sessionEnvironment(
    arena: std.mem.Allocator,
    entries: []const []const u8,
    live: []const Instance,
) std.mem.Allocator.Error!?[]const []const u8 {
    const home = get(entries, "HOME");
    const virtual_env = get(entries, "VIRTUAL_ENV");
    const hyprland = chooseHyprland(entries, live);
    var out: std.ArrayList([]const u8) = try .initCapacity(arena, entries.len + 2);
    var changed = false;
    var signature_set = false;
    var display_set = false;
    for (entries) |entry| {
        const name = nameOf(entry);
        if (fromTerminal(name)) {
            changed = true;
            continue;
        }
        var wanted: ?[]const u8 = entry;
        if (std.mem.eql(u8, name, "PWD")) {
            wanted = if (home) |folder| try assignment(arena, name, folder) else null;
        } else if (std.mem.eql(u8, name, "PATH") and virtual_env != null) {
            const bin = try std.fmt.allocPrint(arena, "{s}/bin", .{virtual_env.?});
            wanted = try assignment(arena, name, try withoutFolder(arena, valueOf(entry), bin));
        } else if (hyprland) |choice| {
            if (std.mem.eql(u8, name, signature_name)) {
                wanted = try assignment(arena, name, choice.signature);
                signature_set = true;
            } else if (std.mem.eql(u8, name, "WAYLAND_DISPLAY")) {
                if (choice.wayland_display) |display| wanted = try assignment(arena, name, display);
                display_set = true;
            }
        }
        const kept = wanted orelse {
            changed = true;
            continue;
        };
        if (!std.mem.eql(u8, kept, entry)) changed = true;
        out.appendAssumeCapacity(kept);
    }
    if (hyprland) |choice| {
        if (!signature_set) {
            out.appendAssumeCapacity(try assignment(arena, signature_name, choice.signature));
            changed = true;
        }
        if (!display_set) if (choice.wayland_display) |display| {
            out.appendAssumeCapacity(try assignment(arena, "WAYLAND_DISPLAY", display));
            changed = true;
        };
    }
    return if (changed) out.items else null;
}

fn nameOf(entry: []const u8) []const u8 {
    const equals = std.mem.findScalar(u8, entry, '=') orelse return entry;
    return entry[0..equals];
}

fn valueOf(entry: []const u8) []const u8 {
    const equals = std.mem.findScalar(u8, entry, '=') orelse return "";
    return entry[equals + 1 ..];
}

/// The value of `name` in `entries`, null when unset or empty.
fn get(entries: []const []const u8, name: []const u8) ?[]const u8 {
    for (entries) |entry| {
        if (!std.mem.eql(u8, nameOf(entry), name)) continue;
        const value = valueOf(entry);
        return if (value.len == 0) null else value;
    }
    return null;
}

fn assignment(arena: std.mem.Allocator, name: []const u8, value: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}={s}", .{ name, value });
}

/// `search_path` (colon-separated) without `folder` (with or without a
/// trailing slash).
fn withoutFolder(arena: std.mem.Allocator, search_path: []const u8, folder: []const u8) ![]const u8 {
    var kept: std.ArrayList(u8) = .empty;
    var parts = std.mem.splitScalar(u8, search_path, ':');
    var first = true;
    while (parts.next()) |part| {
        if (std.mem.eql(u8, std.mem.trimEnd(u8, part, "/"), std.mem.trimEnd(u8, folder, "/"))) continue;
        if (!first) try kept.append(arena, ':');
        try kept.appendSlice(arena, part);
        first = false;
    }
    return kept.items;
}

const hypr_entries_max = 256;

/// The Hyprland instances under `runtime_dir`/hypr that answer on their
/// socket and belong to the current user (refusing symlinks and foreign
/// sockets). In `arena`.
pub fn liveInstances(arena: std.mem.Allocator, runtime_dir: []const u8) []const Instance {
    const my_uid = linux.getuid();
    const hypr_dir = std.fmt.allocPrintSentinel(arena, "{s}/hypr", .{runtime_dir}, 0) catch return &.{};
    const hypr_fd = os.openDirNoFollow(hypr_dir.ptr) catch return &.{};
    defer os.close(hypr_fd);
    if (!isOwnedType(hypr_fd, "", linux.AT.EMPTY_PATH, linux.S.IFDIR, my_uid)) return &.{};

    var iter: os.DirIter = .{ .fd = hypr_fd };
    var live: std.ArrayList(Instance) = .empty;
    var entries_seen: usize = 0;
    while (iter.next() catch null) |entry| {
        if (entries_seen >= hypr_entries_max) break;
        entries_seen += 1;
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        var name_buf: [256]u8 = undefined;
        const name_z = std.mem.printSentinel(&name_buf, "{s}", .{entry.name}, 0) catch continue;
        const sig_res = linux.openat(
            hypr_fd,
            name_z.ptr,
            .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true },
            0,
        );
        if (linux.errno(sig_res) != .SUCCESS) continue;
        const sig_fd: i32 = @intCast(sig_res);
        defer os.close(sig_fd);
        if (!isOwnedType(sig_fd, "", linux.AT.EMPTY_PATH, linux.S.IFDIR, my_uid)) continue;

        const socket_path = std.fmt.allocPrint(
            arena,
            "{s}/{s}/.socket.sock",
            .{ hypr_dir, entry.name },
        ) catch break;
        switch (os.unix.open(socket_path, .{})) {
            .fd => |fd| {
                const peer_uid = os.unix.peerUid(fd);
                os.close(fd);
                if (peer_uid != my_uid) continue;
            },
            // Alive, not answering now: still check socket ownership and type without following links.
            .busy => if (!isOwnedType(
                sig_fd,
                ".socket.sock",
                linux.AT.SYMLINK_NOFOLLOW,
                linux.S.IFSOCK,
                my_uid,
            )) continue,
            .none => continue,
        }
        const signature = arena.dupe(u8, entry.name) catch break;
        live.append(arena, .{
            .signature = signature,
            .wayland_display = readWaylandDisplay(arena, sig_fd, my_uid),
            .started_s = startedSeconds(signature),
        }) catch break;
    }
    return live.items;
}

fn isOwnedType(dir_fd: i32, path: [*:0]const u8, flags: u32, file_type: u16, uid: u32) bool {
    var stx: linux.Statx = undefined;
    const res = linux.statx(dir_fd, path, flags, .{ .TYPE = true, .UID = true }, &stx);
    if (linux.errno(res) != .SUCCESS) return false;
    return stx.uid == uid and (stx.mode & linux.S.IFMT) == file_type;
}

fn readWaylandDisplay(arena: std.mem.Allocator, sig_fd: i32, uid: u32) ?[]const u8 {
    const fd_res = linux.openat(
        sig_fd,
        "hyprland.lock",
        .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .CLOEXEC = true, .NONBLOCK = true, .NOCTTY = true },
        0,
    );
    if (linux.errno(fd_res) != .SUCCESS) return null;
    const fd: i32 = @intCast(fd_res);
    defer os.close(fd);
    if (!isOwnedType(fd, "", linux.AT.EMPTY_PATH, linux.S.IFREG, uid)) return null;
    var lock_buffer: [256]u8 = undefined;
    var total: usize = 0;
    while (total < lock_buffer.len) {
        const rest = lock_buffer[total..];
        const bytes_read = linux.read(fd, rest.ptr, rest.len);
        switch (linux.errno(bytes_read)) {
            .SUCCESS => {
                if (bytes_read == 0) break;
                total += bytes_read;
            },
            .INTR => continue,
            else => return null,
        }
    }
    // "<pid>\n<wayland socket>\n".
    var lines = std.mem.splitScalar(u8, lock_buffer[0..total], '\n');
    _ = lines.next();
    const display = std.mem.trim(u8, lines.next() orelse "", " \t\r");
    return if (display.len == 0) null else arena.dupe(u8, display) catch null;
}

/// The start time in a signature (`<hash>_<unix seconds>_<random>`), 0 if
/// there is none.
fn startedSeconds(signature: []const u8) u64 {
    var fields = std.mem.splitScalar(u8, signature, '_');
    _ = fields.next();
    const seconds = fields.next() orelse return 0;
    return std.fmt.parseInt(u64, seconds, 10) catch 0;
}

/// Runs this program again (its own file, the same `argv`) with the
/// session's environment, when `environ` is not it. Returns only when it
/// is already, or when that failed (logged): the daemon then runs as it
/// was started. Before any thread that matters starts: exec ends them.
pub fn reexecInSession(gpa: std.mem.Allocator, environ: std.process.Environ, argv: []const ?[*:0]const u8) void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const block = environ.block.slice;
    const entries = arena.alloc([]const u8, block.len) catch return;
    for (block, entries) |entry, *slice| slice.* = std.mem.span(entry.?);
    const live = if (get(entries, "XDG_RUNTIME_DIR")) |runtime_dir|
        liveInstances(arena, runtime_dir)
    else
        &.{};
    const fixed = (sessionEnvironment(arena, entries, live) catch return) orelse return;

    const envp = arena.allocSentinel(?[*:0]const u8, fixed.len, null) catch return;
    for (fixed, envp) |entry, *slot| slot.* = (arena.dupeSentinel(u8, entry, 0) catch return).ptr;
    const argv_z = arena.allocSentinel(?[*:0]const u8, argv.len, null) catch return;
    @memcpy(argv_z, argv);
    var self_path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const self_path = selfPath(&self_path_buffer);
    const result = linux.execve(self_path, argv_z.ptr, envp.ptr);
    log.warn("starting again in the session's environment: {t}", .{linux.errno(result)});
}

/// What to exec to run this program again: the path of its file, which
/// names the process after it (`lumen-gtk`). Linux names a process after
/// the basename of the path it was exec'd from, and the daemon run again
/// from "/proc/self/exe" was `exe`: install.sh and tools/lumen-stats.sh,
/// which look for `lumen-gtk`, found no daemon to restart or measure
/// (MYP-700). That path is still the fallback, for a file removed or
/// replaced since it started (" (deleted)"), which only it still reaches.
fn selfPath(path_buffer: []u8) [*:0]const u8 {
    const fallback = "/proc/self/exe";
    if (path_buffer.len == 0) return fallback;
    const result = linux.readlink(fallback, path_buffer.ptr, path_buffer.len - 1);
    if (linux.errno(result) != .SUCCESS) return fallback;
    // A path that filled the buffer may have been cut short.
    if (result == 0 or result >= path_buffer.len - 1) return fallback;
    const path = path_buffer[0..result];
    if (path[0] != '/' or std.mem.endsWith(u8, path, " (deleted)")) return fallback;
    path_buffer[result] = 0;
    return path_buffer[0..result :0].ptr;
}

test "the daemon runs itself again by its own path, not /proc/self/exe" {
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const self_path = std.mem.span(selfPath(&path_buffer));
    try testing.expect(!std.mem.eql(u8, self_path, "/proc/self/exe"));
    try testing.expect(self_path[0] == '/');
    // The same file this test runs from.
    var stx_self: linux.Statx = undefined;
    var stx_path: linux.Statx = undefined;
    const mask: linux.STATX = .{ .INO = true };
    const cwd = linux.AT.FDCWD;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.statx(cwd, "/proc/self/exe", 0, mask, &stx_self)));
    try testing.expectEqual(.SUCCESS, linux.errno(linux.statx(cwd, self_path, 0, mask, &stx_path)));
    try testing.expectEqual(stx_self.ino, stx_path.ino);
    // No room for the path: the fallback.
    var tiny: [4]u8 = undefined;
    try testing.expectEqualStrings("/proc/self/exe", std.mem.span(selfPath(&tiny)));
}

const testing = std.testing;

fn expectEnvironment(want: ?[]const []const u8, entries: []const []const u8, live: []const Instance) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const got = try sessionEnvironment(arena_state.allocator(), entries, live);
    if (want == null) return testing.expectEqual(@as(?[]const []const u8, null), got);
    try testing.expect(got != null);
    try testing.expectEqual(want.?.len, got.?.len);
    for (want.?, got.?) |expected, actual| try testing.expectEqualStrings(expected, actual);
    // Started again with it, nothing more changes: no exec loop.
    const again = try sessionEnvironment(arena_state.allocator(), got.?, live);
    try testing.expectEqual(@as(?[]const []const u8, null), again);
}

const running: Instance = .{
    .signature = "abc_1795804276_2111466017",
    .wayland_display = "wayland-1",
    .started_s = 1795804276,
};
const older: Instance = .{
    .signature = "abc_1795000000_1",
    .wayland_display = "wayland-0",
    .started_s = 1795000000,
};

test "a daemon started from a tmux pane in a virtualenv gets the session's environment" {
    try expectEnvironment(&.{
        "HOME=/home/u",
        "PATH=/usr/local/bin:/usr/bin",
        "PWD=/home/u",
        "WAYLAND_DISPLAY=wayland-1",
        "HYPRLAND_INSTANCE_SIGNATURE=abc_1795804276_2111466017",
        "XDG_CURRENT_DESKTOP=Hyprland",
    }, &.{
        "HOME=/home/u",
        "TERM=tmux-256color",
        "TMUX=/tmp/tmux-1000/default,1234,0",
        "TMUX_PANE=%3",
        "PATH=/home/u/proj/.venv/bin:/usr/local/bin:/usr/bin",
        "VIRTUAL_ENV=/home/u/proj/.venv",
        "PWD=/run/media/u/STICK",
        "OLDPWD=/home/u",
        "SHLVL=2",
        "KITTY_WINDOW_ID=4",
        "WAYLAND_DISPLAY=wayland-1",
        "HYPRLAND_INSTANCE_SIGNATURE=abc_1795000000_1",
        "XDG_CURRENT_DESKTOP=Hyprland",
    }, &.{running});
}

test "a signature from an earlier login is replaced by the running instance's, socket too" {
    try expectEnvironment(&.{
        "HOME=/home/u",
        "WAYLAND_DISPLAY=wayland-1",
        "HYPRLAND_INSTANCE_SIGNATURE=abc_1795804276_2111466017",
    }, &.{
        "HOME=/home/u",
        "WAYLAND_DISPLAY=wayland-9",
        "HYPRLAND_INSTANCE_SIGNATURE=gone_1700000000_1",
    }, &.{ older, running });
}

test "a missing signature is set from the instance that owns WAYLAND_DISPLAY" {
    try expectEnvironment(&.{
        "WAYLAND_DISPLAY=wayland-0",
        "HYPRLAND_INSTANCE_SIGNATURE=abc_1795000000_1",
    }, &.{"WAYLAND_DISPLAY=wayland-0"}, &.{ running, older });
}

test "the session's environment is left alone" {
    // Under Hyprland, its instance alive.
    try expectEnvironment(null, &.{
        "HOME=/home/u",
        "PWD=/home/u",
        "PATH=/usr/bin",
        "WAYLAND_DISPLAY=wayland-1",
        "HYPRLAND_INSTANCE_SIGNATURE=abc_1795804276_2111466017",
    }, &.{running});
    // Another compositor: no signature, a socket no instance serves.
    try expectEnvironment(null, &.{ "WAYLAND_DISPLAY=wayland-5", "SWAYSOCK=/run/user/1000/sway.sock" }, &.{running});
    // Hyprland not running, or its socket unreadable: nothing to pick.
    try expectEnvironment(null, &.{"HYPRLAND_INSTANCE_SIGNATURE=gone_1_1"}, &.{});
    // No HOME: PWD goes, it names no folder the daemon is in.
    try expectEnvironment(&.{"USER=u"}, &.{ "USER=u", "PWD=/mnt" }, &.{});
}

test "liveInstances: a runtime folder without Hyprland has none" {
    var test_dir: os.TestDir = try .init();
    defer test_dir.deinit();
    // A dead instance: its folder and lock are left, its socket is not.
    try test_dir.write("hypr/dead_1_1/hyprland.lock", "1\nwayland-1\n");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqual(@as(usize, 0), liveInstances(arena_state.allocator(), test_dir.absolute).len);
    try testing.expectEqual(@as(usize, 0), liveInstances(arena_state.allocator(), "/nonexistent-lumen").len);
    try testing.expectEqual(@as(u64, 1795804276), startedSeconds(running.signature));
    try testing.expectEqual(@as(u64, 0), startedSeconds("nounderscore"));
}

fn bindListeningSocket(path: []const u8) !linux.fd_t {
    const fd_res = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (os.unix.failed(fd_res)) |_| return error.SocketFailed;
    const fd: linux.fd_t = @intCast(fd_res);
    errdefer _ = linux.close(fd);
    var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = undefined };
    if (path.len >= addr.path.len) return error.PathTooLong;
    @memset(&addr.path, 0);
    @memcpy(addr.path[0..path.len], path);
    const socklen: linux.socklen_t = @intCast(@offsetOf(linux.sockaddr.un, "path") + path.len + 1);
    if (os.unix.failed(linux.bind(fd, @ptrCast(&addr), socklen)) != null) return error.BindFailed;
    if (os.unix.failed(linux.listen(fd, 4)) != null) return error.ListenFailed;
    return fd;
}

/// Short private temp directory under `/tmp` so Unix socket paths stay well
/// under `sun_path`'s 108-byte limit even when the repo sits in a deep path.
const ShortTestDir = struct {
    buf: [48]u8 = undefined,
    len: usize = 0,

    fn init() !ShortTestDir {
        var dir: ShortTestDir = .{};
        var attempt: usize = 0;
        while (attempt < 16) : (attempt += 1) {
            var rand: [6]u8 = undefined;
            if (os.unix.failed(linux.getrandom(&rand, rand.len, 0)) != null) return error.RandomFailed;
            const hex = std.fmt.bytesToHex(rand, .lower);
            const path_z = try std.mem.printSentinel(&dir.buf, "/tmp/lumen-se-{s}", .{hex}, 0);
            const res = linux.mkdir(path_z, 0o700);
            if (linux.errno(res) == .SUCCESS) {
                dir.len = path_z.len;
                return dir;
            }
            if (linux.errno(res) != .EXIST) return error.MkdirFailed;
        }
        return error.MkdirFailed;
    }

    fn absolute(dir: *const ShortTestDir) []const u8 {
        return dir.buf[0..dir.len];
    }

    fn deinit(dir: *ShortTestDir) void {
        std.Io.Dir.cwd().deleteTree(testing.io, dir.absolute()) catch {};
    }

    fn path(dir: *const ShortTestDir, path_buffer: []u8, name: []const u8) ![:0]u8 {
        return std.mem.printSentinel(path_buffer, "{s}/{s}", .{ dir.absolute(), name }, 0);
    }

    fn write(dir: *const ShortTestDir, name: []const u8, data: []const u8) !void {
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const file_path = try dir.path(&path_buffer, name);
        if (std.mem.findScalarLast(u8, file_path, '/')) |slash| try os.mkdirP(file_path[0..slash]);
        try os.writeFile(file_path, data);
    }

    fn mkdir(dir: *const ShortTestDir, name: []const u8) !void {
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        try os.mkdirP(try dir.path(&path_buffer, name));
    }
};

test "liveInstances rejects symlinks and accepts owned socket and hyprland.lock" {
    var test_dir: ShortTestDir = try .init();
    defer test_dir.deinit();
    try test_dir.write("target/real_1_1/hyprland.lock", "42\nwayland-7\n");
    var sock_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const target_sock = try test_dir.path(&sock_buf, "target/real_1_1/.socket.sock");
    const listen_fd = try bindListeningSocket(target_sock);
    defer _ = linux.close(listen_fd);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Symlinked `hypr` directory must be rejected.
    var target_hypr_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const target_hypr = try test_dir.path(&target_hypr_buf, "target");
    var link_hypr_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const link_hypr = try test_dir.path(&link_hypr_buf, "hypr");
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.symlink(target_hypr, link_hypr)));
    try testing.expectEqual(@as(usize, 0), liveInstances(arena, test_dir.absolute()).len);
    _ = linux.unlink(link_hypr);

    // Symlinked instance subdirectory under a real `hypr` directory must be rejected.
    try test_dir.mkdir("hypr");
    var real_sig_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const real_sig = try test_dir.path(&real_sig_buf, "target/real_1_1");
    var sym_sig_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const sym_sig = try test_dir.path(&sym_sig_buf, "hypr/sym_1_1");
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.symlink(real_sig, sym_sig)));
    try testing.expectEqual(@as(usize, 0), liveInstances(arena, test_dir.absolute()).len);

    // Owned real instance directory + owned listening socket + hyprland.lock is accepted.
    try test_dir.write("hypr/ok_1795804276_9/hyprland.lock", "42\nwayland-7\n");
    var ok_sock_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const ok_sock = try test_dir.path(&ok_sock_buf, "hypr/ok_1795804276_9/.socket.sock");
    const ok_fd = try bindListeningSocket(ok_sock);
    defer _ = linux.close(ok_fd);
    const got = liveInstances(arena, test_dir.absolute());
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqualStrings("ok_1795804276_9", got[0].signature);
    try testing.expectEqualStrings("wayland-7", got[0].wayland_display.?);
}
