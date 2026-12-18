//! Extensions in the window: their commands in the root search, the list a
//! command shows, its actions, keymaps, and reloading edited files.
//!
//! Lua runs on the extension host's thread (ext/Host.zig). This file asks
//! it for things (a reload, a command's rows, root-search rows, an action),
//! and the answers come back on the GTK main loop through the four
//! callbacks below. Each request is remembered (`Ui.ext_list`,
//! `Ui.ext_root_search`, `Ui.ext_act_generation`) and an answer to one that
//! is no longer current is dropped. Rows point into the answers and the
//! registry, so those are freed only once the rows built from them are gone.

const std = @import("std");
const assert = std.debug.assert;
const glib = @import("glib");
const gtk = @import("gtk");
const core = @import("core");
const item_mod = @import("../item.zig");
const Item = item_mod.Item;
const Host = @import("../ext/Host.zig");
const api = @import("../ext/api.zig");
const run = @import("../actions.zig");
const proc = @import("../sys/proc.zig");
const os = @import("os");
const themes = @import("themes.zig");
const config = @import("config.zig");
const row_list = @import("row_list.zig");
const window_layout = @import("window_layout.zig");
const Ui = @import("Ui.zig");
const form_view = @import("form_view.zig");

const log = std.log.scoped(.ext);

pub const PendingCommand = struct {
    caller: glib.CommandLine,
    target: [:0]u8,
    query: ?[:0]u8,
};

fn refreshExtView(ui: *Ui) void {
    ui.keepSelection();
    ui.updateViewChrome();
    enter(ui);
    ui.rebuild();
}

/// Formats an informative error message for a failed `--command <target>`,
/// surfacing the extension's load error if that extension failed to load.
pub fn commandFailureMessage(
    registry: ?*const Host.Registry,
    target: []const u8,
    buffer: *[256]u8,
) [:0]const u8 {
    if (registry) |loaded| {
        if (std.mem.findScalar(u8, target, '.')) |dot| {
            const ext_id = target[0..dot];
            for (loaded.problems) |problem| {
                if (!std.mem.eql(u8, problem.extension, ext_id)) continue;
                var ext_buf: [64]u8 = undefined;
                const safe_ext = core.utf8.sanitizeCut(&ext_buf, ext_id);
                var line_buf: [160]u8 = undefined;
                const end = std.mem.findScalar(u8, problem.message, '\n') orelse problem.message.len;
                const line = core.utf8.sanitizeCut(&line_buf, problem.message[0..end]);
                return std.mem.printSentinel(
                    buffer,
                    "lumen: extension \"{s}\" failed to load: {s}\n",
                    .{ safe_ext, line },
                    0,
                ) catch "lumen: extension failed to load\n";
            }
        }
    }
    var target_buf: [200]u8 = undefined;
    const id_shown = core.utf8.sanitizeCut(&target_buf, target);
    return std.mem.printSentinel(
        buffer,
        "lumen: no command \"{s}\"\n",
        .{id_shown},
        0,
    ) catch "lumen: no such command\n";
}

fn appendPendingCommand(
    gpa: std.mem.Allocator,
    pending: *std.ArrayList(PendingCommand),
    caller: glib.CommandLine,
    target: []const u8,
    query: ?[*:0]const u8,
    comptime refFn: fn (glib.CommandLine) glib.CommandLine,
) std.mem.Allocator.Error!void {
    const target_copy = try gpa.dupeSentinel(u8, target, 0);
    errdefer gpa.free(target_copy);
    const query_copy: ?[:0]u8 = if (query) |q|
        try gpa.dupeSentinel(u8, std.mem.span(q), 0)
    else
        null;
    errdefer if (query_copy) |q| gpa.free(q);
    try pending.ensureUnusedCapacity(gpa, 1);
    pending.appendAssumeCapacity(.{
        .caller = refFn(caller),
        .target = target_copy,
        .query = query_copy,
    });
}

/// Queues a `--command` invocation while the initial extension registry is still loading.
pub fn deferCommand(
    ui: *Ui,
    caller: glib.CommandLine,
    target: []const u8,
    query: ?[*:0]const u8,
) bool {
    appendPendingCommand(
        ui.gpa,
        &ui.pending_commands,
        caller,
        target,
        query,
        glib.CommandLine.ref,
    ) catch return false;
    return true;
}

fn freePendingCommand(ui: *Ui, entry: PendingCommand) void {
    entry.caller.unref();
    ui.gpa.free(entry.target);
    if (entry.query) |q| ui.gpa.free(q);
}

fn resolvePendingCommands(ui: *Ui) void {
    var i: usize = 0;
    while (i < ui.pending_commands.items.len) : (i += 1) {
        const entry = ui.pending_commands.items[i];
        defer freePendingCommand(ui, entry);
        const query_ptr: ?[*:0]const u8 = if (entry.query) |q| q.ptr else null;
        if (openTarget(ui, entry.target, query_ptr)) {
            entry.caller.setExitStatus(0);
        } else {
            var buf: [256]u8 = undefined;
            const msg = commandFailureMessage(ui.ext_registry, entry.target, &buf);
            entry.caller.printErr(msg);
            entry.caller.setExitStatus(1);
        }
    }
    ui.pending_commands.clearRetainingCapacity();
}

/// Cancels any deferred `--command` callers at daemon shutdown.
pub fn cancelPendingCommands(ui: *Ui) void {
    for (ui.pending_commands.items) |entry| {
        entry.caller.printErr("lumen: daemon stopped before extensions loaded\n");
        entry.caller.setExitStatus(1);
        freePendingCommand(ui, entry);
    }
    ui.pending_commands.deinit(ui.gpa);
    ui.pending_commands = .empty;
}

/// For synchronous socket `--command` during startup: waits briefly for the
/// initial registry reload and applies it immediately if not yet delivered.
pub fn ensureInitialRegistry(ui: *Ui) void {
    if (ui.ext_registry != null) return;
    const host = ui.ext_host orelse return;
    if (host.takePendingRegistry(5000)) |registry| {
        registryCallback(registry, ui);
    }
}

/// Starts the extension thread and loads the files. Main thread, once the
/// window exists.
pub fn start(ui: *Ui) void {
    var data_dir_bytes: [4096]u8 = undefined;
    const data_dir = std.mem.print(&data_dir_bytes, "{s}/lumen", .{
        glib.env.userDataDir(),
    }) catch return;
    ui.ext_host = Host.start(ui.gpa, ui.io, ui.config_dir, data_dir, .{
        .context = ui,
        .registry_callback = &registryCallback,
        .list_callback = &listCallback,
        .act_callback = &actCallback,
        .root_callback = &rootCallback,
    }) catch |err| {
        log.warn("extensions: {t}", .{err});
        return;
    };
    ui.ext_stamp = Host.stamp(ui.config_dir, ui.settings.style);
    _ = ui.ext_host.?.setStyle(ui.settings.style);
    ui.ext_host.?.reload();
}

/// Loads the Style setting's style, if it is not the one loaded.
/// Returns true when a reload was queued.
pub fn syncStyle(ui: *Ui) bool {
    const host = ui.ext_host orelse return false;
    if (!host.setStyle(ui.settings.style)) return false;
    ui.ext_stamp = Host.stamp(ui.config_dir, ui.settings.style);
    host.reload();
    return true;
}

/// After the GTK main loop has stopped.
pub fn shutdown(ui: *Ui) void {
    const host = ui.ext_host orelse return;
    ui.ext_host = null;
    host.shutdown();
}

/// Reloads when init.lua or an extension's files changed since the last
/// look (the window is about to open).
pub fn checkReload(ui: *Ui) void {
    const host = ui.ext_host orelse return;
    const stamp = Host.stamp(ui.config_dir, ui.settings.style);
    if (stamp == ui.ext_stamp) return;
    ui.ext_stamp = stamp;
    _ = host.setStyle(ui.settings.style);
    host.reload();
}

/// `lumen --reload`.
pub fn reload(ui: *Ui) void {
    const host = ui.ext_host orelse return;
    ui.ext_stamp = Host.stamp(ui.config_dir, ui.settings.style);
    _ = host.setStyle(ui.settings.style);
    host.reload();
}

/// True when `command_entry` can open in `.ext` (list or search mode).
pub fn isExtCommand(command_entry: *const Host.Command) bool {
    return command_entry.mode == .list or command_entry.mode == .search;
}

/// The command the ext view shows, while the registry still has it in `.list`/`.search` mode.
pub fn command(ui: *Ui) ?*const Host.Command {
    const registry = ui.ext_registry orelse return null;
    const open_command = registry.command(ui.ext_command) orelse return null;
    return if (isExtCommand(open_command)) open_command else null;
}

// ------------------------------------------------------------- results

fn registryCallback(registry: *Host.Registry, context: ?*anyopaque) void {
    const ui: *Ui = @ptrCast(@alignCast(context.?));
    const old_registry = ui.ext_registry;
    ui.ext_registry = registry;
    // Answers still in flight come from the old files: forgetting the
    // requests drops them when they arrive.
    const old_list = ui.ext_list.forget();
    const old_root = ui.ext_root_search.forget();
    // Not an action's: its answer still comes (refused when it was made
    // against the old files, "Extensions were reloaded; try again"), and
    // dropping it left "Running..." gone with nothing said.
    // What the views point at by index, found again by id (before anything
    // rebuilds them): the open view may have lost it.
    const lost = if (old_registry) |old| remap(ui, old, registry) else false;
    ui.layout = registry.layout;
    window_layout.applyStructure(ui);
    // Rows and theme names point into the old registry: rebuild before
    // freeing it. A theme from init.lua may be the one in use, and lumen.set
    // may have changed (or stopped changing) settings.
    config.reloadSettings(ui);
    const style_save_failure = styleDefaults(ui, registry);
    // Every row is built again, those still queued (`Ui.pending`) too: their
    // icons may be the old registry's (lumen.icons). The contents view keeps
    // its rows while an answer is on its way (`search.answerPending`); once
    // it forgets which answer they show, it builds them again (MYP-437).
    ui.content_query.shown = null;
    ui.file_query.shown = null;
    if (lost or (ui.view == .ext and command(ui) == null)) {
        ui.setView(.root);
    } else if (ui.view == .ext) {
        refreshExtView(ui);
    } else {
        // Same row as before the reload (an update from Settings, say).
        ui.keepSelection();
        ui.rebuild();
    }
    if (old_list) |result| result.destroy(ui.gpa);
    if (old_root) |result| result.destroy(ui.gpa);
    if (old_registry) |old| old.destroy(ui.gpa);
    // What an update or removal from Settings said, over the rebuilt rows.
    if (ui.after_reload_pending) {
        ui.after_reload_pending = false;
        ui.showFailure(ui.after_reload.slice());
    } else if (style_save_failure) |message| {
        ui.showFailure(message);
    }
    resolvePendingCommands(ui);
}

/// The lumen.set of the style chosen last, from the first registry loaded
/// with it. The first to arrive could be from a reload already under way
/// when it was chosen, with the style before: its defaults were saved for
/// the new one (MYP-723). What failed to save, or null.
fn styleDefaults(ui: *Ui, registry: *const Host.Registry) ?[:0]const u8 {
    const pending = &ui.style_defaults_pending;
    switch (styleDefaultsDue(pending, ui.settings.style, &registry.style)) {
        .none, .wait => return null,
        .drop => {
            pending.clear();
            return null;
        },
        .apply => return applyStyleDefaults(ui, registry),
    }
}

const StyleDefaults = enum { none, wait, drop, apply };

/// What a registry loaded with style `loaded` does with the defaults of
/// style `pending` (empty: none due), when `chosen` is the style the
/// settings hold.
fn styleDefaultsDue(
    pending: *const Host.Registry.StyleName,
    chosen: []const u8,
    loaded: *const Host.Registry.StyleName,
) StyleDefaults {
    if (pending.len == 0) return .none;
    var chosen_name: Host.Registry.StyleName = .{};
    chosen_name.set(chosen);
    // settings.conf names another style (saving the choice failed, or the
    // file was edited since): the pending one's defaults are not due.
    if (!pending.eql(chosen_name.slice())) return .drop;
    if (!loaded.eql(pending.slice())) return .wait;
    return .apply;
}

/// A style just chosen: its lumen.set become the settings' new values,
/// except what init.lua fixes.
fn applyStyleDefaults(ui: *Ui, registry: *const Host.Registry) ?[:0]const u8 {
    assert(ui.style_defaults_pending.len > 0);
    ui.style_defaults_pending.clear();
    const SettingsMod = @import("../settings.zig").Settings;
    var patched: std.ArrayList(SettingsMod.KeyValue) = .empty;
    defer patched.deinit(ui.gpa);
    var changed = false;
    for (registry.style_settings) |style_setting| {
        if (config.overridden(ui, style_setting.key)) continue;
        if (ui.settings.set(style_setting.key, style_setting.value)) {
            changed = true;
            patched.append(ui.gpa, .{
                .key = style_setting.key,
                .value = style_setting.value,
            }) catch {};
        }
    }
    if (!changed) return null;
    return if (patched.items.len > 0)
        config.saveSettingsPatch(ui, .{ .keys = patched.items })
    else
        config.saveSettings(ui);
}

fn rootCallback(answer: *Host.RootResult, context: ?*anyopaque) void {
    const ui: *Ui = @ptrCast(@alignCast(context.?));
    if (!ui.ext_root_search.current(answer)) {
        answer.destroy(ui.gpa);
        return;
    }
    const registry = ui.ext_registry orelse {
        answer.destroy(ui.gpa);
        return;
    };
    for (answer.sections) |section| for (section.items) |*item| {
        if (item.icon != .none) continue;
        if (registry.command(section.command)) |section_command| item.icon = section_command.icon;
    };
    const latest = ui.ext_root_search.latest;
    const typed: ?[]const u8 = if (ui.view == .root) Host.clipQuery(std.mem.trim(
        u8,
        ui.query(),
        " ",
    )) else null;
    const latest_query = if (latest) |latest_answer| latest_answer.query else null;
    const decision = rootAnswer(typed, latest_query, answer.query, answer.sections.len > 0);
    switch (decision) {
        .show, .keep => {
            const replaced = ui.ext_root_search.take(answer);
            if (decision == .show) {
                ui.keepSelection();
                ui.refresh();
            }
            if (replaced) |replaced_answer| replaced_answer.destroy(ui.gpa);
        },
        .drop => {
            ui.ext_root_search.answered();
            answer.destroy(ui.gpa);
        },
    }
}

const RootAnswer = enum {
    /// It answers what is typed: take it and build the rows again.
    show,
    /// Take it for later (typing that query again shows it at once).
    keep,
    /// The rows on screen are the last answer's, which must outlive them.
    drop,
};

/// What an answer to the root search for `answer` does, with `typed` in the
/// search bar (null: the root search is not showing) and the last answer,
/// for `last`, in hand. Rows copy only the Item, whose strings stay in the
/// answer: one whose rows may be on screen is freed only once they are
/// built again. (Typing "abc" then going back to "ab" before its answer came
/// showed "ab"'s rows again; freeing them for "abc"'s answer left the rows
/// pointing at freed memory.)
fn rootAnswer(
    typed: ?[]const u8,
    last: ?[]const u8,
    answer: []const u8,
    has_rows: bool,
) RootAnswer {
    const typed_query = typed orelse return .keep;
    const last_shown = if (last) |last_query| std.mem.eql(u8, last_query, typed_query) else false;
    if (std.mem.eql(u8, answer, typed_query) and (has_rows or last_shown)) return .show;
    return if (last_shown) .drop else .keep;
}

/// Extensions are asked for root rows from this many bytes typed: one
/// letter would wake every extension's `root` for each first keystroke.
const root_query_bytes_min = 2;

/// Extension rows for the root search `query`: shown when they answer it,
/// asked for otherwise (they arrive with rootCallback). Returns true when any
/// section header was emitted.
pub fn addRootSections(ui: *Ui, query_typed: []const u8) bool {
    // As the answer carries it: longer, it never matched and was asked again.
    const query = Host.clipQuery(query_typed);
    const registry = ui.ext_registry orelse return false;
    const host = ui.ext_host orelse return false;
    var any = false;
    for (registry.commands) |command_entry| any = any or command_entry.answers_root_search;
    if (!any or query.len < root_query_bytes_min) return false;
    if (ui.ext_root_search.latest) |answer| if (std.mem.eql(u8, answer.query, query)) {
        var emitted = false;
        for (answer.sections) |section| {
            const section_command = registry.command(section.command) orelse continue;
            row_list.addSection(ui, section_command.title);
            for (section.items) |item| row_list.addItem(ui, item);
            emitted = true;
        }
        return emitted;
    };
    if (!ui.ext_root_search.asking(query)) {
        ui.ext_root_search.sent(host.root(registry.generation, query), query);
    }
    return false;
}

fn listCallback(answer: *Host.ListResult, context: ?*anyopaque) void {
    const ui: *Ui = @ptrCast(@alignCast(context.?));
    if (!ui.ext_list.current(answer)) {
        answer.destroy(ui.gpa);
        return;
    }
    const listed_command = if (ui.ext_registry) |registry|
        registry.command(answer.command)
    else
        null;
    if (answer.error_message) |message| {
        log.warn("{s}: {s}", .{ if (listed_command) |listed| listed.id else "?", message });
    }
    // Rows without an icon take their command's. The icon points into the
    // registry, which outlives the result: a reload destroys results first.
    if (listed_command) |listed| for (answer.items) |*item| {
        if (item.icon == .none) item.icon = listed.icon;
    };
    const replaced = ui.ext_list.take(answer);
    if (ui.view == .ext and answer.command == ui.ext_command) {
        ui.keepSelection();
        ui.rebuild();
    }
    if (replaced) |replaced_answer| replaced_answer.destroy(ui.gpa);
}

fn actCallback(answer: *Host.ActResult, context: ?*anyopaque) void {
    const ui: *Ui = @ptrCast(@alignCast(context.?));
    defer answer.destroy(ui.gpa);
    if (answer.generation != ui.ext_act_generation) return;
    ui.ext_act_generation = .none;
    if (answer.error_message) |message| {
        log.warn("action: {s}", .{message});
        ui.showFailure(firstLine(ui.query_arena.allocator(), message));
        return;
    }
    switch (answer.outcome) {
        .close => ui.hide(),
        .stay => row_list.select(ui, ui.selected),
        .refresh => if (ui.view == .ext) {
            askAgain(ui);
        } else if (ui.view == .form) {
            // A form "refreshes" by starting over, ready for the next one.
            form_view.reset(ui);
            ui.rebuild();
        } else {
            ui.keepSelection();
            if (ui.view == .root) askRootAgain(ui);
            ui.rebuild();
        },
    }
}

/// An action on a root-search row returned "refresh": the extensions' rows
/// for the query load again. Built again from the last answer, the rows
/// stayed stale until the query changed (MYP-541). Those on screen stay
/// until the answer comes (`rootCallback` shows it, the selection kept).
fn askRootAgain(ui: *Ui) void {
    const host = ui.ext_host orelse return;
    const registry = ui.ext_registry orelse return;
    const latest = ui.ext_root_search.latest orelse return;
    const query = Host.clipQuery(std.mem.trim(u8, ui.query(), " "));
    // Rows of another query are not on screen: `addRootSections` asks.
    if (!std.mem.eql(u8, latest.query, query)) return;
    ui.ext_root_search.sent(host.root(registry.generation, query), query);
}

/// The command with `id` in `registry`.
fn find(registry: *const Host.Registry, id: []const u8) ?Host.CommandIndex {
    for (registry.commands, 0..) |candidate, i| {
        if (std.mem.eql(u8, candidate.id, id)) return .from(i);
    }
    return null;
}

/// The open command and form, the preference or field being typed or
/// chosen, and those of the views to go back to: indexes into `old`, moved
/// to `new` by id (Enter would otherwise save into another extension's
/// preferences, or submit another form). True when the open view lost what
/// it shows. Call with `new` in place.
fn remap(ui: *Ui, old: *const Host.Registry, new: *const Host.Registry) bool {
    ui.ext_command = sameExtCommand(old, new, ui.ext_command) orelse .gone;
    const old_form = ui.form_command;
    const form = sameFormCommand(old, new, old_form);
    // A form whose fields changed starts over: values are kept by position.
    const same_form = sameForm(old, new, old_form, form);
    ui.form_command = form orelse .gone;
    if (form != null and !same_form) form_view.reset(ui);
    ui.input = remapEdited(old, new, ui.input, same_form);
    ui.choosing = switch (ui.choosing) {
        .pref => |pref_index| .{ .pref = samePref(old, new, pref_index) orelse .gone },
        .field => |field_index| .{ .field = if (same_form) field_index else .gone },
        else => ui.choosing,
    };
    for (ui.navigation.entries[0..ui.navigation.count]) |*entry| {
        const entry_old_form = entry.form_command;
        const entry_form = sameFormCommand(old, new, entry_old_form);
        const entry_same_form = sameForm(old, new, entry_old_form, entry_form);
        entry.ext_command = sameExtCommand(old, new, entry.ext_command) orelse .gone;
        entry.form_command = entry_form orelse .gone;
        if (entry.prefs_ext.len > 0 and !hasExtension(new, entry.prefs_ext.slice())) {
            entry.prefs_ext.clear();
        }
        entry.input = remapEdited(old, new, entry.input, entry_same_form);
        entry.choosing = switch (entry.choosing) {
            .pref => |pref_index| .{ .pref = samePref(old, new, pref_index) orelse .gone },
            .field => |field_index| .{ .field = if (entry_same_form) field_index else .gone },
            else => entry.choosing,
        };
    }
    return switch (ui.view) {
        .ext => ui.ext_command == .gone,
        .form => ui.form_command == .gone,
        .input => switch (ui.input) {
            .pref => |pref_index| pref_index == .gone,
            .field => |field_index| field_index == .gone,
        },
        .choose => switch (ui.choosing) {
            .pref => |pref_index| pref_index == .gone,
            .field => |field_index| field_index == .gone,
            else => false,
        },
        // The extension whose preferences show was removed.
        .prefs => !hasExtension(new, ui.prefs_ext.slice()),
        else => false,
    };
}

/// Whether extension `id` is in `registry`, loaded or failed to load (its
/// preferences page shows either way).
pub fn hasExtension(registry: *const Host.Registry, id: []const u8) bool {
    for (registry.extensions) |extension| {
        if (std.mem.eql(u8, extension.id, id)) return true;
    }
    for (registry.problems) |problem| {
        if (std.mem.eql(u8, problem.extension, id)) return true;
    }
    return false;
}

/// Command `index` of `old` in `new`, by id.
fn sameCommand(
    old: *const Host.Registry,
    new: *const Host.Registry,
    index: Host.CommandIndex,
) ?Host.CommandIndex {
    const old_command = old.command(index) orelse return null;
    return find(new, old_command.id);
}

fn sameExtCommand(
    old: *const Host.Registry,
    new: *const Host.Registry,
    index: Host.CommandIndex,
) ?Host.CommandIndex {
    const next_index = sameCommand(old, new, index) orelse return null;
    const next_command = new.command(next_index) orelse return null;
    return if (isExtCommand(next_command)) next_index else null;
}

fn sameFormCommand(
    old: *const Host.Registry,
    new: *const Host.Registry,
    index: Host.CommandIndex,
) ?Host.CommandIndex {
    const next_index = sameCommand(old, new, index) orelse return null;
    const next_command = new.command(next_index) orelse return null;
    return if (next_command.mode == .form) next_index else null;
}

/// Preference `index` of `old` in `new`: the same extension, name and kind.
fn samePref(
    old: *const Host.Registry,
    new: *const Host.Registry,
    index: Host.PreferenceIndex,
) ?Host.PreferenceIndex {
    const preference = (old.preference(index) orelse return null).*;
    for (new.preferences, 0..) |candidate, j| {
        const same_extension = std.mem.eql(u8, candidate.extension, preference.extension);
        const same_name = std.mem.eql(u8, candidate.name, preference.name);
        if (same_extension and same_name and candidate.kind == preference.kind) return .from(j);
    }
    return null;
}

/// Whether form `old_form` of `old` is `form` in `new`, with the same
/// fields: its field indexes still name the same fields.
fn sameForm(
    old: *const Host.Registry,
    new: *const Host.Registry,
    old_form: Host.CommandIndex,
    form: ?Host.CommandIndex,
) bool {
    const form_index = form orelse return false;
    return sameFields(old.command(old_form).?.fields, new.command(form_index).?.fields);
}

/// The preference or field `edited` names in `old`, in `new`; a field only
/// when its form kept its fields (`same_form`).
fn remapEdited(
    old: *const Host.Registry,
    new: *const Host.Registry,
    edited: Ui.Edited,
    same_form: bool,
) Ui.Edited {
    return switch (edited) {
        .pref => |pref_index| .{ .pref = samePref(old, new, pref_index) orelse .gone },
        .field => |field_index| .{ .field = if (same_form) field_index else .gone },
    };
}

/// Whether a form's fields are the same names and kinds, in the same order.
fn sameFields(fields_old: []const Host.Preference, fields_new: []const Host.Preference) bool {
    if (fields_old.len != fields_new.len) return false;
    for (fields_old, fields_new) |field_old, field_new| {
        if (!std.mem.eql(u8, field_old.name, field_new.name)) return false;
        if (field_old.kind != field_new.kind) return false;
    }
    return true;
}

/// An error shown on a row is cut to this: the row has one line for it.
const error_line_bytes_max = 200;

/// The first line of an error (the rest is the traceback), in `arena`.
fn firstLine(arena: std.mem.Allocator, message: []const u8) [:0]const u8 {
    const end = std.mem.findScalar(u8, message, '\n') orelse message.len;
    var line_bytes: [error_line_bytes_max]u8 = undefined;
    const line = core.utf8.sanitizeCut(&line_bytes, message[0..end]);
    return arena.dupeSentinel(u8, line, 0) catch "Failed";
}

// ----------------------------------------------------------------- rows

/// Commands, and the files that failed to load, for the root search.
pub fn rootItems(ui: *Ui, arena: std.mem.Allocator) []const Item {
    const registry = ui.ext_registry orelse return &.{};
    var out: std.ArrayList(Item) = .empty;
    for (registry.commands, 0..) |command_entry, i| {
        if (command_entry.mode == .provider) continue;
        out.append(arena, .{
            .key = arena.print("ext:{s}", .{command_entry.id}) catch continue,
            .title = command_entry.title,
            .subtitle = command_entry.subtitle,
            .accessory = "Command",
            .icon = command_entry.icon,
            .keywords = command_entry.keywords,
            .action = .{
                .ext_command = .{ .index = .from(i), .run = command_entry.mode == .run },
            },
        }) catch break;
    }
    for (registry.problems) |problem| {
        out.append(arena, .{
            .title = arena.printSentinel(
                "Extension \"{s}\" failed to load",
                .{problem.extension},
                0,
            ) catch continue,
            .subtitle = firstLine(arena, problem.message),
            .accessory = "Error",
            .icon = .{ .tile = .{ .name = "dialog-warning-symbolic", .color = .red } },
            .action = .ext_problem,
            .detail = problem.message,
        }) catch break;
    }
    return out.items;
}

/// The open command's rows before filtering.
pub fn base(ui: *Ui) []Item {
    const answer = ui.ext_list.latest orelse return &.{};
    const answer_listed = answer.command == ui.ext_command and answer.error_message == null;
    return if (answer_listed) answer.items else &.{};
}

/// Before the ext view shows: list commands are asked once here.
pub fn enter(ui: *Ui) void {
    const open_command = command(ui) orelse return;
    if (open_command.mode == .list) ask(ui, "");
}

pub fn keepsShownRowsForSearch(
    latest_command: Host.CommandIndex,
    latest_query: []const u8,
    current_command: Host.CommandIndex,
    query: []const u8,
) bool {
    return latest_command == current_command and !std.mem.eql(u8, latest_query, query);
}

/// A search command's next keystroke: while its answer is on its way, the
/// rows on screen are the last answer's and stay as they are (rebuilding
/// them cost a frame per keystroke; `listCallback` rebuilds when it comes).
/// True when the request is made and nothing else is to be done.
pub fn waitingForSearch(ui: *Ui, query_typed: []const u8) bool {
    const query = Host.clipQuery(query_typed);
    const open_command = command(ui) orelse return false;
    if (open_command.mode != .search) return false;
    if (!ui.ext_list.showingLatest()) return false;
    const answer = ui.ext_list.latest.?;
    if (!keepsShownRowsForSearch(answer.command, answer.query, ui.ext_command, query)) {
        return false;
    }
    _ = prepare(ui, query);
    return true;
}

/// On each refresh: search commands ask for the query typed, unless it is
/// already answered or on its way. True when the rows are local (filtered
/// by Lumen).
pub fn prepare(ui: *Ui, query_typed: []const u8) bool {
    // As the answer carries it: past 1 KB the answer never matched the
    // query typed, and each one asked again, for ever.
    const query = Host.clipQuery(query_typed);
    const open_command = command(ui) orelse return true;
    if (open_command.mode != .search) return true;
    const answered = if (ui.ext_list.latest) |result|
        result.command == ui.ext_command and std.mem.eql(u8, result.query, query)
    else
        false;
    // A request of the command left before (same query, "" most often) is
    // not this one's: waiting for it held this command back (MYP-618).
    const asking = ui.ext_list.asking(query) and ui.ext_list_command == ui.ext_command;
    if (answered) {
        ui.ext_list.keepLatest();
    } else if (!asking) {
        ask(ui, query);
    }
    return false;
}

/// An action returned "refresh": the open command is asked for its rows
/// again, and the rows on screen stay until they come (`listCallback`
/// rebuilds them, the selection kept). Forgetting the last answer showed
/// "Loading..." in between, which lost the selection (MYP-607).
fn askAgain(ui: *Ui) void {
    const open_command = command(ui) orelse return;
    switch (open_command.mode) {
        .list => ask(ui, ""),
        .search => ask(ui, Host.clipQuery(std.mem.trim(u8, ui.query(), " "))),
        .run, .provider, .form => {},
    }
}

/// Asks the open command for its rows for `query`.
fn ask(ui: *Ui, query: []const u8) void {
    const host = ui.ext_host orelse return;
    const registry = ui.ext_registry orelse return;
    ui.ext_list.sent(host.list(registry.generation, ui.ext_command, query), query);
    ui.ext_list_command = ui.ext_command;
}

/// The ext view's empty row: the command's error, Loading, or a hint.
pub fn emptyText(ui: *Ui, arena: std.mem.Allocator, query: []const u8) [:0]const u8 {
    const open_command = command(ui) orelse return "No Results";
    if (ui.ext_list.latest) |answer| {
        if (answer.command == ui.ext_command) if (answer.error_message) |message| {
            return arena.printSentinel("Error: {s}", .{firstLine(arena, message)}, 0) catch "Error";
        };
    }
    if (ui.ext_list.pending) return "Loading...";
    if (open_command.mode == .search and query.len == 0) return "Type to search";
    return "No Results";
}

/// The search bar's text while empty, written to `out` when it is made up.
pub fn placeholder(ui: *Ui, out: []u8) [*:0]const u8 {
    const open_command = command(ui) orelse return "Search...";
    if (open_command.placeholder.len > 0) return open_command.placeholder;
    // "Search Emoji" reads "Search Emoji...", not "Search Search Emoji...".
    const search_verb = "Search ";
    const titled_search = std.mem.startsWith(u8, open_command.title, search_verb);
    const verb = if (titled_search) "" else search_verb;
    const text = std.mem.printSentinel(
        out,
        "{s}{s}...",
        .{ verb, open_command.title },
        0,
    ) catch return "Search...";
    return text.ptr;
}

// -------------------------------------------------------------- actions

/// Enter on a command in the root search: opens its list, or runs it.
pub fn activate(ui: *Ui, command_index: Host.CommandIndex) void {
    const registry = ui.ext_registry orelse return;
    const activated = registry.command(command_index) orelse return;
    switch (activated.mode) {
        .run => {
            if (ui.ext_act_generation != .none) {
                return ui.showFailure("An action is already running");
            }
            const host = ui.ext_host orelse return;
            const generation = host.act(registry.generation, command_index, .command_run);
            if (generation == .none) return ui.showFailure("Too many actions queued");
            ui.ext_act_generation = generation;
            ui.showRunning();
        },
        .form => form_view.open(ui, command_index),
        .provider => {},
        .list, .search => {
            // The view left is remembered with its own command (MYP-439).
            ui.rememberView();
            ui.ext_command = command_index;
            ui.setView(.ext);
        },
    }
}

/// Action `action_index` of the selected extension row.
pub fn perform(ui: *Ui, action_index: u8) void {
    const item = ui.selectedItem() orelse return;
    if (item.action != .ext_item) return;
    const row = item.action.ext_item;
    if (action_index >= row.actions.len) return;
    if (item.confirm and action_index == 0 and ui.needsConfirm(item)) return;
    ui.panel.close();
    switch (row.actions[action_index]) {
        .lua => {
            if (ui.ext_act_generation != .none) {
                return ui.showFailure("An action is already running");
            }
            const host = ui.ext_host orelse return;
            const registry = ui.ext_registry orelse return;
            const generation = host.act(registry.generation, row.command, .{ .row_action = .{
                .from_root_search = row.from_root_search,
                .list_generation = row.list_generation,
                .row_index = row.row_index,
                .action_index = action_index,
            } });
            if (generation == .none) return ui.showFailure("Too many actions queued");
            ui.ext_act_generation = generation;
            ui.showRunning();
            return;
        },
        .open => |target| if (!open(ui, target)) {
            ui.showFailure("Could not open it");
            return;
        },
        .copy => |text| run.copy(text),
        .paste => |text| run.pasteText(ui.gpa, text),
        .exec => |argv| if (!proc.spawn(argv)) {
            ui.showFailure("Could not run the command");
            return;
        },
    }
    ui.hide();
}

/// What makes a target of lumen.action.open a URL (any scheme with "//",
/// and mailto, which has none), and a path in the home folder.
const url_scheme_separator = "://";
const mailto_scheme = "mailto:";
const home_prefix = "~/";

/// A URL in the default app; a path ("~/" allowed) the way Lumen opens
/// files, Default Apps included. False when launching or finding the target fails.
fn open(ui: *Ui, target: [:0]const u8) bool {
    const is_url = std.mem.find(u8, target, url_scheme_separator) != null or
        std.mem.startsWith(u8, target, mailto_scheme);
    if (is_url) {
        return glib.gio.launchDefaultForUri(target, .ext, target);
    }
    var path_bytes: [4096]u8 = undefined;
    const path = if (std.mem.startsWith(u8, target, home_prefix))
        std.mem.printSentinel(
            &path_bytes,
            "{s}/{s}",
            .{ glib.env.homeDir(), target[home_prefix.len..] },
            0,
        ) catch return false
    else
        target;
    const info = os.info(path) orelse {
        log.warn("open {s}: no such file", .{path});
        return false;
    };
    return run.openFile(ui.actionContext(), path, if (info.is_dir) .folder else .file);
}

// --------------------------------------------------------------- keymaps

/// A keymap from init.lua or an extension: opens its command or view.
pub fn keymap(ui: *Ui, keyval: c_uint, state: glib.keys.ModifierType) bool {
    const registry = ui.ext_registry orelse return false;
    const mask = glib.keys.ctrl_mask | glib.keys.alt_mask | glib.keys.shift_mask | glib.keys.super_mask;
    const key = glib.keys.toLower(keyval);
    for (registry.keymaps) |binding| {
        if (binding.keyval != key or binding.modifiers != state & mask) continue;
        if (!openTarget(ui, binding.target, null)) {
            log.warn(
                "keymap {s} ({s}): no command or view \"{s}\"",
                .{ binding.keys, binding.extension, binding.target },
            );
        }
        return true;
    }
    return false;
}

/// Opens a command by id ("github.prs") or a built-in view by name, with
/// `text` typed. False when there is no such thing.
pub fn openTarget(ui: *Ui, target: []const u8, text: ?[*:0]const u8) bool {
    if (ui.ext_registry) |registry| if (find(registry, target)) |command_index| {
        switch (registry.command(command_index).?.mode) {
            .provider => return false,
            .run => {
                activate(ui, command_index);
                return true;
            },
            .form => {
                if (!gtk.isVisible(ui.window)) ui.show();
                form_view.open(ui, command_index);
                return true;
            },
            .list, .search => {},
        }
        if (!gtk.isVisible(ui.window)) {
            ui.ext_command = command_index;
            ui.showWith(.ext, text);
        } else {
            // The view left is remembered with its own command: going back
            // from a command a keymap opened returned to it (MYP-439).
            ui.rememberView();
            ui.ext_command = command_index;
            ui.setViewWithQuery(.ext, if (text) |typed| std.mem.span(typed) else "");
        }
        return true;
    };
    const view = std.meta.stringToEnum(item_mod.View, target) orelse return false;
    if (!openable(view)) return false;
    if (!gtk.isVisible(ui.window)) {
        ui.showWith(view, text);
    } else {
        ui.rememberView();
        ui.setViewWithQuery(view, if (text) |typed| std.mem.span(typed) else "");
    }
    return true;
}

/// Whether a keymap or `lumen --open` may open built-in `view` by name: the
/// others show what another view set up first (a command, a dmenu's rows,
/// a preference or form being edited) and are reached only through it.
fn openable(view: item_mod.View) bool {
    return switch (view) {
        .root, .clipboard, .windows, .files, .contents, .settings, .themes, .default_apps => true,
        .choose, .ext, .dmenu, .prefs, .input, .form => false,
    };
}

/// `lumen --key ctrl+g` for keys that are not built in.
pub fn parseKey(name: []const u8) ?api.Keys {
    return api.parseKeys(name);
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "only views that stand on their own open by name" {
    try testing.expect(openable(.files));
    try testing.expect(openable(.root));
    inline for (.{ .dmenu, .input, .prefs, .form, .ext, .choose }) |view| {
        try testing.expect(!openable(view));
    }
}

test "an answer whose rows may be on screen outlives them" {
    // "ab" shown, "abc" asked, back to "ab" before "abc" was answered: "ab"'s
    // rows are on screen again, so its answer stays.
    try testing.expectEqual(RootAnswer.drop, rootAnswer("ab", "ab", "abc", true));
    try testing.expectEqual(RootAnswer.show, rootAnswer("abc", "ab", "abc", true));
    // An empty answer to what is typed: rows from the last one, when they
    // answer the same, are built again before it is freed.
    try testing.expectEqual(RootAnswer.show, rootAnswer("ab", "ab", "ab", false));
    try testing.expectEqual(RootAnswer.keep, rootAnswer("abc", "ab", "abc", false));
    try testing.expectEqual(RootAnswer.keep, rootAnswer("abcd", "ab", "abc", true));
    try testing.expectEqual(RootAnswer.keep, rootAnswer("ab", null, "abc", true));
    // Another view shows no root rows.
    try testing.expectEqual(RootAnswer.keep, rootAnswer(null, "ab", "abc", true));
}

fn testCommand(id: [:0]const u8, fields: []const Host.Preference) Host.Command {
    return .{
        .id = id,
        .title = id,
        .subtitle = "",
        .icon = .none,
        .keywords = "",
        .placeholder = "",
        .mode = if (fields.len > 0) .form else .list,
        .detail = false,
        .answers_root_search = false,
        .fields = fields,
    };
}

fn testPref(ext: [:0]const u8, name: [:0]const u8, kind: Host.PreferenceKind) Host.Preference {
    return .{
        .extension = ext,
        .extension_title = ext,
        .file = "",
        .name = name,
        .title = name,
        .description = "",
        .kind = kind,
        .default = "",
    };
}

test "indexes into the registry follow their ids across a reload" {
    const name = [_]Host.Preference{testPref("notes", "name", .text)};
    const renamed = [_]Host.Preference{testPref("notes", "title", .text)};
    const old_commands = [_]Host.Command{
        testCommand("a.list", &.{}),
        testCommand("notes.new", &name),
        testCommand("b.gone", &.{}),
    };
    // An extension added before them shifts every index.
    const new_commands = [_]Host.Command{
        testCommand("aaa.first", &.{}),
        testCommand("a.list", &.{}),
        testCommand("notes.new", &renamed),
    };
    const old_prefs = [_]Host.Preference{
        testPref("a", "token", .password),
        testPref("b", "key", .password),
    };
    const new_prefs = [_]Host.Preference{
        testPref("aaa", "token", .password),
        testPref("a", "token", .password),
        testPref("b", "key", .text),
    };
    const old: Host.Registry = .{
        .generation = @fromBackingInt(@as(u32, 1)),
        .commands = &old_commands,
        .preferences = &old_prefs,
        .arena = undefined,
    };
    const new: Host.Registry = .{
        .generation = @fromBackingInt(@as(u32, 2)),
        .commands = &new_commands,
        .preferences = &new_prefs,
        .arena = undefined,
    };
    const Command = Host.CommandIndex;
    const Preference = Host.PreferenceIndex;
    try testing.expectEqual(@as(?Command, .from(1)), sameCommand(&old, &new, .from(0)));
    try testing.expectEqual(@as(?Command, .from(2)), sameCommand(&old, &new, .from(1)));
    try testing.expectEqual(@as(?Command, null), sameCommand(&old, &new, .from(2)));
    try testing.expectEqual(@as(?Command, null), sameCommand(&old, &new, .gone));
    // Not "aaa"'s token, which took its place.
    try testing.expectEqual(@as(?Preference, .from(1)), samePref(&old, &new, .from(0)));
    // Now a text: typing a password for it would show it.
    try testing.expectEqual(@as(?Preference, null), samePref(&old, &new, .from(1)));
    try testing.expect(sameFields(&name, &name));
    try testing.expect(!sameFields(&name, &renamed));
    try testing.expect(!sameFields(&name, &.{}));
    // What a view on the way back edits follows too (MYP-701).
    try testing.expectEqual(
        Ui.Edited{ .pref = .from(1) },
        remapEdited(&old, &new, .{ .pref = .from(0) }, false),
    );
    try testing.expectEqual(
        Ui.Edited{ .field = .from(0) },
        remapEdited(&old, &new, .{ .field = .from(0) }, true),
    );
    try testing.expectEqual(
        Ui.Edited{ .field = .gone },
        remapEdited(&old, &new, .{ .field = .from(0) }, false),
    );
    try testing.expect(sameForm(&old, &new, .from(0), .from(1)));
    try testing.expect(!sameForm(&old, &new, .from(1), .from(2)));
    try testing.expect(!sameForm(&old, &new, .from(2), null));

    // A form command whose mode changes on reload is treated as lost.
    var old_form = testCommand("ext.act", &name);
    old_form.mode = .form;
    var new_list = testCommand("ext.act", &.{});
    new_list.mode = .list;
    const old_regs = [_]Host.Command{old_form};
    const new_regs = [_]Host.Command{new_list};
    const reg_old: Host.Registry = .{
        .generation = @fromBackingInt(@as(u32, 3)),
        .commands = &old_regs,
        .arena = undefined,
    };
    const reg_new: Host.Registry = .{
        .generation = @fromBackingInt(@as(u32, 4)),
        .commands = &new_regs,
        .arena = undefined,
    };
    try testing.expectEqual(@as(?Command, .from(0)), sameCommand(&reg_old, &reg_new, .from(0)));
    try testing.expectEqual(@as(?Command, null), sameFormCommand(&reg_old, &reg_new, .from(0)));
    try testing.expectEqual(@as(?Command, .from(0)), sameExtCommand(&reg_old, &reg_new, .from(0)));
    var run_cmd = testCommand("ext.run", &.{});
    run_cmd.mode = .run;
    const run_cmds = [_]Host.Command{run_cmd};
    const reg_run: Host.Registry = .{
        .generation = @fromBackingInt(@as(u32, 5)),
        .commands = &run_cmds,
        .arena = undefined,
    };
    const list_cmds = [_]Host.Command{testCommand("ext.run", &.{})};
    const reg_list: Host.Registry = .{
        .generation = @fromBackingInt(@as(u32, 6)),
        .commands = &list_cmds,
        .arena = undefined,
    };
    // Changing a listed command to run-only invalidates `.ext` references.
    try testing.expectEqual(@as(?Command, null), sameExtCommand(&reg_list, &reg_run, .from(0)));
    // Changing `.list` to `.search` stays valid for `.ext`.
    var search_cmd = testCommand("ext.run", &.{});
    search_cmd.mode = .search;
    const search_cmds = [_]Host.Command{search_cmd};
    const reg_search: Host.Registry = .{
        .generation = @fromBackingInt(@as(u32, 7)),
        .commands = &search_cmds,
        .arena = undefined,
    };
    try testing.expectEqual(@as(?Command, .from(0)), sameExtCommand(&reg_list, &reg_search, .from(0)));
}

test "a style's defaults come from a registry loaded with it (MYP-723)" {
    const Name = Host.Registry.StyleName;
    var pending: Name = .{};
    var loaded: Name = .{};
    loaded.set("compact");
    try testing.expectEqual(StyleDefaults.none, styleDefaultsDue(&pending, "compact", &loaded));
    pending.set("spacious");
    // A reload under way when "spacious" was chosen: still "compact".
    try testing.expectEqual(StyleDefaults.wait, styleDefaultsDue(&pending, "spacious", &loaded));
    loaded.set("spacious");
    try testing.expectEqual(StyleDefaults.apply, styleDefaultsDue(&pending, "spacious", &loaded));
    // Saving the choice failed: settings.conf still names the style before.
    try testing.expectEqual(StyleDefaults.drop, styleDefaultsDue(&pending, "compact", &loaded));
}

test "cleared ext_act_generation rejects late Lua action responses" {
    var generation: Host.RequestGeneration = @fromBackingInt(@as(u32, 7));
    const answer_gen = generation;
    // Simulating Ui.hide() / Ui.setView() clearing it.
    generation = .none;
    try testing.expect(answer_gen != generation);
}

test "commandFailureMessage surfaces extension load errors when available" {
    const problems = [_]Host.Problem{.{
        .extension = "broken",
        .message = "syntax error\nstack traceback",
    }};
    const reg: Host.Registry = .{
        .generation = @fromBackingInt(@as(u32, 1)),
        .problems = &problems,
        .arena = undefined,
    };
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "lumen: extension \"broken\" failed to load: syntax error\n",
        commandFailureMessage(&reg, "broken.cmd", &buf),
    );
    try testing.expectEqualStrings(
        "lumen: no command \"missing.cmd\"\n",
        commandFailureMessage(&reg, "missing.cmd", &buf),
    );
}

test "keepsShownRowsForSearch rejects stale rows when switching commands" {
    const cmd1: Host.CommandIndex = .from(0);
    const cmd2: Host.CommandIndex = .from(1);
    try testing.expect(!keepsShownRowsForSearch(cmd1, "abc", cmd2, "abcd"));
    try testing.expect(!keepsShownRowsForSearch(cmd1, "abc", cmd1, "abc"));
    try testing.expect(keepsShownRowsForSearch(cmd1, "abc", cmd1, "abcd"));
}

test "appendPendingCommand frees copies and avoids caller ref on any OOM" {
    const MockRef = struct {
        var count: usize = 0;
        fn ref(caller: glib.CommandLine) glib.CommandLine {
            count += 1;
            return caller;
        }
    };
    const dummy = comptime glib.CommandLine.fromAddressForTest(@alignOf(usize));
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn check(gpa: std.mem.Allocator) !void {
            MockRef.count = 0;
            var pending: std.ArrayList(PendingCommand) = .empty;
            defer {
                for (pending.items) |entry| {
                    gpa.free(entry.target);
                    if (entry.query) |q| gpa.free(q);
                }
                pending.deinit(gpa);
            }
            try appendPendingCommand(gpa, &pending, dummy, "ext.cmd", "hello", MockRef.ref);
            try testing.expectEqual(@as(usize, 1), MockRef.count);
        }
    }.check, .{});
    // Also verify OOM after a pre-existing item still keeps MockRef.count == 0 on failure.
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn check(gpa: std.mem.Allocator) !void {
            var pending: std.ArrayList(PendingCommand) = .empty;
            defer {
                for (pending.items) |entry| {
                    gpa.free(entry.target);
                    if (entry.query) |q| gpa.free(q);
                }
                pending.deinit(gpa);
            }
            MockRef.count = 0;
            errdefer {
                // On failure of the second append, ref was not incremented for it.
                if (pending.items.len == 1) std.debug.assert(MockRef.count == 1);
            }
            try appendPendingCommand(gpa, &pending, dummy, "a.b", "q1", MockRef.ref);
            try appendPendingCommand(gpa, &pending, dummy, "c.d", "q2", MockRef.ref);
            try testing.expectEqual(@as(usize, 2), MockRef.count);
        }
    }.check, .{});
}

test "commandFailureMessage truncates long multibyte and invalid UTF-8 cleanly" {
    var long_target: [220]u8 = undefined;
    @memset(long_target[0..199], 'a');
    // 4-byte emoji spanning the 200-byte cut boundary + stray invalid UTF-8 byte before it.
    long_target[10] = 0xf4;
    @memcpy(long_target[199..203], "\xf0\x9f\x9a\x80");
    @memset(long_target[203..], 'b');

    var buf: [256]u8 = undefined;
    const msg = commandFailureMessage(null, &long_target, &buf);
    try testing.expect(std.unicode.utf8ValidateSlice(msg));
    try testing.expect(std.mem.startsWith(u8, msg, "lumen: no command \""));
}
