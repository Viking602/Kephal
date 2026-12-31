const std = @import("std");
const Scanner = std.json.Scanner;
const builtin = @import("builtin");
const cpu = @import("cpu.zig");

// Compile only instructions available on the selected target. In particular,
// AVX-512F by itself does not provide byte comparisons.
const width = if (builtin.cpu.arch.isX86() and builtin.cpu.has(.x86, .avx512bw) and
    builtin.zig_backend != .stage2_x86_64) 64 else @min(32, std.simd.suggestVectorLength(u8) orelse 1);
const packed_bytes = builtin.cpu.arch == .x86_64 and builtin.zig_backend == .stage2_llvm and
    builtin.cpu.has(.x86, .avx512vbmi2) and builtin.cpu.has(.x86, .avx512vbmi) and builtin.cpu.has(.x86, .avx512bw);

/// Leave output storage uninitialized until a validated token is written.
/// Allocator.alloc would otherwise fill the entire buffer in safety builds.
/// Callers may publish only the prefix filled by the decoder or memcpy.
pub fn reserve(a: std.mem.Allocator, len: usize) std.mem.Allocator.Error![]u8 {
    if (len == 0) return &.{};
    const bytes = a.rawAlloc(len, .of(u8), @returnAddress()) orelse return error.OutOfMemory;
    return bytes[0..len];
}

pub const String = struct {
    bytes: []const u8,
    len: usize,

    pub fn decode(s: String, a: std.mem.Allocator) ![]u8 {
        const dest = try reserve(a, s.len);
        if (s.len == s.bytes.len) {
            @memcpy(dest, s.bytes);
            return dest;
        }
        s.unescape(dest);
        return dest;
    }

    /// Write a previously validated token into its exact-length allocation.
    pub fn unescape(s: String, dest: []u8) void {
        std.debug.assert(dest.len == s.len);
        if (s.len >= 128) {
            if (cpu.get()) |kernels| return kernels.unescape(s.bytes.ptr, s.bytes.len, dest.ptr, dest.len);
        }
        var i: usize = 0;
        var j: usize = 0;
        if (packed_bytes) {
            const consumed = wide(true, true, s.bytes, dest) catch unreachable;
            i = consumed.read;
            j = consumed.written;
        }
        // With a known length we can store a pair's shifted suffix eagerly.
        // Even the last pair has space for the speculative 32-byte store.
        while (dest.len - j >= 64) {
            const v: Vec = s.bytes[i..][0..32].*;
            const starts = escapeStarts(mask(v == @as(Vec, @splat('\\'))));
            const unicode = (starts << 1) & mask(v == @as(Vec, @splat('u')));
            const n: usize = if (unicode != 0) @ctz(unicode) - 1 else 32 - @as(usize, starts >> 31);
            const pairs = starts & before(n);
            copyBlock(dest[j..], s.bytes[i..], pairs);
            j += n - @popCount(pairs);
            i += n;
            if (unicode != 0 or (n == 31 and starts >> 31 != 0)) {
                const escape = readEscape(s.bytes[i..]) catch unreachable;
                escape.write(dest[j..]);
                i += escape.consumed;
                j += escape.len;
            }
        }
        while (i < s.bytes.len) {
            if (s.bytes[i] != '\\') {
                dest[j] = s.bytes[i];
                j += 1;
                i += 1;
                continue;
            }
            const e = readEscape(s.bytes[i..]) catch unreachable;
            e.write(dest[j..]);
            i += e.consumed;
            j += e.len;
        }
        std.debug.assert(j == s.len);
    }
};

inline fn before(n: usize) u32 {
    return @truncate((@as(u64, 1) << @intCast(n)) - 1);
}

fn escapedByte(ch: u8) u8 {
    return switch (ch) {
        'b' => 8,
        'f' => 12,
        'r' => '\r',
        't' => '\t',
        'n' => '\n',
        else => ch,
    };
}

fn copyBlock(dest: []u8, input: []const u8, pairs: u32) void {
    dest[0..32].* = input[0..32].*;
    var remaining = pairs;
    var removed: usize = 0;
    while (remaining != 0) : (remaining &= remaining - 1) {
        const k: usize = @ctz(remaining);
        const pos = k - removed;
        dest[pos] = escapedByte(input[k + 1]);
        dest[pos + 1 ..][0..32].* = input[k + 2 ..][0..32].*;
        removed += 1;
    }
}

const Escape = struct {
    code: u21,
    consumed: usize,
    len: usize,

    fn write(self: Escape, out: []u8) void {
        if (self.len == 1) {
            out[0] = @intCast(self.code);
        } else {
            _ = std.unicode.utf8Encode(self.code, out) catch unreachable;
        }
    }
};

fn hex4(bytes: []const u8) Scanner.Error!u16 {
    if (bytes.len < 4) return error.UnexpectedEndOfInput;
    var code: u16 = 0;
    inline for (0..4) |i| {
        const c = bytes[i];
        const digit = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f', 'A'...'F' => (c | 32) - 'a' + 10,
            else => return error.SyntaxError,
        };
        code = (code << 4) | digit;
    }
    return code;
}

/// Consume one complete escape, including the second half of a UTF-16
/// surrogate pair. Resume vector processing immediately after it.
fn readEscape(bytes: []const u8) Scanner.Error!Escape {
    if (bytes.len < 2) return error.UnexpectedEndOfInput;
    switch (bytes[1]) {
        '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => return .{ .code = escapedByte(bytes[1]), .consumed = 2, .len = 1 },
        'u' => {},
        else => return error.SyntaxError,
    }
    const first = try hex4(bytes[2..]);
    if (first < 0xd800 or first > 0xdfff) return .{
        .code = first,
        .consumed = 6,
        .len = std.unicode.utf8CodepointSequenceLength(first) catch unreachable,
    };
    if (first >= 0xdc00) return error.SyntaxError;
    if (bytes.len < 8) return error.UnexpectedEndOfInput;
    if (bytes[6] != '\\' or bytes[7] != 'u') return error.SyntaxError;
    const second = try hex4(bytes[8..]);
    const code = std.unicode.utf16DecodeSurrogatePair(&.{ first, second }) catch return error.SyntaxError;
    return .{ .code = code, .consumed = 12, .len = 4 };
}

/// Process several vectors per branch on plain strings. A signed comparison
/// detects both control characters and non-ASCII bytes. No padding required.
noinline fn plain(comptime lanes: usize, comptime write: bool, input: []const u8, out: []u8) usize {
    if (lanes < 16) return 0;
    const V = @Vector(lanes, u8);
    const I = @Vector(lanes, i8);
    const M = @Int(.unsigned, lanes);
    if (lanes == 64 and builtin.cpu.arch == .x86_64 and builtin.zig_backend == .stage2_llvm and builtin.cpu.has(.x86, .avx512vbmi)) {
        // vpermb indexes by the low six bits. The quote shares a slot
        // with 'b' (above its threshold), the slash with a control byte.
        // Saturating signed subtraction keeps every non-ASCII lane negative.
        const thresholds = comptime blk: {
            var table: [64]i8 = @splat(32);
            table['"'] = '"' + 1;
            table['\\' & 63] = '\\' + 1;
            break :blk @as(I, table);
        };
        var i: usize = 0;
        if (input.len >= 8 * lanes) {
            const v: V = input[0..lanes].*;
            const min_byte = asm ("vpermb %[v], %[idx], %[out]"
                : [out] "=v" (-> I),
                : [v] "v" (thresholds),
                  [idx] "v" (v),
            );
            if (@as(M, @bitCast(@as(I, @bitCast(v)) < min_byte)) != 0) return 0;
            if (write) out[0..lanes].* = v;
            i = if (write) lanes else lanes - (@intFromPtr(input.ptr) & (lanes - 1));
        }
        // Read-only scans can keep more loads in flight. Prefetch alternate
        // lines only for streams large enough to leave the private cache.
        const block = if (write) 8 else 16;
        while (input.len - i >= block * lanes) : (i += block * lanes) {
            if (!write and input.len >= 2 << 20 and input.len - i >= 2048 + block * lanes) {
                inline for (0..block / 2) |k| @prefetch(&input[i + 2048 + k * 2 * lanes], .{ .rw = .read, .locality = 3, .cache = .data });
            }
            const load = input[i..][0 .. block * lanes];
            const store = if (write) out[i..][0 .. block * lanes] else {};
            var low: [2]I = @splat(@splat(0));
            inline for (0..block) |k| {
                const v: V = load[k * lanes ..][0..lanes].*;
                const min_byte = asm ("vpermb %[v], %[idx], %[out]"
                    : [out] "=v" (-> I),
                    : [v] "v" (thresholds),
                      [idx] "v" (v),
                );
                // The sign bit records any special byte in either chain.
                low[k % 2] |= @as(I, @bitCast(v)) -| min_byte;
                if (write) store[k * lanes ..][0..lanes].* = v;
            }
            if (@as(M, @bitCast((low[0] | low[1]) < @as(I, @splat(0)))) != 0) break;
        }
        while (input.len - i >= lanes) {
            const v: V = input[i..][0..lanes].*;
            const min_byte = asm ("vpermb %[v], %[idx], %[out]"
                : [out] "=v" (-> I),
                : [v] "v" (thresholds),
                  [idx] "v" (v),
            );
            const stop: M = @bitCast(@as(I, @bitCast(v)) < min_byte);
            if (write) out[i..][0..lanes].* = v;
            if (stop != 0) {
                const n: usize = @ctz(stop);
                if (input[i + n] == '"') return i + n;
                break;
            }
            i += lanes;
        }
        // A final ASCII tail can overlap the preceding validated bytes.
        // Only repeat the store inside this token, never before its start.
        if (i != 0 and input.len - i < lanes and input.len >= lanes) {
            const offset = input.len - lanes;
            const v: V = input[offset..][0..lanes].*;
            const min_byte = asm ("vpermb %[v], %[idx], %[out]"
                : [out] "=v" (-> I),
                : [v] "v" (thresholds),
                  [idx] "v" (v),
            );
            const stop: M = @bitCast(@as(I, @bitCast(v)) < min_byte);
            if (write) out[offset..][0..lanes].* = v;
            if (stop != 0) {
                const n: usize = @ctz(stop);
                if (input[offset + n] == '"') return offset + n;
            }
        }
        return i;
    }
    var i: usize = 0;
    while (input.len - i >= 4 * lanes) : (i += 4 * lanes) {
        var special: M = 0;
        var low: I = @splat(127);
        inline for (0..4) |k| {
            const v: V = input[i + k * lanes ..][0..lanes].*;
            special |= @as(M, @bitCast(v == @as(V, @splat('"')))) |
                @as(M, @bitCast(v == @as(V, @splat('\\'))));
            low = @min(low, @as(I, @bitCast(v)));
            if (write) out[i + k * lanes ..][0..lanes].* = v;
        }
        if ((special | @as(M, @bitCast(low < @as(I, @splat(32))))) != 0) break;
    }
    return i;
}

pub fn scan(input: []const u8) Scanner.Error!String {
    if (short(input)) |n| return .{ .bytes = input[0..n], .len = n };
    return process(false, input, &.{});
}

const short_width = if (width >= 32) 32 else 16;
// Stream IDs often fit in a single cache line. On baseline x86 LLVM can
// handle this as four SSE loads without a runtime call per ID.
const line_width = if (width >= 16 and builtin.cpu.arch == .x86_64 and builtin.zig_backend == .stage2_llvm) 64 else short_width;

/// Match a complete short ASCII string without consuming the next token.
pub inline fn short(input: []const u8) ?usize {
    return shortOf(short_width, input);
}

pub inline fn line(input: []const u8) ?usize {
    return shortOf(line_width, input);
}

inline fn shortOf(comptime size: usize, input: []const u8) ?usize {
    if (input.len < size) return null;
    const V = @Vector(size, u8);
    const I = @Vector(size, i8);
    const Mask = @Int(.unsigned, size);
    const v: V = input[0..size].*;
    const stop = @as(Mask, @bitCast(v == @as(V, @splat('"')))) |
        @as(Mask, @bitCast(v == @as(V, @splat('\\')))) |
        @as(Mask, @bitCast(@as(I, @bitCast(v)) < @as(I, @splat(32))));
    if (stop == 0) return null;
    const n = if (builtin.cpu.arch.endian() == .little) @ctz(stop) else @clz(stop);
    return if (input[n] == '"') n else null;
}

/// 'out' is the unused suffix of the result's string storage. In this mode
/// there is room for every remaining source byte, even before unescaping.
pub inline fn scanInto(input: []const u8, out: []u8) Scanner.Error!String {
    std.debug.assert(out.len >= input.len);
    if (line(input)) |n| {
        out[0..line_width].* = input[0..line_width].*;
        return .{ .bytes = input[0..n], .len = n };
    }
    return process(true, input, out);
}

const Progress = struct { read: usize, written: usize, high: bool };

/// Compress away just the escape introducers. A quote or backslash in
/// the second position of a pair is literal. Carry a final unmatched slash
/// as bit zero of the next block so all loads advance by 64. Return that
/// slash to the scalar tail if no full block follows it.
fn wide(comptime write: bool, comptime validated: bool, input: []const u8, out: []u8) Scanner.Error!Progress {
    const V = @Vector(64, u8);
    const B = @Vector(64, bool);
    var i: usize = 0;
    var j: usize = 0;
    var high: u64 = 0;
    var pending: u64 = 0;
    while (input.len - i >= 64 and (!write or out.len - j >= 64)) {
        const v: V = input[i..][0..64].*;
        const slashes: u64 = @bitCast(v == @as(V, @splat('\\')));
        const starts = escapeStarts(slashes & ~pending);
        const escaped = (starts << 1) | pending;
        // vpermi2b uses seven index bits. Check the raw high bit as well
        // so a non-ASCII byte can never alias a valid ASCII escape.
        const mapping = comptime blk: {
            var table: [128]u8 = @splat(255);
            for ("\"\\/bfnrt") |c| table[c] = escapedByte(c);
            break :blk table;
        };
        const replacement = asm ("vpermi2b %[upper], %[lower], %[dst]"
            : [dst] "=v" (-> V),
            : [lower] "v" (@as(V, mapping[0..64].*)),
              [upper] "v" (@as(V, mapping[64..128].*)),
              [index] "0" (v),
        );
        const non_ascii: u64 = @bitCast(v >= @as(V, @splat(128)));
        const uncommon: u64 = @bitCast(replacement >= @as(V, @splat(128)));
        const unusual = escaped & (non_ascii | uncommon);
        const stop = if (validated) unusual else blk: {
            const quotes: u64 = @bitCast(v == @as(V, @splat('"')));
            const controls: u64 = @bitCast(v < @as(V, @splat(32)));
            high |= non_ascii;
            break :blk (quotes & ~escaped) | controls | unusual;
        };
        if (write) {
            const decoded = @select(u8, @as(B, @bitCast(escaped)), replacement, v);
            // k0 cannot mask a compress instruction. Use a fixed mask
            // operand so LLVM cannot allocate k0 for this instruction.
            out[j..][0..64].* = asm ("vpcompressb %[v], %[dst] {%[keep]} {z}"
                : [dst] "=v" (-> V),
                : [v] "v" (decoded),
                  [keep] "{k1}" (~starts),
            );
        }
        if (stop == 0) {
            @branchHint(.likely);
            pending = starts >> 63;
            i += 64;
            j += 64 - @as(usize, @popCount(starts));
            continue;
        }
        pending = 0;
        const n: usize = @ctz(stop);
        const first = stop & (0 -% stop);
        i += n;
        j += n - @popCount(starts & (first -% 1));
        if (first & unusual == 0) break;
        i -= 1;
        const e = try readEscape(input[i..]);
        if (write) e.write(out[j..]);
        i += e.consumed;
        j += e.len;
    }
    return .{ .read = i - pending, .written = j, .high = high != 0 };
}

noinline fn process(comptime write: bool, input: []const u8, out: []u8) Scanner.Error!String {
    if (input.len >= 128) {
        if (cpu.get()) |kernels| {
            var progress: cpu.Progress = undefined;
            switch (kernels.scan(input.ptr, input.len, if (write) out.ptr else null, &progress)) {
                .ok => return .{ .bytes = input[0..progress.read], .len = progress.written },
                .truncated => return error.UnexpectedEndOfInput,
                .invalid => return error.SyntaxError,
            }
        }
    }
    const start = plain(width, write, input, out);
    if (start < input.len and input[start] == '"') return .{ .bytes = input[0..start], .len = start };
    var i = start;
    var j = start;
    var high: u32 = 0;
    if (packed_bytes and input.len - start >= 64) {
        const consumed = try wide(write, false, input[start..], if (write) out[start..] else &.{});
        i += consumed.read;
        j += consumed.written;
        high = @intFromBool(consumed.high);
    }
    while (input.len - i >= (if (write) 64 else 32)) {
        const v: Vec = input[i..][0..32].*;
        const quotes = mask(v == @as(Vec, @splat('"')));
        const slashes = mask(v == @as(Vec, @splat('\\')));
        const controls = mask(v < @as(Vec, @splat(32)));
        high |= mask(v >= @as(Vec, @splat(128)));
        if (slashes == 0) {
            if (write) out[j..][0..32].* = v;
            const n: usize = @ctz(quotes | controls);
            i += n;
            j += n;
            if (n < 32) break;
            continue;
        }
        const starts = escapeStarts(slashes);
        const ends = (quotes & ~(starts << 1)) | controls;
        const simple = quotes | slashes | mask(v == @as(Vec, @splat('n'))) |
            mask(v == @as(Vec, @splat('r'))) | mask(v == @as(Vec, @splat('t')));
        const unusual = starts & ~(@as(u32, simple) >> 1);
        const n: usize = @ctz(ends | unusual);
        const pairs = starts & before(n);
        if (write) copyBlock(out[j..], input[i..], pairs);
        i += n;
        j += n - @popCount(pairs);
        if (n == 32) continue;
        if (input[i] != '\\') break;
        const e = try readEscape(input[i..]);
        if (write) e.write(out[j..]);
        i += e.consumed;
        j += e.len;
    }
    while (i < input.len) {
        switch (input[i]) {
            '"' => {
                if (high != 0 and !validUtf8(input[start..i])) return error.SyntaxError;
                return .{ .bytes = input[0..i], .len = j };
            },
            '\\' => {
                const e = try readEscape(input[i..]);
                if (write) e.write(out[j..]);
                i += e.consumed;
                j += e.len;
            },
            0...31 => return error.SyntaxError,
            else => |c| {
                high |= c >> 7;
                if (write) out[j] = c;
                i += 1;
                j += 1;
            },
        }
    }
    return error.UnexpectedEndOfInput;
}

const Vec = @Vector(32, u8);
inline fn mask(v: anytype) @Int(.unsigned, @typeInfo(@TypeOf(v)).vector.len) {
    const m: @Int(.unsigned, @typeInfo(@TypeOf(v)).vector.len) = @bitCast(v);
    return if (builtin.cpu.arch.endian() == .little) m else @bitReverse(m);
}

/// Find the first, third and subsequent odd backslashes in each run.
inline fn escapeStarts(slashes: anytype) @TypeOf(slashes) {
    // Adding the first bit of a run clears all its set bits. Clear runs
    // starting at even offsets to pick odd escapes, and vice versa.
    const even: @TypeOf(slashes) = std.math.maxInt(@TypeOf(slashes)) / 3;
    const starts = slashes & ~(slashes << 1);
    if ((slashes & (slashes << 1) & (slashes << 2)) == 0) {
        @branchHint(.likely);
        return starts;
    }
    const odd_runs = slashes +% (starts & even);
    const even_runs = slashes +% (starts & ~even);
    return slashes & ((odd_runs & ~even) | (even_runs & even));
}

/// Each leading byte requires 1–3 continuation bytes at fixed distances.
/// Reserve one input byte for the range check after E0, ED, F0 and F4.
pub fn validUtf8(bytes: []const u8) bool {
    const lanes = if (width >= 64) 64 else 32;
    const V = @Vector(lanes, u8);
    const M = @Int(.unsigned, lanes);
    const Wide = @Int(.unsigned, 2 * lanes);
    var i: usize = 0;
    var carry: Wide = 0;
    while (bytes.len - i > lanes) : (i += lanes) {
        const v: V = bytes[i..][0..lanes].*;
        const high = mask(v >= @as(V, @splat(0x80)));
        if (high == 0 and carry == 0) continue;
        const lead = mask(v >= @as(V, @splat(0xc0)));
        const three = mask(v >= @as(V, @splat(0xe0)));
        const four = mask(v >= @as(V, @splat(0xf0)));
        const need = carry | (@as(Wide, lead) << 1) | (@as(Wide, three) << 2) | (@as(Wide, four) << 3);
        if (high ^ lead != @as(M, @truncate(need))) return false;
        carry = need >> lanes;
        if (lead != mask(v >= @as(V, @splat(0xc2))) or mask(v >= @as(V, @splat(0xf5))) != 0) return false;
        var special = mask(v == @as(V, @splat(0xe0))) | mask(v == @as(V, @splat(0xed))) |
            mask(v == @as(V, @splat(0xf0))) | mask(v == @as(V, @splat(0xf4)));
        while (special != 0) : (special &= special - 1) {
            const pos = i + @ctz(special);
            const next = bytes[pos + 1];
            switch (bytes[pos]) {
                0xe0 => if (next < 0xa0) return false,
                0xed => if (next >= 0xa0) return false,
                0xf0 => if (next < 0x90) return false,
                0xf4 => if (next >= 0x90) return false,
                else => unreachable,
            }
        }
    }
    // Restart at the lead byte of an unfinished code point for the tail.
    if (carry != 0) {
        i -= 1;
        while (bytes[i] & 0xc0 == 0x80) i -= 1;
    }
    return std.unicode.utf8ValidateSlice(bytes[i..]);
}
