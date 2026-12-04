//! glibc/libc allocator tuning, heap statistics, trimming, path canonicalization
//! and the locale. Kept out of `src/os` so the static `lumen` client stays
//! completely libc-free, and out of `c` (GLib/GTK bindings only).

const std = @import("std");

pub const path_max = std.c.PATH_MAX;

pub const HeapStats = struct {
    in_use_bytes: usize,
    free_kept_bytes: usize,
    mmap_bytes: usize,
};

const M_MMAP_THRESHOLD: c_int = -3;
const M_ARENA_MAX: c_int = -8;

extern fn mallopt(parameter: c_int, value: c_int) c_int;
extern fn malloc_trim(pad: usize) c_int;

const MallInfo2 = extern struct {
    arena: usize,
    ordblks: usize,
    smblks: usize,
    hblks: usize,
    hblkhd: usize,
    usmblks: usize,
    fsmblks: usize,
    uordblks: usize,
    fordblks: usize,
    keepcost: usize,
};
extern fn mallinfo2() MallInfo2;

pub fn tuneAllocator(mmap_threshold_bytes: i32, arenas_max: i32) void {
    _ = mallopt(M_MMAP_THRESHOLD, mmap_threshold_bytes);
    _ = mallopt(M_ARENA_MAX, arenas_max);
}

pub fn trimHeap() void {
    _ = malloc_trim(0);
}

pub fn heapStats() HeapStats {
    const info = mallinfo2();
    return .{
        .in_use_bytes = info.uordblks,
        .free_kept_bytes = info.fordblks,
        .mmap_bytes = info.hblkhd,
    };
}

/// glibc's locale categories.
const LC_NUMERIC: c_int = 1;
const LC_ALL: c_int = 6;

/// struct lconv, only its first field (the rest is never read).
const Lconv = extern struct { decimal_point: [*:0]const u8 };
extern fn setlocale(category: c_int, locale: ?[*:0]const u8) ?[*:0]const u8;
extern fn localeconv() *const Lconv;

/// Formats and reads numbers as the C locale does, whatever the rest is.
/// Not thread-safe (setlocale): call it before other threads format numbers.
pub fn setNumericLocaleC() void {
    _ = setlocale(LC_NUMERIC, "C");
}

/// Switches every locale category to `name`; false when it is not installed.
/// Not thread-safe (setlocale).
pub fn setAllLocale(name: [*:0]const u8) bool {
    return setlocale(LC_ALL, name) != null;
}

/// The current numeric locale's decimal point (its first byte).
pub fn decimalPoint() u8 {
    return localeconv().decimal_point[0];
}

pub fn realpath(path: [:0]const u8, buffer: *[path_max:0]u8) ?[:0]const u8 {
    const resolved = std.c.realpath(path, buffer) orelse return null;
    return std.mem.span(resolved);
}

test "setNumericLocaleC keeps '.' as decimal point" {
    setNumericLocaleC();
    try std.testing.expectEqual(@as(u8, '.'), decimalPoint());
}

test "trimHeap, heapStats and realpath work against glibc" {
    trimHeap();
    const info = heapStats();
    _ = info.in_use_bytes;
    var buffer: [path_max:0]u8 = undefined;
    const resolved = realpath("/", &buffer) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("/", resolved);
}
