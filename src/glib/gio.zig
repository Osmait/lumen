//! GIO wrappers: AppInfo, DesktopAppInfo, icons, files and URI helpers.

const std = @import("std");
const c = @import("c");
const errors = @import("error.zig");
const OwnedString = errors.OwnedString;

/// A GIcon borrowed from what holds it (an `AppInfo`, an `OwnedIcon`): valid
/// while its holder is, and never unreffed through this handle (GIO's
/// "transfer none").
pub const Icon = struct {
    ptr: *c.GIcon,

    pub fn raw(self: Icon) *c.GIcon {
        return self.ptr;
    }
};

/// A GIcon reference the caller owns and drops with `unref` (GIO's
/// "transfer full").
pub const OwnedIcon = struct {
    icon: Icon,

    pub fn forContentType(content_type: [*:0]const u8) OwnedIcon {
        return .{ .icon = .{ .ptr = c.g_content_type_get_icon(content_type) } };
    }

    pub fn unref(self: OwnedIcon) void {
        c.g_object_unref(self.icon.ptr);
    }
};

pub const LaunchContext = struct {
    ptr: *c.GAppLaunchContext,

    /// Launch context for the default display; null before a display is open.
    pub fn forDefaultDisplay() ?LaunchContext {
        const display = c.gdk_display_get_default() orelse return null;
        return .{ .ptr = @ptrCast(c.gdk_display_get_app_launch_context(display)) };
    }

    pub fn unref(self: LaunchContext) void {
        c.g_object_unref(self.ptr);
    }
};

pub const DesktopAppInfo = struct {
    ptr: *c.GDesktopAppInfo,

    pub fn byId(app_id: [:0]const u8) ?DesktopAppInfo {
        return .{ .ptr = c.g_desktop_app_info_new(app_id) orelse return null };
    }

    pub fn asAppInfo(self: DesktopAppInfo) AppInfo {
        return .{ .ptr = @ptrCast(self.ptr) };
    }

    pub fn genericName(self: DesktopAppInfo) ?[:0]const u8 {
        return std.mem.span(c.g_desktop_app_info_get_generic_name(self.ptr) orelse return null);
    }

    pub fn startupWmClass(self: DesktopAppInfo) ?[:0]const u8 {
        return std.mem.span(c.g_desktop_app_info_get_startup_wm_class(self.ptr) orelse return null);
    }

    pub fn filename(self: DesktopAppInfo) ?[:0]const u8 {
        return std.mem.span(c.g_desktop_app_info_get_filename(self.ptr) orelse return null);
    }

    pub fn keywords(self: DesktopAppInfo) ?[*]const ?[*:0]const u8 {
        return c.g_desktop_app_info_get_keywords(self.ptr);
    }

    pub fn unref(self: DesktopAppInfo) void {
        c.g_object_unref(self.ptr);
    }
};

pub const AppInfo = struct {
    ptr: *c.GAppInfo,

    pub fn defaultForType(mime: [*:0]const u8, must_support_uris: bool) ?AppInfo {
        return .{ .ptr = c.g_app_info_get_default_for_type(mime, @intFromBool(must_support_uris)) orelse return null };
    }

    pub fn unref(self: AppInfo) void {
        c.g_object_unref(self.ptr);
    }

    pub fn shouldShow(self: AppInfo) bool {
        return c.g_app_info_should_show(self.ptr) != 0;
    }

    pub fn id(self: AppInfo) ?[:0]const u8 {
        return std.mem.span(c.g_app_info_get_id(self.ptr) orelse return null);
    }

    pub fn displayName(self: AppInfo) ?[:0]const u8 {
        return std.mem.span(c.g_app_info_get_display_name(self.ptr) orelse return null);
    }

    pub fn executable(self: AppInfo) ?[:0]const u8 {
        return std.mem.span(c.g_app_info_get_executable(self.ptr) orelse return null);
    }

    /// Borrowed: owned by `self`.
    pub fn icon(self: AppInfo) ?Icon {
        return .{ .ptr = c.g_app_info_get_icon(self.ptr) orelse return null };
    }

    /// Checks GObject runtime type before casting, because GAppInfo is an
    /// interface rather than a GDesktopAppInfo subclass guarantee.
    pub fn asDesktop(self: AppInfo) ?DesktopAppInfo {
        const desktop_type = c.g_desktop_app_info_get_type();
        if (c.g_type_check_instance_is_a(self.ptr, desktop_type) == 0) return null;
        return .{ .ptr = @ptrCast(self.ptr) };
    }

    pub fn launch(
        self: AppInfo,
        ctx: LaunchContext,
        comptime log_scope: @TypeOf(.enum_literal),
    ) bool {
        var err: ?*c.GError = null;
        if (c.g_app_info_launch(self.ptr, null, ctx.ptr, &err) == 0) {
            errors.warnError(log_scope, err, "launch", .{});
            return false;
        }
        return true;
    }

    pub fn launchUri(
        self: AppInfo,
        uri: [*:0]const u8,
        ctx: LaunchContext,
        comptime log_scope: @TypeOf(.enum_literal),
        app_id: []const u8,
    ) bool {
        const uris = c.g_list_append(null, @ptrCast(@constCast(uri)));
        defer c.g_list_free(uris);
        var err: ?*c.GError = null;
        if (c.g_app_info_launch_uris(self.ptr, uris, ctx.ptr, &err) == 0) {
            errors.warnError(log_scope, err, "open with {s}", .{app_id});
            return false;
        }
        return true;
    }
};

pub const AppList = struct {
    ptr: ?*c.GList = null,

    pub const Iterator = struct {
        node: ?*c.GList,

        pub fn next(self: *Iterator) ?AppInfo {
            const current = self.node orelse return null;
            self.node = current.next;
            return .{ .ptr = @ptrCast(@alignCast(current.data)) };
        }
    };

    pub fn all() AppList {
        return .{ .ptr = c.g_app_info_get_all() };
    }

    pub fn allForType(mime: [*:0]const u8) AppList {
        return .{ .ptr = c.g_app_info_get_all_for_type(mime) };
    }

    pub fn isEmpty(self: AppList) bool {
        return self.ptr == null;
    }

    pub fn iterator(self: AppList) Iterator {
        return .{ .node = self.ptr };
    }

    pub fn deinit(self: *AppList) void {
        if (self.ptr) |list| c.g_list_free_full(list, &c.g_object_unref);
        self.ptr = null;
    }
};

pub fn guessContentType(path: [:0]const u8) ?OwnedString {
    return .{ .ptr = c.g_content_type_guess(path.ptr, null, 0, null) orelse return null };
}

pub fn guessContentTypeBytes(data: []const u8) ?OwnedString {
    return .{ .ptr = c.g_content_type_guess(null, data.ptr, data.len, null) orelse return null };
}

pub fn contentTypeDescription(content_type: [*:0]const u8) ?OwnedString {
    return .{ .ptr = c.g_content_type_get_description(content_type) orelse return null };
}

pub fn contentTypeIsA(content_type: [*:0]const u8, supertype: [*:0]const u8) bool {
    return c.g_content_type_is_a(content_type, supertype) != 0;
}

pub fn readLink(path: [*:0]const u8) ?OwnedString {
    return .{ .ptr = c.g_file_read_link(path, null) orelse return null };
}

pub fn mkdirWithParents(path: [*:0]const u8, mode: c_int) bool {
    return c.g_mkdir_with_parents(path, mode) == 0;
}

pub fn buildFilename2(first: [*:0]const u8, second: [*:0]const u8) OwnedString {
    const end: ?*const anyopaque = null;
    return .{ .ptr = c.g_build_filename(first, second, end) };
}

pub const Dir = struct {
    ptr: *c.GDir,

    pub fn open(path: [*:0]const u8) ?Dir {
        return .{ .ptr = c.g_dir_open(path, 0, null) orelse return null };
    }

    pub fn nextName(self: Dir) ?[:0]const u8 {
        const name = c.g_dir_read_name(self.ptr) orelse return null;
        return std.mem.span(name);
    }

    pub fn close(self: Dir) void {
        c.g_dir_close(self.ptr);
    }
};

pub fn filenameToUri(path: [:0]const u8) ?OwnedString {
    return .{ .ptr = c.g_filename_to_uri(path.ptr, null, null) orelse return null };
}

pub fn launchDefaultForUri(
    uri: [:0]const u8,
    comptime log_scope: @TypeOf(.enum_literal),
    label: []const u8,
) bool {
    const launch_context = LaunchContext.forDefaultDisplay() orelse return false;
    defer launch_context.unref();
    var err: ?*c.GError = null;
    if (c.g_app_info_launch_default_for_uri(uri.ptr, launch_context.ptr, &err) == 0) {
        errors.warnError(log_scope, err, "open {s}", .{label});
        return false;
    }
    return true;
}

pub const File = struct {
    ptr: *c.GFile,

    pub fn forPath(path: [:0]const u8) File {
        return .{ .ptr = c.g_file_new_for_path(path.ptr) };
    }

    pub fn deinit(self: File) void {
        c.g_object_unref(self.ptr);
    }

    pub fn trash(
        self: File,
        comptime log_scope: @TypeOf(.enum_literal),
        path: []const u8,
    ) bool {
        var err: ?*c.GError = null;
        if (c.g_file_trash(self.ptr, null, &err) == 0) {
            errors.warnError(log_scope, err, "trash {s}", .{path});
            return false;
        }
        return true;
    }
};
