//! Inline calculator for the search bar.
//!
//!   2 + 3 * 4        (1 + 2)^3       sqrt(16) + 2!      20% of 80
//!   50 + 10%         0xff            pi + pi
//!   10 km to mi      100 f in c      5 gb to mb         90 min to h
//!
//! `evaluate` returns null for anything that is not clearly a calculation, so
//! typing an app name never shows a result. Text goes through a conversion
//! ("<expression> <unit> to <unit>", units in calc_units.zig) or straight to
//! the expression parser (calc_parser.zig); the value comes back as a
//! `Result`, shown with `formatDisplay` and copied with `formatPlain`.

const std = @import("std");
const assert = std.debug.assert;
const Parser = @import("calc_parser.zig").Parser;
const units = @import("calc_units.zig");

pub const Result = struct {
    value: f64,
    /// Unit of the result when it was a conversion ("mi"), else empty.
    unit: []const u8 = "",
    /// Unit of the input of a conversion ("km"), else empty.
    from_unit: []const u8 = "",
};

pub fn evaluate(input: []const u8) ?Result {
    const text = std.mem.trim(u8, input, " \t");
    if (text.len == 0) return null;
    // A quick no for app names: a calculation has a digit, or an operator
    // between constants and functions ("pi+pi", "sqrt(e)").
    if (!hasDigit(text) and std.mem.findAny(u8, text, "+-*/^(") == null) return null;
    if (looksLikeIdentifier(text)) return null;

    if (splitConversion(text)) |conversion| return conversion;

    var parser: Parser = .{ .source = text };
    const value = parser.parseExpression() catch return null;
    // Every level parseUnary entered, it left.
    assert(parser.depth == 0);
    parser.skipSpaces();
    if (parser.offset != text.len) return null;
    if (!parser.saw_operator) return null;
    if (!std.math.isFinite(value)) return null;
    return .{ .value = value };
}

/// Digit groups glued by `-` or `/` that read as a date, a phone number or
/// an ISBN ("2024-06-01", "15/06/2024", "1-800-555-0199", "2024-06"): two
/// or more separators, or a group after a separator with a leading zero.
/// "10-3", "1/3" and "2024 - 6" are still calculations.
fn looksLikeIdentifier(text: []const u8) bool {
    var separators: usize = 0;
    var leading_zero = false;
    var group_start: usize = 0;
    for (text, 0..) |char, i| {
        switch (char) {
            '0'...'9' => if (separators > 0 and i == group_start and char == '0' and
                i + 1 < text.len and std.ascii.isDigit(text[i + 1]))
            {
                leading_zero = true;
            },
            '-', '/' => {
                if (i == group_start) return false;
                separators += 1;
                group_start = i + 1;
            },
            else => return false,
        }
    }
    if (group_start == text.len) return false;
    return separators >= 2 or leading_zero;
}

fn hasDigit(text: []const u8) bool {
    for (text) |char| {
        if (std.ascii.isDigit(char)) return true;
    }
    return false;
}

// ---------------------------------------------------------------- conversions

/// A conversion, "<expression> <unit> to|in|as <unit>", or null.
fn splitConversion(text: []const u8) ?Result {
    const separators = [_][]const u8{ " to ", " in ", " as " };
    for (separators) |separator| {
        const separator_start = lastIndexOfIgnoreCase(text, separator) orelse continue;
        const left = std.mem.trim(u8, text[0..separator_start], " ");
        const target_start = separator_start + separator.len;
        const target_name = std.mem.trim(u8, text[target_start..], " ");
        const target = units.find(target_name) orelse continue;

        // The source unit is the trailing unit name of the left side; it may
        // contain digits or spaces ("m2", "fl oz") or be glued to the number
        // ("10km", "10m2").
        const found = units.findSuffix(left) orelse continue;
        const source = found.unit;
        if (source.dimension != target.dimension) continue;

        const expression = std.mem.trim(u8, left[0..found.split], " ");
        var parser: Parser = .{ .source = expression };
        const amount = parser.parseExpression() catch continue;
        parser.skipSpaces();
        if (parser.offset != expression.len) continue;

        const converted = if (source.dimension == .temperature)
            convertTemperature(amount, source, target)
        else
            amount * source.factor / target.factor;
        // "1e308 km to mm" overflows; "(-1)^0.5 m to ft" is nan.
        if (!std.math.isFinite(converted)) return null;
        return .{ .value = converted, .unit = target.names[0], .from_unit = source.names[0] };
    }
    return null;
}

/// `amount` degrees of `source` in `target`, as one fraction of whole
/// numbers: (amount * 100 * target ratio + constant) / (100 * source
/// ratio), so a whole amount rounds only once, in the division. Chaining
/// a factor of 5/9 and offsets like 273.15 through kelvin left noise in
/// the 15th digit, which is copied: "37 c to f" as 98.5999999999999
/// (MYP-674).
fn convertTemperature(amount: f64, source: *const units.Unit, target: *const units.Unit) f64 {
    assert(source.dimension == .temperature);
    assert(target.dimension == .temperature);
    // amount * 500 / 500 need not give back amount.
    if (source == target) return amount;
    const source_ratio = source.degrees_per_5_celsius;
    const target_ratio = target.degrees_per_5_celsius;
    const scaled = amount * (100 * target_ratio);
    const constant = target.celsius_zero_hundredths * source_ratio -
        source.celsius_zero_hundredths * target_ratio;
    // A reading that is a decimal fraction ("-459.67 f to k") can still
    // leave dust where it cancels the constant.
    const numerator = Parser.cleanNearZero(
        scaled + constant,
        @max(@abs(scaled), @abs(constant)),
    );
    return numerator / (100 * source_ratio);
}

fn lastIndexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len > haystack.len) return null;
    var i = haystack.len - needle.len + 1;
    while (i > 0) {
        i -= 1;
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
    }
    return null;
}

// ---------------------------------------------------------------- formatting

/// Formats for display: thousands separators and at most 4 decimals, or
/// 4 significant digits below 1 ("1,234.5", "6.2137", "0.0001429"), and
/// never more than the 15 significant digits `formatPlain` copies.
/// Copying uses `formatPlain`, at full precision. Never writes past
/// `display_buffer` (32 bytes always suffice; a shorter one may get a
/// truncated result).
pub fn formatDisplay(display_buffer: []u8, value: f64) []const u8 {
    var raw: [64]u8 = undefined;
    // Within formatPlain's fixed-point range, fixed point rounded from the
    // exact value: 4 decimals, more for small values (4 fixed decimals
    // showed 1/7000 as "0.0001", one significant digit), fewer for large
    // ones, never past the digits formatPlain copies (from 1e11 on, 4
    // decimals showed binary noise that was not copied).
    const fixed_point = @abs(value) >= plain_fixed_min and @abs(value) < plain_fixed_max;
    const display_digits = 4;
    const decimals = if (fixed_point) @min(
        @max(display_digits, significantDecimals(value, display_digits)),
        significantDecimals(value, plain_digits),
    ) else 0;
    const plain = if (fixed_point) fixed(&raw, value, decimals) else formatPlain(&raw, value);
    // Exponents, inf and nan are left alone.
    if (std.mem.findAny(u8, plain, "ein") != null) return copyInto(display_buffer, plain);
    const negative = plain.len > 0 and plain[0] == '-';
    const digits = if (negative) plain[1..] else plain;
    const dot = std.mem.findScalar(u8, digits, '.') orelse digits.len;
    const commas = if (dot > 0) (dot - 1) / 3 else 0;
    if (plain.len + commas > display_buffer.len) return copyInto(display_buffer, plain);

    var written: usize = 0;
    if (negative) {
        display_buffer[written] = '-';
        written += 1;
    }
    for (digits[0..dot], 0..) |digit, i| {
        if (i > 0 and (dot - i) % 3 == 0) {
            display_buffer[written] = ',';
            written += 1;
        }
        display_buffer[written] = digit;
        written += 1;
    }
    @memcpy(display_buffer[written .. written + digits.len - dot], digits[dot..]);
    written += digits.len - dot;
    return display_buffer[0..written];
}

/// `value` in fixed point with `decimals` decimals, without trailing zeros:
/// "1234.5", "6.2137", "-3".
fn fixed(text_buffer: []u8, value: f64, decimals: usize) []const u8 {
    const text = std.mem.print(text_buffer, "{[0]d:.[1]}", .{ value, decimals }) catch
        return "?";
    var end = text.len;
    if (std.mem.findScalar(u8, text, '.') != null) {
        while (text[end - 1] == '0') end -= 1;
        if (text[end - 1] == '.') end -= 1;
    }
    // -0.00004 rounds to "-0".
    if (std.mem.eql(u8, text[0..end], "-0")) return "0";
    return text[0..end];
}

/// The decimals that show `digits` significant digits of `value`, which is
/// finite and nonzero: 2 for 3.14 with 3 digits, 7 for 0.0001429 with 4.
fn significantDecimals(value: f64, digits: usize) usize {
    assert(std.math.isFinite(value) and value != 0);
    const magnitude: i32 = @intFromFloat(@floor(@log10(@abs(value))));
    const decimals = @as(i32, @intCast(digits)) - 1 - magnitude;
    return @intCast(@max(decimals, 0));
}

/// Largest integer every consecutive integer up to it is exact in f64 (2^53).
const exact_int_max: f64 = 9007199254740992.0;

/// `formatPlain` writes fixed point from here up to `plain_fixed_max`,
/// exponents outside.
const plain_fixed_min = 1e-6;
const plain_fixed_max = 1e15;

/// Significant digits copied: all an f64 holds for certain. 10 fixed
/// decimals copied binary noise (19.99 * 100000 as 1998999.9999999998)
/// and cut small values short (1/300000 as 0.0000033333).
const plain_digits = 15;

/// Formats for copying: no separators, no trailing zeros: "1234.5", with 15
/// significant digits in both fixed point and scientific notation, and exact
/// integers up to 2^53.
pub fn formatPlain(plain_buffer: []u8, value: f64) []const u8 {
    if (!std.math.isFinite(value)) {
        return std.mem.print(plain_buffer, "{d}", .{value}) catch "?";
    }
    if (value == 0) {
        return std.mem.print(plain_buffer, "0", .{}) catch "?";
    }
    if (value == @trunc(value) and @abs(value) <= exact_int_max) {
        return std.mem.print(plain_buffer, "{d}", .{@as(i64, @intFromFloat(value))}) catch "?";
    }
    if (@abs(value) >= plain_fixed_max or @abs(value) < plain_fixed_min) {
        return scientific(plain_buffer, value, plain_digits - 1);
    }
    return fixed(plain_buffer, value, significantDecimals(value, plain_digits));
}

/// `value` in scientific notation with `decimals` fractional digits (i.e.
/// `decimals + 1` significant digits), stripping trailing zeros in the
/// mantissa so binary noise like `9.999999999999999e-10` formats cleanly as
/// `1e-9` (MYP-760).
fn scientific(text_buffer: []u8, value: f64, decimals: usize) []const u8 {
    var raw: [64]u8 = undefined;
    const text = std.mem.print(&raw, "{[0]e:.[1]}", .{ value, decimals }) catch return "?";
    const exp_pos = std.mem.findScalar(u8, text, 'e') orelse return copyInto(text_buffer, text);
    var mantissa_end = exp_pos;
    if (std.mem.findScalar(u8, text[0..exp_pos], '.') != null) {
        while (mantissa_end > 0 and text[mantissa_end - 1] == '0') mantissa_end -= 1;
        if (mantissa_end > 0 and text[mantissa_end - 1] == '.') mantissa_end -= 1;
    }
    const mantissa = text[0..mantissa_end];
    const exponent = text[exp_pos..];
    var out: [64]u8 = undefined;
    @memcpy(out[0..mantissa.len], mantissa);
    @memcpy(out[mantissa.len .. mantissa.len + exponent.len], exponent);
    return copyInto(text_buffer, out[0 .. mantissa.len + exponent.len]);
}

fn copyInto(destination: []u8, text: []const u8) []const u8 {
    const copied = @min(text.len, destination.len);
    @memcpy(destination[0..copied], text[0..copied]);
    return destination[0..copied];
}

// ---------------------------------------------------------------- tests

fn expectValue(input: []const u8, want: f64) !void {
    const result = evaluate(input) orelse {
        std.debug.print("no result for '{s}'\n", .{input});
        return error.TestUnexpectedResult;
    };
    try std.testing.expectApproxEqRel(want, result.value, 1e-9);
}

test "arithmetic and precedence" {
    try expectValue("2 + 3 * 4", 14);
    try expectValue("(1 + 2)^3", 27);
    try expectValue("2^3^2", 512);
    try expectValue("-2^2", -4);
    try expectValue("10 / 4", 2.5);
    try expectValue("7 mod 3", 1);
    try expectValue("1,000 * 2", 2000);
    try expectValue("1e+3 + 1", 1001);
    try expectValue("1e-3 * 1000", 1);
    try expectValue("2e + 1", 2 * std.math.e + 1);
    try std.testing.expect(evaluate("7 mod -3") == null);
    try std.testing.expect(evaluate("7 mod (-1)^0.5") == null);
    try std.testing.expect(evaluate("(1e308 * 10) mod 3") == null);
    try std.testing.expect(evaluate("(-1)^0.5 mod 3") == null);
}

test "functions, constants, postfix" {
    try expectValue("sqrt(16) + 2", 6);
    try expectValue("5!", 120);
    try expectValue("2pi", 2 * std.math.pi);
    try expectValue("20% of 80", 16);
    try expectValue("0xff + 1", 256);
}

test "not a calculation" {
    try std.testing.expect(evaluate("firefox") == null);
    try std.testing.expect(evaluate("42") == null);
    try std.testing.expect(evaluate("pi") == null);
    try std.testing.expect(evaluate("2 +") == null);
    try std.testing.expect(evaluate("1/0") == null);
    try std.testing.expect(evaluate("code 2") == null);
    // Dates, phone numbers and ISBNs.
    try std.testing.expect(evaluate("2024-06-01") == null);
    try std.testing.expect(evaluate("2024-06") == null);
    try std.testing.expect(evaluate("15/06/2024") == null);
    try std.testing.expect(evaluate("6/15/2024") == null);
    try std.testing.expect(evaluate("1-800-555-0199") == null);
    try std.testing.expect(evaluate("978-3-16-148410-0") == null);
    try std.testing.expect(evaluate("2024/06") == null);
    // Still calculations.
    try expectValue("10-3", 7);
    try expectValue("1/3", 1.0 / 3.0);
    try expectValue("2024 - 6", 2018);
    try expectValue("10-0", 10);
    try expectValue("-5-3", -8);
    try expectValue("2024-6", 2018);
    try expectValue("2024-06 + 1", 2019);
}

test "unit conversions" {
    try expectValue("10 km to mi", 6.2137119223733395);
    try expectValue("100 f in c", 37.77777777777778);
    try expectValue("0 c to k", 273.15);
    try expectValue("1 gb to mb", 1024);
    try expectValue("90 min in h", 1.5);
    try expectValue("2*5kg to lb", 22.046226218487757);
    try expectValue("10 m2 to ft2", 10.0 / 0.09290304);
    try expectValue("10m2 to ft2", 10.0 / 0.09290304);
    try expectValue("1 km2 to ha", 100);
    try expectValue("10 ft2 in m2", 0.9290304);
    try expectValue("10 fl oz to ml", 295.735295625);
    try std.testing.expect(evaluate("10 km to kg") == null);
    try std.testing.expectEqualStrings("mi", evaluate("1 km to miles").?.unit);
}

test "formatting" {
    var text_buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("1,234,567", formatDisplay(&text_buffer, 1234567));
    try std.testing.expectEqualStrings("-1,234.5", formatDisplay(&text_buffer, -1234.5));
    try std.testing.expectEqualStrings("6.2137", formatDisplay(&text_buffer, 6.2137119223733395));
    try std.testing.expectEqualStrings("0.333333333333333", formatPlain(&text_buffer, 1.0 / 3.0));
    try std.testing.expectEqualStrings("42", formatPlain(&text_buffer, 42));
    // What is copied is what is shown, never binary noise (MYP-532).
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "19.99 * 100000", "1,999,000", "1999000" },
        .{ "1.005 * 1000000", "1,005,000", "1005000" },
        .{ "0.1 + 0.2", "0.3", "0.3" },
        // From 1e11 on, 4 decimals would be more than the 15 digits an f64
        // holds and is copied with (MYP-693).
        .{ "10000000000000.1 + 0.2", "10,000,000,000,000.3", "10000000000000.3" },
        .{ "1e14 / 3", "33,333,333,333,333.3", "33333333333333.3" },
        .{ "123456789012345.6 * 1", "123,456,789,012,346", "123456789012346" },
        .{ "123456789012.3456 * 1", "123,456,789,012.346", "123456789012.346" },
    }) |case| {
        const input, const shown, const copied = case;
        const value = evaluate(input).?.value;
        try std.testing.expectEqualStrings(shown, formatDisplay(&text_buffer, value));
        try std.testing.expectEqualStrings(copied, formatPlain(&text_buffer, value));
    }
    // Small values keep 4 significant digits on screen and 15 when copied
    // (MYP-459).
    try std.testing.expectEqualStrings("0.0001429", formatDisplay(&text_buffer, 1.0 / 7000.0));
    try std.testing.expectEqualStrings("0.00008333", formatDisplay(&text_buffer, 1.0 / 12000.0));
    try std.testing.expectEqualStrings("0.1235", formatDisplay(&text_buffer, 0.123456));
    try std.testing.expectEqualStrings(
        "0.00000333333333333333",
        formatPlain(&text_buffer, 1.0 / 300000.0),
    );
    try std.testing.expectEqualStrings(
        "0.000142857142857143",
        formatPlain(&text_buffer, 1.0 / 7000.0),
    );
}

test "percentages: of a value, or added to and taken from it" {
    try expectValue("50 + 10%", 55);
    try expectValue("200 - 25%", 150);
    try expectValue("50 + 10% ", 55);
    try expectValue("100 + 21% - 10", 111);
    try expectValue("50 - -10%", 55);
    // Elsewhere "%" divides by 100.
    try expectValue("100 * 10%", 10);
    try expectValue("20% of 80", 16);
    try expectValue("50 + 10% of 20", 52);
    try expectValue("50 + 100 * 10%", 60);
    try expectValue("50 + (10%)", 50.1);
    try expectValue("10% + 1", 1.1);
}

test "hex literals and expressions of constants alone" {
    try expectValue("0xff", 255);
    try expectValue("0b101", 5);
    try expectValue("pi+pi", 2 * std.math.pi);
    try expectValue("sqrt(e)", @sqrt(std.math.e));
    try std.testing.expect(evaluate("e e") == null);
    try std.testing.expect(evaluate("pi-hole") == null);
    try std.testing.expect(evaluate("3.5") == null);
    try std.testing.expect(evaluate("e%") == null);
}

test "thousands separators only in the integer part" {
    try expectValue("1,234.567 + 1", 1235.567);
    try expectValue("1,234,567 * 1", 1234567);
    try expectValue("1,000e3 + 0", 1e6);
    try std.testing.expect(evaluate("1.234,567 + 1") == null);
    try std.testing.expect(evaluate("1e3,000 + 1") == null);
}

test "only rounding dust cancels to zero" {
    var plain_buf: [64]u8 = undefined;
    // Real differences far below the operands (MYP-458), as near as f64
    // gets them (1000 - 999.9999999999 is 1.00004e-10).
    for ([_]struct { []const u8, f64 }{
        .{ "1000 - 999.9999999999", 1e-10 },
        .{ "100 - 99.99999999999", 1e-11 },
        .{ "1 - 0.999999999999", 1e-12 },
        .{ "32.0000000001 f to c", 1e-10 / 1.8 },
    }) |case| {
        const input, const want = case;
        try std.testing.expectApproxEqRel(want, evaluate(input).?.value, 1e-3);
    }
    for ([_][]const u8{ "1000 - 999.9999999999", "1 - 0.999999999999" }) |expr| {
        try std.testing.expect(!std.mem.eql(u8, "0", formatPlain(&plain_buf, evaluate(expr).?.value)));
    }
}

/// `text` repeated `count` times, at comptime (Zig 0.17 has no `**`).
fn repeat(comptime text: []const u8, comptime count: usize) *const [text.len * count]u8 {
    const done = comptime blk: {
        @setEvalBranchQuota(count * 10 + 1000);
        var out: [text.len * count]u8 = undefined;
        for (0..count) |i| @memcpy(out[i * text.len ..][0..text.len], text);
        break :blk out;
    };
    return &done;
}

test "hostile input: deep nesting, overflowing conversions, huge values" {
    // Pasting thousands of "(" or "-" must not overflow the stack.
    const deep = repeat("(", 5000) ++ "1+1" ++ repeat(")", 5000);
    try std.testing.expect(evaluate(deep) == null);
    try std.testing.expect(evaluate(repeat("-", 5000) ++ "1+1") == null);
    try std.testing.expect(evaluate("2" ++ repeat("^2", 5000)) == null);
    try expectValue(repeat("(", 20) ++ "1+1" ++ repeat(")", 20), 2);
    // Conversions whose result is not finite are not results.
    try std.testing.expect(evaluate("1e308 km to mm") == null);
    try std.testing.expect(evaluate("(-8)^(1/3) m to ft") == null);

    var text_buffer: [32]u8 = undefined;
    // Large values used to round through v * 1e4, which overflowed to inf.
    try std.testing.expectEqualStrings("1e305", formatDisplay(&text_buffer, 1e305));
    try std.testing.expectEqualStrings("inf", formatDisplay(&text_buffer, std.math.inf(f64)));
    try std.testing.expectEqualStrings("-inf", formatDisplay(&text_buffer, -std.math.inf(f64)));
    try std.testing.expectEqualStrings("nan", formatDisplay(&text_buffer, std.math.nan(f64)));
    try std.testing.expectEqualStrings("0", formatDisplay(&text_buffer, -0.0));
    try std.testing.expectEqualStrings("0", formatPlain(&text_buffer, -0.0));
    // At most 15 significant digits even where binary noise shows past them.
    try std.testing.expectEqualStrings(
        "123,456,789,012.346",
        formatDisplay(&text_buffer, 123456789012.3456),
    );
    try std.testing.expectEqualStrings(
        "-1,000,000,000,000,000",
        formatDisplay(&text_buffer, -999999999999999.9),
    );
    try std.testing.expectEqualStrings(
        "-999,999,999,999,999",
        formatDisplay(&text_buffer, -999999999999999.0),
    );
    try std.testing.expectEqualStrings("0.00005", formatDisplay(&text_buffer, 0.00005));
    // A buffer too small gets a truncated result, never an overflow.
    var tiny: [4]u8 = undefined;
    try std.testing.expectEqualStrings("1234", formatDisplay(&tiny, 1234567));
}

fn fuzzEvaluate(_: void, smith: *std.testing.Smith) anyerror!void {
    // Mostly the calculator's own alphabet, so the fuzzer forms expressions.
    const weights: []const std.testing.Smith.Weight = &.{
        .rangeAtMost(u8, '0', '9', 8),
        .value(u8, '+', 4),
        .value(u8, '-', 4),
        .value(u8, '*', 4),
        .value(u8, '/', 4),
        .value(u8, '^', 4),
        .value(u8, '(', 4),
        .value(u8, ')', 4),
        .value(u8, '!', 3),
        .value(u8, '%', 3),
        .value(u8, '.', 3),
        .value(u8, ',', 3),
        .value(u8, ' ', 4),
        .value(u8, 'e', 3),
        .value(u8, 'x', 2),
        .rangeAtMost(u8, 'a', 'z', 1),
        .rangeAtMost(u8, 0, 255, 1),
    };
    var input_buffer: [200]u8 = undefined;
    const input = input_buffer[0..smith.sliceWeightedBytes(&input_buffer, weights)];
    if (evaluate(input)) |result| {
        try std.testing.expect(std.math.isFinite(result.value));
        var text_buffer: [32]u8 = undefined;
        _ = formatDisplay(&text_buffer, result.value);
        _ = formatPlain(&text_buffer, result.value);
    }
}

test "fuzz: evaluate never crashes and only returns finite values" {
    const seeds = [_][]const u8{
        "2 + 3 * 4",
        "(1 + 2)^3",
        "sqrt(16) + 2!",
        "20% of 80",
        "0xff + 0b101",
        "10 km to mi",
        "100 f in c",
        "1,000.5e3 mod 7",
        "2pi - ln(e)",
        "1e308 * 10 kg to lb",
    };
    // The fuzzer reads each corpus entry as a u32 length and the bytes.
    const corpus = comptime blk: {
        var entries: [seeds.len][]const u8 = undefined;
        for (seeds, &entries) |seed, *entry| {
            const seed_len: [4]u8 = @bitCast(std.mem.nativeToLittle(u32, seed.len));
            entry.* = &seed_len ++ seed;
        }
        break :blk entries;
    };
    try std.testing.fuzz({}, fuzzEvaluate, .{ .corpus = &corpus });
}

fn fuzzFormat(_: void, smith: *std.testing.Smith) anyerror!void {
    const value: f64 = switch (smith.valueRangeAtMost(u8, 0, 3)) {
        // Any bit pattern: nan, inf, subnormals and -0 among them.
        0 => smith.value(f64),
        1 => @floatFromInt(smith.value(i64)),
        2 => @as(f64, @floatFromInt(smith.value(i32))) / 10000.0,
        else => blk: {
            const exponent: f64 = @floatFromInt(smith.valueRangeAtMost(i16, -330, 330));
            const sign: f64 = if (smith.value(bool)) -1 else 1;
            break :blk sign * std.math.pow(f64, 10, exponent);
        },
    };
    // Every buffer size, down to none: never a write past the end.
    var big: [64]u8 = undefined;
    const size = smith.valueRangeAtMost(u8, 0, 64);
    const display_short = formatDisplay(big[0..size], value);
    const plain_short = formatPlain(big[0..size], value);
    try std.testing.expect(display_short.len <= @max(size, 1));
    try std.testing.expect(plain_short.len <= @max(size, 1));
    // The buffers the UI uses always hold the whole number.
    var display_buffer: [32]u8 = undefined;
    const display = formatDisplay(&display_buffer, value);
    var plain_buffer: [64]u8 = undefined;
    const plain = formatPlain(&plain_buffer, value);
    try std.testing.expect(display.len < display_buffer.len);
    try std.testing.expect(plain.len < plain_buffer.len);
    try std.testing.expect(!std.mem.eql(u8, plain, "?"));
    // What is copied reads back as the value.
    if (std.math.isFinite(value)) {
        const back = try std.fmt.parseFloat(f64, plain);
        if (value == @trunc(value) and @abs(value) <= exact_int_max) {
            try std.testing.expectEqual(value, back);
        } else if (@abs(value) >= plain_fixed_max or @abs(value) < plain_fixed_min) {
            try std.testing.expect(@abs(back - value) <= @max(@abs(value) * 1e-13, std.math.floatTrueMin(f64)));
        } else {
            try std.testing.expect(@abs(back - value) <= @max(@abs(value) * 1e-9, 1e-10));
        }
    }
}

test "fuzz: formatting any f64 fits its buffer" {
    try std.testing.fuzz({}, fuzzFormat, .{});
}

test "small values, exact integers up to 2^53, and cancellation dust" {
    var display_buf: [32]u8 = undefined;
    var plain_buf: [64]u8 = undefined;

    const small_planck = evaluate("6.626e-34 * 2").?;
    try std.testing.expectEqualStrings("1.3252e-33", formatPlain(&plain_buf, small_planck.value));
    try std.testing.expectEqualStrings("1.3252e-33", formatDisplay(&display_buf, small_planck.value));

    const small_sub = evaluate("1e-13 * 2").?;
    try std.testing.expectEqualStrings("2e-13", formatPlain(&plain_buf, small_sub.value));
    try std.testing.expectEqualStrings("2e-13", formatDisplay(&display_buf, small_sub.value));

    const sum_small = evaluate("1e-13 + 1e-13").?;
    try std.testing.expectEqualStrings("2e-13", formatPlain(&plain_buf, sum_small.value));

    // MYP-760: scientific notation strips binary rounding noise.
    const mg_to_t = evaluate("1 mg to t").?;
    try std.testing.expectEqualStrings("1e-9", formatPlain(&plain_buf, mg_to_t.value));
    try std.testing.expectEqualStrings("1e-9", formatDisplay(&display_buf, mg_to_t.value));
    const big_mul = evaluate("1.1 * 1e15").?;
    try std.testing.expectEqualStrings("1.1e15", formatPlain(&plain_buf, big_mul.value));
    try std.testing.expectEqualStrings("1.1e15", formatDisplay(&display_buf, big_mul.value));
    const tiny_mul = evaluate("0.1 * 0.000003").?;
    try std.testing.expectEqualStrings("3e-7", formatPlain(&plain_buf, tiny_mul.value));

    const pow53 = evaluate("2^53").?;
    try std.testing.expectEqualStrings("9007199254740992", formatPlain(&plain_buf, pow53.value));
    try std.testing.expectEqualStrings(
        "9,007,199,254,740,992",
        formatDisplay(&display_buf, pow53.value),
    );

    const exact_mul = evaluate("1234567890123456 * 1").?;
    try std.testing.expectEqualStrings("1234567890123456", formatPlain(&plain_buf, exact_mul.value));

    const pow15_plus_1 = evaluate("1e15 + 1").?;
    try std.testing.expectEqualStrings("1000000000000001", formatPlain(&plain_buf, pow15_plus_1.value));

    // Rounding dust from cancellation still displays and copies as 0.
    for ([_][]const u8{
        "sqrt(2)^2 - 2",
        "0.1 + 0.2 - 0.3",
        "sin(1*pi)",
        "cos(pi/2)",
        "32 f to c",
    }) |expr| {
        const res = evaluate(expr).?;
        try std.testing.expectEqualStrings("0", formatPlain(&plain_buf, res.value));
        try std.testing.expectEqualStrings("0", formatDisplay(&display_buf, res.value));
    }

    const knots = evaluate("1000 kn to kmh").?;
    try std.testing.expectEqualStrings("1852", formatPlain(&plain_buf, knots.value));
    const short_ton = evaluate("1 ton to lb").?;
    try std.testing.expectEqualStrings("2000", formatPlain(&plain_buf, short_ton.value));
    const metric_tonne = evaluate("1 tonne to kg").?;
    try std.testing.expectEqualStrings("1000", formatPlain(&plain_buf, metric_tonne.value));
}

test "exponent percentages, absolute zero Fahrenheit to Kelvin, and u64 hex/bin literals" {
    var plain_buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("20", formatPlain(&plain_buf, evaluate("10 + 10^100%").?.value));
    try std.testing.expectEqualStrings("48", formatPlain(&plain_buf, evaluate("50 - 2^100%").?.value));
    try std.testing.expectEqualStrings("55", formatPlain(&plain_buf, evaluate("50 - -10%").?.value));

    const abs_zero = evaluate("-459.67 f to k").?;
    try std.testing.expectEqualStrings("0", formatPlain(&plain_buf, abs_zero.value));

    const hex_hi = evaluate("0x8000000000000000").?;
    try std.testing.expectApproxEqRel(@as(f64, 9223372036854775808.0), hex_hi.value, 1e-12);
    const hex_max = evaluate("0xffffffffffffffff").?;
    try std.testing.expect(std.math.isFinite(hex_max.value) and hex_max.value > 1.8e19);
    const bin_hi = evaluate("0b1000000000000000000000000000000000000000000000000000000000000000").?;
    try std.testing.expectApproxEqRel(@as(f64, 9223372036854775808.0), bin_hi.value, 1e-12);
}

test "temperature conversions copy what they show (MYP-674)" {
    var plain_buffer: [64]u8 = undefined;
    var exact_buffer: [64]u8 = undefined;
    var display_buffer: [32]u8 = undefined;
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "37 c to f", "98.6", "98.6" },
        .{ "20 c to f", "68", "68" },
        .{ "-40 c to f", "-40", "-40" },
        .{ "50 f to c", "10", "10" },
        .{ "98.6 f to c", "37", "37" },
        .{ "0 k to f", "-459.67", "-459.67" },
        .{ "-459.67 f to k", "0", "0" },
        .{ "300 k to c", "26.85", "26.85" },
        .{ "12.5 f to f", "12.5", "12.5" },
    }) |case| {
        const input, const shown, const copied = case;
        const value = evaluate(input).?.value;
        try std.testing.expectEqualStrings(shown, formatDisplay(&display_buffer, value));
        try std.testing.expectEqualStrings(copied, formatPlain(&plain_buffer, value));
    }
    // Every whole degree from -50 to 150 copies the correctly rounded value.
    const names = [_]u8{ 'c', 'f', 'k' };
    for (0..201) |step| {
        const amount = @as(i32, @intCast(step)) - 50;
        for (names) |source| {
            for (names) |target| {
                if (source == target) continue;
                var input_buffer: [32]u8 = undefined;
                const input = try std.fmt.bufPrint(
                    &input_buffer,
                    "{d} {c} to {c}",
                    .{ amount, source, target },
                );
                const value = evaluate(input).?.value;
                const exact = exactTemperature(@floatFromInt(amount), source, target);
                try std.testing.expectEqualStrings(
                    formatPlain(&exact_buffer, @floatCast(exact)),
                    formatPlain(&plain_buffer, value),
                );
            }
        }
    }
}

/// The conversion in f128, whose rounding error is far below an f64's.
fn exactTemperature(amount: f128, source: u8, target: u8) f128 {
    const celsius: f128 = switch (source) {
        'c' => amount,
        'f' => (amount - 32) * 5 / 9,
        'k' => amount - 273.15,
        else => unreachable,
    };
    return switch (target) {
        'c' => celsius,
        'f' => celsius * 9 / 5 + 32,
        'k' => celsius + 273.15,
        else => unreachable,
    };
}
