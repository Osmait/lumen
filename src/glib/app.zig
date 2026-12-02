//! GApplicationCommandLine and GLib print-handler wrappers.

const std = @import("std");
const c = @import("c");
const io = @import("io.zig");

pub const CommandLine = struct {
    ptr: *c.GApplicationCommandLine,

    pub fn fromRaw(raw: *c.GApplicationCommandLine) CommandLine {
        return .{ .ptr = raw };
    }

    pub fn ref(self: CommandLine) CommandLine {
        return .{ .ptr = @ptrCast(c.g_object_ref(self.ptr)) };
    }

    pub fn unref(self: CommandLine) void {
        c.g_object_unref(self.ptr);
    }

    pub fn setExitStatus(self: CommandLine, status: c_int) void {
        c.g_application_command_line_set_exit_status(self.ptr, status);
    }

    pub fn cwd(self: CommandLine) ?[:0]const u8 {
        return std.mem.span(c.g_application_command_line_get_cwd(self.ptr) orelse return null);
    }

    pub fn stdinStream(self: CommandLine) ?io.InputStream {
        return .{ .ptr = c.g_application_command_line_get_stdin(self.ptr) orelse return null };
    }

    pub fn print(self: CommandLine, text: [:0]const u8) void {
        c.g_application_command_line_print(self.ptr, "%s", text.ptr);
    }

    pub fn printErrLine(self: CommandLine, prefix: [:0]const u8, text: [:0]const u8) void {
        c.g_application_command_line_printerr(self.ptr, "%s%s\n", prefix.ptr, text.ptr);
    }
};

pub fn setPrintHandler(comptime handler: fn ([:0]const u8) void) void {
    const Trampoline = struct {
        fn call(message: [*:0]const u8) callconv(.c) void {
            handler(std.mem.span(message));
        }
    };
    _ = c.g_set_print_handler(&Trampoline.call);
}
