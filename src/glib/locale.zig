//! C locale helpers for numeric formatting consistency with Lua/GTK.

const std = @import("std");
const c = @import("c");

pub fn setNumericC() void {
    _ = c.setlocale(c.LC_NUMERIC, "C");
}

pub fn setAll(name: [*:0]const u8) bool {
    return c.setlocale(c.LC_ALL, name) != null;
}

pub fn decimalPoint() u8 {
    return c.localeconv().decimal_point[0];
}

test "setNumericC keeps '.' as decimal point" {
    setNumericC();
    try std.testing.expectEqual(@as(u8, '.'), decimalPoint());
}
