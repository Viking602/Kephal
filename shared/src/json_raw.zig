//! Zero-double-serde Raw JSON builder for direct SQLite blob pass-through.
//! Assembles valid UTF-8 JSON payloads by memcpy'ing pre-validated JSON rows straight
//! from sqlite3_column_blob without deserializing into intermediate structs.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const high_water_shrink: usize = 512 << 10;

pub const RawBuilder = struct {
    buf: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *RawBuilder, a: Allocator) void {
        self.buf.deinit(a);
    }

    pub fn reset(self: *RawBuilder, a: Allocator) void {
        if (self.buf.capacity > high_water_shrink) {
            self.buf.deinit(a);
            self.buf = .empty;
        } else {
            self.buf.clearRetainingCapacity();
        }
    }

    pub fn bytes(self: *const RawBuilder) []const u8 {
        return self.buf.items;
    }

    pub fn appendRaw(self: *RawBuilder, a: Allocator, raw: []const u8) !void {
        try self.buf.appendSlice(a, raw);
    }

    pub fn appendByte(self: *RawBuilder, a: Allocator, c: u8) !void {
        try self.buf.append(a, c);
    }

    pub fn beginArray(self: *RawBuilder, a: Allocator) !void {
        try self.buf.append(a, '[');
    }

    pub fn appendArrayRawItem(self: *RawBuilder, a: Allocator, first: *bool, raw: []const u8) !void {
        if (!first.*) {
            try self.buf.append(a, ',');
        } else {
            first.* = false;
        }
        try self.buf.appendSlice(a, raw);
    }

    pub fn endArray(self: *RawBuilder, a: Allocator) !void {
        try self.buf.append(a, ']');
    }

    pub fn beginObject(self: *RawBuilder, a: Allocator) !void {
        try self.buf.append(a, '{');
    }

    pub fn endObject(self: *RawBuilder, a: Allocator) !void {
        try self.buf.append(a, '}');
    }

    pub fn fieldKey(self: *RawBuilder, a: Allocator, first: *bool, key: []const u8) !void {
        if (!first.*) {
            try self.buf.append(a, ',');
        } else {
            first.* = false;
        }
        try self.appendQuoted(a, key);
        try self.buf.append(a, ':');
    }

    pub fn fieldRaw(self: *RawBuilder, a: Allocator, first: *bool, key: []const u8, raw: []const u8) !void {
        try self.fieldKey(a, first, key);
        try self.buf.appendSlice(a, raw);
    }

    pub fn fieldString(self: *RawBuilder, a: Allocator, first: *bool, key: []const u8, val: []const u8) !void {
        try self.fieldKey(a, first, key);
        try self.appendQuoted(a, val);
    }

    pub fn fieldInt(self: *RawBuilder, a: Allocator, first: *bool, key: []const u8, val: anytype) !void {
        try self.fieldKey(a, first, key);
        var tmp: [32]u8 = undefined;
        const s = std.fmt.bufPrint(&tmp, "{d}", .{val}) catch unreachable;
        try self.buf.appendSlice(a, s);
    }

    pub fn fieldBool(self: *RawBuilder, a: Allocator, first: *bool, key: []const u8, val: bool) !void {
        try self.fieldKey(a, first, key);
        try self.buf.appendSlice(a, if (val) "true" else "false");
    }

    pub fn appendQuoted(self: *RawBuilder, a: Allocator, s: []const u8) !void {
        try self.buf.append(a, '"');
        var chunk_start: usize = 0;
        var i: usize = 0;
        while (i < s.len) {
            const c = s[i];
            if (c < 0x80) {
                const esc: ?[]const u8 = switch (c) {
                    '"' => "\\\"",
                    '\\' => "\\\\",
                    '\n' => "\\n",
                    '\r' => "\\r",
                    '\t' => "\\t",
                    0x08 => "\\b",
                    0x0c => "\\f",
                    else => null,
                };
                if (esc) |e| {
                    if (i > chunk_start) try self.buf.appendSlice(a, s[chunk_start..i]);
                    try self.buf.appendSlice(a, e);
                    chunk_start = i + 1;
                } else if (c < 0x20) {
                    if (i > chunk_start) try self.buf.appendSlice(a, s[chunk_start..i]);
                    var ubuf: [6]u8 = undefined;
                    const u = std.fmt.bufPrint(&ubuf, "\\u{x:0>4}", .{c}) catch unreachable;
                    try self.buf.appendSlice(a, u);
                    chunk_start = i + 1;
                }
                i += 1;
                continue;
            }
            const seq_len = std.unicode.utf8ByteSequenceLength(c) catch 0;
            if (seq_len >= 2 and i + seq_len <= s.len) {
                if (std.unicode.utf8Decode(s[i .. i + seq_len])) |_| {
                    i += seq_len;
                    continue;
                } else |_| {}
            }
            // Replace malformed UTF-8 bytes (e.g. Windows OEM/GBK tool output) with U+FFFD
            // so JSON decoders never fail with `SyntaxError`.
            if (i > chunk_start) try self.buf.appendSlice(a, s[chunk_start..i]);
            try self.buf.appendSlice(a, "\xef\xbf\xbd");
            i += 1;
            chunk_start = i;
        }
        if (chunk_start < s.len) try self.buf.appendSlice(a, s[chunk_start..]);
        try self.buf.append(a, '"');
    }
};

test "RawBuilder sanitizes non-UTF-8 bytes into valid parseable JSON" {
    const a = std.testing.allocator;
    var rb: RawBuilder = .{};
    defer rb.deinit(a);

    var first = true;
    try rb.beginObject(a);
    // Raw GBK bytes ("处于") mixed with valid UTF-8 ("中文") and truncated multi-byte sequence.
    try rb.fieldString(a, &first, "log", "Read-Host: \xb4\xa6\xd3\xda 中文 \xe4\xb8");
    try rb.endObject(a);

    const parsed = try std.json.parseFromSlice(std.json.Value, a, rb.bytes(), .{});
    defer parsed.deinit();
    const out = parsed.value.object.get("log").?.string;
    try std.testing.expect(std.unicode.utf8ValidateSlice(out));
    try std.testing.expect(std.mem.indexOf(u8, out, "Read-Host: ") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "中文") != null);
}

test "RawBuilder produces valid escaped JSON with raw passthrough" {
    const a = std.testing.allocator;
    var rb: RawBuilder = .{};
    defer rb.deinit(a);

    var first = true;
    try rb.beginObject(a);
    try rb.fieldInt(a, &first, "CutoffSeq", @as(i64, 42));
    try rb.fieldBool(a, &first, "HasOlder", true);
    try rb.fieldString(a, &first, "Note", "line1\n\"quoted\"\t\\");
    try rb.fieldKey(a, &first, "Projects");
    var af = true;
    try rb.beginArray(a);
    try rb.appendArrayRawItem(a, &af, "{\"ID\":\"p1\"}");
    try rb.appendArrayRawItem(a, &af, "{\"ID\":\"p2\"}");
    try rb.endArray(a);
    try rb.endObject(a);

    const parsed = try std.json.parseFromSlice(std.json.Value, a, rb.bytes(), .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 42), parsed.value.object.get("CutoffSeq").?.integer);
    try std.testing.expectEqual(@as(usize, 2), parsed.value.object.get("Projects").?.array.items.len);
    try std.testing.expectEqualStrings("line1\n\"quoted\"\t\\", parsed.value.object.get("Note").?.string);
}
