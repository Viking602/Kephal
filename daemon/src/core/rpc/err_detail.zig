//! Short human-readable detail of a failed RPC (Go showed the error text to the user).
//! A handler that fails with a named error can call `set` first, for example with the
//! first stderr line of gh. The connection loop clears the detail before it dispatches a
//! request and sends `take()` next to the error name in the error reply
//! (`RpcError.detail` in JSON, the optional tail of `V2Error` in binary).
//! Handlers run on the thread that dispatches the request, so the detail is per thread.
const std = @import("std");

/// Longest detail in bytes. A notice shows one short line.
pub const max_len = 240;

threadlocal var buf: [max_len]u8 = undefined;
threadlocal var len: usize = 0;

/// Remove the detail of the previous request on this thread.
pub fn clear() void {
    len = 0;
}

/// Keep the first non-empty line of `text`, trimmed and cut at a UTF-8 boundary.
pub fn set(text: []const u8) void {
    const line = firstLine(text);
    var n = @min(line.len, max_len);
    while (n > 0 and !std.unicode.utf8ValidateSlice(line[0..n])) n -= 1;
    @memcpy(buf[0..n], line[0..n]);
    len = n;
}

/// Formats the detail. Errors of the formatting are dropped: a detail is optional.
pub fn setFmt(comptime fmt: []const u8, args: anytype) void {
    var tmp: [max_len * 2]u8 = undefined;
    const text = std.fmt.bufPrint(&tmp, fmt, args) catch tmp[0..];
    set(text);
}

/// The detail of the failed request on this thread, or "". It stays valid until the
/// next `set` or `clear` on this thread.
pub fn take() []const u8 {
    return buf[0..len];
}

/// The first line of `text` that is not blank, without surrounding white space.
pub fn firstLine(text: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len > 0) return line;
    }
    return "";
}

test "detail keeps the first non-empty line, trims it and cuts at a UTF-8 boundary" {
    clear();
    try std.testing.expectEqualStrings("", take());
    set("\n  \r\nHTTP 404: Not Found (https://api.github.com/repos/o/r)\nsecond line\n");
    try std.testing.expectEqualStrings("HTTP 404: Not Found (https://api.github.com/repos/o/r)", take());
    var long: [max_len + 10]u8 = undefined;
    @memset(&long, 'a');
    // A 3-byte character crosses the limit: the cut drops it whole.
    @memcpy(long[max_len - 1 ..][0..3], "\u{4e2d}");
    set(&long);
    try std.testing.expectEqual(@as(usize, max_len - 1), take().len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(take()));
    setFmt("gh {s} failed", .{"pr"});
    try std.testing.expectEqualStrings("gh pr failed", take());
    clear();
    try std.testing.expectEqualStrings("", take());
}
