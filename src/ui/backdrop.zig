//! Closing on a click outside: clear full-screen layers under the window,
//! one per monitor, and the clear part of the window itself.

const gtk = @import("gtk");
const item_mod = @import("../item.zig");
const Ui = @import("Ui.zig");

/// The backdrops' CSS class and their layer-shell namespace (compositor
/// rules can match it).
const backdrop_name = "lumen-backdrop";

pub fn makeBackdrop(ui: *Ui) *gtk.Window {
    const window = gtk.plainWindow();
    gtk.addClass(window, backdrop_name);
    window.setDecorated(false);
    gtk.layer_shell.initForWindow(window);
    gtk.layer_shell.setLayer(window, .overlay);
    gtk.layer_shell.setKeyboardMode(window, .none);
    gtk.layer_shell.setNamespace(window, backdrop_name);
    const edges = [_]gtk.layer_shell.Edge{ .left, .right, .top, .bottom };
    for (edges) |edge| gtk.layer_shell.setAnchor(window, edge, true);
    // Over the bars too: a click on them closes Lumen as well.
    gtk.layer_shell.setExclusiveZone(window, -1);
    const click = gtk.EventController.newClick();
    gtk.connect(click, "pressed", &onBackdropPressed, ui);
    gtk.widget(window).addController(click);
    return window;
}

/// One backdrop per monitor, mapped before the window so they stack under it.
/// Makes and realizes one per monitor, hidden: the first show used to create
/// each full-screen layer (its surface and renderer) while the user waited.
pub fn prewarmBackdrops(ui: *Ui) void {
    if (Ui.testMode()) return;
    const display = gtk.gdk.Display.default() orelse return;
    const monitors = display.monitors();
    const monitor_count = @min(monitors.len(), ui.backdrops.len);
    for (ui.backdrops[0..monitor_count], 0..) |*slot, i| {
        if (slot.* != null) continue;
        const monitor = monitors.itemAs(gtk.gdk.Monitor, @intCast(i)) orelse continue;
        defer monitor.unref();
        const backdrop = makeBackdrop(ui);
        slot.* = backdrop;
        gtk.layer_shell.setMonitor(backdrop, monitor);
        gtk.widget(backdrop).realize();
    }
}

pub fn showBackdrops(ui: *Ui) void {
    if (Ui.testMode()) return;
    const display = gtk.gdk.Display.default() orelse return;
    const monitors = display.monitors();
    const monitor_count = @min(monitors.len(), ui.backdrops.len);
    for (&ui.backdrops, 0..) |*slot, i| {
        if (i >= monitor_count) {
            if (slot.*) |backdrop| gtk.setVisible(backdrop, false);
            continue;
        }
        const monitor = monitors.itemAs(gtk.gdk.Monitor, @intCast(i)) orelse continue;
        defer monitor.unref();
        const backdrop = slot.* orelse makeBackdrop(ui);
        slot.* = backdrop;
        gtk.layer_shell.setMonitor(backdrop, monitor);
        gtk.setVisible(backdrop, true);
    }
}

pub fn hideBackdrops(ui: *Ui) void {
    for (ui.backdrops) |slot| if (slot) |backdrop| gtk.setVisible(backdrop, false);
}

/// Whether the window point (x, y) falls on `piece`, when it shows.
pub fn isOn(ui: *Ui, piece: anytype, x: f64, y: f64) bool {
    const widget = gtk.widget(piece);
    if (!widget.isVisible()) return false;
    const bounds = widget.computeBounds(gtk.widget(ui.window)) orelse return false;
    const inside_x = x >= bounds.origin.x and x < bounds.origin.x + bounds.size.width;
    const inside_y = y >= bounds.origin.y and y < bounds.origin.y + bounds.size.height;
    return inside_x and inside_y;
}

pub fn onWindowPressed(
    gesture: *gtk.EventController,
    _: c_int,
    x: f64,
    y: f64,
    data: ?*anyopaque,
) callconv(.c) void {
    const self: *Ui = @ptrCast(@alignCast(data));
    // A press that closed the panel and was claimed never reached the list,
    // so the flag it set may still be up: this press is a new click, and a
    // row it lands on activates (MYP-445).
    self.suppress_next_activate = false;
    const on_pieces = isOn(self, self.search_bar.box, x, y) or
        isOn(self, self.results, x, y) or
        isOn(self, self.footer.box, x, y);
    if (self.panel.isOpen()) {
        if (isOn(self, gtk.widget(self.panel.box), x, y)) return;
        // Outside the action panel but on Lumen: only the panel closes.
        if (on_pieces) {
            self.suppress_next_activate = true;
            self.panel.close();
            _ = gesture.setGestureState(.claimed);
            return;
        }
    }
    if (!on_pieces) self.hide();
}

pub fn onBackdropPressed(
    _: *gtk.EventController,
    _: c_int,
    _: f64,
    _: f64,
    data: ?*anyopaque,
) callconv(.c) void {
    const self: *Ui = @ptrCast(@alignCast(data));
    self.hide();
}
