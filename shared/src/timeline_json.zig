//! Typed, complete-input JSON for timeline records and bounded IPC pages.
//! Keep Zig's parser for structure, numeric types, field rules and Unicode
//! escapes. Scan long strings in native vectors and unescape directly into
//! their final allocation. Skipping an output field allocates no string.
const std = @import("std");
const Allocator = std.mem.Allocator;
const json = std.json;
const Scanner = json.Scanner;
const String = struct {
    bytes: []const u8,
    escapes: usize,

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

    fn decode(s: String, a: Allocator) ![]u8 {
        if (s.escapes == 0) return a.dupe(u8, s.bytes);
        const out = try a.alloc(u8, s.bytes.len - s.escapes);
        var src: usize = 0;
        var dst: usize = 0;
        // Copy 32 bytes, patch every escape and shift its suffix left.
        // At most 64 output bytes are touched. With at least one escape
        // there are also at least 65 input bytes, even for a pair at 31.
        // The next block overwrites speculative bytes after the suffix.
        while (out.len - dst >= 64) {
            const block: Vec = s.bytes[src..][0..32].*;
            out[dst..][0..32].* = block;
            const slashes = mask(block == @as(Vec, @splat('\\')));
            if (slashes == 0) {
                src += 32;
                dst += 32;
                continue;
            }
            var remaining = escapeStarts(slashes);
            const n = 32 + @as(usize, remaining >> 31);
            var removed: usize = 0;
            while (remaining != 0) : (remaining &= remaining - 1) {
                const k = @ctz(remaining);
                const pos = dst + k - removed;
                out[pos] = escapedByte(s.bytes[src + k + 1]);
                out[pos + 1 ..][0..32].* = s.bytes[src + k + 2 ..][0..32].*;
                removed += 1;
            }
            src += n;
            dst += n - removed;
        }
        while (src < s.bytes.len) : (src += 1) {
            const ch = s.bytes[src];
            if (ch == '\\') {
                src += 1;
                out[dst] = escapedByte(s.bytes[src]);
            } else out[dst] = ch;
            dst += 1;
        }
        std.debug.assert(dst == out.len);
        return out;
    }
};

const Vec = @Vector(32, u8);
fn mask(v: @Vector(32, bool)) u32 {
    const m: u32 = @bitCast(v);
    return if (@import("builtin").cpu.arch.endian() == .little) m else @bitReverse(m);
}

/// Find the first, third and subsequent odd backslashes in each run.
inline fn escapeStarts(slashes: u32) u32 {
    // Adding the first bit of a run clears all its set bits. Clear runs
    // starting at even offsets to pick odd escapes, and vice versa.
    const even: u32 = 0x55555555;
    const starts = slashes & ~(slashes << 1);
    if ((slashes & (slashes << 1) & (slashes << 2)) == 0) {
        @branchHint(.likely);
        return starts;
    }
    const odd_runs = slashes +% (starts & even);
    const even_runs = slashes +% (starts & ~even);
    return slashes & ((odd_runs & ~even) | (even_runs & even));
}

/// The opening quote is already consumed. Leave the cursor untouched if
/// std.json must handle a UTF-16 escape (including surrogate validation).
fn scan(input: []const u8) Scanner.Error!?String {
    var i: usize = 0;
    var escapes: usize = 0;
    var high: u32 = 0;
    while (input.len - i >= 32) {
        const block: Vec = input[i..][0..32].*;
        const quotes = mask(block == @as(Vec, @splat('"')));
        const slashes = mask(block == @as(Vec, @splat('\\')));
        const controls = mask(block < @as(Vec, @splat(32)));
        high |= mask(block >= @as(Vec, @splat(128)));
        if (slashes == 0) {
            if (quotes | controls != 0) {
                i += @ctz(quotes | controls);
                break;
            }
            i += 32;
            continue;
        }
        const starts = escapeStarts(slashes);
        const ends = (quotes & ~(starts << 1)) | controls;
        const before = (ends & (0 -% ends)) -% 1;
        // Handle a trailing backslash with the next block.
        const pairs = starts & before & 0x7fffffff;
        const common = slashes | quotes | mask(block == @as(Vec, @splat('n'))) |
            mask(block == @as(Vec, @splat('r'))) | mask(block == @as(Vec, @splat('t')));
        var other = (pairs << 1) & ~common;
        while (other != 0) : (other &= other - 1) {
            switch (input[i + @ctz(other)]) {
                '/', 'b', 'f' => {},
                'u' => return null,
                else => return error.SyntaxError,
            }
        }
        escapes += @popCount(pairs);
        if (ends != 0) {
            i += @ctz(ends);
            break;
        }
        i += 32 - @as(usize, starts >> 31);
    }
    while (i < input.len) {
        switch (input[i]) {
            '"' => {
                const bytes = input[0..i];
                if (high != 0 and !validUtf8(bytes)) return error.SyntaxError;
                return .{ .bytes = bytes, .escapes = escapes };
            },
            '\\' => {
                i += 1;
                if (i == input.len) break;
                switch (input[i]) {
                    '\\', '"', '/', 'b', 'f', 'n', 'r', 't' => escapes += 1,
                    'u' => return null,
                    else => return error.SyntaxError,
                }
            },
            0...31 => return error.SyntaxError,
            else => |ch| high |= ch >> 7,
        }
        i += 1;
    }
    return error.UnexpectedEndOfInput;
}

/// Each leading byte requires 1–3 continuation bytes at fixed distances.
/// Reserve one input byte for the range check after E0, ED, F0 and F4.
fn validUtf8(bytes: []const u8) bool {
    var i: usize = 0;
    var carry: u64 = 0;
    while (bytes.len - i > 32) : (i += 32) {
        const v: Vec = bytes[i..][0..32].*;
        const high = mask(v >= @as(Vec, @splat(0x80)));
        if (high == 0 and carry == 0) continue;
        const lead = mask(v >= @as(Vec, @splat(0xc0)));
        const three = mask(v >= @as(Vec, @splat(0xe0)));
        const four = mask(v >= @as(Vec, @splat(0xf0)));
        const need = carry | (@as(u64, lead) << 1) | (@as(u64, three) << 2) | (@as(u64, four) << 3);
        if (high ^ lead != @as(u32, @truncate(need))) return false;
        carry = need >> 32;
        if (lead != mask(v >= @as(Vec, @splat(0xc2))) or mask(v >= @as(Vec, @splat(0xf5))) != 0) return false;
        var special = mask(v == @as(Vec, @splat(0xe0))) | mask(v == @as(Vec, @splat(0xed))) |
            mask(v == @as(Vec, @splat(0xf0))) | mask(v == @as(Vec, @splat(0xf4)));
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

pub const Source = struct {
    scanner: Scanner,
    pub const NextError = Scanner.NextError;
    pub const AllocError = Scanner.AllocError;
    pub const PeekError = Scanner.PeekError;
    pub const SkipError = Scanner.SkipError;

    pub fn init(a: Allocator, bytes: []const u8) Source {
        return .{ .scanner = Scanner.initCompleteInput(a, bytes) };
    }

    pub fn deinit(self: *Source) void {
        self.scanner.deinit();
    }

    pub fn next(self: *Source) NextError!json.Token {
        return self.scanner.next();
    }

    pub fn peekNextTokenType(self: *Source) PeekError!json.TokenType {
        return self.scanner.peekNextTokenType();
    }

    fn stringValue(self: *Source) Scanner.Error!?String {
        const s = &self.scanner;
        const ty = s.peekNextTokenType() catch |err| switch (err) {
            error.BufferUnderrun => unreachable,
            else => |e| return e,
        };
        // Only complete string values take this path. Never intercept a
        // partial token or key, whose closing quote requires a colon.
        if (ty != .string or s.state != .value) return null;
        const result = try scan(s.input[s.cursor + 1 ..]) orelse return null;
        s.cursor += result.bytes.len + 2;
        s.state = .post_value;
        return result;
    }

    pub fn nextAllocMax(self: *Source, a: Allocator, when: Scanner.AllocWhen, max_len: usize) AllocError!json.Token {
        if (try self.stringValue()) |s| {
            if (s.bytes.len - s.escapes > max_len) return error.ValueTooLong;
            if (when == .alloc_if_needed and s.escapes == 0) return .{ .string = s.bytes };
            return .{ .allocated_string = try s.decode(a) };
        }
        return self.scanner.nextAllocMax(a, when, max_len);
    }

    pub fn skipValue(self: *Source) SkipError!void {
        if (try self.stringValue() != null) return;
        return self.scanner.skipValue();
    }
};

fn resolve(opts: json.ParseOptions, len: usize) json.ParseOptions {
    var out = opts;
    if (out.max_value_len == null) out.max_value_len = len;
    if (out.allocate == null) out.allocate = .alloc_if_needed;
    return out;
}

pub fn parse(comptime T: type, a: Allocator, bytes: []const u8, opts: json.ParseOptions) !json.Parsed(T) {
    var src = Source.init(a, bytes);
    defer src.deinit();
    return json.parseFromTokenSource(T, a, &src, resolve(opts, bytes.len));
}

pub fn parseLeaky(comptime T: type, a: Allocator, bytes: []const u8, opts: json.ParseOptions) !T {
    var src = Source.init(a, bytes);
    defer src.deinit();
    return json.parseFromTokenSourceLeaky(T, a, &src, resolve(opts, bytes.len));
}

test "fast timeline strings agree with std.json across vector edges, UTF-8 and UTF-16" {
    const t = std.testing;
    const Row = struct { Text: []const u8, Seq: i64, Status: ?[]const u8 = null };
    const opts = json.ParseOptions{ .ignore_unknown_fields = true, .duplicate_field_behavior = .use_last, .allocate = .alloc_always };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (0..98) |n| {
        _ = arena.reset(.retain_capacity);
        var bytes: std.ArrayList(u8) = .empty;
        try bytes.appendSlice(a, "[{\"Text\":\"");
        try bytes.appendNTimes(a, 'a', n);
        try bytes.appendSlice(a,
            \\\"\\\r\t\/\f\b\n这是中文🚀","Seq":1,"Unknown":{"Text":"hidden"},"Status":null},{"Text":"old","Text":"\ud83d\ude03\u0061","Seq":-8}]
        );
        const got = try parseLeaky([]const Row, a, bytes.items, opts);
        const wanted = try json.parseFromSliceLeaky([]const Row, a, bytes.items, opts);
        try t.expectEqualDeep(wanted, got);
    }
}

test "fast timeline strings reject invalid ignored values and respect ownership and limits" {
    const t = std.testing;
    const Row = struct { Seq: i64 = 0 };
    for ([_][]const u8{
        "{\"x\":\"no\x1f\"}", "{\"x\":\"\xc0\xaf\"}", "{\"x\":\"\\q\"}", "{\"x\":\"\\ud800\"}",
        "{\"x\":\"truncated", "{\"x\":\"a\" 2}",      "{\"x\":\"\\",     "{\"Seq\":1,\"Seq\":2}",
    }) |bad| {
        if (parse(Row, t.allocator, bad, .{ .ignore_unknown_fields = true })) |v| {
            v.deinit();
            return error.AcceptedInvalidJSON;
        } else |_| {}
    }
    const input = "\"0123456789abcdef\"";
    const borrowed = try parse([]const u8, t.allocator, input, .{});
    defer borrowed.deinit();
    try t.expectEqual(@intFromPtr(input.ptr + 1), @intFromPtr(borrowed.value.ptr));
    try t.expectError(error.ValueTooLong, parse([]const u8, t.allocator, input, .{ .max_value_len = 8 }));
}

test "randomized long strings and malformed escapes match std.json" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pieces = [_][]const u8{
        "a",    "xyz",      "0123456789",
        "测试",
        "Ω",
        "🚀",
        "\x7f", "\xc2\x80", "\xed\x9f\xbf",
        "\\\"", "\\\\",     "\\/",
        "\\b",  "\\f",      "\\n",
        "\\r",  "\\t",      &@as([38]u8, @splat('\\')),
    };
    const malformed = [_][]const u8{ "\\x", "\\\x01", "\x1e", "\xc0\x80", "\x80", "\xed\xa0\x80", "\xf4\x90\x80\x80" };
    var state: u64 = 0x32c5_8e14_4f12_acfb;
    var input: [2048]u8 = undefined;
    for (0..1024) |n| {
        _ = arena.reset(.retain_capacity);
        input[0] = '"';
        const pivot = 1 + n % 96;
        @memset(input[1..pivot], 'A');
        var pos = pivot;
        if (n % 4 == 3) {
            const bad = malformed[n / 4 % malformed.len];
            @memcpy(input[pos..][0..bad.len], bad);
            pos += bad.len;
        }
        const end = pivot + 64 + n % 723;
        while (pos < end) {
            state = state *% 6364136223846793005 +% 1;
            const item = pieces[(state >> 32) % pieces.len];
            @memcpy(input[pos..][0..item.len], item);
            pos += item.len;
        }
        input[pos] = '"';
        const raw = input[0 .. pos + 1];
        const opts: json.ParseOptions = .{ .allocate = .alloc_always };
        const got = parseLeaky([]const u8, a, raw, opts);
        if (json.parseFromSliceLeaky([]const u8, a, raw, opts)) |expected| {
            try t.expectEqualStrings(expected, try got);
        } else |_| {
            if (got) |_| return error.AcceptedInvalidJSON else |_| {}
        }
    }
}

test "validate UTF-8 lead and continuation ranges across vector boundaries" {
    const t = std.testing;
    var bytes: [128]u8 = undefined;
    for (0..96) |offset| {
        for ([_][]const u8{
            "\xc0\x80",         "\xc1\xbf",         "\xc2\x80",         "\xdf\xbf",         "\xe0\x9f\xbf",     "\xe0\xa0\x80",
            "\xed\x9f\xbf",     "\xed\xa0\x80",     "\xee\x80\x80",     "\xef\xbf\xbf",     "\xf0\x8f\xbf\xbf", "\xf0\x90\x80\x80",
            "\xf1\x80\xbf\x80", "\xf4\x8f\xbf\xbf", "\xf4\x90\x80\x80", "\xf5\x80\x80\x80", "\xff",             "\x80",
            "\xe1\xc2\x80",     "\xf4\x8f",         "\xe1\x80",         "\xc2",
        }) |seq| {
            @memset(&bytes, 'a');
            @memcpy(bytes[offset..][0..seq.len], seq);
            try t.expectEqual(std.unicode.utf8ValidateSlice(&bytes), validUtf8(&bytes));
            const tail = bytes[0 .. offset + seq.len];
            try t.expectEqual(std.unicode.utf8ValidateSlice(tail), validUtf8(tail));
        }
    }
}
