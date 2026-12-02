//! gtk4-layer-shell wrappers for Wayland overlay windows.

const c = @import("c");
const gdk = @import("gdk.zig");
const widgets = @import("widgets.zig");

pub const Layer = enum(c_int) {
    overlay = c.GTK_LAYER_SHELL_LAYER_OVERLAY,
};

pub const Edge = enum(c_int) {
    left = c.GTK_LAYER_SHELL_EDGE_LEFT,
    right = c.GTK_LAYER_SHELL_EDGE_RIGHT,
    top = c.GTK_LAYER_SHELL_EDGE_TOP,
    bottom = c.GTK_LAYER_SHELL_EDGE_BOTTOM,
};

pub const KeyboardMode = enum(c_int) {
    none = c.GTK_LAYER_SHELL_KEYBOARD_MODE_NONE,
    exclusive = c.GTK_LAYER_SHELL_KEYBOARD_MODE_EXCLUSIVE,
};

pub fn initForWindow(win: *widgets.Window) void {
    c.gtk_layer_init_for_window(@ptrCast(win));
}

pub fn setLayer(win: *widgets.Window, layer: Layer) void {
    c.gtk_layer_set_layer(@ptrCast(win), @backingInt(layer));
}

pub fn setKeyboardMode(win: *widgets.Window, mode: KeyboardMode) void {
    c.gtk_layer_set_keyboard_mode(@ptrCast(win), @backingInt(mode));
}

pub fn setNamespace(win: *widgets.Window, namespace: [*:0]const u8) void {
    c.gtk_layer_set_namespace(@ptrCast(win), namespace);
}

pub fn setAnchor(win: *widgets.Window, edge: Edge, anchor: bool) void {
    c.gtk_layer_set_anchor(@ptrCast(win), @backingInt(edge), @intFromBool(anchor));
}

pub fn setMargin(win: *widgets.Window, edge: Edge, margin_px: c_int) void {
    c.gtk_layer_set_margin(@ptrCast(win), @backingInt(edge), margin_px);
}

pub fn setMonitor(win: *widgets.Window, monitor: ?*gdk.Monitor) void {
    c.gtk_layer_set_monitor(@ptrCast(win), @ptrCast(monitor));
}

pub fn setExclusiveZone(win: *widgets.Window, zone: c_int) void {
    c.gtk_layer_set_exclusive_zone(@ptrCast(win), zone);
}
