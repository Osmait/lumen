//! The choose view: the values one thing can take, to pick one. What it
//! lists for is `Ui.choosing` (set with `setChoosing`): a setting's choices,
//! the apps for a file kind (Default Apps) or for one file (Open With), or
//! a choice preference or form field of an extension (prefs_view.zig and
//! form_view.zig fill those rows with `pickRow`). Picking a row (`pick`)
//! stores the value where it belongs and goes back.

const std = @import("std");
const assert = std.debug.assert;
const glib = @import("glib");
const core = @import("core");
const item_mod = @import("../item.zig");
const Item = item_mod.Item;
const proc = @import("../sys/proc.zig");
const run = @import("../actions.zig");
const os = @import("os");
const settings_mod = @import("../settings.zig");
const Settings = settings_mod.Settings;
const Host = @import("../ext/Host.zig");
const config = @import("config.zig");
const form_view = @import("form_view.zig");
const labels = @import("labels.zig");
const prefs_view = @import("prefs_view.zig");
const settings_view = @import("settings_view.zig");
const appendRow = settings_view.appendRow;
const Ui = @import("Ui.zig");

const log = std.log.scoped(.ui);

/// What the choose view lists values for next; frees the file it chose for.
pub fn setChoosing(ui: *Ui, next: Ui.Choosing) void {
    if (ui.choosing == .file) {
        ui.gpa.free(ui.choosing.file.path);
        ui.gpa.free(ui.choosing.file.mime);
    }
    ui.choosing = next;
    var title_bytes: [ui.choose_title.len - 1]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&title_bytes);
    // A title longer than the buffer is cut on a character boundary rather
    // than dropped, because an empty title tells the user nothing: the
    // writer is full, and what it holds is kept. A file name that is not
    // UTF-8 shows U+FFFD where it is not, and the rest of the title after
    // it (MYP-533).
    writeChooseTitle(ui, &writer, next) catch {};
    const title = core.utf8.sanitizeCut(ui.choose_title[0 .. ui.choose_title.len - 1], writer.buffered());
    ui.choose_title[title.len] = 0;
}

/// The choose view's title for what it lists values for.
fn writeChooseTitle(
    ui: *Ui,
    writer: *std.Io.Writer,
    choosing: Ui.Choosing,
) std.Io.Writer.Error!void {
    switch (choosing) {
        .none => {},
        .setting => |choice| try writer.writeAll(chooseTitle(choice)),
        .kind => |kind| try writer.print("Open {s} With", .{kind.title()}),
        .file => |file| {
            try writer.print("Open {s} With", .{std.Io.Dir.path.basename(file.path)});
        },
        .pref => |pref_index| if (ui.ext_registry) |registry| {
            if (registry.preference(pref_index)) |preference| try writer.writeAll(preference.title);
        },
        .field => |field_index| if (form_view.field(ui, field_index)) |form_field| {
            try writer.writeAll(form_field.title);
        },
    }
}

/// The choose view's rows: the values of what it was opened for.
pub fn candidates(ui: *Ui, arena: std.mem.Allocator) []Item {
    var out: std.ArrayList(Item) = .empty;
    switch (ui.choosing) {
        .none => {},
        .setting => |choice| {
            var value_bytes: [32]u8 = undefined;
            const current = ui.settings.choiceValue(choice, &value_bytes);
            for (choiceOptions(arena, choice)) |option| {
                const row = pickRow(arena, option, current) catch break;
                out.append(arena, row) catch break;
            }
        },
        .kind => |kind| appOptions(
            ui,
            arena,
            &out,
            kind.sampleMime(),
            ui.settings.open_with.get(@tagName(kind)),
            false,
        ),
        .file => |file| appOptions(ui, arena, &out, file.mime, null, true),
        .pref => |pref_index| prefs_view.choiceCandidates(ui, arena, &out, pref_index),
        .field => |field_index| form_view.choiceCandidates(ui, arena, &out, field_index),
    }
    return out.items;
}

/// A value picked in the choose view, for what it was opened for.
pub fn pick(ui: *Ui, value: [:0]const u8) void {
    switch (ui.choosing) {
        .setting => |choice| {
            if (!ui.settings.setChoice(choice, value)) {
                return ui.showFailure("Could not save the settings");
            }
            if (config.saveSettingsPatch(
                ui,
                .{ .choice = .{ .key = choice, .value = value } },
            )) |message| {
                return ui.showFailure(message);
            }
            ui.goBack();
        },
        .kind => |kind| {
            if (ui.settings.setOpenWith(@tagName(kind), value)) {
                if (config.saveSettingsPatch(ui, .{
                    .open_with = .{ .key = @tagName(kind), .value = value },
                })) |message| {
                    return ui.showFailure(message);
                }
            } else |err| {
                log.warn("default app for {t}: {t}", .{ kind, err });
                return ui.showFailure("Could not save the settings");
            }
            ui.goBack();
        },
        .pref => |pref_index| prefs_view.pick(ui, pref_index, value),
        .field => |field_index| form_view.pick(ui, field_index, value),
        .none, .file => {},
    }
}

const Option = Host.PreferenceChoice;

/// A row of the choose view: `option`, checked when it is the `current`
/// value.
pub fn pickRow(
    arena: std.mem.Allocator,
    option: Option,
    current: []const u8,
) std.mem.Allocator.Error!Item {
    return .{
        .key = try arena.print("pick:{s}", .{option.value}),
        .title = option.label,
        .accessory = if (std.mem.eql(u8, option.value, current)) "✓" else "",
        .icon = .{ .tile = .{ .name = "object-select-symbolic", .color = .gray } },
        .action = .{ .setting = .{ .pick = option.value } },
    };
}

/// The values a choice can take, in the order they are listed.
pub fn choiceOptions(arena: std.mem.Allocator, choice: settings_mod.Choice) []const Option {
    return switch (choice) {
        .text_size => enumOptions(settings_mod.TextSize, .{
            .small = "Small",
            .default = "Default",
            .large = "Large",
        }),
        .position => enumOptions(settings_mod.Position, .{
            .upper_third = "Upper Third",
            .center = "Center",
        }),
        .width => enumOptions(settings_mod.Width, .{
            .narrow = "Narrow",
            .default = "Default",
            .wide = "Wide",
        }),
        .height => enumOptions(settings_mod.Height, .{
            .short = "Short",
            .default = "Default",
            .tall = "Tall",
        }),
        .density => enumOptions(settings_mod.Density, .{
            .compact = "Compact",
            .default = "Default",
            .comfortable = "Comfortable",
        }),
        .opacity => numberOptions(&settings_mod.opacity_choices, &.{
            "100% (Opaque)",
            "97%",
            "90%",
            "80%",
        }),
        .clipboard_keep => numberOptions(&settings_mod.keep_choices, &.{
            "100 entries",
            "500 entries",
            "1,000 entries",
            "5,000 entries",
        }),
        .icon_theme => iconThemes(arena),
        .terminal => programOptions(arena, &settings_mod.terminals, run.autoTerminal()),
        .editor => programOptions(arena, &settings_mod.editors, run.autoEditor()),
    };
}

/// "Automatic" with the program it finds (`automatic_command`), then the
/// programs of `programs` that are installed.
fn programOptions(
    arena: std.mem.Allocator,
    programs: []const settings_mod.Program,
    automatic_command: []const u8,
) []const Option {
    var out: std.ArrayList(Option) = .empty;
    const automatic_base = std.Io.Dir.path.basename(automatic_command);
    var automatic_name: []const u8 = automatic_base;
    for (programs) |program| if (std.mem.eql(u8, program.command, automatic_base)) {
        automatic_name = program.title;
    };
    appendRow(Option, arena, &out, .{
        .value = "",
        .label = arena.printSentinel("Automatic ({s})", .{automatic_name}, 0) catch "Automatic",
    });
    const installed = installedOf(programs);
    for (programs, installed) |program, is_installed| {
        if (is_installed) {
            appendRow(Option, arena, &out, .{
                .value = program.command,
                .label = program.title,
            });
        }
    }
    return out.items;
}

/// Most programs in one of Settings' lists (`settings_mod.terminals`,
/// `settings_mod.editors`).
const programs_max = @max(settings_mod.terminals.len, settings_mod.editors.len);

/// Which programs of a list are on PATH, kept until PATH or one of its
/// folders changes: Settings searched PATH for 15+ programs for each of its
/// rows, every time it showed or a setting changed.
const InstalledCache = struct {
    stamp: ?u64 = null,
    installed: [programs_max]bool = undefined,
};
var terminals_installed: InstalledCache = .{};
var editors_installed: InstalledCache = .{};

/// Whether each of `programs` is installed, from the cache while PATH is
/// unchanged. Main thread.
fn installedOf(programs: []const settings_mod.Program) []const bool {
    const cache = if (programs.ptr == &settings_mod.terminals)
        &terminals_installed
    else if (programs.ptr == &settings_mod.editors)
        &editors_installed
    else
        unreachable;
    assert(programs.len <= programs_max);
    const stamp = pathStamp();
    if (cache.stamp != stamp) {
        for (programs, cache.installed[0..programs.len]) |program, *installed| {
            installed.* = proc.have(program.command);
        }
        cache.stamp = stamp;
    }
    return cache.installed[0..programs.len];
}

/// $PATH and the stat of each of its folders: installing or removing a
/// program changes its folder's mtime.
fn pathStamp() u64 {
    var hasher: std.hash.Wyhash = .init(0);
    const path_env = glib.env.get("PATH") orelse "";
    hasher.update(path_env);
    var folders = std.mem.tokenizeScalar(u8, path_env, ':');
    while (folders.next()) |folder| {
        var folder_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const folder_z = std.mem.printSentinel(&folder_buffer, "{s}", .{folder}, 0) catch continue;
        hasher.update(std.mem.asBytes(&os.Stamp.of(folder_z.ptr)));
    }
    return hasher.final();
}

/// The options of a setting stored as one of `Enum`'s tags, in the tags'
/// order. The values are the tags' own names, so they cannot drift from
/// what Settings parses; each tag needs a label.
fn enumOptions(
    comptime Enum: type,
    comptime option_labels: std.enums.EnumFieldStruct(Enum, [:0]const u8, null),
) []const Option {
    const options = comptime blk: {
        const tags = std.enums.values(Enum);
        var built: [tags.len]Option = undefined;
        for (tags, &built) |tag, *option| {
            option.* = .{ .value = @tagName(tag), .label = @field(option_labels, @tagName(tag)) };
        }
        break :blk built;
    };
    return &options;
}

/// The options of a number setting: the values Settings offers, written
/// as Settings reads them back, with a label for each in the same order.
fn numberOptions(
    comptime values: anytype,
    comptime value_labels: []const [:0]const u8,
) []const Option {
    const options = comptime blk: {
        std.debug.assert(values.len == value_labels.len);
        var built: [value_labels.len]Option = undefined;
        for (values, value_labels, &built) |value, label, *option| {
            option.* = .{ .value = std.fmt.comptimePrint("{d}", .{value}), .label = label };
        }
        break :blk built;
    };
    return &options;
}

/// Folders under the icon directories that are not themes to pick:
/// hicolor is every theme's fallback, and "default" is the cursor theme's
/// alias.
const icon_folders_not_themes = [_][]const u8{ "hicolor", "default" };

/// Whether the icon folder `name` is one of `icon_folders_not_themes`.
fn notAnIconTheme(name: []const u8) bool {
    for (icon_folders_not_themes) |folder| {
        if (std.mem.eql(u8, name, folder)) return true;
    }
    return false;
}

/// The icon themes found, kept until one of the icon folders changes:
/// Settings read every theme's index.theme (8 KB each, dozens of themes)
/// for each row it showed and each setting changed. Main thread.
var icon_themes_cache: struct {
    stamp: ?u64 = null,
    arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator),
    options: []const Option = &.{},
} = .{};

/// "Automatic", then the icon themes installed, in `arena`; from the cache
/// while the icon folders are unchanged (a theme added or removed changes
/// its folder's mtime).
fn iconThemes(arena: std.mem.Allocator) []const Option {
    const roots = iconRoots(arena);
    var hasher: std.hash.Wyhash = .init(0);
    for (roots) |root| {
        hasher.update(root);
        const root_z = arena.dupeSentinel(u8, root, 0) catch continue;
        hasher.update(std.mem.asBytes(&os.Stamp.of(root_z.ptr)));
    }
    const stamp = hasher.final();
    const cache = &icon_themes_cache;
    if (cache.stamp != stamp) {
        _ = cache.arena.reset(.retain_capacity);
        cache.options = scanIconThemes(cache.arena.allocator(), roots);
        cache.stamp = stamp;
    }
    // Copied: a row may still hold them when the cache is made again.
    const options = arena.alloc(Option, cache.options.len) catch return &.{};
    for (cache.options, options) |cached, *option| {
        option.* = .{
            .value = arena.dupeSentinel(u8, cached.value, 0) catch "",
            .label = arena.dupeSentinel(u8, cached.label, 0) catch "",
        };
    }
    return options;
}

/// The folders icon themes are installed in, in `arena`.
fn iconRoots(arena: std.mem.Allocator) []const []const u8 {
    // Out of memory, a folder is left out of the list: the themes in the
    // others still show.
    var roots: std.ArrayList([]const u8) = .empty;
    const home = glib.env.homeDir();
    const user_data_dir = glib.env.userDataDir();
    appendRow([]const u8, arena, &roots, arena.print("{s}/.icons", .{home}) catch "");
    appendRow([]const u8, arena, &roots, arena.print("{s}/icons", .{user_data_dir}) catch "");
    var system_data_dirs = glib.env.systemDataDirs();
    while (system_data_dirs.next()) |data_dir| {
        const root = arena.print("{s}/icons", .{data_dir}) catch "";
        appendRow([]const u8, arena, &roots, root);
    }
    return roots.items;
}

/// "Automatic", then the icon themes installed (folders under `roots` with
/// an index.theme that lists icon directories: cursor themes have none),
/// by their names.
fn scanIconThemes(arena: std.mem.Allocator, roots: []const []const u8) []const Option {
    var out: std.ArrayList(Option) = .empty;
    out.append(
        arena,
        .{ .value = "", .label = "Automatic (the desktop's)" },
    ) catch return out.items;
    for (roots) |root| {
        const root_z = arena.dupeSentinel(u8, root, 0) catch continue;
        const fd = os.openDir(root_z.ptr) catch continue;
        defer os.close(fd);
        var iter: os.DirIter = .{ .fd = fd };
        while (iter.next() catch null) |entry| {
            const name = entry.name;
            if (notAnIconTheme(name) or !settings_mod.isToken(name)) continue;
            var listed = false;
            for (out.items) |option| listed = listed or std.mem.eql(u8, option.value, name);
            if (listed) continue;
            const index_path = arena.printSentinel(
                "{s}/{s}/index.theme",
                .{ root, name },
                0,
            ) catch continue;
            var index_head: [8192]u8 = undefined;
            const text = os.readHead(index_path.ptr, &index_head);
            if (std.mem.find(u8, text, "\nDirectories=") == null) continue;
            var label: []const u8 = name;
            const name_key = "\nName=";
            if (std.mem.find(u8, text, name_key)) |name_at| {
                const rest = text[name_at + name_key.len ..];
                label = std.mem.trimEnd(
                    u8,
                    rest[0 .. std.mem.findScalar(u8, rest, '\n') orelse rest.len],
                    "\r",
                );
            }
            out.append(arena, .{
                .value = arena.dupeSentinel(u8, name, 0) catch continue,
                // A theme's own file: any bytes, made valid UTF-8.
                .label = labels.displayText(arena, label),
            }) catch break;
        }
    }
    return out.items;
}

/// The current value of a choice, as shown.
pub fn choiceLabel(ui: *Ui, arena: std.mem.Allocator, choice: settings_mod.Choice) [:0]const u8 {
    var value_bytes: [32]u8 = undefined;
    const value = ui.settings.choiceValue(choice, &value_bytes);
    for (choiceOptions(arena, choice)) |option| {
        if (std.mem.eql(u8, option.value, value)) return option.label;
    }
    // Set by hand to something not offered (not installed, unusual value).
    return arena.dupeSentinel(u8, value, 0) catch "";
}

/// The choose view's title for a setting: the setting's row title.
pub fn chooseTitle(choice: settings_mod.Choice) []const u8 {
    return switch (choice) {
        .text_size => "Text Size",
        .opacity => "Window Opacity",
        .position => "Window Position",
        .width => "Window Width",
        .height => "Window Height",
        .density => "Density",
        .icon_theme => "Icon Theme",
        .clipboard_keep => "Clipboard Entries to Keep",
        .terminal => "Terminal",
        .editor => "Editor for Open at Line",
    };
}

/// Apps for `mime`: those that declare it first, then every other app (any
/// app can be told to open anything). `open_now`: rows open the file
/// instead of saving a choice.
pub fn appOptions(
    ui: *Ui,
    arena: std.mem.Allocator,
    out: *std.ArrayList(Item),
    mime: [:0]const u8,
    current: ?[]const u8,
    open_now: bool,
) void {
    if (!open_now) {
        const system_default = glib.AppInfo.defaultForType(mime, false);
        defer if (system_default) |app_info| app_info.unref();
        const name: [:0]const u8 = if (system_default) |app_info| blk: {
            const display_name = app_info.displayName() orelse "";
            break :blk arena.dupeSentinel(u8, display_name, 0) catch "";
        } else "none set";
        out.append(arena, .{
            .key = "pick:",
            .title = "System Default",
            .subtitle = name,
            .accessory = if (current == null) "✓" else "",
            .icon = .{ .tile = .{ .name = "emblem-default-symbolic", .color = .gray } },
            .action = .{ .setting = .{ .pick = "" } },
        }) catch return;
    }
    var declared: std.StringHashMapUnmanaged(void) = .empty;
    var app_list = glib.AppList.allForType(mime);
    defer app_list.deinit();
    var iter = app_list.iterator();
    while (iter.next()) |app_info| {
        const app_id = app_info.id() orelse continue;
        const id = arena.dupe(u8, app_id) catch continue;
        declared.put(arena, id, {}) catch {
            log.warn("out of memory: an app may list under Other Apps", .{});
        };
    }
    for ([_]bool{ true, false }) |want_declared| {
        for (ui.apps.items) |app| {
            const id = app.action.app.id() orelse continue;
            if (declared.contains(id) != want_declared) continue;
            const id_z = arena.dupeSentinel(u8, id, 0) catch continue;
            out.append(arena, .{
                .key = arena.print("pick:{s}", .{id}) catch "",
                .section = if (want_declared) "Recommended" else "Other Apps",
                .title = app.title,
                .subtitle = app.subtitle,
                .accessory = if (current != null and std.mem.eql(u8, current.?, id)) "✓" else "",
                .icon = app.icon,
                .keywords = app.keywords,
                .action = .{
                    .setting = if (open_now) .{ .open_with = id_z } else .{ .pick = id_z },
                },
            }) catch return;
        }
    }
}

/// Open With once, or Open and Always Use: the app becomes the default
/// for the file's kind (or its extension).
pub const OpenWithChoice = enum { once, as_default };

/// Opens the file being chosen for with app `id`.
pub fn openWith(ui: *Ui, id: [:0]const u8, choice: OpenWithChoice) void {
    if (ui.choosing != .file) return;
    const file = ui.choosing.file;
    // The file opens even when the app could not be saved as its default:
    // a settings.conf that could not be written lost what was asked first
    // (MYP-688).
    const save_failure = if (choice == .as_default)
        saveDefaultApp(ui, file.path, file.mime, id)
    else
        null;
    if (!run.openWith(file.path, id)) return ui.showFailure("Could not open it");
    // The window stays to say what was not saved.
    if (save_failure) |message| return ui.showFailure(message);
    ui.hide();
}

/// Saves app `id` as the default for the kind of the file at `path` (or
/// its extension). Null when saved, or when there is nothing to save it
/// for; else what failed, to show.
fn saveDefaultApp(ui: *Ui, path: []const u8, mime: []const u8, id: [:0]const u8) ?[:0]const u8 {
    var extension_bytes: [16]u8 = undefined;
    const key = defaultAppKey(
        &ui.settings,
        &extension_bytes,
        mime,
        std.Io.Dir.path.basename(path),
    );
    if (key.len == 0) return null;
    ui.settings.setOpenWith(key, id) catch |err| {
        log.warn("default app for {s}: {t}", .{ key, err });
        return "Could not save the settings";
    };
    return config.saveSettingsPatch(ui, .{ .open_with = .{ .key = key, .value = id } });
}

/// The `[open-with]` key a default app for a file named `name` of type
/// `mime` is saved under: an existing extension key if one is already set for
/// `name` (so "Open and Always Use" updates what `appForName` actually uses,
/// MYP-735), else its kind ("text"), else its extension (".log", in
/// `extension_buffer`); empty when it has neither.
fn defaultAppKey(
    settings: *const settings_mod.Settings,
    extension_buffer: []u8,
    mime: []const u8,
    name: []const u8,
) []const u8 {
    if (settings.matchedExtensionKey(name, extension_buffer)) |existing| return existing;
    if (core.file_kind.of(mime, name, .file)) |kind| return @tagName(kind);
    return core.file_kind.extensionKey(extension_buffer, name);
}

/// The type Open With lists apps for: a folder's own, whatever its name
/// (`guessed` is the type its name suggests, null when none).
fn openWithMime(entry: core.file_kind.Entry, guessed: ?[]const u8) []const u8 {
    // A folder's name says nothing of what it holds: "chart.js" was taken
    // for a script, its Recommended apps were editors, and Always Use made
    // the file manager the default for text (MYP-717).
    if (entry == .folder) return core.file_kind.Kind.folder.sampleMime();
    return guessed orelse labels.mime_unknown;
}

/// Open With for a file or folder from the files or contents view.
pub fn chooseAppFor(ui: *Ui, path: [:0]const u8, entry: core.file_kind.Entry) void {
    const guessed = if (entry == .file) glib.gio.guessContentType(path) else null;
    defer if (guessed) |guessed_type| guessed_type.deinit();
    const guessed_text = if (guessed) |guessed_type| guessed_type.slice() else null;
    const mime = ui.gpa.dupeSentinel(u8, openWithMime(entry, guessed_text), 0) catch return;
    const owned = ui.gpa.dupeSentinel(u8, path, 0) catch {
        ui.gpa.free(mime);
        return;
    };
    setChoosing(ui, .{ .file = .{ .path = owned, .mime = mime } });
    ui.reselect.clear();
    ui.navigate(.choose);
}

test "every listed choice is a value Settings accepts" {
    var settings = Settings.init(std.testing.allocator);
    defer settings.deinit();
    const fixed_choices = [_]settings_mod.Choice{
        .text_size, .opacity, .position, .width, .height, .density, .clipboard_keep,
    };
    for (fixed_choices) |choice| {
        const options = choiceOptions(std.testing.allocator, choice);
        try std.testing.expect(options.len > 0);
        for (options) |option| {
            try std.testing.expect(settings.setChoice(choice, option.value));
        }
    }
}

test "Open With on a folder lists and saves for Folders, whatever its name (MYP-717)" {
    var settings = settings_mod.Settings.init(std.testing.allocator);
    defer settings.deinit();
    var extension_bytes: [16]u8 = undefined;
    for ([_][]const u8{ "chart.js", "conf.d", "Photos.jpg", "site.html", "Projects" }) |name| {
        const mime = openWithMime(.folder, "text/javascript");
        try std.testing.expectEqualStrings("inode/directory", mime);
        try std.testing.expectEqualStrings("folder", defaultAppKey(&settings, &extension_bytes, mime, name));
    }
    // Files still go by their type, then their extension.
    try std.testing.expectEqualStrings("text/javascript", openWithMime(.file, "text/javascript"));
    try std.testing.expectEqualStrings(labels.mime_unknown, openWithMime(.file, null));
    const image_key = defaultAppKey(&settings, &extension_bytes, "image/jpeg", "a.jpg");
    try std.testing.expectEqualStrings("image", image_key);
    try std.testing.expectEqualStrings(
        ".xyz",
        defaultAppKey(&settings, &extension_bytes, labels.mime_unknown, "notes.xyz"),
    );
    // MYP-735: if an extension already has an explicit open_with rule,
    // defaultAppKey returns that extension so Open and Always Use updates it.
    try settings.setOpenWith(".log", "org.example.LogViewer.desktop");
    try std.testing.expectEqualStrings(
        ".log",
        defaultAppKey(&settings, &extension_bytes, "text/plain", "server.log"),
    );
    try std.testing.expectEqualStrings(
        "text",
        defaultAppKey(&settings, &extension_bytes, "text/plain", "notes.txt"),
    );
}

test "scanIconThemes skips non-token folder names (MYP-779)" {
    var test_dir: os.TestDir = try .init();
    defer test_dir.deinit();
    try test_dir.write("Papirus-Dark/index.theme", "[Icon Theme]\nName=Papirus Dark\nDirectories=16x16\n");
    try test_dir.write("Flat Remix/index.theme", "[Icon Theme]\nName=Flat Remix\nDirectories=16x16\n");
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const options = scanIconThemes(arena_state.allocator(), &.{test_dir.absolute});
    var saw_papirus = false;
    var saw_flat_remix = false;
    for (options) |opt| {
        if (std.mem.eql(u8, opt.value, "Papirus-Dark")) saw_papirus = true;
        if (std.mem.eql(u8, opt.value, "Flat Remix")) saw_flat_remix = true;
    }
    try std.testing.expect(saw_papirus);
    try std.testing.expect(!saw_flat_remix);
}
