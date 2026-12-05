//! The GTK pieces rows are made of: boxes, labels, icons, result rows.

const std = @import("std");
const assert = std.debug.assert;
const glib = @import("glib");
const gtk = @import("gtk");
const core = @import("core");
const item_mod = @import("../item.zig");
const Item = item_mod.Item;
const logos = @import("logos.zig");
const themes = @import("themes.zig");
const labels = @import("labels.zig");
const os = @import("os");
const pictures = @import("pictures.zig");
const layout_mod = @import("../layout.zig");

/// A small picture of a theme: its background, two lines of text and an
/// accent dot. Each set of colours is drawn once and cached, init.lua's
/// themes included, until the cache is full.
pub fn swatchTexture(background: u24, foreground: u24, accent: u24) ?*gtk.gdk.Texture {
    const Cache = struct {
        var ring: TextureRing(swatch.cache_entries, u72) = .{};
    };
    const colors = (@as(u72, background) << 48) | (@as(u72, foreground) << 24) | accent;
    if (Cache.ring.get(colors)) |texture| return texture;
    const side_px = swatch.size_px;
    var pixels: [side_px * side_px * swatch.bytes_per_pixel]u8 = undefined;
    const radius = swatch.corner_radius_px;
    for (0..side_px) |y| for (0..side_px) |x| {
        const center_x: f32 = @as(f32, @floatFromInt(x)) + 0.5;
        const center_y: f32 = @as(f32, @floatFromInt(y)) + 0.5;
        // Rounded square: distance outside the inner rectangle.
        const outside_x = @max(@max(radius - center_x, center_x - (side_px - radius)), 0);
        const outside_y = @max(@max(radius - center_y, center_y - (side_px - radius)), 0);
        const distance = @sqrt(outside_x * outside_x + outside_y * outside_y);
        const coverage = std.math.clamp(radius - distance + 0.5, 0, 1);
        const edge = distance > radius - swatch.outline_px;
        var color = background;
        for (swatch.line_tops_px, swatch.line_rights_px) |top, right| {
            const on_line = y >= top and y < top + swatch.line_height_px and
                x >= swatch.line_left_px and x < right;
            if (on_line) color = foreground;
        }
        const dot_x = center_x - swatch.dot_center_x_px;
        const dot_y = center_y - swatch.dot_center_y_px;
        if (dot_x * dot_x + dot_y * dot_y <= swatch.dot_radius_px * swatch.dot_radius_px) {
            color = accent;
        }
        const offset = (y * side_px + x) * swatch.bytes_per_pixel;
        pixels[offset] = @intCast(color >> 16);
        pixels[offset + 1] = @intCast((color >> 8) & 0xff);
        pixels[offset + 2] = @intCast(color & 0xff);
        // A faint outline so dark swatches show on a dark window: three
        // quarters of the colour and a quarter of mid grey.
        if (edge) {
            for (pixels[offset..][0..3]) |*channel| {
                channel.* = @intCast((@as(u16, channel.*) * 3 + 128) / 4);
            }
        }
        pixels[offset + 3] = @intFromFloat(coverage * 255);
    };
    const bytes = glib.Bytes.new(&pixels);
    defer bytes.unref();
    const stride = side_px * swatch.bytes_per_pixel;
    const texture = gtk.gdk.Texture.fromMemory(side_px, side_px, .r8g8b8a8, bytes, stride);
    Cache.ring.put(colors, texture);
    return texture;
}

/// The theme swatch's drawing, in px of its square: two lines of "text" in
/// the foreground colour and an accent dot on the background.
const swatch = struct {
    const size_px = 44;
    const bytes_per_pixel = 4;
    const corner_radius_px: f32 = 10;
    const outline_px: f32 = 1.5;
    const line_left_px = 9;
    const line_height_px = 4;
    const line_tops_px = [_]usize{ 12, 20 };
    /// Where each line ends: the second is shorter, like a last line.
    const line_rights_px = [_]usize{ 31, 23 };
    const dot_center_x_px: f32 = 30;
    const dot_center_y_px: f32 = 31;
    const dot_radius_px: f32 = 6;
    /// Swatches kept: every built-in theme and a good number of init.lua's.
    const cache_entries = 64;

    comptime {
        std.debug.assert(line_tops_px.len == line_rights_px.len);
        for (line_rights_px) |right| std.debug.assert(right < size_px);
        std.debug.assert(dot_center_x_px + dot_radius_px < size_px);
    }
};

/// CSS classes style.css styles and more than one file sets.
pub const css_class = struct {
    /// A key or key combination shown as a chip ("Ctrl K", "↵").
    pub const keys = "kbd";
    /// A destructive action waiting for its second Enter.
    pub const warn = "warn";
    /// An application's icon (its own shadow and size).
    pub const app_icon = "app-icon";
};

/// Icons decoded from files, and grid pictures, kept for the next build:
/// the same few show again and again.
/// More than the rows a list shows (dmenu's 500 unfiltered): a ring
/// smaller than one build's icons replaced every one of them, in order, and
/// never served a single one.
const file_icon_cache_entries = 512;
const grid_picture_cache_entries = 128;
/// A row's title and subtitle ask GTK for at most this many characters of
/// width. The layer surface grows to its content's natural width, so an
/// unbounded label would widen the whole window for one long title.
const row_text_width_chars_max = 60;
/// A grid cell's picture is this wide for each 5 of its height (8:5).
const grid_picture_width_parts = 8;
const grid_picture_height_parts = 5;
/// A cell without a picture shows its icon at half the cell's width, up to
/// this; and keeps at most this much height for it.
const grid_icon_px_max = 56;
const grid_icon_height_px_max = 64;

/// Textures by key, the oldest replaced once full (widgets showing one keep
/// their own reference). A key can map to null: known not to load. Main
/// thread.
fn TextureRing(comptime capacity: usize, comptime Key: type) type {
    return struct {
        keys: [capacity]Key = undefined,
        textures: [capacity]?*gtk.gdk.Texture = @splat(null),
        count: usize = 0,
        /// Next slot to reuse once full.
        next: usize = 0,

        const Ring = @This();

        /// Null: not in the ring; null inside: known not to load.
        fn get(ring: *const Ring, key: Key) ??*gtk.gdk.Texture {
            for (ring.keys[0..ring.count], ring.textures[0..ring.count]) |slot_key, texture| {
                if (slot_key == key) return texture;
            }
            return null;
        }

        /// Takes `texture`'s reference. A key already in the ring gets the
        /// new texture in its slot: a second slot for it would only push out
        /// another key and leave a stale copy behind.
        fn put(ring: *Ring, key: Key, texture: ?*gtk.gdk.Texture) void {
            assert(ring.count <= capacity);
            for (ring.keys[0..ring.count], ring.textures[0..ring.count]) |slot_key, *slot_texture| {
                if (slot_key != key) continue;
                if (slot_texture.*) |old| old.unref();
                slot_texture.* = texture;
                return;
            }
            const slot = if (ring.count < capacity) ring.count else ring.next;
            if (ring.count < capacity) {
                ring.count += 1;
            } else {
                ring.next = (ring.next + 1) % capacity;
            }
            if (ring.textures[slot]) |old| old.unref();
            ring.keys[slot] = key;
            ring.textures[slot] = texture;
        }
    };
}

/// A key for what `path` holds now, decoded at that size: an edited file gets
/// a new one (mtime to the nanosecond, size, inode). Null when it is gone,
/// or on a mount whose stat can hang (`SlowMounts`): stated here, on the GTK
/// thread, a picture on a stalled NFS share froze the window (MYP-446).
fn fileKey(path: [*:0]const u8, width_px: c_int, height_px: c_int) ?u64 {
    if (SlowMounts.holds(std.mem.span(path))) return null;
    const stamp = os.Stamp.of(path);
    if (stamp.eql(.none)) return null;
    var hash: std.hash.Wyhash = .init(0);
    hash.update(std.mem.span(path));
    const parts = [_]i64{
        stamp.mtime_s,
        stamp.mtime_subsecond_ns,
        @bitCast(stamp.size),
        @bitCast(stamp.inode),
        width_px,
        height_px,
    };
    hash.update(std.mem.asBytes(&parts));
    return hash.final();
}

/// Mounts whose file system can hang a stat or a read (`os.mountsIn` +
/// `os.reachesMount`, MYP-767): a row's icon or a grid picture there — or a
/// symlink targeting it — is not stat'ed or decoded, as the detail pane does
/// not preview a file there. Read again once older than `max_age_ns`, at most
/// once per build. Main thread.
const SlowMounts = struct {
    var mounts: []os.Mount = &.{};
    var read_ns: ?u64 = null;

    /// Mounts come and go: a share mounted after the window opened counts
    /// from the next build this much later.
    const max_age_ns = 2 * std.time.ns_per_s;

    fn holds(path: []const u8) bool {
        refresh();
        return holdsWith(path, mounts, glib.env.homeDir());
    }

    fn holdsWith(path: []const u8, current_mounts: []const os.Mount, home: []const u8) bool {
        return os.reachesMount(path, current_mounts, home);
    }

    fn refresh() void {
        const now_ns = os.monotonicNs();
        if (read_ns) |at_ns| if (now_ns -| at_ns < max_age_ns) return;
        read_ns = now_ns;
        // Out of memory: the last list read stays.
        const mountinfo = os.readMountinfo(std.heap.c_allocator) catch return;
        defer std.heap.c_allocator.free(mountinfo);
        const fresh = os.mountsIn(std.heap.c_allocator, mountinfo, "/") catch return;
        os.freeMounts(std.heap.c_allocator, mounts);
        mounts = fresh;
    }
};

/// How result rows look, from the Density setting and lumen.layout. Ui
/// keeps one (applyLayout, applyStructure, scanIconDir fill it) and hands
/// it to the row builders.
pub const RowLook = struct {
    gpa: std.mem.Allocator = std.heap.c_allocator,
    /// Icon size, from the Density setting.
    icon_px: c_int = themes.densitySizes(.default).icon_px,
    /// Icons replaced by name: ~/.config/lumen/icons/<name>.svg (or .png)
    /// is used wherever the icon <name> would be. Name to path, both in
    /// Ui.icon_arena.
    renamed: std.StringHashMapUnmanaged([:0]const u8) = .empty,
    /// What rows show.
    show: layout_mod.Show = .{},
    /// Subtitles after titles on the same line (rows = "inline").
    rows_inline: bool = false,
    /// A row's parts in order.
    parts: layout_mod.Parts(layout_mod.RowPart) = .{},
};

/// Image files as row icons, decoded at twice their size (sharp on HiDPI)
/// on the pictures worker (`pictures.icon_lane`) and kept until the file
/// changes. Decoded on the UI thread, a picker of wallpapers read and
/// decoded every one of its rows' files on every keystroke.
const RowIcons = struct {
    var ring: TextureRing(file_icon_cache_entries, u64) = .{};

    /// A row's icon waiting for its picture; its widgets are referenced
    /// until then.
    const Wait = struct {
        gpa: std.mem.Allocator,
        key: u64,
        size_px: c_int,
        holder: *gtk.Box,
        placeholder: *gtk.Widget,
    };

    /// The icon for the image at `path`: from the ring, or a placeholder in
    /// a box that the picture replaces once decoded.
    fn widget(look: *const RowLook, path: [:0]const u8, size_px: c_int) *gtk.Widget {
        const decode_px = size_px * 2;
        const key = fileKey(
            path.ptr,
            decode_px,
            decode_px,
        ) orelse return iconWidget(look, .none, size_px);
        if (ring.get(key)) |cached| {
            const texture = cached orelse return iconWidget(look, .none, size_px);
            return image(texture, size_px);
        }
        const holder = hbox(0);
        gtk.setValign(holder, .center);
        const placeholder = iconWidget(look, .none, size_px);
        gtk.append(holder, placeholder);
        const wait = look.gpa.create(Wait) catch return gtk.widget(holder);
        wait.* = .{
            .gpa = look.gpa,
            .key = key,
            .size_px = size_px,
            .holder = holder,
            .placeholder = placeholder,
        };
        const lane = &pictures.icon_lane;
        const asked = pictures.requestPicture(
            look.gpa,
            path,
            decode_px,
            decode_px,
            .contain,
            lane,
            .back,
            &requestCallback,
            wait,
        );
        if (!asked) {
            look.gpa.destroy(wait);
            return gtk.widget(holder);
        }
        // Not in a row yet: its reference is still floating (see GridPictures).
        // Taken once asked: the callback, which releases them, comes later.
        _ = glib.object.refSink(holder);
        _ = glib.object.ref(placeholder);
        return gtk.widget(holder);
    }

    fn image(texture: *gtk.gdk.Texture, size_px: c_int) *gtk.Widget {
        const picture = gtk.imageFromPaintable(texture);
        picture.setPixelSize(size_px);
        gtk.addClass(picture, "file-icon");
        gtk.setValign(picture, .center);
        return gtk.widget(picture);
    }

    fn requestCallback(context: ?*anyopaque, decoded: ?*gtk.gdk.Pixbuf, current: bool) void {
        const wait: *Wait = @ptrCast(@alignCast(context.?));
        defer {
            glib.object.unref(wait.holder);
            glib.object.unref(wait.placeholder);
            wait.gpa.destroy(wait);
        }
        // Dropped for a newer build before it was decoded: nothing learnt.
        if (decoded == null and !current) return;
        const texture_or_none = if (decoded) |pixbuf|
            gtk.gdk.Texture.fromPixbuf(pixbuf)
        else
            null;
        ring.put(wait.key, texture_or_none);
        // The row may be gone (another keystroke): the next build finds the
        // picture in the ring.
        const texture = texture_or_none orelse return;
        if (wait.placeholder.parent() != gtk.widget(wait.holder)) return;
        wait.holder.remove(wait.placeholder);
        gtk.append(wait.holder, image(texture, wait.size_px));
    }
};

/// The rows are being built again: their icons asked for and not decoded
/// yet are not wanted any more.
pub fn forgetRowIcons() void {
    pictures.icon_lane.forget();
}

/// Icon, title over subtitle, accessory, and the hidden hint that shows
/// the primary action while the row is selected.
pub const RowParts = struct { hint: ?*gtk.Label = null, accessory: ?*gtk.Widget = null };

pub fn itemRow(look: *const RowLook, item: Item, parts: *RowParts) *gtk.ListBoxRow {
    const row = gtk.listBoxRow();
    const box = hbox(12);
    // The parts in lumen.layout's order; those left out are not made.
    for (look.parts.slice()) |part| switch (part) {
        .icon => if (look.show.icons) gtk.append(box, iconWidget(look, item.icon, look.icon_px)),
        .text => {
            const text = if (look.rows_inline) hbox(10) else vbox(1);
            gtk.setValign(text, .center);
            gtk.setHexpand(text, true);
            const title = shortLabel(item.title, "title");
            title.setEllipsize(.end);
            title.setMaxWidthChars(row_text_width_chars_max);
            gtk.append(text, title);
            if (item.subtitle.len > 0 and look.show.subtitles) {
                const subtitle = shortLabel(item.subtitle, "subtitle");
                subtitle.setEllipsize(.end);
                subtitle.setMaxWidthChars(row_text_width_chars_max);
                gtk.append(text, subtitle);
            }
            gtk.append(box, text);
        },
        .accessory => if (item.accessory.len > 0 and look.show.accessories) {
            const acc = shortLabel(item.accessory, "accessory");
            acc.setEllipsize(.end);
            acc.setMaxWidthChars(24);
            parts.accessory = gtk.widget(acc);
            gtk.append(box, parts.accessory.?);
        },
        .hint => {
            const hint_label = label("", "hint");
            hint_label.setEllipsize(.end);
            hint_label.setMaxWidthChars(24);
            parts.hint = hint_label;
            gtk.setVisible(parts.hint.?, false);
            gtk.append(box, parts.hint.?);
        },
    };
    row.setChild(gtk.widget(box));
    if (item.action == .pick and !item.action.pick.selectable) {
        row.setSelectable(false);
        row.setActivatable(false);
    }
    return row;
}

/// A grid cell: a picture (an image file, scaled down as it is decoded) or
/// a large icon, and the title under it. `width_px` is the cell's width;
/// `scale` the monitor's (the picture is decoded with that many device
/// pixels per pixel).
pub fn gridCell(look: *const RowLook, item: Item, width_px: c_int, scale: c_int) *gtk.Widget {
    // Ui keeps a cell at least a pixel wide, however narrow the layout.
    assert(width_px > 0);
    assert(scale > 0);
    const box = vbox(6);
    gtk.addClass(box, "cell");
    const picture_height_px = @max(
        @divTrunc(width_px * grid_picture_height_parts, grid_picture_width_parts),
        1,
    );
    const decode_width_px = width_px * scale;
    const decode_height_px = picture_height_px * scale;
    const key = if (item.image.len > 0)
        fileKey(item.image.ptr, decode_width_px, decode_height_px)
    else
        null;
    const cached = if (key) |cache_key| GridPictures.ring.get(cache_key) else null;
    // Cached as null: the picture did not decode, and the icon shows instead.
    const cached_texture = cached orelse null;
    const top = if (cached_texture) |texture| cellPicture(texture, picture_height_px) else null;
    const decode = key != null and cached == null;
    const shown = top orelse blk: {
        const icon = iconWidget(look, item.icon, gridIconSizePx(width_px));
        gtk.setHalign(icon, .center);
        // As tall as the picture on its way, so the cell keeps its size
        // when it comes.
        const icon_height_px = if (decode)
            picture_height_px
        else
            @min(picture_height_px, grid_icon_height_px_max);
        gtk.setSizeRequest(icon, -1, icon_height_px);
        break :blk icon;
    };
    gtk.append(box, shown);
    const title = shortLabel(item.title, "cell-title");
    title.setEllipsize(.end);
    title.setXalign(0.5);
    title.setMaxWidthChars(1);
    gtk.setHexpand(title, true);
    gtk.append(box, title);
    gtk.setSizeRequest(box, width_px, -1);
    if (decode) {
        const decode_px = [2]c_int{ decode_width_px, decode_height_px };
        GridPictures.request(look.gpa, item.image, decode_px, picture_height_px, key.?, box, shown);
    }
    return gtk.widget(box);
}

/// A grid cell's picture: `texture` cropped to fill the cell's width.
fn cellPicture(texture: *gtk.gdk.Texture, height_px: c_int) *gtk.Widget {
    const picture = gtk.pictureFromPaintable(texture);
    picture.setContentFit(.cover);
    gtk.setSizeRequest(picture, -1, height_px);
    gtk.widget(picture).setOverflow(.hidden);
    return gtk.widget(picture);
}

/// Grid pictures. Every cell decoded its image on the UI thread, uncached,
/// each time the grid was built (every keystroke): a 20000×20000 PNG cost
/// 2 s and 1.2 GB per key. Now a cell shows its icon until its picture,
/// decoded on a worker (`pictures.requestPicture`), replaces it; they are kept
/// for the next build. A new build drops what the last one asked for and
/// was not decoded yet.
const GridPictures = struct {
    var ring: TextureRing(grid_picture_cache_entries, u64) = .{};

    /// A cell waiting for its picture; its widgets are referenced until then.
    const Wait = struct {
        gpa: std.mem.Allocator,
        key: u64,
        height_px: c_int,
        box: *gtk.Box,
        icon: *gtk.Widget,
    };

    /// Asks for the picture at `path`, decoded at `decode_px` (device
    /// pixels) to cover the cell, shown `height_px` tall.
    fn request(
        gpa: std.mem.Allocator,
        path: []const u8,
        decode_px: [2]c_int,
        height_px: c_int,
        key: u64,
        box: *gtk.Box,
        icon: *gtk.Widget,
    ) void {
        const wait = gpa.create(Wait) catch return;
        wait.* = .{
            .gpa = gpa,
            .key = key,
            .height_px = height_px,
            .box = box,
            .icon = icon,
        };
        const lane = &pictures.grid_lane;
        const asked = pictures.requestPicture(
            gpa,
            path,
            decode_px[0],
            decode_px[1],
            .cover,
            lane,
            .back,
            &requestCallback,
            wait,
        );
        if (!asked) return gpa.destroy(wait);
        // The cell is not in the grid yet: its reference is still floating.
        // A plain ref left it floating, so the grid's ref_sink took that one
        // and a cell never added leaked; sunk here, the grid adds its own.
        // Taken once asked: the callback, which releases them, comes later.
        _ = glib.object.refSink(box);
        _ = glib.object.ref(icon);
    }

    fn requestCallback(context: ?*anyopaque, decoded: ?*gtk.gdk.Pixbuf, current: bool) void {
        const wait: *Wait = @ptrCast(@alignCast(context.?));
        defer {
            glib.object.unref(wait.box);
            glib.object.unref(wait.icon);
            wait.gpa.destroy(wait);
        }
        // Dropped for a newer build before it was decoded: nothing learnt.
        if (decoded == null and !current) return;
        const texture_or_none = if (decoded) |pixbuf|
            gtk.gdk.Texture.fromPixbuf(pixbuf)
        else
            null;
        ring.put(wait.key, texture_or_none);
        // The cell may be gone (another keystroke): the new build's cell
        // for the same picture finds it in the ring.
        const texture = texture_or_none orelse return;
        if (wait.icon.parent() != gtk.widget(wait.box)) return;
        wait.box.remove(wait.icon);
        wait.box.prepend(cellPicture(texture, wait.height_px));
    }
};

/// The grid is being built again: what its last build asked for and is
/// not decoded yet is not wanted any more.
pub fn forgetGridPictures() void {
    pictures.grid_lane.forget();
}

pub fn calcRow(item: Item) *gtk.ListBoxRow {
    const row = gtk.listBoxRow();
    gtk.addClass(row, "calc");
    const box = hbox(0);
    box.setHomogeneous(true);

    var answer_bytes: [80:0]u8 = undefined;
    const value = std.fmt.parseFloat(f64, item.detail) catch 0;
    const answer = core.calc.formatDisplay(&answer_bytes, value);
    answer_bytes[answer.len] = 0;

    const left_tag: [:0]const u8 = if (item.subtitle.len > 0) item.subtitle else "Expression";
    const right_tag: [:0]const u8 = if (item.accessory.len > 0) item.accessory else "Answer";
    gtk.append(box, calcSide(item.title, left_tag));
    const arrow = label("→", "calc-arrow");
    arrow.setXalign(0.5);
    gtk.append(box, arrow);
    gtk.append(box, calcSide(answer_bytes[0..answer.len :0], right_tag));
    row.setChild(gtk.widget(box));
    if (item.action == .pick and !item.action.pick.selectable) {
        row.setSelectable(false);
        row.setActivatable(false);
    }
    return row;
}

pub fn calcSide(value: [:0]const u8, tag: [:0]const u8) *gtk.Widget {
    const side = vbox(10);
    gtk.setValign(side, .center);
    const value_label = label(value, "calc-value");
    value_label.setXalign(0.5);
    value_label.setEllipsize(.end);
    gtk.append(side, value_label);
    const tag_label = label(tag, "calc-label");
    gtk.setHalign(tag_label, .center);
    gtk.append(side, tag_label);
    return gtk.widget(side);
}

fn gridIconSizePx(width_px: c_int) c_int {
    return @max(@min(@divTrunc(width_px, 2), grid_icon_px_max), 1);
}

fn logoPixelSizePx(size_px: c_int, on_light: bool) c_int {
    assert(size_px > 0);
    return if (on_light) @max(size_px - 6, 1) else size_px;
}

pub fn iconWidget(look: *const RowLook, icon: item_mod.Icon, size_px: c_int) *gtk.Widget {
    assert(size_px > 0);
    switch (icon) {
        .logo => |logo| {
            const texture = logos.texture(logo.name) orelse return iconWidget(look, .none, size_px);
            const image = gtk.imageFromPaintable(texture);
            image.setPixelSize(logoPixelSizePx(size_px, logo.on_light));
            gtk.addClass(image, if (logo.on_light) "logo-plate" else "logo");
            gtk.setValign(image, .center);
            return gtk.widget(image);
        },
        .gicon => |gicon| {
            const image = gtk.imageFromGicon(gicon);
            image.setPixelSize(size_px);
            gtk.addClass(image, css_class.app_icon);
            return gtk.widget(image);
        },
        .tile => |tile| {
            if (look.renamed.get(tile.name)) |path| {
                return iconWidget(look, .{ .file = path }, size_px);
            }
            return tileIcon(tile, size_px);
        },
        .emoji => |emoji| {
            const emoji_label = label(emoji, "emoji");
            emoji_label.setEllipsize(.end);
            emoji_label.setMaxWidthChars(4);
            return gtk.widget(emoji_label);
        },
        .named => |name| {
            if (look.renamed.get(name)) |path| return iconWidget(look, .{ .file = path }, size_px);
            const image = gtk.imageFromIconName(name);
            image.setPixelSize(size_px);
            gtk.addClass(image, css_class.app_icon);
            return gtk.widget(image);
        },
        .swatch => |colors| {
            const texture = swatchTexture(
                colors.background,
                colors.foreground,
                colors.accent,
            ) orelse {
                return iconWidget(look, .none, size_px);
            };
            const image = gtk.imageFromPaintable(texture);
            image.setPixelSize(size_px);
            gtk.setValign(image, .center);
            return gtk.widget(image);
        },
        .badge => |badge| return badgeIcon(badge),
        .file => |path| return RowIcons.widget(look, path, size_px),
        .none => {
            const image = gtk.imageFromIconName("application-x-executable");
            image.setPixelSize(size_px);
            return gtk.widget(image);
        },
    }
}

/// A symbolic icon on a tile of the tile's colour, half the icon's size.
fn tileIcon(tile: @FieldType(item_mod.Icon, "tile"), size_px: c_int) *gtk.Widget {
    const image = gtk.imageFromIconName(tile.name);
    image.setPixelSize(@divTrunc(size_px, 2) + 2);
    gtk.addClass(image, "tile");
    var class_bytes: [24:0]u8 = undefined;
    const class = std.mem.printSentinel(
        &class_bytes,
        "tile-{t}",
        .{tile.color},
        0,
    ) catch "tile-gray";
    gtk.addClass(image, class.ptr);
    gtk.setValign(image, .center);
    return gtk.widget(image);
}

/// A file extension's text on a tile of the badge's colour.
fn badgeIcon(badge: @FieldType(item_mod.Icon, "badge")) *gtk.Widget {
    const badge_label = label(badge.text, "badge");
    badge_label.setXalign(0.5);
    var class_bytes: [24:0]u8 = undefined;
    const class = std.mem.printSentinel(
        &class_bytes,
        "badge-{t}",
        .{badge.color},
        0,
    ) catch "badge-gray";
    gtk.addClass(badge_label, class.ptr);
    // Longer extensions get a smaller font so the tile keeps its size.
    if (badge.text.len >= 4) gtk.addClass(badge_label, "badge-long");
    gtk.setValign(badge_label, .center);
    return gtk.widget(badge_label);
}

// -------------------------------------------------------------- helpers

pub const hbox = gtk.hbox;
pub const vbox = gtk.vbox;

/// A label aligned to the start, with the CSS class `css`.
pub fn label(text: [*:0]const u8, css: ?[*:0]const u8) *gtk.Label {
    const label_widget = gtk.label(text);
    label_widget.setXalign(0);
    if (css) |class| gtk.addClass(label_widget, class);
    return label_widget;
}

/// Bytes of a row's title, subtitle or accessory given to its label. A row
/// shows about 60 characters, but Pango lays out and measures all of the
/// text, several times per frame: a 1 MB line from `lumen --dmenu` took
/// 324 ms each time. The item keeps all of it (dmenu prints the whole line).
pub const row_text_bytes_max = 512;

/// A label for row text, cut to `row_text_bytes_max` bytes on a character boundary.
fn shortLabel(text: [:0]const u8, css: ?[*:0]const u8) *gtk.Label {
    if (text.len <= row_text_bytes_max) return label(text, css);
    var shown: [row_text_bytes_max + 1]u8 = undefined;
    const length = core.utf8.floorBoundary(text, row_text_bytes_max);
    @memcpy(shown[0..length], text[0..length]);
    shown[length] = 0;
    return label(shown[0..length :0], css);
}

test {
    _ = @import("pictures.zig");
}

test "gridIconSizePx and logoPixelSizePx stay positive for narrow cells" {
    try std.testing.expectEqual(@as(c_int, 1), gridIconSizePx(1));
    try std.testing.expectEqual(@as(c_int, 2), gridIconSizePx(5));
    try std.testing.expectEqual(grid_icon_px_max, gridIconSizePx(1000));
    for ([_]c_int{ 1, 2, 5, 6, 7, 32 }) |size_px| {
        try std.testing.expect(logoPixelSizePx(size_px, true) >= 1);
        try std.testing.expectEqual(size_px, logoPixelSizePx(size_px, false));
    }
}
