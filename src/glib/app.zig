//! GApplication, GApplicationCommandLine and GLib print-handler wrappers.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("c");
const io = @import("io.zig");

pub const CommandLineRaw = opaque {};

pub const ApplicationFlags = struct {
    handles_command_line: bool = false,
    is_launcher: bool = false,

    pub fn toRaw(self: ApplicationFlags) c_int {
        var flags: c_int = 0;
        if (self.handles_command_line) flags |= c.G_APPLICATION_HANDLES_COMMAND_LINE;
        if (self.is_launcher) flags |= c.G_APPLICATION_IS_LAUNCHER;
        return flags;
    }
};

pub const Application = opaque {
    pub fn isValidId(id: [*:0]const u8) bool {
        return c.g_application_id_is_valid(id) != 0;
    }

    pub fn hold(self: *Application) void {
        c.g_application_hold(@ptrCast(self));
    }

    pub fn quit(self: *Application) void {
        c.g_application_quit(@ptrCast(self));
    }

    pub fn register(self: *Application) bool {
        return c.g_application_register(@ptrCast(self), null, null) != 0;
    }

    pub fn isRemote(self: *Application) bool {
        return c.g_application_get_is_remote(@ptrCast(self)) != 0;
    }

    pub fn run(self: *Application, argv: []const ?[*:0]const u8) u8 {
        const argc = std.math.cast(c_int, argv.len) orelse return 1;
        const status = c.g_application_run(@ptrCast(self), argc, @ptrCast(@constCast(argv.ptr)));
        return std.math.cast(u8, status) orelse 1;
    }

    pub fn unref(self: *Application) void {
        c.g_object_unref(@ptrCast(self));
    }
};

pub const CommandLine = struct {
    ptr: *c.GApplicationCommandLine,

    pub const Args = struct {
        raw: [*]?[*:0]u8,
        count: usize,

        pub fn slice(self: Args) []const ?[*:0]u8 {
            return self.raw[0..self.count];
        }

        pub fn deinit(self: Args) void {
            c.g_strfreev(self.raw);
        }
    };

    pub fn fromPtr(raw_ptr: *CommandLineRaw) CommandLine {
        return .{ .ptr = @ptrCast(raw_ptr) };
    }

    /// A `CommandLine` that points at no GApplicationCommandLine, for tests
    /// that need one as a value and never call into it. Referencing it outside
    /// a test build is a compile error, so the daemon cannot forge one.
    pub const fromAddressForTest = if (builtin.is_test)
        fromAddress
    else
        @compileError("CommandLine.fromAddressForTest is for tests only");

    fn fromAddress(address: usize) CommandLine {
        return .{ .ptr = @ptrFromInt(address) };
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

    pub fn arguments(self: CommandLine) Args {
        var argc: c_int = 0;
        const argv = c.g_application_command_line_get_arguments(self.ptr, &argc);
        const count: usize = if (argc > 0) @intCast(argc) else 0;
        return .{ .raw = argv, .count = count };
    }

    pub fn stdinStream(self: CommandLine) ?io.InputStream {
        return .{ .ptr = c.g_application_command_line_get_stdin(self.ptr) orelse return null };
    }

    pub fn print(self: CommandLine, text: [:0]const u8) void {
        c.g_application_command_line_print(self.ptr, "%s", text.ptr);
    }

    pub fn printErr(self: CommandLine, text: [:0]const u8) void {
        c.g_application_command_line_printerr(self.ptr, "%s", text.ptr);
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

test "Application.isValidId accepts reverse-DNS IDs and rejects invalid ones" {
    try std.testing.expect(Application.isValidId("io.github.lumen"));
    try std.testing.expect(!Application.isValidId("bad"));
}
