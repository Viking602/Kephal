//! Calendar conversion and protocol timestamps. Monotonic time is only for elapsed intervals.
const std = @import("std");

pub fn awakeMs() i64 {
    return std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io()).toMilliseconds();
}

// Howard Hinnant's civil calendar algorithms, relative to 1970-01-01.
pub fn daysFromCivil(y_in: i32, mo: u8, d: u8) i64 {
    const y: i64 = @as(i64, y_in) - @as(i64, @intFromBool(mo <= 2));
    const era = @divFloor(y, 400);
    const yoe: u64 = @intCast(y - era * 400);
    const m_adj: u64 = if (mo > 2) @as(u64, mo) - 3 else @as(u64, mo) + 9;
    const doy = (153 * m_adj + 2) / 5 + @as(u64, d) - 1;
    const doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    return era * 146097 + @as(i64, @intCast(doe)) - 719468;
}

pub fn civilFromDays(z_in: i64) struct { y: i32, m: u8, d: u8 } {
    const z = z_in + 719468;
    const era = @divFloor(z, 146097);
    const doe: u64 = @intCast(z - era * 146097);
    const yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    const y_raw: i64 = @as(i64, @intCast(yoe)) + era * 400;
    const doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp = (5 * doy + 2) / 153;
    const d: u8 = @intCast(doy - (153 * mp + 2) / 5 + 1);
    const mo: u8 = @intCast(if (mp < 10) mp + 3 else mp - 9);
    const y: i32 = @intCast(y_raw + @as(i64, @intFromBool(mo <= 2)));
    return .{ .y = y, .m = mo, .d = d };
}

pub fn rfc3339Alloc(a: std.mem.Allocator, secs: i64) ![]u8 {
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(secs, 0)) };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        yd.year,              md.month.numeric(),      @as(u32, md.day_index) + 1,
        ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
    });
}

pub const Timestamp = struct {
    seconds: i64,
    micros: i64,

    pub fn milliseconds(self: Timestamp) i64 {
        return self.seconds * 1000 + @divTrunc(self.micros, 1000);
    }
    pub fn microseconds(self: Timestamp) i64 {
        return self.seconds * 1_000_000 + self.micros;
    }
};

pub const ParseOptions = struct {
    allow_missing_zone: bool = false,
    allow_compact_zone: bool = false,
    allow_space: bool = false,
    allow_leap_second: bool = false,
    min_year: u16 = 2,
};

// Protocol fields contain exactly two or four decimal digits. Integer
// parsers for source literals also accept separators such as underscores.
fn decimal(comptime T: type, digits: []const u8) ?T {
    var result: T = 0;
    for (digits) |digit| {
        if (!std.ascii.isDigit(digit)) return null;
        result = result * 10 + (digit - '0');
    }
    return result;
}

pub fn dateDays(raw: []const u8, min_year: u16) ?i64 {
    if (raw.len < 10 or raw[4] != '-' or raw[7] != '-') return null;
    const year = decimal(u16, raw[0..4]) orelse return null;
    const month = decimal(u8, raw[5..7]) orelse return null;
    const day = decimal(u8, raw[8..10]) orelse return null;
    if (year < min_year or month == 0 or month > 12 or day == 0 or day > std.time.epoch.getDaysInMonth(year, @fromBackingInt(@intCast(month)))) return null;
    return daysFromCivil(year, month, day);
}

/// Parse once and convert the fraction at the precision needed by the caller.
/// Legacy DB rows can contain a space and a numeric offset without a colon.
pub fn parse(raw: []const u8, opts: ParseOptions) ?Timestamp {
    if (raw.len < 19 or raw[13] != ':' or raw[16] != ':') return null;
    if (raw[10] != 'T' and raw[10] != 't' and !(opts.allow_space and raw[10] == ' ')) return null;
    const days = dateDays(raw, opts.min_year) orelse return null;
    const h = decimal(u8, raw[11..13]) orelse return null;
    const m = decimal(u8, raw[14..16]) orelse return null;
    const sec = decimal(u8, raw[17..19]) orelse return null;
    if (h > 23 or m > 59 or sec > 59 + @as(u8, @intFromBool(opts.allow_leap_second))) return null;
    var pos: usize = 19;
    var fraction: i64 = 0;
    if (pos < raw.len and raw[pos] == '.') {
        pos += 1;
        if (pos == raw.len or !std.ascii.isDigit(raw[pos])) return null;
        var scale: i64 = 100_000;
        while (pos < raw.len and std.ascii.isDigit(raw[pos])) : (pos += 1) {
            fraction += (raw[pos] - '0') * scale;
            scale = @divTrunc(scale, 10);
        }
    }
    const zone = raw[pos..];
    var offset: i64 = 0;
    if (zone.len == 0) {
        if (!opts.allow_missing_zone) return null;
    } else if (!std.ascii.eqlIgnoreCase(zone, "Z")) {
        if (zone[0] != '+' and zone[0] != '-') return null;
        if (!(zone.len == 6 and zone[3] == ':') and !(zone.len == 5 and opts.allow_compact_zone)) return null;
        const oh = decimal(u8, zone[1..3]) orelse return null;
        const om = decimal(u8, zone[zone.len - 2 ..]) orelse return null;
        if (oh > 23 or om > 59) return null;
        offset = @as(i64, oh) * 3600 + @as(i64, om) * 60;
        if (zone[0] == '-') offset = -offset;
    }
    return .{ .seconds = days * 86400 + @as(i64, h) * 3600 + @as(i64, m) * 60 + sec - offset, .micros = fraction };
}

pub fn parseStored(raw: []const u8) ?Timestamp {
    return parse(std.mem.trim(u8, raw, " \t\r\n"), .{ .allow_missing_zone = true, .allow_compact_zone = true, .allow_space = true, .min_year = 1970 });
}

test "timestamp units, negative epoch, leap years and stored offsets" {
    const t = std.testing;
    const ts = parse("1970-01-01T08:00:00.123456789+08:00", .{}).?;
    try t.expectEqual(123456, ts.microseconds());
    try t.expectEqual(123, ts.milliseconds());
    try t.expectEqual(-1, parse("1969-12-31T23:59:59.999999Z", .{}).?.milliseconds());
    try t.expectEqual(0, parseStored("1970-01-01 05:30:00+0530").?.seconds);
    try t.expectEqual(0, parseStored("1970-01-01 00:00:00").?.seconds);
    try t.expectEqual(60, parse("1970-01-01T00:00:60Z", .{ .allow_leap_second = true }).?.seconds);
    try t.expectEqual(0, parse("1969-12-31T23:30:00-00:30", .{}).?.seconds);
    try t.expectEqual(29, civilFromDays(dateDays("2024-02-29", 2).?).d);
    for ([_][]const u8{ "20_4-01-01T00:00:00Z", "2025-02-29T00:00:00Z", "2024-01-01T00:00:00", "2024-01-01T00:00:00+25:00", "2024-01-01T00:00:00.Z" }) |bad| {
        try t.expect(parse(bad, .{}) == null);
    }
}
