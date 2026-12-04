//! Extension preferences in Settings: a row per extension that declares
//! some, a list of its preferences, and the input view text values are
//! typed in. Values go to the extension's preferences.json, which Lua reads
//! as `lumen.preferences`; saving reloads the extensions.

const std = @import("std");
const gtk = @import("gtk");
const core = @import("core");
const item_mod = @import("../item.zig");
const Item = item_mod.Item;
const Host = @import("../ext/Host.zig");
const os = @import("os");
const Ui = @import("Ui.zig");
const settings_view = @import("settings_view.zig");
const choose_view = @import("choose_view.zig");
const form_view = @import("form_view.zig");

const log = std.log.scoped(.prefs);

/// Settings > Extensions: every installed extension, those that failed to
/// load too (to update or remove them).
pub fn extensionRows(ui: *Ui, arena: std.mem.Allocator, out: *std.ArrayList(Item)) void {
    const registry = ui.ext_registry orelse return;
    for (registry.extensions) |extension| {
        var preference_count: usize = 0;
        for (registry.preferences) |preference| {
            preference_count += @intFromBool(std.mem.eql(u8, preference.extension, extension.id));
        }
        out.append(arena, .{
            .key = arena.print("set:ext:{s}", .{extension.id}) catch continue,
            .section = "Extensions",
            .title = extension.title,
            .subtitle = extension.id,
            .accessory = if (preference_count > 0)
                countText(arena, preference_count, "setting", "settings")
            else
                countText(arena, extension.commands, "command", "commands"),
            .icon = .{ .tile = .{ .name = "application-x-addon-symbolic", .color = .purple } },
            .keywords = "extension preferences update uninstall",
            .action = .{ .setting = .{ .ext_prefs = extension.id } },
        }) catch return;
    }
    for (registry.problems) |problem| {
        if (std.mem.eql(u8, problem.extension, Host.config_extension_id)) continue;
        out.append(arena, .{
            .key = arena.print("set:ext:{s}", .{problem.extension}) catch continue,
            .section = "Extensions",
            .title = problem.extension,
            .subtitle = "Failed to load",
            .icon = .{ .tile = .{ .name = "dialog-warning-symbolic", .color = .red } },
            .keywords = "extension error update uninstall",
            .action = .{ .setting = .{ .ext_prefs = problem.extension } },
        }) catch return;
    }
}

/// "1 setting", "3 commands".
fn countText(
    arena: std.mem.Allocator,
    count: usize,
    singular: []const u8,
    plural: []const u8,
) [:0]const u8 {
    const noun = if (count == 1) singular else plural;
    return arena.printSentinel("{d} {s}", .{ count, noun }, 0) catch "";
}

/// Opens the preferences of extension `id`.
pub fn open(ui: *Ui, id: []const u8) void {
    // Remembered before `prefs_ext` changes, or going back from nested prefs
    // would return to the new extension instead of the old one.
    ui.rememberView();
    ui.prefs_ext.set(id);
    ui.reselect.clear();
    ui.setView(.prefs);
}

/// The extension whose preferences the view lists.
fn extensionId(ui: *Ui) []const u8 {
    return ui.prefs_ext.slice();
}

pub fn title(ui: *Ui) [*:0]const u8 {
    const registry = ui.ext_registry orelse return "Extension";
    for (registry.extensions) |extension| {
        if (std.mem.eql(u8, extension.id, extensionId(ui))) return extension.title.ptr;
    }
    for (registry.problems) |problem| {
        if (std.mem.eql(u8, problem.extension, extensionId(ui))) return problem.extension.ptr;
    }
    return "Extension";
}

/// The open extension's preferences.
pub fn candidates(ui: *Ui, arena: std.mem.Allocator) []Item {
    const registry = ui.ext_registry orelse return &.{};
    var out: std.ArrayList(Item) = .empty;
    // An extension's preferences share one file: read and parsed once for
    // all of them, not once per row.
    var stored_file: []const u8 = "";
    var stored: Stored = .absent;
    for (registry.preferences, 0..) |preference, i| {
        if (!std.mem.eql(u8, preference.extension, extensionId(ui))) continue;
        if (!std.mem.eql(u8, preference.file, stored_file)) {
            stored = readStored(arena, preference.file);
            stored_file = preference.file;
        }
        out.append(arena, .{
            .key = arena.print("pref:{s}", .{preference.name}) catch continue,
            .section = "Preferences",
            .title = preference.title,
            .subtitle = preference.description,
            .accessory = display(arena, &preference, currentIn(stored, &preference)),
            .icon = iconOf(preference.kind),
            .action = .{ .setting = .{ .pref = .from(i) } },
        }) catch break;
    }
    manageRows(ui, arena, &out);
    return out.items;
}

/// The extension's folder, git pull when it is a checkout, removal.
fn manageRows(ui: *Ui, arena: std.mem.Allocator, out: *std.ArrayList(Item)) void {
    const raw_id = extensionId(ui);
    if (!Host.validId(raw_id) or Host.reservedId(raw_id)) return;
    const id = arena.dupeSentinel(u8, raw_id, 0) catch return;
    const folder = arena.printSentinel(
        "{s}/extensions/{s}",
        .{ ui.config_dir, id },
        0,
    ) catch return;
    const git = arena.printSentinel("{s}/.git", .{folder}, 0) catch return;
    out.append(arena, .{
        .key = "manage:open",
        .section = "Manage",
        .title = "Open Folder",
        .subtitle = folder,
        .icon = .{ .tile = .{ .name = "folder-open-symbolic", .color = .blue } },
        .action = .{ .setting = .{ .ext_open = folder } },
    }) catch return;
    if (os.info(git) != null) {
        out.append(arena, .{
            .key = "manage:update",
            .section = "Manage",
            .title = "Update",
            .subtitle = "git pull",
            .icon = .{ .tile = .{ .name = "view-refresh-symbolic", .color = .green } },
            .confirm = true,
            .action = .{ .setting = .{ .ext_update = id } },
        }) catch return;
    }
    out.append(arena, .{
        .key = "manage:uninstall",
        .section = "Manage",
        .title = "Uninstall",
        .subtitle = "Removes its folder and its data",
        .icon = .{ .tile = .{ .name = "user-trash-symbolic", .color = .red } },
        .confirm = true,
        .action = .{ .setting = .{ .ext_uninstall = id } },
    }) catch return;
}

/// The tile a preference or field of `kind` shows.
pub fn iconOf(kind: Host.PreferenceKind) item_mod.Icon {
    return switch (kind) {
        .toggle => .{ .tile = .{ .name = "emblem-ok-symbolic", .color = .green } },
        .choice => .{ .tile = .{ .name = "view-list-symbolic", .color = .blue } },
        .text => .{ .tile = .{ .name = "document-edit-symbolic", .color = .orange } },
        .password => .{ .tile = .{ .name = "dialog-password-symbolic", .color = .red } },
    };
}

/// A text preference shows this much of its value on its row.
const text_value_bytes_max = 40;

/// How a value shows on the right of its row.
pub fn display(
    arena: std.mem.Allocator,
    preference: *const Host.Preference,
    value: []const u8,
) [:0]const u8 {
    return switch (preference.kind) {
        .toggle => if (Host.toggleIsOn(value)) "On" else "Off",
        .choice => for (preference.choices) |choice| {
            if (std.mem.eql(u8, choice.value, value)) break choice.label;
        } else arena.dupeSentinel(u8, value, 0) catch "",
        .text => if (value.len == 0) "Not set" else blk: {
            // Not cut short at a byte that is not UTF-8 (MYP-533).
            var shown_bytes: [text_value_bytes_max]u8 = undefined;
            const shown = core.utf8.sanitizeCut(&shown_bytes, value);
            break :blk arena.dupeSentinel(u8, shown, 0) catch "";
        },
        .password => if (value.len == 0) "Not set" else "••••••••",
    };
}

/// An extension's preferences.json: absent is empty; anything else that
/// does not read as one JSON object is `unreadable`, never treated as empty
/// (saving over it would lose every other value).
const Stored = union(enum) { absent, unreadable, values: std.json.ObjectMap };

/// Lumen never writes a preferences file this large, so a larger one is
/// refused instead of parsed.
const preferences_bytes_max = 1 << 20;

/// The preferences file at `file`, parsed into `arena`. Read from a
/// descriptor checked to be a regular file (a FIFO would block the window)
/// and no further than `preferences_bytes_max`: the size is known before
/// the whole file is in memory.
fn readStored(arena: std.mem.Allocator, file: [:0]const u8) Stored {
    const fd = os.openRegular(file) catch |err| return switch (err) {
        error.NotFound => .absent,
        else => .unreadable,
    };
    defer os.close(fd);
    var contents: std.ArrayList(u8) = .empty;
    // One byte past the limit tells a file over it.
    os.readUpTo(arena, fd, &contents, preferences_bytes_max + 1) catch return .unreadable;
    if (contents.items.len > preferences_bytes_max) return .unreadable;
    const text = contents.items;
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) return .absent;
    const parsed = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        text,
        .{ .allocate = .alloc_always },
    ) catch return .unreadable;
    return if (parsed == .object) .{ .values = parsed.object } else .unreadable;
}

/// The saved value as text ("true"/"false" for toggles), else the default.
pub fn current(arena: std.mem.Allocator, preference: *const Host.Preference) []const u8 {
    return currentIn(readStored(arena, preference.file), preference);
}

/// `current` from the file read already.
fn currentIn(stored_file: Stored, preference: *const Host.Preference) []const u8 {
    const stored = switch (stored_file) {
        .values => |values| values,
        .absent, .unreadable => return preference.default,
    };
    const stored_value = stored.get(preference.name) orelse return preference.default;
    return switch (stored_value) {
        .bool => |flag| Host.toggleText(flag),
        .string => |text| text,
        else => preference.default,
    };
}

/// Enter on a preference: flips a toggle, lists a choice's values, or
/// opens the input view for text.
pub fn edit(ui: *Ui, pref_index: Host.PreferenceIndex) void {
    const registry = ui.ext_registry orelse return;
    const preference = registry.preference(pref_index) orelse return;
    var arena: std.heap.ArenaAllocator = .init(ui.gpa);
    defer arena.deinit();
    editValue(ui, .{ .pref = pref_index }, preference, current(arena.allocator(), preference));
}

/// Enter on a preference or a form field whose value is `value`: flips a
/// toggle, lists a choice's values, or opens the input view for text.
pub fn editValue(
    ui: *Ui,
    target: Ui.Edited,
    preference: *const Host.Preference,
    value: []const u8,
) void {
    switch (preference.kind) {
        .toggle => {
            const enabled = !Host.toggleIsOn(value);
            switch (target) {
                // The value was not saved; the row's hint already says why.
                .pref => if (!save(ui, preference, .{ .bool = enabled })) return,
                .field => |field_index| {
                    form_view.setValue(ui, field_index, Host.toggleText(enabled));
                },
            }
            // Row keys are "pref:<name>" and "field:<name>".
            ui.setReselect("{t}:{s}", .{ target, preference.name });
            ui.rebuild();
        },
        .choice => {
            choose_view.setChoosing(ui, switch (target) {
                .pref => |pref_index| .{ .pref = pref_index },
                .field => |field_index| .{ .field = field_index },
            });
            ui.setReselect("pick:{s}", .{value});
            ui.navigate(.choose);
        },
        .text, .password => {
            ui.input = target;
            ui.rememberView();
            // An empty value is a 1-byte allocation too (its NUL): the
            // copy is freed whatever its length (MYP-692).
            const value_z: ?[:0]const u8 = core.utf8.sanitizeAlloc(ui.gpa, value) catch null;
            defer if (value_z) |owned| ui.gpa.free(owned);
            ui.setViewWithQuery(.input, value_z orelse "");
            gtk.editable(ui.search_bar.entry).setPosition(-1);
        },
    }
}

/// The values of a choice preference, for the choose view.
pub fn choiceCandidates(
    ui: *Ui,
    arena: std.mem.Allocator,
    out: *std.ArrayList(Item),
    pref_index: Host.PreferenceIndex,
) void {
    const registry = ui.ext_registry orelse return;
    const preference = registry.preference(pref_index) orelse return;
    const value = current(arena, preference);
    for (preference.choices) |choice| out.append(
        arena,
        choose_view.pickRow(arena, choice, value) catch return,
    ) catch return;
}

/// A value picked in the choose view.
pub fn pick(ui: *Ui, pref_index: Host.PreferenceIndex, value: []const u8) void {
    const registry = ui.ext_registry orelse return;
    const preference = registry.preference(pref_index) orelse return;
    if (!save(ui, preference, .{ .string = value })) return;
    ui.goBack();
}

pub fn inputTitle(ui: *Ui) [*:0]const u8 {
    const preference = inputPref(ui) orelse return "Value";
    return preference.title.ptr;
}

/// What the input view edits: a preference, or a field of the open form.
pub fn inputPref(ui: *Ui) ?*const Host.Preference {
    switch (ui.input) {
        .pref => |pref_index| {
            const registry = ui.ext_registry orelse return null;
            return registry.preference(pref_index);
        },
        .field => |field_index| return form_view.field(ui, field_index),
    }
}

pub fn isPassword(ui: *Ui) bool {
    const preference = inputPref(ui) orelse return false;
    return preference.kind == .password;
}

/// The input view's one row: Enter saves what is typed.
pub fn inputCandidates(ui: *Ui, arena: std.mem.Allocator) []Item {
    const preference = inputPref(ui) orelse return &.{};
    const row = arena.alloc(Item, 1) catch return &.{};
    // A form's field is only set until the form is submitted; a
    // preference is saved at once.
    const verb: [:0]const u8 = if (ui.input == .field) "Set" else "Save";
    row[0] = .{
        .key = "input:save",
        .title = arena.printSentinel("{s} {s}", .{ verb, preference.title }, 0) catch verb,
        .subtitle = if (preference.description.len > 0)
            preference.description
        else
            "Type the value above",
        .icon = iconOf(preference.kind),
        .action = .{ .setting = .save_input },
    };
    return row;
}

pub fn saveInput(ui: *Ui) void {
    const preference = inputPref(ui) orelse return;
    switch (ui.input) {
        .pref => if (!save(ui, preference, .{ .string = ui.query() })) return,
        .field => |field_index| form_view.setValue(ui, field_index, ui.query()),
    }
    ui.goBack();
}

/// Writes one value into the extension's preferences.json (atomically,
/// owner-only), then reloads the extensions so Lua sees it. False when it
/// was not saved; the selected row says why.
fn save(ui: *Ui, preference: *const Host.Preference, value: std.json.Value) bool {
    var arena_instance: std.heap.ArenaAllocator = .init(ui.gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    var values: std.json.ObjectMap = switch (readStored(arena, preference.file)) {
        .absent => .empty,
        .values => |stored| stored,
        .unreadable => {
            log.warn("{s}: not a JSON object Lumen can read; not overwritten", .{preference.file});
            ui.showFailure("Could not read the preferences file");
            return false;
        },
    };
    values.put(arena, preference.name, value) catch {
        ui.showFailure("Could not save the setting");
        return false;
    };
    const json = encode(arena, values) catch |err| {
        switch (err) {
            error.TooLarge => {
                log.warn("{s}: would pass {d} bytes; not overwritten", .{
                    preference.file,
                    preferences_bytes_max,
                });
                ui.showFailure("Not saved: preferences.json would pass 1 MB");
            },
            error.OutOfMemory => ui.showFailure("Could not save the setting"),
        }
        return false;
    };
    if (std.mem.findScalarLast(u8, preference.file, '/')) |slash| {
        os.mkdirP(preference.file[0..slash]) catch |err| {
            log.warn("{s}: {t}", .{ preference.file[0..slash], err });
            ui.showFailure("Could not save the setting");
            return false;
        };
    }
    os.writeFileAtomic(preference.file, json) catch |err| {
        log.warn("{s}: {t}", .{ preference.file, err });
        ui.showFailure("Could not save the setting");
        return false;
    };
    if (ui.ext_host) |host| host.reload();
    return true;
}

/// `values` as the text of preferences.json; `TooLarge` past what
/// `readStored` reads, so a save never writes a file it would refuse.
fn encode(arena: std.mem.Allocator, values: std.json.ObjectMap) error{ OutOfMemory, TooLarge }![]const u8 {
    const json = try std.json.Stringify.valueAlloc(
        arena,
        std.json.Value{ .object = values },
        .{ .whitespace = .indent_2 },
    );
    if (json.len > preferences_bytes_max) return error.TooLarge;
    return json;
}

test "encode refuses preferences past what readStored reads" {
    var arena_instance: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    var values: std.json.ObjectMap = .empty;
    try values.put(arena, "flag", .{ .bool = true });
    const small = try encode(arena, values);
    try std.testing.expect(std.mem.find(u8, small, "\"flag\": true") != null);
    // Its own bytes under the limit, the indented object a few over it.
    const filler = try arena.alloc(u8, preferences_bytes_max - 8);
    @memset(filler, 'x');
    try values.put(arena, "big", .{ .string = filler });
    try std.testing.expectError(error.TooLarge, encode(arena, values));
}
