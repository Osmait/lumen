//! What a row in the list is, and what can be done with it.

const std = @import("std");
const assert = std.debug.assert;
const indexes = @import("ext/indexes.zig");
const glib = @import("glib");
const core = @import("core");
const settings = @import("settings.zig");

pub const Color = enum { red, orange, yellow, green, blue, purple, pink, gray };

pub const Icon = union(enum) {
    none,
    /// App icon from its .desktop file.
    gicon: glib.Icon,
    /// Symbolic icon on a coloured tile (built-in commands).
    tile: struct { name: [:0]const u8, color: Color },
    /// A full-colour icon from the icon theme ("firefox"), at full size.
    named: [:0]const u8,
    /// An image file (PNG, SVG...), scaled to the icon's size.
    file: [:0]const u8,
    emoji: [:0]const u8,
    /// File extension on a coloured tile ("GO", "ZIG").
    badge: struct { text: [:0]const u8, color: core.file_badge.Color },
    /// A language's official logo (`ui/logos.zig`).
    logo: core.file_badge.Logo,
    /// A theme's colours, as a small preview tile.
    swatch: struct { id: []const u8, background: u24, foreground: u24, accent: u24 },

    /// An icon given by name: a path is a file, "*-symbolic" goes on a grey
    /// tile, anything else shows in full colour. `name` must outlive the
    /// icon.
    pub fn byName(name: [:0]const u8) Icon {
        if (name.len > 0 and name[0] == '/') return .{ .file = name };
        if (std.mem.endsWith(u8, name, "-symbolic")) {
            return .{ .tile = .{ .name = name, .color = .gray } };
        }
        return .{ .named = name };
    }
};

/// `ext`: the list of an extension command (which one is in the UI).
/// `dmenu`: lines from `lumen --dmenu`. `prefs`: an extension's preferences;
/// `input`: typing a preference's or a form field's value; `form`: an
/// extension's form.
pub const View = enum {
    root,
    clipboard,
    windows,
    files,
    contents,
    settings,
    themes,
    default_apps,
    choose,
    ext,
    dmenu,
    prefs,
    input,
    form,
};

pub const System = enum {
    lock,
    sleep,
    restart,
    shutdown,
    logout,
    volume_up,
    volume_down,
    volume_mute,
    mic_mute,
    play_pause,
    next_track,
    prev_track,
    toggle_dark,
    empty_trash,
};

pub const WindowOperation = enum {
    toggle_floating,
    toggle_fullscreen,
    toggle_maximize,
    pin,
    close,
    next_workspace,
    prev_workspace,
    move_next_monitor,
};

pub const Action = union(enum) {
    app: glib.AppInfo,
    view: View,
    system: System,
    layout: core.geometry.Layout,
    window_operation: WindowOperation,
    /// Hyprland window address.
    focus_window: [:0]const u8,
    /// Row id in the clipboard table; the text is in `Item.detail`.
    clip: @import("sys/Db.zig").ClipId,
    /// `cwd` is the folder it runs in: its own, or its `currentDirectoryPath`.
    script: struct { path: [:0]const u8, mode: core.script_meta.Mode, cwd: [:0]const u8 },
    /// Calculator result; `Item.detail` holds the plain value to copy.
    calc,
    setting: Setting,
    /// A file or directory from the index.
    file: struct {
        path: [:0]const u8,
        is_dir: bool,
        /// Line of a content match; null when not from a content search.
        line: ?u32 = null,
        /// The match is in text extracted from a PDF/Office document.
        extracted: bool = false,
        /// The document's size when a content search found it (0: unknown):
        /// with `mtime_ns`, it names its cached extraction.
        size: u64 = 0,
        /// The document's nanosecond mtime when a content search found it.
        mtime_ns: i64 = 0,

        pub fn entry(file: @This()) core.file_kind.Entry {
            return if (file.is_dir) .folder else .file;
        }
    },
    /// An extension command (its index in the extension registry): opens
    /// its list, or runs it when it has no list.
    ext_command: struct { index: indexes.CommandIndex, run: bool },
    /// A row listed by an extension command.
    ext_item: ExtItem,
    /// An extension that failed to load; `Item.detail` holds the error.
    ext_problem,
    /// A line given to `lumen --dmenu` (its index).
    pick: struct { index: u32, selectable: bool },
};

pub const Metadata = struct { label: [:0]const u8, value: [:0]const u8 };

/// Label and value pairs a row shows in the detail pane. The pane has one
/// line of widgets for each.
pub const metadata_max = 4;

pub const ExtItem = struct {
    /// The extension command that listed it (index in the registry), and
    /// whether in its list or in the root search.
    command: indexes.CommandIndex,
    from_root_search: bool = false,
    /// The list result it came from: its Lua actions run against that one.
    list_generation: @import("ext/generation.zig").RequestGeneration,
    /// Position in the list the extension returned.
    row_index: u32,
    actions: []const ExtAction,
    /// Labels and keys of `actions`, in the same order.
    entries: []const Entry,
};

/// What an extension row's action does. All but `lua` run in the UI
/// without a trip to the extension thread.
pub const ExtAction = union(enum) {
    /// A Lua function, run on the extension thread.
    lua,
    /// A URL, or a path (with the Default Apps from Settings).
    open: [:0]const u8,
    copy: []const u8,
    paste: []const u8,
    exec: []const [:0]const u8,
};

/// Rows of the Settings views.
pub const Setting = union(enum) {
    toggle: settings.Toggle,
    /// Opens the list of values for a setting.
    choose: settings.Choice,
    /// Opens the list of apps for a file kind.
    kind: core.file_kind.Kind,
    /// A value in that list ("large", a desktop file id; "" is automatic).
    pick: [:0]const u8,
    theme: []const u8,
    /// A style (Change Theme > Styles): its name.
    style: []const u8,
    /// Opens another settings list (themes, default apps).
    go: View,
    /// Open With: open the file being chosen for with this app (desktop id).
    open_with: [:0]const u8,
    open_file,
    reset,
    /// Opens an extension's preferences (its id).
    ext_prefs: [:0]const u8,
    /// Changes one preference (its index in the extension registry).
    pref: indexes.PreferenceIndex,
    /// Saves what was typed in the input view.
    save_input,
    /// Changes a field of the open form (its index in the form).
    field: indexes.FieldIndex,
    /// Submits the open form.
    submit_form,
    /// An extension's folder, git pull, removal (its id).
    ext_open: [:0]const u8,
    ext_update: [:0]const u8,
    ext_uninstall: [:0]const u8,
};

pub const Item = struct {
    /// Frecency key ("app:firefox.desktop"); empty when not tracked.
    key: []const u8 = "",
    title: [:0]const u8,
    subtitle: [:0]const u8 = "",
    accessory: [:0]const u8 = "",
    icon: Icon = .none,
    /// Extra words the search matches on.
    keywords: []const u8 = "",
    action: Action,
    /// Destructive: needs a second Enter.
    confirm: bool = false,
    /// Full text for the detail pane / the value to copy.
    detail: []const u8 = "",
    /// `detail` is Pango markup (an extension's markdown).
    markup: bool = false,
    /// Label and value pairs for the detail pane's Information block.
    meta: []const Metadata = &.{},
    /// A picture for a grid cell (an image file's path).
    image: [:0]const u8 = "",
    /// Shown only in the detail pane: the folder, and a short fact (e.g.
    /// "line 58 · 10 matches"), when the list row has no room for them.
    where: [:0]const u8 = "",
    fact: [:0]const u8 = "",
    /// Section header above the row in lists grouped by section.
    section: [:0]const u8 = "",
    score: i32 = 0,
    /// When it was copied or last changed, in Unix seconds (0: unknown).
    /// Apart from `score`: filtering rewrites the score, and the clipboard
    /// detail then dated copies to 1969.
    time_s: i64 = 0,
};

pub const Operation = enum {
    open,
    run,
    copy_name,
    copy_path,
    reset_ranking,
    focus,
    close_window,
    clip_paste,
    clip_copy,
    clip_delete,
    clip_clear,
    calc_copy,
    calc_paste,
    show_in_folder,
    copy_file,
    trash,
    open_at_line,
    open_with,
    always_use,
    copy_detail,
    /// An extension action: `Entry.index` says which.
    ext,
    /// `lumen --dmenu`: answer with the text typed instead of a line.
    pick_typed,
};

pub const Entry = struct {
    label: [:0]const u8,
    /// Shown as key caps, e.g. "↵", "Ctrl ↵", "Ctrl X".
    keys: [:0]const u8,
    operation: Operation,
    /// For `Operation.ext`: which of the row's actions.
    index: u8 = 0,
};

/// Actions for the action panel (Ctrl+K). The first is Enter, the second
/// Ctrl+Enter.
pub fn actionsFor(item: *const Item) []const Entry {
    const entries: []const Entry = switch (item.action) {
        .app => &.{
            .{ .label = "Open Application", .keys = "↵", .operation = .open },
            .{ .label = "Copy Name", .keys = "Ctrl ↵", .operation = .copy_name },
            .{ .label = "Copy Desktop File Path", .keys = "Ctrl Shift C", .operation = .copy_path },
            .{ .label = "Reset Ranking", .keys = "", .operation = .reset_ranking },
        },
        .view => &.{
            .{ .label = "Open Command", .keys = "↵", .operation = .open },
            .{ .label = "Reset Ranking", .keys = "", .operation = .reset_ranking },
        },
        .system, .layout, .window_operation, .script => &.{
            .{ .label = "Run Command", .keys = "↵", .operation = .run },
            .{ .label = "Reset Ranking", .keys = "", .operation = .reset_ranking },
        },
        .focus_window => &.{
            .{ .label = "Switch to Window", .keys = "↵", .operation = .focus },
            .{ .label = "Close Window", .keys = "Ctrl ↵", .operation = .close_window },
        },
        .clip => &.{
            .{ .label = "Paste to Active App", .keys = "↵", .operation = .clip_paste },
            .{ .label = "Copy to Clipboard", .keys = "Ctrl ↵", .operation = .clip_copy },
            .{ .label = "Delete Entry", .keys = "Ctrl X", .operation = .clip_delete },
            .{ .label = "Delete All Entries", .keys = "Ctrl Shift X", .operation = .clip_clear },
        },
        .file => |file| if (file.line != null and !file.extracted) &.{
            .{ .label = "Open at Line", .keys = "↵", .operation = .open_at_line },
            .{ .label = "Open", .keys = "Ctrl ↵", .operation = .open },
            .{ .label = "Open With...", .keys = "Ctrl O", .operation = .open_with },
            .{ .label = "Show in Folder", .keys = "", .operation = .show_in_folder },
            .{ .label = "Copy Path", .keys = "Ctrl Shift C", .operation = .copy_path },
            .{ .label = "Copy File", .keys = "Ctrl Shift F", .operation = .copy_file },
        } else &.{
            .{ .label = "Open", .keys = "↵", .operation = .open },
            .{ .label = "Show in Folder", .keys = "Ctrl ↵", .operation = .show_in_folder },
            .{ .label = "Open With...", .keys = "Ctrl O", .operation = .open_with },
            .{ .label = "Copy Path", .keys = "Ctrl Shift C", .operation = .copy_path },
            .{ .label = "Copy File", .keys = "Ctrl Shift F", .operation = .copy_file },
            .{ .label = "Move to Trash", .keys = "Ctrl X", .operation = .trash },
        },
        .setting => |setting| settingActions(setting),
        .calc => &.{
            .{ .label = "Copy Answer", .keys = "↵", .operation = .calc_copy },
            .{ .label = "Paste Answer", .keys = "Ctrl ↵", .operation = .calc_paste },
        },
        .ext_command => |command| if (command.run) &.{
            .{ .label = "Run Command", .keys = "↵", .operation = .run },
            .{ .label = "Reset Ranking", .keys = "", .operation = .reset_ranking },
        } else &.{
            .{ .label = "Open Command", .keys = "↵", .operation = .open },
            .{ .label = "Reset Ranking", .keys = "", .operation = .reset_ranking },
        },
        .ext_item => |ext_item| ext_item.entries,
        .ext_problem => &.{.{ .label = "Copy Error", .keys = "↵", .operation = .copy_detail }},
        .pick => |pick| if (pick.selectable) &.{
            .{ .label = "Select", .keys = "↵", .operation = .run },
            .{ .label = "Use Typed Text", .keys = "Ctrl ↵", .operation = .pick_typed },
        } else &.{
            .{ .label = "Use Typed Text", .keys = "Ctrl ↵", .operation = .pick_typed },
        },
    };
    // The action panel and Enter run `entries[0]`. An extension's row has
    // at least one action: Host refuses `actions = {}`.
    assert(entries.len >= 1);
    return entries;
}

/// The actions of a row in the Settings views: most run the row, Open With
/// can also remember the app.
fn settingActions(setting: Setting) []const Entry {
    return switch (setting) {
        .toggle => &.{.{ .label = "Toggle", .keys = "↵", .operation = .run }},
        .choose, .kind, .go => &.{.{ .label = "Change", .keys = "↵", .operation = .run }},
        .pick => &.{.{ .label = "Select", .keys = "↵", .operation = .run }},
        .theme => &.{.{ .label = "Use Theme", .keys = "↵", .operation = .run }},
        .style => &.{.{ .label = "Use Style", .keys = "↵", .operation = .run }},
        .open_with => &.{
            .{ .label = "Open", .keys = "↵", .operation = .run },
            .{ .label = "Open and Always Use", .keys = "Ctrl ↵", .operation = .always_use },
        },
        .open_file => &.{.{ .label = "Open Settings File", .keys = "↵", .operation = .run }},
        .reset => &.{.{ .label = "Reset All Settings", .keys = "↵", .operation = .run }},
        .ext_prefs, .pref, .field => &.{.{ .label = "Change", .keys = "↵", .operation = .run }},
        .submit_form => &.{.{ .label = "Submit", .keys = "↵", .operation = .run }},
        .ext_open => &.{.{ .label = "Open Folder", .keys = "↵", .operation = .run }},
        .ext_update => &.{.{ .label = "Update", .keys = "↵", .operation = .run }},
        .ext_uninstall => &.{.{ .label = "Uninstall", .keys = "↵", .operation = .run }},
        .save_input => &.{.{ .label = "Save", .keys = "↵", .operation = .run }},
    };
}
