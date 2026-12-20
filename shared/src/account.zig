const std = @import("std");

/// Only provider credentials have an auth_type. Account login and provider
/// connection state are tracked separately by the caller.
pub fn isExpired(needs_relogin: bool, status: []const u8, auth_type: []const u8) bool {
    if (needs_relogin or std.ascii.eqlIgnoreCase(auth_type, "needs_auth")) return true;
    for ([_][]const u8{ "expired", "needs_auth", "verification_required", "invalid" }) |blocked| {
        if (std.ascii.eqlIgnoreCase(status, blocked)) return true;
    }
    return false;
}

test "provider auth and account status independently request relogin" {
    try std.testing.expect(isExpired(true, "", ""));
    try std.testing.expect(isExpired(false, "Verification_Required", ""));
    try std.testing.expect(isExpired(false, "", "needs_auth"));
    try std.testing.expect(!isExpired(false, "ok", "oauth"));
}
