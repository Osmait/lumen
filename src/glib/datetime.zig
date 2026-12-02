//! GLib GTimeZone and GDateTime wrappers for DST-safe calendar arithmetic.

const c = @import("c");
const OwnedString = @import("error.zig").OwnedString;

pub const TimeZone = struct {
    ptr: *c.GTimeZone,

    pub fn local() TimeZone {
        return .{ .ptr = c.g_time_zone_new_local() };
    }

    pub fn byIdentifier(id: [:0]const u8) ?TimeZone {
        return .{ .ptr = c.g_time_zone_new_identifier(id.ptr) orelse return null };
    }

    pub fn unref(self: TimeZone) void {
        c.g_time_zone_unref(self.ptr);
    }
};

pub const DateTime = struct {
    ptr: *c.GDateTime,

    pub fn new(
        tz: TimeZone,
        y: c_int,
        m: c_int,
        d: c_int,
        h: c_int,
        min: c_int,
        sec: f64,
    ) ?DateTime {
        return .{ .ptr = c.g_date_time_new(tz.ptr, y, m, d, h, min, sec) orelse return null };
    }

    pub fn fromUnixUtc(unix_s: i64) ?DateTime {
        return .{ .ptr = c.g_date_time_new_from_unix_utc(unix_s) orelse return null };
    }

    pub fn fromUnixLocal(unix_s: i64) ?DateTime {
        return .{ .ptr = c.g_date_time_new_from_unix_local(unix_s) orelse return null };
    }

    pub fn toTimeZone(self: DateTime, tz: TimeZone) ?DateTime {
        return .{ .ptr = c.g_date_time_to_timezone(self.ptr, tz.ptr) orelse return null };
    }

    pub fn addDays(self: DateTime, days: c_int) ?DateTime {
        return .{ .ptr = c.g_date_time_add_days(self.ptr, days) orelse return null };
    }

    pub fn addYears(self: DateTime, years: c_int) ?DateTime {
        return .{ .ptr = c.g_date_time_add_years(self.ptr, years) orelse return null };
    }

    pub fn year(self: DateTime) c_int {
        return c.g_date_time_get_year(self.ptr);
    }

    pub fn month(self: DateTime) c_int {
        return c.g_date_time_get_month(self.ptr);
    }

    pub fn dayOfMonth(self: DateTime) c_int {
        return c.g_date_time_get_day_of_month(self.ptr);
    }

    pub fn toUnix(self: DateTime) i64 {
        return c.g_date_time_to_unix(self.ptr);
    }

    pub fn format(self: DateTime, fmt: [:0]const u8) ?OwnedString {
        return .{ .ptr = c.g_date_time_format(self.ptr, fmt.ptr) orelse return null };
    }

    pub fn unref(self: DateTime) void {
        c.g_date_time_unref(self.ptr);
    }
};
