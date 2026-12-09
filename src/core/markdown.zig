//! A small Markdown subset to Pango markup, for extension detail panes.
//!
//! Blocks: `#` to `######` headings (`###` and deeper alike), `-`/`*`/`+`
//! and `1.` lists, `>` quotes, fenced code (```), `---` rules, paragraphs.
//! Inline: **bold**, *italic* and _italic_, ***bold italic***, `code`,
//! [links](url). Everything else is text, escaped:
//! the output is always valid markup, whatever the input (an unclosed
//! marker stays as it was typed).

const std = @import("std");
const assert = std.debug.assert;

pub const Error = std.Io.Writer.Error;

/// Writes `source` as Pango markup.
pub fn toMarkup(writer: *std.Io.Writer, source: []const u8) Error!void {
    var in_code = false;
    var first = true;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trimEnd(u8, line_raw, "\r");
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (std.mem.startsWith(u8, trimmed, "```")) {
            in_code = !in_code;
            continue;
        }
        if (!first) try writer.writeByte('\n');
        first = false;
        if (in_code) {
            try writer.writeAll("<tt>");
            try escape(writer, line);
            try writer.writeAll("</tt>");
        } else {
            try writeBlock(writer, line, trimmed);
        }
    }
}

/// One line outside a code block: a heading, a rule, a list item, a quote
/// or a paragraph line.
fn writeBlock(writer: *std.Io.Writer, line: []const u8, trimmed: []const u8) Error!void {
    if (heading(trimmed)) |title| {
        try writer.writeAll(switch (title.level) {
            1 => "<span size=\"x-large\" weight=\"bold\">",
            2 => "<span size=\"large\" weight=\"bold\">",
            else => "<span weight=\"bold\">",
        });
        try writeSpans(writer, title.text, 0);
        try writer.writeAll("</span>");
    } else if (isRule(trimmed)) {
        try writer.writeAll("<span fgalpha=\"40%\">────────────────</span>");
    } else if (bullet(trimmed)) |rest| {
        try writer.writeAll("  •  ");
        try writeSpans(writer, rest, 0);
    } else if (numbered(trimmed)) |item| {
        try writer.writeAll("  ");
        try escape(writer, item.number);
        try writer.writeAll("  ");
        try writeSpans(writer, item.text, 0);
    } else if (std.mem.startsWith(u8, trimmed, ">")) {
        try writer.writeAll("<span fgalpha=\"70%\"><i>");
        try writeSpans(writer, std.mem.trimStart(u8, trimmed[1..], " "), 0);
        try writer.writeAll("</i></span>");
    } else {
        try writeSpans(writer, line, 0);
    }
}

const Heading = struct { level: u8, text: []const u8 };

/// Markdown has six levels of heading; past the third they all look alike.
const heading_level_max = 6;

fn heading(line: []const u8) ?Heading {
    var level: usize = 0;
    while (level < line.len and line[level] == '#') {
        level += 1;
        if (level > heading_level_max) return null;
    }
    if (level == 0) return null;
    // "#" alone, or "#title" with no space, is text.
    if (level == line.len) return null;
    if (line[level] != ' ') return null;
    var text = std.mem.trim(u8, line[level..], " ");
    // CommonMark strips trailing '#' only when preceded by a space (keep "Learn C#", "F#").
    const without_hashes = std.mem.trimEnd(u8, text, "#");
    if (without_hashes.len < text.len) {
        if (without_hashes.len == 0) {
            text = "";
        } else if (without_hashes[without_hashes.len - 1] == ' ') {
            text = std.mem.trimEnd(u8, without_hashes, " ");
        }
    }
    return .{ .level = @intCast(@min(level, 3)), .text = text };
}

/// Three or more of one marker, spaces between allowed ("- - -"): a lone
/// "-" followed by spaces is an empty list item, not a rule.
fn isRule(line: []const u8) bool {
    if (line.len < 3) return false;
    const marker = line[0];
    if (std.mem.findScalar(u8, "-*_", marker) == null) return false;
    var markers: usize = 0;
    for (line) |char| {
        if (char == marker) {
            markers += 1;
        } else if (char != ' ') {
            return false;
        }
    }
    return markers >= 3;
}

fn bullet(line: []const u8) ?[]const u8 {
    if (line.len < 2) return null;
    if (std.mem.findScalar(u8, "-*+", line[0]) == null) return null;
    if (line[1] != ' ') return null;
    return line[2..];
}

/// A list item's number has at most this many digits: "123456789." is one,
/// a longer run of digits is a paragraph that starts with a number.
const item_number_digits_max = 9;

fn numbered(line: []const u8) ?struct { number: []const u8, text: []const u8 } {
    var digits_len: usize = 0;
    while (digits_len < line.len and std.ascii.isDigit(line[digits_len])) digits_len += 1;
    if (digits_len == 0) return null;
    if (digits_len > item_number_digits_max) return null;
    // A "." and a space after the digits, with room for both.
    if (digits_len + 1 >= line.len) return null;
    if (line[digits_len] != '.') return null;
    if (line[digits_len + 1] != ' ') return null;
    return .{ .number = line[0 .. digits_len + 1], .text = line[digits_len + 2 ..] };
}

/// Spans nest at most this deep: one ends at the next occurrence of its own
/// marker, so "**" holds no "**", "*" no "*" and "_" no "_".
const span_depth_max = 3;

/// Inline spans of one line; `depth` spans around it.
fn writeSpans(writer: *std.Io.Writer, line: []const u8, depth: u8) Error!void {
    assert(depth <= span_depth_max);
    // Searches for closing markers, each picking up where the last ended.
    var triple_star: Finder = .{ .marker = "***", .after_text = true };
    var triple_double: TripleDoubleStar = .{};
    var bold: Finder = .{ .marker = "**", .after_text = true };
    var star: Finder = .{ .marker = "*", .after_text = true, .single_marker_only = true };
    var underscore: Finder = .{
        .marker = "_",
        .after_text = true,
        .not_before_alnum = true,
        .single_marker_only = true,
    };
    var links: Link = .{};
    var index: usize = 0;
    while (index < line.len) {
        const char = line[index];
        if (char == '`') {
            // Unclosed, it has no "`" after it: no later one searches again.
            if (std.mem.findScalarPos(u8, line, index + 1, '`')) |end| {
                try writer.writeAll("<tt>");
                try escape(writer, line[index + 1 .. end]);
                try writer.writeAll("</tt>");
                index = end + 1;
                continue;
            }
        } else if (depth + 2 <= span_depth_max and char == '*' and
            index + 2 < line.len and line[index + 1] == '*' and line[index + 2] == '*')
        {
            if (closing(line, index + 3, &triple_star)) |end| {
                try writer.writeAll("<b><i>");
                try writeSpans(writer, line[index + 3 .. end], depth + 2);
                try writer.writeAll("</i></b>");
                index = end + 3;
                continue;
            }
        } else if (depth < span_depth_max and char == '*' and
            index + 1 < line.len and line[index + 1] == '*')
        {
            if (closing(line, index + 2, &bold)) |end| {
                // `**bold *italic***`: when closing on a `***` run and the
                // inner text opens a single `*`, let the first `*` close the
                // inner italic span and the last `**` close bold (MYP-773).
                const shared_triple = end + 2 < line.len and line[end + 2] == '*' and
                    hasUnclosedSingleStar(line[index + 2 .. end]);
                const inner_end = if (shared_triple) end + 1 else end;
                try writer.writeAll("<b>");
                try writeSpans(writer, line[index + 2 .. inner_end], depth + 1);
                try writer.writeAll("</b>");
                index = if (shared_triple) end + 3 else end + 2;
                continue;
            }
        } else if (depth < span_depth_max and (char == '*' or char == '_')) {
            // Not inside a word or double underscore for "_" (snake_case and __init__.py stay as is).
            const after_word_char = index > 0 and std.ascii.isAlphanumeric(line[index - 1]);
            const adjacent_underscore = (index > 0 and line[index - 1] == '_') or
                (index + 1 < line.len and line[index + 1] == '_');
            const skip_underscore = char == '_' and (after_word_char or adjacent_underscore);
            const finder = if (char == '*') &star else &underscore;
            const end_maybe = if (skip_underscore) null else closing(line, index + 1, finder);
            // `*italic **bold***`: allow the final `*` of a `***` run to close
            // an outer italic span when the inner text opens `**` (MYP-773).
            const triple_maybe = if (char == '*') closing(line, index + 1, &triple_star) else null;
            if (triple_maybe) |triple_end| {
                const triple_first = end_maybe == null or triple_end < end_maybe.?;
                if (triple_first and triple_double.has(line, index + 1, triple_end)) {
                    try writer.writeAll("<i>");
                    try writeSpans(writer, line[index + 1 .. triple_end + 2], depth + 1);
                    try writer.writeAll("</i>");
                    index = triple_end + 3;
                    continue;
                }
            }
            if (end_maybe) |end| {
                try writer.writeAll("<i>");
                try writeSpans(writer, line[index + 1 .. end], depth + 1);
                try writer.writeAll("</i>");
                index = end + 1;
                continue;
            }
        } else if (char == '[') {
            if (links.at(line, index)) |link| {
                try writer.writeAll("<a href=\"");
                try escape(writer, link.url);
                try writer.writeAll("\">");
                try escape(writer, link.text);
                try writer.writeAll("</a>");
                index = link.end;
                continue;
            }
        }
        // Text up to the next character that may open a span, whole: a
        // character of several bytes is escaped in one piece.
        const next = std.mem.findAnyPos(u8, line, index + 1, "`*_[") orelse line.len;
        try escape(writer, line[index..next]);
        index = next;
    }
}

/// Where a span opened just before `from` closes: not right after the
/// opening, not after a space (so "a * b * c" stays text).
fn closing(line: []const u8, from: usize, marker: *Finder) ?usize {
    if (from >= line.len) return null;
    if (line[from] == ' ') return null;
    return marker.next(line, from + 1);
}

/// True if `slice` has an odd number of isolated `*` markers (an unclosed
/// italic opener before a shared `***` closing run, MYP-773).
fn hasUnclosedSingleStar(slice: []const u8) bool {
    var open = false;
    var i: usize = 0;
    while (i < slice.len) {
        if (slice[i] == '`') {
            i = (std.mem.findScalarPos(u8, slice, i + 1, '`') orelse return open) + 1;
            continue;
        }
        if (slice[i] == '*') {
            var end = i;
            while (end < slice.len and slice[end] == '*') end += 1;
            if (end - i == 1) {
                if (!open) {
                    if (end < slice.len and slice[end] != ' ') open = true;
                } else if (i > 0 and slice[i - 1] != ' ') {
                    open = false;
                }
            }
            i = end;
            continue;
        }
        i += 1;
    }
    return open;
}

/// Maximum total bytes `TripleDoubleStar` may scan per line, as a multiple of
/// `line.len`. Past this cap, further rescans treat the run as having no `**`
/// (plain text), keeping rendering linear even when unclosed `*` markers are
/// separated by `**` or `` ` `` before a trailing `***`.
const double_star_scan_factor = 32;

/// Memoizes whether `line[start..triple_end]` has an unclosed `**` opener
/// outside inline code (before a shared `***` closing run, MYP-773), so
/// repeated unclosed `*` markers before the same `***` do not rescan to
/// `triple_end` (quadratic).
const TripleDoubleStar = struct {
    checked_start: usize = 0,
    checked_end: ?usize = null,
    has_double: bool = false,
    scanned_bytes: usize = 0,

    fn has(cache: *TripleDoubleStar, line: []const u8, start: usize, triple_end: usize) bool {
        assert(start <= triple_end and triple_end <= line.len);
        if (cache.checked_end == triple_end and start >= cache.checked_start) {
            if (!gapCanChangeState(line, cache.checked_start, start, triple_end)) {
                cache.checked_start = start;
                return cache.has_double;
            }
        }
        const scan_budget = line.len *| double_star_scan_factor;
        if (cache.scanned_bytes >= scan_budget) {
            cache.checked_end = null;
            return false;
        }
        const result = hasDoubleStar(line[start..triple_end]);
        cache.scanned_bytes +|= triple_end - start;
        cache.checked_start = start;
        cache.checked_end = triple_end;
        cache.has_double = result;
        return result;
    }
};

/// Whether scanning `line[start..end]` could diverge from the cached scan of
/// `line[cached_start..end]`: any `` ` `` or `**` starting in the gap
/// `[cached_start, start)` (including a `**` straddling `start`) can change
/// the `**`-open state or backtick pairing.
fn gapCanChangeState(line: []const u8, cached_start: usize, start: usize, end: usize) bool {
    assert(cached_start <= start and start <= end);
    if (cached_start == start) return false;
    if (std.mem.findScalar(u8, line[cached_start..start], '`') != null) return true;
    const star_end = @min(start + 1, end);
    return std.mem.find(u8, line[cached_start..star_end], "**") != null;
}

/// True if `slice` contains an unclosed `**` opener outside inline code
/// (before a shared `***` closing run, MYP-773).
fn hasDoubleStar(slice: []const u8) bool {
    var open = false;
    var i: usize = 0;
    while (i < slice.len) {
        if (slice[i] == '`') {
            i = (std.mem.findScalarPos(u8, slice, i + 1, '`') orelse return open) + 1;
            continue;
        }
        if (slice[i] == '*' and i + 1 < slice.len and slice[i + 1] == '*') {
            if (!open) {
                if (i + 2 < slice.len and slice[i + 2] != ' ') open = true;
            } else if (i > 0 and slice[i - 1] != ' ') {
                open = false;
            }
            i += 2;
            continue;
        }
        i += 1;
    }
    return open;
}

/// Searches one line for `marker` from positions that only grow (the line
/// is read left to right), each starting where the last one stopped. Every
/// unclosed marker searched the rest of the line again: quadratic, 6 s for
/// a 400 KB line, in a Lua call the time limit cannot stop.
const Finder = struct {
    marker: []const u8,
    /// Only matches right after something other than a space.
    after_text: bool = false,
    /// Closing '_' must not be immediately followed by an alphanumeric char.
    not_before_alnum: bool = false,
    /// Closing marker must not be part of a repeated run (`**` or `__`).
    single_marker_only: bool = false,
    /// The first match at or after `from` (null: none), once searched.
    from: usize = 0,
    found: ?usize = null,
    searched: bool = false,

    fn next(finder: *Finder, line: []const u8, from: usize) ?usize {
        if (finder.searched) {
            assert(from >= finder.from);
            const found = finder.found orelse return null;
            if (from <= found) return found;
        }
        var search_from = from;
        finder.found = while (std.mem.findPos(u8, line, search_from, finder.marker)) |match| {
            const after = match + finder.marker.len;
            const ok_after_text = !finder.after_text or (match > 0 and line[match - 1] != ' ');
            const ok_not_alnum = !finder.not_before_alnum or
                after >= line.len or !std.ascii.isAlphanumeric(line[after]);
            const ok_single_marker = !finder.single_marker_only or blk: {
                const m = finder.marker[0];
                break :blk (match == 0 or line[match - 1] != m) and (after >= line.len or line[after] != m);
            };
            if (ok_after_text and ok_not_alnum and ok_single_marker) break match;
            if (finder.single_marker_only) {
                const m = finder.marker[0];
                var skip = after;
                while (skip < line.len and line[skip] == m) skip += 1;
                search_from = skip;
            } else {
                search_from = match + 1;
            }
        } else null;
        finder.from = from;
        finder.searched = true;
        return finder.found;
    }
};

/// Parentheses a link's URL may nest, as CommonMark's reference parser
/// allows. The bound keeps the URL scans linear: a scan that goes on holds
/// every failed link it passed open, so no more than this many failed
/// scans cover any one place. Unbounded, each "[a](https://(" of a long
/// line scanned the rest of it (6 ms for a 20 KB row, quadratic).
const url_parens_depth_max = 32;

/// `[text](url)` links of one line, searched like `Finder`'s markers.
const Link = struct {
    close: Finder = .{ .marker = "]" },
    paren: Finder = .{ .marker = ")" },
    /// The last URL scan: where it started and the ")" it found (null:
    /// none). Every "[" before the same "](" scans from the same place.
    scanned_from: ?usize = null,
    scanned_end: ?usize = null,

    fn at(link: *Link, line: []const u8, start: usize) ?struct {
        text: []const u8,
        url: []const u8,
        end: usize,
    } {
        const close = link.close.next(line, start + 1) orelse return null;
        if (close + 1 >= line.len) return null;
        if (line[close + 1] != '(') return null;
        // Any other scheme stays text: check prefix first in O(1).
        if (!linkAllowed(line[close + 2 ..])) return null;
        _ = link.paren.next(line, close + 2) orelse return null;
        if (link.scanned_from != close + 2) {
            link.scanned_from = close + 2;
            link.scanned_end = urlEnd(line, close + 2);
        }
        const paren_end = link.scanned_end orelse return null;
        const url = line[close + 2 .. paren_end];
        if (url.len == 0) return null;
        return .{ .text = line[start + 1 .. close], .url = url, .end = paren_end + 1 };
    }

    /// The ")" that closes a URL starting at `from`, with its parentheses
    /// balanced, no space and at most `url_parens_depth_max` deep; null when
    /// there is none.
    fn urlEnd(line: []const u8, from: usize) ?usize {
        var depth: usize = 0;
        for (line[from..], from..) |char, i| {
            switch (char) {
                ' ' => return null,
                '(' => {
                    depth += 1;
                    if (depth > url_parens_depth_max) return null;
                },
                ')' => {
                    if (depth == 0) return i;
                    depth -= 1;
                },
                else => {},
            }
        }
        return null;
    }
};

/// The schemes a link may have: web pages and mail.
const link_schemes = [_][]const u8{ "https://", "http://", "mailto:" };

fn linkAllowed(url: []const u8) bool {
    for (link_schemes) |scheme| {
        if (url.len >= scheme.len and std.ascii.eqlIgnoreCase(
            url[0..scheme.len],
            scheme,
        )) return true;
    }
    return false;
}

/// Text as markup: valid UTF-8 whatever the input (U+FFFD for each byte
/// that does not start a character), without NUL. GTK refuses markup that
/// is not, and the label then keeps the text it had: the last row's.
fn escape(writer: *std.Io.Writer, text: []const u8) Error!void {
    var index: usize = 0;
    while (index < text.len) {
        const char = text[index];
        if (char >= 0x80) {
            const sequence_len = validSequenceLen(text[index..]);
            if (sequence_len > 0) {
                try writer.writeAll(text[index..][0..sequence_len]);
                index += sequence_len;
            } else {
                try writer.writeAll(replacement);
                index += 1;
            }
            continue;
        }
        switch (char) {
            '&' => try writer.writeAll("&amp;"),
            '<' => try writer.writeAll("&lt;"),
            '>' => try writer.writeAll("&gt;"),
            '"' => try writer.writeAll("&quot;"),
            '\'' => try writer.writeAll("&#39;"),
            0 => try writer.writeAll(replacement),
            else => try writer.writeByte(char),
        }
        index += 1;
    }
}

/// The length of the UTF-8 character `text` starts with, or 0 when it does
/// not start with a whole, valid one.
fn validSequenceLen(text: []const u8) usize {
    const sequence_len = std.unicode.utf8ByteSequenceLength(text[0]) catch return 0;
    if (sequence_len > text.len) return 0;
    if (!std.unicode.utf8ValidateSlice(text[0..sequence_len])) return 0;
    return sequence_len;
}

const replacement = "\u{FFFD}";

const testing = std.testing;

fn expectMarkup(source: []const u8, want: []const u8) !void {
    var markup: std.Io.Writer.Allocating = .init(testing.allocator);
    defer markup.deinit();
    try toMarkup(&markup.writer, source);
    try testing.expectEqualStrings(want, markup.written());
}

test "inline spans" {
    try expectMarkup("**bold** and *it* and _it_", "<b>bold</b> and <i>it</i> and <i>it</i>");
    try expectMarkup("run `zig build` now", "run <tt>zig build</tt> now");
    try expectMarkup(
        "see [docs](https://ziglang.org)",
        "see <a href=\"https://ziglang.org\">docs</a>",
    );
    // Only web pages and mail: anything else stays text.
    try expectMarkup(
        "[run](file:///usr/share/applications/x.desktop)",
        "[run](file:///usr/share/applications/x.desktop)",
    );
    try expectMarkup("[mail](MAILTO:a@b.c)", "<a href=\"MAILTO:a@b.c\">mail</a>");
    try expectMarkup(
        "[app](steam://run/1)",
        "[app](steam://run/1)",
    );
    try expectMarkup("**bold _and it_**", "<b>bold <i>and it</i></b>");
    try expectMarkup("`<b>` is & stays", "<tt>&lt;b&gt;</tt> is &amp; stays");
    try expectMarkup("***bold italic***", "<b><i>bold italic</i></b>");
    try expectMarkup("*a **b** c*", "<i>a <b>b</b> c</i>");
    try expectMarkup("**bold *italic***", "<b>bold <i>italic</i></b>");
    try expectMarkup("*italic **bold***", "<i>italic <b>bold</b></i>");
    try expectMarkup("**bold***", "<b>bold</b>*");
    try expectMarkup("*italic***", "*italic***");
    try expectMarkup("*open ` *italic **bold***", "*open ` <i>italic <b>bold</b></i>");
    try expectMarkup("*a *** *b c**d***", "*a *** <i>b c<b>d</b></i>");
    try expectMarkup(
        "[Zig](https://en.wikipedia.org/wiki/Zig_(programming_language))",
        "<a href=\"https://en.wikipedia.org/wiki/Zig_(programming_language)\">Zig</a>",
    );
    try expectMarkup("## Learn C#\n# F#\n## Title ##", "<span size=\"large\" weight=\"bold\">Learn C#</span>\n<span size=\"x-large\" weight=\"bold\">F#</span>\n<span size=\"large\" weight=\"bold\">Title</span>");
    // A link whose URL never closes leaves the next one a link.
    try expectMarkup(
        "[a](https://(x[b](https://y)",
        "[a](https://(x<a href=\"https://y\">b</a>",
    );
    // Each "[" before the same "](" scans the same URL.
    try expectMarkup("[[a](https://y)", "<a href=\"https://y\">[a</a>");
    try expectMarkup("[[a](https://(y", "[[a](https://(y");
    try expectMarkup("~/_drafts/my_notes.md", "~/_drafts/my_notes.md");
    try expectMarkup("Set _LUMEN_DEBUG to 1", "Set _LUMEN_DEBUG to 1");
    try expectMarkup("__init__.py", "__init__.py");
}

test "parentheses nest up to url_parens_depth_max in a URL" {
    const prefix = "[n](https://x";
    var source: [prefix.len + 2 * (url_parens_depth_max + 1) + 1]u8 = undefined;
    for ([_]usize{ url_parens_depth_max, url_parens_depth_max + 1 }) |depth| {
        @memcpy(source[0..prefix.len], prefix);
        @memset(source[prefix.len..][0..depth], '(');
        @memset(source[prefix.len + depth ..][0 .. depth + 1], ')');
        const line = source[0 .. prefix.len + 2 * depth + 1];
        var markup: std.Io.Writer.Allocating = .init(testing.allocator);
        defer markup.deinit();
        try toMarkup(&markup.writer, line);
        const linked = std.mem.startsWith(u8, markup.written(), "<a href=");
        try testing.expectEqual(depth <= url_parens_depth_max, linked);
    }
}

test "blocks" {
    try expectMarkup(
        "# Title\n## Sub\ntext",
        "<span size=\"x-large\" weight=\"bold\">Title</span>\n<span size=\"large\" weight=\"bold\">Sub</span>\ntext",
    );
    try expectMarkup("- one\n2. two", "  •  one\n  2.  two");
    try expectMarkup("> quoted", "<span fgalpha=\"70%\"><i>quoted</i></span>");
    try expectMarkup("```\nlet x = <1>;\n```\nafter", "<tt>let x = &lt;1&gt;;</tt>\nafter");
    try expectMarkup("---", "<span fgalpha=\"40%\">────────────────</span>");
    try expectMarkup("- - -", "<span fgalpha=\"40%\">────────────────</span>");
    // One marker and trailing spaces: not a rule.
    try std.testing.expect(!isRule("-  "));
    try std.testing.expect(!isRule("**  "));
}

test "unclosed or stray markers stay as text" {
    try expectMarkup("2 * 3 * 4", "2 * 3 * 4");
    try expectMarkup("**open", "**open");
    try expectMarkup("snake_case_name", "snake_case_name");
    try expectMarkup("[not a link] (x)", "[not a link] (x)");
    try expectMarkup("`open", "`open");
    try expectMarkup("#nohash", "#nohash");
    var many_hashes: [263]u8 = @splat('#');
    @memcpy(many_hashes[257..], " title");
    try expectMarkup(&many_hashes, &many_hashes);
    try expectMarkup("a < b > c \"q\"", "a &lt; b &gt; c &quot;q&quot;");
}

test "the markup is valid UTF-8 without NUL, whatever the bytes" {
    try expectMarkup("caf\xc3 \xff**b\x00**", "caf\u{FFFD} \u{FFFD}<b>b\u{FFFD}</b>");
    try expectMarkup(
        "ok é `\xe2\x82` [x\xff](https://u)",
        "ok é <tt>\u{FFFD}\u{FFFD}</tt> <a href=\"https://u\">x\u{FFFD}</a>",
    );
    // Characters of several bytes around markers stay whole.
    try expectMarkup("*ñ*_ü_", "<i>ñ</i><i>ü</i>");
}

/// What closing searched before Finder: every search from scratch.
fn closingNaive(line: []const u8, from: usize, marker: []const u8) ?usize {
    if (from >= line.len or line[from] == ' ') return null;
    var search_from = from + 1;
    while (std.mem.findPos(u8, line, search_from, marker)) |match| {
        if (line[match - 1] != ' ') return match;
        search_from = match + 1;
    }
    return null;
}

test "searches that pick up where the last ended find what a fresh one does" {
    var prng: std.Random.DefaultPrng = .init(7);
    const random = prng.random();
    const alphabet = "**_ a";
    var line: [64]u8 = undefined;
    for (0..2000) |_| {
        for (&line) |*char| char.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        inline for (.{ "**", "*", "_" }) |marker| {
            var finder: Finder = .{ .marker = marker, .after_text = true };
            var from: usize = 0;
            while (from < line.len) : (from += 1 + random.uintLessThan(usize, 4)) {
                const want = closingNaive(&line, from, marker);
                try testing.expectEqual(want, closing(&line, from, &finder));
            }
        }
    }
}

test "memoized double-star checks match a fresh scan" {
    var prng: std.Random.DefaultPrng = .init(13);
    const random = prng.random();
    const alphabet = "**` a";
    var line: [64]u8 = undefined;
    for (0..2000) |_| {
        for (&line) |*char| char.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        // Fixed end (same `***` run for all openers).
        var cache: TripleDoubleStar = .{};
        var start: usize = 0;
        while (start <= line.len) : (start += 1 + random.uintLessThan(usize, 4)) {
            const want = hasDoubleStar(line[start..]);
            try testing.expectEqual(want, cache.has(&line, start, line.len));
        }
        // Non-decreasing `end` (advancing across multiple `***` runs).
        var advancing: TripleDoubleStar = .{};
        var end: usize = 0;
        start = 0;
        while (start <= line.len) : (start += 1 + random.uintLessThan(usize, 4)) {
            if (end < start) end = start;
            if (end < line.len and random.boolean()) {
                end += random.uintLessThan(usize, line.len - end + 1);
            }
            const want = hasDoubleStar(line[start..end]);
            try testing.expectEqual(want, advancing.has(&line, start, end));
        }
    }
}

test "a long line of unclosed markers takes linear time" {
    // Each pattern opened a span the rest of the line could not close: a
    // search to the end of the line for every marker (minutes, not ms, at
    // this size).
    // A link's URL scanned to the end of the line for every link (MYP-462).
    const patterns = [_][]const u8{
        "*a ", "**a ", "_a ", "[", "[a](", "x`", "[a](https://(", "[a](https://()",
    };
    var markup: std.Io.Writer.Allocating = .init(testing.allocator);
    defer markup.deinit();
    for (patterns) |pattern| {
        const repeats = 200_000 / pattern.len;
        // A ")" at the end, for every URL scan to look for.
        const source = try testing.allocator.alloc(u8, repeats * pattern.len + 1);
        defer testing.allocator.free(source);
        for (0..repeats) |i| @memcpy(source[i * pattern.len ..][0..pattern.len], pattern);
        source[source.len - 1] = ')';
        markup.clearRetainingCapacity();
        try toMarkup(&markup.writer, source);
        try testing.expect(markup.written().len >= source.len);
    }
    // Many "[" before one "](" and a URL that never closes: one scan.
    const source = try testing.allocator.alloc(u8, 200_000);
    defer testing.allocator.free(source);
    const opens = 100_000;
    const middle = "](https://";
    @memset(source[0..opens], '[');
    @memcpy(source[opens..][0..middle.len], middle);
    for (source[opens + middle.len ..], 0..) |*char, i| char.* = if (i % 2 == 0) '(' else ')';
    markup.clearRetainingCapacity();
    try toMarkup(&markup.writer, source);
    try testing.expect(markup.written().len >= source.len);

    // Many unclosed `*` markers before a trailing `***`: linear even when
    // separated by `**` or `` ` `` (#78).
    const triple_patterns = [_][]const u8{ " *a", " *a **b** ", " *a b**c", " *a `b` " };
    const trailer = "a***";
    for (triple_patterns) |pattern| {
        const repeats = 200_000 / pattern.len;
        const triple_source = try testing.allocator.alloc(u8, repeats * pattern.len + trailer.len);
        defer testing.allocator.free(triple_source);
        for (0..repeats) |i| @memcpy(triple_source[i * pattern.len ..][0..pattern.len], pattern);
        @memcpy(triple_source[repeats * pattern.len ..], trailer);
        markup.clearRetainingCapacity();
        try toMarkup(&markup.writer, triple_source);
        try testing.expect(markup.written().len >= triple_source.len);
    }
}

test "spans nest no deeper than span_depth_max, whatever the input" {
    // Every way to open spans inside spans, many times over: the depth
    // assertion in writeSpans holds (a deeper recursion would trip it).
    var prng: std.Random.DefaultPrng = .init(42);
    const random = prng.random();
    const pieces = [_][]const u8{ "**", "*", "_", "x", " ", "`", "[a](b)" };
    var source: [256]u8 = undefined;
    var markup: [8192]u8 = undefined;
    for (0..3000) |_| {
        var source_len: usize = 0;
        while (source_len < 240) {
            const piece = pieces[random.uintLessThan(usize, pieces.len)];
            @memcpy(source[source_len..][0..piece.len], piece);
            source_len += piece.len;
        }
        var writer: std.Io.Writer = .fixed(&markup);
        // The output buffer may fill: what matters is that nothing crashes.
        toMarkup(&writer, source[0..source_len]) catch |err| switch (err) {
            error.WriteFailed => {},
        };
    }
}
