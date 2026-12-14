//! Visible, editable session references. Only a complete marker explicitly
//! placed in the user message requests history. Bare identifiers are inert.
const std = @import("std");

const zh_start = "【会话 · ";
const en_start = "【Session · ";
const separator = " · ";
const end = "】";

pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 128 or !std.ascii.isAlphanumeric(id[0])) return false;
    for (id) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
    return true;
}

pub fn format(a: std.mem.Allocator, id: []const u8, name: []const u8, zh: bool) ![]u8 {
    if (!validId(id)) return error.InvalidThreadId;
    const trimmed = std.mem.trim(u8, name, " \t\r\n");
    const title = if (trimmed.len != 0) trimmed else if (zh) "新会话" else "New thread";
    const result = try std.mem.concat(a, u8, &.{ if (zh) zh_start else en_start, title, separator, id, end });
    const offset = if (zh) zh_start.len else en_start.len;
    const label = result[offset..][0..title.len];
    // Prevent titles containing copied references from activating another one.
    _ = std.mem.replace(u8, label, "【", "［", label);
    _ = std.mem.replace(u8, label, "】", "］", label);
    for (label) |*c| if (std.ascii.isControl(c.*)) {
        c.* = ' ';
    };
    return result;
}

pub const Span = struct {
    start: usize,
    end: usize,
    title: []const u8,
    id: []const u8,
};

pub const SpanIterator = struct {
    source: []const u8,
    pos: usize = 0,

    pub fn next(it: *SpanIterator) ?Span {
        while (std.mem.indexOfPos(u8, it.source, it.pos, "【")) |at| {
            const tail = it.source[at..];
            it.pos = at + "【".len;
            const prefix_len: usize = if (std.mem.startsWith(u8, tail, zh_start))
                zh_start.len
            else if (std.mem.startsWith(u8, tail, en_start))
                en_start.len
            else
                continue;
            const label = tail[prefix_len..];
            const close = std.mem.indexOf(u8, label[0..@min(1024, label.len)], end) orelse continue;
            const content = label[0..close];
            if (std.mem.indexOf(u8, content, "【") != null or std.mem.indexOfAny(u8, content, "\r\n") != null) continue;
            const split = std.mem.lastIndexOf(u8, content, separator) orelse continue;
            const id = content[split + separator.len ..];
            if (split == 0 or !validId(id)) continue;
            const end_pos = at + prefix_len + close + end.len;
            it.pos = end_pos;
            return .{
                .start = at,
                .end = end_pos,
                .title = content[0..split],
                .id = id,
            };
        }
        return null;
    }
};

pub const Iterator = struct {
    rest: []const u8,

    pub fn next(it: *Iterator) ?[]const u8 {
        var spans: SpanIterator = .{ .source = it.rest };
        const span = spans.next() orelse {
            it.rest = it.rest[it.rest.len..];
            return null;
        };
        it.rest = it.rest[span.end..];
        return span.id;
    }
};

test "session references keep Unicode titles and only resolve explicit pasted markers" {
    const a = std.testing.allocator;
    const zh = try format(a, "abc-123", "编译 · 排查\n【会话 · old · secret】", true);
    defer a.free(zh);
    const en = try format(a, "other", "", false);
    defer a.free(en);
    try std.testing.expectEqualStrings("【会话 · 编译 · 排查 ［会话 · old · secret］ · abc-123】", zh);
    try std.testing.expectEqualStrings("【Session · New thread · other】", en);
    const text = try std.mem.concat(a, u8, &.{ "123abc 【会话 · foo · ../bad】", zh, " then ", en, " 【Session · incomplete" });
    defer a.free(text);
    var it: Iterator = .{ .rest = text };
    try std.testing.expectEqualStrings("abc-123", it.next().?);
    try std.testing.expectEqualStrings("other", it.next().?);
    try std.testing.expect(it.next() == null);

    var spans: SpanIterator = .{ .source = text };
    const first = spans.next().?;
    try std.testing.expectEqualStrings(zh, text[first.start..first.end]);
    try std.testing.expectEqualStrings("编译 · 排查 ［会话 · old · secret］", first.title);
    try std.testing.expectEqualStrings("abc-123", first.id);
    const second = spans.next().?;
    try std.testing.expectEqualStrings(en, text[second.start..second.end]);
    try std.testing.expectEqualStrings("New thread", second.title);
    try std.testing.expectEqualStrings("other", second.id);
    try std.testing.expect(spans.next() == null);
}
