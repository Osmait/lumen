//! GLib process spawning and GIO async stdin subprocess piping.

const c = @import("c");
const errors = @import("error.zig");

pub const Pid = c.GPid;

pub const Flags = struct {
    search_path: bool = false,
    do_not_reap_child: bool = false,
    stderr_to_dev_null: bool = false,

    fn toRaw(self: Flags) c_int {
        var raw: c_int = 0;
        if (self.search_path) raw |= c.G_SPAWN_SEARCH_PATH;
        if (self.do_not_reap_child) raw |= c.G_SPAWN_DO_NOT_REAP_CHILD;
        if (self.stderr_to_dev_null) raw |= c.G_SPAWN_STDERR_TO_DEV_NULL;
        return raw;
    }
};

pub fn spawnAsync(
    cwd: ?[*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    flags: Flags,
    comptime log_scope: @TypeOf(.enum_literal),
    what: []const u8,
    program: []const u8,
) ?Pid {
    var pid: Pid = 0;
    var err: ?*c.GError = null;
    const spawned = c.g_spawn_async(
        cwd,
        argv,
        null,
        flags.toRaw(),
        null,
        null,
        &pid,
        &err,
    );
    if (spawned == 0) {
        errors.warnError(log_scope, err, "{s} {s}", .{ what, program });
        return null;
    }
    return pid;
}

pub const PipeChild = struct {
    pid: Pid,
    stdout_fd: i32,
};

pub fn spawnAsyncWithStdout(
    argv: [*:null]const ?[*:0]const u8,
    flags: Flags,
    comptime log_scope: @TypeOf(.enum_literal),
    what: []const u8,
    program: []const u8,
) ?PipeChild {
    var pid: Pid = 0;
    var stdout_fd: c_int = -1;
    var err: ?*c.GError = null;
    const spawned = c.g_spawn_async_with_pipes(
        null,
        argv,
        null,
        flags.toRaw(),
        null,
        null,
        &pid,
        null,
        &stdout_fd,
        null,
        &err,
    );
    if (spawned == 0) {
        errors.warnError(log_scope, err, "{s} {s}", .{ what, program });
        return null;
    }
    return .{ .pid = pid, .stdout_fd = stdout_fd };
}

pub fn addChildWatch(pid: Pid, comptime callback: fn (Pid) void) void {
    const Trampoline = struct {
        fn call(child_pid: Pid, _: c_int, _: ?*anyopaque) callconv(.c) void {
            callback(child_pid);
        }
    };
    _ = c.g_child_watch_add(pid, &Trampoline.call, null);
}

pub fn closePid(pid: Pid) void {
    c.g_spawn_close_pid(pid);
}

pub const Subprocess = struct {
    /// Launches `argv` with stdin piped, writes `input` asynchronously, and
    /// releases the subprocess when finished. Returns false if spawning failed.
    pub fn pipeStdinAsync(
        argv: [*:null]const ?[*:0]const u8,
        input: []const u8,
        comptime log_scope: @TypeOf(.enum_literal),
        program: []const u8,
    ) bool {
        var err: ?*c.GError = null;
        const subprocess = c.g_subprocess_newv(argv, c.G_SUBPROCESS_FLAGS_STDIN_PIPE, &err) orelse {
            errors.warnError(log_scope, err, "pipe {s}", .{program});
            return false;
        };
        const bytes = c.g_bytes_new(input.ptr, input.len);
        defer c.g_bytes_unref(bytes);
        const Trampoline = struct {
            fn onDone(
                source: ?*c.GObject,
                result: *c.GAsyncResult,
                _: ?*anyopaque,
            ) callconv(.c) void {
                const sub: *c.GSubprocess = @ptrCast(source.?);
                defer c.g_object_unref(sub);
                var cb_err: ?*c.GError = null;
                if (c.g_subprocess_communicate_finish(sub, result, null, null, &cb_err) == 0) {
                    errors.warnError(log_scope, cb_err, "write to a program", .{});
                }
            }
        };
        c.g_subprocess_communicate_async(subprocess, bytes, null, &Trampoline.onDone, null);
        return true;
    }

    /// Launches `argv` with stdin piped and invokes `on_done(context, ok)` once
    /// the child consumes its stdin and exits. Returns false (without calling
    /// `on_done`) if spawning failed.
    pub fn pipeStdinAsyncWithCallback(
        argv: [*:null]const ?[*:0]const u8,
        input: []const u8,
        comptime T: type,
        context: *T,
        comptime on_done: fn (*T, bool) void,
        comptime log_scope: @TypeOf(.enum_literal),
        program: []const u8,
    ) bool {
        var err: ?*c.GError = null;
        const subprocess = c.g_subprocess_newv(argv, c.G_SUBPROCESS_FLAGS_STDIN_PIPE, &err) orelse {
            errors.warnError(log_scope, err, "pipe {s}", .{program});
            return false;
        };
        const bytes = c.g_bytes_new(input.ptr, input.len);
        defer c.g_bytes_unref(bytes);
        const Trampoline = struct {
            fn onDone(
                source: ?*c.GObject,
                result: *c.GAsyncResult,
                data: ?*anyopaque,
            ) callconv(.c) void {
                const sub: *c.GSubprocess = @ptrCast(source.?);
                const ok = blk: {
                    defer c.g_object_unref(sub);
                    var cb_err: ?*c.GError = null;
                    const finished = c.g_subprocess_communicate_finish(
                        sub,
                        result,
                        null,
                        null,
                        &cb_err,
                    ) != 0;
                    if (!finished) errors.warnError(log_scope, cb_err, "write to a program", .{});
                    break :blk finished and c.g_subprocess_get_successful(sub) != 0;
                };
                const ctx: *T = @ptrCast(@alignCast(data.?));
                on_done(ctx, ok);
            }
        };
        c.g_subprocess_communicate_async(subprocess, bytes, null, &Trampoline.onDone, context);
        return true;
    }
};
