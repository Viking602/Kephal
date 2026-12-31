//! UTF-8 boundaries shared by plain text, styled runs and platform strings.
const std = @import("std");
const unicode = @import("unicode");

// Only decode potential separators. Kit supplies the whitespace data and
// mandatory-break rules. Continuation bytes can never start a separator.
const break_leads = blk: {
    var leads: [256]bool = @splat(false);
    for (@import("unicode_tables").white_space) |cp| {
        if (!unicode.line.breaks(cp)) continue;
        var buf: [4]u8 = undefined;
        _ = std.unicode.utf8Encode(cp, &buf) catch unreachable;
        leads[buf[0]] = true;
    }
    break :blk leads;
};

pub const LineBreak = struct { start: usize, end: usize };

/// Find the next mandatory break. Both offsets refer to the original bytes.
/// CRLF separates paragraphs once, including when it crosses a style boundary.
pub fn nextLineBreak(bytes: []const u8, from: usize) ?LineBreak {
    var pos = from;
    while (pos < bytes.len) {
        if (!break_leads[bytes[pos]]) {
            pos += 1;
            continue;
        }
        const step = unicode.nextScalar(bytes[pos..]);
        const start = pos;
        pos += step.len;
        if (!unicode.line.breaks(step.cp)) continue;
        if (step.cp == '\r' and pos < bytes.len and bytes[pos] == '\n') pos += 1;
        return .{ .start = start, .end = pos };
    }
    return null;
}

/// Return the original encoding. A valid U+FFFD occupies three bytes, while
/// the Kit decoder reports one byte for malformed input.
pub fn firstScalar(bytes: []const u8) ?[]const u8 {
    const step = unicode.nextScalar(bytes);
    if (step.len == 0 or (step.len == 1 and step.cp == 0xfffd)) return null;
    return bytes[0..step.len];
}

/// Preserve valid spans and emit one replacement character per malformed byte.
pub fn appendSanitized(a: std.mem.Allocator, out: *std.ArrayList(u8), bytes: []const u8) !void {
    try out.ensureUnusedCapacity(a, bytes.len);
    var start: usize = 0;
    var pos: usize = 0;
    while (pos < bytes.len) {
        if (bytes[pos] < 0x80) {
            pos += 1;
            continue;
        }
        const step = unicode.nextScalar(bytes[pos..]);
        if (step.len == 1) {
            try out.appendSlice(a, bytes[start..pos]);
            try out.appendSlice(a, "\u{fffd}");
            start = pos + 1;
        }
        pos += step.len;
    }
    try out.appendSlice(a, bytes[start..]);
}

test "hard breaks keep byte offsets including CRLF, malformed bytes and consecutive separators" {
    const t = std.testing;
    const text = "中\r\n\n\u{85}x\u{2028}\u{2029}\xff\r\x0b\x0c🌿";
    const separators = [_][]const u8{ "\r\n", "\n", "\u{85}", "\u{2028}", "\u{2029}", "\r", "\x0b", "\x0c" };
    var pos: usize = 0;
    for (separators) |expected| {
        const br = nextLineBreak(text, pos) orelse return error.MissingBreak;
        try t.expectEqualStrings(expected, text[br.start..br.end]);
        pos = br.end;
    }
    try t.expect(nextLineBreak(text, pos) == null);
    try t.expect(nextLineBreak(text, text.len) == null);
}

test "sanitizing appends intact spans including NUL and encoded replacement characters" {
    const t = std.testing;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(t.allocator);
    try out.appendSlice(t.allocator, ">");
    try appendSanitized(t.allocator, &out, "文\x00\u{fffd}\xc0\xaf🌿\xe2\x82");
    try t.expectEqualStrings(">文\x00\u{fffd}\u{fffd}\u{fffd}🌿\u{fffd}\u{fffd}", out.items);
}

test "the byte filter covers every mandatory separator in the Kit Unicode version" {
    for (0..0x110000) |value| {
        const cp: u21 = @intCast(value);
        if (!unicode.line.breaks(cp)) continue;
        var buf: [4]u8 = undefined;
        const len = try std.unicode.utf8Encode(cp, &buf);
        const br = nextLineBreak(buf[0..len], 0) orelse return error.MissingBreak;
        try std.testing.expectEqual(LineBreak{ .start = 0, .end = len }, br);
    }
}

test "first scalar distinguishes missing, truncated and replacement characters" {
    const t = std.testing;
    try t.expect(firstScalar("") == null);
    try t.expect(firstScalar("\xe4\xb8") == null);
    try t.expect(firstScalar("\xf0\x28\x8c\xbc") == null);
    try t.expectEqualStrings("\u{fffd}", firstScalar("\u{fffd}x").?);
    try t.expectEqualStrings("🌿", firstScalar("🌿叶").?);
}
