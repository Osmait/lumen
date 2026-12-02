//! Session D-Bus helpers.

const c = @import("c");
const errors = @import("error.zig");

/// Asks the session file manager (`org.freedesktop.FileManager1`) to show and
/// select `uri`. Passing the URI as a GVariant avoids shell/text parsing pitfalls.
pub fn showItemsInFileManager(
    uri: [*:0]const u8,
    comptime log_scope: @TypeOf(.enum_literal),
) void {
    const uris = [_][*:0]const u8{uri};
    const arguments = [_]*c.GVariant{
        c.g_variant_new_strv(&uris, 1),
        c.g_variant_new_string(""),
    };
    const parameters = c.g_variant_ref_sink(c.g_variant_new_tuple(&arguments, arguments.len));

    const Callbacks = struct {
        fn onBus(
            _: ?*c.GObject,
            result: *c.GAsyncResult,
            data: ?*anyopaque,
        ) callconv(.c) void {
            const params: *c.GVariant = @ptrCast(data.?);
            defer c.g_variant_unref(params);
            var err: ?*c.GError = null;
            const bus = c.g_bus_get_finish(result, &err) orelse
                return errors.warnError(log_scope, err, "show in folder", .{});
            defer c.g_object_unref(bus);
            c.g_dbus_connection_call(
                bus,
                "org.freedesktop.FileManager1",
                "/org/freedesktop/FileManager1",
                "org.freedesktop.FileManager1",
                "ShowItems",
                params,
                null,
                c.G_DBUS_CALL_FLAGS_NONE,
                -1,
                null,
                &onShowItems,
                null,
            );
        }

        fn onShowItems(
            source: ?*c.GObject,
            result: *c.GAsyncResult,
            _: ?*anyopaque,
        ) callconv(.c) void {
            var err: ?*c.GError = null;
            const reply = c.g_dbus_connection_call_finish(@ptrCast(source.?), result, &err) orelse
                return errors.warnError(log_scope, err, "show in folder", .{});
            c.g_variant_unref(reply);
        }
    };

    c.g_bus_get(c.G_BUS_TYPE_SESSION, null, &Callbacks.onBus, parameters);
}
