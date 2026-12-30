//! Four short JSON fractions per block on targets with byte permutation.
//! Keep uncommon spellings and the tail in the portable numeric reader.
const builtin = @import("builtin");
pub const supported = builtin.cpu.arch == .x86_64 and builtin.zig_backend == .stage2_llvm and
    builtin.cpu.has(.x86, .avx512vbmi) and builtin.cpu.has(.x86, .avx512vbmi2) and
    builtin.cpu.has(.x86, .avx512bw) and builtin.cpu.has(.x86, .avx2) and builtin.cpu.has(.x86, .bmi2);

const Bytes = @Vector(64, u8);
const Floats = @Vector(4, f64);

/// A byte table of interleaved decimal point and comma positions.
inline fn boundaries(bits: u64) Bytes {
    const seq = comptime blk: {
        var data: [64]u8 = undefined;
        for (0..64) |i| data[i] = i;
        break :blk @as(Bytes, data);
    };
    return asm ("vpcompressb %[v], %[out] {%[keep]} {z}"
        : [out] "=v" (-> Bytes),
        : [v] "v" (seq),
          [keep] "{k1}" (bits),
    );
}

inline fn expand(offsets: Bytes, comptime which: usize) Bytes {
    const indices = comptime blk: {
        var table: [64]i32 = undefined;
        for (0..64) |i| table[i] = (i / 16) * 2 + which;
        break :blk table;
    };
    return @shuffle(u8, offsets, undefined, indices);
}

/// Each group starts with a zero and contains 15 decimal digits. Pairwise
/// multiply-adds reduce to 2, 4 and 8 digit groups without saturation.
inline fn convert(digits: Bytes) Floats {
    const pairs = asm ("vpmaddubsw %[scale], %[v], %[out]"
        : [out] "=v" (-> @Vector(32, u16)),
        : [scale] "v" (@as(@Vector(32, u16), @splat(0x010a))),
          [v] "v" (digits),
    );
    const quads = asm ("vpmaddwd %[scale], %[v], %[out]"
        : [out] "=v" (-> @Vector(16, u32)),
        : [scale] "v" (@as(@Vector(16, u32), @splat(0x00010064))),
          [v] "v" (pairs),
    );
    const groups = asm ("vpmaddwd %[scale], %[v], %[out]"
        : [out] "=v" (-> @Vector(8, u32)),
        : [scale] "v" (@as(@Vector(8, u32), @splat(0x00012710))),
          [v] "v" (@as(@Vector(16, u16), @truncate(quads))),
    );
    const Ints = @Vector(4, u64);
    const words: Ints = @bitCast(groups);
    const mantissas = (words & @as(Ints, @splat(0xffffffff))) * @as(Ints, @splat(100000000)) + (words >> @splat(32));
    // For m/10^15 the distance to any binary64 rounding midpoint is
    // at least 1/(2*5^15) ulps. The split constant and the rounded low
    // product contribute less than 2^-50 ulps before the fused rounding.
    const hi: f64 = 1e-15;
    const lo: f64 = @floatCast(@as(f128, 1e-15) - @as(f128, hi));
    const x: Floats = @floatFromInt(mantissas);
    return @mulAdd(Floats, x, @splat(hi), x * @as(Floats, @splat(lo)));
}

inline fn parse(input: *const [64]u8, out: *[4]f64) usize {
    const raw: Bytes = input.*;
    const commas: u64 = @bitCast(raw == @as(Bytes, @splat(',')));
    // Deposit bit 3 at the fourth comma, or return a zero mask when
    // the block contains fewer than four complete tokens.
    const fourth = asm ("pdep %[mask], %[values], %[out]"
        : [out] "=r" (-> u64),
        : [values] "r" (@as(u64, 8)),
          [mask] "r" (commas),
    );
    const last = @ctz(fourth);
    const digits = raw -% @as(Bytes, @splat('0'));
    const non_digit: u64 = @bitCast(digits > @as(Bytes, @splat(9)));
    // Check every byte of four complete [-]0.[0-9]{1,15}, tokens. Extra
    // input in the vector is handled by the next iteration.
    const starts = (commas << 1) | 1;
    const signs: u64 = @bitCast(raw == @as(Bytes, @splat('-')));
    const dots: u64 = @bitCast(raw == @as(Bytes, @splat('.')));
    const zeros = starts +% signs;
    const punctuation = boundaries(dots | commas);
    const bad = (signs & ~starts) | (zeros & ~@as(u64, @bitCast(raw == @as(Bytes, @splat('0'))))) |
        (dots ^ (zeros << 1)) |
        (non_digit ^ (commas | signs | dots));
    const points = expand(punctuation, 0);
    const ends = expand(punctuation, 1);
    const ramp = comptime blk: {
        var offsets: [64]u8 = undefined;
        for (0..64) |i| offsets[i] = if (i % 16 == 0) 255 else i % 16;
        break :blk @as(Bytes, offsets);
    };
    const indices = points +% ramp;
    const gathered = asm ("vpermb %[v], %[idx], %[out]"
        : [out] "=v" (-> Bytes),
        : [v] "v" (digits),
          [idx] "v" (indices),
    );
    const keep = indices < ends;
    const values = convert(@select(u8, keep, gathered, @as(Bytes, @splat(0))));
    const neg = asm ("pext %[mask], %[values], %[out]"
        : [out] "=r" (-> u64),
        : [values] "r" (signs),
          [mask] "r" (starts),
    );
    // Nothing has been stored yet. All speculative vector lookups stay
    // within registers. The multiply above is bounded by (2^32-1)*10^8
    // plus one u32 even on malformed input. If last is 64 this also fails.
    if (@ctz(bad) <= last) return 0;
    if (@reduce(.Or, ends -% points -% @as(Bytes, @splat(2)) > @as(Bytes, @splat(14)))) return 0;
    out.* = @select(f64, @as(@Vector(4, bool), @bitCast(@as(u4, @truncate(neg)))), -values, values);
    return @as(usize, last) + 1;
}

pub noinline fn batch(input: []const u8, out: []f64) struct { count: usize, bytes: usize } {
    var n: usize = 0;
    var pos: usize = 0;
    while (out.len - n >= 4 and input.len - pos >= 64) {
        const used = parse(input[pos..][0..64], out[n..][0..4]);
        if (used == 0) break;
        pos += used;
        n += 4;
    }
    return .{ .count = n, .bytes = pos };
}

test "vector mantissas match strict scalar division exactly" {
    if (!supported) return error.SkipZigTest;
    const std = @import("std");
    const unit = 1000000000000000;
    const edges = [_]u64{ 0, 1, 2, unit - 2, unit - 1, unit / 2, unit / 2 - 1, unit / 4 + 1 };
    var random = std.Random.DefaultPrng.init(0x5ccfb429b);
    for (0..25000) |i| {
        var raw: [64]u8 = undefined;
        var want: [4]f64 = undefined;
        for (&want, 0..) |*n, lane| {
            var x = if (i < 2) edges[4 * i + lane] else random.random().uintLessThan(u64, unit);
            n.* = @as(f64, @floatFromInt(x)) / 1e15;
            for (0..16) |j| {
                raw[16 * lane + 15 - j] = @intCast(x % 10);
                x /= 10;
            }
        }
        const got: [4]f64 = convert(raw);
        try std.testing.expectEqualSlices(u8, std.mem.asBytes(&want), std.mem.asBytes(&got));
    }
}
