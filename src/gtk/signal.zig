//! Typed GTK4/GObject signal connectors that hide C ABI callbacks (`callconv(.c)`
//! and opaque user-data pointers) behind comptime-generated trampolines.

const std = @import("std");
const glib = @import("glib");
const gdk = @import("gdk.zig");
const widgets = @import("widgets.zig");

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
    _ = glib.object.connectData(app, "startup", &Trampoline.call, ctx);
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
    _ = glib.object.connectData(app, "shutdown", &Trampoline.call, null);
}

pub fn onCommandLine(
    app: *widgets.Application,
    comptime handler: fn (glib.CommandLine) u8,
) void {
    const Trampoline = struct {
        fn call(
            _: *glib.Application,
            raw_cmd: *glib.CommandLineRaw,
            _: ?*anyopaque,
        ) callconv(.c) c_int {
            return handler(glib.CommandLine.fromPtr(raw_cmd));
        }
    };
    _ = glib.object.connectData(app, "command-line", &Trampoline.call, null);
}

pub fn onChanged(
    instance: anytype,
    comptime T: type,
    ctx: *T,
    comptime handler: fn (*T) void,
) glib.SignalId {
    const Trampoline = struct {
        fn call(_: *anyopaque, data: ?*anyopaque) callconv(.c) void {
            const typed: *T = @ptrCast(@alignCast(data.?));
            handler(typed);
        }
    };
    return glib.object.connectData(instance, "changed", &Trampoline.call, ctx);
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
    return glib.object.connectData(settings, ("changed::" ++ key).ptr, &Trampoline.call, ctx);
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
    _ = glib.object.connectData(clock, "after-paint", &Trampoline.call, null);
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
    _ = glib.object.connectData(list, "row-activated", &Trampoline.call, ctx);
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
    _ = glib.object.connectData(grid, "child-activated", &Trampoline.call, ctx);
}

pub fn onPressed(
    gesture: *widgets.EventController,
    comptime T: type,
    ctx: *T,
    comptime handler: fn (*widgets.EventController, f64, f64, *T) void,
) void {
    const Trampoline = struct {
        fn call(
            ctrl: *widgets.EventController,
            _: c_int,
            x: f64,
            y: f64,
            data: ?*anyopaque,
        ) callconv(.c) void {
            const typed: *T = @ptrCast(@alignCast(data.?));
            handler(ctrl, x, y, typed);
        }
    };
    _ = glib.object.connectData(gesture, "pressed", &Trampoline.call, ctx);
}

pub fn onReleased(
    gesture: *widgets.EventController,
    comptime T: type,
    ctx: *T,
    comptime handler: fn (*widgets.EventController, f64, f64, *T) void,
) void {
    const Trampoline = struct {
        fn call(
            ctrl: *widgets.EventController,
            _: c_int,
            x: f64,
            y: f64,
            data: ?*anyopaque,
        ) callconv(.c) void {
            const typed: *T = @ptrCast(@alignCast(data.?));
            handler(ctrl, x, y, typed);
        }
    };
    _ = glib.object.connectData(gesture, "released", &Trampoline.call, ctx);
}

pub fn onKeyPressed(
    keys: *widgets.EventController,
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
    _ = glib.object.connectData(keys, "key-pressed", &Trampoline.call, ctx);
}

pub fn onKeyReleased(
    keys: *widgets.EventController,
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
    _ = glib.object.connectData(keys, "key-released", &Trampoline.call, ctx);
}

test "signal connectors compile with pure Zig handlers" {
    const State = struct {
        fn startup(_: *widgets.Application, _: *@This()) void {}
        fn shutdown() void {}
        fn cmd(_: glib.CommandLine) u8 {
            return 0;
        }
        fn changed(_: *@This()) void {}
        fn afterPaint() void {}
        fn rowActivated(_: *widgets.ListBoxRow, _: *@This()) void {}
        fn childActivated(_: *widgets.FlowBoxChild, _: *@This()) void {}
        fn click(_: *widgets.EventController, _: f64, _: f64, _: *@This()) void {}
        fn keyPressed(_: c_uint, _: c_uint, _: gdk.ModifierType, _: *@This()) bool {
            return false;
        }
        fn keyReleased(_: c_uint, _: c_uint, _: gdk.ModifierType, _: *@This()) void {}
    };
    const T = State;
    _ = @TypeOf(&onStartup);
    _ = @TypeOf(&onShutdown);
    _ = @TypeOf(&onCommandLine);
    _ = @TypeOf(&onChanged);
    _ = @TypeOf(&onSettingChanged);
    _ = @TypeOf(&onAfterPaint);
    _ = @TypeOf(&onRowActivated);
    _ = @TypeOf(&onChildActivated);
    _ = @TypeOf(&onPressed);
    _ = @TypeOf(&onReleased);
    _ = @TypeOf(&onKeyPressed);
    _ = @TypeOf(&onKeyReleased);
    comptime {
        std.debug.assert(@TypeOf(T.startup) == fn (*widgets.Application, *T) void);
        std.debug.assert(@TypeOf(T.shutdown) == fn () void);
        std.debug.assert(@TypeOf(T.cmd) == fn (glib.CommandLine) u8);
        std.debug.assert(@TypeOf(T.changed) == fn (*T) void);
        std.debug.assert(@TypeOf(T.afterPaint) == fn () void);
        std.debug.assert(@TypeOf(T.rowActivated) == fn (*widgets.ListBoxRow, *T) void);
        std.debug.assert(@TypeOf(T.childActivated) == fn (*widgets.FlowBoxChild, *T) void);
        std.debug.assert(@TypeOf(T.click) == fn (*widgets.EventController, f64, f64, *T) void);
        std.debug.assert(@TypeOf(T.keyPressed) == fn (c_uint, c_uint, gdk.ModifierType, *T) bool);
        std.debug.assert(@TypeOf(T.keyReleased) == fn (c_uint, c_uint, gdk.ModifierType, *T) void);
    }
}
