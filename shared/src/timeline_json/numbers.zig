//! Fast paths accept a subset of JSON numbers. Large exponents, long mantissas,
//! coercions and quoted numbers still go through std.json's typed converter.
const std = @import("std");
const cpu = @import("cpu.zig");

pub fn Parsed(comptime T: type) type {
    return struct { value: T, len: usize };
}

inline fn digit(c: u8) bool {
    return c -% '0' < 10;
}

inline fn firstNonDigit(word: u64) usize {
    // A carry or borrow can only affect lanes after the first non-digit.
    const invalid = ((word +% 0x4646464646464646) | (word -% 0x3030303030303030)) & 0x8080808080808080;
    return @ctz(invalid) / 8;
}

inline fn eight(word: u64) u32 {
    const d = word & 0x0f0f0f0f0f0f0f0f;
    const pairs = ((d * 10) + (d >> 8)) & 0x00ff00ff00ff00ff;
    const quads = ((pairs * 100) + (pairs >> 16)) & 0x0000ffff0000ffff;
    return @intCast((quads & 0xffff) * 10000 + (quads >> 32));
}

pub fn integer(comptime T: type, input: []const u8) ?Parsed(T) {
    if (input.len == 0) return null;
    if (T == i64 and input.len > 1 and digit(input[0]) and
        (input[1] == ',' or input[1] == '}' or input[1] == ']'))
        return .{ .value = input[0] - '0', .len = 1 };
    const neg = input[0] == '-';
    var i: usize = @intFromBool(neg);
    if (i == input.len or !digit(input[i])) return null;
    var v: i64 = 0;
    if (input[i] == '0') {
        i += 1;
    } else {
        if (input.len - i >= 8) {
            const word = std.mem.readInt(u64, input[i..][0..8], .little);
            if (firstNonDigit(word) == 8) {
                v = eight(word);
                i += 8;
            }
        }
        // 18 decimal digits fit in an i64 even for the all-nines case.
        const end = @min(input.len, @as(usize, @intFromBool(neg)) + 18);
        while (i < end and digit(input[i])) : (i += 1) v = v * 10 + (input[i] - '0');
    }
    if (i < input.len) switch (input[i]) {
        '0'...'9', '.', 'e', 'E' => return null,
        else => {},
    };
    return .{ .value = std.math.cast(T, if (neg) -v else v) orelse return null, .len = i };
}

const powers = [_]f64{ 1, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22 };

inline fn fractionBatch(input: []const u8, out: []f64) cpu.Progress {
    const quad = @import("quad.zig");
    if (quad.supported) {
        const batch = quad.batch(input, out);
        return .{ .read = batch.bytes, .written = batch.count };
    }
    if (cpu.get()) |kernels| {
        if (kernels.fractions) |run| {
            var result: cpu.Progress = undefined;
            run(input.ptr, input.len, out.ptr, out.len, &result);
            return result;
        }
    }
    return .{ .read = 0, .written = 0 };
}

/// Decode a run of compact fractions separated by commas. Classify up to
/// sixteen decimal digits at once and accumulate in two independent groups.
/// Leave the last value and any uncommon spelling for the general path.
pub fn fractions(input: []const u8, out: []f64) struct { count: usize, bytes: usize } {
    const V = @Vector(16, u8);
    var pos: usize = 0;
    var count: usize = 0;
    while (count < out.len and input.len - pos >= 19) {
        if (input.len - pos >= 64 and out.len - count >= 4) {
            const run = fractionBatch(input[pos..], out[count..]);
            pos += run.read;
            count += run.written;
            if (count == out.len or input.len - pos < 19) break;
        }
        const neg = input[pos] == '-';
        const start = pos + @as(usize, @intFromBool(neg));
        if (input[start] != '0' or input[start + 1] != '.') break;
        const digits = input[start + 2 ..];
        const v: V = digits[0..16].*;
        const stops: u16 = @bitCast(v -% @as(V, @splat('0')) > @as(V, @splat(9)));
        const n: usize = if (@import("builtin").cpu.arch.endian() == .little) @ctz(stops) else @clz(stops);
        if (n == 0 or n == 16 or digits[n] != ',') break;
        const first = std.mem.readInt(u64, digits[0..8], .little);
        const m: i64 = if (n <= 8)
            eight(first << @intCast((8 - n) * 8))
        else
            @as(i64, eight(first << @intCast((16 - n) * 8))) * 100000000 +
                eight(std.mem.readInt(u64, digits[n - 8 ..][0..8], .little));
        const f = @as(f64, @floatFromInt(m)) / powers[n];
        out[count] = if (neg) -f else f;
        count += 1;
        pos = start + 2 + n + 1;
    }
    return .{ .count = count, .bytes = pos };
}

/// The integer mantissa and the power of ten are exactly representable.
/// One multiplication or division rounds once. Apply the sign even for -0.
pub fn decimal(input: []const u8) ?Parsed(f64) {
    if (input.len == 0) return null;
    const neg = input[0] == '-';
    const start: usize = @intFromBool(neg);
    if (input.len == start or !digit(input[start])) return null;
    var i = start + 1;
    var m: i64 = input[start] - '0';
    if (m != 0) {
        while (i < input.len and digit(input[i])) : (i += 1) {
            if (i - start >= 15) return null;
            m = m * 10 + (input[i] - '0');
        }
    }
    var frac: usize = 0;
    if (i < input.len and input[i] == '.') {
        i += 1;
        const dot = i;
        const limit = if (m == 0) 15 else 15 - (i - 1 - start);
        if (input.len - i >= 8 and limit >= 8) {
            const word = std.mem.readInt(u64, input[i..][0..8], .little);
            if (firstNonDigit(word) == 8) {
                m = m * 100000000 + eight(word);
                i += 8;
            }
        }
        while (i < input.len and digit(input[i])) : (i += 1) {
            if (i - dot == limit) return null;
            m = m * 10 + (input[i] - '0');
        }
        frac = i - dot;
        if (frac == 0) return null;
    }
    // All powers through 10^22 are exact doubles (5^22 fits in 53
    // bits). Fold the exponent into the scale before a single rounding.
    const x: f64 = @floatFromInt(m);
    var scale: i32 = -@as(i32, @intCast(frac));
    if (i < input.len and digit(input[i])) return null;
    if (i < input.len and (input[i] | 32) == 'e') {
        i += 1;
        if (i >= input.len) return null;
        const minus = input[i] == '-';
        if (minus or input[i] == '+') i += 1;
        const begin = i;
        var exp: i32 = 0;
        while (i < input.len and digit(input[i])) : (i += 1) {
            if (exp > 3) return null;
            exp = exp * 10 + (input[i] - '0');
        }
        if (i == begin) return null;
        scale += if (minus) -exp else exp;
        if (scale > 22 or scale < -22) return null;
    }
    const f = if (scale > 0) x * powers[@intCast(scale)] else x / powers[@intCast(-scale)];
    return .{ .value = if (neg) -f else f, .len = i };
}

test "packed decimal conversion finds the first bad byte in any lane" {
    const t = std.testing;
    var sample = "12345678".*;
    try t.expectEqual(12345678, eight(std.mem.readInt(u64, &sample, .little)));
    for (0..8) |i| {
        for (0..256) |c| {
            sample[i] = @intCast(c);
            try t.expectEqual(if (digit(sample[i])) @as(usize, 8) else i, firstNonDigit(std.mem.readInt(u64, &sample, .little)));
        }
        sample[i] = '1';
    }
}

test "decimal exponent scales round to exactly the same bits as the full converter" {
    const testing = std.testing;
    var random = std.Random.DefaultPrng.init(0xd0f193dd);
    var buf: [64]u8 = undefined;
    for (0..24000) |i| {
        const m = random.random().uintLessThan(u64, 1000000000000000);
        const scale = @as(i32, @intCast(i % 81)) - 40;
        const text = try std.fmt.bufPrint(&buf, "{s}{d}.{d:0>9}{s}{s}{d:0>3}", .{
            if (i % 2 == 0) "" else "-",
            m / 1000000000,
            m % 1000000000,
            if (i % 7 == 0) "e" else "E",
            if (scale < 0) "-" else "+",
            @abs(scale),
        });
        const n = decimal(text) orelse {
            if (scale >= -13 and scale <= 31) return error.UnexpectedFallback;
            continue;
        };
        const expected = try std.fmt.parseFloat(f64, text);
        try testing.expectEqual(text.len, n.len);
        try testing.expectEqual(@as(u64, @bitCast(expected)), @as(u64, @bitCast(n.value)));
    }
    for ([_][]const u8{ "-0e-001", "0E+22", "1e22", "-1e-22", "12345678.1234567e+29", "3.0E0001", "0.000000000000001E+37" }) |text| {
        const n = decimal(text) orelse return error.UnexpectedFallback;
        const expected = try std.fmt.parseFloat(f64, text);
        try testing.expectEqual(text.len, n.len);
        try testing.expectEqual(@as(u64, @bitCast(expected)), @as(u64, @bitCast(n.value)));
    }
    for ([_][]const u8{ "01e-9", "1e23", "-2e-23", "1e", "0.e1", "-1E+", "2E-", "0E+-2", "5e+12345678901234" }) |bad| {
        try testing.expect(decimal(bad) == null);
    }
}
