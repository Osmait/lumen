//! GLib process spawning and GIO subprocess wrappers.

const std = @import("std");
const c = @import("c");
const errors = @import("error.zig");
const io = @import("io.zig");

pub const Pid = c.GPid;

pub const AsyncFlags = Flags;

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

pub fn spawnAsyncWithSetup(
    argv: [*:null]const ?[*:0]const u8,
    flags: Flags,
    comptime setup: fn (usize) void,
    setup_arg: usize,
    comptime log_scope: @TypeOf(.enum_literal),
    label: []const u8,
) ?Pid {
    const Trampoline = struct {
        fn call(data: ?*anyopaque) callconv(.c) void {
            setup(@intFromPtr(data));
        }
    };
    const user_data: ?*anyopaque = if (setup_arg == 0) null else @ptrFromInt(setup_arg);
    var pid: Pid = 0;
    var err: ?*c.GError = null;
    const spawned = c.g_spawn_async(
        null,
        argv,
        null,
        flags.toRaw(),
        &Trampoline.call,
        user_data,
        &pid,
        &err,
    );
    if (spawned == 0) {
        errors.warnError(log_scope, err, "{s}", .{label});
        return null;
    }
    return pid;
}

pub fn spawnSync(
    argv: [*:null]const ?[*:0]const u8,
    comptime setup: fn (usize) void,
    setup_arg: usize,
) error{SpawnFailed}!i32 {
    const Trampoline = struct {
        fn call(data: ?*anyopaque) callconv(.c) void {
            setup(@intFromPtr(data));
        }
    };
    const user_data: ?*anyopaque = if (setup_arg == 0) null else @ptrFromInt(setup_arg);
    var wait_status: c_int = -1;
    var err: ?*c.GError = null;
    const spawned = c.g_spawn_sync(
        null,
        argv,
        null,
        0,
        &Trampoline.call,
        user_data,
        null,
        null,
        &wait_status,
        &err,
    );
    if (spawned == 0) {
        if (err) |spawn_error| c.g_error_free(spawn_error);
        return error.SpawnFailed;
    }
    return @intCast(wait_status);
}

pub fn setParentDeathSignalTerm() void {
    _ = c.prctl(c.PR_SET_PDEATHSIG, @as(c_ulong, c.SIGTERM));
}

pub fn terminatePid(pid: Pid) void {
    _ = c.kill(pid, c.SIGTERM);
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

pub const SubprocessFlags = struct {
    stdin_pipe: bool = false,
    stdout_pipe: bool = false,
    stderr_merge: bool = false,

    fn toRaw(self: SubprocessFlags) c_int {
        var raw: c_int = c.G_SUBPROCESS_FLAGS_NONE;
        if (self.stdin_pipe) raw |= c.G_SUBPROCESS_FLAGS_STDIN_PIPE;
        if (self.stdout_pipe) raw |= c.G_SUBPROCESS_FLAGS_STDOUT_PIPE;
        if (self.stderr_merge) raw |= c.G_SUBPROCESS_FLAGS_STDERR_MERGE;
        return raw;
    }
};

pub const WaitResult = struct {
    ok: bool,
    err: ?errors.Error,
};

pub const SubprocessHandle = struct {
    ptr: *c.GSubprocess,

    pub fn spawn(
        argv: [*:null]const ?[*:0]const u8,
        flags: SubprocessFlags,
        err_out: *?errors.Error,
    ) ?SubprocessHandle {
        var err: ?*c.GError = null;
        const sub = c.g_subprocess_newv(argv, flags.toRaw(), &err) orelse {
            err_out.* = if (err) |gerror| .{ .ptr = gerror } else null;
            return null;
        };
        err_out.* = null;
        return .{ .ptr = sub };
    }

    pub fn stdoutPipe(self: SubprocessHandle) ?io.InputStream {
        return .{ .ptr = c.g_subprocess_get_stdout_pipe(self.ptr) orelse return null };
    }

    pub fn identifier(self: SubprocessHandle) ?[:0]const u8 {
        return std.mem.span(c.g_subprocess_get_identifier(self.ptr) orelse return null);
    }

    pub fn forceExit(self: SubprocessHandle) void {
        c.g_subprocess_force_exit(self.ptr);
    }

    pub fn isSuccessful(self: SubprocessHandle) bool {
        return c.g_subprocess_get_successful(self.ptr) != 0;
    }

    pub fn unref(self: SubprocessHandle) void {
        c.g_object_unref(self.ptr);
    }

    pub fn waitAsync(
        self: SubprocessHandle,
        cancellable: ?io.Cancellable,
        comptime T: type,
        context: *T,
        comptime on_done: fn (*T, WaitResult) void,
    ) void {
        const Trampoline = struct {
            fn call(
                source: ?*c.GObject,
                async_result: *c.GAsyncResult,
                data: ?*anyopaque,
            ) callconv(.c) void {
                const sub: *c.GSubprocess = @ptrCast(source.?);
                var err: ?*c.GError = null;
                const ran = c.g_subprocess_wait_finish(sub, async_result, &err) != 0;
                const ctx: *T = @ptrCast(@alignCast(data.?));
                on_done(ctx, .{
                    .ok = ran,
                    .err = if (err) |gerror| .{ .ptr = gerror } else null,
                });
            }
        };
        c.g_subprocess_wait_async(
            self.ptr,
            if (cancellable) |cn| cn.ptr else null,
            &Trampoline.call,
            context,
        );
    }

    pub fn waitCheckAsync(
        self: SubprocessHandle,
        cancellable: ?io.Cancellable,
        comptime T: type,
        context: *T,
        comptime on_done: fn (*T, SubprocessHandle, WaitResult) void,
    ) void {
        const Trampoline = struct {
            fn call(
                source: ?*c.GObject,
                async_result: *c.GAsyncResult,
                data: ?*anyopaque,
            ) callconv(.c) void {
                const sub: *c.GSubprocess = @ptrCast(source.?);
                var err: ?*c.GError = null;
                const ok = c.g_subprocess_wait_check_finish(sub, async_result, &err) != 0;
                const ctx: *T = @ptrCast(@alignCast(data.?));
                on_done(ctx, .{ .ptr = sub }, .{
                    .ok = ok,
                    .err = if (err) |gerror| .{ .ptr = gerror } else null,
                });
            }
        };
        c.g_subprocess_wait_check_async(
            self.ptr,
            if (cancellable) |cn| cn.ptr else null,
            &Trampoline.call,
            context,
        );
    }
};

pub const SubprocessLauncher = struct {
    ptr: *c.GSubprocessLauncher,

    pub fn new(flags: SubprocessFlags) SubprocessLauncher {
        return .{ .ptr = c.g_subprocess_launcher_new(flags.toRaw()) };
    }

    pub fn setEnv(
        self: SubprocessLauncher,
        variable: [:0]const u8,
        value: [:0]const u8,
        overwrite: bool,
    ) void {
        c.g_subprocess_launcher_setenv(
            self.ptr,
            variable.ptr,
            value.ptr,
            @intFromBool(overwrite),
        );
    }

    pub fn unsetEnv(self: SubprocessLauncher, variable: [:0]const u8) void {
        c.g_subprocess_launcher_unsetenv(self.ptr, variable.ptr);
    }

    pub fn setChildSetup(self: SubprocessLauncher, comptime setup: fn () void) void {
        const Trampoline = struct {
            fn call(_: ?*anyopaque) callconv(.c) void {
                setup();
            }
        };
        c.g_subprocess_launcher_set_child_setup(self.ptr, &Trampoline.call, null, null);
    }

    pub fn spawnv(
        self: SubprocessLauncher,
        argv: [*:null]const ?[*:0]const u8,
        err_out: *?errors.Error,
    ) ?SubprocessHandle {
        var err: ?*c.GError = null;
        const sub = c.g_subprocess_launcher_spawnv(self.ptr, argv, &err) orelse {
            err_out.* = if (err) |gerror| .{ .ptr = gerror } else null;
            return null;
        };
        err_out.* = null;
        return .{ .ptr = sub };
    }

    pub fn unref(self: SubprocessLauncher) void {
        c.g_object_unref(self.ptr);
    }
};
