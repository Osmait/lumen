//! Comptime-checked GObject/GTK4 signal connection helpers.

const std = @import("std");
const glib = @import("glib");
const gdk = @import("gdk.zig");
const widgets = @import("widgets.zig");

pub fn connect(
    instance: anytype,
    comptime signal: [:0]const u8,
    handler: anytype,
    data: ?*anyopaque,
) void {
    _ = connectId(instance, signal, handler, data);
}

pub fn connectId(
    instance: anytype,
    comptime signal: [:0]const u8,
    handler: anytype,
    data: ?*anyopaque,
) glib.SignalId {
    comptime assertSignalHandler(signal, @TypeOf(handler));
    return glib.object.connectData(instance, signal.ptr, @ptrCast(handler), data);
}

fn assertSignalHandler(comptime signal: [:0]const u8, comptime Handler: type) void {
    const ptr = @typeInfo(Handler);
    if (ptr != .pointer or ptr.pointer.size != .one) {
        @compileError("connect handler must be a function pointer");
    }
    const child = @typeInfo(ptr.pointer.child);
    if (child != .@"fn") @compileError("connect handler must point to a function");
    const fn_info = child.@"fn";
    if (!std.meta.eql(fn_info.attrs.@"callconv", std.builtin.CallingConvention.c)) {
        @compileError("connect handler for signal '" ++ signal ++ "' must use callconv(.c)");
    }
    const params = fn_info.param_types;
    if (params.len < 2) @compileError("connect handler must accept instance and user_data");
    if (@typeInfo(params[0].?) != .pointer) {
        @compileError("connect handler first parameter must be a pointer");
    }
    if (params[params.len - 1].? != ?*anyopaque) {
        @compileError("connect handler last parameter must be ?*anyopaque");
    }
    const ret = fn_info.return_type.?;
    if (std.mem.eql(u8, signal, "startup") or
        std.mem.eql(u8, signal, "shutdown") or
        std.mem.eql(u8, signal, "changed") or
        std.mem.eql(u8, signal, "after-paint"))
    {
        if (params.len != 2 or ret != void) {
            @compileError("signal '" ++ signal ++ "' requires fn(instance, ?*anyopaque) void");
        }
    } else if (std.mem.eql(u8, signal, "command-line")) {
        if (params.len != 3 or params[1].? != *glib.CommandLineRaw or ret != c_int) {
            @compileError("signal 'command-line' requires fn(instance, *glib.CommandLineRaw, ?*anyopaque) c_int");
        }
    } else if (std.mem.eql(u8, signal, "row-activated")) {
        if (params.len != 3 or params[1].? != *widgets.ListBoxRow or ret != void) {
            @compileError("signal 'row-activated' requires fn(instance, *gtk.ListBoxRow, ?*anyopaque) void");
        }
    } else if (std.mem.eql(u8, signal, "child-activated")) {
        if (params.len != 3 or params[1].? != *widgets.FlowBoxChild or ret != void) {
            @compileError("signal 'child-activated' requires fn(instance, *gtk.FlowBoxChild, ?*anyopaque) void");
        }
    } else if (std.mem.eql(u8, signal, "pressed") or std.mem.eql(u8, signal, "released")) {
        if (params.len != 5 or
            params[1].? != c_int or
            params[2].? != f64 or
            params[3].? != f64 or
            ret != void)
        {
            @compileError("signal '" ++ signal ++ "' requires fn(instance, c_int, f64, f64, ?*anyopaque) void");
        }
    } else if (std.mem.eql(u8, signal, "key-pressed")) {
        if (params.len != 5 or
            params[1].? != c_uint or
            params[2].? != c_uint or
            params[3].? != gdk.ModifierType or
            ret != glib.gboolean)
        {
            @compileError("signal 'key-pressed' requires fn(instance, c_uint, c_uint, gdk.ModifierType, ?*anyopaque) glib.gboolean");
        }
    } else if (std.mem.eql(u8, signal, "key-released")) {
        if (params.len != 5 or
            params[1].? != c_uint or
            params[2].? != c_uint or
            params[3].? != gdk.ModifierType or
            ret != void)
        {
            @compileError("signal 'key-released' requires fn(instance, c_uint, c_uint, gdk.ModifierType, ?*anyopaque) void");
        }
    } else if (std.mem.startsWith(u8, signal, "changed::")) {
        if (params.len != 3 or params[1].? != [*:0]const u8 or ret != void) {
            @compileError("signal 'changed::*' requires fn(instance, [*:0]const u8, ?*anyopaque) void");
        }
    }
}

test "connect validates handler signatures at comptime" {
    const dummy_startup = struct {
        fn cb(_: *widgets.Application, _: ?*anyopaque) callconv(.c) void {}
    }.cb;
    const dummy_key = struct {
        fn cb(_: *widgets.EventControllerKey, _: c_uint, _: c_uint, _: gdk.ModifierType, _: ?*anyopaque) callconv(.c) glib.gboolean {
            return 0;
        }
    }.cb;
    const dummy_cmd = struct {
        fn cb(_: *glib.Application, _: *glib.CommandLineRaw, _: ?*anyopaque) callconv(.c) c_int {
            return 0;
        }
    }.cb;
    const dummy_row = struct {
        fn cb(_: *widgets.ListBox, _: *widgets.ListBoxRow, _: ?*anyopaque) callconv(.c) void {}
    }.cb;
    const dummy_changed_key = struct {
        fn cb(_: *glib.Settings, _: [*:0]const u8, _: ?*anyopaque) callconv(.c) void {}
    }.cb;
    comptime {
        assertSignalHandler("startup", @TypeOf(&dummy_startup));
        assertSignalHandler("key-pressed", @TypeOf(&dummy_key));
        assertSignalHandler("command-line", @TypeOf(&dummy_cmd));
        assertSignalHandler("row-activated", @TypeOf(&dummy_row));
        assertSignalHandler("changed::color-scheme", @TypeOf(&dummy_changed_key));
    }
}
