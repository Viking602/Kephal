//! Sidecar-side URL navigation policy matching Kephal's browser security gate.
//! A desktop navigation can open a local document. Web pages and browser
//! automation cannot initiate a transition into the local filesystem.
const std = @import("std");
const cef = @import("cef_types.zig");
pub const isLocalFileUrl = @import("shared").origin.isLocalFileUrl;

/// CEF also calls CDP-synthesized clicks user gestures. An agent tab needs
/// fresh surface input after delegation before a foreground login can pop up.
pub const ManualInput = enum {
    inactive,
    awaiting,
    received,

    pub fn set(self: *ManualInput, active: bool) void {
        self.* = if (active) .awaiting else .inactive;
    }

    pub fn note(self: *ManualInput) void {
        if (self.* == .awaiting) self.* = .received;
    }

    pub fn allowsPopup(self: ManualInput, agent_tab: bool, gesture: bool) bool {
        return gesture and (!agent_tab or self == .received);
    }
};

test "browser handoff permits agent-tab popups only on a fresh native gesture" {
    var input: ManualInput = .inactive;
    input.note();
    try std.testing.expect(input.allowsPopup(false, true));
    try std.testing.expect(!input.allowsPopup(true, true));
    input.set(true);
    try std.testing.expect(!input.allowsPopup(true, true));
    input.note();
    try std.testing.expect(!input.allowsPopup(true, false));
    try std.testing.expect(input.allowsPopup(true, true));
    input.set(false);
    try std.testing.expect(!input.allowsPopup(true, true));
}

/// CEF marks the actual CreateBrowser/LoadURL request and history traversal.
/// A concurrent page navigation or a same-document back action cannot transfer
/// those qualifiers to a later request. Host commands are checked separately.
pub fn isBrowseAllowed(url: []const u8, current: []const u8, transition: c_uint, redirect: bool) bool {
    const direct_or_history = transition & (cef.tt_direct_load_flag | cef.tt_forward_back_flag) != 0;
    const allow_local = !redirect and transition & cef.tt_is_redirect_mask == 0 and
        (direct_or_history or isLocalFileUrl(current));
    return isNavigationAllowed(url, allow_local);
}

pub fn isNavigationAllowed(raw: []const u8, allow_local: bool) bool {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0 or std.ascii.eqlIgnoreCase(trimmed, "about:blank")) return true;

    if (std.ascii.startsWithIgnoreCase(trimmed, "file:")) return allow_local and isLocalFileUrl(trimmed);
    if (std.ascii.findIgnoreCase(trimmed, ":file:") != null) return false;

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
pub const sitePermissionOrigin = @import("shared").origin.httpOrigin;

test "local navigation depends on the individual CEF request" {
    const expect = std.testing.expect;
    const web = "https://example.org";
    const report = "file:///tmp/report.html";
    const direct = cef.tt_direct_load_flag | 1;
    try expect(!isBrowseAllowed(report, web, 0, false));
    try expect(isBrowseAllowed(report, web, direct, false));
    try expect(isBrowseAllowed(report, web, cef.tt_forward_back_flag, false));
    try expect(!isBrowseAllowed(report, web, 0, false));
    try expect(!isBrowseAllowed(report, web, direct, true));
    try expect(!isBrowseAllowed(report, web, direct | 0x40000000, false));
    try expect(!isBrowseAllowed(report, report, 0x80000000, false));
    try expect(!isBrowseAllowed("file://remote/share", web, direct, false));
    try expect(isBrowseAllowed("file:///tmp/next.html", report, 0, false));
    try expect(isBrowseAllowed(web, report, 0, true));
}

test "URL navigation policy enforces allowed schemes and blocks unsafe URLs" {
    for ([_]bool{ false, true }) |allow_local| {
        try std.testing.expect(isNavigationAllowed("", allow_local));
        try std.testing.expect(isNavigationAllowed("about:blank", allow_local));
        try std.testing.expect(isNavigationAllowed("ABOUT:BLANK", allow_local));
        try std.testing.expect(isNavigationAllowed("https://example.com/path?q=1", allow_local));
        try std.testing.expect(isNavigationAllowed("http://127.0.0.1:8080/test", allow_local));
        try std.testing.expect(isNavigationAllowed("kephal-preview://local/app", allow_local));
        try std.testing.expectEqual(allow_local, isNavigationAllowed("file:///tmp/report%20%231/index.html#top", allow_local));
        try std.testing.expectEqual(allow_local, isNavigationAllowed("file:///C:/work/notes.txt", allow_local));

        try std.testing.expect(!isNavigationAllowed("file://server/share", allow_local));
        try std.testing.expect(!isNavigationAllowed("view-source:file:///etc/passwd", allow_local));
        try std.testing.expect(!isNavigationAllowed("javascript:alert(1)", allow_local));
        try std.testing.expect(!isNavigationAllowed("data:text/html,<h1>hi</h1>", allow_local));
        try std.testing.expect(!isNavigationAllowed("https://user:pass@example.com", allow_local));
        try std.testing.expect(!isNavigationAllowed("https:///missing-host", allow_local));
    }

    try std.testing.expectEqualStrings("https://example.com:8443", sitePermissionOrigin("https://example.com:8443/foo?a=1"));
    try std.testing.expectEqualStrings("", sitePermissionOrigin("https://u@example.com/"));
    try std.testing.expectEqualStrings("", sitePermissionOrigin("file:///tmp/x"));
}
