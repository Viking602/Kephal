//! Validate one raw value without materializing keys or child nodes.
//! A sentinel bit and one bit per parent keep short nesting on the stack.
const std = @import("std");
const strings = @import("strings.zig");
const builtin = @import("builtin");
const Error = std.json.Scanner.Error;

inline fn space(s: []const u8, start: usize) usize {
    var i = start;
    while (i < s.len and s[i] <= 32) switch (s[i]) {
        ' ', '\r', '\n', '\t' => i += 1,
        else => break,
    };
    return i;
}

inline fn string(s: []const u8) Error!usize {
    const n = strings.short(s) orelse (try strings.scan(s)).bytes.len;
    return n + 1;
}

/// Small metadata objects can be checked in one load before dispatching
/// to the general skip. Accept exactly {"k":"v"} or {"k":{"k":"v"}}.
/// The first escape, control or non-ASCII byte forces the full reader if
/// it precedes the closing quote. Quote positions alone are insufficient.
pub inline fn smallObject(input: []const u8) ?usize {
    if (builtin.cpu.arch.endian() != .little or input.len < 34 or input[0] != '{' or input[1] != '"') return null;
    const V = @Vector(32, u8);
    const I = @Vector(32, i8);
    const v: V = input[2..34].*;
    const q: u32 = @bitCast(v == @as(V, @splat('"')));
    const colon: u32 = @bitCast(v == @as(V, @splat(':')));
    const close: u32 = @bitCast(v == @as(V, @splat('}')));
    const special = @as(u32, @bitCast(v == @as(V, @splat('\\')))) |
        @as(u32, @bitCast(@as(I, @bitCast(v)) < @as(I, @splat(32))));
    const first = q & (0 -% q);
    const rest = q & (q -% 1);
    const third = rest & (rest -% 1);
    const next = third & (0 -% third);
    const stop = @ctz(special);
    if ((first << 1) & colon == 0 or @ctz(third) >= stop) return null;
    if ((first << 2) & q != 0 and (next << 1) & close != 0) return @as(usize, @ctz(third)) + 4;

    // The third quote can instead terminate a nested key. Require both
    // colons, the inner object opener, and two adjacent closing braces.
    const open: u32 = @bitCast(v == @as(V, @splat('{')));
    const more = third & (third -% 1);
    const fifth = more & (more -% 1);
    const last = fifth & (0 -% fifth);
    if ((first << 2) & open != 0 and (first << 3) & q != 0 and (next << 1) & colon != 0 and
        (next << 2) & q != 0 and (last << 1) & close & (close >> 1) != 0 and @ctz(fifth) < stop)
        return @as(usize, @ctz(fifth)) + 5;
    return null;
}

const Head = struct { bytes: usize, done: bool };

/// A short ASCII key and up to two adjacent key/string pairs can share a
/// single load. The mask starts just after the opening quote of the key.
inline fn member(input: []const u8) Error!Head {
    if (input.len == 0) return error.UnexpectedEndOfInput;
    if (input[0] != '"') return error.SyntaxError;
    if (builtin.cpu.arch.endian() == .little and (std.simd.suggestVectorLength(u8) orelse 1) >= 32 and input.len >= 65) {
        const V = @Vector(64, u8);
        const I = @Vector(64, i8);
        const v: V = input[1..65].*;
        const q: u64 = @bitCast(v == @as(V, @splat('"')));
        const special: u64 = @as(u64, @bitCast(v == @as(V, @splat('\\')))) | @as(u64, @bitCast(@as(I, @bitCast(v)) < @as(I, @splat(32))));
        const rest = q & (q -% 1);
        const tails = rest & (rest -% 1);
        const end: usize = @ctz(tails);
        const sep: usize = @ctz(q);
        const stop = @ctz(special);
        const colon: u64 = @bitCast(v == @as(V, @splat(':')));
        const first = q & (0 -% q);
        if (sep < stop and colon & (first << 1) != 0) {
            const pair = end < stop and q & (first << 2) != 0;
            if (pair) {
                // The third quote closes the first value. The next two
                // quotes enclose the second key and the seventh ends its
                // value. Require the intervening comma, colon and openers.
                const close = tails & (0 -% tails);
                const commas: u64 = @bitCast(v == @as(V, @splat(',')));
                const keys = tails & (tails -% 1);
                const ends = keys & (keys -% 1);
                const next = ends & (0 -% ends);
                const opens = ends & (ends -% 1);
                const last: usize = @ctz(opens & (opens -% 1));
                if (last < stop and (commas & (close << 1)) != 0 and (q & (close << 2)) != 0 and
                    (colon & (next << 1)) != 0 and (q & (next << 2)) != 0)
                    return .{ .bytes = last + 2, .done = true };
            }
            return .{ .bytes = if (pair) end + 2 else sep + 3, .done = pair };
        }
    }
    const colon = space(input, 1 + try string(input[1..]));
    if (colon >= input.len) return error.UnexpectedEndOfInput;
    if (input[colon] != ':') return error.SyntaxError;
    return .{ .bytes = colon + 1, .done = false };
}

inline fn literal(input: []const u8, comptime value: []const u8) Error!usize {
    if (input.len < value.len) return error.UnexpectedEndOfInput;
    if (!std.mem.eql(u8, input[0..value.len], value)) return error.SyntaxError;
    return value.len;
}

/// Exact value length, without trailing whitespace. A null result requests
/// the scanner's growable stack.
pub fn length(input: []const u8) Error!?usize {
    if (input.len >= 65) {
        if (@import("cpu.zig").get()) |kernels| {
            var n: usize = undefined;
            switch (kernels.skip(input.ptr, input.len, &n)) {
                .ok => return if (n == 0) null else n,
                .truncated => return error.UnexpectedEndOfInput,
                .invalid => return error.SyntaxError,
            }
        }
    }
    var i: usize = 0;
    var stack: u64 = 1;
    var is_key = false;
    while (true) {
        item: {
            if (is_key) {
                const kv = try member(input[i..]);
                i += kv.bytes;
                if (kv.done) break :item;
                if (i < input.len and input[i] <= 32) i = space(input, i);
            }
            if (i >= input.len) return error.UnexpectedEndOfInput;
            switch (input[i]) {
                '[', '{' => |c| {
                    i += 1;
                    if (i < input.len and input[i] <= 32) i = space(input, i);
                    const object = c == '{';
                    if (i >= input.len) return error.UnexpectedEndOfInput;
                    if (input[i] == (if (object) @as(u8, '}') else ']')) i += 1 else {
                        if (stack >> 63 != 0) return null;
                        stack = (stack << 1) | @intFromBool(object);
                        is_key = object;
                        continue;
                    }
                },
                '"' => i += 1 + try string(input[i + 1 ..]),
                'n' => i += try literal(input[i..], "null"),
                'f' => i += try literal(input[i..], "false"),
                't' => i += try literal(input[i..], "true"),
                '-', '0'...'9' => {
                    if (input[i] == '-') {
                        i += 1;
                        if (i >= input.len or input[i] -% '0' > 9) return error.SyntaxError;
                    }
                    if (input[i] == '0') i += 1 else {
                        i += 1;
                        while (i < input.len and input[i] -% '0' <= 9) i += 1;
                    }
                    if (i < input.len and input[i] == '.') {
                        i += 1;
                        const start = i;
                        while (i < input.len and input[i] -% '0' <= 9) i += 1;
                        if (i == start) return error.SyntaxError;
                    }
                    if (i < input.len and (input[i] | 32) == 'e') {
                        i += 1;
                        if (i < input.len and (input[i] == '+' or input[i] == '-')) i += 1;
                        const start = i;
                        while (i < input.len and input[i] -% '0' <= 9) i += 1;
                        if (i == start) return error.SyntaxError;
                    }
                },
                else => return error.SyntaxError,
            }
        }
        while (stack != 1) {
            if (i < input.len and input[i] == ',') {
                i += 1;
                is_key = stack & 1 != 0;
                if (i < input.len and input[i] <= 32) i = space(input, i);
                break;
            }
            if (i < input.len and input[i] <= 32) i = space(input, i);
            if (i >= input.len) return error.UnexpectedEndOfInput;
            const c = input[i];
            i += 1;
            is_key = stack & 1 != 0;
            if (c == ',') {
                if (i < input.len and input[i] <= 32) i = space(input, i);
                break;
            }
            if (c != (if (is_key) @as(u8, '}') else ']')) return error.SyntaxError;
            stack >>= 1;
        } else return i;
    }
}
