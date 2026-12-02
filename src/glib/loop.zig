//! GLib main-loop sources (idle, timeout, Unix fd watches) and iteration.

const std = @import("std");
const c = @import("c");
const spawn = @import("spawn.zig");

pub const priority_low: c_int = c.G_PRIORITY_LOW;

pub const Signal = enum(c_int) {
    hup = c.SIGHUP,
    int = c.SIGINT,
    term = c.SIGTERM,
};

pub const Control = enum {
    keep,
    stop,

    fn toRaw(control: Control) c.gboolean {
        return switch (control) {
            .keep => 1,
            .stop => 0,
        };
    }
};

pub const IoMask = struct {
    in: bool = false,
    out: bool = false,
    err: bool = false,
    hup: bool = false,

    pub fn toRaw(self: IoMask) c_uint {
        var mask: c_uint = 0;
        if (self.in) mask |= c.G_IO_IN;
        if (self.out) mask |= c.G_IO_OUT;
        if (self.err) mask |= c.G_IO_ERR;
        if (self.hup) mask |= c.G_IO_HUP;
        return mask;
    }

    pub fn fromRaw(raw: c_uint) IoMask {
        return .{
            .in = raw & c.G_IO_IN != 0,
            .out = raw & c.G_IO_OUT != 0,
            .err = raw & c.G_IO_ERR != 0,
            .hup = raw & c.G_IO_HUP != 0,
        };
    }
};

/// Handle to a GLib main-loop source (`0` means inactive).
pub const Source = struct {
    id: c_uint = 0,

    pub fn active(self: Source) bool {
        return self.id != 0;
    }

    /// Removes the source from the default main context, if active.
    pub fn cancel(self: *Source) void {
        if (self.id != 0) _ = c.g_source_remove(self.id);
        self.id = 0;
    }

    /// Marks the handle inactive without calling `g_source_remove` (use inside a
    /// callback right before returning `.stop`).
    pub fn clear(self: *Source) void {
        self.id = 0;
    }
};

pub fn addIdle(
    comptime T: type,
    context: *T,
    comptime callback: fn (*T) Control,
) Source {
    const Trampoline = struct {
        fn call(data: ?*anyopaque) callconv(.c) c.gboolean {
            const ctx: *T = @ptrCast(@alignCast(data.?));
            return callback(ctx).toRaw();
        }
    };
    return .{ .id = c.g_idle_add(&Trampoline.call, context) };
}

pub fn addIdleVoid(comptime callback: fn () Control) Source {
    const Trampoline = struct {
        fn call(_: ?*anyopaque) callconv(.c) c.gboolean {
            return callback().toRaw();
        }
    };
    return .{ .id = c.g_idle_add(&Trampoline.call, null) };
}

pub fn addIdleFull(
    priority: c_int,
    comptime T: type,
    context: *T,
    comptime callback: fn (*T) Control,
) Source {
    const Trampoline = struct {
        fn call(data: ?*anyopaque) callconv(.c) c.gboolean {
            const ctx: *T = @ptrCast(@alignCast(data.?));
            return callback(ctx).toRaw();
        }
    };
    return .{ .id = c.g_idle_add_full(priority, &Trampoline.call, context, null) };
}

pub fn addTimeout(
    ms: u32,
    comptime T: type,
    context: *T,
    comptime callback: fn (*T) Control,
) Source {
    const Trampoline = struct {
        fn call(data: ?*anyopaque) callconv(.c) c.gboolean {
            const ctx: *T = @ptrCast(@alignCast(data.?));
            return callback(ctx).toRaw();
        }
    };
    return .{ .id = c.g_timeout_add(ms, &Trampoline.call, context) };
}

pub fn addTimeoutVoid(ms: u32, comptime callback: fn () Control) Source {
    const Trampoline = struct {
        fn call(_: ?*anyopaque) callconv(.c) c.gboolean {
            return callback().toRaw();
        }
    };
    return .{ .id = c.g_timeout_add(ms, &Trampoline.call, null) };
}

pub fn addTimeoutSeconds(
    seconds: u32,
    comptime T: type,
    context: *T,
    comptime callback: fn (*T) Control,
) Source {
    const Trampoline = struct {
        fn call(data: ?*anyopaque) callconv(.c) c.gboolean {
            const ctx: *T = @ptrCast(@alignCast(data.?));
            return callback(ctx).toRaw();
        }
    };
    return .{ .id = c.g_timeout_add_seconds(seconds, &Trampoline.call, context) };
}

pub fn addTimeoutSecondsVoid(seconds: u32, comptime callback: fn () Control) Source {
    const Trampoline = struct {
        fn call(_: ?*anyopaque) callconv(.c) c.gboolean {
            return callback().toRaw();
        }
    };
    return .{ .id = c.g_timeout_add_seconds(seconds, &Trampoline.call, null) };
}

pub fn addUnixSignal(signal: Signal, comptime callback: fn () Control) Source {
    const Trampoline = struct {
        fn call(_: ?*anyopaque) callconv(.c) c.gboolean {
            return callback().toRaw();
        }
    };
    return .{ .id = c.g_unix_signal_add(@backingInt(signal), &Trampoline.call, null) };
}

pub fn addChildWatch(
    pid: spawn.Pid,
    comptime callback: fn (spawn.Pid, i32) void,
) Source {
    const Trampoline = struct {
        fn call(child_pid: spawn.Pid, status: c_int, _: ?*anyopaque) callconv(.c) void {
            callback(child_pid, @intCast(status));
        }
    };
    return .{ .id = c.g_child_watch_add(pid, &Trampoline.call, null) };
}

pub fn addUnixFd(
    fd: i32,
    mask: IoMask,
    comptime T: type,
    context: *T,
    comptime callback: fn (i32, IoMask, *T) Control,
) Source {
    const Trampoline = struct {
        fn call(raw_fd: c_int, raw_condition: c_uint, data: ?*anyopaque) callconv(.c) c.gboolean {
            const ctx: *T = @ptrCast(@alignCast(data.?));
            return callback(raw_fd, IoMask.fromRaw(raw_condition), ctx).toRaw();
        }
    };
    return .{ .id = c.g_unix_fd_add(fd, mask.toRaw(), &Trampoline.call, context) };
}

pub fn addUnixFdVoid(
    fd: i32,
    mask: IoMask,
    comptime callback: fn (i32, IoMask) Control,
) Source {
    const Trampoline = struct {
        fn call(raw_fd: c_int, raw_condition: c_uint, _: ?*anyopaque) callconv(.c) c.gboolean {
            return callback(raw_fd, IoMask.fromRaw(raw_condition)).toRaw();
        }
    };
    return .{ .id = c.g_unix_fd_add(fd, mask.toRaw(), &Trampoline.call, null) };
}

/// Runs a single iteration of the default main context. Returns true if events
/// were dispatched.
pub fn iterate(may_block: bool) bool {
    return c.g_main_context_iteration(null, @intFromBool(may_block)) != 0;
}

/// Dispatches all pending events on the default main context without blocking.
pub fn drainPending() void {
    while (iterate(false)) {}
}

test "IoMask round-trips to and from GLib flags" {
    const mask: IoMask = .{ .in = true, .hup = true, .err = true };
    const decoded = IoMask.fromRaw(mask.toRaw());
    try std.testing.expect(decoded.in);
    try std.testing.expect(!decoded.out);
    try std.testing.expect(decoded.err);
    try std.testing.expect(decoded.hup);
}

test "addIdle runs on drainPending and Source.cancel suppresses execution" {
    const State = struct {
        calls: usize = 0,
        fn onIdle(state: *@This()) Control {
            state.calls += 1;
            return .stop;
        }
    };
    var ran: State = .{};
    const active_src = addIdle(State, &ran, State.onIdle);
    try std.testing.expect(active_src.active());

    var cancelled: State = .{};
    var cancelled_src = addIdle(State, &cancelled, State.onIdle);
    var timeout_src = addTimeout(1, State, &cancelled, State.onIdle);
    try std.testing.expect(cancelled_src.active());
    try std.testing.expect(timeout_src.active());
    cancelled_src.cancel();
    timeout_src.cancel();
    try std.testing.expect(!cancelled_src.active());
    try std.testing.expect(!timeout_src.active());

    drainPending();
    try std.testing.expectEqual(@as(usize, 1), ran.calls);
    try std.testing.expectEqual(@as(usize, 0), cancelled.calls);
}
