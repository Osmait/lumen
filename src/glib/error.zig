//! GLib error logging and GLib-owned C string helpers.

const std = @import("std");
const c = @import("c");

/// Logs a GError, if there is one, as a warning under `scope` ("<what>:
/// <its message>"), and frees it.
pub fn warnError(
    comptime scope: @TypeOf(.enum_literal),
    err: ?*c.GError,
    comptime what: []const u8,
    args: anytype,
) void {
    const gerror = err orelse return;
    defer c.g_error_free(gerror);
    std.log.scoped(scope).warn(what ++ ": {s}", args ++ .{gerror.message});
}

/// A heap-allocated C string owned by GLib, freed with `g_free`.
pub const OwnedString = struct {
    ptr: [*:0]u8,

    pub fn slice(self: OwnedString) [:0]const u8 {
        return std.mem.span(self.ptr);
    }

    pub fn deinit(self: OwnedString) void {
        c.g_free(self.ptr);
    }
};
