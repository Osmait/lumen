//! GDK keyval and modifier parsing for keymaps.

const std = @import("std");
const raw = @import("c");

pub const ModifierType = c_uint;

comptime {
    std.debug.assert(ModifierType == raw.GdkModifierType);
}

pub const ctrl_mask: u32 = raw.GDK_CONTROL_MASK;
pub const alt_mask: u32 = raw.GDK_ALT_MASK;
pub const shift_mask: u32 = raw.GDK_SHIFT_MASK;
pub const super_mask: u32 = raw.GDK_SUPER_MASK;

pub const key = struct {
    pub const BackSpace: c_uint = raw.GDK_KEY_BackSpace;
    pub const Return: c_uint = raw.GDK_KEY_Return;
    pub const Escape: c_uint = raw.GDK_KEY_Escape;
    pub const Up: c_uint = raw.GDK_KEY_Up;
    pub const Down: c_uint = raw.GDK_KEY_Down;
    pub const Left: c_uint = raw.GDK_KEY_Left;
    pub const Right: c_uint = raw.GDK_KEY_Right;
    pub const Page_Up: c_uint = raw.GDK_KEY_Page_Up;
    pub const Page_Down: c_uint = raw.GDK_KEY_Page_Down;
    pub const KP_Enter: c_uint = raw.GDK_KEY_KP_Enter;
    pub const KP_Left: c_uint = raw.GDK_KEY_KP_Left;
    pub const KP_Up: c_uint = raw.GDK_KEY_KP_Up;
    pub const KP_Right: c_uint = raw.GDK_KEY_KP_Right;
    pub const KP_Down: c_uint = raw.GDK_KEY_KP_Down;
    pub const KP_Page_Up: c_uint = raw.GDK_KEY_KP_Page_Up;
    pub const KP_Page_Down: c_uint = raw.GDK_KEY_KP_Page_Down;
    pub const Shift_L: c_uint = raw.GDK_KEY_Shift_L;
    pub const Control_L: c_uint = raw.GDK_KEY_Control_L;
    pub const Alt_L: c_uint = raw.GDK_KEY_Alt_L;
    pub const Alt_R: c_uint = raw.GDK_KEY_Alt_R;
    pub const Super_L: c_uint = raw.GDK_KEY_Super_L;
    pub const Hyper_R: c_uint = raw.GDK_KEY_Hyper_R;
    pub const ISO_Lock: c_uint = raw.GDK_KEY_ISO_Lock;
    pub const ISO_Level3_Shift: c_uint = raw.GDK_KEY_ISO_Level3_Shift;
    pub const ISO_Group_Lock: c_uint = raw.GDK_KEY_ISO_Group_Lock;
    pub const ISO_Level5_Shift: c_uint = raw.GDK_KEY_ISO_Level5_Shift;
    pub const ISO_Level5_Lock: c_uint = raw.GDK_KEY_ISO_Level5_Lock;
    pub const Mode_switch: c_uint = raw.GDK_KEY_Mode_switch;
    pub const Num_Lock: c_uint = raw.GDK_KEY_Num_Lock;
    pub const a: c_uint = raw.GDK_KEY_a;
    pub const c: c_uint = raw.GDK_KEY_c;
    pub const j: c_uint = raw.GDK_KEY_j;
    pub const k: c_uint = raw.GDK_KEY_k;
    pub const n: c_uint = raw.GDK_KEY_n;
    pub const o: c_uint = raw.GDK_KEY_o;
    pub const p: c_uint = raw.GDK_KEY_p;
    pub const v: c_uint = raw.GDK_KEY_v;
    pub const x: c_uint = raw.GDK_KEY_x;
    pub const z: c_uint = raw.GDK_KEY_z;
};

pub const return_key: c_uint = key.Return;

pub fn toLower(keyval: c_uint) c_uint {
    return raw.gdk_keyval_to_lower(keyval);
}

pub fn toUnicode(keyval: c_uint) u32 {
    return raw.gdk_keyval_to_unicode(keyval);
}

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
    const keyval = raw.gdk_keyval_from_name(&name_terminated);
    if (keyval == 0 or keyval == raw.GDK_KEY_VoidSymbol) return null;
    return .{ .keyval = raw.gdk_keyval_to_lower(keyval), .modifiers = modifiers_mask };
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
