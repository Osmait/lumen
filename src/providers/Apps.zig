//! Installed applications, from the .desktop files GIO knows about.

const std = @import("std");
const c = @import("c");
const Item = @import("../item.zig").Item;

/// The app list. Main thread only (GIO).
const Apps = @This();

const log = std.log.scoped(.apps);

gpa: std.mem.Allocator,
arena: std.heap.ArenaAllocator,
list: ?*c.GList = null,
items: []Item = &.{},
/// Lists replaced by `reload` that views may still point into (their items'
/// strings, GAppInfo and GIcon pointers): freed by `dropStale` once every
/// view's items were built again.
stale: std.ArrayList(Generation) = .empty,

const Generation = struct { arena: std.heap.ArenaAllocator, list: ?*c.GList };

pub fn init(gpa: std.mem.Allocator) Apps {
    return .{ .gpa = gpa, .arena = .init(gpa) };
}

pub fn deinit(self: *Apps) void {
    self.dropStale();
    self.stale.deinit(self.gpa);
    if (self.list) |list| c.g_list_free_full(list, &c.g_object_unref);
    self.arena.deinit();
    self.* = undefined;
}

/// Frees the lists `reload` replaced; call once nothing points into them.
pub fn dropStale(self: *Apps) void {
    for (self.stale.items) |*generation| {
        if (generation.list) |list| c.g_list_free_full(list, &c.g_object_unref);
        generation.arena.deinit();
    }
    self.stale.clearRetainingCapacity();
}

/// Reads the installed apps again. Earlier `items` and the GAppInfo
/// pointers in them stay valid until `dropStale`. On OOM while saving the
/// previous generation, aborts the reload and keeps existing `list`/`items`
/// intact so active views never hold dangling pointers.
pub fn reload(self: *Apps) void {
    if (self.list != null or self.items.len > 0) {
        self.stale.append(self.gpa, .{ .arena = self.arena, .list = self.list }) catch |err| {
            log.warn("reloading apps skipped: {t}", .{err});
            return;
        };
        self.arena = .init(self.gpa);
    }
    self.list = c.g_app_info_get_all();
    const arena = self.arena.allocator();

    var items: std.ArrayList(Item) = .empty;
    var dropped: usize = 0;
    defer if (dropped > 0) log.warn("{d} apps left out: out of memory", .{dropped});
    var node = self.list;
    while (node) |list_node| : (node = list_node.next) {
        const app_info: *c.GAppInfo = @ptrCast(@alignCast(list_node.data));
        if (c.g_app_info_should_show(app_info) == 0) continue;
        const item = (itemOf(arena, app_info) catch {
            dropped += 1;
            continue;
        }) orelse continue;
        items.append(arena, item) catch {
            dropped += 1;
            continue;
        };
    }
    self.items = items.toOwnedSlice(arena) catch items.items;
}

/// The row for `app_info`, its strings in `arena`; null for an app without an
/// id or a name.
fn itemOf(arena: std.mem.Allocator, app_info: *c.GAppInfo) std.mem.Allocator.Error!?Item {
    const id = std.mem.span(c.g_app_info_get_id(app_info) orelse return null);
    const name = std.mem.span(c.g_app_info_get_display_name(app_info) orelse return null);
    const desktop_app_info = asDesktop(app_info);
    var generic_name: [:0]const u8 = "";
    if (desktop_app_info) |desktop| {
        if (c.g_desktop_app_info_get_generic_name(desktop)) |generic_name_terminated| {
            generic_name = std.mem.span(generic_name_terminated);
        }
    }
    return .{
        .key = try arena.print("app:{s}", .{id}),
        .title = name,
        .subtitle = generic_name,
        .accessory = "Application",
        .icon = if (c.g_app_info_get_icon(app_info)) |icon| .{ .gicon = icon } else .none,
        .keywords = try keywords(arena, desktop_app_info, app_info),
        .action = .{ .app = app_info },
    };
}

/// Icon of the app that owns windows of `class` (Hyprland's class is the
/// Wayland app_id: usually the desktop id or its StartupWMClass).
pub fn iconForClass(self: *const Apps, class: []const u8) ?*c.GIcon {
    if (class.len == 0) return null;
    for (self.items) |item| {
        const app_info = item.action.app;
        if (asDesktop(app_info)) |desktop_app_info| {
            if (c.g_desktop_app_info_get_startup_wm_class(desktop_app_info)) |wm_class| {
                if (std.ascii.eqlIgnoreCase(std.mem.span(wm_class), class)) return iconOf(item);
            }
        }
        const id = std.mem.span(c.g_app_info_get_id(app_info) orelse continue);
        const suffix = ".desktop";
        const stem = if (std.mem.endsWith(u8, id, suffix)) id[0 .. id.len - suffix.len] else id;
        if (std.ascii.eqlIgnoreCase(stem, class)) return iconOf(item);
        // Reverse-DNS ids: org.mozilla.firefox vs class "firefox".
        if (std.mem.findScalarLast(u8, stem, '.')) |dot| {
            if (std.ascii.eqlIgnoreCase(stem[dot + 1 ..], class)) return iconOf(item);
        }
    }
    return null;
}

/// `app_info` as the GDesktopAppInfo it is, or null when it is another
/// kind: g_app_info_get_all gives those on Linux, but GAppInfo is only an
/// interface, so the type is checked before the cast, not assumed.
pub fn asDesktop(app_info: *c.GAppInfo) ?*c.GDesktopAppInfo {
    const desktop_type = c.g_desktop_app_info_get_type();
    if (c.g_type_check_instance_is_a(app_info, desktop_type) == 0) return null;
    return @ptrCast(app_info);
}

fn iconOf(item: Item) ?*c.GIcon {
    return switch (item.icon) {
        .gicon => |gicon| gicon,
        else => null,
    };
}

/// Keywords and the executable's name, space separated, in `arena`.
fn keywords(
    arena: std.mem.Allocator,
    desktop_app_info: ?*c.GDesktopAppInfo,
    app_info: *c.GAppInfo,
) std.mem.Allocator.Error![]const u8 {
    var joined: std.ArrayList(u8) = .empty;
    const app_keywords = if (desktop_app_info) |desktop|
        c.g_desktop_app_info_get_keywords(desktop)
    else
        null;
    if (app_keywords) |keywords_terminated| {
        var keyword_index: usize = 0;
        while (keywords_terminated[keyword_index]) |keyword| : (keyword_index += 1) {
            try joined.appendSlice(arena, std.mem.span(keyword));
            try joined.append(arena, ' ');
        }
    }
    if (c.g_app_info_get_executable(app_info)) |executable_terminated| {
        const executable = std.mem.span(executable_terminated);
        const slash = std.mem.findScalarLast(u8, executable, '/');
        const base = if (slash) |slash_index| executable[slash_index + 1 ..] else executable;
        try joined.appendSlice(arena, base);
    }
    return joined.items;
}

test "reload keeps previous items intact when stale.append fails with OOM" {
    const testing = std.testing;
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    const gpa = failing.allocator();
    var apps = Apps.init(gpa);
    defer apps.deinit();

    const key = try apps.arena.allocator().dupe(u8, "app:example.desktop");
    const items = try apps.arena.allocator().alloc(Item, 1);
    items[0] = .{
        .key = key,
        .title = "Example",
        .action = .calc,
    };
    apps.items = items;

    // Force the very next allocation (stale.append) to fail with OutOfMemory.
    failing.fail_index = failing.alloc_index;
    apps.reload();

    try testing.expectEqual(@as(usize, 1), apps.items.len);
    try testing.expectEqualStrings("app:example.desktop", apps.items[0].key);
}
