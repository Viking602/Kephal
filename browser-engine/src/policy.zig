//! Sidecar-side URL navigation policy matching Kephal's browser security gate.
//! Only http, https, about:blank, and kephal-preview are allowed;
//! raw file://, javascript:, data:, and credentialed URLs are unconditionally refused.
const std = @import("std");

pub fn isNavigationAllowed(raw: []const u8) bool {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0 or std.ascii.eqlIgnoreCase(trimmed, "about:blank")) return true;

    // Reject file: anywhere as a scheme or nested scheme prefix.
    if (startsWithIgnoreCase(trimmed, "file:")) return false;
    if (containsIgnoreCase(trimmed, ":file:")) return false;

    const colon = std.mem.indexOfScalar(u8, trimmed, ':') orelse return false;
    const scheme = trimmed[0..colon];
    if (std.ascii.eqlIgnoreCase(scheme, "http") or std.ascii.eqlIgnoreCase(scheme, "https")) {
        const rest = trimmed[colon + 1 ..];
        if (!std.mem.startsWith(u8, rest, "//")) return false;
        const after_slashes = rest[2..];
        const auth_end = std.mem.indexOfAny(u8, after_slashes, "/?#") orelse after_slashes.len;
        const authority = after_slashes[0..auth_end];
        if (authority.len == 0) return false;
        // Reject credentialed URLs (user:pass@host or user@host).
        if (std.mem.indexOfScalar(u8, authority, '@') != null) return false;
        return true;
    }
    if (std.ascii.eqlIgnoreCase(scheme, "kephal-preview")) {
        const rest = trimmed[colon + 1 ..];
        if (!std.mem.startsWith(u8, rest, "//")) return false;
        const after_slashes = rest[2..];
        const auth_end = std.mem.indexOfAny(u8, after_slashes, "/?#") orelse after_slashes.len;
        return auth_end > 0;
    }
    return false;
}

/// Extract canonical `scheme://host[:port]` origin for http/https without credentials.
pub fn sitePermissionOrigin(raw: []const u8) []const u8 {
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

fn startsWithIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    if (haystack.len < prefix.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[0..prefix.len], prefix);
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

test "URL navigation policy enforces allowed schemes and blocks unsafe URLs" {
    try std.testing.expect(isNavigationAllowed(""));
    try std.testing.expect(isNavigationAllowed("about:blank"));
    try std.testing.expect(isNavigationAllowed("ABOUT:BLANK"));
    try std.testing.expect(isNavigationAllowed("https://example.com/path?q=1"));
    try std.testing.expect(isNavigationAllowed("http://127.0.0.1:8080/test"));
    try std.testing.expect(isNavigationAllowed("kephal-preview://local/app"));

    try std.testing.expect(!isNavigationAllowed("file:///etc/passwd"));
    try std.testing.expect(!isNavigationAllowed("view-source:file:///etc/passwd"));
    try std.testing.expect(!isNavigationAllowed("javascript:alert(1)"));
    try std.testing.expect(!isNavigationAllowed("data:text/html,<h1>hi</h1>"));
    try std.testing.expect(!isNavigationAllowed("https://user:pass@example.com"));
    try std.testing.expect(!isNavigationAllowed("https:///missing-host"));

    try std.testing.expectEqualStrings("https://example.com:8443", sitePermissionOrigin("https://example.com:8443/foo?a=1"));
    try std.testing.expectEqualStrings("", sitePermissionOrigin("https://u@example.com/"));
    try std.testing.expectEqualStrings("", sitePermissionOrigin("file:///tmp/x"));
}
