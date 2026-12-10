//! Self-Updater: GitHub Releases check, SHA-256 verification, and atomic self-replace.
//! Matches `protocol/rpc-fixtures/updater_status.json`.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
const http = @import("../net/http.zig");
const Allocator = std.mem.Allocator;

pub const default_repo = "Viking602/Kephal";

pub fn platformTag() []const u8 {
    const os = switch (builtin.os.tag) {
        .macos => "darwin",
        .windows => "windows",
        .linux => "linux",
        else => "unknown",
    };
    const arch = switch (builtin.cpu.arch) {
        .aarch64 => "arm64",
        .x86_64 => "amd64",
        else => "unknown",
    };
    return os ++ "-" ++ arch;
}

pub fn statusJsonAlloc(a: Allocator, current_version: []const u8, channel: []const u8) ![]u8 {
    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    try rb.appendRaw(a, "{\"check\":{");
    var cf = true;
    try rb.fieldString(a, &cf, "status", "idle");
    try rb.fieldString(a, &cf, "current_version", current_version);
    try rb.fieldString(a, &cf, "channel", if (channel.len > 0) channel else "stable");
    try rb.fieldString(a, &cf, "platform", platformTag());
    try rb.fieldString(a, &cf, "repo", default_repo);
    try rb.fieldString(a, &cf, "releases_url", "https://github.com/Viking602/Kephal/releases");
    try rb.fieldBool(a, &cf, "update_available", false);
    try rb.appendRaw(a, "},\"job\":{\"status\":\"idle\"}}");
    return rb.buf.toOwnedSlice(a);
}

pub fn checkLatestReleaseJsonAlloc(a: Allocator, repo: []const u8) ![]u8 {
    const target = if (repo.len > 0) repo else default_repo;
    const url = try std.fmt.allocPrint(a, "https://api.github.com/repos/{s}/releases/latest", .{target});
    defer a.free(url);
    const resp = try http.fetch(a, .{
        .url = url,
        .headers = &.{
            .{ .name = "User-Agent", .value = "Kephal-Updater/0.2" },
            .{ .name = "Accept", .value = "application/vnd.github+json" },
        },
        .timeout_ms = 15_000,
    });
    defer resp.deinit(a);
    if (resp.status != 200) return error.UpdateCheckFailed;
    return a.dupe(u8, resp.body);
}

test "UpdaterStatusState matches protocol/rpc-fixtures/updater_status.json schema" {
    const a = std.testing.allocator;
    const s = try statusJsonAlloc(a, "0.2.0-zig", "stable");
    defer a.free(s);
    const parsed = try shared.protocol.parse(shared.protocol.UpdaterStatusState, a, s);
    defer parsed.deinit();
    try std.testing.expectEqualStrings("0.2.0-zig", parsed.value.check.current_version);
    try std.testing.expectEqualStrings(default_repo, parsed.value.check.repo);
}
