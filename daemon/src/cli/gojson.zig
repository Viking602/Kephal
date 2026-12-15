//! Go encoding/json output rules, so agent CLIs read the same bytes as from the Go binary:
//! HTML-safe string escapes, sorted object keys and json.Compact for raw values.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// Writes s like Go json.Marshal writes a string (escapeHTML on, invalid UTF-8 as U+FFFD).
pub fn writeString(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c < 0x80) {
            switch (c) {
                '"' => try w.writeAll("\\\""),
                '\\' => try w.writeAll("\\\\"),
                '\n' => try w.writeAll("\\n"),
                '\r' => try w.writeAll("\\r"),
                '\t' => try w.writeAll("\\t"),
                0x08 => try w.writeAll("\\b"),
                0x0c => try w.writeAll("\\f"),
                '<', '>', '&' => try w.print("\\u{x:0>4}", .{c}),
                else => if (c < 0x20) try w.print("\\u{x:0>4}", .{c}) else try w.writeByte(c),
            }
            i += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(c) catch 0;
        const cp: ?u21 = if (n == 0 or i + n > s.len) null else std.unicode.utf8Decode(s[i .. i + n]) catch null;
        if (cp) |r| {
            if (r == 0x2028 or r == 0x2029) try w.print("\\u{x}", .{r}) else try w.writeAll(s[i .. i + n]);
            i += n;
        } else {
            try w.writeAll("\\ufffd");
            i += 1;
        }
    }
    try w.writeByte('"');
}

/// Writes valid JSON text like Go json.Compact with escapeHTML on: no insignificant
/// whitespace, and <, >, &, U+2028 and U+2029 escaped inside strings.
pub fn writeCompact(w: *std.Io.Writer, raw: []const u8) !void {
    var in_string = false;
    var escaped = false;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        const c = raw[i];
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                in_string = false;
            } else if (c == '<' or c == '>' or c == '&') {
                try w.print("\\u{x:0>4}", .{c});
                continue;
            } else if (c == 0xE2 and i + 2 < raw.len and raw[i + 1] == 0x80 and (raw[i + 2] == 0xA8 or raw[i + 2] == 0xA9)) {
                try w.writeAll(if (raw[i + 2] == 0xA8) "\\u2028" else "\\u2029");
                i += 2;
                continue;
            }
            try w.writeByte(c);
            continue;
        }
        switch (c) {
            ' ', '\t', '\n', '\r' => {},
            '"' => {
                in_string = true;
                try w.writeByte(c);
            },
            else => try w.writeByte(c),
        }
    }
}

/// Writes v like Go json.Marshal writes the same data decoded into interface{} values:
/// object keys sorted at every level. Numbers keep their source text when it is kept.
pub fn writeValue(a: Allocator, w: *std.Io.Writer, v: Value) !void {
    switch (v) {
        .null => try w.writeAll("null"),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .integer => |n| try w.print("{d}", .{n}),
        .float => |f| try w.print("{d}", .{f}),
        .number_string => |s| try w.writeAll(s),
        .string => |s| try writeString(w, s),
        .array => |arr| {
            try w.writeByte('[');
            for (arr.items, 0..) |item, i| {
                if (i > 0) try w.writeByte(',');
                try writeValue(a, w, item);
            }
            try w.writeByte(']');
        },
        .object => |obj| {
            const keys = try sortedKeys(a, obj);
            defer a.free(keys);
            try w.writeByte('{');
            for (keys, 0..) |k, i| {
                if (i > 0) try w.writeByte(',');
                try writeString(w, k);
                try w.writeByte(':');
                try writeValue(a, w, obj.get(k).?);
            }
            try w.writeByte('}');
        },
    }
}

/// The keys of obj in Go map order for json.Marshal (byte order).
pub fn sortedKeys(a: Allocator, obj: std.json.ObjectMap) ![][]const u8 {
    const keys = try a.dupe([]const u8, obj.keys());
    std.mem.sort([]const u8, keys, {}, lessThan);
    return keys;
}

fn lessThan(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

test "gojson writes Go json.Marshal strings" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeString(&out.writer, "a<b>&\"\\\n\x01\u{2028}é\xff");
    try std.testing.expectEqualStrings("\"a\\u003cb\\u003e\\u0026\\\"\\\\\\n\\u0001\\u2028é\\ufffd\"", out.written());
}

test "gojson compacts raw JSON like Go json.Compact" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeCompact(&out.writer, " { \"k\" : [ 1, \"a <b> \\\" x\" ] , \"z\":1.50 } ");
    try std.testing.expectEqualStrings("{\"k\":[1,\"a \\u003cb\\u003e \\\" x\"],\"z\":1.50}", out.written());
}

test "gojson sorts object keys at every level" {
    const a = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(Value, a, "{\"b\":{\"y\":1,\"x\":[true,null]},\"a\":\"s\"}", .{});
    defer parsed.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try writeValue(a, &out.writer, parsed.value);
    try std.testing.expectEqualStrings("{\"a\":\"s\",\"b\":{\"x\":[true,null],\"y\":1}}", out.written());
}
