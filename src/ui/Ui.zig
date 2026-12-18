//! The launcher window: a gtk4-layer-shell overlay with two floating pieces,
//! the search bar and the results (with an optional detail pane), plus the
//! action panel.
//!
//! One instance lives for the whole daemon; showing and hiding the window is
//! what the global hotkey does. This file holds the window's state and its
//! top-level flow; the parts of that flow live beside it:
//!
//!   show / setView   a view opens: its candidates load (search.loadBase)
//!                    and the window fits it (window_layout.layoutFor);
//!   refresh          each keystroke: search.fill picks the rows, row_list
//!                    builds them and selects one, detail_pane shows it;
//!   keyboard         keys move the selection and run actions (perform);
//!   config           settings.conf, init.lua's overrides, CSS and themes;
//!   dump             `lumen --dump`, the text the end-to-end tests read.
//!
//! The views with state of their own (settings, extensions, preferences,
//! forms, dmenu) are in *_view.zig and dmenu.zig. Main thread only (GTK).

const std = @import("std");
const assert = std.debug.assert;
const glib = @import("glib");
const gtk = @import("gtk");
const core = @import("core");
const os = @import("os");
const item_mod = @import("../item.zig");
const Item = item_mod.Item;
pub const View = item_mod.View;
const Db = @import("../sys/Db.zig");
const hypr = @import("../sys/hypr.zig");
const Apps = @import("../providers/Apps.zig");
const run = @import("../actions.zig");
const index = @import("index");
const stats = @import("../stats.zig");
pub const ContentSearch = @import("ContentSearch.zig");
pub const FileSearch = @import("FileSearch.zig");
pub const FileQuery = @import("inflight.zig").Inflight(FileSearch.Result, FileSearch.query_bytes_max);
const settings_mod = @import("../settings.zig");
const Settings = settings_mod.Settings;
const widgets = @import("widgets.zig");
const labels = @import("labels.zig");
const settings_view = @import("settings_view.zig");
const choose_view = @import("choose_view.zig");
const file_results = @import("file_results.zig");
const detail_pane = @import("detail_pane.zig");
const backdrop = @import("backdrop.zig");
const keyboard = @import("keyboard.zig");
pub const ext_view = @import("ext_view.zig");
pub const dmenu = @import("dmenu.zig");
pub const installer = @import("installer.zig");
const pictures = @import("pictures.zig");
const prefs_view = @import("prefs_view.zig");
const form_view = @import("form_view.zig");
const config = @import("config.zig");
const row_list = @import("row_list.zig");
const search = @import("search.zig");
const window_layout = @import("window_layout.zig");
const ExtHost = @import("../ext/Host.zig");
const ipc = @import("../ipc.zig");
const layout_mod = @import("../layout.zig");
const Inflight = @import("inflight.zig").Inflight;
const ActionPanel = @import("ActionPanel.zig");
const clip_view = @import("clip_view.zig");

const log = std.log.scoped(.ui);
const Kind = core.file_kind.Kind;

const Ui = @This();

/// For main: the search workers' callbacks and the end-to-end tests'
/// `lumen --dump` and `lumen --key`.
pub const onContentResult = file_results.onContentResult;
pub const onFileResult = file_results.onFileResult;
pub const dump = @import("dump.zig").dump;
pub const injectKey = keyboard.injectKey;

// ------------------------------------------------------------ services

gpa: std.mem.Allocator,
io: std.Io,
app: *gtk.Application,
db: Db,
apps: Apps,
/// Coalesces the app monitor's bursts (onAppsChanged).
apps_reload_timer: glib.loop.Source = .{},
app_monitor: ?*glib.AppInfoMonitor = null,
app_monitor_handler: glib.SignalId = 0,
/// File index, started by main once the window exists.
files: ?*index.Service = null,
/// Content (full-text) index, started by main after `files`.
contents: ?*index.ContentService = null,
/// Runs content queries off the UI thread (null: run them inline).
content_search: ?*ContentSearch = null,
/// Runs file-name queries off the UI thread (null: run them inline).
file_search: ?*FileSearch = null,

// ------------------------------------------------------------- widgets

/// True once `build` has made the widgets; until then every widget field is
/// undefined. `build` reads the settings before it makes them, so
/// `applyLayout` waits for this, and the functions that touch the widgets
/// assert it.
built: bool = false,
window: *gtk.Window = undefined,
/// The search bar and the results, sized by the layout settings.
column: *gtk.Box = undefined,
/// lumen.layout from init.lua (defaults until the files load).
layout: layout_mod.Layout = .{},
/// Takes the room above the results when the search bar is at the bottom.
spacer: *gtk.Box = undefined,
search_bar: window_layout.SearchBar = undefined,
/// The island holding the results (and the detail pane).
results: *gtk.Box = undefined,
scroller: *gtk.ScrolledWindow = undefined,
list: *gtk.ListBox = undefined,
/// Extension commands with `grid = true` show their rows here instead.
grid: *gtk.FlowBox = undefined,
detail: detail_pane.DetailPane = .{},
/// The bar under the results (lumen.layout's footer).
footer: window_layout.Footer = undefined,
/// The action panel (Ctrl K).
panel: ActionPanel = .{},
/// Clear full-screen layers under the window, one per monitor: a click on
/// one (anywhere outside Lumen) hides it.
backdrops: [backdrops_max]?*gtk.Window = @splat(null),
frame_clock_hooked: bool = false,

// ------------------------------------------------- the view and its rows

view: View = .root,
/// Views to go back to (Escape, Backspace, the back arrow).
navigation: Navigation = .{},
/// Row to select once the view is built (by its item key).
reselect: ItemKey = .{},
/// Where the row to select again was, for when no row has its key any more
/// (`keepPlace`): the row that took its place is selected instead.
reselect_row: ?usize = null,
/// Where the list was scrolled, to stay there when the row to select again
/// is found (`keepView`): a rebuild nothing typed asked for.
reselect_scroll: ?f64 = null,
/// Lives until the view changes: window list, scripts.
data_arena: std.heap.ArenaAllocator,
/// Candidates of the current view before filtering.
base: []Item = &.{},
/// The clipboard view's entries (`base` points into them), its filter
/// worker and its queries.
clip: clip_view.State = .{},
/// The window Close Window was last sent to: the windows view leaves it out
/// for a while (`ClosedWindow`).
closed_window: ClosedWindow = .{},
/// Lives until the next keystroke: the visible items and rows.
query_arena: std.heap.ArenaAllocator,
/// Visible items, in row order.
items: std.ArrayList(Item) = .empty,
rows: std.ArrayList(row_list.Row) = .empty,
/// Rows past the first `row_list.eager_rows`, built after the frame
/// (`row_list.ensureRows` when something needs them sooner). In
/// `query_arena`.
pending: std.ArrayList(row_list.Pending) = .empty,
pending_idle: glib.loop.Source = .{},
selected: ?usize = null,
scroll: row_list.Scroll = .{},
/// True while the ext view's command shows its rows in `grid`, of
/// `grid_columns` cells across (window_layout.layoutFor sets both).
grid_mode: bool = false,
grid_columns: c_int = ExtHost.grid_columns_default,
/// How result rows look, for the row builders in widgets.zig.
row_look: widgets.RowLook = .{},
/// What Enter does on the selected row, shown inside it.
primary: [:0]const u8 = "",
/// Key of the destructive item waiting for its second Enter.
confirm_key: []const u8 = "",
/// Lowercased keyval that armed `confirm_key` on a physical key press; cleared on release.
confirm_repeat_keyval: ?c_uint = null,
/// Lowercased keyval during an active physical `handleKeyEvent`.
active_keyboard_keyval: ?c_uint = null,
/// Frecency values, reloaded each time the window opens.
frecency_arena: std.heap.ArenaAllocator,
frecency: std.StringHashMapUnmanaged(f64) = .empty,
/// Queries sent to `content_search` and their answers. A keystroke that
/// only sends a new query keeps the rows built from `shown` on screen until
/// its answer arrives.
content_query: Inflight(ContentSearch.Result, ContentSearch.query_bytes_max) = .{},
/// Queries sent to `file_search` (the Files view's, and the root view's
/// files) and their answers. Forgotten when a view opens, so opening one
/// always searches the index as it is then.
file_query: FileQuery = .{},
/// Time spent searching during the current refresh (for `lumen --stats`).
search_ns: u64 = 0,
/// When the last real key press reached the window (monotonic ns).
key_ns: u64 = 0,

// ------------------------------------------------- settings and looks

settings: Settings,
/// $XDG_CONFIG_HOME/lumen: settings, init.lua, extensions, style.css.
config_dir: [:0]const u8 = "",
settings_path: [:0]const u8 = "",
/// The settings file's stamp when Lumen last read or wrote it. A different
/// stamp on disk means the file was edited by hand.
settings_stamp: settings_mod.Stamp = .none,
/// Called after the settings change (main starts or stops the clipboard
/// watcher).
on_settings_changed: ?*const fn () void = null,
appearance: config.Appearance = .{},
/// The style chosen last, whose lumen.set applies when a registry loaded
/// with it arrives (`ext_view.styleDefaults`); empty when none is due.
style_defaults_pending: ExtHost.Registry.StyleName = .{},
/// ~/.config/lumen/icons as last read (row_look.renamed points into it).
icon_arena: ?std.heap.ArenaAllocator = null,
icon_dir_stamp: os.Stamp = .none,
icon_dir_scanned: bool = false,

// ---------------------------------------------------------- extensions

/// Lua extensions and init.lua (null when they could not start).
ext_host: ?*ExtHost = null,
/// What the files define; rows and themes point into it.
ext_registry: ?*ExtHost.Registry = null,
/// The files as last loaded (ExtHost.stamp).
ext_stamp: u64 = 0,
/// The command the ext view shows (its index in the registry).
ext_command: ExtHost.CommandIndex = .gone,
/// Lists asked of `ext_command` and their answers. The visible items point
/// into the latest one, so it is destroyed only after the rows are built
/// again.
ext_list: Inflight(ExtHost.ListResult, ext_query_bytes_max) = .{},
/// The command the last list was asked of: `ext_list.asking` knows only
/// the query.
ext_list_command: ExtHost.CommandIndex = .gone,
/// Extension rows asked for the root search, and their answers.
ext_root_search: Inflight(ExtHost.RootResult, ext_query_bytes_max) = .{},
/// The Lua action running (0: none); its answer decides what happens.
ext_act_generation: ExtHost.RequestGeneration = .none,
/// Deferred `--command` invocations waiting for initial extension load.
pending_commands: std.ArrayList(ext_view.PendingCommand) = .empty,
/// Suppresses key-repeat Backspace navigating back immediately after clearing input,
/// and editing the view gone back to (keyboard.backspaceAction).
backspace_guard: keyboard.BackspaceGuard = .free,
/// Set while `setViewWithQuery` puts the view's query in the search bar:
/// the `changed` it emits are not refreshes of their own (MYP-577).
ignore_changed: bool = false,
/// Consumes one stray row/grid activation triggered by the click that closed the action panel.
suppress_next_activate: bool = false,
/// The extension whose preferences the prefs view lists.
prefs_ext: core.FixedStr(extension_id_bytes_max) = .{},
/// What the input view edits: a preference (index in the registry) or a
/// field of the open form.
input: Edited = .{ .pref = .gone },
/// The open form (index in the registry) and its fields' values (gpa).
form_command: ExtHost.CommandIndex = .gone,
form_values: std.ArrayList([:0]u8) = .empty,
/// A message to show on the selected row after the next extension reload.
/// The reload rebuilds every row, so a message set before it would be lost.
after_reload: core.FixedStr(after_reload_message_bytes_max) = .{},
/// True while `after_reload` waits for the next reload. The text itself is
/// never cleared, only replaced, because the row may still point at it.
after_reload_pending: bool = false,

// ---------------------------------------------------------- other views

/// `lumen --dmenu` waiting for an answer.
picker: ?*dmenu.Session = null,
/// What the choose view lists values for.
choosing: Choosing = .none,
choose_title: [choose_title_bytes_max:0]u8 = @splat(0),

/// A value being edited: an extension's preference or a field of the open
/// form (indexes in the registry and the form).
pub const Edited = union(enum) { pref: ExtHost.PreferenceIndex, field: ExtHost.FieldIndex };

pub const Choosing = union(enum) {
    none,
    setting: settings_mod.Choice,
    kind: Kind,
    /// Open With for one file; both strings are owned by `gpa`.
    file: struct { path: [:0]u8, mime: [:0]u8 },
    /// A choice preference of an extension (index in the registry).
    pref: ExtHost.PreferenceIndex,
    /// A choice field of the open form.
    field: ExtHost.FieldIndex,
};

/// The views to go back to, each with the key of the row that was selected
/// there. When it is full, the oldest view is forgotten, so going back
/// always returns through the views left most recently.
const Navigation = struct {
    entries: [capacity]Entry = undefined,
    count: usize = 0,

    const capacity = 8;
    const Entry = struct {
        view: View,
        key: ItemKey,
        query: core.FixedStr(ext_query_bytes_max) = .{},
        ext_command: ExtHost.CommandIndex = .gone,
        form_command: ExtHost.CommandIndex = .gone,
        prefs_ext: core.FixedStr(extension_id_bytes_max) = .{},
        /// What an input view edited, put back on the way back to it.
        /// Going back used whatever was edited last: a secret typed for
        /// one preference showed in clear as another's value, and was
        /// saved there (MYP-701).
        input: Edited = .{ .pref = .gone },
        /// What a choose view listed values for, put back the same way.
        choosing: Chosen = .none,
    };

    /// What a view needs, besides its row and query, to show again.
    const State = struct {
        ext_command: ExtHost.CommandIndex = .gone,
        form_command: ExtHost.CommandIndex = .gone,
        prefs_ext: []const u8 = "",
        input: Edited = .{ .pref = .gone },
        choosing: Chosen = .none,
    };

    fn push(
        navigation: *Navigation,
        view: View,
        selected_key: []const u8,
        query_text: []const u8,
        state: State,
    ) void {
        assert(navigation.count <= capacity);
        if (navigation.count == capacity) {
            std.mem.copyForwards(
                Entry,
                navigation.entries[0 .. capacity - 1],
                navigation.entries[1..],
            );
            navigation.count -= 1;
        }
        const entry = &navigation.entries[navigation.count];
        entry.* = .{
            .view = view,
            .key = .{},
            .query = .{},
            .ext_command = state.ext_command,
            .form_command = state.form_command,
            .prefs_ext = .{},
            .input = state.input,
            .choosing = state.choosing,
        };
        entry.key.set(selected_key);
        entry.query.set(query_text);
        entry.prefs_ext.set(state.prefs_ext);
        navigation.count += 1;
        assert(navigation.count <= capacity);
    }

    fn pop(navigation: *Navigation) ?Entry {
        assert(navigation.count <= capacity);
        if (navigation.count == 0) return null;
        navigation.count -= 1;
        return navigation.entries[navigation.count];
    }

    /// The newest view that can still show. A command, form, preference or
    /// extension an extension reload took away (`ext_view.remap` marks it
    /// `.gone` or clears `prefs_ext`) is passed over (MYP-617, MYP-654), and
    /// so are Open With for a file other than the one `choosing` now, and
    /// dmenu views.
    fn popLive(navigation: *Navigation, choosing: Choosing) ?Entry {
        while (navigation.pop()) |entry| {
            const gone = switch (entry.view) {
                .ext => entry.ext_command == .gone,
                .form => entry.form_command == .gone,
                .prefs => entry.prefs_ext.len == 0,
                .input => switch (entry.input) {
                    .pref => |pref_index| pref_index == .gone,
                    .field => |field_index| field_index == .gone or
                        entry.form_command == .gone,
                },
                .choose => switch (entry.choosing) {
                    .none => true,
                    .pref => |pref_index| pref_index == .gone,
                    .field => |field_index| field_index == .gone or
                        entry.form_command == .gone,
                    // The entry does not own the path to choose for it
                    // again.
                    .file => !std.meta.eql(Chosen.of(choosing), entry.choosing),
                    .setting, .kind => false,
                },
                // Leaving a dmenu view answered its script: the session is
                // over, and its view came back as an empty list that only
                // Esc left (MYP-703).
                .dmenu => true,
                else => false,
            };
            if (!gone) return entry;
        }
        return null;
    }

    fn clear(navigation: *Navigation) void {
        navigation.count = 0;
    }
};

/// What the choose view lists values for (`Choosing`), kept without owning
/// anything: a file by a hash of its path.
pub const Chosen = union(enum) {
    none,
    setting: settings_mod.Choice,
    kind: Kind,
    file: u64,
    pref: ExtHost.PreferenceIndex,
    field: ExtHost.FieldIndex,

    pub fn of(choosing: Choosing) Chosen {
        return switch (choosing) {
            .none => .none,
            .setting => |choice| .{ .setting = choice },
            .kind => |kind| .{ .kind = kind },
            .file => |file| .{ .file = std.hash.Wyhash.hash(0, file.path) },
            .pref => |pref_index| .{ .pref = pref_index },
            .field => |field_index| .{ .field = field_index },
        };
    }

    /// What to choose for again; null for a file, which `Chosen` does not
    /// hold.
    pub fn restored(chosen: Chosen) ?Choosing {
        return switch (chosen) {
            .none => .none,
            .setting => |choice| .{ .setting = choice },
            .kind => |kind| .{ .kind = kind },
            .file => null,
            .pref => |pref_index| .{ .pref = pref_index },
            .field => |field_index| .{ .field = field_index },
        };
    }
};

/// The app monitor fires in bursts (an install touches many .desktop files):
/// the list is read once this long after the last one.
const apps_reload_delay_ms = 500;
/// Bytes of an extension query kept with its request (`Inflight.asked`).
const ext_query_bytes_max = ExtHost.query_bytes_max;
/// Monitors that get a backdrop; past these, a click on one more monitor
/// does not close Lumen.
const backdrops_max = 8;
/// An extension's id, with room to spare over the longest one Host accepts.
const extension_id_bytes_max = 64;
/// A message kept for the row after a reload (a failed install's reason).
const after_reload_message_bytes_max = 160;
/// The choose view's title ("Open Markdown With", a setting's name).
const choose_title_bytes_max = 96;
/// An item's key kept across a rebuild, to select that row again: the row
/// to reselect, and each view on the navigation stack. Room for a file's
/// key ("file:" and its path): at 80 bytes most paths were cut, and their
/// row was not found again (MYP-606). A longer key is cut, and the first
/// row is selected instead.
const ItemKey = core.FixedStr(1024);

/// A window asked to close. Hyprland lists it until its client has closed
/// it, a few ms after the list built right after the request is read: the
/// row stayed, and Enter on it focused a window that was gone (MYP-538).
pub const ClosedWindow = struct {
    /// Hyprland's address ("0x" and up to 16 hex digits).
    address: core.FixedStr(32) = .{},
    at_ns: u64 = 0,

    /// How long after the request the window is left out of the list. A
    /// client that does not close (unsaved changes) shows again on a
    /// later rebuild; an address Hyprland gives a new window is not
    /// hidden for long.
    pub const hidden_ns = 1 * std.time.ns_per_s;

    /// Whether the window at `address` was just asked to close.
    pub fn hides(closed: *const ClosedWindow, address: []const u8, now_ns: u64) bool {
        if (closed.address.len == 0) return false;
        return closed.address.eql(address) and now_ns -| closed.at_ns < hidden_ns;
    }
};

/// What the view and query arenas keep for next time when reset. They kept
/// all they had ever held: a view that once needed hundreds of MB (the
/// clipboard history loaded whole) held on to them while hidden.
pub const arena_keep: std.heap.ArenaAllocator.ResetMode = .{ .retain_with_limit = 4 << 20 };

comptime {
    assert(extension_id_bytes_max >= ExtHost.id_bytes_max);
    assert(Navigation.capacity > 0);
}

/// End-to-end tests run a second, isolated Lumen (LUMEN_TEST=1): it must not
/// take the keyboard from the session, nor ask Hyprland where to go.
pub fn testMode() bool {
    return glib.env.get(ipc.env.test_mode) != null;
}

/// Takes `db`. Call `build` before anything else: the widgets are made
/// there. Main thread only (GTK), like every method of Ui.
pub fn init(gpa: std.mem.Allocator, io: std.Io, app: *gtk.Application, db: Db) Ui {
    return .{
        .gpa = gpa,
        .io = io,
        .app = app,
        .db = db,
        .apps = .init(gpa),
        .settings = .init(gpa),
        .data_arena = .init(gpa),
        .query_arena = .init(gpa),
        .frecency_arena = .init(gpa),
        .row_look = .{ .gpa = gpa },
    };
}

// ------------------------------------------------------------ building

/// Reads the apps and the settings, then makes the window (hidden).
pub fn build(self: *Ui) void {
    self.apps.reload();
    const monitor = glib.AppInfoMonitor.get();
    self.app_monitor = monitor;
    self.app_monitor_handler = gtk.signal.onChanged(monitor, Ui, self, onAppsChanged);

    config.loadCss(self);
    self.config_dir = self.gpa.printSentinel(
        "{s}/lumen",
        .{glib.env.userConfigDir()},
        0,
    ) catch "";
    self.settings_path = if (self.config_dir.len > 0)
        self.gpa.printSentinel(
            "{s}/settings.conf",
            .{self.config_dir},
            0,
        ) catch ""
    else
        "";
    config.watchColorScheme(self);
    config.reloadSettings(self);

    window_layout.build(self);
    self.built = true;
    config.scanIconDir(self);
    window_layout.applyStructure(self);
}

/// After the next rebuild, the row selected now is selected again (by its
/// key), wherever it moved.
pub fn keepSelection(self: *Ui) void {
    if (self.selectedItem()) |item| self.setReselect("{s}", .{item.key});
}

/// Like `keepSelection`, and when the row is gone (deleted, trashed, closed)
/// or has no key (clipboard entries, windows), the row now in its place is
/// selected: the next Ctrl+X deletes the neighbour, not the first row
/// (MYP-536).
pub fn keepPlace(self: *Ui) void {
    self.keepSelection();
    self.reselect_row = self.selected;
}

/// Like `keepSelection`, and the list stays scrolled where it is if the
/// row is found again: for rows rebuilt under the user's eyes by something
/// they did not do (the content index changing, MYP-606).
pub fn keepView(self: *Ui) void {
    self.keepSelection();
    if (self.reselect.len == 0) return;
    self.reselect_scroll = self.scroller.vadjustment().value();
}

pub fn setReselect(self: *Ui, comptime fmt: []const u8, args: anytype) void {
    self.reselect.print(fmt, args);
}

pub fn actionContext(self: *Ui) run.Context {
    return .{ .gpa = self.gpa, .db = &self.db, .settings = &self.settings };
}

// --------------------------------------------------------- show / hide

/// How soon after a key press a toggle is taken for a chord the keyboard
/// sent while typing, not a request to close.
const toggle_after_key_ns_min = 500 * std.time.ns_per_ms;

/// `lumen` with no arguments: the shortcut that opens the window closes it.
/// Not while typing: a split keyboard's thumb key held a little long sends
/// Right Alt instead of a space, the next space makes the shortcut (Alt
/// Space), and the window closed mid-word with the rest of the typing going
/// to the window behind it.
pub fn toggle(self: *Ui) void {
    if (!gtk.isVisible(self.window)) return self.show();
    const since_key_ns = stats.now() -| self.key_ns;
    if (since_key_ns < toggle_after_key_ns_min) {
        const since_key_ms = since_key_ns / std.time.ns_per_ms;
        log.info("toggle ignored: a key came {d} ms before", .{since_key_ms});
        return;
    }
    self.hide();
}

pub fn show(self: *Ui) void {
    self.showWith(.root, null);
}

/// Shows `view`, optionally with `text` already typed in the search bar.
pub fn showWith(self: *Ui, view: View, text: ?[*:0]const u8) void {
    assert(self.built);
    const show_start_ns = stats.now();
    const was_hidden = !gtk.isVisible(self.window);
    _ = self.frecency_arena.reset(.retain_capacity);
    // Without it, results are ranked by match quality alone.
    const frecency_arena = self.frecency_arena.allocator();
    self.frecency = self.db.loadFrecency(frecency_arena, os.nowSeconds()) catch .empty;
    if (!gtk.isVisible(self.window)) {
        // The settings file may have been edited by hand since the window
        // last opened.
        const settings_stamp = settings_mod.Stamp.of(self.settings_path.ptr);
        if (!settings_stamp.eql(self.settings_stamp)) config.reloadSettings(self);
        if (config.userCssChanged(self)) config.applyAppearance(self, null);
        config.scanIconDir(self);
        ext_view.checkReload(self);
        window_layout.placeOnFocusedMonitor(self);
        // Opening is a good moment to look for edited files.
        if (self.contents) |content_service| content_service.poke();
    }
    self.navigation.clear();
    const target_view = self.resolveShowView(view);
    self.setViewWithQuery(target_view, if (text) |initial| std.mem.span(initial) else "");
    if (was_hidden) backdrop.showBackdrops(self);
    gtk.setVisible(self.window, true);
    self.window.present();
    _ = gtk.widget(self.search_bar.entry).grabFocus();
    // Focusing selects the text; put the cursor at the end instead.
    gtk.editable(self.search_bar.entry).setPosition(-1);

    // Time to the first painted frame (the frame clock exists once the
    // window is realized, so it is hooked on the first show).
    if (!self.frame_clock_hooked) {
        if (gtk.widget(self.window).frameClock()) |clock| {
            gtk.signal.onAfterPaint(clock, onAfterPaint);
            self.frame_clock_hooked = true;
        }
    }
    if (was_hidden) {
        if (stats.pending) |*pending_stats| {
            pending_stats.start_ns = show_start_ns;
            pending_stats.is_show = true;
        }
    }
}

fn onAfterPaint() void {
    stats.onPainted();
}

/// What the first show used to do while the user waited (~175 ms of it,
/// against ~7 for later shows): the window's surface and its renderer (a
/// Vulkan device), and the root view's rows, styles and text measured. Now
/// ~31 ms. Runs once, hidden, right after the daemon starts.
pub fn prewarm(self: *Ui) void {
    if (gtk.isVisible(self.window)) return;
    const window = gtk.widget(self.window);
    window.realize();
    backdrop.prewarmBackdrops(self);
    self.setView(.root);
    _ = window.measureMinimum(.horizontal, -1);
    _ = window.measureMinimum(.vertical, -1);
}

pub fn hide(self: *Ui) void {
    assert(self.built);
    // Window actions wait for Hyprland to give the focus back.
    hypr.sendAfterHide();
    dmenu.finish(self, null);
    // Moving through Change Theme previews each theme; hiding without
    // choosing one puts back the theme in use.
    if (self.view == .themes) config.applyAppearance(self, null);
    self.panel.close();
    self.confirm_key = "";
    self.confirm_repeat_keyval = null;
    self.ext_act_generation = .none;
    self.backspace_guard = .free;
    self.suppress_next_activate = false;
    gtk.setVisible(self.window, false);
    backdrop.hideBackdrops(self);
}

// --------------------------------------------------------------- views

/// Opens `view`, remembering where to go back to.
pub fn navigate(self: *Ui, view: View) void {
    self.rememberView();
    self.setView(view);
}

/// Choose, ext, form, prefs, input and dmenu views need state of their own;
/// without it, their parent view opens instead.
fn resolveShowView(self: *Ui, view: View) View {
    return switch (view) {
        .choose => switch (self.choosing) {
            .none => .settings,
            .setting, .kind, .file => .choose,
            .pref => |pref_index| blk: {
                const registry = self.ext_registry orelse break :blk .settings;
                break :blk if (registry.preference(pref_index) != null) .choose else .settings;
            },
            .field => |field_index| if (form_view.field(self, field_index) != null)
                .choose
            else
                .settings,
        },
        .ext => if (ext_view.command(self) != null) .ext else .root,
        .form => if (form_view.hasCommand(self)) .form else .root,
        .prefs => blk: {
            const registry = self.ext_registry orelse break :blk .settings;
            const id = self.prefs_ext.slice();
            break :blk if (id.len > 0 and ext_view.hasExtension(registry, id)) .prefs else .settings;
        },
        .input => if (prefs_view.inputPref(self) != null) .input else .root,
        .dmenu => if (self.picker != null) .dmenu else .root,
        else => view,
    };
}

/// Remembers the view shown now (its row, query, command, form and prefs
/// extension) to go back to. Opening a command, form or prefs calls it before
/// setting `ext_command`, `form_command` or `prefs_ext` (MYP-439).
pub fn rememberView(self: *Ui) void {
    const selected_key = if (self.selectedItem()) |item| item.key else "";
    self.navigation.push(self.view, selected_key, self.query(), .{
        .ext_command = self.ext_command,
        .form_command = self.form_command,
        .prefs_ext = self.prefs_ext.slice(),
        .input = self.input,
        .choosing = .of(self.choosing),
    });
}

/// Back to the previous view, on the row and query it was left from.
pub fn goBack(self: *Ui) void {
    const entry = self.navigation.popLive(self.choosing) orelse return self.setView(.root);
    // The values belong to the form left: any return to another form starts over.
    const form_changed = entry.form_command != self.form_command;
    self.ext_command = entry.ext_command;
    self.form_command = entry.form_command;
    self.prefs_ext = entry.prefs_ext;
    if (form_changed) form_view.reset(self);
    switch (entry.view) {
        .input => self.input = entry.input,
        // A file is still the one chosen for (`popLive`).
        .choose => if (entry.choosing.restored()) |choosing| {
            choose_view.setChoosing(self, choosing);
        },
        else => {},
    }
    self.reselect = entry.key;
    self.setViewWithQuery(entry.view, entry.query.slice());
}

/// Sets the search entry text, sanitizing invalid UTF-8 bytes so GTK's
/// `g_utf8_strlen` never reads past the NUL terminator.
pub fn setEntryText(self: *Ui, text: [:0]const u8) void {
    if (std.unicode.utf8ValidateSlice(text)) {
        gtk.editable(self.search_bar.entry).setText(text.ptr);
        return;
    }
    const clean = core.utf8.sanitizeAlloc(self.gpa, text) catch "";
    defer if (clean.len > 0) self.gpa.free(clean);
    gtk.editable(self.search_bar.entry).setText(clean.ptr);
}

/// The view's rows again, query and place kept (a setting changed).
pub fn rebuild(self: *Ui) void {
    _ = self.data_arena.reset(arena_keep);
    self.base = search.loadBase(self, self.data_arena.allocator());
    self.refresh();
    // The rows were built again from the current app list, so the lists an
    // earlier reload replaced can be freed.
    self.apps.dropStale();
}

pub fn setView(self: *Ui, view: View) void {
    self.setViewWithQuery(view, "");
}

/// Switches to `view` with `initial_query` in the search bar without
/// triggering an extra intermediate refresh that would drop `reselect`.
pub fn setViewWithQuery(self: *Ui, view: View, initial_query: [:0]const u8) void {
    assert(self.built);
    const leaving_themes = self.view == .themes and view != .themes;
    // Leaving the dmenu view answers the waiting `lumen --dmenu` with
    // nothing.
    if (self.view == .dmenu and view != .dmenu) dmenu.finish(self, null);
    // A place kept is the old view's (`keepPlace`): its rows are going.
    self.reselect_row = null;
    self.reselect_scroll = null;
    // Change Theme starts on the theme in use.
    if (view == .themes and self.reselect.len == 0) {
        self.setReselect("theme:{s}", .{self.settings.theme});
    }
    self.view = view;
    if (view == .root) self.navigation.clear();
    if (leaving_themes) config.applyAppearance(self, null);
    self.panel.close();
    self.confirm_key = "";
    self.confirm_repeat_keyval = null;
    self.ext_act_generation = .none;
    self.backspace_guard = .free;
    self.suppress_next_activate = false;
    _ = self.data_arena.reset(arena_keep);
    // Its answer was the index as it was then: searched again.
    file_results.forgetFileQuery(self);
    if (view == .ext) ext_view.enter(self);
    // A password preference hides what is typed.
    self.search_bar.entry.setVisibility(
        !(view == .input and prefs_view.isPassword(self)),
    );
    self.base = search.loadBase(self, self.data_arena.allocator());
    self.updateViewChrome();

    // One refresh, with `initial_query` typed. Replacing a text with another
    // emits `changed` twice (deleted, then inserted): the first refresh, on
    // an empty query, took `reselect`, and the second selected the first
    // row (MYP-577).
    const clean_query: [:0]const u8 = if (std.unicode.utf8ValidateSlice(initial_query))
        initial_query
    else
        core.utf8.sanitizeAlloc(self.gpa, initial_query) catch "";
    const owns_query = clean_query.ptr != initial_query.ptr and clean_query.len > 0;
    defer if (owns_query) self.gpa.free(clean_query);

    const current = gtk.editable(self.search_bar.entry).text();
    if (!std.mem.eql(u8, current, clean_query)) {
        assert(!self.ignore_changed);
        self.ignore_changed = true;
        defer self.ignore_changed = false;
        gtk.editable(self.search_bar.entry).setText(clean_query.ptr);
    }
    self.refresh();
    // The rows are this base's now: nothing points into replaced app lists.
    self.apps.dropStale();
    self.refocusSearch();
}

/// Gives the search bar the keyboard back, its text left unselected, if
/// something took it while the window shows: typing after a click on a row
/// went to the row, or to a row already gone (MYP-552).
pub fn refocusSearch(self: *Ui) void {
    if (!gtk.isVisible(self.window)) return;
    if (gtk.widget(self.search_bar.entry).hasFocus()) return;
    _ = self.search_bar.entry.grabFocusWithoutSelecting();
}

/// Applies layout, placeholder, scope chip, and footer title for `self.view`
/// without clearing the search query.
pub fn updateViewChrome(self: *Ui) void {
    const view = self.view;
    window_layout.layoutFor(self, view);
    var placeholder_bytes: [128]u8 = undefined;
    self.search_bar.entry.setPlaceholderText(
        self.placeholderFor(view, &placeholder_bytes),
    );
    self.search_bar.scope.setText(self.viewTitle());
    gtk.setVisible(
        self.search_bar.scope,
        view != .root and self.layout.show.scope and self.layout.searchbar.has(.scope),
    );
    self.footer.title.setText(self.viewTitle());
}

/// The view's name: the search bar's scope chip and the footer's title.
pub fn viewTitle(self: *Ui) [*:0]const u8 {
    return switch (self.view) {
        .root => "Lumen",
        .clipboard => "Clipboard History",
        .windows => "Search Windows",
        .files => "Search Files",
        .contents => "Search File Contents",
        .settings => "Settings",
        .themes => "Change Theme",
        .default_apps => "Default Apps",
        .choose => &self.choose_title,
        .ext => if (ext_view.command(self)) |shown| shown.title else "Extension",
        .dmenu => dmenu.title(self),
        .prefs => prefs_view.title(self),
        .input => prefs_view.inputTitle(self),
        .form => form_view.title(self),
    };
}

/// The search bar's text while empty, for `view` (`out` may hold it).
fn placeholderFor(self: *Ui, view: View, out: *[128]u8) [*:0]const u8 {
    // lumen.layout's placeholder: "Go…" at the root, "<view>…" elsewhere.
    if (self.layout.placeholder.len > 0) {
        if (view == .root) return self.layout.placeholder.ptr;
        const title = std.mem.span(self.viewTitle());
        const text = std.mem.printSentinel(out, "{s}…", .{title}, 0) catch return "…";
        return text.ptr;
    }
    return switch (view) {
        .root => "Search for apps and commands...",
        .clipboard => "Type to filter entries...",
        .windows => "Search windows...",
        .files => "Search files...",
        .contents => "Search text inside files...",
        .settings => "Search settings...",
        .themes => "Search themes...",
        .default_apps => "Search file kinds...",
        .choose => if (self.choosing == .setting) "Filter values..." else "Search apps...",
        .ext => ext_view.placeholder(self, out),
        .dmenu => "Filter...",
        .prefs => "Search preferences...",
        .input => prefs_view.inputTitle(self),
        .form => "Search fields...",
    };
}

// ------------------------------------------------------------- refresh

/// The search bar's text, as typed.
pub fn query(self: *Ui) []const u8 {
    return gtk.editable(self.search_bar.entry).text();
}

/// The rows again for the query: on every keystroke, and when an answer
/// the rows wait for arrives.
pub fn refresh(self: *Ui) void {
    assert(self.built);
    const start_ns = stats.now();
    if (search.answerPending(self, start_ns)) return;
    self.search_ns = 0;
    defer {
        const elapsed_ns = stats.now() - start_ns;
        stats.pending = .{
            .start_ns = start_ns,
            .view = self.view,
            .search_ns = self.search_ns,
            .rows_ns = elapsed_ns -| self.search_ns,
            .is_show = false,
        };
    }
    // The panel lists the actions of a row that is about to go. Keys go to
    // the panel while it is open, so only an answer arriving (a list, the
    // root search, content, an extension reload, an app reload) gets here
    // with it open; an extension row's actions live in that answer's
    // predecessor, which is freed once the rows are rebuilt, and Enter
    // would have run them on whatever row is selected then.
    if (self.panel.isOpen()) self.panel.close();
    assert(!self.panel.isOpen());
    row_list.resetRows(self);
    self.confirm_key = "";
    self.confirm_repeat_keyval = null;
    self.grid.removeAll();
    widgets.forgetGridPictures();
    widgets.forgetRowIcons();

    const arena = self.query_arena.allocator();
    const query_text = std.mem.trim(u8, self.query(), " ");
    search.fill(self, arena, query_text, start_ns);
    row_list.showEmptyOrResults(self, arena, query_text);
    row_list.selectAfterRefresh(self);
    // The grid builds every cell at once: nothing of it waits in `pending`.
    if (self.grid_mode) assert(self.pending.items.len == 0);
    if (self.selected) |row_selected| assert(row_selected < self.rows.items.len);
}

pub fn selectedItem(self: *Ui) ?*Item {
    const row_index = self.selected orelse return null;
    return &self.items.items[self.rows.items[row_index].item orelse return null];
}

// ------------------------------------------------------------- actions

/// Opens the action panel on the selected row's actions.
pub fn openPanel(self: *Ui) void {
    assert(self.built);
    const item = self.selectedItem() orelse return;
    self.panel.standOn(self.column);
    self.panel.show(item_mod.actionsFor(item));
}

/// Runs one of the selected row's actions (a row of the action panel, or
/// what Enter and Ctrl+Enter do).
pub fn performEntry(self: *Ui, entry: item_mod.Entry) void {
    if (entry.operation == .ext) return ext_view.perform(self, entry.index);
    self.perform(entry.operation);
}

const clip_clear_confirm_key = "clip:clear";

/// Updates `confirm_key` for `target`: returns true when waiting for a
/// second confirmation press, false once confirmed. When `keyboard_keyval` is
/// non-null (a physical keyboard event), auto-repeats of the same key before
/// release keep returning true instead of confirming.
pub fn confirmStep(
    confirm_key: *[]const u8,
    repeat_keyval: *?c_uint,
    target: []const u8,
    keyboard_keyval: ?c_uint,
) bool {
    if (std.mem.eql(u8, confirm_key.*, target)) {
        if (keyboard_keyval) |kv| {
            if (repeat_keyval.* == kv) return true;
        }
        repeat_keyval.* = null;
        return false;
    }
    confirm_key.* = target;
    repeat_keyval.* = keyboard_keyval;
    return true;
}

/// Destructive commands need a second Enter: true while waiting for it
/// (the row says so).
pub fn needsConfirm(self: *Ui, item: *const Item) bool {
    if (!confirmStep(
        &self.confirm_key,
        &self.confirm_repeat_keyval,
        item.key,
        self.active_keyboard_keyval,
    )) return false;
    self.primary = self.query_arena.allocator().printSentinel(
        "Press ↵ again to {s}",
        .{item.title},
        0,
    ) catch return true;
    row_list.setHint(self, self.primary, .warning);
    return true;
}

/// Clearing the entire clipboard history requires a second confirmation press.
fn needsConfirmClearClips(self: *Ui) bool {
    if (!confirmStep(
        &self.confirm_key,
        &self.confirm_repeat_keyval,
        clip_clear_confirm_key,
        self.active_keyboard_keyval,
    )) return false;
    self.primary = "Press again to delete all clipboard entries";
    row_list.setHint(self, self.primary, .warning);
    return true;
}

/// It did not work: say so on the selected row. `message` must outlive the
/// rows.
pub fn showFailure(self: *Ui, message: [:0]const u8) void {
    self.primary = message;
    row_list.setHint(self, message, .warning);
}

/// A Lua action is running.
pub fn showRunning(self: *Ui) void {
    self.primary = "Running...";
    row_list.setHint(self, self.primary, .action);
}

/// Runs `operation` on the selected row.
pub fn perform(self: *Ui, operation: item_mod.Operation) void {
    const item = self.selectedItem() orelse return;
    if (item.action == .pick and !item.action.pick.selectable) return;
    const primary = operation == .run or operation == .open;
    if (item.confirm and primary and self.needsConfirm(item)) return;
    if (operation == .clip_clear and self.needsConfirmClearClips()) return;
    self.panel.close();
    // Ranking only, and Db logs its own failures: the action goes ahead
    // whether or not the use was recorded.
    if (primary and item.key.len > 0 and item.action != .setting and item.action != .pick) {
        self.db.recordUse(item.key, os.nowSeconds()) catch {};
    }
    if (primary and item.action == .ext_command) {
        return ext_view.activate(self, item.action.ext_command.index);
    }
    if (item.action == .pick) {
        if (operation == .pick_typed) return dmenu.chooseTyped(self);
        return dmenu.choose(self, item.action.pick.index);
    }

    // A clipboard row holds the head of its entry: what is pasted or copied
    // is all of it, read now.
    var whole = item.*;
    var clip_arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer clip_arena.deinit();
    const uses_text = switch (operation) {
        .run, .open, .clip_paste, .clip_copy => true,
        else => false,
    };
    if (item.action == .clip and uses_text) {
        const content = self.db.clipContent(clip_arena.allocator(), item.action.clip) catch {
            return self.showFailure("Could not read the entry");
        };
        whole.detail = content orelse {
            self.setView(self.view);
            return;
        };
    }
    if (operation == .clip_delete or operation == .clip_clear) {
        // Cancel any in-flight past-heads worker read before deleting and
        // checkpointing the WAL (MYP-740).
        clip_view.cancelSearch(self);
    }
    const outcome = run.perform(self.actionContext(), &whole, operation);
    switch (outcome) {
        .hide => self.hide(),
        .stay => {},
        .refresh_view => {
            if (operation == .close_window) {
                // Hyprland only asks the client to close: the list read
                // now still has the window, a few ms more (MYP-538).
                self.closed_window.address.set(whole.action.focus_window);
                self.closed_window.at_ns = os.monotonicNs();
            }
            self.keepPlace();
            self.rebuild();
        },
        .open_view => |view| self.navigate(view),
        .setting => |setting_action| {
            settings_view.performSetting(self, setting_action.setting, setting_action.operation);
        },
        .choose_app => |file| choose_view.chooseAppFor(self, file.path, file.entry),
        .failed => |message| self.showFailure(message),
    }
}

// ----------------------------------------------------------------- apps

/// At shutdown: the timers and idle callbacks the window keeps pending,
/// so none runs against a window being torn down, and the clipboard
/// filter's worker (its answers are such callbacks).
pub fn removeSources(self: *Ui) void {
    os.assertMainThread();
    self.apps_reload_timer.cancel();
    if (self.app_monitor) |monitor| {
        if (self.app_monitor_handler != 0) {
            glib.object.disconnect(monitor, self.app_monitor_handler);
            self.app_monitor_handler = 0;
        }
        monitor.unref();
        self.app_monitor = null;
    }
    self.pending_idle.cancel();
    clip_view.shutdown(self);
    if (self.scroll.tick != 0) {
        gtk.widget(self.scroller).removeTickCallback(self.scroll.tick);
        self.scroll.tick = 0;
    }
    dmenu.finish(self, null);
    choose_view.setChoosing(self, .none);
    pictures.shutdown();
    config.shutdown(self);
    @import("../providers/scripts.zig").shutdown();
    installer.shutdown();
    ext_view.cancelPendingCommands(self);
}

/// An install or update changes many .desktop files: one reload (~5 ms of
/// parsing) for the burst. Hidden, the next show builds its view anew.
fn onAppsChanged(self: *Ui) void {
    if (!self.apps_reload_timer.active()) {
        self.apps_reload_timer = glib.loop.addTimeout(apps_reload_delay_ms, Ui, self, reloadApps);
    }
}

fn reloadApps(self: *Ui) glib.loop.Control {
    self.apps_reload_timer.clear();
    self.apps.reload();
    if (gtk.isVisible(self.window)) {
        self.keepSelection();
        self.rebuild();
    } else {
        // Hidden, nothing needs the replaced list before the next show
        // builds its view anew: it goes now, with the rows and candidates
        // pointing into it (their widgets hold their own references). Each
        // reload while hidden kept one more until then, and a long upgrade
        // reloads many times.
        row_list.clearRows(self);
        self.base = &.{};
        clip_view.reset(self);
        self.apps.dropStale();
    }
    return .stop;
}

test {
    _ = @import("dmenu.zig");
    _ = @import("inflight.zig");
    _ = @import("window_layout.zig");
    _ = @import("row_list.zig");
    _ = @import("search.zig");
    _ = @import("ClipFilter.zig");
    _ = @import("ClipSearch.zig");
    _ = @import("FileSearch.zig");
    _ = @import("clip_view.zig");
    _ = @import("config.zig");
    _ = @import("dump.zig");
    _ = @import("ActionPanel.zig");
    _ = @import("choose_view.zig");
    _ = @import("prefs_view.zig");
}

test "Navigation forgets the oldest view when it is full" {
    var navigation: Navigation = .{};
    const views = [_]View{
        .settings, .themes, .files, .contents, .clipboard,
        .windows,  .prefs,  .form,  .choose,   .input,
    };
    for (views, 0..) |view, i| {
        var key_buffer: [8]u8 = undefined;
        var query_buffer: [16]u8 = undefined;
        var ext_buffer: [16]u8 = undefined;
        navigation.push(
            view,
            try std.fmt.bufPrint(&key_buffer, "row{d}", .{i}),
            try std.fmt.bufPrint(&query_buffer, "q{d}", .{i}),
            .{
                .ext_command = .from(i),
                .form_command = .from(i + 1),
                .prefs_ext = try std.fmt.bufPrint(&ext_buffer, "ext{d}", .{i}),
            },
        );
    }
    try std.testing.expectEqual(Navigation.capacity, navigation.count);
    // The last `capacity` views come back newest first with query and commands intact.
    var expected = views.len;
    while (navigation.pop()) |entry| {
        expected -= 1;
        try std.testing.expectEqual(views[expected], entry.view);
        var key_buffer: [8]u8 = undefined;
        var query_buffer: [16]u8 = undefined;
        var ext_buffer: [16]u8 = undefined;
        try std.testing.expectEqualStrings(
            try std.fmt.bufPrint(&key_buffer, "row{d}", .{expected}),
            entry.key.slice(),
        );
        try std.testing.expectEqualStrings(
            try std.fmt.bufPrint(&query_buffer, "q{d}", .{expected}),
            entry.query.slice(),
        );
        try std.testing.expectEqual(ExtHost.CommandIndex.from(expected), entry.ext_command);
        try std.testing.expectEqual(ExtHost.CommandIndex.from(expected + 1), entry.form_command);
        try std.testing.expectEqualStrings(
            try std.fmt.bufPrint(&ext_buffer, "ext{d}", .{expected}),
            entry.prefs_ext.slice(),
        );
    }
    try std.testing.expectEqual(views.len - Navigation.capacity, expected);
}

test "going back passes over stale commands, forms, prefs, inputs and choices" {
    var navigation: Navigation = .{};
    navigation.push(.root, "", "", .{});
    navigation.push(.prefs, "p", "kept-pref", .{ .prefs_ext = "notes" });
    navigation.push(.ext, "row", "kept", .{ .ext_command = .from(3) });
    navigation.push(.input, "", "", .{ .input = .{ .pref = .gone } });
    navigation.push(.input, "", "", .{ .input = .{ .field = .from(0) } });
    navigation.push(.choose, "", "", .{ .choosing = .{ .pref = .gone } });
    navigation.push(.form, "", "", .{ .ext_command = .from(3) });
    navigation.push(.ext, "", "", .{});
    const ext_entry = navigation.popLive(.none).?;
    try std.testing.expectEqual(View.ext, ext_entry.view);
    try std.testing.expectEqual(ExtHost.CommandIndex.from(3), ext_entry.ext_command);
    try std.testing.expectEqualStrings("kept", ext_entry.query.slice());
    const prefs_entry = navigation.popLive(.none).?;
    try std.testing.expectEqual(View.prefs, prefs_entry.view);
    try std.testing.expectEqualStrings("notes", prefs_entry.prefs_ext.slice());
    try std.testing.expectEqual(View.root, navigation.popLive(.none).?.view);
    try std.testing.expect(navigation.popLive(.none) == null);
    // Only gone entries left: nothing to go back to (the caller opens root).
    navigation.push(.form, "", "", .{});
    try std.testing.expect(navigation.popLive(.none) == null);
}

test "going back restores what an input or choose view was for (MYP-701, MYP-703)" {
    var navigation: Navigation = .{};
    navigation.push(.root, "", "", .{});
    navigation.push(.input, "", "s3cr3t", .{ .input = .{ .pref = .from(1) } });
    navigation.push(.choose, "", "", .{ .choosing = .{ .setting = .width } });
    navigation.push(.dmenu, "", "", .{});
    var path = "/home/user/notes.md".*;
    var mime = "text/markdown".*;
    const file: Choosing = .{ .file = .{ .path = &path, .mime = &mime } };
    navigation.push(.choose, "", "", .{ .choosing = .of(file) });
    navigation.push(.choose, "", "", .{ .choosing = .of(file) });

    // Open With for the file chosen now comes back; for another, it does not.
    try std.testing.expectEqual(View.choose, navigation.popLive(file).?.view);
    var other_path = "/home/user/other.md".*;
    const other: Choosing = .{ .file = .{ .path = &other_path, .mime = &mime } };
    // A dmenu view is over once left.
    const choose_entry = navigation.popLive(other).?;
    try std.testing.expectEqual(View.choose, choose_entry.view);
    try std.testing.expectEqual(Choosing{ .setting = .width }, choose_entry.choosing.restored().?);
    // The input view edits the preference it was left on, whatever is
    // edited now.
    const input_entry = navigation.popLive(.none).?;
    try std.testing.expectEqual(View.input, input_entry.view);
    try std.testing.expectEqual(Edited{ .pref = .from(1) }, input_entry.input);
    try std.testing.expectEqualStrings("s3cr3t", input_entry.query.slice());
    try std.testing.expectEqual(View.root, navigation.popLive(.none).?.view);
}

test "resolveShowView protects uninitialized internal subviews and defaults indices to gone" {
    var ui = Ui.init(std.testing.allocator, std.testing.io, @ptrFromInt(@alignOf(usize)), undefined);
    defer {
        ui.apps.deinit();
        ui.settings.deinit();
        ui.data_arena.deinit();
        ui.query_arena.deinit();
        ui.frecency_arena.deinit();
    }
    try std.testing.expectEqual(ExtHost.CommandIndex.gone, ui.ext_command);
    try std.testing.expectEqual(ExtHost.CommandIndex.gone, ui.form_command);
    try std.testing.expectEqual(Edited{ .pref = .gone }, ui.input);

    try std.testing.expectEqual(View.settings, ui.resolveShowView(.choose));
    try std.testing.expectEqual(View.settings, ui.resolveShowView(.prefs));
    try std.testing.expectEqual(View.root, ui.resolveShowView(.ext));
    try std.testing.expectEqual(View.root, ui.resolveShowView(.form));
    try std.testing.expectEqual(View.root, ui.resolveShowView(.input));
    try std.testing.expectEqual(View.root, ui.resolveShowView(.dmenu));

    ui.choosing = .{ .setting = .width };
    try std.testing.expectEqual(View.choose, ui.resolveShowView(.choose));
}

test "confirmStep requires a second matching press after key release before confirming" {
    var key: []const u8 = "";
    var repeat_keyval: ?c_uint = null;

    // Synthetic (--key) presses confirm on the second call.
    try std.testing.expect(confirmStep(&key, &repeat_keyval, clip_clear_confirm_key, null));
    try std.testing.expectEqualStrings(clip_clear_confirm_key, key);
    try std.testing.expect(!confirmStep(&key, &repeat_keyval, clip_clear_confirm_key, null));

    // Held physical Enter repeats without release do NOT confirm.
    key = "";
    repeat_keyval = null;
    try std.testing.expect(confirmStep(&key, &repeat_keyval, "sys:shutdown", glib.keys.key.Return));
    try std.testing.expect(confirmStep(&key, &repeat_keyval, "sys:shutdown", glib.keys.key.Return));
    try std.testing.expect(confirmStep(&key, &repeat_keyval, "sys:shutdown", glib.keys.key.Return));
    // Releasing Return clears repeat_keyval; the next press confirms.
    repeat_keyval = null;
    try std.testing.expect(!confirmStep(&key, &repeat_keyval, "sys:shutdown", glib.keys.key.Return));

    // Held physical Ctrl+Shift+X repeats without release do NOT clear clipboard history.
    key = "";
    repeat_keyval = null;
    try std.testing.expect(confirmStep(&key, &repeat_keyval, clip_clear_confirm_key, glib.keys.key.x));
    try std.testing.expect(confirmStep(&key, &repeat_keyval, clip_clear_confirm_key, glib.keys.key.x));
    repeat_keyval = null;
    try std.testing.expect(!confirmStep(&key, &repeat_keyval, clip_clear_confirm_key, glib.keys.key.x));

    // Switching target requires confirmation for the new target.
    try std.testing.expect(confirmStep(&key, &repeat_keyval, "cmd:restart", glib.keys.key.Return));
    try std.testing.expectEqualStrings("cmd:restart", key);
}

test "a window asked to close is left out of the list for a moment only (MYP-538)" {
    var closed: ClosedWindow = .{};
    try std.testing.expect(!closed.hides("", 0));
    closed.address.set("0x55d0c0a1b2c0");
    closed.at_ns = 10 * std.time.ns_per_s;
    try std.testing.expect(closed.hides("0x55d0c0a1b2c0", closed.at_ns + 5 * std.time.ns_per_ms));
    try std.testing.expect(!closed.hides("0x55d0c0a1b2c1", closed.at_ns));
    try std.testing.expect(!closed.hides("0x55d0c0a1b2c0", closed.at_ns + ClosedWindow.hidden_ns));
}
