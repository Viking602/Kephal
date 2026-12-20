//! Borrowed JSON object fields. Callers opt into whitespace normalization.
const std = @import("std");

pub fn string(obj: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = obj.get(key) orelse return "";
    return if (v == .string) v.string else "";
}

pub fn trimmedString(obj: std.json.ObjectMap, key: []const u8) []const u8 {
    return std.mem.trim(u8, string(obj, key), " \t\r\n");
}

pub fn optionalBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return if (v == .bool) v.bool else null;
}

test "distinguish missing booleans and preserve raw strings" {
    const value = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"name\":\" hi \",\"ok\":false}", .{});
    defer value.deinit();
    const o = value.value.object;
    try std.testing.expectEqualStrings(" hi ", string(o, "name"));
    try std.testing.expectEqualStrings("hi", trimmedString(o, "name"));
    try std.testing.expectEqualStrings("", string(o, "ok"));
    try std.testing.expect(optionalBool(o, "missing") == null);
    try std.testing.expectEqual(false, optionalBool(o, "ok").?);
}
