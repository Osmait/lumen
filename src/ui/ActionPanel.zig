//! The action panel (Ctrl K): the selected row's actions, floating over the
//! results. Ui owns one; `Ui.openPanel` fills it from the selection, the
//! keyboard moves in it while it is open, and Enter or a click runs the
//! chosen entry through `Ui.performEntry`.
//!
//! It is open exactly while it lists entries: they may point into an
//! extension's answer that is freed when the rows are rebuilt, so closing
//! forgets them.

const std = @import("std");
const assert = std.debug.assert;
const gtk = @import("gtk");
const item_mod = @import("../item.zig");
const widgets = @import("widgets.zig");
const Ui = @import("Ui.zig");

const ActionPanel = @This();

box: *gtk.Box = undefined,
list: *gtk.ListBox = undefined,
/// The actions listed, empty while closed.
entries: []const item_mod.Entry = &.{},
selected: usize = 0,

/// Makes the panel's widgets, hidden, over the top right corner of the
/// results. A click on a row runs it on `ui`'s selection.
pub fn build(panel: *ActionPanel, ui: *Ui, overlay: *gtk.Overlay) void {
    panel.box = widgets.vbox(0);
    gtk.addClass(panel.box, "actions");
    gtk.setHalign(panel.box, .end);
    gtk.setValign(panel.box, .start);
    gtk.append(panel.box, widgets.label("Actions", "actions-title"));
    panel.list = gtk.listBox();
    gtk.setFocusable(panel.list, false);
    widgets.connect(panel.list, "row-activated", &onRowActivated, ui);
    gtk.append(panel.box, panel.list);
    gtk.setVisible(panel.box, false);
    overlay.addOverlay(gtk.widget(panel.box));
}

pub fn isOpen(panel: *const ActionPanel) bool {
    return panel.entries.len > 0;
}

/// Lists `entries` and opens on the first.
pub fn show(panel: *ActionPanel, entries: []const item_mod.Entry) void {
    // Every item has a primary action: the panel is never empty, and the
    // keys that move in it count on that.
    assert(entries.len > 0);
    panel.entries = entries;
    panel.list.removeAll();
    for (entries) |entry| {
        const row = gtk.listBoxRow();
        const box = widgets.hbox(8);
        const label_widget = widgets.label(entry.label, null);
        gtk.setHexpand(label_widget, true);
        gtk.append(box, label_widget);
        if (entry.keys.len > 0) {
            const keys_label = widgets.label(entry.keys, widgets.css_class.keys);
            gtk.setValign(keys_label, .center);
            gtk.append(box, keys_label);
        }
        row.setChild(gtk.widget(box));
        panel.list.append(gtk.widget(row));
    }
    assert(panel.isOpen());
    panel.select(0);
    gtk.setVisible(panel.box, true);
}

/// Stands the panel on the pieces. Opening from the bottom (a footer, or
/// the search bar below) it is aligned to the surface's bottom edge, and the
/// surface keeps its full height while the pieces are only as tall as their
/// rows: with few results the panel hung in the clear part under them. The
/// clear height under the last piece showing is added to its bottom margin.
pub fn standOn(panel: *ActionPanel, column: *gtk.Box) void {
    const box = gtk.widget(panel.box);
    box.setMarginBottom(0);
    if (box.valign() != .end) return;
    const pieces = gtk.widget(column);
    const surface = pieces.parent() orelse return;
    var last = pieces.lastChild();
    while (last) |piece| {
        if (piece.isVisible()) break;
        last = piece.prevSibling();
    }
    const piece = last orelse return;
    const column_bounds = pieces.computeBounds(surface) orelse return;
    const piece_bounds = piece.computeBounds(surface) orelse return;
    const column_bottom = column_bounds.origin.y + column_bounds.size.height;
    const piece_bottom = piece_bounds.origin.y + piece_bounds.size.height;
    const clear_px: c_int = @intFromFloat(@max(column_bottom - piece_bottom, 0));
    box.setMarginBottom(clear_px);
}

pub fn close(panel: *ActionPanel) void {
    panel.entries = &.{};
    gtk.setVisible(panel.box, false);
    assert(!panel.isOpen());
}

pub fn select(panel: *ActionPanel, entry_index: usize) void {
    assert(entry_index < panel.entries.len);
    panel.selected = entry_index;
    const row = panel.list.rowAtIndex(@intCast(entry_index));
    panel.list.selectRow(row);
}

fn onRowActivated(_: *gtk.ListBox, row: *gtk.ListBoxRow, data: ?*anyopaque) callconv(.c) void {
    const ui: *Ui = @ptrCast(@alignCast(data));
    const raw_index = row.index();
    if (raw_index < 0) return;
    const entry_index: usize = @intCast(raw_index);
    if (entry_index < ui.panel.entries.len) ui.performEntry(ui.panel.entries[entry_index]);
    ui.refocusSearch();
}
