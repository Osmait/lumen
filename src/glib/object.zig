//! GObject, GBytes, GListModel, GAppInfoMonitor, GSettings and GTask wrappers.

const std = @import("std");
const c = @import("c");
const errors = @import("error.zig");

pub const gboolean = c_int;
pub const SignalId = c_ulong;

comptime {
    std.debug.assert(gboolean == c.gboolean);
}

pub const Object = opaque {
    pub fn ref(self: *Object) *Object {
        return @ptrCast(c.g_object_ref(self));
    }

    pub fn refSink(self: *Object) *Object {
        return @ptrCast(c.g_object_ref_sink(self));
    }

    pub fn unref(self: *Object) void {
        c.g_object_unref(self);
    }
};

pub const AsyncResult = opaque {};

pub fn ref(obj: anytype) @TypeOf(obj) {
    return @ptrCast(c.g_object_ref(@ptrCast(obj)));
}

pub fn refSink(obj: anytype) @TypeOf(obj) {
    return @ptrCast(c.g_object_ref_sink(@ptrCast(obj)));
}

pub fn unref(obj: anytype) void {
    c.g_object_unref(@ptrCast(obj));
}

pub fn unrefPtr(ptr: ?*anyopaque) callconv(.c) void {
    if (ptr) |object_ptr| c.g_object_unref(object_ptr);
}

pub fn setData(obj: anytype, key: [*:0]const u8, data: ?*anyopaque) void {
    c.g_object_set_data(@ptrCast(obj), key, data);
}

pub fn getData(obj: anytype, key: [*:0]const u8) ?*anyopaque {
    return c.g_object_get_data(@ptrCast(obj), key);
}

pub fn disconnect(obj: anytype, handler_id: SignalId) void {
    c.g_signal_handler_disconnect(@ptrCast(obj), handler_id);
}

pub fn connectData(
    obj: anytype,
    signal: [*:0]const u8,
    handler: *const anyopaque,
    data: ?*anyopaque,
) SignalId {
    return c.g_signal_connect_data(@ptrCast(obj), signal, @ptrCast(handler), data, null, 0);
}

pub const Bytes = opaque {
    pub fn new(data: []const u8) *Bytes {
        return @ptrCast(c.g_bytes_new(data.ptr, data.len));
    }

    pub fn newStatic(data: []const u8) *Bytes {
        return @ptrCast(c.g_bytes_new_static(data.ptr, data.len));
    }

    pub fn raw(self: *Bytes) *c.GBytes {
        return @ptrCast(self);
    }

    pub fn unref(self: *Bytes) void {
        c.g_bytes_unref(@ptrCast(self));
    }
};

pub const ListModel = opaque {
    pub fn len(self: *ListModel) u32 {
        return c.g_list_model_get_n_items(@ptrCast(self));
    }

    pub fn item(self: *ListModel, index: u32) ?*Object {
        return @ptrCast(c.g_list_model_get_item(@ptrCast(self), index));
    }

    pub fn itemAs(self: *ListModel, comptime T: type, index: u32) ?*T {
        return @ptrCast(c.g_list_model_get_item(@ptrCast(self), index));
    }
};

pub const AppInfoMonitor = opaque {
    pub fn get() *AppInfoMonitor {
        return @ptrCast(c.g_app_info_monitor_get());
    }

    pub fn unref(self: *AppInfoMonitor) void {
        c.g_object_unref(@ptrCast(self));
    }
};

pub const Settings = opaque {
    /// Opens `schema_id` only if both the schema and `key` exist, because
    /// `g_settings_new` aborts the process on a missing schema.
    pub fn openIfKeyExists(schema_id: [*:0]const u8, key: [*:0]const u8) ?*Settings {
        const source = c.g_settings_schema_source_get_default() orelse return null;
        const schema = c.g_settings_schema_source_lookup(source, schema_id, 1) orelse return null;
        defer c.g_settings_schema_unref(schema);
        if (c.g_settings_schema_has_key(schema, key) == 0) return null;
        return @ptrCast(c.g_settings_new(schema_id));
    }

    pub fn getString(self: *Settings, key: [*:0]const u8) errors.OwnedString {
        return .{ .ptr = c.g_settings_get_string(@ptrCast(self), key) };
    }

    pub fn unref(self: *Settings) void {
        c.g_object_unref(@ptrCast(self));
    }
};

pub const Task = opaque {
    pub fn runPointer(
        comptime Context: type,
        comptime Result: type,
        context: *Context,
        comptime work: fn (*Context) ?*Result,
        comptime destroy_result: ?*const fn (?*anyopaque) callconv(.c) void,
        comptime on_done: fn (*Context, ?*Result) void,
    ) void {
        const Trampoline = struct {
            fn threadFn(
                task: *c.GTask,
                _: ?*c.GObject,
                data: ?*anyopaque,
                _: ?*c.GCancellable,
            ) callconv(.c) void {
                const ctx: *Context = @ptrCast(@alignCast(data.?));
                const result = work(ctx);
                c.g_task_return_pointer(task, @ptrCast(result), destroy_result);
            }

            fn readyFn(
                _: ?*c.GObject,
                async_result: *c.GAsyncResult,
                data: ?*anyopaque,
            ) callconv(.c) void {
                const ctx: *Context = @ptrCast(@alignCast(data.?));
                const raw_ptr = c.g_task_propagate_pointer(@ptrCast(async_result), null);
                const result: ?*Result = if (raw_ptr) |p| @ptrCast(@alignCast(p)) else null;
                on_done(ctx, result);
            }
        };
        const task = c.g_task_new(null, null, &Trampoline.readyFn, context);
        c.g_task_set_task_data(task, context, null);
        c.g_task_run_in_thread(task, &Trampoline.threadFn);
        c.g_object_unref(task);
    }
};

test "Bytes.new, Bytes.newStatic and missing Settings schema are safe" {
    const owned = Bytes.new("hello");
    owned.unref();

    const static_bytes = Bytes.newStatic("static");
    static_bytes.unref();

    try std.testing.expect(Settings.openIfKeyExists("org.lumen.nonexistent.schema.xyz", "key") == null);
}
