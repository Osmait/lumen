//! `lumen`, the command a keyboard shortcut runs. It hands its arguments to
//! the running daemon over a Unix socket (src/ipc.zig) and prints the
//! answer. It loads no GTK: a GTK4 program spends ~40 ms just loading its
//! libraries, which every press of the shortcut used to pay before the
//! window could open. Static, no libc.
//!
//! With no daemon yet, it starts `lumen-gtk --daemon` apart from the
//! terminal (its own session, no standard streams) and asks it once it
//! listens. Anything it does not pass on runs lumen-gtk, the whole program,
//! next to it, with the same arguments: --daemon, --dmenu, installs,
//! mistakes (lumen-gtk prints the usage).

const std = @import("std");
const linux = std.os.linux;
const ipc = @import("ipc.zig");
const cli = @import("cli.zig");
const version = @import("build_options").version;
const os = @import("os");
const unix = os.unix;
const failed = unix.failed;
const writeAll = unix.writeAll;

/// Static buffers: the client has no allocator (no libc, nothing to free
/// before exit_group).
var request: [ipc.request_bytes_max]u8 = undefined;
/// The longest answer read; past it the rest is cut. `--stats` and `--dump`
/// answer a few KB, an extension's command at most a few hundred.
const answer_bytes_max = 8 << 20;
var answer_buffer: [answer_bytes_max]u8 = undefined;

pub fn main(init: std.process.Init.Minimal) void {
    const argv = init.args.vector;
    const envp: [*:null]const ?[*:0]const u8 = init.environ.block.slice.ptr;
    // A process can be started with no argv at all (execve with argc 0).
    const arguments = if (argv.len > 1) argv[1..] else argv[0..0];
    const only_flag: ?cli.Flag = if (arguments.len == 1)
        cli.parse(std.mem.span(arguments[0]))
    else
        null;
    // --help is answered here: it needs neither a daemon nor GTK.
    if (only_flag == .help) {
        _ = writeAll(1, cli.usage);
        linux.exit_group(0);
    }
    if (only_flag == .version) printVersion(init.environ);
    const getEnv = std.process.Environ.getPosix;
    if (getEnv(init.environ, ipc.env.runtime_dir)) |runtime_dir| {
        const app_id = getEnv(init.environ, ipc.env.app_id) orelse ipc.app_id_default;
        if (only_flag == .clip_store) {
            // wl-clipboard says when a copy is a password manager's or a clear.
            if (getEnv(init.environ, ipc.env.clipboard_state)) |state| {
                if (!ipc.keepsCopy(state)) linux.exit_group(0);
            }
            storeCopy(runtime_dir, app_id, argv, envp);
        }
        if (passable(arguments)) {
            if (encodeArguments(arguments)) |request_head| {
                switch (ask(runtime_dir, app_id, request_head)) {
                    .exited => |status| linux.exit_group(status),
                    .foreign_socket => runFull(argv, envp),
                    .no_daemon => {},
                }
                // No daemon: one is started apart from this terminal, and
                // asked once it listens. Commands that only ask a running
                // daemon do not start one (lumen-gtk says it is not running),
                // nor does a socket path too long to listen at.
                var path_buffer: [256]u8 = undefined;
                const listens = ipc.socketPath(&path_buffer, runtime_dir, app_id) != null;
                if (listens and !cli.needsDaemon(arguments)) {
                    const home = getEnv(init.environ, "HOME");
                    if (startDaemon(argv, envp, home)) |daemon_pid| {
                        const status = askStarted(runtime_dir, app_id, request_head, daemon_pid);
                        if (status) |answered| linux.exit_group(answered);
                    }
                }
            }
        }
    }
    runFull(argv, envp);
}

/// How long a daemon just started gets to open its socket. It takes well
/// under a second; past this, lumen-gtk runs here as it did before.
const daemon_start_timeout_ns = 10 * std.time.ns_per_s;
/// How often its socket is tried meanwhile.
const daemon_start_poll_us = 20 * std.time.us_per_ms;

/// Starts `lumen-gtk --daemon` in a session of its own, with its standard
/// streams on /dev/null, no other descriptor of this process and its folder
/// `home`: a daemon started from a terminal neither holds the shell nor dies
/// with it, nor keeps a lock or a pipe the caller of `lumen` left open for
/// as long as it runs. Its pid, or null when it could not be started.
fn startDaemon(
    argv: []const [*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    home: ?[]const u8,
) ?linux.pid_t {
    // Before the fork: the child only makes system calls.
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home_z: [:0]const u8 = if (home) |path|
        std.mem.printSentinel(&home_buffer, "{s}", .{path}, 0) catch "/"
    else
        "/";
    const program_name: [*:0]const u8 = if (argv.len > 0) argv[0] else "lumen";
    const daemon_argv = [_:null]?[*:0]const u8{ program_name, "--daemon" };
    const fork_result = linux.fork();
    if (failed(fork_result) != null) return null;
    if (fork_result != 0) return @intCast(fork_result);
    // The child.
    _ = linux.setsid();
    detachStdio();
    os.closeOnExecFrom3();
    if (failed(linux.chdir(home_z.ptr)) != null) _ = linux.chdir("/");
    execFull(&daemon_argv, envp);
}

/// Points stdin, stdout and stderr at /dev/null.
fn detachStdio() void {
    const open_result = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
    if (failed(open_result) != null) return;
    const null_fd: linux.fd_t = @intCast(open_result);
    for ([_]linux.fd_t{ 0, 1, 2 }) |fd| {
        if (fd != null_fd) _ = linux.dup2(null_fd, fd);
    }
    if (null_fd > 2) _ = linux.close(null_fd);
}

/// Asks the daemon `daemon_pid` just started, once its socket answers: its
/// exit status, or null when it never did (it exited, or took too long).
fn askStarted(
    runtime_dir: []const u8,
    app_id: []const u8,
    request_bytes: []const u8,
    daemon_pid: linux.pid_t,
) ?u8 {
    const deadline_ns = os.monotonicNs() + daemon_start_timeout_ns;
    while (os.monotonicNs() < deadline_ns) {
        switch (ask(runtime_dir, app_id, request_bytes)) {
            .exited => |status| return status,
            .foreign_socket => return null,
            .no_daemon => {},
        }
        // It exited: another daemon won the race (asked once more), or it
        // failed (lumen-gtk runs here and says why).
        if (exitedChild(daemon_pid)) {
            return switch (ask(runtime_dir, app_id, request_bytes)) {
                .exited => |status| status,
                .foreign_socket, .no_daemon => null,
            };
        }
        os.sleepUs(daemon_start_poll_us);
    }
    return null;
}

/// Whether child `pid` has exited (it is reaped then).
fn exitedChild(pid: linux.pid_t) bool {
    var status: i32 = 0;
    const result = linux.wait4(pid, &status, linux.W.NOHANG, null);
    if (failed(result) != null) return true;
    return result != 0;
}

/// `--clip-store`: the copy is read whole before the daemon is asked, so an
/// app slow to hand it over keeps this process waiting, not the daemon's
/// main loop. With no daemon to take it, lumen-gtk gets it as its stdin.
fn storeCopy(
    runtime_dir: []const u8,
    app_id: []const u8,
    argv: []const [*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
) noreturn {
    const head = encodeArguments(argv[1..]) orelse runFull(argv, envp);
    const copy_buffer = request[head.len..];
    const copy_bytes = readCopy(0, copy_buffer, copy_wait_ns) catch |err| {
        // An app that never closes the pipe would leave one of these
        // processes behind per copy, for the rest of the session.
        if (err == error.Timeout) _ = writeAll(2, "lumen: the copy did not arrive in time; not kept\n");
        linux.exit_group(1);
    };
    // A copy too large to keep is dropped here, as lumen-gtk would.
    if (copy_bytes == copy_buffer.len) linux.exit_group(0);
    const request_bytes = request[0 .. head.len + copy_bytes];
    // A daemon whose main loop is held (its first registry load, a slow
    // reload) takes no connection until it is done, and a burst of copies
    // fills its backlog meanwhile: the copy waits for it rather than being
    // lost, as a command typed then would not.
    const deadline_ns = os.monotonicNs() + busy_wait_ns;
    while (true) {
        switch (exchange(runtime_dir, app_id, request_bytes)) {
            .answered => |answer| linux.exit_group(report(answer)),
            .busy => {
                if (os.monotonicNs() >= deadline_ns) {
                    linux.exit_group(report(failedAnswer(not_answering)));
                }
                os.sleepUs(busy_retry_us);
            },
            .no_daemon, .foreign_socket => break,
        }
    }
    stdinFrom(copy_buffer[0..copy_bytes]);
    runFull(argv, envp);
}

/// Reads the copy on `fd` until end of input or `buffer` is full, waiting
/// `wait_ns` at most in all.
fn readCopy(fd: linux.fd_t, buffer: []u8, wait_ns: u64) unix.ReadError!usize {
    return unix.readAll(fd, buffer, os.monotonicNs() + wait_ns);
}

/// How long `--clip-store` waits for the copy itself: generous, since an
/// app may be slow to hand over a large one, but not forever.
const copy_wait_ns = 30 * std.time.ns_per_s;
/// How long `--clip-store` keeps trying a daemon too busy to take it.
const busy_wait_ns = 10 * std.time.ns_per_s;
/// The pause between those tries (each one tries for ~50 ms itself).
const busy_retry_us = 100 * std.time.us_per_ms;

/// Makes `bytes` this process's stdin (a memfd: a pipe would need a reader
/// before it could hold them all), for the program it execs next.
fn stdinFrom(bytes: []const u8) void {
    if (!memfdStdin(bytes)) {
        _ = writeAll(2, "lumen: cannot hand the copy over to lumen-gtk\n");
        linux.exit_group(1);
    }
}

fn memfdStdin(bytes: []const u8) bool {
    const memfd_result = linux.memfd_create("lumen-copy", linux.MFD.CLOEXEC);
    if (failed(memfd_result) != null) return false;
    const fd: linux.fd_t = @intCast(memfd_result);
    if (!writeAll(fd, bytes) or failed(linux.lseek(fd, 0, linux.SEEK.SET)) != null) {
        _ = linux.close(fd);
        return false;
    }
    // With stdin closed the memfd is fd 0 itself: dup2 would do nothing and
    // leave it close-on-exec, so the next program would start without it.
    if (fd == 0) return failed(linux.fcntl(0, linux.F.SETFD, 0)) == null;
    // dup2 gives fd 0 without close-on-exec; the memfd's own fd closes.
    defer _ = linux.close(fd);
    return failed(linux.dup2(fd, 0)) == null;
}

/// The request head for `arguments`, in `request`; null when they do not
/// fit.
fn encodeArguments(arguments: []const [*:0]const u8) ?[]const u8 {
    var spans: [ipc.arguments_max][]const u8 = undefined;
    if (arguments.len > spans.len) return null;
    for (arguments, spans[0..arguments.len]) |argument, *span| span.* = std.mem.span(argument);
    return ipc.encode(&request, spans[0..arguments.len]);
}

/// Every flag one the daemon's socket takes, with its value.
fn passable(arguments: []const [*:0]const u8) bool {
    var argument_index: usize = 0;
    while (argument_index < arguments.len) : (argument_index += 1) {
        const flag = cli.parse(std.mem.span(arguments[argument_index])) orelse return false;
        const spec = cli.specs.get(flag);
        if (!spec.socket) return false;
        if (spec.value == .required) {
            if (argument_index + 1 == arguments.len) return false;
            argument_index += 1;
            if (flag == .view and !cli.validView(std.mem.span(arguments[argument_index]))) {
                return false;
            }
        }
    }
    return true;
}

const Exchange = union(enum) {
    answered: ipc.Answer,
    no_daemon,
    foreign_socket,
    /// Alive but taking no connection: its backlog stayed full.
    busy,
};

const Ask = union(enum) {
    exited: u8,
    no_daemon,
    foreign_socket,
};

/// Its own version, then the running daemon's: after an update the daemon
/// started before it still runs the old one until it is restarted.
fn printVersion(environ: std.process.Environ) noreturn {
    _ = writeAll(1, "lumen " ++ version ++ "\n");
    const getEnv = std.process.Environ.getPosix;
    const runtime_dir = getEnv(environ, ipc.env.runtime_dir) orelse linux.exit_group(0);
    const app_id = getEnv(environ, ipc.env.app_id) orelse ipc.app_id_default;
    const request_head = encodeArguments(&.{"--version"}) orelse linux.exit_group(0);
    const answer = switch (exchange(runtime_dir, app_id, request_head)) {
        .answered => |ans| ans,
        .busy => failedAnswer(not_answering),
        .no_daemon, .foreign_socket => linux.exit_group(0),
    };
    const theirs = std.mem.trim(u8, answer.stdout, " \n");
    const restart = "restart it: lumen --quit; lumen --daemon\n";
    if (answer.status == 2) {
        // A daemon from before 0.1.0 does not know the option and returns usage status 2.
        _ = writeAll(2, "lumen: the running daemon is older; " ++ restart);
        linux.exit_group(0);
    }
    if (answer.status != 0) {
        _ = writeAll(2, answer.stderr);
        linux.exit_group(answer.status);
    }
    _ = writeAll(1, "daemon ");
    _ = writeAll(1, theirs);
    _ = writeAll(1, "\n");
    if (!std.mem.eql(u8, theirs, version)) {
        _ = writeAll(2, "lumen: the daemon runs another version; " ++ restart);
    }
    linux.exit_group(0);
}

/// The daemon's exit status, or why there was no daemon of ours to ask.
/// One alive but hung is neither waited for nor replaced by lumen-gtk.
fn ask(runtime_dir: []const u8, app_id: []const u8, request_bytes: []const u8) Ask {
    return switch (exchange(runtime_dir, app_id, request_bytes)) {
        .answered => |answer| .{ .exited = report(answer) },
        .busy => .{ .exited = report(failedAnswer(not_answering)) },
        .no_daemon => .no_daemon,
        .foreign_socket => .foreign_socket,
    };
}

/// Prints what the daemon printed to this process's stdout and stderr (a
/// write that fails there has nobody to tell); its exit status.
fn report(answer: ipc.Answer) u8 {
    _ = writeAll(1, answer.stdout);
    _ = writeAll(2, answer.stderr);
    return answer.status;
}

/// Sends a request (src/ipc.zig) to the daemon and returns its answer, in
/// `answer_buffer`. Distinguishes an untrusted socket from absent daemon so
/// the caller does not fork/poll 500 times on another user's socket.
fn exchange(runtime_dir: []const u8, app_id: []const u8, request_bytes: []const u8) Exchange {
    var path_buffer: [256]u8 = undefined;
    const path = ipc.socketPath(&path_buffer, runtime_dir, app_id) orelse return .no_daemon;
    const fd = switch (unix.open(path, .{})) {
        .fd => |fd| fd,
        .none => return .no_daemon,
        .busy => return .busy,
    };
    // Our own daemon only: in a runtime folder others can write to, someone
    // else's socket would get the arguments and the copy.
    if (unix.peerUid(fd) != linux.getuid()) {
        _ = linux.close(fd);
        _ = writeAll(2, "lumen: the daemon's socket belongs to another user; not using it\n");
        return .foreign_socket;
    }
    // From here on there is no going back to lumen-gtk: the daemon may act
    // on what it gets. A daemon that stops reading fails the send in time.
    setSendTimeout(fd, answer_timeout_s);
    if (!unix.sendAll(fd, request_bytes)) {
        _ = linux.close(fd);
        return .{ .answered = failedAnswer("lumen: the daemon closed the connection\n") };
    }
    // The daemon reads the request until this end; without it, both would
    // wait for each other forever.
    if (failed(linux.shutdown(fd, linux.SHUT.WR)) != null) {
        _ = linux.close(fd);
        return .{ .answered = failedAnswer("lumen: cannot finish the request to the daemon\n") };
    }
    // The daemon answers on its main loop, at once for every command the
    // socket takes; one that has not after this long is hung.
    const deadline_ns = os.monotonicNs() + answer_timeout_s * std.time.ns_per_s;
    const answer_bytes = unix.readAll(fd, &answer_buffer, deadline_ns) catch |err| {
        _ = linux.close(fd);
        return .{ .answered = switch (err) {
            error.Timeout => failedAnswer(not_answering),
            error.Syscall => failedAnswer("lumen: no answer from the daemon\n"),
        } };
    };
    _ = linux.close(fd);
    if (answer_bytes < ipc.answer_header_bytes) {
        return .{ .answered = failedAnswer("lumen: no answer from the daemon\n") };
    }
    return .{
        .answered = ipc.parseAnswer(answer_buffer[0..answer_bytes]) orelse
            failedAnswer("lumen: a truncated answer from the daemon\n"),
    };
}

/// How long a request may take to send, and its answer to come.
const answer_timeout_s = 30;
const not_answering = "lumen: the daemon is not answering\n";

/// Sends on `fd` fail (EAGAIN) after `seconds` without progress.
fn setSendTimeout(fd: linux.fd_t, seconds: i64) void {
    const timeout: linux.timeval = .{ .sec = seconds, .usec = 0 };
    _ = linux.setsockopt(
        fd,
        linux.SOL.SOCKET,
        linux.SO.SNDTIMEO,
        std.mem.asBytes(&timeout),
        @sizeOf(linux.timeval),
    );
}

fn failedAnswer(message: []const u8) ipc.Answer {
    return .{ .status = 1, .stdout = "", .stderr = message };
}

/// lumen-gtk beside this file, else on PATH.
fn runFull(argv: []const [*:0]const u8, envp: [*:null]const ?[*:0]const u8) noreturn {
    // The process's own argv ends with a null.
    execFull(@ptrCast(argv.ptr), envp);
}

/// lumen-gtk beside this file, else on PATH, with `argv_terminated`.
fn execFull(
    argv_terminated: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
) noreturn {
    var self_path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var candidate_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    // An execve that returns failed: the next place is tried.
    const self_path_bytes = linux.readlink(
        "/proc/self/exe",
        &self_path_buffer,
        self_path_buffer.len,
    );
    if (failed(self_path_bytes) == null and self_path_bytes < self_path_buffer.len) {
        const self_path = self_path_buffer[0..self_path_bytes];
        const self_dir = std.Io.Dir.path.dirname(self_path) orelse "/";
        const format = "{s}/lumen-gtk";
        if (std.mem.printSentinel(&candidate_buffer, format, .{self_dir}, 0)) |candidate| {
            _ = linux.execve(candidate.ptr, argv_terminated, envp);
        } else |_| {}
    }
    var env_index: usize = 0;
    while (envp[env_index]) |env_entry_terminated| : (env_index += 1) {
        const env_entry = std.mem.span(env_entry_terminated);
        if (!std.mem.startsWith(u8, env_entry, "PATH=")) continue;
        var path_dirs = std.mem.tokenizeScalar(u8, env_entry["PATH=".len..], ':');
        while (path_dirs.next()) |path_dir| {
            const format = "{s}/lumen-gtk";
            const print = std.mem.printSentinel;
            const candidate = print(&candidate_buffer, format, .{path_dir}, 0) catch continue;
            _ = linux.execve(candidate.ptr, argv_terminated, envp);
        }
    }
    _ = writeAll(2, "lumen: cannot find lumen-gtk (it is installed beside lumen)\n");
    linux.exit_group(exit_command_not_found);
}

/// The shell's status for a program it cannot find.
const exit_command_not_found = 127;

test "what goes over the socket" {
    const ok = [_][*:0]const u8{ "--view", "clipboard", "--query", "" };
    try std.testing.expect(passable(&ok));
    try std.testing.expect(passable(&.{}));
    try std.testing.expect(!passable(&.{"--daemon"}));
    try std.testing.expect(!passable(&.{ "--dmenu", "--prompt", "x" }));
    try std.testing.expect(!passable(&.{"--view"}));
    try std.testing.expect(passable(&.{ "--view", "choose" }));
    try std.testing.expect(!passable(&.{ "--view", "typo" }));
    try std.testing.expect(!passable(&.{ "--view", "ext" }));
    try std.testing.expect(!passable(&.{ "--install", "https://example.com/x.git" }));
    try std.testing.expectEqual(cli.Flag.clip_store, cli.parse("--clip-store").?);
}

test "a copy whose pipe never closes is given up, not waited for forever" {
    var fds: [2]linux.fd_t = undefined;
    try std.testing.expect(failed(linux.pipe2(&fds, .{ .CLOEXEC = true })) == null);
    defer _ = linux.close(fds[0]);
    defer _ = linux.close(fds[1]);
    try std.testing.expect(writeAll(fds[1], "half a copy"));
    var buffer: [64]u8 = undefined;
    const start_ns = os.monotonicNs();
    try std.testing.expectError(
        error.Timeout,
        readCopy(fds[0], &buffer, 50 * std.time.ns_per_ms),
    );
    try std.testing.expect(os.monotonicNs() - start_ns < std.time.ns_per_s);

    // The rest arrives and the pipe closes in time: read up to the end.
    try std.testing.expect(writeAll(fds[1], "the rest"));
    _ = linux.close(fds[1]);
    fds[1] = -1;
    const copy_len = try readCopy(fds[0], &buffer, std.time.ns_per_s);
    try std.testing.expectEqualStrings("the rest", buffer[0..copy_len]);
}
