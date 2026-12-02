//! The keyboard: navigation, actions, the action panel, and the keys
//! `lumen --key` injects for the end-to-end tests.

const std = @import("std");
const assert = std.debug.assert;
const glib = @import("glib");
const gtk = @import("gtk");
const item_mod = @import("../item.zig");
const row_list = @import("row_list.zig");
const Ui = @import("Ui.zig");

/// Synthetic / test key handling (`lumen --key`).
pub fn handleKey(ui: *Ui, keyval: c_uint, state: glib.keys.ModifierType) bool {
    return handleKeyEvent(ui, keyval, state, false);
}

/// Real or synthetic key press; `from_keyboard` enables repeat-guarding Backspace
/// so holding Backspace to clear a query never exits a view or aborts `--dmenu`.
pub fn handleKeyEvent(
    ui: *Ui,
    keyval: c_uint,
    state: glib.keys.ModifierType,
    from_keyboard: bool,
) bool {
    ui.suppress_next_activate = false;
    const key: KeyPress = .decode(keyval, state, .{ .panel_open = ui.panel.isOpen() });
    const previous_keyval = ui.active_keyboard_keyval;
    ui.active_keyboard_keyval = if (from_keyboard) key.keyval else null;
    defer ui.active_keyboard_keyval = previous_keyval;

    if (ui.panel.isOpen()) {
        panelKey(ui, key);
        return true;
    }
    if (key.keyval == glib.keys.key.Escape) {
        escape(ui);
        return true;
    }
    if (move(ui, key)) return true;
    if (key.ctrl and key.keyval == glib.keys.key.k) {
        ui.openPanel();
        return true;
    }
    // In dmenu, Ctrl+Enter (or Enter when no row matches) answers with the
    // typed text instead of a row.
    if (key.enter and ui.view == .dmenu and (key.ctrl or ui.selectedItem() == null)) {
        Ui.dmenu.chooseTyped(ui);
        return true;
    }
    if (key.enter) {
        const item = ui.selectedItem() orelse return true;
        const actions = item_mod.actionsFor(item);
        assert(actions.len > 0);
        if (key.ctrl and actions.len > 1) {
            ui.performEntry(actions[1]);
        } else {
            ui.performEntry(actions[0]);
        }
        return true;
    }
    // Text selected in the search bar: Ctrl+X cuts it, as in any text
    // field, instead of trashing the selected file (MYP-567).
    if (editsSelection(ui, key)) return false;
    if (itemShortcut(ui, key)) return true;
    if (key.keyval == glib.keys.key.BackSpace) {
        const query_empty = ui.query().len == 0;
        switch (backspaceAction(ui.view, query_empty, &ui.backspace_guard, from_keyboard)) {
            .type => {},
            .swallow => return true,
            .go_back => {
                ui.goBack();
                // The new view cleared the guard: the repeats of this press
                // must neither go back again nor edit its query (MYP-535).
                if (from_keyboard) ui.backspace_guard = .went_back;
                return true;
            },
        }
    }
    // Then the keymaps from init.lua and extensions. Not in dmenu: opening
    // another view answers the script with nothing and leaves the launcher
    // open (MYP-596).
    if (ui.view != .dmenu and Ui.ext_view.keymap(ui, keyval, state)) return true;
    if (typeAltChord(ui, keyval, state)) return true;
    return false;
}

pub fn handleKeyReleased(ui: *Ui, keyval: c_uint) void {
    if (keyval == glib.keys.key.BackSpace) ui.backspace_guard = .free;
    const lower = glib.keys.toLower(keyval);
    if (ui.confirm_repeat_keyval == lower) ui.confirm_repeat_keyval = null;
}

/// Backspace held down, from a physical keyboard: its repeats come until it
/// is released.
pub const BackspaceGuard = enum {
    /// Not held (or released since).
    free,
    /// Held while deleting text: reaching an empty bar does not go back.
    held,
    /// Held after it went back: its repeats do nothing at all, neither go
    /// back again nor delete the query the view came back with.
    went_back,
};

/// What a Backspace press does.
pub const Backspace = enum { type, go_back, swallow };

/// What a Backspace press does: delete text (`type`), go back a view, or
/// nothing. Never leaves `.root` or `.dmenu`, and from a physical keyboard
/// (`from_keyboard = true`) ignores held repeats until Backspace is released
/// and pressed again on an empty bar. Going back sets no guard itself: the
/// new view clears it, so the caller sets `.went_back` once there.
pub fn backspaceAction(
    view: Ui.View,
    query_empty: bool,
    guard: *BackspaceGuard,
    from_keyboard: bool,
) Backspace {
    if (from_keyboard and guard.* == .went_back) return .swallow;
    if (view == .root or view == .dmenu) return .type;
    if (!query_empty) {
        if (from_keyboard) guard.* = .held;
        return .type;
    }
    if (from_keyboard and guard.* == .held) return .type;
    return .go_back;
}

/// The chords a text field uses on its selection: cut, copy, paste over,
/// select all, undo and redo.
fn isSelectionChord(key: KeyPress) bool {
    if (!key.ctrl) return false;
    return switch (key.keyval) {
        glib.keys.key.x, glib.keys.key.c, glib.keys.key.v, glib.keys.key.a => !key.shift,
        glib.keys.key.z => true,
        else => false,
    };
}

/// True when `key` is for the text selected in the focused search bar, not
/// for the selected row's shortcuts.
fn editsSelection(ui: *Ui, key: KeyPress) bool {
    if (!isSelectionChord(key)) return false;
    const entry = ui.search_bar.entry;
    if (!gtk.widget(entry).hasFocus()) return false;
    return gtk.editable(entry).selectionBounds() != null;
}

/// Keyvals from here up to `unicode_keyval_min` name keys, not characters
/// (arrows, Enter, modifiers, function keys); from there up they are
/// Unicode characters (0x01000000 plus the code point).
const key_keyval_min = 0xfe00;
const unicode_keyval_min = 0x01000000;
/// Layouts (xkb groups) a keymap holds at most.
const layout_groups_max = 4;

/// With Ctrl (or Super) held on a layout without Latin letters (Russian,
/// Greek), the Latin letter the same key types in another layout: Ctrl+K
/// there is Cyrillic_el, and Ctrl+K, Ctrl+N and the row and init.lua
/// shortcuts did nothing (MYP-562). `keyval` otherwise.
pub fn shortcutKeyval(keyval: c_uint, keycode: c_uint, state: glib.keys.ModifierType) c_uint {
    if (state & (glib.keys.ctrl_mask | glib.keys.super_mask) == 0) return keyval;
    return latinKeyval(keyval, keycode, state);
}

/// `keyval`, or when it is a letter of a non-Latin layout, the ASCII letter
/// its key (`keycode`) has in the first layout that has one.
pub fn latinKeyval(keyval: c_uint, keycode: c_uint, state: glib.keys.ModifierType) c_uint {
    if (!isNonLatinCharacter(glib.keys.toLower(keyval))) return keyval;
    const display = gtk.gdk.Display.default() orelse return keyval;
    for (0..layout_groups_max) |group| {
        if (display.translateKey(keycode, state, @intCast(group))) |translated| {
            if (translated < 0x80 and std.ascii.isAlphabetic(@intCast(translated))) return translated;
        }
    }
    return keyval;
}

/// A character past Latin-1: a letter of Cyrillic, Greek, Hebrew, Arabic and
/// the like. Latin layouts' own letters (ñ, ö, é) are kept as they are.
fn isNonLatinCharacter(keyval: c_uint) bool {
    const latin1_max = 0xff;
    if (keyval <= latin1_max) return false;
    return keyval < key_keyval_min or keyval >= unicode_keyval_min;
}

/// A printable key with Alt alone (no Ctrl or Super) types its character,
/// which GTK's text field would drop: a split keyboard's thumb key held a
/// little long sends Right Alt instead of a space, and the digits typed
/// before it is let go were lost ("10 * 10" became "10 * ").
fn typeAltChord(ui: *Ui, keyval: c_uint, state: glib.keys.ModifierType) bool {
    if (state & glib.keys.alt_mask == 0) return false;
    if (state & (glib.keys.ctrl_mask | glib.keys.super_mask) != 0) return false;
    const code_point = glib.keys.toUnicode(keyval);
    const printable = code_point >= ' ' and code_point != 0x7f;
    if (!printable) return false;
    // Only into the search field: a form's own fields get keys as GTK gives them.
    if (!gtk.widget(ui.search_bar.entry).hasFocus()) return false;
    var utf8_bytes: [4]u8 = undefined;
    const scalar = std.math.cast(u21, code_point) orelse return false;
    const length = std.unicode.utf8Encode(scalar, &utf8_bytes) catch return false;
    const field = gtk.editable(ui.search_bar.entry);
    var position = field.position();
    field.insertText(utf8_bytes[0..length], &position);
    field.setPosition(position);
    return true;
}

/// `lumen --key NAME`: the same handling as a real key press, for tests.
/// Names: down, up, enter, ctrl+enter, ctrl+k, escape, backspace, pagedown,
/// pageup, ctrl+x, ctrl+o, left, right, and any keymap ("ctrl+g").
pub fn injectKey(ui: *Ui, name: []const u8) bool {
    const keys = [_]struct { []const u8, c_uint, glib.keys.ModifierType }{
        .{ "down", glib.keys.key.Down, 0 },
        .{ "up", glib.keys.key.Up, 0 },
        .{ "enter", glib.keys.key.Return, 0 },
        .{ "ctrl+enter", glib.keys.key.Return, glib.keys.ctrl_mask },
        .{ "ctrl+k", glib.keys.key.k, glib.keys.ctrl_mask },
        .{ "escape", glib.keys.key.Escape, 0 },
        .{ "backspace", glib.keys.key.BackSpace, 0 },
        .{ "pagedown", glib.keys.key.Page_Down, 0 },
        .{ "pageup", glib.keys.key.Page_Up, 0 },
        .{ "ctrl+x", glib.keys.key.x, glib.keys.ctrl_mask },
        .{ "ctrl+o", glib.keys.key.o, glib.keys.ctrl_mask },
        .{ "left", glib.keys.key.Left, 0 },
        .{ "right", glib.keys.key.Right, 0 },
    };
    for (keys) |key| if (std.mem.eql(u8, key[0], name)) {
        _ = handleKey(ui, key[1], key[2]);
        return true;
    };
    // Anything else written like a keymap ("ctrl+g").
    const parsed = Ui.ext_view.parseKey(name) orelse return false;
    _ = handleKey(ui, parsed.keyval, parsed.modifiers);
    return true;
}

/// A key press decoded once: the key, the modifiers held, and what it means
/// for moving and running. The functions below read these instead of each
/// taking four booleans.
const KeyPress = struct {
    keyval: c_uint,
    ctrl: bool,
    shift: bool,
    /// Up or Down, the arrows or their chords: Ctrl+P and Ctrl+N, Ctrl+K
    /// and Ctrl+J. Ctrl+K moves up only while the action panel is open:
    /// otherwise it opens the panel.
    vertical: ?Vertical,
    /// Return or the keypad's Enter.
    enter: bool,

    const Vertical = enum { up, down };

    fn decode(
        keyval: c_uint,
        state: glib.keys.ModifierType,
        context: struct { panel_open: bool },
    ) KeyPress {
        const lower = glib.keys.toLower(keypadAsMain(keyval));
        const ctrl = state & glib.keys.ctrl_mask != 0;
        const down = lower == glib.keys.key.Down or
            (ctrl and (lower == glib.keys.key.n or lower == glib.keys.key.j));
        const up = lower == glib.keys.key.Up or
            (ctrl and (lower == glib.keys.key.p or lower == glib.keys.key.k and context.panel_open));
        // No key is both: a chord names one letter.
        assert(!(down and up));
        return .{
            .keyval = lower,
            .ctrl = ctrl,
            .shift = state & glib.keys.shift_mask != 0,
            .vertical = if (down) .down else if (up) .up else null,
            .enter = lower == glib.keys.key.Return or lower == glib.keys.key.KP_Enter,
        };
    }

    /// The keypad's arrows and page keys (NumLock off) as the main ones:
    /// they moved nothing, while its Enter worked (MYP-595).
    fn keypadAsMain(keyval: c_uint) c_uint {
        return switch (keyval) {
            glib.keys.key.KP_Up => glib.keys.key.Up,
            glib.keys.key.KP_Down => glib.keys.key.Down,
            glib.keys.key.KP_Left => glib.keys.key.Left,
            glib.keys.key.KP_Right => glib.keys.key.Right,
            glib.keys.key.KP_Page_Up => glib.keys.key.Page_Up,
            glib.keys.key.KP_Page_Down => glib.keys.key.Page_Down,
            else => keyval,
        };
    }

    /// -1 for up, +1 for down: how `row_list.nextSelectable` steps.
    fn step(vertical: Vertical) i32 {
        return switch (vertical) {
            .up => -1,
            .down => 1,
        };
    }
};

/// Rows Page Up and Page Down move by: about what the list shows.
const page_rows = 8;

/// Keys while the action panel is open: they all go to it.
fn panelKey(ui: *Ui, key: KeyPress) void {
    assert(ui.panel.isOpen());
    assert(ui.panel.entries.len > 0);
    assert(ui.panel.selected < ui.panel.entries.len);
    // Ctrl+K inside the panel moves up (`decode`); Escape closes it.
    if (key.keyval == glib.keys.key.Escape) {
        ui.panel.close();
    } else if (key.vertical) |vertical| switch (vertical) {
        .down => ui.panel.select(@min(ui.panel.selected + 1, ui.panel.entries.len - 1)),
        .up => ui.panel.select(ui.panel.selected -| 1),
    } else if (key.enter) {
        ui.performEntry(ui.panel.entries[ui.panel.selected]);
    }
}

/// Esc: clears what is typed, then goes back a view, then hides.
fn escape(ui: *Ui) void {
    // A dmenu caller is waiting: Esc answers "nothing" and hides, filter
    // typed or not, as dmenu and rofi do (MYP-487).
    if (ui.view == .dmenu) {
        ui.hide();
    } else if (ui.view == .input) {
        // The text is the value being edited: Esc leaves it unsaved.
        ui.goBack();
    } else if (ui.query().len > 0) {
        gtk.editable(ui.search_bar.entry).setText("");
    } else if (ui.view != .root) ui.goBack() else ui.hide();
}

/// Moving the selection: by row, by page, or across the grid. True when
/// the key was one of those.
fn move(ui: *Ui, key: KeyPress) bool {
    const horizontal = key.keyval == glib.keys.key.Left or key.keyval == glib.keys.key.Right;
    // A grid moves in two directions: a line is `grid_columns` cells.
    if (ui.grid_mode and ui.rows.items.len > 0 and (key.vertical != null or horizontal)) {
        const cell_count: i64 = @intCast(ui.rows.items.len);
        const current: i64 = if (ui.selected) |selected| @intCast(selected) else 0;
        const step: i64 = if (key.vertical) |vertical|
            KeyPress.step(vertical) * ui.grid_columns
        else if (key.keyval == glib.keys.key.Right)
            1
        else
            -1;
        const next = current + step;
        if (next >= 0 and next < cell_count) row_list.select(ui, @intCast(next));
        return true;
    }
    if (key.vertical) |vertical| {
        row_list.select(ui, row_list.nextSelectable(ui, ui.selected, KeyPress.step(vertical)));
        return true;
    }
    if (key.keyval == glib.keys.key.Page_Down or key.keyval == glib.keys.key.Page_Up) {
        const direction: i32 = if (key.keyval == glib.keys.key.Page_Down) 1 else -1;
        var target = ui.selected;
        for (0..page_rows) |_| target = row_list.nextSelectable(ui, target, direction);
        row_list.select(ui, target);
        return true;
    }
    return false;
}

/// Ctrl+letter (and Ctrl+Shift+letter) on the selected row: the action
/// whose keys say that chord in the action panel ("Ctrl X", "Ctrl Shift C"),
/// so what the panel shows is what the keys do. True when one ran.
fn itemShortcut(ui: *Ui, key: KeyPress) bool {
    const ascii_max = 0x7f;
    if (!key.ctrl or key.keyval > ascii_max) return false;
    if (!std.ascii.isAlphabetic(@intCast(key.keyval))) return false;
    const letter = std.ascii.toUpper(@intCast(key.keyval));
    var chord_bytes: ["Ctrl Shift X".len]u8 = undefined;
    const chord = std.mem.print(&chord_bytes, "Ctrl {s}{c}", .{
        if (key.shift) "Shift " else "",
        letter,
    }) catch return false;
    const item = ui.selectedItem() orelse return false;
    for (item_mod.actionsFor(item)) |entry| {
        if (std.mem.eql(u8, entry.keys, chord)) {
            ui.performEntry(entry);
            return true;
        }
    }
    return false;
}

/// True when `keyval` is a modifier or lock key alone (Shift, Ctrl, Alt,
/// Super, Hyper, ISO level/group shifts, Mode_switch, Num_Lock): pressing
/// the hotkey's modifier to close Lumen must not count as recent typing.
pub fn isModifierKey(keyval: c_uint) bool {
    return switch (keyval) {
        glib.keys.key.Shift_L...glib.keys.key.Hyper_R,
        glib.keys.key.ISO_Lock...glib.keys.key.ISO_Group_Lock,
        glib.keys.key.ISO_Level5_Shift...glib.keys.key.ISO_Level5_Lock,
        glib.keys.key.Mode_switch,
        glib.keys.key.Num_Lock,
        => true,
        else => false,
    };
}

test "modifier keys are excluded from recent typing while normal keys count" {
    const modifiers = [_]c_uint{
        glib.keys.key.Shift_L,
        glib.keys.key.Control_L,
        glib.keys.key.Alt_L,
        glib.keys.key.Alt_R,
        glib.keys.key.Super_L,
        glib.keys.key.Hyper_R,
        glib.keys.key.ISO_Level3_Shift,
        glib.keys.key.ISO_Level5_Shift,
        glib.keys.key.Mode_switch,
        glib.keys.key.Num_Lock,
    };
    for (modifiers) |keyval| try std.testing.expect(isModifierKey(keyval));

    const keys = [_]c_uint{
        'a',
        ' ',
        glib.keys.key.Return,
        glib.keys.key.Escape,
        glib.keys.key.BackSpace,
        glib.keys.key.Down,
    };
    for (keys) |keyval| try std.testing.expect(!isModifierKey(keyval));
}

test "held backspace never exits a view or aborts dmenu" {
    var guard: BackspaceGuard = .free;
    // Holding Backspace while deleting text sets the guard, then hitting empty still refuses exit.
    try std.testing.expectEqual(Backspace.type, backspaceAction(.settings, false, &guard, true));
    try std.testing.expectEqual(BackspaceGuard.held, guard);
    try std.testing.expectEqual(Backspace.type, backspaceAction(.settings, true, &guard, true));
    // Releasing Backspace clears the guard; pressing again on empty navigates back once.
    guard = .free;
    try std.testing.expectEqual(Backspace.go_back, backspaceAction(.settings, true, &guard, true));
    // dmenu and root never navigate back on Backspace.
    guard = .free;
    try std.testing.expectEqual(Backspace.type, backspaceAction(.dmenu, true, &guard, true));
    try std.testing.expectEqual(Backspace.type, backspaceAction(.dmenu, true, &guard, false));
    try std.testing.expectEqual(Backspace.type, backspaceAction(.root, true, &guard, false));
    // Synthetic `--key backspace` continues to navigate back on non-dmenu subviews.
    try std.testing.expectEqual(Backspace.go_back, backspaceAction(.settings, true, &guard, false));
}

test "held backspace goes back once, and leaves the query gone back to (MYP-535)" {
    // Gone back (handleKeyEvent sets `went_back` once the view changed).
    var guard: BackspaceGuard = .went_back;
    // Repeats on an empty view do not go back again...
    try std.testing.expectEqual(Backspace.swallow, backspaceAction(.default_apps, true, &guard, true));
    try std.testing.expectEqual(Backspace.swallow, backspaceAction(.settings, true, &guard, true));
    // ...nor delete the query restored ("report" in Files).
    try std.testing.expectEqual(Backspace.swallow, backspaceAction(.files, false, &guard, true));
    try std.testing.expectEqual(BackspaceGuard.went_back, guard);
    // Released, a press deletes the restored query again.
    guard = .free;
    try std.testing.expectEqual(Backspace.type, backspaceAction(.files, false, &guard, true));
}

test "the keypad's arrows and page keys move like the main ones (MYP-595)" {
    try std.testing.expectEqual(@as(?KeyPress.Vertical, .down), KeyPress.decode(glib.keys.key.KP_Down, 0, .{ .panel_open = false }).vertical);
    try std.testing.expectEqual(@as(?KeyPress.Vertical, .up), KeyPress.decode(glib.keys.key.KP_Up, 0, .{ .panel_open = false }).vertical);
    try std.testing.expectEqual(glib.keys.key.Left, KeyPress.decode(glib.keys.key.KP_Left, 0, .{ .panel_open = false }).keyval);
    try std.testing.expectEqual(glib.keys.key.Right, KeyPress.decode(glib.keys.key.KP_Right, 0, .{ .panel_open = false }).keyval);
    try std.testing.expectEqual(glib.keys.key.Page_Up, KeyPress.decode(glib.keys.key.KP_Page_Up, 0, .{ .panel_open = false }).keyval);
    try std.testing.expectEqual(glib.keys.key.Page_Down, KeyPress.decode(glib.keys.key.KP_Page_Down, 0, .{ .panel_open = false }).keyval);
    try std.testing.expect(KeyPress.decode(glib.keys.key.KP_Enter, 0, .{ .panel_open = false }).enter);
}

test "a text field's chords on a selection are left to the search bar (MYP-567)" {
    const ctrl = glib.keys.ctrl_mask;
    const shift = glib.keys.shift_mask;
    try std.testing.expect(isSelectionChord(.decode(glib.keys.key.x, ctrl, .{ .panel_open = false })));
    try std.testing.expect(isSelectionChord(.decode('X', ctrl, .{ .panel_open = false })));
    try std.testing.expect(isSelectionChord(.decode(glib.keys.key.c, ctrl, .{ .panel_open = false })));
    try std.testing.expect(isSelectionChord(.decode(glib.keys.key.z, ctrl | shift, .{ .panel_open = false })));
    // The row's own chords: Delete All Entries, Copy Path, Open With.
    try std.testing.expect(!isSelectionChord(.decode('X', ctrl | shift, .{ .panel_open = false })));
    try std.testing.expect(!isSelectionChord(.decode('C', ctrl | shift, .{ .panel_open = false })));
    try std.testing.expect(!isSelectionChord(.decode(glib.keys.key.o, ctrl, .{ .panel_open = false })));
    try std.testing.expect(!isSelectionChord(.decode(glib.keys.key.x, 0, .{ .panel_open = false })));
}

test "only letters of non-Latin layouts are looked up in another layout (MYP-562)" {
    const cyrillic_el = 0x6cc;
    const greek_kappa = 0x7ea;
    const armenian_ke = unicode_keyval_min + 0x584;
    try std.testing.expect(isNonLatinCharacter(cyrillic_el));
    try std.testing.expect(isNonLatinCharacter(greek_kappa));
    try std.testing.expect(isNonLatinCharacter(armenian_ke));
    try std.testing.expect(!isNonLatinCharacter(glib.keys.key.k));
    try std.testing.expect(!isNonLatinCharacter(0xf1)); // ñ
    try std.testing.expect(!isNonLatinCharacter(glib.keys.key.Return));
    try std.testing.expect(!isNonLatinCharacter(glib.keys.key.Escape));
    // Without Ctrl or Super, keys are typed as they are.
    try std.testing.expectEqual(@as(c_uint, cyrillic_el), shortcutKeyval(cyrillic_el, 45, 0));
}

test "KeyPress.decode handles uppercase Ctrl letters when Caps Lock is active" {
    const ctrl_n = KeyPress.decode('N', glib.keys.ctrl_mask, .{ .panel_open = false });
    try std.testing.expectEqual(@as(?KeyPress.Vertical, .down), ctrl_n.vertical);

    const ctrl_j = KeyPress.decode('J', glib.keys.ctrl_mask, .{ .panel_open = false });
    try std.testing.expectEqual(@as(?KeyPress.Vertical, .down), ctrl_j.vertical);

    const ctrl_p = KeyPress.decode('P', glib.keys.ctrl_mask, .{ .panel_open = false });
    try std.testing.expectEqual(@as(?KeyPress.Vertical, .up), ctrl_p.vertical);

    const ctrl_k_closed = KeyPress.decode('K', glib.keys.ctrl_mask, .{ .panel_open = false });
    try std.testing.expectEqual(@as(c_uint, glib.keys.key.k), ctrl_k_closed.keyval);
    try std.testing.expectEqual(@as(?KeyPress.Vertical, null), ctrl_k_closed.vertical);

    const ctrl_k_open = KeyPress.decode('K', glib.keys.ctrl_mask, .{ .panel_open = true });
    try std.testing.expectEqual(@as(?KeyPress.Vertical, .up), ctrl_k_open.vertical);
}
