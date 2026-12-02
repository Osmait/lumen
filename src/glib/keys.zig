//! GDK keyval and modifier parsing for keymaps.

const std = @import("std");
const c = @import("c");

pub const ctrl_mask: u32 = c.GDK_CONTROL_MASK;
pub const alt_mask: u32 = c.GDK_ALT_MASK;
pub const shift_mask: u32 = c.GDK_SHIFT_MASK;
pub const super_mask: u32 = c.GDK_SUPER_MASK;
pub const return_key: c_uint = c.GDK_KEY_Return;

const key_name_bytes_max = 64;

pub const Keys = struct {
    keyval: c_uint,
    modifiers: u32,

    pub fn hasShortcutModifier(self: Keys) bool {
        return self.modifiers & (ctrl_mask | alt_mask | super_mask) != 0;
    }
};

const Modifier = struct { name: []const u8, mask: u32 };

const modifiers = [_]Modifier{
    .{ .name = "ctrl", .mask = ctrl_mask },
    .{ .name = "control", .mask = ctrl_mask },
    .{ .name = "alt", .mask = alt_mask },
    .{ .name = "shift", .mask = shift_mask },
    .{ .name = "super", .mask = super_mask },
};

/// "ctrl+shift+g", "alt+F5", "super+space": modifiers, then a key named as
/// GDK names it (letters in either case). Null when it is not a key.
pub fn parse(text: []const u8) ?Keys {
    var modifiers_mask: u32 = 0;
    var parts = std.mem.splitScalar(u8, text, '+');
    var key_name: []const u8 = "";
    while (parts.next()) |part| {
        if (parts.peek() == null) {
            key_name = part;
            break;
        }
        modifiers_mask |= modifierMask(part) orelse return null;
    }
    if (key_name.len == 0 or key_name.len > key_name_bytes_max) return null;
    var name_terminated: [key_name_bytes_max + 1:0]u8 = @splat(0);
    @memcpy(name_terminated[0..key_name.len], key_name);
    if (key_name.len == 1) name_terminated[0] = std.ascii.toLower(key_name[0]);
    const keyval = c.gdk_keyval_from_name(&name_terminated);
    if (keyval == 0 or keyval == c.GDK_KEY_VoidSymbol) return null;
    return .{ .keyval = c.gdk_keyval_to_lower(keyval), .modifiers = modifiers_mask };
}

fn modifierMask(name: []const u8) ?u32 {
    for (modifiers) |modifier| {
        if (std.ascii.eqlIgnoreCase(name, modifier.name)) return modifier.mask;
    }
    return null;
}

test "parse handles modifiers, case folding and invalid key names" {
    const ctrl_g = parse("ctrl+g").?;
    try std.testing.expectEqual(ctrl_mask, ctrl_g.modifiers);
    try std.testing.expectEqual(@as(c_uint, 'g'), ctrl_g.keyval);
    try std.testing.expectEqual(parse("Ctrl+Shift+G").?.keyval, ctrl_g.keyval);
    try std.testing.expectEqual(
        ctrl_mask | shift_mask,
        parse("ctrl+shift+g").?.modifiers,
    );
    try std.testing.expectEqual(return_key, parse("alt+Return").?.keyval);
    try std.testing.expect(parse("hyper+g") == null);
    try std.testing.expect(parse("ctrl+nosuchkey") == null);
    try std.testing.expect(parse("ctrl+") == null);
}
