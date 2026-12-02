//! GLib environment, XDG directories, PATH lookup and shell argv parsing.

const std = @import("std");
const c = @import("c");

pub fn get(name: [*:0]const u8) ?[:0]const u8 {
    const value = c.g_getenv(name) orelse return null;
    return std.mem.span(value);
}

pub fn getNonEmpty(name: [*:0]const u8) ?[:0]const u8 {
    const value = get(name) orelse return null;
    return if (value.len > 0) value else null;
}

pub fn homeDir() [:0]const u8 {
    return std.mem.span(c.g_get_home_dir());
}

pub fn userConfigDir() [:0]const u8 {
    return std.mem.span(c.g_get_user_config_dir());
}

pub fn userDataDir() [:0]const u8 {
    return std.mem.span(c.g_get_user_data_dir());
}

pub fn userCacheDir() [:0]const u8 {
    return std.mem.span(c.g_get_user_cache_dir());
}

pub const SystemDirsIter = struct {
    cursor: [*:null]const ?[*:0]const u8,

    pub fn next(self: *SystemDirsIter) ?[:0]const u8 {
        const dir = self.cursor[0] orelse return null;
        self.cursor += 1;
        return std.mem.span(dir);
    }
};

pub fn systemDataDirs() SystemDirsIter {
    return .{ .cursor = c.g_get_system_data_dirs() };
}

pub fn findProgramInPath(name: [:0]const u8) bool {
    const program_path = c.g_find_program_in_path(name.ptr) orelse return false;
    c.g_free(program_path);
    return true;
}

/// Splits `command` like a POSIX shell using `g_shell_parse_argv`. Returns null
/// when the command cannot be parsed (e.g. an unclosed quote).
pub fn shellParseArgv(
    arena: std.mem.Allocator,
    command: []const u8,
) std.mem.Allocator.Error!?[]const [:0]const u8 {
    const command_z = try arena.dupeSentinel(u8, command, 0);
    var argv: ?[*]?[*:0]u8 = null;
    if (c.g_shell_parse_argv(command_z, null, &argv, null) == 0) return null;
    defer c.g_strfreev(argv);
    var list: std.ArrayList([:0]const u8) = .empty;
    var index: usize = 0;
    while (argv.?[index]) |word| : (index += 1) {
        try list.append(arena, try arena.dupeSentinel(u8, std.mem.span(word), 0));
    }
    return list.items;
}

test "homeDir, userConfigDir and findProgramInPath return expected values" {
    try std.testing.expect(homeDir().len > 0);
    try std.testing.expect(userConfigDir().len > 0);
    try std.testing.expect(findProgramInPath("sh"));
    try std.testing.expect(!findProgramInPath("lumen-nonexistent-program-xyz"));
}

test "shellParseArgv splits quoted arguments and rejects unclosed quotes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const parsed = (try shellParseArgv(arena, "code --wait \"my file.txt\"")).?;
    try std.testing.expectEqual(@as(usize, 3), parsed.len);
    try std.testing.expectEqualStrings("code", parsed[0]);
    try std.testing.expectEqualStrings("--wait", parsed[1]);
    try std.testing.expectEqualStrings("my file.txt", parsed[2]);

    try std.testing.expect((try shellParseArgv(arena, "\"unclosed")) == null);
}
