//! GDK4 display, monitor, surface, texture and pixbuf wrappers.

const std = @import("std");
const c = @import("c");
const glib = @import("glib");

pub const ModifierType = glib.keys.ModifierType;

pub const Rectangle = extern struct {
    x: c_int,
    y: c_int,
    width: c_int,
    height: c_int,
};

comptime {
    std.debug.assert(@sizeOf(Rectangle) == @sizeOf(c.GdkRectangle));
}

pub const MemoryFormat = enum(c_int) {
    r8g8b8a8 = c.GDK_MEMORY_R8G8B8A8,
};

pub const Surface = opaque {};
pub const FrameClock = opaque {};

pub const Monitor = opaque {
    pub fn connector(self: *Monitor) ?[:0]const u8 {
        const ptr = c.gdk_monitor_get_connector(@ptrCast(self)) orelse return null;
        return std.mem.span(ptr);
    }

    pub fn geometry(self: *Monitor) Rectangle {
        var rect: c.GdkRectangle = undefined;
        c.gdk_monitor_get_geometry(@ptrCast(self), &rect);
        return .{
            .x = rect.x,
            .y = rect.y,
            .width = rect.width,
            .height = rect.height,
        };
    }

    pub fn ref(self: *Monitor) *Monitor {
        return glib.object.ref(self);
    }

    pub fn unref(self: *Monitor) void {
        glib.object.unref(self);
    }
};

pub const Display = opaque {
    pub fn default() ?*Display {
        return @ptrCast(c.gdk_display_get_default() orelse return null);
    }

    pub fn monitors(self: *Display) *glib.ListModel {
        return @ptrCast(c.gdk_display_get_monitors(@ptrCast(self)));
    }

    pub fn monitorAtSurface(self: *Display, surface: *Surface) ?*Monitor {
        return @ptrCast(c.gdk_display_get_monitor_at_surface(@ptrCast(self), @ptrCast(surface)) orelse return null);
    }

    pub fn translateKey(
        self: *Display,
        keycode: c_uint,
        state: ModifierType,
        group: c_int,
    ) ?c_uint {
        var keyval: c_uint = 0;
        if (c.gdk_display_translate_key(@ptrCast(self), keycode, state, group, &keyval, null, null, null) == 0) {
            return null;
        }
        return keyval;
    }

    pub fn addStyleProvider(self: *Display, provider: anytype, priority: c_uint) void {
        c.gtk_style_context_add_provider_for_display(@ptrCast(self), @ptrCast(provider), priority);
    }

    pub fn removeStyleProvider(self: *Display, provider: anytype) void {
        c.gtk_style_context_remove_provider_for_display(@ptrCast(self), @ptrCast(provider));
    }

    pub fn flush(self: *Display) void {
        c.gdk_display_flush(@ptrCast(self));
    }
};

pub const Pixbuf = opaque {
    pub fn fromStreamAtScale(
        stream: glib.InputStream,
        width: c_int,
        height: c_int,
        preserve_aspect: bool,
    ) ?*Pixbuf {
        return @ptrCast(c.gdk_pixbuf_new_from_stream_at_scale(
            stream.raw(),
            width,
            height,
            @intFromBool(preserve_aspect),
            null,
            null,
        ) orelse return null);
    }

    pub fn applyEmbeddedOrientation(self: *Pixbuf) ?*Pixbuf {
        return @ptrCast(c.gdk_pixbuf_apply_embedded_orientation(@ptrCast(self)) orelse return null);
    }

    /// Whether the decoder found an EXIF orientation that turns the image a
    /// quarter (5 to 8): `applyEmbeddedOrientation` swaps its sides.
    pub fn orientationSwapsSides(self: *Pixbuf) bool {
        const option = c.gdk_pixbuf_get_option(@ptrCast(self), "orientation") orelse return false;
        const orientation = std.mem.span(option);
        if (orientation.len != 1) return false;
        return orientation[0] >= '5' and orientation[0] <= '8';
    }

    /// Width and height, in pixels.
    pub fn size(self: *Pixbuf) [2]c_int {
        return .{ c.gdk_pixbuf_get_width(@ptrCast(self)), c.gdk_pixbuf_get_height(@ptrCast(self)) };
    }

    pub fn unref(self: *Pixbuf) void {
        glib.object.unref(self);
    }
};

pub const Texture = opaque {
    pub fn fromBytes(bytes: *glib.Bytes) ?*Texture {
        return @ptrCast(c.gdk_texture_new_from_bytes(bytes.raw(), null) orelse return null);
    }

    pub fn fromMemory(
        width: c_int,
        height: c_int,
        format: MemoryFormat,
        bytes: *glib.Bytes,
        stride: usize,
    ) *Texture {
        return @ptrCast(c.gdk_memory_texture_new(
            width,
            height,
            @backingInt(format),
            bytes.raw(),
            stride,
        ));
    }

    pub fn fromPixbuf(pixbuf: *Pixbuf) *Texture {
        return @ptrCast(c.gdk_texture_new_for_pixbuf(@ptrCast(pixbuf)));
    }

    pub fn unref(self: *Texture) void {
        glib.object.unref(self);
    }
};
