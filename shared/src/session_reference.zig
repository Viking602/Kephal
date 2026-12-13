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

pub const Iterator = struct {
    rest: []const u8,

    pub fn next(it: *Iterator) ?[]const u8 {
        while (std.mem.indexOf(u8, it.rest, "【")) |at| {
            const tail = it.rest[at..];
            it.rest = tail["【".len..];
            const label = if (std.mem.startsWith(u8, tail, zh_start))
                tail[zh_start.len..]
            else if (std.mem.startsWith(u8, tail, en_start))
                tail[en_start.len..]
            else
                continue;
            const close = std.mem.indexOf(u8, label[0..@min(1024, label.len)], end) orelse continue;
            const content = label[0..close];
            if (std.mem.indexOf(u8, content, "【") != null or std.mem.indexOfAny(u8, content, "\r\n") != null) continue;
            const split = std.mem.lastIndexOf(u8, content, separator) orelse continue;
            const id = content[split + separator.len ..];
            if (split == 0 or !validId(id)) continue;
            it.rest = label[close + end.len ..];
            return id;
        }
        return null;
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
}
