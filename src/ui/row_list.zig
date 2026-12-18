//! The result rows: building them for the visible items, selecting one, and
//! scrolling it into view.
//!
//! A refresh calls `addSection` and `addItem` in row order. The first
//! `eager_rows` rows are built in the keystroke's frame; the rest wait in
//! `Ui.pending` and are built a few at a time after it (`onPendingRows`), or
//! all at once when something needs them sooner (`ensureRows`). Every row
//! has an entry in `Ui.rows`, in the same order as the widgets, and an item
//! row points at its item in `Ui.items`: the two lists, the widgets and the
//! selection move together, and the assertions here keep them so.
//!
//! In a grid (`Ui.grid_mode`) every cell is built at once and there are no
//! section rows, so a cell's index is its item's. Main thread only (GTK).

const std = @import("std");
const assert = std.debug.assert;
const core = @import("core");
const glib = @import("glib");
const gtk = @import("gtk");
const item_mod = @import("../item.zig");
const Item = item_mod.Item;
const detail_pane = @import("detail_pane.zig");
const themes = @import("themes.zig");
const widgets = @import("widgets.zig");
const window_layout = @import("window_layout.zig");
const HintTone = window_layout.HintTone;
const config = @import("config.zig");
const search = @import("search.zig");
const Ui = @import("Ui.zig");

/// `hint` shows the primary action while the row is selected, in place of
/// `accessory`.
pub const Row = struct {
    widget: RowWidget,
    item: ?usize,
    section: [:0]const u8 = "",
    hint: ?*gtk.Label = null,
    accessory: ?*gtk.Widget = null,
};

/// The GObject data an item's list row carries: its index in `rows` plus
/// one, since a pointer of 0 reads back as no data.
const row_index_data_key = "lumen-row";

/// A row of the list, or a cell of the grid (`grid_mode`).
const RowWidget = union(enum) {
    list_row: *gtk.ListBoxRow,
    grid_cell: *gtk.FlowBoxChild,

    fn widget(row_widget: RowWidget) *gtk.Widget {
        return switch (row_widget) {
            inline else => |typed| gtk.widget(typed),
        };
    }
};

/// A row not built yet: an item (its index) or a section title.
pub const Pending = union(enum) { item: usize, section: [:0]const u8 };

/// Rows built in the keystroke's frame: the ~8 the list shows and a few to
/// scroll into. Building all 61 file rows (~430 widgets) per key cost ~14 of
/// the view's 23 ms, because GTK laid out every one.
pub const eager_rows = 14;

/// Rows built per idle callback after the first frame (see `eager_rows`).
const pending_rows_per_idle = 16;

/// Room kept above the selection when scrolling up, so the section title
/// over the first item of a section stays in view.
const scroll_section_title_px = 30;

/// How close to the top edge a row may be before the list scrolls up.
const scroll_top_slack_px = 4;

/// Frames to wait for a new row's place before giving up scrolling to it.
const scroll_frames_max = 10;

comptime {
    // The first screen of every search is built in the keystroke's frame.
    assert(eager_rows > 0);
    // Rows built after the first frame come in smaller batches than the
    // first frame's, or an idle callback would take a frame of its own.
    assert(pending_rows_per_idle <= eager_rows + 2);
}

/// Scrolling to the selection once the rebuilt list has its layout.
pub const Scroll = struct {
    /// The tick callback waiting for the layout (0: none).
    tick: c_uint = 0,
    /// Set while `selectAfterRefresh` selects the first row (see there).
    suppressed: bool = false,
    tries: u8 = 0,
};

/// No rows (what they pointed to is going away).
pub fn clearRows(ui: *Ui) void {
    resetRows(ui);
    ui.primary = "";
}

/// Forgets the rows and the items behind them, and anything queued to
/// build them.
pub fn resetRows(ui: *Ui) void {
    _ = ui.query_arena.reset(Ui.arena_keep);
    ui.items = .empty;
    ui.rows = .empty;
    ui.pending = .empty;
    ui.pending_idle.cancel();
    ui.content_query.shown = null;
    ui.file_query.shown = null;
    ui.ext_list.shown = null;
    ui.selected = null;
    ui.list.removeAll();
}

pub fn addSection(ui: *Ui, title: [:0]const u8) void {
    // A grid has no sections: rows and items stay one to one there.
    if (ui.grid_mode or !ui.layout.show.section_titles) return;
    if (deferRow(ui, .{ .section = title })) return;
    buildSection(ui, title);
}

/// Queues the row and returns true when `eager_rows` rows are built already.
/// Returns false when the caller must build it now.
fn deferRow(ui: *Ui, pending_row: Pending) bool {
    const eager = ui.rows.items.len < eager_rows and ui.pending.items.len == 0;
    if (ui.grid_mode or eager) return false;
    if (!queueRow(&ui.pending, ui.query_arena.allocator(), pending_row)) return false;
    if (!ui.pending_idle.active()) {
        ui.pending_idle = glib.loop.addIdleFull(glib.loop.priority_low, Ui, ui, onPendingRows);
    }
    return true;
}

/// Queues `pending_row`. False when it could not be and none waits before
/// it: the caller builds it now. Out of memory with rows queued it is left
/// out, because built ahead of them, the rows queued earlier would come
/// after it, out of order (MYP-725).
fn queueRow(
    pending: *std.ArrayList(Pending),
    arena: std.mem.Allocator,
    pending_row: Pending,
) bool {
    pending.append(arena, pending_row) catch return pending.items.len > 0;
    return true;
}

/// The item of the last row that has one.
fn lastItemRow(ui: *const Ui) ?usize {
    var i = ui.rows.items.len;
    while (i > 0) {
        i -= 1;
        if (ui.rows.items[i].item) |item| return item;
    }
    return null;
}

/// Builds every queued row now.
pub fn ensureRows(ui: *Ui) void {
    ui.pending_idle.cancel();
    buildPending(ui, ui.pending.items.len);
}

/// Builds up to `row_count_max` of the queued rows, oldest first.
fn buildPending(ui: *Ui, row_count_max: usize) void {
    const built_count = @min(row_count_max, ui.pending.items.len);
    for (ui.pending.items[0..built_count]) |pending_row| switch (pending_row) {
        .item => |item_index| buildItemRow(ui, item_index),
        .section => |title| buildSection(ui, title),
    };
    // What is left moves to the front.
    @memmove(
        ui.pending.items[0 .. ui.pending.items.len - built_count],
        ui.pending.items[built_count..],
    );
    ui.pending.items.len -= built_count;
}

/// After the frame: the queued rows a few at a time, so a keystroke that
/// comes meanwhile is not kept waiting (it drops them).
fn onPendingRows(ui: *Ui) glib.loop.Control {
    buildPending(ui, pending_rows_per_idle);
    if (ui.pending.items.len > 0) return .keep;
    ui.pending_idle.clear();
    return .stop;
}

fn buildSection(ui: *Ui, title: [:0]const u8) void {
    // Room first: a widget without its `rows` entry would shift every later
    // row's index.
    ui.rows.ensureUnusedCapacity(ui.query_arena.allocator(), 1) catch return;
    const row = gtk.listBoxRow();
    gtk.addClass(row, "section");
    row.setSelectable(false);
    row.setActivatable(false);
    row.setChild(gtk.widget(widgets.label(title, "section-title")));
    ui.list.append(gtk.widget(row));
    ui.rows.appendAssumeCapacity(.{
        .widget = .{ .list_row = row },
        .item = null,
        .section = title,
    });
}

pub fn addItem(ui: *Ui, item_given: Item) void {
    var item = item_given;
    if (config.keyIcon(ui, item.key)) |icon| item.icon = icon;
    const arena = ui.query_arena.allocator();
    const item_index = ui.items.items.len;
    ui.items.append(arena, item) catch return;
    if (deferRow(ui, .{ .item = item_index })) return;
    buildItemRow(ui, item_index);
}

fn buildItemRow(ui: *Ui, item_index: usize) void {
    // Rows follow the items in order: a row queued for an earlier list
    // would point at the wrong item.
    assert(item_index < ui.items.items.len);
    if (lastItemRow(ui)) |previous| assert(previous < item_index);
    // The grid has no section rows: a child's index is its item's.
    if (ui.grid_mode) assert(ui.rows.items.len <= item_index);
    const arena = ui.query_arena.allocator();
    const item = ui.items.items[item_index];
    // Room first: a widget without its `rows` entry would shift every later
    // row's index (and `onRowActivated` would select the wrong item).
    ui.rows.ensureUnusedCapacity(arena, 1) catch return;
    if (ui.grid_mode) {
        // A cell left out (out of memory) leaves out every cell after it:
        // their indexes in the grid would be their items' no more
        // (MYP-725).
        if (ui.rows.items.len < item_index) return;
        const cell_width_px = window_layout.gridCellWidth(ui);
        // Pictures as sharp as the monitor shows them (2 on HiDPI).
        const scale = @max(gtk.widget(ui.grid).scaleFactor(), 1);
        const cell = widgets.gridCell(&ui.row_look, item, cell_width_px, scale);
        ui.grid.append(cell);
        // Without its child, the cell has no `rows` entry: it stays inert
        // (`onGridActivated` passes over cells past `rows`), and the cells
        // after it are left out, as above.
        const child = ui.grid.childAtIndex(@intCast(item_index)) orelse return;
        // As a list row (gtk.listBoxRow): a click keeps the search bar's focus.
        gtk.unfocusable(child);
        ui.rows.appendAssumeCapacity(.{ .widget = .{ .grid_cell = child }, .item = item_index });
        return;
    }
    var parts: widgets.RowParts = .{};
    const row = if (item.action == .calc)
        widgets.calcRow(item)
    else
        widgets.itemRow(&ui.row_look, item, &parts);
    const row_tag = ui.rows.items.len + 1;
    glib.object.setData(gtk.widget(row), row_index_data_key, @ptrFromInt(row_tag));
    ui.list.append(gtk.widget(row));
    ui.rows.appendAssumeCapacity(.{
        .widget = .{ .list_row = row },
        .item = item_index,
        .hint = parts.hint,
        .accessory = parts.accessory,
    });
}

/// "No Results" (or the view's empty text) when there is nothing to show,
/// and which of the list, the grid and the results panel show.
pub fn showEmptyOrResults(ui: *Ui, arena: std.mem.Allocator, query_text: []const u8) void {
    const searching = ui.view == .files or ui.view == .contents;
    if (ui.rows.items.len == 0 or (searching and ui.items.items.len == 0)) {
        if (ui.rows.items.len > 0) ui.list.removeAll();
        ui.rows.clearRetainingCapacity();
        const empty = search.emptyText(ui, arena);
        const row = gtk.listBoxRow();
        row.setSelectable(false);
        row.setActivatable(false);
        row.setChild(gtk.widget(widgets.label(empty, "empty")));
        ui.list.append(gtk.widget(row));
    }
    // A grid shows its cells; the list is there for the "No Results" row.
    gtk.setVisible(ui.grid, ui.grid_mode and ui.items.items.len > 0);
    gtk.setVisible(ui.list, !ui.grid_mode or ui.items.items.len == 0);
    // Nothing typed and nothing to suggest: only the search bar shows.
    const alone = ui.view == .root and query_text.len == 0 and ui.items.items.len == 0;
    gtk.setVisible(ui.results, !alone);
    // One panel with only the search bar showing rounds all its corners.
    gtk.setClass(ui.column, "alone", alone);
}

/// Selects the first row, or the one asked for with `setReselect` (or, it
/// gone, the one in its place, with `Ui.keepPlace`). The list is scrolled
/// to the top, or left where it was if `Ui.keepView`'s row is found.
pub fn selectAfterRefresh(ui: *Ui) void {
    const adjustment = ui.scroller.vadjustment();
    // Left alone until the row is looked for: the adjustment keeps the old
    // rows' range until the next layout, and moving it there and back
    // flashed the scrollbar.
    const scroll_kept = ui.reselect_scroll;
    ui.reselect_scroll = null;
    if (scroll_kept == null) adjustment.setValue(0);
    // An extension's list reloaded (its files changed) shows "Loading..."
    // until its rows come: the row to select again is looked for then
    // (`listCallback`), not among no rows at all (MYP-607).
    const ext_loading = ui.view == .ext and ui.ext_list.pending and ui.items.items.len == 0;
    const reselecting = ui.reselect.len > 0 or ui.reselect_row != null;
    if (ext_loading and reselecting) return select(ui, null);
    var first = nextSelectable(ui, null, 1);
    const top = first;
    const place = ui.reselect_row;
    ui.reselect_row = null;
    var found: ?usize = null;
    if (ui.reselect.len > 0) {
        // A copy: clearing writes into the buffer `slice` points at.
        const reselect = ui.reselect;
        ui.reselect.clear();
        const wanted_key = reselect.slice();
        // Among the rows built, else built up to it from those queued:
        // building them all, to look, cost dmenu ~115 ms a tick while its
        // input streamed in.
        found = rowOfKey(
            ui,
            wanted_key,
        ) orelse if (pendingOfKey(ui, wanted_key)) |pending_index| blk: {
            buildPending(ui, pending_index + 1);
            break :blk rowOfKey(ui, wanted_key);
        } else null;
    }
    if (found == null) if (place) |row_place| {
        found = rowNear(ui, row_place);
    };
    if (found) |row_found| first = row_found;
    assert(ui.reselect.len == 0);
    assert(ui.reselect_row == null);
    assert(ui.reselect_scroll == null);
    if (first) |row_first| assert(ui.rows.items[row_first].item != null);
    // Where it was, with the row found again: that row is scrolled to (next
    // frame) only if it is out of sight. Not found, to the top.
    const scroll_back = found != null and scroll_kept != null;
    if (scroll_kept != null and !scroll_back) adjustment.setValue(0);
    // The list was just scrolled to the top, where the first row is: no
    // need to wait a frame for its place to scroll to it.
    ui.scroll.suppressed = first == top and !scroll_back;
    select(ui, first);
    ui.scroll.suppressed = false;
}

pub fn isSelectable(item: Item) bool {
    return switch (item.action) {
        .pick => |pick| pick.selectable,
        else => true,
    };
}

/// The selectable row at `row_index`, or the nearest one after it, else
/// before it (the last rows went): where a row taken away was. Builds the
/// queued rows up to there.
fn rowNear(ui: *Ui, row_index: usize) ?usize {
    const missing = (row_index + 1) -| ui.rows.items.len;
    if (missing > 0 and ui.pending.items.len > 0) buildPending(ui, missing);
    if (ui.rows.items.len == 0) return null;
    const at = @min(row_index, ui.rows.items.len - 1);
    if (ui.rows.items[at].item) |item_index| {
        if (isSelectable(ui.items.items[item_index])) return at;
    }
    // `nextSelectable` gives back `at` when it finds none that way.
    const below = nextSelectable(ui, at, 1);
    if (below != at) return below;
    const above = nextSelectable(ui, at, -1);
    if (above != at) return above;
    return null;
}

/// The built row showing the selectable item `key`.
fn rowOfKey(ui: *const Ui, key: []const u8) ?usize {
    for (ui.rows.items, 0..) |row, i| {
        const item_index = row.item orelse continue;
        if (!isSelectable(ui.items.items[item_index])) continue;
        if (std.mem.eql(u8, ui.items.items[item_index].key, key)) return i;
    }
    return null;
}

/// Where the selectable item `key` is among the rows queued (`pending`).
fn pendingOfKey(ui: *const Ui, key: []const u8) ?usize {
    for (ui.pending.items, 0..) |pending_row, i| switch (pending_row) {
        .item => |item_index| {
            if (!isSelectable(ui.items.items[item_index])) continue;
            if (std.mem.eql(u8, ui.items.items[item_index].key, key)) return i;
        },
        .section => {},
    };
    return null;
}

/// The first row after `from` (or from either end, when null) in
/// `direction` that shows a selectable item; `from` when there is none.
pub fn nextSelectable(ui: *Ui, from: ?usize, direction: i32) ?usize {
    assert(direction == 1 or direction == -1);
    if (from) |start| assert(start < ui.rows.items.len);
    // Moving up from the end, or down past the last row built so far, needs
    // the rows that are still queued.
    if (ui.pending.items.len > 0) {
        const up_from_end = from == null and direction < 0;
        const down_past_built = if (from) |start|
            direction > 0 and start + 1 >= ui.rows.items.len
        else
            false;
        if (up_from_end or down_past_built) ensureRows(ui);
    }
    var row_count = ui.rows.items.len;
    if (row_count == 0) return null;
    var i: i64 = if (from) |start|
        @as(i64, @intCast(start)) + direction
    else if (direction > 0)
        0
    else
        @as(i64, @intCast(row_count)) - 1;
    while (true) {
        while (i >= 0 and i < row_count) : (i += direction) {
            const item_index = ui.rows.items[@intCast(i)].item orelse continue;
            if (isSelectable(ui.items.items[item_index])) return @intCast(i);
        }
        // Every row built so far is a header (dmenu's non-selectable
        // lines): the one to select may still be queued (MYP-473).
        if (direction < 0 or ui.pending.items.len == 0) break;
        ensureRows(ui);
        row_count = ui.rows.items.len;
    }
    return from;
}

pub fn select(ui: *Ui, row_index: ?usize) void {
    assert(ui.built);
    if (row_index) |row_given| assert(row_given < ui.rows.items.len);
    defer assert(ui.selected == row_index);
    if (ui.selected) |previous| if (previous < ui.rows.items.len) {
        const row_old = ui.rows.items[previous];
        if (row_old.hint) |hint| gtk.setVisible(hint, false);
        if (row_old.accessory) |accessory| gtk.setVisible(accessory, true);
    };
    ui.selected = row_index;
    ui.confirm_key = "";
    ui.confirm_repeat_keyval = null;
    ui.primary = "";
    const selected_index = row_index orelse {
        setFooterAction(ui, "", .action);
        ui.list.unselectAll();
        ui.grid.unselectAll();
        detail_pane.showDetail(ui, null);
        return;
    };
    const row = ui.rows.items[selected_index];
    // Section titles are never selected (nextSelectable skips them).
    assert(row.item != null);
    assert(row.item.? < ui.items.items.len);
    assert(ui.grid_mode == (row.widget == .grid_cell));
    switch (row.widget) {
        .grid_cell => |cell| ui.grid.selectChild(cell),
        .list_row => |list_row| ui.list.selectRow(list_row),
    }
    if (!ui.scroll.suppressed) scrollTo(ui, row.widget.widget());
    const item = &ui.items.items[row.item.?];
    ui.primary = item_mod.actionsFor(item)[0].label;
    setHint(ui, ui.primary, .action);
    detail_pane.showDetail(ui, item);
    // Change Theme shows each theme as the selection moves over it, and the
    // theme in use on a style.
    if (ui.view == .themes) {
        const is_theme = item.action == .setting and item.action.setting == .theme;
        const preview: ?*const themes.Theme = if (is_theme)
            themes.find(item.action.setting.theme, config.preferDark(ui), config.customThemes(ui))
        else
            null;
        config.applyAppearance(ui, preview);
    }
}

/// The longest hint or footer action shown, in bytes: a failure message
/// is cut there (GTK ellipsizes it far sooner anyway).
const hint_bytes_max = 1024;

/// `parts` joined into `buffer`, cut to what fits as valid UTF-8, with its
/// terminating zero. On the stack: these run on every arrow key, and the
/// query arena they used to take from is only freed when the query changes.
fn hintText(buffer: *[hint_bytes_max]u8, parts: []const []const u8) [:0]const u8 {
    var joined: [hint_bytes_max - 1]u8 = undefined;
    var length: usize = 0;
    for (parts) |part| {
        const take = @min(part.len, joined.len - length);
        @memcpy(joined[length..][0..take], part[0..take]);
        length += take;
    }
    // A byte that is not UTF-8 (a file name in a failure) shows as U+FFFD
    // instead of cutting the text there (MYP-533).
    const shown = core.utf8.sanitizeCut(buffer[0 .. buffer.len - 1], joined[0..length]);
    buffer[shown.len] = 0;
    return buffer[0..shown.len :0];
}

/// The footer's "what Enter does" (hidden with nothing selected).
fn setFooterAction(ui: *Ui, text: []const u8, tone: HintTone) void {
    var buffer: [hint_bytes_max]u8 = undefined;
    ui.footer.setAction(hintText(&buffer, &.{text}), tone);
}

/// The selected row's hint: "Open ↵", or a warning waiting for Enter (and
/// the footer's, which says the same).
pub fn setHint(ui: *Ui, text: []const u8, tone: HintTone) void {
    const warn = tone == .warning;
    setFooterAction(ui, text, tone);
    if (!ui.layout.show.hints and !warn) return;
    const row_index = ui.selected orelse return;
    const row = ui.rows.items[row_index];
    const hint = row.hint orelse return;
    if (row.accessory) |accessory| gtk.setVisible(accessory, false);
    // Beside the detail pane the list is narrow: the action's name would
    // squeeze the title to a few letters, so only the key shows there.
    const narrow = gtk.isVisible(ui.detail.box);
    var buffer: [hint_bytes_max]u8 = undefined;
    const shown = if (warn)
        hintText(&buffer, &.{text})
    else if (narrow)
        hintText(&buffer, &.{window_layout.enter_key_text})
    else
        hintText(&buffer, &.{ text, "  ", window_layout.enter_key_text });
    hint.setText(shown.ptr);
    gtk.setClass(hint, widgets.css_class.warn, warn);
    gtk.setVisible(hint, true);
}

fn scrollTo(ui: *Ui, row: *gtk.Widget) void {
    // A row just added has no place yet: it is scrolled to on a later frame,
    // once the list's layout is done.
    const container = if (ui.grid_mode) gtk.widget(ui.grid) else gtk.widget(ui.list);
    const bounds = row.computeBounds(container);
    const placed = bounds != null and bounds.?.size.height != 0;
    if (!placed) {
        if (ui.scroll.tick == 0) {
            ui.scroll.tries = 0;
            ui.scroll.tick = gtk.widget(ui.scroller).addTickCallback(Ui, ui, onScrollTick);
        }
        return;
    }
    const adjustment = ui.scroller.vadjustment();
    const shown_top = adjustment.value();
    const shown_height = adjustment.pageSize();
    const top: f64 = bounds.?.origin.y;
    const bottom: f64 = top + bounds.?.size.height;
    // Keep a section header above the first item visible, and the selection
    // clear of the fade at the bottom edge (style.css, undershoot).
    const fade_px = window_layout.style_css.results_fade_px;
    if (top < shown_top + scroll_top_slack_px) {
        adjustment.setValue(@max(top - scroll_section_title_px, 0));
    } else if (bottom > shown_top + shown_height - fade_px) {
        adjustment.setValue(bottom - shown_height + fade_px);
    }
}

fn onScrollTick(ui: *Ui) bool {
    ui.scroll.tries += 1;
    const row_index = ui.selected orelse {
        ui.scroll.tick = 0;
        return false;
    };
    if (row_index >= ui.rows.items.len) {
        ui.scroll.tick = 0;
        return false;
    }
    const row = ui.rows.items[row_index].widget.widget();
    const container = if (ui.grid_mode) gtk.widget(ui.grid) else gtk.widget(ui.list);
    const bounds = row.computeBounds(container);
    const placed = bounds != null and bounds.?.size.height > 0;
    if (!placed and ui.scroll.tries < scroll_frames_max) return true;
    ui.scroll.tick = 0;
    if (placed) scrollTo(ui, row);
    return false;
}

pub fn onRowActivated(row: *gtk.ListBoxRow, ui: *Ui) void {
    if (ui.suppress_next_activate) {
        ui.suppress_next_activate = false;
        return;
    }
    const row_tag = @intFromPtr(glib.object.getData(row, row_index_data_key));
    // 0 is no data at all: a row Lumen did not build (the empty text).
    if (row_tag == 0 or row_tag - 1 >= ui.rows.items.len) return;
    const item_index = ui.rows.items[row_tag - 1].item orelse return;
    if (!isSelectable(ui.items.items[item_index])) return;
    // Selecting again forgets a confirmation asked for: a second click on
    // Shut Down asked again instead of shutting down (MYP-559).
    if (ui.selected != row_tag - 1) select(ui, row_tag - 1);
    const item = ui.selectedItem() orelse return;
    ui.performEntry(item_mod.actionsFor(item)[0]);
    ui.refocusSearch();
}

pub fn onGridActivated(child: *gtk.FlowBoxChild, ui: *Ui) void {
    if (ui.suppress_next_activate) {
        ui.suppress_next_activate = false;
        return;
    }
    const cell_index = child.index();
    if (cell_index < 0 or cell_index >= ui.rows.items.len) return;
    // As in a list (MYP-559): a second click confirms.
    const cell: usize = @intCast(cell_index);
    if (ui.selected != cell) select(ui, cell);
    const item = ui.selectedItem() orelse return;
    ui.performEntry(item_mod.actionsFor(item)[0]);
    ui.refocusSearch();
}

test "hint text is joined on the stack, cut as valid UTF-8" {
    var buffer: [hint_bytes_max]u8 = undefined;
    try std.testing.expectEqualStrings("Open  ↵", hintText(&buffer, &.{ "Open", "  ", "↵" }));
    // Longer than the buffer: cut before a split character, zero-terminated.
    var long: [hint_bytes_max * 2]u8 = undefined;
    for (0..hint_bytes_max) |i| @memcpy(long[i * 2 ..][0..2], "é");
    const cut = hintText(&buffer, &.{&long});
    try std.testing.expect(cut.len < hint_bytes_max);
    try std.testing.expect(std.unicode.utf8ValidateSlice(cut));
    try std.testing.expectEqual(@as(u8, 0), cut.ptr[cut.len]);
}

test "out of memory, a row is never built ahead of the rows queued before it (MYP-725)" {
    var failing: std.testing.FailingAllocator = .init(
        std.testing.allocator,
        .{ .fail_index = 1, .resize_fail_index = 0 },
    );
    const gpa = failing.allocator();
    var pending: std.ArrayList(Pending) = .empty;
    defer pending.deinit(gpa);
    // None queued: the caller may still build the row now, in order.
    var nothing_queued: std.ArrayList(Pending) = .empty;
    const failing_gpa = std.testing.failing_allocator;
    try std.testing.expect(!queueRow(&nothing_queued, failing_gpa, .{ .item = 0 }));
    // Rows queued: the next is left out rather than built before them.
    try std.testing.expect(queueRow(&pending, gpa, .{ .item = 0 }));
    while (pending.items.len < pending.capacity) pending.appendAssumeCapacity(.{ .item = 1 });
    const queued_count = pending.items.len;
    try std.testing.expect(queueRow(&pending, gpa, .{ .item = queued_count }));
    try std.testing.expectEqual(queued_count, pending.items.len);
}
