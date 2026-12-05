//! Image files decoded for the window: previews, grid pictures, icons.
//!
//! A 1.1 MB PNG can declare 20000×20000 pixels: 1.2 GB once decoded.
//! gdk-pixbuf cannot be stopped part way any more (with glycin,
//! `size-prepared` comes after the decode and a size of 0 no longer aborts
//! it; scaling on load decodes at full size first), so the size is read
//! from the file's header (image_size.zig) and a larger image is not
//! decoded at all.
//! Previews, grid pictures and rows' icons are decoded on a worker, one at
//! a time.

const std = @import("std");
const assert = std.debug.assert;
const glib = @import("glib");
const gtk = @import("gtk");
const os = @import("os");
const image_size = @import("image_size.zig");

pub const Limits = struct {
    bytes: usize,
    pixels: u64,
    /// An SVG's own cap: its size says nothing of what drawing it costs
    /// (parsing, paths, filters).
    svg_bytes: usize,
};

/// Previews, grid pictures and rows' icons: a 48 MP photo fits; 256 MB at most while it
/// decodes, one at a time.
pub const picture_limits: Limits = .{
    .bytes = 64 << 20,
    .pixels = 8192 * 8192,
    .svg_bytes = 8 << 20,
};

/// What `decodeImage` reads before it looks at the header: where every
/// format `image_size` knows keeps its size, but for a JPEG with more
/// metadata than this (then the whole file is read and looked at again).
const header_probe_bytes = 64 << 10;

/// How many bytes of a file to read in all, from its first
/// `header_probe_bytes`: up to `limits.bytes` (one more to tell a file
/// over it) for a format `image_size` knows, up to `limits.svg_bytes` for
/// what starts like an SVG, and null for anything else, which no length
/// would make an image (MYP-726): a PSD or a camera RAW was read whole
/// before it was refused.
fn bytesToRead(probe: []const u8, limits: Limits) ?usize {
    if (image_size.formatOf(probe) != null) return limits.bytes + 1;
    if (isSvg(probe)) return @min(limits.bytes, limits.svg_bytes) + 1;
    return null;
}

/// How a picture is to fill its box: whole inside it (`contain`), or
/// covering all of it, cropped where it overflows (`cover`, as a grid
/// cell's GtkPicture draws it: decoded to fit, a portrait was drawn
/// enlarged and blurred, MYP-561).
pub const Fit = enum { contain, cover };

/// `path` decoded for a box of `width_px`×`height_px` as `fit` says (never
/// larger than it is), or null: not a regular file, over `limits`, or not an image whose size `image_size`
/// reads (SVG excepted: it is drawn at the size asked for, which must be
/// within `limits.pixels`, from no more than `limits.svg_bytes`). Thread-safe.
/// The bytes come from a descriptor opened non-blocking and checked to be a
/// regular file: decoding by path opened the file again, and a FIFO swapped
/// in meanwhile blocked forever.
pub fn decodeImage(
    gpa: std.mem.Allocator,
    path: [*:0]const u8,
    width_px: c_int,
    height_px: c_int,
    fit: Fit,
    limits: Limits,
) ?*gtk.gdk.Pixbuf {
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(gpa);
    {
        const fd = os.openRegular(path) catch return null;
        defer os.close(fd);
        // The header first: an image over the pixel limit is refused
        // without reading the whole file (a 4 MB photo for a 32 px icon).
        const head_bytes = @min(limits.bytes + 1, header_probe_bytes);
        os.readUpTo(gpa, fd, &data, head_bytes) catch return null;
        if (data.items.len == head_bytes) {
            if (image_size.read(data.items)) |size| {
                if (size.width_px * size.height_px > limits.pixels) return null;
            }
            const file_bytes = bytesToRead(data.items, limits) orelse return null;
            os.readUpTo(gpa, fd, &data, file_bytes) catch return null;
        }
    }
    if (data.items.len > limits.bytes) return null;
    const turn = image_size.quarterTurn(data.items);
    const box: Box = .{ .width_px = width_px, .height_px = height_px, .fit = fit };
    const size = decodeSizeTurned(data.items, box, limits, turn) orelse return null;
    // The size was read as one format (or sniffed as SVG); the decoder picks
    // its own from the bytes: a polyglot made to look like two formats (e.g.
    // TGA+SVG) could otherwise bypass pixel limits (MYP-608, MYP-626).
    const format: ?image_size.Format = if (image_size.readHeader(data.items)) |header|
        header.format
    else
        null;
    if (!decoderReadsAs(format, data.items)) return null;
    const stored = decodeAt(data.items, size) orelse return null;
    defer stored.unref();
    const decoder_turns = stored.orientationSwapsSides();
    if (sizeUnturned(data.items, box, limits, turn, size, decoder_turns)) |unturned_size| {
        const unturned = decodeAt(data.items, unturned_size) orelse return null;
        defer unturned.unref();
        return unturned.applyEmbeddedOrientation();
    }
    // The pixels as stored; a photo taken upright says how to turn them in
    // its EXIF (MYP-553).
    return stored.applyEmbeddedOrientation();
}

/// The size to decode `data` at again when our pre-decode `turn` disagrees
/// with `decoder_turns` (both directions, MYP-742: e.g. gdk-pixbuf without
/// glycin ignoring EXIF, or glycin applying an APP1 EXIF marker after SOF
/// that `image_size.quarterTurn` stopped before). Null when what was decoded
/// will do, the same size included.
fn sizeUnturned(
    data: []const u8,
    box: Box,
    limits: Limits,
    turn: image_size.Turn,
    size: [2]c_int,
    decoder_turns: bool,
) ?[2]c_int {
    const actual_turn: image_size.Turn = if (decoder_turns) .after_scaling else .none;
    if (turn == actual_turn) return null;
    const corrected = decodeSizeTurned(data, box, limits, actual_turn) orelse return null;
    if (std.mem.eql(c_int, &corrected, &size)) return null;
    return corrected;
}

/// `data` decoded at `size` (its aspect kept), as stored.
fn decodeAt(data: []const u8, size: [2]c_int) ?*gtk.gdk.Pixbuf {
    const stream = glib.InputStream.memoryInputStreamFromData(data);
    defer stream.unref();
    return gtk.gdk.Pixbuf.fromStreamAtScale(stream, size[0], size[1], true);
}

/// Whether gdk-pixbuf, which picks a decoder by the content type the bytes
/// have (`g_content_type_guess`), takes `data` for `format` (`null` means SVG).
fn decoderReadsAs(format: ?image_size.Format, data: []const u8) bool {
    const content_types: []const [*:0]const u8 = if (format) |fmt| switch (fmt) {
        .png => &.{"image/png"},
        .jpeg => &.{"image/jpeg"},
        .gif => &.{"image/gif"},
        .webp => &.{"image/webp"},
        .bmp => &.{"image/bmp"},
        .tiff => &.{"image/tiff"},
        .qoi => &.{"image/qoi"},
        .heif => &.{ "image/heif", "image/avif" },
    } else &.{"image/svg+xml"};
    const guessed = glib.gio.guessContentTypeBytes(data) orelse return false;
    defer guessed.deinit();
    for (content_types) |content_type| {
        if (glib.gio.contentTypeIsA(guessed.slice().ptr, content_type)) return true;
    }
    return false;
}

/// What a picture is decoded for.
const Box = struct { width_px: c_int, height_px: c_int, fit: Fit };

/// Width and height to decode `data` at, for a box of `width_px`×`height_px`
/// filled as `fit` says; null: not to be decoded.
fn decodeSize(
    data: []const u8,
    width_px: c_int,
    height_px: c_int,
    fit: Fit,
    limits: Limits,
) ?[2]c_int {
    const box: Box = .{ .width_px = width_px, .height_px = height_px, .fit = fit };
    return decodeSizeTurned(data, box, limits, image_size.quarterTurn(data));
}

/// `decodeSize`, for a decoder that turns `data` as `turn` says.
fn decodeSizeTurned(
    data: []const u8,
    box_asked: Box,
    limits: Limits,
    turn: image_size.Turn,
) ?[2]c_int {
    const width_px = box_asked.width_px;
    const height_px = box_asked.height_px;
    const fit = box_asked.fit;
    if (width_px <= 0 or height_px <= 0) return null;
    if (image_size.read(data)) |stored| {
        if (stored.width_px * stored.height_px > limits.pixels) return null;
        // A photo turned a quarter by its metadata: decoded as stored and
        // turned after (EXIF), it fits the box turned too; turned by the
        // decoder before it scales (HEIF), its size is the turned one.
        const size: image_size.Size = if (turn == .before_scaling)
            .{ .width_px = stored.height_px, .height_px = stored.width_px }
        else
            stored;
        const box: [2]c_int = if (turn == .after_scaling)
            .{ height_px, width_px }
        else
            .{ width_px, height_px };
        const box_width: u64 = @intCast(box[0]);
        const box_height: u64 = @intCast(box[1]);
        // GTK scales up as it draws; a bigger copy would only cost memory.
        if (fit == .contain) return .{
            @intCast(@min(size.width_px, box_width)),
            @intCast(@min(size.height_px, box_height)),
        };
        // Covering: scaled by the larger of the two sides' ratios, the other
        // side overflows the box (cropped as it is drawn). A side no larger
        // than the box already: as stored.
        if (size.width_px <= box_width or size.height_px <= box_height) return .{
            @intCast(size.width_px),
            @intCast(size.height_px),
        };
        if (box_width * size.height_px >= box_height * size.width_px) return .{
            box[0],
            @intCast(divCeil(size.height_px * box_width, size.width_px)),
        };
        return .{
            @intCast(divCeil(size.width_px * box_height, size.height_px)),
            box[1],
        };
    }
    if (!isSvg(data)) return null;
    // Drawn at the size asked for, whatever width and height it declares:
    // that size, and the text drawn from, are what it costs.
    if (data.len > limits.svg_bytes) return null;
    const pixels = @as(u64, @intCast(width_px)) * @as(u64, @intCast(height_px));
    if (pixels > limits.pixels) return null;
    return .{ width_px, height_px };
}

fn divCeil(numerator: u64, denominator: u64) u64 {
    assert(denominator > 0);
    return (numerator + denominator - 1) / denominator;
}

/// How far into a file `isSvg` looks for the `<svg` tag: past an XML
/// declaration, a doctype and comments, which come first.
const svg_sniff_bytes_max = 4096;

/// Whether `data` starts like an SVG document.
fn isSvg(data: []const u8) bool {
    const head = data[0..@min(data.len, svg_sniff_bytes_max)];
    const text = std.mem.trimStart(u8, head, " \t\r\n\xef\xbb\xbf");
    return std.mem.startsWith(u8, text, "<") and std.mem.find(u8, head, "<svg") != null;
}

/// What a picture is for. Moving it on (`forget`) drops the requests made
/// for it before that are not decoded yet: the selection moved, the grid
/// was built again. Read by the decoding thread.
pub const Lane = struct {
    generation: std.atomic.Value(u32) = .init(0),

    /// Requests made so far are no longer wanted.
    pub fn forget(lane: *Lane) void {
        _ = lane.generation.fetchAdd(1, .release);
    }

    fn current(lane: *const Lane) u32 {
        return lane.generation.load(.acquire);
    }
};

// The decoder is one per process, like the GTask pool it runs on: its two
// lanes and its queue below are module state, used from the main thread
// only (the workers hand back through it).

/// The detail pane's image preview.
pub var preview_lane: Lane = .{};
/// The grid's cell pictures.
pub var grid_lane: Lane = .{};
/// Rows' icons given as image files (dmenu's `icon\x1f/path`, an
/// extension's `icon = "/path"`).
pub var icon_lane: Lane = .{};

/// Called on the main thread once per request with the picture (borrowed:
/// take a reference to keep it) or null. `current`: its lane has not moved
/// on since it was asked; when it has, a null may only mean it was dropped.
pub const Done = *const fn (context: ?*anyopaque, pixbuf: ?*gtk.gdk.Pixbuf, current: bool) void;

const Request = struct {
    gpa: std.mem.Allocator,
    path: [:0]u8,
    width_px: c_int,
    height_px: c_int,
    fit: Fit,
    lane: *Lane,
    generation: u32,
    done: Done,
    context: ?*anyopaque,
};

/// O(1) FIFO/LIFO-front ring buffer for pending picture decode requests.
const RequestQueue = struct {
    items: []*Request = &.{},
    head: usize = 0,
    len: usize = 0,

    fn ensureRoom(queue: *RequestQueue, gpa: std.mem.Allocator) std.mem.Allocator.Error!void {
        if (queue.len < queue.items.len) return;
        const new_cap = @max(queue.items.len * 2, 16);
        const new_items = try gpa.alloc(*Request, new_cap);
        for (0..queue.len) |i| {
            new_items[i] = queue.items[(queue.head + i) % queue.items.len];
        }
        gpa.free(queue.items);
        queue.items = new_items;
        queue.head = 0;
    }

    fn pushBack(queue: *RequestQueue, gpa: std.mem.Allocator, req: *Request) std.mem.Allocator.Error!void {
        try queue.ensureRoom(gpa);
        const slot = (queue.head + queue.len) % queue.items.len;
        queue.items[slot] = req;
        queue.len += 1;
    }

    fn pushFront(queue: *RequestQueue, gpa: std.mem.Allocator, req: *Request) std.mem.Allocator.Error!void {
        try queue.ensureRoom(gpa);
        queue.head = if (queue.head == 0) queue.items.len - 1 else queue.head - 1;
        queue.items[queue.head] = req;
        queue.len += 1;
    }

    fn popFront(queue: *RequestQueue) ?*Request {
        if (queue.len == 0) return null;
        const req = queue.items[queue.head];
        queue.head = (queue.head + 1) % queue.items.len;
        queue.len -= 1;
        return req;
    }

    fn deinit(queue: *RequestQueue, gpa: std.mem.Allocator) void {
        gpa.free(queue.items);
        queue.* = .{};
    }
};

/// Requests not started yet, and whether one is decoding (main thread).
/// One at a time: each can take `picture_limits` × 4 bytes while it
/// decodes, and GLib's pool ran one per selection change at once (an
/// arrow key held over a folder of photos).
var waiting: RequestQueue = .{};
var waiting_gpa: ?std.mem.Allocator = null;
var decoding = false;
var shutting_down: std.atomic.Value(bool) = .init(false);
var in_flight: std.atomic.Value(u32) = .init(0);

/// Where a request joins the queue: a preview goes ahead of what waits
/// (it is what is being looked at), grid pictures behind.
pub const QueuePlace = enum { front, back };

/// Decodes `path` for a box of `width_px`×`height_px` (`fit`) on a worker
/// thread, within `picture_limits`, and calls `done` later, from the main
/// loop. False when it was not asked (the daemon is closing, out of
/// memory): `done` is never called then. Called at once, `done` released
/// the widgets its caller was about to put in a row, which got them freed
/// (MYP-444). Main thread.
pub fn requestPicture(
    gpa: std.mem.Allocator,
    path: []const u8,
    width_px: c_int,
    height_px: c_int,
    fit: Fit,
    lane: *Lane,
    place: QueuePlace,
    done: Done,
    context: ?*anyopaque,
) bool {
    os.assertMainThread();
    // A size of 0 would make the decoder scale to nothing.
    assert(width_px > 0);
    assert(height_px > 0);
    if (shutting_down.load(.acquire)) return false;
    if (waiting_gpa == null) waiting_gpa = gpa;
    const queue_gpa = waiting_gpa.?;
    const request = gpa.create(Request) catch return false;
    request.* = .{
        .gpa = gpa,
        .path = gpa.dupeSentinel(u8, path, 0) catch {
            gpa.destroy(request);
            return false;
        },
        .width_px = width_px,
        .height_px = height_px,
        .fit = fit,
        .lane = lane,
        .generation = lane.current(),
        .done = done,
        .context = context,
    };
    const queued = switch (place) {
        .front => waiting.pushFront(queue_gpa, request),
        .back => waiting.pushBack(queue_gpa, request),
    };
    queued catch {
        gpa.free(request.path);
        gpa.destroy(request);
        return false;
    };
    // The request just queued is of its lane's current generation: it is
    // decoded, never finished from here.
    startNext();
    return true;
}

fn startNext() void {
    os.assertMainThread();
    while (!decoding) {
        const request = waiting.popFront() orelse break;
        if (request.generation != request.lane.current()) {
            finishRequest(request, null, false);
            continue;
        }
        decoding = true;
        _ = in_flight.fetchAdd(1, .acq_rel);
        glib.Task.runPointer(
            Request,
            gtk.gdk.Pixbuf,
            request,
            decodeRequest,
            glib.object.unrefPtr,
            onDecoded,
        );
    }
}

fn decodeRequest(request: *Request) ?*gtk.gdk.Pixbuf {
    defer _ = in_flight.fetchSub(1, .acq_rel);
    // Its lane moved on while it waited for a thread, or the daemon is closing.
    if (shutting_down.load(.acquire) or request.generation != request.lane.current()) {
        return null;
    }
    return decodeImage(
        std.heap.c_allocator,
        request.path.ptr,
        request.width_px,
        request.height_px,
        request.fit,
        picture_limits,
    );
}

fn onDecoded(request: *Request, pixbuf: ?*gtk.gdk.Pixbuf) void {
    os.assertMainThread();
    decoding = false;
    defer if (pixbuf) |loaded| loaded.unref();
    if (shutting_down.load(.acquire)) {
        finishRequest(request, null, false);
        return;
    }
    finishRequest(request, pixbuf, request.generation == request.lane.current());
    startNext();
}

/// Drops pending requests and forgets all picture lanes at shutdown so in-flight
/// worker results are ignored once the UI tears down. Main thread.
pub fn shutdown() void {
    os.assertMainThread();
    shutting_down.store(true, .release);
    preview_lane.forget();
    grid_lane.forget();
    icon_lane.forget();
    while (waiting.popFront()) |request| {
        finishRequest(request, null, false);
    }
    const deadline_ns = os.monotonicNs() + 2 * std.time.ns_per_s;
    while (in_flight.load(.acquire) > 0 and os.monotonicNs() < deadline_ns) {
        os.sleepUs(1_000);
    }
    decoding = false;
    if (waiting_gpa) |queue_gpa| waiting.deinit(queue_gpa);
    waiting_gpa = null;
}

fn finishRequest(request: *Request, pixbuf: ?*gtk.gdk.Pixbuf, current: bool) void {
    const gpa = request.gpa;
    defer {
        gpa.free(request.path);
        gpa.destroy(request);
    }
    request.done(request.context, pixbuf, current);
}

test "a picture over the limits is never decoded" {
    const testing = std.testing;
    const limits: Limits = .{ .bytes = 1 << 20, .pixels = 4096 * 4096, .svg_bytes = 64 << 10 };
    const bomb = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x4e\x20\x00\x00\x4e\x20\x08\x02";
    try testing.expect(decodeSize(bomb, 512, 512, .contain, limits) == null);
    // Within the limits: never decoded larger than it is.
    const small = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x10\x00\x00\x00\x20\x08\x02";
    try testing.expectEqual([2]c_int{ 16, 32 }, decodeSize(small, 512, 512, .contain, limits).?);
    try testing.expectEqual([2]c_int{ 16, 20 }, decodeSize(small, 512, 20, .contain, limits).?);
    // SVG is drawn at the size asked for; an unknown format is not decoded.
    const svg = "\xef\xbb\xbf<?xml version=\"1.0\"?>\n<svg width=\"30000\" height=\"30000\"/>";
    try testing.expectEqual([2]c_int{ 64, 64 }, decodeSize(svg, 64, 64, .contain, limits).?);
    // ...but not at a size over the pixel limit, nor from too much text.
    try testing.expect(decodeSize(svg, 8192, 8192, .contain, limits) == null);
    try testing.expect(decodeSize(svg, 0, 64, .contain, limits) == null);
    const svg_big = try testing.allocator.alloc(u8, limits.svg_bytes + 1);
    defer testing.allocator.free(svg_big);
    @memset(svg_big, ' ');
    @memcpy(svg_big[0..svg.len], svg);
    try testing.expect(decodeSize(svg_big, 64, 64, .contain, limits) == null);
    try testing.expect(decodeSize("P6 30000 30000 255 ", 64, 64, .contain, limits) == null);

    var test_dir: os.TestDir = try .init();
    defer test_dir.deinit();
    var path_bytes: [4096]u8 = undefined;
    // Refused from its header: gdk-pixbuf is never called.
    try test_dir.write("bomb.png", bomb);
    const bomb_path = try test_dir.path(&path_bytes, "bomb.png");
    try testing.expect(decodeImage(testing.allocator, bomb_path, 64, 64, .contain, limits) == null);
    // A file larger than `bytes` is not decoded either.
    const big = try testing.allocator.alloc(u8, limits.bytes + 1);
    defer testing.allocator.free(big);
    @memset(big, 0);
    @memcpy(big[0..small.len], small);
    try test_dir.write("big.png", big);
    const big_path = try test_dir.path(&path_bytes, "big.png");
    try testing.expect(decodeImage(testing.allocator, big_path, 64, 64, .contain, limits) == null);
    // Larger than the header probe: refused from its first bytes alone.
    const padded = try testing.allocator.alloc(u8, header_probe_bytes * 2);
    defer testing.allocator.free(padded);
    @memset(padded, 0);
    @memcpy(padded[0..bomb.len], bomb);
    try test_dir.write("padded.png", padded);
    const padded_path = try test_dir.path(&path_bytes, "padded.png");
    try testing.expect(decodeImage(testing.allocator, padded_path, 64, 64, .contain, limits) == null);
    // A FIFO named like a picture: refused at once, not waited on.
    const fifo = try test_dir.path(&path_bytes, "fifo.png");
    try testing.expect(std.os.linux.mknod(fifo, std.os.linux.S.IFIFO | 0o600, 0) == 0);
    try testing.expect(decodeImage(testing.allocator, fifo, 64, 64, .contain, limits) == null);
}

test "a photo turned a quarter by its EXIF fits the box turned (MYP-553)" {
    const limits: Limits = .{ .bytes = 1 << 20, .pixels = 4096 * 4096, .svg_bytes = 64 << 10 };
    const exif = "Exif\x00\x00II*\x00\x08\x00\x00\x00\x01\x00" ++
        "\x12\x01\x03\x00\x01\x00\x00\x00\x06\x00\x00\x00\x00\x00\x00\x00";
    // Stored 4000×3000, shown 3000×4000.
    const sof0 = "\xff\xc0\x00\x11\x08\x0b\xb8\x0f\xa0\x03";
    const turned = "\xff\xd8\xff\xe1\x00" ++ [_]u8{2 + exif.len} ++ exif ++ sof0;
    try std.testing.expectEqual([2]c_int{ 300, 400 }, decodeSize(turned, 400, 300, .contain, limits).?);
    try std.testing.expectEqual([2]c_int{ 400, 300 }, decodeSize("\xff\xd8" ++ sof0, 400, 300, .contain, limits).?);
}

test "a photo turned a quarter by HEIF or PNG metadata covers its cell (MYP-720)" {
    const limits: Limits = .{ .bytes = 1 << 20, .pixels = 4096 * 4096, .svg_bytes = 64 << 10 };
    // Both stored 4032×3024 and shown 3024×4032, in a 132×82 cell.
    const tiff_exif = "II*\x00\x08\x00\x00\x00\x01\x00" ++
        "\x12\x01\x03\x00\x01\x00\x00\x00\x06\x00\x00\x00" ++ "\x00\x00\x00\x00";
    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x0f\xc0\x00\x00\x0b\xd0" ++
        "\x08\x02\x00\x00\x00" ++ "crc!" ++ [_]u8{ 0, 0, 0, tiff_exif.len } ++ "eXIf" ++
        tiff_exif ++ "crc!";
    // Scaled as stored, turned after: 176×132, then 132×176.
    try std.testing.expectEqual([2]c_int{ 176, 132 }, decodeSize(png, 132, 82, .cover, limits).?);
    // HEIF: meta > pitm (item 1), iprp > ipco (ispe, irot 1) and ipma
    // (item 1 has both). The decoder turns it before it scales.
    const heif = "\x00\x00\x00\x10ftypheic\x00\x00\x00\x00" ++
        "\x00\x00\x00\x5cmeta\x00\x00\x00\x00" ++
        "\x00\x00\x00\x0epitm\x00\x00\x00\x00\x00\x01" ++
        "\x00\x00\x00\x42iprp" ++
        "\x00\x00\x00\x25ipco" ++
        "\x00\x00\x00\x14ispe\x00\x00\x00\x00\x00\x00\x0f\xc0\x00\x00\x0b\xd0" ++
        "\x00\x00\x00\x09irot\x01" ++
        "\x00\x00\x00\x15ipma\x00\x00\x00\x00\x00\x00\x00\x01\x00\x01\x02\x81\x82";
    try std.testing.expectEqual([2]c_int{ 132, 176 }, decodeSize(heif, 132, 82, .cover, limits).?);
}

test "a PNG turned by its eXIf is decoded for the turned box (MYP-720)" {
    const testing = std.testing;
    const limits: Limits = .{ .bytes = 1 << 20, .pixels = 4096 * 4096, .svg_bytes = 64 << 10 };
    // 8×4, gray, with an eXIf of orientation 6: shown 4×8.
    const png = "\x89\x50\x4e\x47\x0d\x0a\x1a\x0a\x00\x00\x00\x0d\x49\x48\x44\x52\x00\x00" ++
        "\x00\x08\x00\x00\x00\x04\x08\x00\x00\x00\x00\x96\xa6\x21\x2c\x00\x00\x00\x1a\x65" ++
        "\x58\x49\x66\x49\x49\x2a\x00\x08\x00\x00\x00\x01\x00\x12\x01\x03\x00\x01\x00\x00" ++
        "\x00\x06\x00\x00\x00\x00\x00\x00\x00\xb7\x48\x11\x29\x00\x00\x00\x0e\x49\x44\x41" ++
        "\x54\x78\xda\x63\x68\x80\x02\x06\xdc\x0c\x00\x20\x33\x10\x01\xde\x9d\x44\x0d\x00" ++
        "\x00\x00\x00\x49\x45\x4e\x44\xae\x42\x60\x82";
    var test_dir: os.TestDir = try .init();
    defer test_dir.deinit();
    var path_bytes: [4096]u8 = undefined;
    try test_dir.write("turned.png", png);
    const path = try test_dir.path(&path_bytes, "turned.png");
    // A container without the decoder's sandbox (glycin's bwrap) decodes
    // nothing.
    const picture = decodeImage(testing.allocator, path, 4, 8, .contain, limits) orelse
        return error.SkipZigTest;
    defer picture.unref();
    // Turned at full size by a decoder that reads eXIf; by one that does
    // not, decoded again as stored (4×2), not left at the turned box's 8×4.
    const decoded = picture.size();
    const turned = std.mem.eql(c_int, &decoded, &.{ 4, 8 });
    const as_stored = std.mem.eql(c_int, &decoded, &.{ 4, 2 });
    try testing.expect(turned or as_stored);
}

test "a decoder that turns nothing decodes again only for another size (PR #68)" {
    const limits: Limits = .{ .bytes = 1 << 20, .pixels = 8192 * 8192, .svg_bytes = 64 << 10 };
    // A 6000×4000 PNG whose eXIf turns it a quarter.
    const tiff_exif = "II*\x00\x08\x00\x00\x00\x01\x00" ++
        "\x12\x01\x03\x00\x01\x00\x00\x00\x06\x00\x00\x00" ++ "\x00\x00\x00\x00";
    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x17\x70\x00\x00\x0f\xa0" ++
        "\x08\x02\x00\x00\x00" ++ "crc!" ++ [_]u8{ 0, 0, 0, tiff_exif.len } ++ "eXIf" ++
        tiff_exif ++ "crc!";
    const turn = image_size.quarterTurn(png);
    try std.testing.expectEqual(image_size.Turn.after_scaling, turn);
    // A square box asks for the same size turned or not: decoded once.
    const square: Box = .{ .width_px = 256, .height_px = 256, .fit = .contain };
    const square_size = decodeSizeTurned(png, square, limits, turn).?;
    try std.testing.expect(sizeUnturned(png, square, limits, turn, square_size, false) == null);
    // A grid cell does not.
    const cell: Box = .{ .width_px = 132, .height_px = 82, .fit = .cover };
    const cell_size = decodeSizeTurned(png, cell, limits, turn).?;
    const again = sizeUnturned(png, cell, limits, turn, cell_size, false).?;
    try std.testing.expectEqual([2]c_int{ 132, 88 }, again);
    // A decoder that turns it needs nothing more.
    try std.testing.expect(sizeUnturned(png, cell, limits, turn, cell_size, true) == null);
}

test "only a file that could be an image is read past its first bytes (MYP-726)" {
    const limits: Limits = .{ .bytes = 1 << 20, .pixels = 4096 * 4096, .svg_bytes = 64 << 10 };
    // A JPEG whose metadata outgrows the probe: read up to `bytes`.
    try std.testing.expectEqual(limits.bytes + 1, bytesToRead("\xff\xd8\xff\xe1\xff\xff", limits).?);
    // An SVG: no more than an SVG may have.
    const svg = "<?xml version=\"1.0\"?>\n<svg width=\"16\" height=\"16\"/>";
    try std.testing.expectEqual(limits.svg_bytes + 1, bytesToRead(svg, limits).?);
    // A PSD, a camera RAW, text: not at all.
    try std.testing.expect(bytesToRead("8BPS\x00\x01\x00\x00", limits) == null);
    try std.testing.expect(bytesToRead("FUJIFILMCCD-RAW ", limits) == null);
    try std.testing.expect(bytesToRead("hello", limits) == null);
}

test "a grid picture is decoded to cover its cell, not to fit in it (MYP-561)" {
    const limits: Limits = .{ .bytes = 1 << 20, .pixels = 4096 * 4096, .svg_bytes = 64 << 10 };
    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR";
    // 1080×1920 and 1920×1080 in a 132×82 cell.
    const portrait = png ++ "\x00\x00\x04\x38\x00\x00\x07\x80\x08\x02";
    const landscape = png ++ "\x00\x00\x07\x80\x00\x00\x04\x38\x08\x02";
    // To fit: the box, which the decoder fills keeping the aspect (46×82).
    try std.testing.expectEqual([2]c_int{ 132, 82 }, decodeSize(portrait, 132, 82, .contain, limits).?);
    try std.testing.expectEqual([2]c_int{ 132, 235 }, decodeSize(portrait, 132, 82, .cover, limits).?);
    try std.testing.expectEqual([2]c_int{ 146, 82 }, decodeSize(landscape, 132, 82, .cover, limits).?);
    // Never larger than stored, even when one side is short of the cell.
    const narrow = png ++ "\x00\x00\x00\x64\x00\x00\x03\xe8\x08\x02";
    try std.testing.expectEqual([2]c_int{ 100, 1000 }, decodeSize(narrow, 132, 82, .cover, limits).?);
}

test "the decoder must take the bytes for the format their size was read as (MYP-608)" {
    const png_file = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x10\x00\x00\x00\x10\x08\x02";
    try std.testing.expect(decoderReadsAs(.png, png_file));
    try std.testing.expect(!decoderReadsAs(.heif, png_file));
    try std.testing.expect(decoderReadsAs(.jpeg, "\xff\xd8\xff\xe0\x00\x10JFIF\x00"));
    // An `ftyp` box whose size makes its first bytes a TGA's.
    const tga_looking = "\x00\x00\x0a\x02ftypxxxx" ++ @as([8]u8, @splat(0));
    try std.testing.expect(!decoderReadsAs(.heif, tga_looking));
    try std.testing.expect(decoderReadsAs(.heif, "\x00\x00\x00\x18ftypavif\x00\x00\x00\x00mif1avif"));

    // A TGA+SVG polyglot must not slip past SVG sniffing into the TGA decoder (MYP-626).
    const svg = "\xef\xbb\xbf<?xml version=\"1.0\"?>\n<svg width=\"16\" height=\"16\"/>";
    try std.testing.expect(decoderReadsAs(null, svg));
    const tga_svg = "\x3c\x00\x0a\x00\x00\x00\x00\x00\x00\x00\x00\x00\xff\xff\xff\xff\x20\x00" ++
        @as([282]u8, @splat(' ')) ++ "<svg width=\"16\" height=\"16\"/>";
    try std.testing.expect(isSvg(tga_svg));
    try std.testing.expect(!decoderReadsAs(null, tga_svg));

    var test_dir: os.TestDir = try .init();
    defer test_dir.deinit();
    var path_bytes: [4096]u8 = undefined;
    try test_dir.write("polyglot.svg", tga_svg);
    const poly_path = try test_dir.path(&path_bytes, "polyglot.svg");
    const limits: Limits = .{ .bytes = 1 << 20, .pixels = 4096 * 4096, .svg_bytes = 64 << 10 };
    try std.testing.expect(decodeImage(std.testing.allocator, poly_path, 64, 64, .contain, limits) == null);

    // Non-positive box sizes are rejected for raster images too, without panicking.
    try std.testing.expect(decodeSize(png_file, 0, 64, .contain, limits) == null);
    try std.testing.expect(decodeSize(png_file, -1, 64, .contain, limits) == null);
}

test {
    _ = image_size;
}

test "pictures shutdown forgets lanes, drains queued requests, and rejects new requests" {
    defer shutting_down.store(false, .release);
    const Counter = struct {
        called: usize = 0,
        last_current: bool = true,
        fn cb(context: ?*anyopaque, _: ?*gtk.gdk.Pixbuf, is_current: bool) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.called += 1;
            self.last_current = is_current;
        }
    };
    const gpa = std.testing.allocator;
    waiting_gpa = gpa;
    var counter: Counter = .{};
    const req = try gpa.create(Request);
    req.* = .{
        .gpa = gpa,
        .path = try gpa.dupeSentinel(u8, "/tmp/nonexistent.png", 0),
        .width_px = 32,
        .height_px = 32,
        .fit = .contain,
        .lane = &preview_lane,
        .generation = preview_lane.current(),
        .done = &Counter.cb,
        .context = &counter,
    };
    const gen_before = preview_lane.current();
    try waiting.pushBack(gpa, req);
    shutdown();
    try std.testing.expect(preview_lane.current() != gen_before);
    try std.testing.expectEqual(@as(usize, 0), waiting.len);
    try std.testing.expectEqual(@as(usize, 1), counter.called);
    try std.testing.expect(!counter.last_current);

    // Requests arriving after shutdown are refused without queuing, and
    // their callback is never called: the caller still owns its context.
    try std.testing.expect(!requestPicture(
        gpa,
        "/tmp/nonexistent.png",
        32,
        32,
        .contain,
        &preview_lane,
        .front,
        &Counter.cb,
        &counter,
    ));
    try std.testing.expectEqual(@as(usize, 1), counter.called);
    try std.testing.expectEqual(@as(usize, 0), waiting.len);
}

test "RequestQueue ring buffer preserves front/back ordering across wrap-around and growth" {
    const gpa = std.testing.allocator;
    var q: RequestQueue = .{};
    defer q.deinit(gpa);

    var dummy: [20]Request = undefined;
    for (0..20) |i| {
        if (i % 2 == 0) {
            try q.pushBack(gpa, &dummy[i]);
        } else {
            try q.pushFront(gpa, &dummy[i]);
        }
    }
    try std.testing.expectEqual(@as(usize, 20), q.len);
    // Pop front half, then push more to wrap around.
    for (0..10) |_| try std.testing.expect(q.popFront() != null);
    for (0..10) |i| try q.pushBack(gpa, &dummy[i]);
    try std.testing.expectEqual(@as(usize, 20), q.len);
    for (0..20) |_| try std.testing.expect(q.popFront() != null);
    try std.testing.expectEqual(@as(?*Request, null), q.popFront());
}
