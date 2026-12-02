//! GLib text helpers: Pango markup escaping and UTF-8 sanitization.

const std = @import("std");
const c = @import("c");
const OwnedString = @import("error.zig").OwnedString;

pub fn escapeMarkup(text: []const u8) OwnedString {
    return .{ .ptr = c.g_markup_escape_text(text.ptr, @intCast(text.len)) };
}

pub fn makeValidUtf8(bytes: []const u8) OwnedString {
    return .{ .ptr = c.g_utf8_make_valid(bytes.ptr, @intCast(bytes.len)) };
}

test "escapeMarkup escapes XML entities and makeValidUtf8 replaces invalid bytes" {
    const escaped = escapeMarkup("a <&> \"b\"");
    defer escaped.deinit();
    try std.testing.expectEqualStrings("a &lt;&amp;&gt; &quot;b&quot;", escaped.slice());

    const valid = makeValidUtf8("ok\xff\xfe!");
    defer valid.deinit();
    try std.testing.expectEqualStrings("ok\u{FFFD}\u{FFFD}!", valid.slice());
}
