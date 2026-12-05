//! Typed GTK4/GObject signal connectors that hide C ABI callbacks (`callconv(.c)`
//! and opaque user-data pointers) behind comptime-generated trampolines.
//!
//! GObject calls a handler through an untyped pointer, so a trampoline whose
//! parameters drift from what GTK emits still compiles and then reads garbage
//! as its user data. Every trampoline goes through `connect`, which checks it
//! at comptime against `Signature`, GTK's signature for that signal written
//! down once, apart from the trampolines.

const std = @import("std");
const c = @import("c");
const glib = @import("glib");
const gdk = @import("gdk.zig");
const widgets = @import("widgets.zig");

/// What GTK passes a handler of a signal between the instance and the user
/// data, and what it expects back. Keyed on both the instance class and the
/// signal name so a keyboard controller cannot connect to a click signal or
/// vice versa (MYP-743).
const Signature = struct {
    params: []const type,
    return_type: type,

    fn lookup(comptime Instance: type, comptime signal: []const u8) ?Signature {
        const key_params = &[_]type{ c_uint, c_uint, gdk.ModifierType };
        const click_params = &[_]type{ c_int, f64, f64 };
        const eql = std.mem.eql;
        if (Instance == *widgets.Application) {
            if (eql(u8, signal, "startup") or eql(u8, signal, "shutdown")) {
                return .{ .params = &.{}, .return_type = void };
            }
            if (eql(u8, signal, "command-line")) {
                return .{ .params = &.{*glib.CommandLineRaw}, .return_type = c_int };
            }
            return null;
        }
        if (Instance == *widgets.Text or Instance == *glib.AppInfoMonitor) {
            if (eql(u8, signal, "changed")) return .{ .params = &.{}, .return_type = void };
            return null;
        }
        if (Instance == *gdk.FrameClock) {
            if (eql(u8, signal, "after-paint")) return .{ .params = &.{}, .return_type = void };
            return null;
        }
        if (Instance == *glib.Settings) {
            if (std.mem.startsWith(u8, signal, "changed::")) {
                return .{ .params = &.{[*:0]const u8}, .return_type = void };
            }
            return null;
        }
        if (Instance == *widgets.ListBox) {
            if (eql(u8, signal, "row-activated")) {
                return .{ .params = &.{*widgets.ListBoxRow}, .return_type = void };
            }
            return null;
        }
        if (Instance == *widgets.FlowBox) {
            if (eql(u8, signal, "child-activated")) {
                return .{ .params = &.{*widgets.FlowBoxChild}, .return_type = void };
            }
            return null;
        }
        if (Instance == *widgets.GestureClick) {
            if (eql(u8, signal, "pressed") or eql(u8, signal, "released")) {
                return .{ .params = click_params, .return_type = void };
            }
            return null;
        }
        if (Instance == *widgets.EventControllerKey) {
            if (eql(u8, signal, "key-pressed")) {
                return .{ .params = key_params, .return_type = glib.gboolean };
            }
            if (eql(u8, signal, "key-released")) {
                return .{ .params = key_params, .return_type = void };
            }
            return null;
        }
        return null;
    }

    fn of(comptime Instance: type, comptime signal: []const u8) Signature {
        return lookup(Instance, signal) orelse
            @compileError("signal '" ++ signal ++ "' is not valid for " ++ @typeName(Instance));
    }
};

/// Connects `handler` to `signal` on `instance` once the comptime check of
/// `assertSignalHandler` passes. `data` must be what the handler casts its
/// user data to.
fn connect(
    instance: anytype,
    comptime signal: [:0]const u8,
    comptime handler: anytype,
    data: ?*anyopaque,
) glib.SignalId {
    comptime assertSignalHandler(signal, @TypeOf(instance), @TypeOf(handler));
    return c.g_signal_connect_data(@ptrCast(instance), signal.ptr, @ptrCast(handler), data, null, 0);
}

/// Fails to compile unless `Handler` is a C function taking the instance,
/// then `Signature.of(signal)`'s parameters, then the user data, and
/// returning what GTK expects.
fn assertSignalHandler(
    comptime signal: []const u8,
    comptime Instance: type,
    comptime Handler: type,
) void {
    const pointer = @typeInfo(Handler);
    if (pointer != .pointer or @typeInfo(pointer.pointer.child) != .@"fn") {
        @compileError("handler for '" ++ signal ++ "' must be a function pointer");
    }
    const function = @typeInfo(pointer.pointer.child).@"fn";
    if (!std.meta.eql(function.attrs.@"callconv", std.builtin.CallingConvention.c)) {
        @compileError("handler for '" ++ signal ++ "' must use callconv(.c)");
    }
    const expected = Signature.of(Instance, signal);
    const params = function.param_types;
    if (params.len != expected.params.len + 2) {
        @compileError("handler for '" ++ signal ++ "' takes the wrong number of parameters");
    }
    if (params[0].? != Instance) {
        @compileError("handler for '" ++ signal ++ "' must take the instance first");
    }
    for (expected.params, params[1 .. params.len - 1]) |expected_param, param| {
        if (param.? != expected_param) {
            @compileError("handler for '" ++ signal ++ "' takes " ++ @typeName(param.?) ++
                " where GTK passes " ++ @typeName(expected_param));
        }
    }
    if (params[params.len - 1].? != ?*anyopaque) {
        @compileError("handler for '" ++ signal ++ "' must take ?*anyopaque user data last");
    }
    if (function.return_type.? != expected.return_type) {
        @compileError("handler for '" ++ signal ++ "' must return " ++
            @typeName(expected.return_type));
    }
}

pub fn onStartup(
    app: *widgets.Application,
    comptime T: type,
    ctx: *T,
    comptime handler: fn (*widgets.Application, *T) void,
) void {
    const Trampoline = struct {
        fn call(raw_app: *widgets.Application, data: ?*anyopaque) callconv(.c) void {
            const typed: *T = @ptrCast(@alignCast(data.?));
            handler(raw_app, typed);
        }
    };
    _ = connect(app, "startup", &Trampoline.call, ctx);
}

pub fn onShutdown(
    app: *widgets.Application,
    comptime handler: fn () void,
) void {
    const Trampoline = struct {
        fn call(_: *widgets.Application, _: ?*anyopaque) callconv(.c) void {
            handler();
        }
    };
    _ = connect(app, "shutdown", &Trampoline.call, null);
}

pub fn onCommandLine(
    app: *widgets.Application,
    comptime handler: fn (glib.CommandLine) u8,
) void {
    const Trampoline = struct {
        fn call(
            _: *widgets.Application,
            raw_cmd: *glib.CommandLineRaw,
            _: ?*anyopaque,
        ) callconv(.c) c_int {
            return handler(glib.CommandLine.fromPtr(raw_cmd));
        }
    };
    _ = connect(app, "command-line", &Trampoline.call, null);
}

/// "changed" on a GAppInfoMonitor (the installed applications changed) or on
/// a text field (its text changed). Only those: GSettings's "changed" takes
/// one more parameter.
pub fn onChanged(
    instance: anytype,
    comptime T: type,
    ctx: *T,
    comptime handler: fn (*T) void,
) glib.SignalId {
    const Instance = @TypeOf(instance);
    if (Instance != *glib.AppInfoMonitor and
        Instance != *widgets.Text and
        Instance != *widgets.Editable)
    {
        @compileError("onChanged takes a GAppInfoMonitor, GtkText or GtkEditable, not " ++
            @typeName(Instance));
    }
    const Trampoline = struct {
        fn call(_: Instance, data: ?*anyopaque) callconv(.c) void {
            const typed: *T = @ptrCast(@alignCast(data.?));
            handler(typed);
        }
    };
    return connect(instance, "changed", &Trampoline.call, ctx);
}

pub fn onSettingChanged(
    settings: *glib.Settings,
    comptime key: [:0]const u8,
    comptime T: type,
    ctx: *T,
    comptime handler: fn (*T) void,
) glib.SignalId {
    const Trampoline = struct {
        fn call(_: *glib.Settings, _: [*:0]const u8, data: ?*anyopaque) callconv(.c) void {
            const typed: *T = @ptrCast(@alignCast(data.?));
            handler(typed);
        }
    };
    return connect(settings, "changed::" ++ key, &Trampoline.call, ctx);
}

pub fn onAfterPaint(
    clock: *gdk.FrameClock,
    comptime handler: fn () void,
) void {
    const Trampoline = struct {
        fn call(_: *gdk.FrameClock, _: ?*anyopaque) callconv(.c) void {
            handler();
        }
    };
    _ = connect(clock, "after-paint", &Trampoline.call, null);
}

pub fn onRowActivated(
    list: *widgets.ListBox,
    comptime T: type,
    ctx: *T,
    comptime handler: fn (*widgets.ListBoxRow, *T) void,
) void {
    const Trampoline = struct {
        fn call(_: *widgets.ListBox, row: *widgets.ListBoxRow, data: ?*anyopaque) callconv(.c) void {
            const typed: *T = @ptrCast(@alignCast(data.?));
            handler(row, typed);
        }
    };
    _ = connect(list, "row-activated", &Trampoline.call, ctx);
}

pub fn onChildActivated(
    grid: *widgets.FlowBox,
    comptime T: type,
    ctx: *T,
    comptime handler: fn (*widgets.FlowBoxChild, *T) void,
) void {
    const Trampoline = struct {
        fn call(_: *widgets.FlowBox, child: *widgets.FlowBoxChild, data: ?*anyopaque) callconv(.c) void {
            const typed: *T = @ptrCast(@alignCast(data.?));
            handler(child, typed);
        }
    };
    _ = connect(grid, "child-activated", &Trampoline.call, ctx);
}

pub fn onPressed(
    gesture: *widgets.GestureClick,
    comptime T: type,
    ctx: *T,
    comptime handler: fn (*widgets.GestureClick, f64, f64, *T) void,
) void {
    const Trampoline = struct {
        fn call(
            ctrl: *widgets.GestureClick,
            _: c_int,
            x: f64,
            y: f64,
            data: ?*anyopaque,
        ) callconv(.c) void {
            const typed: *T = @ptrCast(@alignCast(data.?));
            handler(ctrl, x, y, typed);
        }
    };
    _ = connect(gesture, "pressed", &Trampoline.call, ctx);
}

pub fn onReleased(
    gesture: *widgets.GestureClick,
    comptime T: type,
    ctx: *T,
    comptime handler: fn (*widgets.GestureClick, f64, f64, *T) void,
) void {
    const Trampoline = struct {
        fn call(
            ctrl: *widgets.GestureClick,
            _: c_int,
            x: f64,
            y: f64,
            data: ?*anyopaque,
        ) callconv(.c) void {
            const typed: *T = @ptrCast(@alignCast(data.?));
            handler(ctrl, x, y, typed);
        }
    };
    _ = connect(gesture, "released", &Trampoline.call, ctx);
}

pub fn onKeyPressed(
    keys: *widgets.EventControllerKey,
    comptime T: type,
    ctx: *T,
    comptime handler: fn (c_uint, c_uint, gdk.ModifierType, *T) bool,
) void {
    const Trampoline = struct {
        fn call(
            _: *widgets.EventControllerKey,
            keyval: c_uint,
            keycode: c_uint,
            state: gdk.ModifierType,
            data: ?*anyopaque,
        ) callconv(.c) glib.gboolean {
            const typed: *T = @ptrCast(@alignCast(data.?));
            return @intFromBool(handler(keyval, keycode, state, typed));
        }
    };
    _ = connect(keys, "key-pressed", &Trampoline.call, ctx);
}

pub fn onKeyReleased(
    keys: *widgets.EventControllerKey,
    comptime T: type,
    ctx: *T,
    comptime handler: fn (c_uint, c_uint, gdk.ModifierType, *T) void,
) void {
    const Trampoline = struct {
        fn call(
            _: *widgets.EventControllerKey,
            keyval: c_uint,
            keycode: c_uint,
            state: gdk.ModifierType,
            data: ?*anyopaque,
        ) callconv(.c) void {
            const typed: *T = @ptrCast(@alignCast(data.?));
            handler(keyval, keycode, state, typed);
        }
    };
    _ = connect(keys, "key-released", &Trampoline.call, ctx);
}

test "every connector's trampoline matches GTK's signature for its signal" {
    const State = struct {
        fn startup(_: *widgets.Application, _: *@This()) void {}
        fn shutdown() void {}
        fn commandLine(_: glib.CommandLine) u8 {
            return 0;
        }
        fn changed(_: *@This()) void {}
        fn afterPaint() void {}
        fn rowActivated(_: *widgets.ListBoxRow, _: *@This()) void {}
        fn childActivated(_: *widgets.FlowBoxChild, _: *@This()) void {}
        fn click(_: *widgets.GestureClick, _: f64, _: f64, _: *@This()) void {}
        fn keyPressed(_: c_uint, _: c_uint, _: gdk.ModifierType, _: *@This()) bool {
            return false;
        }
        fn keyReleased(_: c_uint, _: c_uint, _: gdk.ModifierType, _: *@This()) void {}
    };
    // Never true, but only known at run time: every connector below is
    // analysed (so `connect` checks its trampoline) and none is called.
    var never = false;
    _ = &never;
    if (never) {
        const state: *State = undefined;
        onStartup(undefined, State, state, State.startup);
        onShutdown(undefined, State.shutdown);
        onCommandLine(undefined, State.commandLine);
        _ = onChanged(@as(*glib.AppInfoMonitor, undefined), State, state, State.changed);
        _ = onChanged(@as(*widgets.Text, undefined), State, state, State.changed);
        _ = onSettingChanged(undefined, "color-scheme", State, state, State.changed);
        onAfterPaint(undefined, State.afterPaint);
        onRowActivated(undefined, State, state, State.rowActivated);
        onChildActivated(undefined, State, state, State.childActivated);
        onPressed(undefined, State, state, State.click);
        onReleased(undefined, State, state, State.click);
        onKeyPressed(undefined, State, state, State.keyPressed);
        onKeyReleased(undefined, State, state, State.keyReleased);
    }
    // MYP-743: mismatched instance/signal pairs must have no Signature.
    try std.testing.expect(comptime Signature.lookup(*widgets.EventControllerKey, "pressed") == null);
    try std.testing.expect(comptime Signature.lookup(*widgets.GestureClick, "key-pressed") == null);
    try std.testing.expect(comptime Signature.lookup(*widgets.EventController, "pressed") == null);
    try std.testing.expect(comptime Signature.lookup(*widgets.ListBox, "child-activated") == null);
    try std.testing.expect(comptime Signature.lookup(*widgets.GestureClick, "pressed") != null);
    try std.testing.expect(comptime Signature.lookup(*widgets.EventControllerKey, "key-pressed") != null);
}
