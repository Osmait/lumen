//! The size an image file declares in its header, read without decoding
//! it: what a decoder would allocate, so pictures.zig can refuse an image
//! too large to decode before gdk-pixbuf sees it. Each format's offsets are
//! named in a struct of their own, from the format's specification.
//! Pure functions on the file's bytes; thread-safe.

const std = @import("std");

pub const Size = struct { width_px: u64, height_px: u64 };

/// The formats whose size `read` knows. The decoder picks its own from the
/// bytes: pictures.zig checks that it is this one (MYP-608).
pub const Format = enum { png, jpeg, gif, webp, bmp, tiff, qoi, heif };

pub const Header = struct { format: Format, size: Size };

/// The size an image file declares, which is what a decoder allocates:
/// PNG, JPEG, GIF (every frame), WebP, BMP, TIFF (every directory),
/// HEIF/AVIF and QOI. Null for anything else, or a size of zero.
pub fn read(data: []const u8) ?Size {
    const header = readHeader(data) orelse return null;
    return header.size;
}

/// `read`, with the format the size was read as.
pub fn readHeader(data: []const u8) ?Header {
    const format = formatOf(data) orelse return null;
    const size = headerSize(format, data) orelse return null;
    if (size.width_px == 0 or size.height_px == 0) return null;
    return .{ .format = format, .size = size };
}

/// Where each format keeps what `headerSize` reads, as byte offsets from the
/// start of the file (or of the structure named), from each format's
/// specification.
const png = struct {
    const signature = "\x89PNG\r\n\x1a\n";
    /// The first chunk must be IHDR: its type, then width and height.
    const ihdr_type_offset = 12;
    const ihdr_type = "IHDR";
    const width_offset = 16;
    const height_offset = 20;
    const header_bytes = 24;
    /// A chunk: its data's length, its type, the data, then a CRC.
    const chunk_type_offset = 4;
    const chunk_header_bytes = 8;
    const chunk_crc_bytes = 4;
    /// EXIF's TIFF header and directories, without APP1's "Exif" prefix.
    const exif_type = "eXIf";
    const end_type = "IEND";
};

const bmp = struct {
    const signature = "BM";
    /// The info header's own size says which kind it is.
    const info_size_offset = 14;
    /// OS/2 1.x: 16-bit width and height.
    const os2_info_size = 12;
    const os2_width_offset = 18;
    const os2_height_offset = 20;
    /// Windows and later: signed 32-bit, negative height for top-down.
    const width_offset = 18;
    const height_offset = 22;
};

const qoi = struct {
    const signature = "qoif";
    const width_offset = 4;
    const height_offset = 8;
    const header_bytes = 12;
};

const riff = struct {
    const signature = "RIFF";
    const form_offset = 8;
    const webp_form = "WEBP";
    /// The first chunk's type (VP8, VP8L or VP8X) follows the form.
    const chunk_type_offset = 12;
    const chunk_type_bytes = 4;
    /// A chunk: its type, its data's little-endian length, the data, then a
    /// pad byte when the length is odd.
    const chunk_header_bytes = 8;
    /// EXIF's TIFF header and directories, without APP1's "Exif" prefix.
    const exif_chunk = "EXIF";
};

/// ISO base media (HEIF, AVIF): a box's size, then its type.
const iso_box = struct {
    const type_offset = 4;
    const ftyp = "ftyp";
    /// `ftyp`'s major brand, right after its type.
    const brand_bytes = 4;
    /// The major brands of HEIF and AVIF images (shared-mime-info's, which
    /// the decoder goes by).
    const heif_brands = [_][]const u8{
        "heic", "heix", "hevc", "hevx", "heim", "heis", "hevm", "hevs",
        "mif1", "msf1", "avif", "avis",
    };
    const header_bytes = 8;
    /// A size of 1: a 64-bit size follows the type.
    const large_size_marker = 1;
    const large_header_bytes = 16;
    /// A size of 0: the box runs to the end of its parent.
    const to_end_marker = 0;
    /// A full box (meta) has its version and flags before its children.
    const full_box_bytes = 4;
    /// `ispe`: version and flags, then width and height.
    const ispe_width_offset = 4;
    const ispe_height_offset = 8;
    const ispe_bytes = 12;
    /// The boxes on the way to an image's size, and the size itself.
    const meta = "meta";
    const item_properties = "iprp";
    const property_container = "ipco";
    const spatial_extent = "ispe";
    /// The primary item (`pitm`, a full box): its id, 16-bit in version 0.
    const primary_item = "pitm";
    const primary_item_id_offset = 4;
    /// Which properties each item has (`ipma`, a full box): an entry count,
    /// then per item its id (16-bit in version 0), an association count
    /// and the associations, 1-based indexes into `ipco` (15 bits of 16
    /// when flag 1 is set, else 7 bits of 8).
    const property_association = "ipma";
    const ipma_flags_offset = 1;
    const ipma_entry_count_offset = 4;
    const ipma_entries_offset = 8;
    const ipma_wide_index_flag = 1;
    const ipma_wide_index_mask = 0x7fff;
    const ipma_index_mask = 0x7f;
    /// `irot`: one byte, its low two bits a turn anticlockwise in quarters.
    const rotation = "irot";
    const rotation_angle_mask = 3;
    /// Boxes nest at most this deep before `ispe` (meta, iprp, ipco): a
    /// deeper file is cut short, not followed.
    const depth_max = 4;
};

/// The format `data` starts as, from its first bytes alone (at most 12).
pub fn formatOf(data: []const u8) ?Format {
    const starts = std.mem.startsWith;
    if (starts(u8, data, png.signature)) return .png;
    if (starts(u8, data, jpeg.start_of_image)) return .jpeg;
    if (starts(u8, data, gif.signature_87a) or starts(u8, data, gif.signature_89a)) return .gif;
    if (isWebp(data)) return .webp;
    if (starts(u8, data, bmp.signature)) return .bmp;
    if (starts(u8, data, tiff.signature_little) or starts(u8, data, tiff.signature_big)) {
        return .tiff;
    }
    if (starts(u8, data, qoi.signature)) return .qoi;
    if (isHeif(data)) return .heif;
    return null;
}

fn headerSize(format: Format, data: []const u8) ?Size {
    return switch (format) {
        .png => pngSize(data),
        .jpeg => jpegSize(data),
        .gif => gifSize(data),
        .webp => webpSize(data),
        .bmp => bmpSize(data),
        .tiff => tiffSize(data, if (std.mem.startsWith(u8, data, tiff.signature_little))
            .little
        else
            .big),
        .qoi => qoiSize(data),
        .heif => heifSize(data),
    };
}

fn pngSize(data: []const u8) ?Size {
    if (data.len < png.header_bytes) return null;
    const ihdr = data[png.ihdr_type_offset..][0..png.ihdr_type.len];
    if (!std.mem.eql(u8, ihdr, png.ihdr_type)) return null;
    return .{
        .width_px = int(u32, data, png.width_offset, .big).?,
        .height_px = int(u32, data, png.height_offset, .big).?,
    };
}

fn qoiSize(data: []const u8) ?Size {
    if (data.len < qoi.header_bytes) return null;
    return .{
        .width_px = int(u32, data, qoi.width_offset, .big).?,
        .height_px = int(u32, data, qoi.height_offset, .big).?,
    };
}

/// A RIFF file whose form is WebP.
fn isWebp(data: []const u8) bool {
    if (!std.mem.startsWith(u8, data, riff.signature)) return false;
    if (data.len < riff.chunk_type_offset) return false;
    return std.mem.eql(u8, data[riff.form_offset..riff.chunk_type_offset], riff.webp_form);
}

/// An ISO base media file whose first box is `ftyp` with a HEIF or AVIF
/// major brand. Any `ftyp` was taken: one whose first bytes made it a TGA
/// to the decoder was decoded at the TGA's size, not the `ispe`'s
/// (MYP-608).
fn isHeif(data: []const u8) bool {
    const box_type_end = iso_box.type_offset + iso_box.ftyp.len;
    const brand_end = box_type_end + iso_box.brand_bytes;
    if (data.len < brand_end) return false;
    if (!std.mem.eql(u8, data[iso_box.type_offset..box_type_end], iso_box.ftyp)) return false;
    const brand = data[box_type_end..brand_end];
    for (iso_box.heif_brands) |known| {
        if (std.mem.eql(u8, brand, known)) return true;
    }
    return false;
}

fn bmpSize(data: []const u8) ?Size {
    const info_size = int(u32, data, bmp.info_size_offset, .little) orelse return null;
    if (info_size == bmp.os2_info_size) {
        return .{
            .width_px = int(u16, data, bmp.os2_width_offset, .little) orelse return null,
            .height_px = int(u16, data, bmp.os2_height_offset, .little) orelse return null,
        };
    }
    return .{
        .width_px = @abs(int(i32, data, bmp.width_offset, .little) orelse return null),
        .height_px = @abs(int(i32, data, bmp.height_offset, .little) orelse return null),
    };
}

/// A `T` at `at`, or null past the end.
fn int(comptime T: type, data: []const u8, at: usize, endian: std.builtin.Endian) ?T {
    const int_bytes = @divExact(@typeInfo(T).int.bits, 8);
    if (at > data.len or data.len - at < int_bytes) return null;
    return std.mem.readInt(T, data[at..][0..int_bytes], endian);
}

const jpeg = struct {
    const start_of_image = "\xff\xd8";
    const marker_prefix = 0xff;
    /// Markers are two bytes; most are followed by a 16-bit length that
    /// counts itself.
    const marker_bytes = 2;
    const length_bytes = 2;
    /// A fill byte, and the markers that have no length (TEM, RST0-7, SOI).
    const fill = 0xff;
    const temporary = 0x01;
    const restart_first = 0xd0;
    const start_of_image_marker = 0xd8;
    /// The image's end and the start of its data: no frame header after.
    const end_of_image = 0xd9;
    const start_of_scan = 0xda;
    /// Where EXIF is kept.
    const app1 = 0xe1;
    /// SOF0 to SOF15, without the three markers in that range that are not
    /// frame headers: DHT, JPG and DAC.
    const frame_first = 0xc0;
    const frame_last = 0xcf;
    const huffman_table = 0xc4;
    const extension = 0xc8;
    const arithmetic_conditioning = 0xcc;
    /// In a frame header, after the marker: length, precision, height,
    /// width.
    const frame_height_offset = 5;
    const frame_width_offset = 7;
};

/// The first frame header (SOFn), past the segments before it (EXIF and
/// its thumbnail included).
fn jpegSize(data: []const u8) ?Size {
    var segments: JpegSegments = .{ .data = data };
    while (segments.next()) |segment| {
        if (isJpegFrame(segment.marker)) return jpegFrameSize(data, segment.at);
    }
    return null;
}

/// A JPEG's segments up to its first frame header, as a decoder reads them.
const JpegSegments = struct {
    data: []const u8,
    at: usize = jpeg.start_of_image.len,

    const Segment = struct {
        marker: u8,
        /// Where its marker is.
        at: usize,
        /// Its bytes after the marker and the length.
        body: []const u8,
    };

    /// The next segment with a length, or null at the image's data, its
    /// end, or bytes no decoder reads the same way: a marker of 0x00 (a
    /// decoder takes "FF 00" for a stuffed zero and reads on, a frame
    /// header hidden past it) or a reserved one (MYP-608).
    fn next(segments: *JpegSegments) ?Segment {
        const data = segments.data;
        while (segments.at + jpeg.marker_bytes + jpeg.length_bytes <= data.len) {
            const at = segments.at;
            if (data[at] != jpeg.marker_prefix) return null;
            const marker = data[at + 1];
            switch (marker) {
                jpeg.fill => segments.at += 1,
                jpeg.temporary, jpeg.restart_first...jpeg.start_of_image_marker => {
                    segments.at += jpeg.marker_bytes;
                },
                jpeg.end_of_image, jpeg.start_of_scan => return null,
                0...jpeg.temporary - 1, jpeg.temporary + 1...jpeg.frame_first - 1 => return null,
                else => {
                    const length = int(u16, data, at + jpeg.marker_bytes, .big) orelse return null;
                    if (length < jpeg.length_bytes) return null;
                    const body_at = at + jpeg.marker_bytes + jpeg.length_bytes;
                    const end = at + jpeg.marker_bytes + @as(usize, length);
                    segments.at = end;
                    return .{
                        .marker = marker,
                        .at = at,
                        .body = data[@min(body_at, data.len)..@min(end, data.len)],
                    };
                },
            }
        }
        return null;
    }
};

/// Whether an image is shown turned a quarter from the size `read` gives,
/// its width and height swapped, and where the decoder turns it.
pub const Turn = enum {
    none,
    /// An EXIF orientation of 5 to 8 (JPEG, PNG `eXIf`, WebP `EXIF`, TIFF):
    /// gdk-pixbuf decodes and scales the pixels as stored and the caller
    /// turns them after (MYP-553, MYP-720).
    after_scaling,
    /// HEIF/AVIF `irot` of a quarter on the primary image: the decoder turns
    /// it before it scales, so the size to scale is the turned one
    /// (MYP-720).
    before_scaling,
};

/// The quarter turn `data`'s metadata asks for, as its decoder applies it.
/// Formats without one (GIF, BMP, QOI) are shown as stored.
pub fn quarterTurn(data: []const u8) Turn {
    const format = formatOf(data) orelse return .none;
    const orientation: ?u16 = switch (format) {
        .jpeg => jpegOrientation(data),
        .png => pngOrientation(data),
        .webp => webpOrientation(data),
        .tiff => exifOrientation(data),
        .heif => return if (heifTurnsQuarter(data)) .before_scaling else .none,
        .gif, .bmp, .qoi => null,
    };
    const swapped = if (orientation) |value|
        value >= exif.orientation_swapped_first and value <= exif.orientation_swapped_last
    else
        false;
    return if (swapped) .after_scaling else .none;
}

/// The orientation in a JPEG's EXIF (APP1 before the frame header), or null.
fn jpegOrientation(data: []const u8) ?u16 {
    var segments: JpegSegments = .{ .data = data };
    while (segments.next()) |segment| {
        if (isJpegFrame(segment.marker)) return null;
        if (segment.marker != jpeg.app1) continue;
        if (!std.mem.startsWith(u8, segment.body, exif.signature)) continue;
        return exifOrientation(segment.body[exif.signature.len..]);
    }
    return null;
}

/// The orientation in a PNG's `eXIf` chunk, wherever it is: the decoder
/// takes one after the image data too.
fn pngOrientation(data: []const u8) ?u16 {
    var at: usize = png.signature.len;
    while (true) {
        const length = int(u32, data, at, .big) orelse return null;
        const body_at = at + png.chunk_header_bytes;
        if (body_at > data.len or length > data.len - body_at) return null;
        const kind = data[at + png.chunk_type_offset .. body_at];
        if (std.mem.eql(u8, kind, png.exif_type)) {
            return exifOrientation(data[body_at..][0..length]);
        }
        if (std.mem.eql(u8, kind, png.end_type)) return null;
        at = body_at + length + png.chunk_crc_bytes;
    }
}

/// The orientation in a WebP's `EXIF` chunk. The decoder takes it whether
/// or not VP8X's flags say it is there.
fn webpOrientation(data: []const u8) ?u16 {
    var at: usize = riff.chunk_type_offset;
    while (true) {
        const length = int(u32, data, at + riff.chunk_type_bytes, .little) orelse return null;
        const body_at = at + riff.chunk_header_bytes;
        if (length > data.len - body_at) return null;
        const kind = data[at..][0..riff.chunk_type_bytes];
        if (std.mem.eql(u8, kind, riff.exif_chunk)) {
            return exifOrientation(data[body_at..][0..length]);
        }
        at = body_at + length + (length & 1);
    }
}

const exif = struct {
    /// An APP1 segment that holds EXIF starts so; a TIFF header follows.
    const signature = "Exif\x00\x00";
    const tag_orientation = 0x0112;
    /// Transpose, rotate 90°, transverse, rotate 270°.
    const orientation_swapped_first = 5;
    const orientation_swapped_last = 8;
};

/// The orientation in the first directory of `tiff_data` (EXIF's TIFF
/// header and what follows it), or null.
fn exifOrientation(tiff_data: []const u8) ?u16 {
    const endian: std.builtin.Endian = if (std.mem.startsWith(u8, tiff_data, tiff.signature_little))
        .little
    else if (std.mem.startsWith(u8, tiff_data, tiff.signature_big))
        .big
    else
        return null;
    const directory = int(u32, tiff_data, tiff.first_directory_offset, endian) orelse return null;
    const entry_count = int(u16, tiff_data, directory, endian) orelse return null;
    const entries_at = @as(usize, directory) + tiff.entry_count_bytes;
    for (0..entry_count) |entry_index| {
        const entry = entries_at + entry_index * tiff.entry_bytes;
        const tag = int(u16, tiff_data, entry, endian) orelse return null;
        if (tag != exif.tag_orientation) continue;
        const value_type = int(u16, tiff_data, entry + tiff.entry_type_offset, endian) orelse return null;
        if (value_type != tiff.type_short) return null;
        return int(u16, tiff_data, entry + tiff.entry_value_offset, endian);
    }
    return null;
}

/// SOF0 to SOF15, without the three markers in that range that are not
/// frame headers.
fn isJpegFrame(marker: u8) bool {
    const in_frame_range = marker >= jpeg.frame_first and marker <= jpeg.frame_last;
    const not_a_frame = marker == jpeg.huffman_table or
        marker == jpeg.extension or marker == jpeg.arithmetic_conditioning;
    return in_frame_range and !not_a_frame;
}

/// The size in the frame header whose marker is at `at`.
fn jpegFrameSize(data: []const u8, at: usize) ?Size {
    return .{
        .width_px = int(u16, data, at + jpeg.frame_width_offset, .big) orelse return null,
        .height_px = int(u16, data, at + jpeg.frame_height_offset, .big) orelse return null,
    };
}

const gif = struct {
    const signature_87a = "GIF87a";
    const signature_89a = "GIF89a";
    /// The logical screen descriptor, after the signature.
    const screen_width_offset = 6;
    const screen_height_offset = 8;
    const screen_flags_offset = 10;
    const header_bytes = 13;
    /// In the screen's and an image's flags: a colour table follows, of
    /// 3 << (size + 1) bytes.
    const color_table_flag = 0x80;
    const color_table_size_mask = 7;
    const color_entry_bytes = 3;
    const image_separator = 0x2c;
    const extension_introducer = 0x21;
    /// An image descriptor, after its separator: left, top, width, height
    /// (16-bit each), then flags.
    const image_left_offset = 1;
    const image_top_offset = 3;
    const image_width_offset = 5;
    const image_height_offset = 7;
    const image_flags_offset = 9;
    const image_descriptor_bytes = 10;
    /// The LZW minimum code size byte before an image's data blocks.
    const lzw_size_bytes = 1;
    /// An extension's introducer and label before its data blocks.
    const extension_header_bytes = 2;

    fn colorTableBytes(flags: u8) usize {
        return @as(usize, color_entry_bytes) << @intCast((flags & color_table_size_mask) + 1);
    }
};

/// The logical screen, grown to hold every frame: a frame can be larger.
fn gifSize(data: []const u8) ?Size {
    if (data.len < gif.header_bytes) return null;
    var size: Size = .{
        .width_px = int(u16, data, gif.screen_width_offset, .little) orelse return null,
        .height_px = int(u16, data, gif.screen_height_offset, .little) orelse return null,
    };
    var at: usize = gif.header_bytes;
    const screen_flags = data[gif.screen_flags_offset];
    if (screen_flags & gif.color_table_flag != 0) at += gif.colorTableBytes(screen_flags);
    while (at < data.len) switch (data[at]) {
        gif.image_separator => {
            const left = int(u16, data, at + gif.image_left_offset, .little) orelse break;
            const top = int(u16, data, at + gif.image_top_offset, .little) orelse break;
            const width = int(u16, data, at + gif.image_width_offset, .little) orelse break;
            const height = int(u16, data, at + gif.image_height_offset, .little) orelse break;
            size.width_px = @max(size.width_px, @as(u64, left) + width);
            size.height_px = @max(size.height_px, @as(u64, top) + height);
            const flags_at = at + gif.image_flags_offset;
            const flags = if (flags_at < data.len) data[flags_at] else break;
            at += gif.image_descriptor_bytes;
            if (flags & gif.color_table_flag != 0) at += gif.colorTableBytes(flags);
            at = skipGifBlocks(data, at + gif.lzw_size_bytes) orelse break;
        },
        gif.extension_introducer => {
            at = skipGifBlocks(data, at + gif.extension_header_bytes) orelse break;
        },
        // The trailer, or something no decoder reads past either.
        else => break,
    };
    return size;
}

/// Data sub-blocks: a length byte and that many bytes, until a length of 0.
fn skipGifBlocks(data: []const u8, from: usize) ?usize {
    var at = from;
    while (at < data.len) {
        const block_bytes = data[at];
        at += 1 + @as(usize, block_bytes);
        if (block_bytes == 0) return at;
    }
    return null;
}

const webp = struct {
    /// Lossy: a key frame's 3-byte tag, a start code, 14-bit sizes.
    const lossy_chunk = "VP8 ";
    const lossy_start_code_offset = 23;
    const lossy_start_code = "\x9d\x01\x2a";
    const lossy_width_offset = 26;
    const lossy_height_offset = 28;
    const lossy_size_mask = 0x3fff;
    /// Lossless: a signature byte, then width - 1 and height - 1 in 14 bits
    /// each.
    const lossless_chunk = "VP8L";
    const lossless_signature_offset = 20;
    const lossless_signature = 0x2f;
    const lossless_bits_offset = 21;
    const lossless_header_bytes = 25;
    const lossless_size_bits = 14;
    const lossless_size_mask = 0x3fff;
    /// Extended: width - 1 and height - 1 in 24 bits each.
    const extended_chunk = "VP8X";
    const extended_width_offset = 24;
    const extended_height_offset = 27;
};

fn webpSize(data: []const u8) ?Size {
    const chunk_end = @min(data.len, riff.chunk_type_offset + riff.chunk_type_bytes);
    const chunk = data[riff.chunk_type_offset..chunk_end];
    if (std.mem.eql(u8, chunk, webp.lossy_chunk)) {
        const code_start = @min(data.len, webp.lossy_start_code_offset);
        const code_end = @min(data.len, webp.lossy_start_code_offset + webp.lossy_start_code.len);
        if (!std.mem.eql(u8, data[code_start..code_end], webp.lossy_start_code)) return null;
        const width = int(u16, data, webp.lossy_width_offset, .little) orelse return null;
        const height = int(u16, data, webp.lossy_height_offset, .little) orelse return null;
        return .{
            .width_px = width & webp.lossy_size_mask,
            .height_px = height & webp.lossy_size_mask,
        };
    }
    if (std.mem.eql(u8, chunk, webp.lossless_chunk)) {
        if (data.len < webp.lossless_header_bytes) return null;
        if (data[webp.lossless_signature_offset] != webp.lossless_signature) return null;
        const bits = int(u32, data, webp.lossless_bits_offset, .little) orelse return null;
        return .{
            .width_px = (bits & webp.lossless_size_mask) + 1,
            .height_px = ((bits >> webp.lossless_size_bits) & webp.lossless_size_mask) + 1,
        };
    }
    if (std.mem.eql(u8, chunk, webp.extended_chunk)) {
        const width = int(u24, data, webp.extended_width_offset, .little) orelse return null;
        const height = int(u24, data, webp.extended_height_offset, .little) orelse return null;
        return .{ .width_px = @as(u64, width) + 1, .height_px = @as(u64, height) + 1 };
    }
    return null;
}

const tiff = struct {
    const signature_little = "II*\x00";
    const signature_big = "MM\x00*";
    const first_directory_offset = 4;
    /// A directory: a 16-bit entry count, 12-byte entries, then the next
    /// directory's offset (0: none).
    const entry_count_bytes = 2;
    const entry_bytes = 12;
    /// An entry: tag, type, count, then the value itself when it fits.
    const entry_type_offset = 2;
    const entry_value_offset = 8;
    const tag_image_width = 256;
    const tag_image_length = 257;
    const type_short = 3;
    const type_long = 4;
    /// Directories link to the next; a loop is cut short after this many.
    const directories_max = 64;
};

/// The largest width and height in any directory (pages, reduced copies).
/// Null when one is given in a type other than SHORT or LONG: skipped, a
/// LONG8 width of 9000 in the first directory, which is the one decoded,
/// let a 16×16 one in the next stand for the file (MYP-608).
fn tiffSize(data: []const u8, endian: std.builtin.Endian) ?Size {
    var size: Size = .{ .width_px = 0, .height_px = 0 };
    var directory: usize = int(u32, data, tiff.first_directory_offset, endian) orelse return null;
    var directory_count: usize = 0;
    while (directory != 0 and directory_count < tiff.directories_max) : (directory_count += 1) {
        directory = (tiffDirectory(data, directory, endian, &size) catch return null) orelse break;
    }
    return size;
}

/// Grows `size` to the width and height in the directory at `directory`.
/// Returns where the next directory is (0: none), or null when the file
/// ends first.
fn tiffDirectory(
    data: []const u8,
    directory: usize,
    endian: std.builtin.Endian,
    size: *Size,
) error{UnreadSizeType}!?usize {
    const entry_count = int(u16, data, directory, endian) orelse return null;
    const entries_at = directory + tiff.entry_count_bytes;
    for (0..entry_count) |entry_index| {
        const entry = entries_at + entry_index * tiff.entry_bytes;
        const tag = int(u16, data, entry, endian) orelse break;
        if (tag != tiff.tag_image_width and tag != tiff.tag_image_length) continue;
        const value_at = entry + tiff.entry_value_offset;
        const value_type = int(u16, data, entry + tiff.entry_type_offset, endian) orelse break;
        const value: u64 = switch (value_type) {
            tiff.type_short => int(u16, data, value_at, endian) orelse break,
            tiff.type_long => int(u32, data, value_at, endian) orelse break,
            else => return error.UnreadSizeType,
        };
        if (tag == tiff.tag_image_width) {
            size.width_px = @max(size.width_px, value);
        } else {
            size.height_px = @max(size.height_px, value);
        }
    }
    const next_at = entries_at + @as(usize, entry_count) * tiff.entry_bytes;
    const next = int(u32, data, next_at, endian) orelse return null;
    return next;
}

/// HEIF and AVIF keep each image's size in an `ispe` box (meta, iprp,
/// ipco); a picture made of tiles has one for the whole. The largest.
fn heifSize(data: []const u8) Size {
    var size: Size = .{ .width_px = 0, .height_px = 0 };
    heifSizes(data, 0, data.len, 0, &size);
    return size;
}

/// The boxes between `from` and `end`, `depth` boxes deep: grows `size` to
/// each `ispe` found in them.
fn heifSizes(data: []const u8, from: usize, end: usize, depth: u8, size: *Size) void {
    if (depth > iso_box.depth_max) return;
    var boxes: IsoBoxes = .{ .data = data, .at = from, .end = end };
    while (boxes.next()) |box| {
        const container = std.mem.eql(u8, box.kind, iso_box.item_properties) or
            std.mem.eql(u8, box.kind, iso_box.property_container);
        const spatial_extent = std.mem.eql(u8, box.kind, iso_box.spatial_extent) and
            box.end >= box.body + iso_box.ispe_bytes;
        if (std.mem.eql(u8, box.kind, iso_box.meta)) {
            heifSizes(data, box.body + iso_box.full_box_bytes, box.end, depth + 1, size);
        } else if (container) {
            heifSizes(data, box.body, box.end, depth + 1, size);
        } else if (spatial_extent) {
            const width = int(u32, data, box.body + iso_box.ispe_width_offset, .big).?;
            const height = int(u32, data, box.body + iso_box.ispe_height_offset, .big).?;
            size.width_px = @max(size.width_px, width);
            size.height_px = @max(size.height_px, height);
        }
    }
}

/// The ISO boxes one after another between `at` and `end` (`end` within
/// `data`), up to one whose size does not fit.
const IsoBoxes = struct {
    data: []const u8,
    at: usize,
    end: usize,

    const Box = struct {
        kind: *const [4]u8,
        /// Where its contents start, past its header.
        body: usize,
        /// Where the next box starts.
        end: usize,
    };

    fn next(boxes: *IsoBoxes) ?Box {
        const at = boxes.at;
        if (at + iso_box.header_bytes > boxes.end) return null;
        var box_bytes: u64 = int(u32, boxes.data, at, .big) orelse return null;
        var header_bytes: usize = iso_box.header_bytes;
        if (box_bytes == iso_box.large_size_marker) {
            box_bytes = int(u64, boxes.data, at + iso_box.header_bytes, .big) orelse return null;
            header_bytes = iso_box.large_header_bytes;
        } else if (box_bytes == iso_box.to_end_marker) {
            box_bytes = boxes.end - at;
        }
        if (box_bytes < header_bytes or box_bytes > boxes.end - at) return null;
        boxes.at = at + @as(usize, @intCast(box_bytes));
        return .{
            .kind = boxes.data[at + iso_box.type_offset ..][0..4],
            .body = at + header_bytes,
            .end = boxes.at,
        };
    }

    /// The first box of type `kind` between `from` and `end`.
    fn find(data: []const u8, from: usize, end: usize, kind: []const u8) ?Box {
        var boxes: IsoBoxes = .{ .data = data, .at = from, .end = end };
        while (boxes.next()) |box| {
            if (std.mem.eql(u8, box.kind, kind)) return box;
        }
        return null;
    }
};

/// Whether the primary image of a HEIF/AVIF file has an `irot` of a
/// quarter or three among its properties. Another item's (a thumbnail's)
/// does not turn what is shown.
fn heifTurnsQuarter(data: []const u8) bool {
    const meta = IsoBoxes.find(data, 0, data.len, iso_box.meta) orelse return false;
    const children = meta.body + iso_box.full_box_bytes;
    const pitm = IsoBoxes.find(data, children, meta.end, iso_box.primary_item) orelse return false;
    const iprp = IsoBoxes.find(data, children, meta.end, iso_box.item_properties) orelse
        return false;
    const ipco = IsoBoxes.find(data, iprp.body, iprp.end, iso_box.property_container) orelse
        return false;
    const primary = heifItemId(data, pitm.body, pitm.body + iso_box.primary_item_id_offset) orelse
        return false;
    // One `ipma` per version and flags may follow, an item in one of them
    // only: the first that lists the primary item has its properties.
    var boxes: IsoBoxes = .{ .data = data, .at = iprp.body, .end = iprp.end };
    while (boxes.next()) |box| {
        if (!std.mem.eql(u8, box.kind, iso_box.property_association)) continue;
        if (ipmaTurnsQuarter(data, box, ipco, primary)) |turns| return turns;
    }
    return false;
}

/// Whether `ipma` gives item `primary` an `irot` of an odd number of
/// quarters; null when it does not list the item.
fn ipmaTurnsQuarter(data: []const u8, ipma: IsoBoxes.Box, ipco: IsoBoxes.Box, primary: u32) ?bool {
    // Entries: an item id, a count, then that many indexes.
    const version = if (ipma.body < data.len) data[ipma.body] else return null;
    const flags = int(u24, data, ipma.body + iso_box.ipma_flags_offset, .big) orelse return null;
    const wide = flags & iso_box.ipma_wide_index_flag != 0;
    const index_bytes: usize = if (wide) 2 else 1;
    const entry_count = int(u32, data, ipma.body + iso_box.ipma_entry_count_offset, .big) orelse
        return null;
    var at = ipma.body + iso_box.ipma_entries_offset;
    for (0..entry_count) |_| {
        const item = heifItemIdOfVersion(data, version, at) orelse return null;
        at += if (version == 0) 2 else 4;
        const association_count = if (at < ipma.end) data[at] else return null;
        at += 1;
        if (item != primary) {
            at += @as(usize, association_count) * index_bytes;
            continue;
        }
        for (0..association_count) |_| {
            const index: u16 = if (wide)
                (int(u16, data, at, .big) orelse return false) & iso_box.ipma_wide_index_mask
            else
                (int(u8, data, at, .big) orelse return false) & iso_box.ipma_index_mask;
            at += index_bytes;
            if (heifPropertyTurnsQuarter(data, ipco, index)) return true;
        }
        return false;
    }
    return null;
}

/// The item id at `at` in a full box whose version byte is at `version_at`.
fn heifItemId(data: []const u8, version_at: usize, at: usize) ?u32 {
    const version = if (version_at < data.len) data[version_at] else return null;
    return heifItemIdOfVersion(data, version, at);
}

/// An item id: 16-bit in a version 0 box, 32-bit after.
fn heifItemIdOfVersion(data: []const u8, version: u8, at: usize) ?u32 {
    if (version == 0) {
        const id = int(u16, data, at, .big) orelse return null;
        return id;
    }
    return int(u32, data, at, .big);
}

/// Whether property `index` (1-based; 0 is none) in `ipco` is an `irot`
/// of an odd number of quarters.
fn heifPropertyTurnsQuarter(data: []const u8, ipco: IsoBoxes.Box, index: u16) bool {
    if (index == 0) return false;
    var properties: IsoBoxes = .{ .data = data, .at = ipco.body, .end = ipco.end };
    var property_index: u16 = 1;
    while (properties.next()) |property| : (property_index += 1) {
        // The loop returns at `index`, so the count never passes it.
        if (property_index < index) continue;
        if (!std.mem.eql(u8, property.kind, iso_box.rotation)) return false;
        if (property.body >= property.end) return false;
        const angle = data[property.body] & iso_box.rotation_angle_mask;
        return angle % 2 == 1;
    }
    return false;
}

test "image sizes are read from headers" {
    const testing = std.testing;
    // PNG: IHDR right after the signature.
    const png_file = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x4e\x20\x00\x00\x4e\x20\x08\x02";
    try testing.expectEqual(Size{ .width_px = 20000, .height_px = 20000 }, read(png_file).?);
    // JPEG: an APP1 segment, then SOF0 (height before width).
    const jpeg_file = "\xff\xd8\xff\xe1\x00\x04ab\xff\xc0\x00\x11\x08\x0b\xb8\x0f\xa0\x03";
    try testing.expectEqual(Size{ .width_px = 4000, .height_px = 3000 }, read(jpeg_file).?);
    try testing.expect(read("\xff\xd8\xff\xda\x00\x04") == null);
    // GIF: a 1×1 screen, a 300×200 frame at (10, 5).
    const gif_file = "GIF89a\x01\x00\x01\x00\x00\x00\x00" ++
        "\x2c\x0a\x00\x05\x00\x2c\x01\xc8\x00\x00\x02\x01\x00\x00\x3b";
    try testing.expectEqual(Size{ .width_px = 310, .height_px = 205 }, read(gif_file).?);
    // WebP, lossless: 14 bits each, minus one.
    const webp_file = "RIFF\x00\x00\x00\x00WEBPVP8L\x00\x00\x00\x00\x2f" ++ "\x63\x00\x19\x00";
    try testing.expectEqual(Size{ .width_px = 100, .height_px = 101 }, read(webp_file).?);
    const webp_extended_file = "RIFF\x00\x00\x00\x00WEBPVP8X\x0a\x00\x00\x00\x00\x00\x00\x00" ++
        "\x1f\x4e\x00\x1f\x4e\x00";
    const webp_extended_size = read(webp_extended_file).?;
    try testing.expectEqual(Size{ .width_px = 20000, .height_px = 20000 }, webp_extended_size);
    // BMP, stored top-down.
    const bmp_file = "BM" ++ @as([12]u8, @splat(0)) ++ "\x28\x00\x00\x00" ++ "\x20\x4e\x00\x00" ++
        "\xe0\xb1\xff\xff";
    try testing.expectEqual(Size{ .width_px = 20000, .height_px = 20000 }, read(bmp_file).?);
    // TIFF, little-endian: one directory, width SHORT, height LONG.
    const tiff_file = "II*\x00\x08\x00\x00\x00" ++ "\x02\x00" ++
        "\x00\x01\x03\x00\x01\x00\x00\x00\x40\x1f\x00\x00" ++
        "\x01\x01\x04\x00\x01\x00\x00\x00\x40\x1f\x00\x00" ++ "\x00\x00\x00\x00";
    try testing.expectEqual(Size{ .width_px = 8000, .height_px = 8000 }, read(tiff_file).?);
    // HEIF: ftyp, then meta > iprp > ipco > ispe.
    const ispe = "\x00\x00\x00\x14ispe\x00\x00\x00\x00\x00\x00\x30\x00\x00\x00\x20\x00";
    const ipco = "\x00\x00\x00\x1cipco" ++ ispe;
    const iprp = "\x00\x00\x00\x24iprp" ++ ipco;
    const heif = "\x00\x00\x00\x10ftypheic\x00\x00\x00\x00" ++
        "\x00\x00\x00\x30meta\x00\x00\x00\x00" ++ iprp;
    try testing.expectEqual(Size{ .width_px = 0x3000, .height_px = 0x2000 }, read(heif).?);
    // Not an image, cut short, or empty.
    try testing.expect(read("hello") == null);
    try testing.expect(read(png_file[0..20]) == null);
    try testing.expect(read("GIF89a\x00\x00\x00\x00\x00\x00\x00") == null);
}

test "headers a decoder reads otherwise are not read (MYP-608)" {
    const testing = std.testing;
    const sof0_16 = "\xff\xc0\x00\x11\x08\x00\x10\x00\x10\x03";
    // JPEG: "FF 00" is a stuffed zero to a decoder, which reads on byte by
    // byte; it is no segment with a length to skip.
    try testing.expect(read("\xff\xd8\xff\x00\x00\x04ab" ++ sof0_16) == null);
    // A reserved marker neither.
    try testing.expect(read("\xff\xd8\xff\x02\x00\x04ab" ++ sof0_16) == null);
    try testing.expectEqual(
        Size{ .width_px = 16, .height_px = 16 },
        read("\xff\xd8\xff\xe1\x00\x04ab" ++ sof0_16).?,
    );
    // TIFF: a width in LONG8 (16) is not skipped for the next directory's.
    const tiff_long8 = "II*\x00\x08\x00\x00\x00" ++ "\x02\x00" ++
        "\x00\x01\x10\x00\x01\x00\x00\x00\x28\x23\x00\x00" ++
        "\x01\x01\x03\x00\x01\x00\x00\x00\x10\x00\x00\x00" ++ "\x26\x00\x00\x00" ++
        "\x02\x00" ++
        "\x00\x01\x03\x00\x01\x00\x00\x00\x10\x00\x00\x00" ++
        "\x01\x01\x03\x00\x01\x00\x00\x00\x10\x00\x00\x00" ++ "\x00\x00\x00\x00";
    try testing.expect(read(tiff_long8) == null);
    // HEIF: an `ftyp` box with a brand that is not an image's.
    const ispe = "\x00\x00\x00\x14ispe\x00\x00\x00\x00\x00\x00\x00\x10\x00\x00\x00\x10";
    const ipco = "\x00\x00\x00\x1cipco" ++ ispe;
    const iprp = "\x00\x00\x00\x24iprp" ++ ipco;
    const meta = "\x00\x00\x00\x30meta\x00\x00\x00\x00" ++ iprp;
    try testing.expect(read("\x00\x00\x00\x10ftypxxxx\x00\x00\x00\x00" ++ meta) == null);
    try testing.expectEqual(
        Header{ .format = .heif, .size = .{ .width_px = 16, .height_px = 16 } },
        readHeader("\x00\x00\x00\x10ftypavif\x00\x00\x00\x00" ++ meta).?,
    );
}

test "a JPEG's EXIF orientation says whether its sides swap (MYP-553)" {
    const testing = std.testing;
    const sof0 = "\xff\xc0\x00\x11\x08\x00\x64\x00\xc8\x03";
    // APP1: "Exif\0\0", a TIFF header, one directory with Orientation.
    const exif_little = "Exif\x00\x00II*\x00\x08\x00\x00\x00\x01\x00" ++
        "\x12\x01\x03\x00\x01\x00\x00\x00\x06\x00\x00\x00\x00\x00\x00\x00";
    const app1_little = "\xff\xe1\x00" ++ [_]u8{2 + exif_little.len} ++ exif_little;
    try testing.expectEqual(Turn.after_scaling, quarterTurn("\xff\xd8" ++ app1_little ++ sof0));
    const exif_big = "Exif\x00\x00MM\x00*\x00\x00\x00\x08\x00\x01" ++
        "\x01\x12\x00\x03\x00\x00\x00\x01\x00\x08\x00\x00\x00\x00\x00\x00";
    const app1_big = "\xff\xe1\x00" ++ [_]u8{2 + exif_big.len} ++ exif_big;
    try testing.expectEqual(Turn.after_scaling, quarterTurn("\xff\xd8" ++ app1_big ++ sof0));
    // Upright (1) or turned a half (3): the sides stay.
    var upright = ("\xff\xd8" ++ app1_little ++ sof0).*;
    const orientation_at = std.mem.find(u8, &upright, "\x12\x01\x03\x00").? + 8;
    for ([_]u8{ 1, 3 }) |orientation| {
        upright[orientation_at] = orientation;
        try testing.expectEqual(Turn.none, quarterTurn(&upright));
    }
    // No EXIF, or after the frame header, or not a JPEG.
    try testing.expectEqual(Turn.none, quarterTurn("\xff\xd8" ++ sof0));
    try testing.expectEqual(Turn.none, quarterTurn("\xff\xd8" ++ sof0 ++ app1_little));
    try testing.expectEqual(Turn.none, quarterTurn(exif_little));
    // The size read stays the stored one.
    try testing.expectEqual(
        Size{ .width_px = 200, .height_px = 100 },
        read("\xff\xd8" ++ app1_little ++ sof0).?,
    );
}

/// An ISO box of type `kind` around `body`, for tests.
fn testIsoBox(comptime kind: *const [4]u8, comptime body: []const u8) []const u8 {
    comptime {
        var size: [4]u8 = undefined;
        std.mem.writeInt(u32, &size, iso_box.header_bytes + body.len, .big);
        const box = size ++ kind.* ++ body[0..body.len].*;
        return &box;
    }
}

test "PNG, WebP, TIFF and HEIF turns are read as their decoders apply them (MYP-720)" {
    const testing = std.testing;
    // A TIFF header and one directory with Orientation 6, as EXIF keeps it.
    const tiff_exif = "II*\x00\x08\x00\x00\x00\x01\x00" ++
        "\x12\x01\x03\x00\x01\x00\x00\x00\x06\x00\x00\x00" ++ "\x00\x00\x00\x00";
    const exif_length = [_]u8{ 0, 0, 0, tiff_exif.len };
    // PNG: an `eXIf` chunk, before the image data or after it; not after
    // IEND, nor with APP1's "Exif" prefix, which the decoder ignores.
    const ihdr = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x0f\xc0\x00\x00\x0b\xd0" ++
        "\x08\x02\x00\x00\x00" ++ "crc!";
    const idat = "\x00\x00\x00\x01IDAT\x00crc!";
    const iend = "\x00\x00\x00\x00IENDcrc!";
    const png_exif = exif_length ++ "eXIf" ++ tiff_exif ++ "crc!";
    try testing.expectEqual(Turn.after_scaling, quarterTurn(ihdr ++ png_exif ++ idat ++ iend));
    try testing.expectEqual(Turn.after_scaling, quarterTurn(ihdr ++ idat ++ png_exif ++ iend));
    try testing.expectEqual(Turn.none, quarterTurn(ihdr ++ idat ++ iend ++ png_exif));
    const prefixed_length = [_]u8{ 0, 0, 0, tiff_exif.len + 6 };
    const png_prefixed = prefixed_length ++ "eXIfExif\x00\x00" ++ tiff_exif ++ "crc!";
    try testing.expectEqual(Turn.none, quarterTurn(ihdr ++ png_prefixed ++ idat ++ iend));
    try testing.expectEqual(Turn.none, quarterTurn(ihdr ++ idat ++ iend));
    // WebP: an `EXIF` chunk after an odd-length one (padded to even).
    const vp8l = "VP8L\x05\x00\x00\x00\x2f\x63\x00\x19\x00" ++ "\x00";
    const webp_exif = "EXIF" ++ [_]u8{ tiff_exif.len, 0, 0, 0 } ++ tiff_exif;
    const webp_file = "RIFF\x00\x00\x00\x00WEBP" ++ vp8l ++ webp_exif;
    try testing.expectEqual(Turn.after_scaling, quarterTurn(webp_file));
    try testing.expectEqual(Size{ .width_px = 100, .height_px = 101 }, read(webp_file).?);
    try testing.expectEqual(Turn.none, quarterTurn("RIFF\x00\x00\x00\x00WEBP" ++ vp8l));
    // TIFF: Orientation in the first directory, next to the size.
    const tiff_file = "II*\x00\x08\x00\x00\x00" ++ "\x03\x00" ++
        "\x00\x01\x03\x00\x01\x00\x00\x00\xc0\x0f\x00\x00" ++
        "\x01\x01\x03\x00\x01\x00\x00\x00\xd0\x0b\x00\x00" ++
        "\x12\x01\x03\x00\x01\x00\x00\x00\x06\x00\x00\x00" ++ "\x00\x00\x00\x00";
    try testing.expectEqual(Turn.after_scaling, quarterTurn(tiff_file));
    try testing.expectEqual(Size{ .width_px = 4032, .height_px = 3024 }, read(tiff_file).?);
    // HEIF: `irot` of a quarter among the primary item's properties (1 is
    // `ispe`, 2 is `irot`), in 8- or 16-bit associations; on another item
    // only (a thumbnail), it does not turn what is shown.
    const Heif = struct {
        const ftyp = "\x00\x00\x00\x10ftypheic\x00\x00\x00\x00";
        const ispe = testIsoBox("ispe", "\x00\x00\x00\x00\x00\x00\x0f\xc0\x00\x00\x0b\xd0");
        const pitm = testIsoBox("pitm", "\x00\x00\x00\x00\x00\x01");

        fn file(comptime angle: []const u8, comptime ipma_body: []const u8) []const u8 {
            comptime {
                const ipco = testIsoBox("ipco", ispe ++ testIsoBox("irot", angle));
                const iprp = testIsoBox("iprp", ipco ++ testIsoBox("ipma", ipma_body));
                return ftyp ++ testIsoBox("meta", "\x00\x00\x00\x00" ++ pitm ++ iprp);
            }
        }

        const primary_turned = file("\x01", "\x00\x00\x00\x00\x00\x00\x00\x02" ++
            "\x00\x01\x02\x81\x82" ++ "\x00\x02\x01\x01");
        const wide_turned = file("\x01", "\x00\x00\x00\x01\x00\x00\x00\x01" ++
            "\x00\x01\x02\x80\x01\x80\x02");
        const thumbnail_turned = file("\x01", "\x00\x00\x00\x00\x00\x00\x00\x02" ++
            "\x00\x01\x01\x81" ++ "\x00\x02\x02\x01\x82");
        /// A half turn keeps the sides.
        const half_turned = file("\x02", "\x00\x00\x00\x00\x00\x00\x00\x01" ++
            "\x00\x01\x02\x81\x82");
        /// Two `ipma`: the thumbnail's (8-bit indexes), then the primary
        /// item's (16-bit, flag 1).
        const second_ipma_turned = blk: {
            const ipco = testIsoBox("ipco", ispe ++ testIsoBox("irot", "\x01"));
            const thumbnail = testIsoBox("ipma", "\x00\x00\x00\x00\x00\x00\x00\x01" ++
                "\x00\x02\x01\x81");
            const primary = testIsoBox("ipma", "\x00\x00\x00\x01\x00\x00\x00\x01" ++
                "\x00\x01\x02\x80\x01\x80\x02");
            const iprp = testIsoBox("iprp", ipco ++ thumbnail ++ primary);
            break :blk ftyp ++ testIsoBox("meta", "\x00\x00\x00\x00" ++ pitm ++ iprp);
        };
    };
    try testing.expectEqual(Turn.before_scaling, quarterTurn(Heif.primary_turned));
    const heif_size = read(Heif.primary_turned).?;
    try testing.expectEqual(Size{ .width_px = 4032, .height_px = 3024 }, heif_size);
    try testing.expectEqual(Turn.before_scaling, quarterTurn(Heif.wide_turned));
    try testing.expectEqual(Turn.none, quarterTurn(Heif.thumbnail_turned));
    try testing.expectEqual(Turn.none, quarterTurn(Heif.half_turned));
    try testing.expectEqual(Turn.before_scaling, quarterTurn(Heif.second_ipma_turned));
}

test "jpegSize handles maximum-length segments without overflowing u16" {
    const testing = std.testing;
    // Truncated APP2 segment declaring 0xFFFF bytes used to overflow u16.
    try testing.expect(read("\xff\xd8\xff\xe2\xff\xff") == null);

    // Complete APP2 segments of 0xFFFE and 0xFFFF bytes followed by SOF0 (4000x3000).
    for ([_]u16{ 0xfffe, 0xffff }) |seg_len| {
        const sof0 = "\xff\xc0\x00\x11\x08\x0b\xb8\x0f\xa0\x03";
        const total = 2 + 2 + @as(usize, seg_len) + sof0.len;
        const buf = try testing.allocator.alloc(u8, total);
        defer testing.allocator.free(buf);
        @memset(buf, 0);
        buf[0] = 0xff;
        buf[1] = 0xd8;
        buf[2] = 0xff;
        buf[3] = 0xe2;
        std.mem.writeInt(u16, buf[4..6], seg_len, .big);
        @memcpy(buf[4 + @as(usize, seg_len) ..], sof0);
        try testing.expectEqual(Size{ .width_px = 4000, .height_px = 3000 }, read(buf).?);
    }
}

fn fuzzImageSize(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [4096]u8 = undefined;
    const bytes = buffer[0..smith.slice(&buffer)];
    _ = read(bytes);
    _ = quarterTurn(bytes);
}

test "fuzz: image_size.read and quarterTurn never panic on arbitrary headers" {
    const corpus = [_][]const u8{
        "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x4e\x20\x00\x00\x4e\x20\x08\x02",
        "\xff\xd8\xff\xe2\xff\xff",
        "\xff\xd8\xff\xe1\x00\x04ab\xff\xc0\x00\x11\x08\x0b\xb8\x0f\xa0\x03",
        "GIF89a\x01\x00\x01\x00\x00\x00\x00\x2c\x0a\x00\x05\x00\x2c\x01\xc8\x00\x00\x02\x01\x00\x00\x3b",
        "RIFF\x00\x00\x00\x00WEBPVP8L\x00\x00\x00\x00\x2f\x63\x00\x19\x00",
        "II*\x00\x08\x00\x00\x00\x02\x00\x00\x01\x03\x00\x01\x00\x00\x00\x40\x1f\x00\x00",
        "\x00\x00\x00\x10ftypheic\x00\x00\x00\x00\x00\x00\x00\x30meta\x00\x00\x00\x00",
    };
    try std.testing.fuzz({}, fuzzImageSize, .{ .corpus = &corpus });
}
