//! What the other files of `os` share: a raw syscall result turned into
//! `Error`, and closing a descriptor (or all of them, on the next exec).

const std = @import("std");
const linux = std.os.linux;

pub const Error = error{
    Syscall,
    NotFound,
    Access,
    NotRegular,
    NameTooLong,
    /// A symbolic link where none is followed (O_NOFOLLOW): refused, not
    /// an I/O error.
    IsLink,
    /// The disk or the user's quota is full.
    NoSpace,
};

/// The result of a raw syscall, or the `Error` its errno stands for.
pub fn check(result: usize) Error!usize {
    return switch (linux.errno(result)) {
        .SUCCESS => result,
        .NOENT, .NOTDIR => error.NotFound,
        .ACCES, .PERM => error.Access,
        .NAMETOOLONG => error.NameTooLong,
        .LOOP => error.IsLink,
        .NOSPC, .DQUOT => error.NoSpace,
        else => error.Syscall,
    };
}

pub fn close(fd: i32) void {
    _ = linux.close(fd);
}

/// Marks every descriptor from 3 up close-on-exec, so that a program the
/// caller execs next gets only its standard streams: whatever the caller
/// inherited without O_CLOEXEC (a shell's lock, a pipe's write end whose
/// reader waits for EOF) would otherwise stay open as long as the program
/// runs. The descriptors stay usable until the exec. Raw system calls only,
/// no allocator: a forked child calls it before exec (`sandbox.zig`, the
/// client starting the daemon).
pub fn closeOnExecFrom3() void {
    const result = linux.close_range(3, -1, .{ .UNSHARE = false, .CLOEXEC = true });
    if (linux.errno(result) == .SUCCESS) return;
    // Before Linux 5.11: each open descriptor, from /proc, else every
    // number one could be.
    if (closeOnExecListed()) return;
    closeOnExecNumbered();
}

/// The lowest bound `closeOnExecNumbered` walks to, and the highest: the
/// kernel's default fs.nr_open, past which no descriptor exists.
const numbered_fds_min = 1 << 16;
const numbered_fds_max = 1 << 20;

/// `closeOnExecFrom3` without /proc: every number up to the larger of the
/// descriptor limits, and at least `numbered_fds_min`. Not the soft limit
/// alone: one lowered after a descriptor was opened leaves it open above.
fn closeOnExecNumbered() void {
    var limit: linux.rlimit = undefined;
    const limit_max: u64 = if (linux.errno(linux.getrlimit(.NOFILE, &limit)) == .SUCCESS)
        @max(limit.cur, limit.max)
    else
        0;
    const cap: i32 = @intCast(std.math.clamp(limit_max, numbered_fds_min, numbered_fds_max));
    var fd: i32 = 3;
    while (fd < cap) : (fd += 1) {
        _ = linux.fcntl(fd, linux.F.SETFD, linux.FD_CLOEXEC);
    }
}

/// `closeOnExecFrom3` through /proc/self/fd; false without /proc, or when
/// it could not be read to the end (the caller then walks every number).
fn closeOnExecListed() bool {
    const dir_result = linux.open(
        "/proc/self/fd",
        .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true },
        0,
    );
    if (linux.errno(dir_result) != .SUCCESS) return false;
    const dir_fd: i32 = @intCast(dir_result);
    defer _ = linux.close(dir_fd);
    var entries: [4096]u8 align(8) = undefined;
    while (true) {
        const read_result = linux.getdents64(dir_fd, &entries, entries.len);
        switch (linux.errno(read_result)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return false,
        }
        if (read_result == 0) return true;
        var offset: usize = 0;
        while (offset < read_result) {
            const dirent: *align(1) linux.dirent64 = @ptrCast(&entries[offset]);
            if (dirent.reclen == 0) break;
            const name_offset = offset + @offsetOf(linux.dirent64, "name");
            offset += dirent.reclen;
            const name_z: [*:0]const u8 = @ptrCast(&entries[name_offset]);
            const fd = std.fmt.parseInt(i32, std.mem.span(name_z), 10) catch continue;
            if (fd >= 3 and fd != dir_fd) {
                _ = linux.fcntl(fd, linux.F.SETFD, linux.FD_CLOEXEC);
            }
        }
    }
}

test "closeOnExecNumbered reaches a descriptor above a lowered limit" {
    var fds: [2]i32 = undefined;
    try std.testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&fds, .{})));
    defer {
        close(fds[0]);
        close(fds[1]);
    }
    // In a child: its limit and descriptors are its own.
    const fork_result = linux.fork();
    try std.testing.expectEqual(.SUCCESS, linux.errno(fork_result));
    if (fork_result == 0) {
        const high_fd = 200;
        if (linux.errno(linux.dup2(fds[1], high_fd)) != .SUCCESS) linux.exit_group(1);
        // Soft and hard limit below it: the descriptor stays open.
        const lowered: linux.rlimit = .{ .cur = 64, .max = 64 };
        if (linux.errno(linux.setrlimit(.NOFILE, &lowered)) != .SUCCESS) linux.exit_group(2);
        closeOnExecNumbered();
        const flags = linux.fcntl(high_fd, linux.F.GETFD, 0);
        linux.exit_group(if (flags & linux.FD_CLOEXEC != 0) 0 else 3);
    }
    const pid: linux.pid_t = @intCast(fork_result);
    var status: i32 = 0;
    while (linux.errno(linux.wait4(pid, &status, 0, null)) == .INTR) {}
    const status_bits: u32 = @bitCast(status);
    try std.testing.expect(linux.W.IFEXITED(status_bits));
    try std.testing.expectEqual(@as(u32, 0), linux.W.EXITSTATUS(status_bits));
}

test "closeOnExecFrom3 marks inherited descriptors, not the standard streams" {
    var fds: [2]i32 = undefined;
    try std.testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&fds, .{})));
    defer {
        close(fds[0]);
        close(fds[1]);
    }
    // In a child: the test runner's own descriptors stay as they are.
    const fork_result = linux.fork();
    try std.testing.expectEqual(.SUCCESS, linux.errno(fork_result));
    if (fork_result == 0) {
        const stdin_flags = linux.fcntl(0, linux.F.GETFD, 0);
        closeOnExecFrom3();
        var wrong: u8 = 0;
        for (fds, 0..) |fd, bit| {
            const flags = linux.fcntl(fd, linux.F.GETFD, 0);
            if (flags & linux.FD_CLOEXEC == 0) wrong |= @as(u8, 1) << @intCast(bit);
        }
        if (linux.fcntl(0, linux.F.GETFD, 0) != stdin_flags) wrong |= 4;
        linux.exit_group(wrong);
    }
    const pid: linux.pid_t = @intCast(fork_result);
    var status: i32 = 0;
    while (linux.errno(linux.wait4(pid, &status, 0, null)) == .INTR) {}
    const status_bits: u32 = @bitCast(status);
    try std.testing.expect(linux.W.IFEXITED(status_bits));
    try std.testing.expectEqual(@as(u32, 0), linux.W.EXITSTATUS(status_bits));
}
