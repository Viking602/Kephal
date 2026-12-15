//! Text captured from native processes, before it is included in JSON.
const std = @import("std");
const builtin = @import("builtin");
const A = std.mem.Allocator;

extern "kernel32" fn MultiByteToWideChar(cp: u32, flags: u32, src: [*]const u8, len: i32, dst: [*]u16, cap: i32) callconv(.winapi) i32;
const CP_OEMCP = 1;
const MB_ERR_INVALID_CHARS = 8;

pub fn prepareEnv(env: *std.process.Environ.Map) A.Error!void {
    // WSL otherwise mixes UTF-16LE launcher diagnostics into UTF-8 tool output.
    if (builtin.os.tag == .windows and env.get("WSL_UTF8") == null) try env.put("WSL_UTF8", "1");
}

pub fn dupeUtf8(a: A, bytes: []const u8) A.Error![]u8 {
    return try decodeIfNeeded(a, bytes) orelse a.dupe(u8, bytes);
}

/// A null result borrows the original bytes. Never reinterpret valid UTF-8,
/// even if an adjacent line was written by a legacy Windows executable.
pub fn decodeIfNeeded(a: A, bytes: []const u8) A.Error!?[]u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return null;
    if (builtin.os.tag != .windows) return try std.fmt.allocPrint(a, "{f}", .{std.unicode.fmtUtf8(bytes)});
    return try decodeWindows(a, bytes, CP_OEMCP);
}

fn decodeWindows(a: A, bytes: []const u8, cp: u32) A.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var wide: std.ArrayList(u16) = .empty;
    defer wide.deinit(a);
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        if (std.unicode.utf8ValidateSlice(line)) {
            try out.appendSlice(a, line);
        } else {
            const size = std.math.cast(i32, line.len) orelse return error.OutOfMemory;
            try wide.resize(a, line.len);
            const n = MultiByteToWideChar(cp, MB_ERR_INVALID_CHARS, line.ptr, size, wide.items.ptr, size);
            if (n > 0) {
                try out.print(a, "{f}", .{std.unicode.fmtUtf16Le(wide.items[0..@intCast(n)])});
            } else {
                try out.print(a, "{f}", .{std.unicode.fmtUtf8(line)});
            }
        }
        if (lines.peek() != null) try out.append(a, '\n');
    }
    return out.toOwnedSlice(a);
}

test "console output preserves UTF-8 and separately decodes redirected CP936 error lines" {
    const a = std.testing.allocator;
    try std.testing.expect(try decodeIfNeeded(a, "中文 🧪\r\n") == null);
    if (builtin.os.tag != .windows) return;
    const decoded = try decodeWindows(a, "输出 🧪\n\xcb\xf9\xd4\xda\xce\xbb\xd6\xc3 \xd0\xd0:16 \xd7\xd6\xb7\xfb: 219\r\n\n\xff\n", 936);
    defer a.free(decoded);
    try std.testing.expectEqualStrings("输出 🧪\n所在位置 行:16 字符: 219\r\n\n\u{fffd}\n", decoded);
}

test "WSL UTF-8 is a Windows child default, never an override" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try prepareEnv(&env);
    try std.testing.expectEqualStrings(if (builtin.os.tag == .windows) "1" else "", env.get("WSL_UTF8") orelse "");
    try env.put("WSL_UTF8", "0");
    try prepareEnv(&env);
    try std.testing.expectEqualStrings("0", env.get("WSL_UTF8").?);
}
