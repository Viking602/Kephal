const std = @import("std");

/// Accept absolute, machine-local file URLs. A host, a UNC path, or an
/// encoded path separator must not turn a local open into a network request.
pub fn isLocalFileUrl(url: []const u8) bool {
    if (!std.ascii.startsWithIgnoreCase(url, "file://")) return false;
    if (std.mem.indexOfAny(u8, url, "\x00\t\r\n") != null) return false;
    const rest = url["file://".len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return false;
    if (slash != 0 and !std.ascii.eqlIgnoreCase(rest[0..slash], "localhost")) return false;
    const path = rest[slash .. std.mem.indexOfAnyPos(u8, rest, slash, "?#") orelse rest.len];
    if (std.mem.startsWith(u8, path, "//") or std.mem.indexOfScalar(u8, path, '\\') != null) return false;
    for ([_][]const u8{ "%00", "%2f", "%5c" }) |escaped| {
        if (std.ascii.findIgnoreCase(path, escaped) != null) return false;
    }
    return true;
}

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

test "browser file URLs stay local and have no web permission origin" {
    for ([_][]const u8{
        "file:///tmp/报告%20%231.html?mode=full#section",
        "file://localhost/tmp/a.svg",
        "FILE:///C:/Reports/index.html",
        "file:///tmp/100%252F.txt",
    }) |url| {
        try std.testing.expect(isLocalFileUrl(url));
        try std.testing.expectEqualStrings("", httpOrigin(url));
    }
    for ([_][]const u8{
        "file://",                           "file:relative",                  "file://server/share",    "file://user@localhost/report",
        "file:////server/share",             "file://localhost//server/share", "file:///\\server/share", "file:///%5Cserver/share",
        "file:///%2fserver/share",           "file:///tmp/a%00.html",          "file:///bad\npath",      "view-source:file:///tmp/a",
        "https://example.org/file:///tmp/x",
    }) |url| try std.testing.expect(!isLocalFileUrl(url));
}
