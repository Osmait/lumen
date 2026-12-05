//! The daemon's end of the socket `lumen` talks to (src/ipc.zig): a Unix
//! socket in $XDG_RUNTIME_DIR/lumen, owner-only, watched by the GTK main
//! loop. Each connection is one request, read whole (the client shuts its
//! side when done), answered, closed.
//!
//! Nothing here waits on a client: a connection is read as its bytes arrive
//! and answered as fast as the client takes it, each within a deadline, so
//! a slow or stuck client costs a buffer, never the window.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;
const glib = @import("glib");
const ipc = @import("../ipc.zig");
const os = @import("os");
const failed = os.unix.failed;

const log = std.log.scoped(.ipc);

/// Runs a request: `args` without the program name, `payload` what came
/// after them. Writes what goes to stdout and stderr; returns the status.
pub const Handler = *const fn (
    args: []const [:0]const u8,
    payload: []const u8,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
) u8;

/// The listening socket and its connections. One per daemon, reached from
/// GLib callbacks; main thread only.
const Server = struct {
    listen_fd: linux.fd_t = -1,
    accepting: Accepting = .paused,
    path_buffer: [256]u8 = undefined,
    path: [:0]const u8 = "",
    /// The socket's file name, in `path`.
    socket_name: [:0]const u8 = "",
    /// The socket's folder, checked owner-only (`listenIn`), while listening.
    folder_fd: linux.fd_t = -1,
    /// The instance's lock (`lockInstance`), held while listening.
    lock_fd: linux.fd_t = -1,
    handler: ?Handler = null,
    gpa: ?std.mem.Allocator = null,
    connections_open: usize = 0,
    /// The inode of the socket this daemon bound: `stop` removes the file
    /// only while it is still that one.
    socket_inode: u64 = 0,
    /// The connections open, so a shutdown can end them; null slots free.
    connections: [connections_max]?*Connection = @splat(null),

    /// What brings the listening socket's watch back.
    const Accepting = union(enum) {
        /// Not watched: before listening starts, after it stops, or at
        /// `connections_max` until a connection ends (`Connection.close`).
        paused,
        /// Watched for connections: the GLib source.
        watching: glib.loop.Source,
        /// Out of descriptors: the GLib timer that watches it again.
        backing_off: glib.loop.Source,
    };

    fn listening(listener: *const Server) bool {
        return listener.listen_fd >= 0;
    }
};

/// The daemon listens on one socket, so there is one server. GLib's watch
/// callbacks reach it here; main thread only.
var server: Server = .{};

pub const ListenError = error{
    /// $XDG_RUNTIME_DIR is not set.
    NoRuntimeDir,
    /// The socket's folder or path does not fit (a sockaddr_un holds 108
    /// bytes).
    PathTooLong,
    /// The socket's folder is a link, someone else's, or open to others.
    FolderNotPrivate,
    Socket,
    /// Another daemon holds the instance's lock or answers at the socket's
    /// path (without D-Bus every instance is the primary one): its socket
    /// is left alone.
    InUse,
    /// The instance's lock file could not be opened or locked.
    Lock,
    Bind,
    Listen,
};

/// Listens on $XDG_RUNTIME_DIR/lumen/<app_id>.sock. Returns `error.InUse`
/// when another daemon already holds the instance lock or answers at the
/// socket (so a second instance started without D-Bus can exit instead of
/// running as an unreachable ghost, MYP-732). Any other failure is logged
/// and swallowed so the daemon can still run over D-Bus.
pub fn start(
    allocator: std.mem.Allocator,
    app_id: []const u8,
    handler: Handler,
) error{InUse}!void {
    os.assertMainThread();
    const runtime_dir = glib.env.get(ipc.env.runtime_dir) orelse "";
    listenIn(allocator, runtime_dir, app_id, handler) catch |err| switch (err) {
        error.InUse => return error.InUse,
        else => log.warn("no socket ({t}): `lumen` goes through lumen-gtk, slower", .{err}),
    };
}

/// `start` in `runtime_dir` (the tests pass a folder of their own): the
/// socket's folder made and checked, the instance's lock taken, then the
/// socket. What is done in the folder after the check goes through its
/// descriptor, except the bind, which only takes a path.
fn listenIn(
    allocator: std.mem.Allocator,
    runtime_dir: []const u8,
    app_id: []const u8,
    handler: Handler,
) ListenError!void {
    os.assertMainThread();
    assert(!server.listening());
    if (runtime_dir.len == 0) return error.NoRuntimeDir;
    var dir_buffer: [256]u8 = undefined;
    const dir = ipc.folderPath(&dir_buffer, runtime_dir) orelse return error.PathTooLong;
    // A folder that could not be made fails the check below.
    os.mkdirP(dir) catch |err| log.warn("{s}: {t}", .{ dir, err });
    const folder_fd = os.openPrivateDir(dir.ptr) orelse {
        log.warn("{s} is not a folder of ours alone", .{dir});
        return error.FolderNotPrivate;
    };
    errdefer _ = linux.close(folder_fd);
    const socket_path = ipc.socketPath(&server.path_buffer, runtime_dir, app_id) orelse {
        return error.PathTooLong;
    };
    // The socket's name in its folder: what follows the folder's path.
    assert(std.mem.startsWith(u8, socket_path, dir));
    assert(socket_path[dir.len] == '/');
    const socket_name = socket_path[dir.len + 1 ..];
    const lock_fd = try lockInstance(folder_fd, app_id);
    errdefer _ = linux.close(lock_fd);
    server.listen_fd = try listenAt(folder_fd, socket_path, socket_name);
    server.folder_fd = folder_fd;
    server.lock_fd = lock_fd;
    server.path = socket_path;
    server.socket_name = socket_name;
    server.handler = handler;
    server.gpa = allocator;
    watchSocket();
}

/// flock(2)'s operations (sys/file.h).
const lock_exclusive = 2;
const lock_nonblocking = 4;

/// `<app_id>.lock` in the socket's folder (`folder_fd`), open and locked:
/// held while the daemon listens, and by the kernel no longer once it
/// exits, a crash included. Without a session bus every instance is the
/// primary one and gets to `listenAt`: two started at once (the shortcut
/// pressed twice at login) would both find no daemon at the socket, and
/// the second would remove the first one's to bind its own, leaving that
/// one alive but out of reach. With the lock the second stops here.
fn lockInstance(folder_fd: linux.fd_t, app_id: []const u8) ListenError!linux.fd_t {
    var name_buffer: [256]u8 = undefined;
    const name = std.mem.printSentinel(&name_buffer, "{s}.lock", .{app_id}, 0) catch {
        return error.PathTooLong;
    };
    const flags: linux.O = .{
        .ACCMODE = .RDWR,
        .CREAT = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
        .NOCTTY = true,
    };
    const open_result = linux.openat(folder_fd, name.ptr, flags, 0o600);
    if (failed(open_result)) |errno| {
        log.warn("{s}: {t}", .{ name, errno });
        return error.Lock;
    }
    const fd: linux.fd_t = @intCast(open_result);
    errdefer _ = linux.close(fd);
    while (true) {
        const errno = failed(linux.flock(fd, lock_exclusive | lock_nonblocking)) orelse
            return fd;
        switch (errno) {
            .INTR => continue,
            // EWOULDBLOCK.
            .AGAIN => {
                log.warn("another Lumen daemon holds {s}: it listens, or is about to", .{name});
                return error.InUse;
            },
            else => {
                log.warn("{s}: {t}", .{ name, errno });
                return error.Lock;
            },
        }
    }
}

/// A non-blocking socket listening at `socket_path`, the file
/// `socket_name` in the folder `folder_fd`, owner-only.
fn listenAt(
    folder_fd: linux.fd_t,
    socket_path: [:0]const u8,
    socket_name: [:0]const u8,
) ListenError!linux.fd_t {
    const socket_result = linux.socket(
        linux.AF.UNIX,
        linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK,
        0,
    );
    if (failed(socket_result)) |errno| {
        log.warn("socket: {t}", .{errno});
        return error.Socket;
    }
    const fd: linux.fd_t = @intCast(socket_result);
    errdefer _ = linux.close(fd);
    // A socket left by a daemon that crashed is removed; one a live daemon
    // answers on is not: a daemon from before the lock (`lockInstance`)
    // does not take it. One that cannot be removed makes the bind below
    // fail, and that is logged. One that hangs with its backlog full is
    // alive too: it is not waited for, nor taken over.
    switch (os.unix.open(socket_path, .{})) {
        .fd => |live_fd| {
            _ = linux.close(live_fd);
            log.warn("{s}: another Lumen daemon answers there", .{socket_path});
            return error.InUse;
        },
        .busy => {
            log.warn("{s}: another Lumen daemon listens there, not answering", .{socket_path});
            return error.InUse;
        },
        .none => {},
    }
    _ = linux.unlinkat(folder_fd, socket_name.ptr, 0);
    var address: linux.sockaddr.un = .{ .path = @splat(0) };
    @memcpy(address.path[0..socket_path.len], socket_path);
    if (failed(linux.bind(fd, @ptrCast(&address), @sizeOf(linux.sockaddr.un)))) |errno| {
        log.warn("bind {s}: {t}", .{ socket_path, errno });
        return error.Bind;
    }
    if (failed(linux.listen(fd, connections_max))) |errno| {
        log.warn("listen {s}: {t}", .{ socket_path, errno });
        return error.Listen;
    }
    // The folder is owner-only already: a chmod that fails leaves the
    // socket no more open than that, so it is only logged.
    if (failed(linux.fchmodat(folder_fd, socket_name.ptr, 0o600))) |errno| {
        log.warn("could not make {s} owner-only: {t}", .{ socket_path, errno });
    }
    server.socket_inode = inodeAt(folder_fd, socket_name);
    return fd;
}

/// The inode of the file `name` in the folder `folder_fd` (not followed
/// when a link), 0 when there is none.
fn inodeAt(folder_fd: linux.fd_t, name: [:0]const u8) u64 {
    var stx: linux.Statx = undefined;
    const flags = linux.AT.SYMLINK_NOFOLLOW;
    const result = linux.statx(folder_fd, name.ptr, flags, .{ .INO = true }, &stx);
    return if (failed(result) == null) stx.ino else 0;
}

/// Stops listening (`stop`) and ends the connections still open: an answer
/// not sent yet gets one last try, without waiting. Main thread only.
pub fn shutdown() void {
    os.assertMainThread();
    stop();
    for (server.connections) |slot| {
        const connection = slot orelse continue;
        if (connection.phase == .answer) connection.sendWithoutWaiting();
        connection.close();
    }
    assert(server.connections_open == 0);
}

/// Closes the socket, removes its file and lets go of the instance's lock;
/// the connections still open end on their own. Safe to call when not
/// listening.
pub fn stop() void {
    os.assertMainThread();
    if (!server.listening()) return;
    switch (server.accepting) {
        .paused => {},
        .watching, .backing_off => |*source| source.cancel(),
    }
    server.accepting = .paused;
    _ = linux.close(server.listen_fd);
    server.listen_fd = -1;
    // Another daemon's socket at the same path since (it removed ours
    // first) stays.
    if (inodeAt(server.folder_fd, server.socket_name) == server.socket_inode) {
        _ = linux.unlinkat(server.folder_fd, server.socket_name.ptr, 0);
    }
    // Once the socket is gone: the daemon that takes the lock next finds
    // nothing of this one's at the path.
    _ = linux.close(server.lock_fd);
    server.lock_fd = -1;
    _ = linux.close(server.folder_fd);
    server.folder_fd = -1;
}

/// Whether `dir` is a real folder (not a link to one), ours, and owner-only;
/// one that is ours but open to others is made owner-only. In a runtime
/// folder others can write to, someone else's would let them replace the
/// socket with theirs.
fn isPrivateDir(dir: [:0]const u8) bool {
    return os.ensurePrivateDir(dir.ptr);
}

/// Connections taken per turn of the main loop: the rest wait for the
/// next, so a flood of them cannot hold the window.
const accepts_max = 16;
/// How much more room a connection's buffer gets each time it fills, up to
/// ipc.request_bytes_max.
const read_chunk_bytes = 64 << 10;

comptime {
    std.debug.assert(read_chunk_bytes <= ipc.request_bytes_max);
}
/// Connections open at once; past it the socket is left alone until one
/// ends (each may hold a request up to ipc.request_bytes_max). Also the
/// listen backlog.
const connections_max = 16;
/// How long a client has to send its request, and again to take the answer.
const client_timeout_ms = 10_000;
/// Out of descriptors: how long to wait before accepting again.
const backoff_ms = 500;

fn watchSocket() void {
    assert(server.listening());
    assert(server.accepting == .paused);
    const source = glib.loop.addUnixFdVoid(server.listen_fd, .{ .in = true }, acceptCallback);
    server.accepting = .{ .watching = source };
}

fn acceptCallback(fd: i32, _: glib.loop.IoMask) glib.loop.Control {
    assert(server.accepting == .watching);
    for (0..accepts_max) |_| {
        if (server.connections_open == connections_max) return pauseUntilRoom();
        const accepted = linux.accept4(fd, null, null, linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK);
        if (failed(accepted)) |errno| switch (errno) {
            // The connection stays queued and the socket readable: watching
            // it now would wake the main loop again at once, forever.
            .MFILE, .NFILE, .NOBUFS, .NOMEM => {
                log.warn("cannot accept a connection: {t}", .{errno});
                return backOff();
            },
            else => break,
        };
        Connection.open(@intCast(accepted));
    }
    return .keep;
}

/// Stops watching the socket until a connection ends. Returns what removes
/// the socket's current watch.
fn pauseUntilRoom() glib.loop.Control {
    server.accepting = .paused;
    return .stop;
}

/// Stops watching the socket for `backoff_ms`. Returns what removes the
/// socket's current watch.
fn backOff() glib.loop.Control {
    server.accepting = .{
        .backing_off = glib.loop.addTimeoutVoid(backoff_ms, backOffCallback),
    };
    return .stop;
}

fn backOffCallback() glib.loop.Control {
    assert(server.accepting == .backing_off);
    // The source ends with this call: watchSocket must see it gone.
    server.accepting = .paused;
    watchSocket();
    return .stop;
}

/// One client: its request as it arrives, then the answer as it leaves.
const Connection = struct {
    fd: linux.fd_t,
    phase: enum { request, answer } = .request,
    /// The request, then the answer.
    bytes: std.ArrayList(u8) = .empty,
    sent: usize = 0,
    watch: glib.loop.Source = .{},
    timer: glib.loop.Source = .{},

    const ReadOutcome = enum { more, done, failed };

    fn open(fd: linux.fd_t) void {
        // Only our own user (the folder is owner-only already).
        if (os.unix.peerUid(fd) != linux.getuid()) {
            log.warn("refused a connection from another user", .{});
            _ = linux.close(fd);
            return;
        }
        const self = server.gpa.?.create(Connection) catch {
            log.warn("out of memory: a connection refused", .{});
            _ = linux.close(fd);
            return;
        };
        self.* = .{ .fd = fd };
        // Accepting pauses at connections_max: a slot is always free.
        const slot = for (&server.connections) |*slot| {
            if (slot.* == null) break slot;
        } else unreachable;
        slot.* = self;
        server.connections_open += 1;
        assert(server.connections_open <= connections_max);
        self.watch = glib.loop.addUnixFd(fd, .{ .in = true }, Connection, self, readableCallback);
        self.timer = glib.loop.addTimeout(client_timeout_ms, Connection, self, timeoutCallback);
    }

    /// Ends the connection, from anywhere, its own callbacks included (a
    /// source removed while it runs is safe in GLib).
    fn close(self: *Connection) void {
        self.watch.cancel();
        self.timer.cancel();
        _ = linux.close(self.fd);
        self.bytes.deinit(server.gpa.?);
        for (&server.connections) |*slot| {
            if (slot.* == self) slot.* = null;
        }
        server.gpa.?.destroy(self);
        assert(server.connections_open > 0);
        server.connections_open -= 1;
        // Paused at connections_max: there is room again.
        if (server.listening() and server.accepting == .paused) watchSocket();
    }

    fn readableCallback(_: i32, _: glib.loop.IoMask, self: *Connection) glib.loop.Control {
        switch (self.read()) {
            .more => return .keep,
            .failed => self.close(),
            .done => self.answer(),
        }
        return .stop;
    }

    fn writableCallback(_: i32, _: glib.loop.IoMask, self: *Connection) glib.loop.Control {
        self.flush();
        return .keep;
    }

    fn timeoutCallback(self: *Connection) glib.loop.Control {
        log.warn("dropped a client too slow to {s}", .{switch (self.phase) {
            .request => "send its request",
            .answer => "take the answer",
        }});
        self.timer.clear();
        self.close();
        return .stop;
    }

    /// Reads what the client has sent so far; done at the end of its input
    /// or when the buffer is full (the client sends no more than that).
    fn read(self: *Connection) ReadOutcome {
        while (self.bytes.items.len < ipc.request_bytes_max) {
            const room_left = ipc.request_bytes_max - self.bytes.items.len;
            self.bytes.ensureUnusedCapacity(
                server.gpa.?,
                @min(read_chunk_bytes, room_left),
            ) catch return .failed;
            const spare = self.bytes.unusedCapacitySlice();
            const room = @min(spare.len, room_left);
            const bytes_read = linux.read(self.fd, spare.ptr, room);
            if (failed(bytes_read)) |errno| switch (errno) {
                .AGAIN => return .more,
                .INTR => continue,
                else => {
                    log.warn("dropped a request: {t}", .{errno});
                    return .failed;
                },
            };
            if (bytes_read == 0) return self.endOfInput();
            self.bytes.items.len += bytes_read;
        }
        // Buffer full: probe for EOF rather than truncating oversized requests.
        while (true) {
            var extra: [1]u8 = undefined;
            const bytes_read = linux.read(self.fd, &extra, extra.len);
            if (failed(bytes_read)) |errno| switch (errno) {
                .AGAIN => return .more,
                .INTR => continue,
                else => {
                    log.warn("dropped a request: {t}", .{errno});
                    return .failed;
                },
            };
            if (bytes_read == 0) return self.endOfInput();
            log.warn("dropped a request over {d} bytes", .{ipc.request_bytes_max});
            return .failed;
        }
    }

    /// At the end of the client's input: whether the request is whole. The
    /// request carries no length (src/ipc.zig): a client ends it with
    /// shutdown(SHUT_WR) and waits on for the answer, while one that died
    /// or gave up partway (Ctrl-C, the OOM killer, its send timeout) has
    /// closed its socket, both directions at once. What that one sent is
    /// cut short: a copy that must not reach the history.
    fn endOfInput(self: *Connection) ReadOutcome {
        var poll_fds = [1]linux.pollfd{.{ .fd = self.fd, .events = 0, .revents = 0 }};
        while (true) {
            const result = linux.poll(&poll_fds, poll_fds.len, 0);
            if (failed(result)) |errno| switch (errno) {
                .INTR => continue,
                else => {
                    log.warn("dropped a request: poll: {t}", .{errno});
                    return .failed;
                },
            };
            break;
        }
        if (poll_fds[0].revents & linux.POLL.HUP != 0) {
            log.warn("dropped a request its client left before finishing", .{});
            return .failed;
        }
        return .done;
    }

    /// Runs the request and starts sending the answer.
    fn answer(self: *Connection) void {
        self.watch.cancel();
        self.timer.cancel();
        self.phase = .answer;
        const request = ipc.parse(self.bytes.items) orelse {
            log.warn("dropped a malformed request", .{});
            return self.close();
        };

        var arena_state: std.heap.ArenaAllocator = .init(server.gpa.?);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const arguments_count = request.arguments_count;
        const arguments = arena.alloc([:0]const u8, arguments_count) catch return self.close();
        for (request.arguments[0..arguments_count], arguments) |argument, *argument_z| {
            argument_z.* = arena.dupeSentinel(u8, argument, 0) catch return self.close();
        }
        var stdout: std.Io.Writer.Allocating = .init(arena);
        var stderr: std.Io.Writer.Allocating = .init(arena);
        const status = server.handler.?(arguments, request.payload, &stdout.writer, &stderr.writer);

        // The request is done with: the buffer takes the answer.
        self.bytes.clearRetainingCapacity();
        const stdout_len = std.math.cast(u32, stdout.written().len) orelse {
            log.warn("an answer over 4 GiB, dropped", .{});
            return self.close();
        };
        const header = ipc.encodeAnswerHeader(status, stdout_len);
        self.bytes.appendSlice(server.gpa.?, &header) catch return self.close();
        self.bytes.appendSlice(server.gpa.?, stdout.written()) catch return self.close();
        self.bytes.appendSlice(server.gpa.?, stderr.written()) catch return self.close();
        self.flush();
    }

    /// Sends what the client takes now, and the rest when it can take more;
    /// closes once all is sent.
    fn flush(self: *Connection) void {
        while (self.sent < self.bytes.items.len) {
            const bytes_sent = os.unix.send(self.fd, self.bytes.items[self.sent..]);
            if (failed(bytes_sent)) |errno| switch (errno) {
                .INTR => continue,
                .AGAIN => return self.watchWritable(),
                // The client has gone (EPIPE, or Ctrl-C): nothing to answer.
                else => {
                    log.debug("the client left before its answer: {t}", .{errno});
                    return self.close();
                },
            };
            self.sent += bytes_sent;
        }
        assert(self.sent == self.bytes.items.len);
        self.close();
    }

    /// What of the answer the socket takes right now; the rest is dropped.
    fn sendWithoutWaiting(self: *Connection) void {
        while (self.sent < self.bytes.items.len) {
            const bytes_sent = os.unix.send(self.fd, self.bytes.items[self.sent..]);
            if (failed(bytes_sent)) |errno| switch (errno) {
                .INTR => continue,
                else => return,
            };
            self.sent += bytes_sent;
        }
    }

    /// The client takes no more for now: `flush` again once it can. The
    /// first time only; the deadline covers the whole answer.
    fn watchWritable(self: *Connection) void {
        assert(self.phase == .answer);
        if (self.watch.active()) return;
        self.watch = glib.loop.addUnixFd(self.fd, .{ .out = true }, Connection, self, writableCallback);
        self.timer = glib.loop.addTimeout(client_timeout_ms, Connection, self, timeoutCallback);
    }
};

const testing = std.testing;

test "the socket's folder must be ours alone" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var root_buffer: [256]u8 = undefined;
    const root = try os.tmpDirPath(&tmp_dir, &root_buffer);
    var path_buffer: [512]u8 = undefined;

    // Ours but open to others: made owner-only.
    const open_dir = try std.mem.printSentinel(&path_buffer, "{s}/open", .{root}, 0);
    try testing.expect(failed(linux.mkdir(open_dir, 0o755)) == null);
    try testing.expect(failed(linux.chmod(open_dir, 0o755)) == null);
    try testing.expect(isPrivateDir(open_dir));
    var stx: linux.Statx = undefined;
    try testing.expect(failed(linux.statx(
        linux.AT.FDCWD,
        open_dir,
        0,
        .{ .MODE = true },
        &stx,
    )) == null);
    try testing.expectEqual(@as(u16, 0o700), stx.mode & 0o777);

    // A link, even to a folder of ours: where it points can change.
    var link_buffer: [512]u8 = undefined;
    const link = try std.mem.printSentinel(&link_buffer, "{s}/link", .{root}, 0);
    try testing.expect(failed(linux.symlink("open", link)) == null);
    try testing.expect(!isPrivateDir(link));

    const file = try std.mem.printSentinel(&path_buffer, "{s}/file", .{root}, 0);
    try os.writeFile(file, "x");
    try testing.expect(!isPrivateDir(file));
    const missing = try std.mem.printSentinel(&path_buffer, "{s}/missing", .{root}, 0);
    try testing.expect(!isPrivateDir(missing));
}

/// A client on its own thread: sends a request whole, reads the answer
/// (after `wait_ms`).
const TestClient = struct {
    path: [:0]const u8,
    arg: []const u8 = "--x",
    wait_ms: u64 = 0,
    got: []u8,
    got_len: usize = 0,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *TestClient) void {
        defer self.done.store(true, .release);
        const fd = os.unix.connect(self.path, .{}) orelse return;
        defer _ = linux.close(fd);
        var request: [64]u8 = undefined;
        const head = ipc.encode(&request, &.{self.arg}).?;
        @memcpy(request[head.len..][0..4], "copy");
        if (!os.unix.sendAll(fd, request[0 .. head.len + 4])) return;
        if (failed(linux.shutdown(fd, linux.SHUT.WR)) != null) return;
        os.sleepUs(self.wait_ms * std.time.us_per_ms);
        const deadline_ns = os.monotonicNs() + 2 * std.time.ns_per_s;
        self.got_len = os.unix.readAll(fd, self.got, deadline_ns) catch 0;
    }

    fn start(self: *TestClient) !std.Thread {
        Done.flag = &self.done;
        return std.Thread.spawn(.{}, run, .{self});
    }
};

/// `--big` answers 1 MiB, more than a socket holds; anything else, itself.
fn testHandler(
    args: []const [:0]const u8,
    payload: []const u8,
    out: *std.Io.Writer,
    _: *std.Io.Writer,
) u8 {
    // Out of memory, the answer would be cut short: another status says so.
    if (std.mem.eql(u8, args[0], "--big")) {
        out.splatByteAll('x', 1 << 20) catch return 1;
    } else {
        out.print("{s} {s}", .{ args[0], payload }) catch return 1;
    }
    return 7;
}

const Done = struct {
    var flag: *std.atomic.Value(bool) = undefined;
    fn answered() bool {
        return flag.load(.acquire);
    }
    fn closed() bool {
        return server.connections_open == 0;
    }
};

/// Runs the main loop until `done` says so, or a second has passed; the
/// longest one turn took.
fn iterateUntil(done: *const fn () bool) u64 {
    const start_ns = os.monotonicNs();
    var longest_ns: u64 = 0;
    while (!done() and os.monotonicNs() - start_ns < 5 * std.time.ns_per_s) {
        const turn_ns = os.monotonicNs();
        const busy = glib.loop.iterate(false);
        longest_ns = @max(longest_ns, os.monotonicNs() - turn_ns);
        if (!busy) os.sleepUs(500);
    }
    return longest_ns;
}

/// Listens in a fresh folder; the socket's path, in `socket_path_buffer`.
fn testListen(tmp_dir: *std.testing.TmpDir, socket_path_buffer: []u8) ![:0]const u8 {
    var runtime_buffer: [256]u8 = undefined;
    // Relative: a socket's path must fit in 108 bytes.
    const runtime_dir = try os.tmpDirPath(tmp_dir, &runtime_buffer);
    try listenIn(testing.allocator, runtime_dir, "t", &testHandler);
    try testing.expect(server.listen_fd >= 0);
    return ipc.socketPath(socket_path_buffer, runtime_dir, "t").?;
}

test "a live daemon's socket is left alone, and only ours is removed" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var socket_path_buffer: [256]u8 = undefined;
    const socket_path = try testListen(&tmp_dir, &socket_path_buffer);
    // A second daemon at the same path: refused, the first one untouched.
    var runtime_buffer: [256]u8 = undefined;
    const runtime_dir = try os.tmpDirPath(&tmp_dir, &runtime_buffer);
    const first = server;
    server = .{};
    try testing.expectError(
        error.InUse,
        listenIn(testing.allocator, runtime_dir, "t", &testHandler),
    );
    server = first;
    const still = os.unix.connect(socket_path, .{}) orelse return error.TestUnexpectedResult;
    _ = linux.close(still);
    // Replaced by another file since: `stop` leaves it there.
    try testing.expect(linux.unlink(socket_path.ptr) == 0);
    try os.writeFile(socket_path, "someone else's");
    stop();
    try testing.expect(os.info(socket_path.ptr) != null);
}

test "two daemons starting at once: the second stops at the lock, before the socket" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var runtime_buffer: [256]u8 = undefined;
    const runtime_dir = try os.tmpDirPath(&tmp_dir, &runtime_buffer);
    var folder_buffer: [256]u8 = undefined;
    const folder = ipc.folderPath(&folder_buffer, runtime_dir).?;
    try os.mkdirP(folder);
    const folder_fd = os.openPrivateDir(folder.ptr).?;
    defer _ = linux.close(folder_fd);

    // The first one between its lock and its bind: no socket yet for the
    // second to find, which used to remove the first one's after it.
    const first_lock = try lockInstance(folder_fd, "t");
    try testing.expectError(
        error.InUse,
        listenIn(testing.allocator, runtime_dir, "t", &testHandler),
    );
    try testing.expect(!server.listening());
    // Gone (exited, or stopped listening): the next one gets the lock.
    _ = linux.close(first_lock);
    var socket_path_buffer: [256]u8 = undefined;
    const socket_path = try testListen(&tmp_dir, &socket_path_buffer);
    stop();
    // And again: `stop` let go of it.
    _ = try testListen(&tmp_dir, &socket_path_buffer);
    stop();
    try testing.expect(os.info(socket_path.ptr) == null);
}

test "a daemon from before the lock still keeps its socket" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var runtime_buffer: [256]u8 = undefined;
    const runtime_dir = try os.tmpDirPath(&tmp_dir, &runtime_buffer);
    var folder_buffer: [256]u8 = undefined;
    try os.mkdirP(ipc.folderPath(&folder_buffer, runtime_dir).?);
    var socket_path_buffer: [256]u8 = undefined;
    const socket_path = ipc.socketPath(&socket_path_buffer, runtime_dir, "t").?;
    // It listens there without the lock file.
    const socket_result = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    try testing.expect(failed(socket_result) == null);
    const old_fd: linux.fd_t = @intCast(socket_result);
    defer _ = linux.close(old_fd);
    var address: linux.sockaddr.un = .{ .path = @splat(0) };
    @memcpy(address.path[0..socket_path.len], socket_path);
    const address_bytes = @sizeOf(linux.sockaddr.un);
    try testing.expect(failed(linux.bind(old_fd, @ptrCast(&address), address_bytes)) == null);
    try testing.expect(failed(linux.listen(old_fd, 4)) == null);

    try testing.expectError(
        error.InUse,
        listenIn(testing.allocator, runtime_dir, "t", &testHandler),
    );
    const still = os.unix.connect(socket_path, .{}) orelse return error.TestUnexpectedResult;
    _ = linux.close(still);
}

test "each reason not to listen is an error of its own" {
    try testing.expectError(error.NoRuntimeDir, listenIn(testing.allocator, "", "t", &testHandler));

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var runtime_buffer: [256]u8 = undefined;
    const runtime_dir = try os.tmpDirPath(&tmp_dir, &runtime_buffer);
    const app_id_too_long: [120]u8 = @splat('x');
    try testing.expectError(
        error.PathTooLong,
        listenIn(testing.allocator, runtime_dir, &app_id_too_long, &testHandler),
    );

    // The folder is a link: refused, whatever it points at.
    var link_buffer: [512]u8 = undefined;
    const link_runtime = try std.mem.printSentinel(&link_buffer, "{s}/link", .{runtime_dir}, 0);
    var folder_buffer: [512]u8 = undefined;
    const link_folder = try std.mem.printSentinel(&folder_buffer, "{s}/lumen", .{link_runtime}, 0);
    try testing.expect(failed(linux.mkdir(link_runtime, 0o700)) == null);
    try testing.expect(failed(linux.symlink("/tmp", link_folder)) == null);
    try testing.expectError(
        error.FolderNotPrivate,
        listenIn(testing.allocator, link_runtime, "t", &testHandler),
    );
    try testing.expect(!server.listening());
}

test "a client that sends nothing holds neither the main loop nor the others" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var socket_path_buffer: [256]u8 = undefined;
    const socket_path = try testListen(&tmp_dir, &socket_path_buffer);
    defer stop();

    const stalled = os.unix.connect(socket_path, .{}).?;
    var got: [64]u8 = undefined;
    var client: TestClient = .{ .path = socket_path, .got = &got };
    const start_ns = os.monotonicNs();
    const thread = try client.start();
    _ = iterateUntil(&Done.answered);
    thread.join();
    // Served at once: a server waiting on the silent one would wait out its
    // 10 s phase. The bound leaves room for a loaded machine.
    try testing.expect(os.monotonicNs() - start_ns < 2 * std.time.ns_per_s);
    const answer = ipc.parseAnswer(got[0..client.got_len]).?;
    try testing.expectEqual(@as(u8, 7), answer.status);
    try testing.expectEqualStrings("--x copy", answer.stdout);
    try testing.expectEqual(@as(usize, 1), server.connections_open);

    // It hangs up without a request: dropped, nothing left behind.
    _ = linux.close(stalled);
    _ = iterateUntil(&Done.closed);
    try testing.expectEqual(@as(usize, 0), server.connections_open);
}

test "a large answer goes out as the client takes it, the main loop turning" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var socket_path_buffer: [256]u8 = undefined;
    const socket_path = try testListen(&tmp_dir, &socket_path_buffer);
    defer stop();

    const got = try testing.allocator.alloc(u8, 2 << 20);
    defer testing.allocator.free(got);
    var client: TestClient = .{ .path = socket_path, .arg = "--big", .wait_ms = 500, .got = got };
    const thread = try client.start();
    const longest_ns = iterateUntil(&Done.answered);
    thread.join();
    try testing.expectEqual(@as(usize, ipc.answer_header_bytes + (1 << 20)), client.got_len);
    // Not one turn spent waiting for the client to read: such a turn would
    // last the client's whole 500 ms wait.
    try testing.expect(longest_ns < 400 * std.time.ns_per_ms);
    _ = iterateUntil(&Done.closed);
    try testing.expectEqual(@as(usize, 0), server.connections_open);
}

test "shutdown ends the connections still open" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var socket_path_buffer: [256]u8 = undefined;
    const socket_path = try testListen(&tmp_dir, &socket_path_buffer);
    defer stop();

    // Connected, silent: accepted by the main loop, then held open.
    const silent = os.unix.connect(socket_path, .{}).?;
    defer _ = linux.close(silent);
    const deadline_ns = os.monotonicNs() + 2 * std.time.ns_per_s;
    while (server.connections_open == 0 and os.monotonicNs() < deadline_ns) {
        _ = glib.loop.iterate(false);
    }
    try testing.expectEqual(@as(usize, 1), server.connections_open);
    shutdown();
    try testing.expectEqual(@as(usize, 0), server.connections_open);
    try testing.expect(!server.listening());
    // Its end of the socket is closed: the client reads the end of input.
    var got: [8]u8 = undefined;
    const bytes_read = try os.unix.readSome(silent, &got, os.monotonicNs() + std.time.ns_per_s);
    try testing.expectEqual(@as(usize, 0), bytes_read);
}

const TestReadOutcome = Connection.ReadOutcome;

/// How a test client ends its request: as `lumen` does, or by going away.
const TestEnd = enum { shutdown, close };

fn readWithTestConnection(send_len: usize, end: TestEnd) !TestReadOutcome {
    var pair: [2]linux.fd_t = undefined;
    const flags: u32 = linux.SOCK.STREAM | linux.SOCK.CLOEXEC;
    if (failed(linux.socketpair(linux.AF.UNIX, flags, 0, &pair)) != null) return error.SocketFailed;
    defer _ = linux.close(pair[0]);
    const get_fl = linux.fcntl(pair[0], linux.F.GETFL, 0);
    if (failed(get_fl) != null) return error.FcntlFailed;
    const nonblock: u32 = @bitCast(linux.O{ .NONBLOCK = true });
    if (failed(linux.fcntl(pair[0], linux.F.SETFL, get_fl | nonblock)) != null) {
        return error.FcntlFailed;
    }

    const Sender = struct {
        fd: linux.fd_t,
        len: usize,
        end: TestEnd,
        sent_ok: bool = false,
        fn run(s: *@This()) void {
            // A client that waits for the answer keeps its socket open; the
            // test closes it once the request is read.
            defer if (s.end == .close) {
                _ = linux.close(s.fd);
            } else {
                _ = linux.shutdown(s.fd, linux.SHUT.WR);
            };
            var chunk: [4096]u8 = @splat('a');
            var sent: usize = 0;
            while (sent < s.len) {
                const n = @min(chunk.len, s.len - sent);
                if (!os.unix.sendAll(s.fd, chunk[0..n])) return;
                sent += n;
            }
            s.sent_ok = true;
        }
    };
    var sender: Sender = .{ .fd = pair[1], .len = send_len, .end = end };
    defer if (end == .shutdown) {
        _ = linux.close(pair[1]);
    };
    const thread = try std.Thread.spawn(.{}, Sender.run, .{&sender});

    const prev_gpa = server.gpa;
    server.gpa = testing.allocator;
    defer server.gpa = prev_gpa;

    var conn: Connection = .{ .fd = pair[0] };
    defer conn.bytes.deinit(testing.allocator);
    const deadline_ns = os.monotonicNs() + 5 * std.time.ns_per_s;
    const outcome: TestReadOutcome = while (os.monotonicNs() < deadline_ns) {
        switch (conn.read()) {
            .more => os.sleepUs(500),
            .done => break .done,
            .failed => break .failed,
        }
    } else {
        thread.join();
        return error.Timeout;
    };
    thread.join();
    if (outcome == .done) try testing.expect(sender.sent_ok);
    return outcome;
}

test "Connection.read accepts exact request_bytes_max with EOF and rejects +1 byte" {
    const max = ipc.request_bytes_max;
    try testing.expectEqual(.done, try readWithTestConnection(max, .shutdown));
    try testing.expectEqual(.failed, try readWithTestConnection(max + 1, .shutdown));
}

test "a request whose client closed instead of finishing it is dropped" {
    // The end of input alone cannot tell a whole copy from one cut short
    // when its client died: a closed socket does (MYP-706).
    try testing.expectEqual(.done, try readWithTestConnection(100, .shutdown));
    try testing.expectEqual(.failed, try readWithTestConnection(100, .close));
    try testing.expectEqual(.failed, try readWithTestConnection(ipc.request_bytes_max, .close));
}
