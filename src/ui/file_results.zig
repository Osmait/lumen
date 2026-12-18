//! Rows for the file and file-content searches.

const std = @import("std");
const assert = std.debug.assert;
const glib = @import("glib");
const core = @import("core");
const item_mod = @import("../item.zig");
const Item = item_mod.Item;
const index = @import("index");
const stats = @import("../stats.zig");
const config = @import("config.zig");
const search = @import("search.zig");
const Ui = @import("Ui.zig");
const FileSearch = Ui.FileSearch;

const log = std.log.scoped(.ui);
const labels = @import("labels.zig");

// ------------------------------------------------------------- contents

/// Files whose text contains the query, with the matching line.
pub fn contentItems(ui: *Ui, arena: std.mem.Allocator, query: []const u8, limit: usize) []Item {
    const search_start_ns = stats.now();
    defer ui.search_ns += stats.now() - search_start_ns;
    const service = ui.contents orelse return &.{};
    var hits: std.ArrayList(index.ContentService.Hit) = .empty;
    service.search(arena, query, limit, &hits) catch return &.{};
    return itemsFromHits(ui, arena, hits.items);
}

/// A content result arrived from the worker (on the GTK main loop).
pub fn onContentResult(result: *Ui.ContentSearch.Result, context: ?*anyopaque) void {
    const ui: *Ui = @ptrCast(@alignCast(context.?));
    if (!ui.content_query.current(result)) {
        result.destroy(ui.gpa);
        return;
    }
    if (result.err) |err| log.warn("content search for \"{s}\": {t}", .{ result.query, err });
    // The same query searched again, the index having changed under it: the
    // selection (and an Enter about to be pressed) stays on its file, not
    // the first row's, the list where it was scrolled, and the action panel
    // open on that file's actions (MYP-606).
    const searched_again = if (ui.content_query.shown) |shown|
        std.mem.eql(u8, shown.query, result.query)
    else
        false;
    const replaced = ui.content_query.take(result);
    if (ui.view == .contents) {
        // A file's actions are static (`item.actionsFor`): nothing the
        // panel lists goes with the rows.
        const panel_operation: ?item_mod.Operation = if (searched_again and ui.panel.isOpen())
            ui.panel.entries[ui.panel.selected].operation
        else
            null;
        if (searched_again) ui.keepView();
        const kept_key = ui.reselect;
        ui.refresh();
        // Not rebuilt (stale already, asked for again): what was kept is
        // kept again when that answer comes, and not left for a keystroke's
        // rebuild to find.
        if (searched_again and ui.reselect.len > 0) {
            ui.reselect.clear();
            ui.reselect_scroll = null;
        }
        if (panel_operation) |operation| panelReopen(ui, kept_key.slice(), operation);
        // Latency from the keystroke that asked, not from this rebuild.
        if (stats.pending) |*pending_stats| {
            pending_stats.start_ns = result.start_ns;
            pending_stats.search_ns = result.search_ns;
        }
    }
    if (replaced) |replaced_result| replaced_result.destroy(ui.gpa);
}

/// Opens the action panel again on the row of `key`, if the rebuild
/// selected it again, on the entry that runs `operation` (else the first).
fn panelReopen(ui: *Ui, key: []const u8, operation: item_mod.Operation) void {
    if (ui.panel.isOpen() or key.len == 0) return;
    const item = ui.selectedItem() orelse return;
    if (!std.mem.eql(u8, item.key, key)) return;
    ui.openPanel();
    const entries = ui.panel.entries;
    for (entries, 0..) |entry, entry_index| {
        if (entry.operation == operation) return ui.panel.select(entry_index);
    }
}

/// A row per content hit: the file's name, the matching line and how many
/// lines match.
pub fn itemsFromHits(
    ui: *Ui,
    arena: std.mem.Allocator,
    hits: []const index.ContentService.Hit,
) []Item {
    var out: std.ArrayList(Item) = .empty;
    for (hits) |hit| {
        const path = arena.dupeSentinel(u8, hit.path, 0) catch continue;
        const slash = std.mem.findScalarLast(u8, hit.path, '/') orelse 0;
        out.append(arena, .{
            // The file's, as in the file search: one row per file, found
            // again by it when the rows are built again (MYP-606).
            .key = arena.print(file_key_prefix ++ "{s}", .{hit.path}) catch "",
            .title = labels.displayText(arena, hit.path[slash + 1 ..]),
            // The list is narrow beside the preview: the folder goes to the
            // detail pane, the name keeps the room.
            .accessory = arena.printSentinel("line {d}", .{hit.line}, 0) catch "",
            .where = labels.homeRelative(arena, folderOf(hit.path, slash)),
            .fact = (if (hit.count > 1)
                arena.printSentinel(
                    "line {d} · {d}{s} matches",
                    .{ hit.line, hit.count, if (hit.count >= index.content.count_cap) "+" else "" },
                    0,
                )
            else
                arena.printSentinel("line {d}", .{hit.line}, 0)) catch "",
            .icon = fileIcon(ui, path, false),
            .action = .{ .file = .{
                .path = path,
                .is_dir = false,
                .line = hit.line,
                .extracted = hit.extracted,
                .size = hit.size,
                .mtime_ns = hit.mtime,
            } },
            .detail = hit.snippet,
            .time_s = @divFloor(hit.mtime, std.time.ns_per_s),
        }) catch break;
    }
    return out.items;
}

/// What the content search asks for while no query word can narrow the
/// trigram index, from the same minimum the search uses.
const type_more_hint = std.fmt.comptimePrint(
    "Type a word of at least {d} characters",
    .{index.content.trigram_chars},
);

/// The contents view's empty row, by how much is typed (`typed_bytes`).
pub fn contentsHint(ui: *Ui, arena: std.mem.Allocator, typed_bytes: usize) [:0]const u8 {
    const service = ui.contents orelse return "Content index unavailable";
    const status = service.status();
    if (!status.ready) return "Indexing the text of your files...";
    if (typed_bytes > 0) return type_more_hint;
    var count_bytes: [32]u8 = undefined;
    const count_text = core.calc.formatDisplay(&count_bytes, @floatFromInt(status.docs));
    return arena.printSentinel("Search inside {s} files", .{count_text}, 0) catch "";
}

// ---------------------------------------------------------------- files

/// The best `limit` files for `query`, as rows. Through the worker, the
/// answer to this very request when it is here; until then the last one's
/// (from earlier keystrokes, for as many files), or none: the answer
/// refreshes the view when it comes (`onFileResult`).
pub fn fileItems(
    ui: *Ui,
    arena: std.mem.Allocator,
    query: []const u8,
    limit: usize,
    start_ns: u64,
) []Item {
    const file_search = ui.file_search orelse return fileItemsInline(ui, arena, query, limit);
    const latest = ui.file_query.latest;
    const fresh = if (latest) |answer| isFileResultFresh(&ui.file_query, answer, query, limit) else false;
    if (fresh) {
        ui.file_query.keepLatest();
    } else if (!ui.file_query.asking(FileSearch.clip(query))) {
        ui.file_query.sent(file_search.submit(query, limit, start_ns), query);
    }
    const shown = latest orelse return &.{};
    if (shown.limit != limit) return &.{};
    ui.file_query.shown = shown;
    return itemsFromFileHits(ui, arena, shown.hits);
}

/// Whether `answer` is the one to the last request, for `query` and
/// `limit`: rows built from it are current.
pub fn isFileResultFresh(
    file_query: *const Ui.FileQuery,
    answer: *const FileSearch.Result,
    query: []const u8,
    limit: usize,
) bool {
    return file_query.current(answer) and !file_query.pending and
        answer.limit == limit and std.mem.eql(u8, answer.query, FileSearch.clip(query));
}

/// Without the worker: searched here, on the UI thread.
fn fileItemsInline(ui: *Ui, arena: std.mem.Allocator, query: []const u8, limit: usize) []Item {
    const search_start_ns = stats.now();
    defer ui.search_ns += stats.now() - search_start_ns;
    const service = ui.files orelse return &.{};
    var hits: std.ArrayList(index.Live.Hit) = .empty;
    service.search(arena, query, limit, &hits) catch return &.{};
    return itemsFromFileHits(ui, arena, hits.items);
}

/// A row per file hit. Everything a row shows is copied into `arena`.
fn itemsFromFileHits(ui: *Ui, arena: std.mem.Allocator, hits: []const index.Live.Hit) []Item {
    var out: std.ArrayList(Item) = .empty;
    for (hits) |hit| {
        const path = arena.dupeSentinel(u8, hit.path, 0) catch continue;
        const slash = std.mem.findScalarLast(u8, hit.path, '/') orelse 0;
        const where = labels.homeRelative(arena, folderOf(hit.path, slash));
        out.append(arena, .{
            .key = arena.print(file_key_prefix ++ "{s}", .{hit.path}) catch "",
            .title = labels.displayText(arena, hit.path[slash + 1 ..]),
            .subtitle = where,
            .icon = fileIcon(ui, path, hit.is_dir),
            .action = .{ .file = .{ .path = path, .is_dir = hit.is_dir } },
            .score = hit.score,
        }) catch break;
    }
    return out.items;
}

/// A file result arrived from the worker (on the GTK main loop).
pub fn onFileResult(result: *FileSearch.Result, context: ?*anyopaque) void {
    const ui: *Ui = @ptrCast(@alignCast(context.?));
    if (!ui.file_query.current(result)) {
        result.destroy(ui.gpa);
        return;
    }
    if (result.err) |err| log.warn("file search for \"{s}\": {t}", .{ result.query, err });
    // The rows copy what they show (`itemsFromFileHits`): nothing points
    // into the answer replaced.
    if (ui.file_query.take(result)) |replaced| {
        if (ui.file_query.shown == replaced) ui.file_query.shown = null;
        replaced.destroy(ui.gpa);
    }
    switch (ui.view) {
        .files => {
            ui.refresh();
            // Latency from the keystroke that asked, not from this rebuild.
            if (stats.pending) |*pending_stats| {
                pending_stats.start_ns = result.start_ns;
                pending_stats.search_ns = result.search_ns;
            }
        },
        .root => {
            // The other results are on screen already, maybe one of them
            // selected since: the files join them, the selection stays. With
            // the action panel open on a row they wait for the next
            // keystroke (a rebuild closes it).
            if (ui.panel.isOpen()) return;
            ui.keepView();
            ui.refresh();
        },
        else => {},
    }
}

/// Forgets the file requests in flight and the last answer: the next file
/// search goes to the index again.
pub fn forgetFileQuery(ui: *Ui) void {
    if (ui.file_query.forget()) |latest| latest.destroy(ui.gpa);
}

/// A file's item key is this and its path; lumen.icons names file types
/// with it too: this and "folder", or this and an extension. An extension
/// is looked up only when it is this short, dot included (a dot late in a
/// long name does not start an extension).
const file_key_prefix = "file:";
const extension_bytes_max = 16;

/// Icon for a file's type, guessed from its name (no I/O): the theme's
/// icon for media (`file_badge.isMedia`), else the logo or extension badge
/// for code and text, else the theme's icon.
pub fn fileIcon(ui: *Ui, path: [:0]const u8, is_directory: bool) item_mod.Icon {
    if (is_directory) {
        if (config.keyIcon(ui, file_key_prefix ++ "folder")) |icon| return icon;
    } else {
        const slash = std.mem.findScalarLast(u8, path, '/');
        const name = if (slash) |slash_index| path[slash_index + 1 ..] else path;
        // lumen.icons { ["file:pdf"] = ... }, by extension.
        const dot = std.mem.findScalarLast(u8, name, '.');
        if (dot != null and name.len - dot.? <= extension_bytes_max) {
            var key_bytes: [file_key_prefix.len + extension_bytes_max]u8 = undefined;
            const extension = name[dot.? + 1 ..];
            const key = std.mem.print(&key_bytes, file_key_prefix ++ "{s}", .{extension}) catch "";
            const key_lower = std.ascii.lowerString(key_bytes[0..key.len], key);
            if (config.keyIcon(ui, key_lower)) |icon| return icon;
        }
        const guessed_type = glib.gio.guessContentType(path);
        defer if (guessed_type) |type_name| type_name.deinit();
        const content_type: [:0]const u8 = if (guessed_type) |type_name|
            type_name.slice()
        else
            labels.mime_unknown;
        // Pictures, sounds and videos by their type, whatever the extension:
        // a list of extensions left most with a grey badge (MYP-583).
        if (!core.file_badge.isMedia(content_type, name)) {
            if (fileBadge(ui, name)) |icon| return icon;
        }
        return .{ .gicon = typeIcon(content_type.ptr) orelse return .none };
    }
    return .{ .gicon = typeIcon("inode/directory") orelse return .none };
}

/// The logo or extension badge of a code or text file's `name`.
fn fileBadge(ui: *Ui, name: []const u8) ?item_mod.Icon {
    if (core.file_badge.logoOf(name)) |logo| return .{ .logo = logo };
    var badge_text: [4]u8 = undefined;
    const badge = core.file_badge.of(name, &badge_text) orelse return null;
    const text = ui.query_arena.allocator().dupeSentinel(u8, badge.text, 0) catch return .none;
    return .{ .badge = .{ .text = text, .color = badge.color } };
}

/// One GIcon per content type, kept for good (a few dozen): the files view
/// made a new one for every row of every keystroke.
var type_icons: std.StringHashMapUnmanaged(glib.Icon) = .empty;

fn typeIcon(content_type: [*:0]const u8) ?glib.Icon {
    const key = std.mem.span(content_type);
    if (type_icons.get(key)) |icon| return icon;
    const owned_icon = glib.OwnedIcon.forContentType(content_type);
    const gpa = std.heap.c_allocator;
    const owned = gpa.dupe(u8, key) catch {
        owned_icon.unref();
        return null;
    };
    type_icons.put(gpa, owned, owned_icon.icon) catch {
        gpa.free(owned);
        owned_icon.unref();
        return null;
    };
    return owned_icon.icon;
}

/// The folder of `path`, whose last '/' is at `slash`: "/" for a file at
/// the root, not an empty string.
fn folderOf(path: []const u8, slash: usize) []const u8 {
    return if (slash == 0) "/" else path[0..slash];
}

/// The files view's empty row with nothing typed.
pub fn filesHint(ui: *Ui, arena: std.mem.Allocator) [:0]const u8 {
    const service = ui.files orelse return "File index unavailable";
    const status = service.status();
    if (status.entries == 0) return "Indexing your files...";
    var count_bytes: [32]u8 = undefined;
    const count_text = core.calc.formatDisplay(&count_bytes, @floatFromInt(status.entries));
    return arena.printSentinel("Type to search {s} files", .{count_text}, 0) catch "";
}

test "a file at the root is in \"/\"" {
    try std.testing.expectEqualStrings("/", folderOf("/vmlinuz", 0));
    try std.testing.expectEqualStrings("/home/u", folderOf("/home/u/a.txt", 7));
}
