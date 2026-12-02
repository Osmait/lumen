//! The window's widgets: making them (`build`), arranging them as
//! lumen.layout says (`applyStructure`), sizing them from the settings
//! (`applyLayout`), fitting them to a view (`layoutFor`) and placing the
//! surface on the focused monitor.
//!
//! The widgets themselves live in Ui's fields; this file owns the
//! arithmetic between them: the pieces' size, the list's height limit, the
//! grid's cells, and the sizes in style.css that arithmetic depends on.
//! Main thread only (GTK).

const std = @import("std");
const assert = std.debug.assert;
const glib = @import("glib");
const gtk = @import("gtk");
const hypr = @import("../sys/hypr.zig");
const layout_mod = @import("../layout.zig");
const backdrop = @import("backdrop.zig");
const detail_pane = @import("detail_pane.zig");
const ext_view = @import("ext_view.zig");
const keyboard = @import("keyboard.zig");
const row_list = @import("row_list.zig");
const themes = @import("themes.zig");
const widgets = @import("widgets.zig");
const Ui = @import("Ui.zig");
const stats = @import("../stats.zig");
const View = Ui.View;

/// Sizes style.css sets that the window's arithmetic depends on. The test
/// "style.css has the sizes the window computes with" reads the stylesheet and
/// fails when one side changes without the other.
pub const style_css = struct {
    /// `.search { min-height }`.
    pub const search_height_px = 56;
    /// `.results-island { padding; border }`, on each side.
    pub const results_padding_px = 6;
    pub const results_border_px = 1;
    /// `.shell { margin }`: clear space around the pieces for their shadows.
    pub const shell_margin_px = 48;
    /// `.grid > flowboxchild { padding }`, on the left and on the right.
    pub const grid_cell_padding_px = 6;
    /// The undershoot fade at the list's edges (`background-size`).
    pub const results_fade_px = 20;
};

/// Between the pieces of a split layout: the column's spacing.
const pieces_gap_px = 10;

/// The footer bar's height (lumen.layout's footer).
const footer_height_px = 40;

/// Between the grid's cells, across and down.
const grid_spacing_px = 6;

/// What the grid loses to the island's and its own padding, both sides.
const grid_frame_px = 24;

/// The keys that open the action panel and run the selection, as the
/// search bar's chip, the footer and the rows show them.
const actions_keys_text = "Ctrl K";
pub const enter_key_text = "↵";

/// The footer's two labels: what Enter does, and "Actions".
const footer_action_class = "footer-action";

/// Where Center and Upper Third put the pieces: the room above them, in
/// tenths of the room the monitor leaves above and below.
const position_center_tenths = 5;
const position_upper_third_tenths = 3;

comptime {
    assert(position_upper_third_tenths < position_center_tenths);
    assert(position_center_tenths <= 10); // Tenths: 10 is the whole room.
}

/// The back arrow, magnifier, prompt, scope chip, text field and Ctrl K chip.
pub const SearchBar = struct {
    box: *gtk.Box,
    back: *gtk.Widget,
    /// The magnifier before the text.
    icon: *gtk.Widget,
    /// lumen.layout's prompt (rofi's "drun"), before the text.
    prompt: *gtk.Label,
    /// The view's name (hidden in the root view).
    scope: *gtk.Label,
    entry: *gtk.Text,
    key_chip: *gtk.Widget,
};

/// The view's name, what Enter does, and Actions.
pub const Footer = struct {
    box: *gtk.Box,
    title: *gtk.Label,
    action: *gtk.Label,
    enter: *gtk.Label,
    separator: *gtk.Label,

    /// What Enter does on the selected row, or a warning waiting for Enter.
    pub fn setAction(footer: *const Footer, text: [:0]const u8, tone: HintTone) void {
        const warn = tone == .warning;
        footer.action.setText(text.ptr);
        gtk.setClass(footer.action, widgets.css_class.warn, warn);
        const any = text.len > 0;
        gtk.setVisible(footer.action, any);
        gtk.setVisible(footer.enter, any and !warn);
        gtk.setVisible(footer.separator, any);
    }
};

/// A hint says what Enter does, or warns that Enter is waiting for a
/// second press (a destructive action) or that something failed.
pub const HintTone = enum { action, warning };

/// The pieces' width in px: lumen.layout's, else the Width setting's.
pub fn panelWidth(ui: *const Ui) c_int {
    if (ui.layout.width) |width_px| return width_px;
    return switch (ui.settings.width) {
        .narrow => 620,
        .default => 750,
        .wide => 920,
    };
}

/// The pieces' height in px: lumen.layout's, else the Height setting's.
pub fn panelHeight(ui: *const Ui) c_int {
    if (ui.layout.height) |height_px| return height_px;
    return switch (ui.settings.height) {
        .short => 380,
        .default => 474,
        .tall => 640,
    };
}

/// The list's height limit: what is left beside the search bar, the
/// results' padding and border, the footer and the gaps between pieces
/// (none in a single panel). Never below 0: lumen.layout's height can leave
/// no room for the list (`height = 60, footer = true`).
fn listHeightMax(ui: *const Ui) c_int {
    const gap_px: c_int = if (ui.layout.panels == .split) pieces_gap_px else 0;
    const footer_px: c_int = if (ui.layout.footer) footer_height_px + gap_px else 0;
    const results_frame_px = 2 * (style_css.results_padding_px + style_css.results_border_px);
    const pieces_px = style_css.search_height_px + results_frame_px + gap_px + footer_px;
    const left_px = panelHeight(ui) - pieces_px;
    return @max(left_px, 0);
}

/// A grid cell's content width for `ui.grid_columns` cells across the
/// list's width: at least a pixel, since lumen.layout's width and a
/// command's columns can leave no room, and a cell of no width would ask
/// for pictures of no size. Beside the detail pane the list has ~40% of
/// the width (`sizeList`): cells sized for all of it widened the window
/// past its width and left the pane a few pixels (MYP-570).
pub fn gridCellWidth(ui: *const Ui) c_int {
    const gaps_px = grid_spacing_px * (ui.grid_columns - 1) + grid_frame_px;
    const width_px = listWidth(ui, gtk.isVisible(ui.detail.box)) orelse panelWidth(ui);
    const cell_px = @divTrunc(width_px - gaps_px, ui.grid_columns);
    return @max(cell_px - 2 * style_css.grid_cell_padding_px, 1);
}

/// The list's width beside the detail pane; null when it takes the full
/// width (no pane, or the pane below it).
fn listWidth(ui: *const Ui, has_detail: bool) ?c_int {
    if (!has_detail or ui.layout.detail == .bottom) return null;
    return @divTrunc(panelWidth(ui) * 2, 5);
}

/// Makes the window and every widget in it, hidden. The settings are read
/// already: the pieces take their size from them.
pub fn build(ui: *Ui) void {
    const overlay = buildWindow(ui);
    // Two pieces on a transparent surface: the search bar and, below it, the
    // results, as tall as their rows (the rest of the surface stays clear).
    const column = widgets.vbox(10);
    ui.column = column;
    gtk.addClass(column, "shell");
    gtk.setSizeRequest(column, panelWidth(ui), panelHeight(ui));
    overlay.setChild(gtk.widget(column));

    buildSearchBar(ui, column);
    buildResults(ui, column);
    buildFooter(ui, column);
    ui.panel.build(ui, overlay);
    const keys = gtk.EventController.newKey();
    keys.setPropagationPhase(.capture);
    widgets.connect(keys, "key-pressed", &onKey, ui);
    widgets.connect(keys, "key-released", &onKeyReleased, ui);
    gtk.widget(ui.window).addController(keys);

    // A click on the clear part of the surface hides the window, like one on
    // the backdrop. Capture phase: it sees every press, and claims none.
    const click = gtk.EventController.newClick();
    click.setPropagationPhase(.capture);
    widgets.connect(click, "pressed", &backdrop.onWindowPressed, ui);
    gtk.widget(ui.window).addController(click);
}

/// The layer-shell window and the overlay everything goes in.
fn buildWindow(ui: *Ui) *gtk.Overlay {
    const window = gtk.window(ui.app);
    ui.window = window;
    gtk.addClass(window, "lumen");
    window.setTitle("Lumen");
    window.setResizable(false);
    window.setDecorated(false);
    // A fixed size: the layer surface would otherwise grow to its content's
    // natural size (a large image preview, a long path).
    window.setDefaultSize(
        panelWidth(ui) + 2 * style_css.shell_margin_px,
        panelHeight(ui) + 2 * style_css.shell_margin_px,
    );

    gtk.layer_shell.initForWindow(window);
    gtk.layer_shell.setLayer(window, .overlay);
    const keyboard_mode: gtk.layer_shell.KeyboardMode = if (Ui.testMode()) .none else .exclusive;
    gtk.layer_shell.setKeyboardMode(window, keyboard_mode);
    gtk.layer_shell.setNamespace(window, "lumen");
    gtk.layer_shell.setAnchor(window, .top, true);

    const overlay = gtk.overlay();
    window.setChild(gtk.widget(overlay));
    return overlay;
}

/// The back arrow, magnifier, prompt, scope, entry and Ctrl K chip.
fn buildSearchBar(ui: *Ui, column: *gtk.Box) void {
    const search = widgets.hbox(0);
    gtk.addClass(search, "search");
    ui.search_bar.box = search;
    ui.search_bar.back = gtk.widget(gtk.imageFromIconName("go-previous-symbolic"));
    gtk.addClass(ui.search_bar.back, "back");
    gtk.setValign(ui.search_bar.back, .center);
    // An image has no click of its own: a gesture makes it the back button.
    ui.search_bar.back.setCursorFromName("pointer");
    const back_click = gtk.EventController.newClick();
    widgets.connect(back_click, "released", &onBackClicked, ui);
    ui.search_bar.back.addController(back_click);
    gtk.append(search, ui.search_bar.back);
    ui.search_bar.icon = gtk.widget(gtk.imageFromIconName("system-search-symbolic"));
    gtk.addClass(ui.search_bar.icon, "search-icon");
    gtk.setValign(ui.search_bar.icon, .center);
    gtk.setVisible(ui.search_bar.icon, false);
    gtk.append(search, ui.search_bar.icon);
    ui.search_bar.prompt = widgets.label("", "prompt");
    gtk.setValign(ui.search_bar.prompt, .center);
    gtk.setVisible(ui.search_bar.prompt, false);
    gtk.append(search, ui.search_bar.prompt);
    ui.search_bar.scope = widgets.label("", "scope");
    gtk.setValign(ui.search_bar.scope, .center);
    gtk.setVisible(ui.search_bar.scope, false);
    gtk.append(search, ui.search_bar.scope);
    ui.search_bar.entry = gtk.textField();
    gtk.addClass(ui.search_bar.entry, "query");
    gtk.setHexpand(ui.search_bar.entry, true);
    gtk.setValign(ui.search_bar.entry, .center);
    gtk.append(search, ui.search_bar.entry);
    widgets.connect(ui.search_bar.entry, "changed", &onChanged, ui);
    const key_chip = widgets.label(actions_keys_text, widgets.css_class.keys);
    ui.search_bar.key_chip = gtk.widget(key_chip);
    gtk.setValign(key_chip, .center);
    gtk.widget(key_chip).setTooltipText("Actions");
    gtk.append(search, key_chip);
    ui.spacer = widgets.vbox(0);
    gtk.setVexpand(ui.spacer, true);
    gtk.setVisible(ui.spacer, false);
    gtk.append(column, ui.spacer);
    gtk.append(column, search);
}

/// The list and the grid in their scroller, beside the detail pane.
fn buildResults(ui: *Ui, column: *gtk.Box) void {
    const body = widgets.hbox(0);
    gtk.addClass(body, "results-island");
    ui.results = body;
    ui.scroller = gtk.scrolledWindow();
    ui.scroller.setPolicy(.never, .automatic);
    // As tall as the rows, up to the space left under the search bar.
    ui.scroller.setPropagateNaturalHeight(true);
    ui.scroller.setMaxContentHeight(listHeightMax(ui));
    gtk.setHexpand(ui.scroller, true);
    ui.list = gtk.listBox();
    gtk.addClass(ui.list, "results");
    ui.list.setSelectionMode(.single);
    gtk.setFocusable(ui.list, false);
    widgets.connect(ui.list, "row-activated", &row_list.onRowActivated, ui);
    ui.grid = gtk.flowBox();
    gtk.addClass(ui.grid, "grid");
    ui.grid.setSelectionMode(.single);
    ui.grid.setHomogeneous(true);
    ui.grid.setActivateOnSingleClick(true);
    ui.grid.setRowSpacing(grid_spacing_px);
    ui.grid.setColumnSpacing(grid_spacing_px);
    gtk.setFocusable(ui.grid, false);
    gtk.setValign(ui.grid, .start);
    gtk.setVisible(ui.grid, false);
    widgets.connect(ui.grid, "child-activated", &row_list.onGridActivated, ui);
    // The list and the grid share the scroller; showEmptyOrResults shows one
    // of them at a time.
    const lists = widgets.vbox(0);
    gtk.append(lists, ui.list);
    gtk.append(lists, ui.grid);
    ui.scroller.setChild(gtk.widget(lists));
    gtk.append(body, ui.scroller);
    detail_pane.buildDetail(ui);
    gtk.append(body, ui.detail.box);
    gtk.append(column, body);
}

/// The footer (lumen.layout { footer = true }): title, action, keys.
fn buildFooter(ui: *Ui, column: *gtk.Box) void {
    ui.footer.box = widgets.hbox(8);
    gtk.addClass(ui.footer.box, "footer");
    gtk.setSizeRequest(ui.footer.box, -1, footer_height_px);
    ui.footer.title = widgets.label("Lumen", "footer-title");
    gtk.setHexpand(ui.footer.title, true);
    ui.footer.title.setXalign(0);
    ui.footer.title.setEllipsize(.end);
    gtk.append(ui.footer.box, ui.footer.title);
    ui.footer.action = widgets.label("", footer_action_class);
    gtk.append(ui.footer.box, ui.footer.action);
    ui.footer.enter = widgets.label(enter_key_text, widgets.css_class.keys);
    gtk.setValign(ui.footer.enter, .center);
    gtk.append(ui.footer.box, ui.footer.enter);
    ui.footer.separator = widgets.label("", "footer-sep");
    gtk.setValign(ui.footer.separator, .center);
    gtk.append(ui.footer.box, ui.footer.separator);
    gtk.append(ui.footer.box, widgets.label("Actions", footer_action_class));
    const actions_key_label = widgets.label(actions_keys_text, widgets.css_class.keys);
    gtk.setValign(actions_key_label, .center);
    gtk.append(ui.footer.box, actions_key_label);
    gtk.setVisible(ui.footer.box, false);
    gtk.append(column, ui.footer.box);
}

/// The search bar's widget for `part`.
fn barWidget(ui: *Ui, part: layout_mod.BarPart) *gtk.Widget {
    return switch (part) {
        .back => ui.search_bar.back,
        .icon => ui.search_bar.icon,
        .prompt => gtk.widget(ui.search_bar.prompt),
        .scope => gtk.widget(ui.search_bar.scope),
        .entry => gtk.widget(ui.search_bar.entry),
        .keys => ui.search_bar.key_chip,
    };
}

/// lumen.layout: the pieces' order, one panel or two, the footer, the
/// detail pane's side, what rows show; then the size. The caller rebuilds
/// the rows.
pub fn applyStructure(ui: *Ui) void {
    assert(ui.built);
    const layout = ui.layout;
    ui.row_look.show = layout.show;
    ui.row_look.rows_inline = layout.rows == .@"inline";
    ui.row_look.parts = layout.row;
    // The search bar's parts in order; setView decides which of them show.
    const bar: *gtk.Box = ui.search_bar.box;
    var previous: ?*gtk.Widget = null;
    for (layout.searchbar.slice()) |part| {
        const widget = barWidget(ui, part);
        bar.reorderChildAfter(widget, previous);
        previous = widget;
    }
    ui.search_bar.prompt.setText(layout.prompt.ptr);
    gtk.setVisible(
        ui.search_bar.prompt,
        layout.prompt.len > 0 and layout.searchbar.has(.prompt),
    );
    const column_box: *gtk.Box = ui.column;
    column_box.setSpacing(if (layout.panels == .single) 0 else pieces_gap_px);
    gtk.setClass(ui.column, "single", layout.panels == .single);
    gtk.setClass(ui.column, "search-bottom", layout.search == .bottom);
    gtk.setClass(ui.column, "with-footer", layout.footer);
    // The spacer first, then the search bar and the results in the chosen
    // order, the footer last.
    column_box.reorderChildAfter(gtk.widget(ui.spacer), null);
    const first, const second = if (layout.search == .bottom)
        .{ ui.results, ui.search_bar.box }
    else
        .{ ui.search_bar.box, ui.results };
    column_box.reorderChildAfter(gtk.widget(first), gtk.widget(ui.spacer));
    column_box.reorderChildAfter(gtk.widget(second), gtk.widget(first));
    column_box.reorderChildAfter(gtk.widget(ui.footer.box), gtk.widget(second));
    gtk.setVisible(ui.spacer, layout.search == .bottom);
    gtk.setVisible(ui.footer.box, layout.footer);
    ui.search_bar.key_chip.setVisible(
        layout.show.key_hints and layout.searchbar.has(.keys),
    );
    // With a footer, or the search bar at the bottom, the action panel opens
    // down there, above them.
    gtk.setValign(
        ui.panel.box,
        if (layout.footer or layout.search == .bottom) .end else .start,
    );
    gtk.setClass(ui.panel.box, "from-footer", layout.footer);
    gtk.setClass(ui.panel.box, "from-bottom", layout.search == .bottom);

    const island: *gtk.Box = ui.results;
    island.setOrientation(if (layout.detail == .bottom) .vertical else .horizontal);
    // Null puts the detail pane first: on the left of the list.
    const detail_after: ?*gtk.Widget = switch (layout.detail) {
        .left => null,
        else => gtk.widget(ui.scroller),
    };
    island.reorderChildAfter(gtk.widget(ui.detail.box), detail_after);
    gtk.setClass(ui.results, "detail-left", layout.detail == .left);
    gtk.setClass(ui.results, "detail-bottom", layout.detail == .bottom);
    ui.updateViewChrome();
    applyLayout(ui);
}

/// Width, height and density from the settings. A layer surface takes its
/// size when it is mapped: a change while it shows maps it again.
pub fn applyLayout(ui: *Ui) void {
    ui.row_look.icon_px = themes.densitySizes(ui.settings.density).icon_px;
    if (!ui.built) return;
    const width_px = panelWidth(ui);
    const height_px = panelHeight(ui);
    // Before the early return: the detail pane's side can change while the
    // window's size does not.
    sizeList(ui, gtk.isVisible(ui.detail.box));
    if (gtk.isVisible(ui.window)) placeOnFocusedMonitor(ui);
    const current_size = gtk.widget(ui.column).sizeRequest();
    if (current_size.width == width_px and current_size.height == height_px) return;
    gtk.setSizeRequest(ui.column, width_px, height_px);
    ui.window.setDefaultSize(
        width_px + 2 * style_css.shell_margin_px,
        height_px + 2 * style_css.shell_margin_px,
    );
    if (gtk.isVisible(ui.window)) {
        gtk.setVisible(ui.window, false);
        gtk.setVisible(ui.window, true);
        placeOnFocusedMonitor(ui);
        _ = gtk.widget(ui.search_bar.entry).grabFocus();
    }
}

/// The list's size, with or without the detail pane: beside it the list
/// takes ~40% of the width; above it (`detail = "bottom"`) the full width
/// and ~half the height.
fn sizeList(ui: *Ui, has_detail: bool) void {
    const detail_below = ui.layout.detail == .bottom;
    gtk.setSizeRequest(ui.scroller, listWidth(ui, has_detail) orelse -1, -1);
    gtk.setHexpand(ui.scroller, !has_detail or detail_below);
    const list_height_max = listHeightMax(ui);
    ui.scroller.setMaxContentHeight(
        if (has_detail and detail_below) @divTrunc(list_height_max, 2) else list_height_max,
    );
}

pub fn backVisible(layout: layout_mod.Layout, view: View) bool {
    // dmenu has nothing to go back to: a script waits for its answer.
    return view != .root and view != .dmenu and
        layout.show.back and layout.searchbar.has(.back);
}

pub fn searchIconVisible(layout: layout_mod.Layout, view: View) bool {
    // The magnifier gives way to the back arrow inside a view.
    return layout.show.search_icon and layout.searchbar.has(.icon) and !backVisible(layout, view);
}

/// The window's parts for `view`: the detail pane and what it shows, the
/// grid, the back arrow and the magnifier, the list's size.
pub fn layoutFor(ui: *Ui, view: View) void {
    const open_command = if (view == .ext) ext_view.command(ui) else null;
    const ext_detail = if (open_command) |shown| shown.detail else false;
    const has_detail = view == .clipboard or view == .files or view == .contents or ext_detail;
    ui.grid_mode = if (open_command) |shown| shown.grid else false;
    if (ui.grid_mode) {
        ui.grid_columns = ext_view.command(ui).?.columns;
        ui.grid.setMinChildrenPerLine(@intCast(ui.grid_columns));
        ui.grid.setMaxChildrenPerLine(@intCast(ui.grid_columns));
    }
    const back_shows = backVisible(ui.layout, view);
    gtk.setVisible(ui.search_bar.back, back_shows);
    ui.search_bar.icon.setVisible(searchIconVisible(ui.layout, view));
    gtk.setVisible(ui.detail.box, has_detail);
    // A preview needs room: the results take the full height then.
    gtk.setVexpand(ui.results, has_detail);
    sizeList(ui, has_detail);
    detail_pane.prepareFor(&ui.detail, view);
}

/// Puts the window on Hyprland's focused monitor (else the surface's or first
/// GDK monitor), at the configured vertical position and offset.
pub fn placeOnFocusedMonitor(ui: *Ui) void {
    if (Ui.testMode()) return;
    const display = gtk.gdk.Display.default() orelse return;
    const monitor = chooseMonitor(ui, display) orelse return;
    defer monitor.unref();
    gtk.layer_shell.setMonitor(ui.window, monitor);
    const geometry = monitor.geometry();
    applyPosition(ui, geometry.height);
}

/// Returns a referenced `GdkMonitor`: Hyprland's focused monitor when present,
/// otherwise the window surface's monitor or the first monitor in `display`.
fn chooseMonitor(ui: *Ui, display: *gtk.gdk.Display) ?*gtk.gdk.Monitor {
    var arena: std.heap.ArenaAllocator = .init(ui.gpa);
    defer arena.deinit();
    const monitors = display.monitors();
    if (hypr.focusedMonitorName(arena.allocator())) |name| {
        const monitor_count = monitors.len();
        var i: u32 = 0;
        while (i < monitor_count) : (i += 1) {
            const monitor = monitors.itemAs(gtk.gdk.Monitor, i) orelse continue;
            if (monitor.connector()) |connector| {
                if (std.mem.eql(u8, connector, name)) return monitor;
            }
            monitor.unref();
        }
    }
    if (ui.window.surface()) |surface| {
        if (display.monitorAtSurface(surface)) |monitor| {
            return monitor.ref();
        }
    }
    return monitors.itemAs(gtk.gdk.Monitor, 0);
}

fn applyPosition(ui: *Ui, monitor_height_px: c_int) void {
    const window: *gtk.Window = ui.window;
    const chosen: layout_mod.Position = switch (ui.settings.position) {
        .upper_third => .upper_third,
        .center => .center,
    };
    const position = ui.layout.position orelse chosen;
    const offset_px: c_int = ui.layout.offset;
    // The pieces sit `style_css.shell_margin_px` inside the surface, room
    // for their shadows, so the margin is the pieces' place minus that.
    const at_bottom = position == .bottom;
    gtk.layer_shell.setAnchor(window, .top, !at_bottom);
    gtk.layer_shell.setAnchor(window, .bottom, at_bottom);
    const room_px = @max(monitor_height_px - panelHeight(ui), 0);
    const room_above_tenths: c_int = switch (position) {
        .center => position_center_tenths,
        .upper_third => position_upper_third_tenths,
        .top, .bottom => 0,
    };
    const room_above_px = @divTrunc(room_px * room_above_tenths, 10);
    const margin_px: c_int = switch (position) {
        .top, .bottom => offset_px - style_css.shell_margin_px,
        .upper_third, .center => @max(room_above_px - style_css.shell_margin_px, 0) + offset_px,
    };
    gtk.layer_shell.setMargin(
        window,
        if (at_bottom) .bottom else .top,
        margin_px,
    );
}

fn onChanged(_: *gtk.Editable, data: ?*anyopaque) callconv(.c) void {
    const ui: *Ui = @ptrCast(@alignCast(data));
    // A view's query being put back: it refreshes once, after (MYP-577).
    if (ui.ignore_changed) return;
    ui.refresh();
}

fn onBackClicked(
    _: *gtk.EventController,
    _: c_int,
    _: f64,
    _: f64,
    data: ?*anyopaque,
) callconv(.c) void {
    const ui: *Ui = @ptrCast(@alignCast(data));
    // In dmenu, as Esc: the script gets nothing and the window hides, not
    // left on the launcher (MYP-596).
    if (ui.view == .dmenu) return ui.hide();
    if (ui.view != .root) ui.goBack();
    _ = gtk.widget(ui.search_bar.entry).grabFocus();
}

fn onKey(
    _: *gtk.EventControllerKey,
    keyval: c_uint,
    keycode: c_uint,
    state: gtk.gdk.ModifierType,
    data: ?*anyopaque,
) callconv(.c) glib.gboolean {
    const ui: *Ui = @ptrCast(@alignCast(data));
    if (!keyboard.isModifierKey(keyval)) ui.key_ns = stats.now();
    const shortcut_keyval = keyboard.shortcutKeyval(keyval, keycode, state);
    return keyboard.handleKeyEvent(ui, shortcut_keyval, state, true);
}

fn onKeyReleased(
    _: *gtk.EventControllerKey,
    keyval: c_uint,
    keycode: c_uint,
    state: gtk.gdk.ModifierType,
    data: ?*anyopaque,
) callconv(.c) void {
    const ui: *Ui = @ptrCast(@alignCast(data));
    // As the press was read (`shortcutKeyval`), Ctrl let go first or not:
    // a confirmation armed by Ctrl+Shift+X waits for this key's release.
    keyboard.handleKeyReleased(ui, keyboard.latinKeyval(keyval, keycode, state));
}

test "style.css has the sizes the window computes with" {
    const stylesheet = @embedFile("style.css");
    const Check = struct { selector: []const u8, property: []const u8, value: []const u8 };
    const checks = [_]Check{
        .{
            .selector = ".search {",
            .property = "min-height",
            .value = pxText(style_css.search_height_px),
        },
        .{
            .selector = ".results-island {",
            .property = "padding",
            .value = pxText(style_css.results_padding_px),
        },
        .{
            .selector = ".shell {",
            .property = "margin",
            .value = pxText(style_css.shell_margin_px),
        },
        .{
            .selector = ".grid > flowboxchild {",
            .property = "padding",
            .value = "8px " ++ pxText(style_css.grid_cell_padding_px),
        },
        .{
            .selector = "> undershoot.bottom {",
            .property = "background-size",
            .value = "100% " ++ pxText(style_css.results_fade_px),
        },
    };
    for (checks) |check| {
        const value = cssValue(stylesheet, check.selector, check.property) orelse {
            std.debug.print("style.css: no {s} in {s}\n", .{ check.property, check.selector });
            return error.TestUnexpectedResult;
        };
        try std.testing.expectEqualStrings(check.value, value);
    }
    const border = cssValue(stylesheet, ".results-island {", "border").?;
    const border_width = pxText(style_css.results_border_px) ++ " ";
    try std.testing.expect(std.mem.startsWith(u8, border, border_width));
}

/// "6px" for 6, as style.css writes it.
inline fn pxText(comptime size_px: comptime_int) []const u8 {
    return std.fmt.comptimePrint("{d}px", .{size_px});
}

/// The value of `property` in the first rule whose selector ends in
/// `selector` ("... {"), for the test above.
fn cssValue(stylesheet: []const u8, selector: []const u8, property: []const u8) ?[]const u8 {
    const rule_start = std.mem.find(u8, stylesheet, selector) orelse return null;
    const body_start = rule_start + selector.len;
    const body_end = std.mem.findScalarPos(u8, stylesheet, body_start, '}') orelse return null;
    var declarations = std.mem.splitScalar(u8, stylesheet[body_start..body_end], ';');
    while (declarations.next()) |declaration| {
        const colon = std.mem.findScalar(u8, declaration, ':') orelse continue;
        const name = std.mem.trim(u8, declaration[0..colon], " \t\n");
        if (std.mem.eql(u8, name, property)) {
            return std.mem.trim(u8, declaration[colon + 1 ..], " \t\n");
        }
    }
    return null;
}

test "searchIconVisible suppresses magnifier when back arrow shows in non-root views" {
    var layout: layout_mod.Layout = .{};
    layout.show.search_icon = true;
    try std.testing.expect(searchIconVisible(layout, .root));
    try std.testing.expect(!backVisible(layout, .root));
    try std.testing.expect(backVisible(layout, .themes));
    try std.testing.expect(!searchIconVisible(layout, .themes));

    var no_back = layout;
    no_back.show.back = false;
    try std.testing.expect(!backVisible(no_back, .themes));
    try std.testing.expect(searchIconVisible(no_back, .themes));
}
