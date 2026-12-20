const std = @import("std");

pub fn httpOrigin(raw: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const colon = std.mem.indexOfScalar(u8, trimmed, ':') orelse return "";
    const scheme = trimmed[0..colon];
    if (!std.ascii.eqlIgnoreCase(scheme, "http") and !std.ascii.eqlIgnoreCase(scheme, "https")) return "";
    const rest = trimmed[colon + 1 ..];
    if (!std.mem.startsWith(u8, rest, "//")) return "";
    const after_slashes = rest[2..];
    const auth_end = std.mem.indexOfAny(u8, after_slashes, "/?#") orelse after_slashes.len;
    const authority = after_slashes[0..auth_end];
    if (authority.len == 0 or std.mem.indexOfScalar(u8, authority, '@') != null) return "";
    return trimmed[0 .. colon + 3 + auth_end];
}

test "HTTP origins preserve explicit ports and reject credentials and other schemes" {
    try std.testing.expectEqualStrings("https://example.org:8443", httpOrigin(" https://example.org:8443/?x=1 "));
    for ([_][]const u8{ "http://", "https://a@b/", "file:///tmp/log" }) |url|
        try std.testing.expectEqualStrings("", httpOrigin(url));
}
