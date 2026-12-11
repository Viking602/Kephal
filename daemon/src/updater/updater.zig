//! Update checker: asks GitHub Releases for the latest release and compares it
//! with the running version. The result is cached for `updater.status`.
//! Download, verify and apply are not built: `updater.download`, `updater.apply`,
//! `updater.open` and `updater.open_downloaded` fail with
//! error.UpdateDownloadNotAvailable, and the GUI shows that error. No job ever runs,
//! so the job is always "idle". Matches `protocol/rpc-fixtures/updater_status.json`.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
const http = @import("../net/http.zig");
const Allocator = std.mem.Allocator;

pub const default_repo = "Viking602/Kephal";
pub const github_api = "https://api.github.com";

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

/// State before any check ran.
pub fn statusJsonAlloc(a: Allocator, current_version: []const u8, channel: []const u8) ![]u8 {
    return stateJsonAlloc(a, .{ .status = "idle", .current_version = current_version, .channel = channel, .repo = default_repo });
}

const CheckResult = struct {
    status: []const u8,
    current_version: []const u8,
    channel: []const u8,
    repo: []const u8,
    update_available: bool = false,
    /// Raw GitHub release object, or null.
    release: ?std.json.ObjectMap = null,
    latest_version: []const u8 = "",
};

fn stateJsonAlloc(a: Allocator, r: CheckResult) ![]u8 {
    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    try rb.appendRaw(a, "{\"check\":{");
    var f = true;
    try rb.fieldString(a, &f, "status", r.status);
    try rb.fieldString(a, &f, "current_version", r.current_version);
    try rb.fieldString(a, &f, "channel", if (r.channel.len > 0) r.channel else "stable");
    try rb.fieldString(a, &f, "platform", platformTag());
    try rb.fieldString(a, &f, "repo", r.repo);
    const releases_url = try std.fmt.allocPrint(a, "https://github.com/{s}/releases", .{r.repo});
    defer a.free(releases_url);
    try rb.fieldString(a, &f, "releases_url", releases_url);
    try rb.fieldBool(a, &f, "update_available", r.update_available);
    if (r.release) |rel| {
        try rb.appendRaw(a, ",\"latest\":{");
        var lf = true;
        try rb.fieldString(a, &lf, "tag_name", str(rel, "tag_name"));
        try rb.fieldString(a, &lf, "version", r.latest_version);
        try rb.fieldString(a, &lf, "name", str(rel, "name"));
        try rb.fieldString(a, &lf, "body", str(rel, "body"));
        try rb.fieldString(a, &lf, "html_url", str(rel, "html_url"));
        try rb.fieldString(a, &lf, "published_at", str(rel, "published_at"));
        try rb.fieldBool(a, &lf, "prerelease", if (rel.get("prerelease")) |p| p == .bool and p.bool else false);
        if (platformAsset(rel)) |asset| {
            try rb.appendRaw(a, ",\"asset\":{");
            var af = true;
            try rb.fieldString(a, &af, "name", str(asset, "name"));
            try rb.fieldString(a, &af, "download_url", str(asset, "browser_download_url"));
            const size: i64 = if (asset.get("size")) |s| (if (s == .integer) s.integer else 0) else 0;
            try rb.fieldInt(a, &af, "size", size);
            try rb.appendRaw(a, "}");
        }
        try rb.appendRaw(a, "}");
    }
    try rb.appendRaw(a, "},\"job\":{\"status\":\"idle\"}}");
    return rb.buf.toOwnedSlice(a);
}

fn str(obj: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = obj.get(key) orelse return "";
    return if (v == .string) v.string else "";
}

/// The release asset whose name names this platform, for example "-linux-amd64".
fn platformAsset(rel: std.json.ObjectMap) ?std.json.ObjectMap {
    const assets = rel.get("assets") orelse return null;
    if (assets != .array) return null;
    var buf: [32]u8 = undefined;
    const needle = std.fmt.bufPrint(&buf, "-{s}", .{platformTag()}) catch return null;
    for (assets.array.items) |item| {
        if (item != .object) continue;
        if (std.mem.indexOf(u8, str(item.object, "name"), needle) != null) return item.object;
    }
    return null;
}

/// "v0.3.0" or "0.2.0-zig" -> {0,3,0}. Missing parts are 0.
fn parseVersion(s: []const u8) [3]u64 {
    var out = [3]u64{ 0, 0, 0 };
    var t = std.mem.trim(u8, s, " \t");
    if (t.len > 0 and (t[0] == 'v' or t[0] == 'V')) t = t[1..];
    const end = std.mem.indexOfAny(u8, t, "-+ ") orelse t.len;
    var it = std.mem.splitScalar(u8, t[0..end], '.');
    var i: usize = 0;
    while (it.next()) |part| : (i += 1) {
        if (i >= 3) break;
        out[i] = std.fmt.parseInt(u64, part, 10) catch 0;
    }
    return out;
}

pub fn isNewer(latest: []const u8, current: []const u8) bool {
    const l = parseVersion(latest);
    const c = parseVersion(current);
    for (0..3) |i| {
        if (l[i] != c[i]) return l[i] > c[i];
    }
    return false;
}

/// Ask `base_url`/repos/<repo>/releases/latest and build the status JSON.
/// 404 means the repo has no published release. Other failures return an error.
pub fn checkStatusJsonAlloc(a: Allocator, base_url: []const u8, repo: []const u8, current_version: []const u8, channel: []const u8) ![]u8 {
    const target = if (repo.len > 0) repo else default_repo;
    const url = try std.fmt.allocPrint(a, "{s}/repos/{s}/releases/latest", .{ base_url, target });
    defer a.free(url);
    const resp = try http.fetch(a, .{
        .url = url,
        .headers = &.{
            .{ .name = "User-Agent", .value = "Kephal-Updater/0.2" },
            .{ .name = "Accept", .value = "application/vnd.github+json" },
        },
        .timeout_ms = 15_000,
        .max_body_bytes = 4 << 20,
    });
    defer resp.deinit(a);
    const base: CheckResult = .{ .status = "no_releases", .current_version = current_version, .channel = channel, .repo = target };
    if (resp.status == 404) return stateJsonAlloc(a, base);
    if (resp.status != 200) return error.UpdateCheckFailed;
    const parsed = std.json.parseFromSlice(std.json.Value, a, resp.body, .{}) catch return error.UpdateCheckFailed;
    defer parsed.deinit();
    if (parsed.value != .object) return error.UpdateCheckFailed;
    const rel = parsed.value.object;
    const tag = str(rel, "tag_name");
    if (tag.len == 0) return error.UpdateCheckFailed;
    const ver = if (tag[0] == 'v' or tag[0] == 'V') tag[1..] else tag;
    const newer = isNewer(ver, current_version);
    var r = base;
    r.status = if (newer) "available" else "up_to_date";
    r.update_available = newer;
    r.release = rel;
    r.latest_version = ver;
    return stateJsonAlloc(a, r);
}

// -- RPC ---------------------------------------------------------------------

var g_mu: std.Io.Mutex = .init;
var g_last: ?[]u8 = null;

/// Handles every updater.* method. Runs without the core lock: `updater.check`
/// waits on the network. Returns null for a method that is not updater.*.
/// GitHub API base. Tests point it at a local fake release server.
pub var api_base: []const u8 = github_api;

pub fn rpcAlloc(a: Allocator, method: []const u8, current_version: []const u8) !?[]u8 {
    if (!std.mem.startsWith(u8, method, "updater.")) return null;
    const io = std.Io.Threaded.global_single_threaded.io();
    if (std.mem.eql(u8, method, "updater.check")) {
        const body = try checkStatusJsonAlloc(a, api_base, default_repo, current_version, "stable");
        errdefer a.free(body);
        const keep = try std.heap.page_allocator.dupe(u8, body);
        g_mu.lockUncancelable(io);
        defer g_mu.unlock(io);
        if (g_last) |old| std.heap.page_allocator.free(old);
        g_last = keep;
        return body;
    }
    if (std.mem.eql(u8, method, "updater.status") or std.mem.eql(u8, method, "updater.cancel")) {
        g_mu.lockUncancelable(io);
        defer g_mu.unlock(io);
        if (g_last) |last| return try a.dupe(u8, last);
        return try statusJsonAlloc(a, current_version, "stable");
    }
    if (std.mem.eql(u8, method, "updater.download") or
        std.mem.eql(u8, method, "updater.apply") or
        std.mem.eql(u8, method, "updater.open") or
        std.mem.eql(u8, method, "updater.open_downloaded")) return error.UpdateDownloadNotAvailable;
    return error.MethodNotFound;
}

/// Forget the cached check (tests).
pub fn resetForTest() void {
    const io = std.Io.Threaded.global_single_threaded.io();
    g_mu.lockUncancelable(io);
    defer g_mu.unlock(io);
    if (g_last) |old| std.heap.page_allocator.free(old);
    g_last = null;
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

test "updater.check asks the release server; download fails explicitly" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const Daemon = @import("../core/actor.zig").Daemon;
    const a = std.testing.allocator;

    // Fake GitHub release API. found=false answers 404 (no published release).
    const Fake = struct {
        found: bool = true,
        hits: usize = 0,
        fn handle(ctx: *anyopaque, req: http.HttpRequest, cfd: std.c.fd_t) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.hits += 1;
            const pa = std.heap.page_allocator;
            if (!std.mem.eql(u8, req.target, "/repos/" ++ default_repo ++ "/releases/latest") or !self.found) {
                http.LoopbackServer.writeResponse(pa, cfd, 404, "application/json", "{\"message\":\"Not Found\"}");
                return;
            }
            const body = "{\"tag_name\":\"v9.9.9\",\"name\":\"Kephal v9.9.9\",\"body\":\"notes\",\"html_url\":\"https://example.test/r\",\"published_at\":\"2026-12-09T00:00:00Z\",\"prerelease\":false,\"assets\":[{\"name\":\"Kephal-9.9.9-other-os.zip\",\"browser_download_url\":\"https://example.test/o\",\"size\":1},{\"name\":\"Kephal-9.9.9-" ++ comptime platformTag() ++ ".tar.gz\",\"browser_download_url\":\"https://example.test/p\",\"size\":42}]}";
            http.LoopbackServer.writeResponse(pa, cfd, 200, "application/json", body);
        }
    };
    var fake: Fake = .{};
    const srv = try http.LoopbackServer.start(a, &fake, Fake.handle);
    defer srv.stop();
    const base = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{srv.port});
    defer a.free(base);
    api_base = base;
    defer api_base = github_api;
    defer resetForTest();
    resetForTest();

    const d = try Daemon.init(a, ":memory:", "0.2.0-zig", "release:1:1", "/tmp/kephal-zig");
    defer d.deinit();
    // Attach the router fallback, as the real daemon does.
    const router = @import("../core/router.zig");
    const subs = try router.Subsystems.init(a, "0.2.0-zig", ":memory:", "", &d.store);
    defer subs.deinit();
    subs.attach(d);

    const before = try d.dispatchRpc("updater.status", "", "{}", false);
    defer before.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, before.body, "\"status\":\"idle\"") != null);

    const res = try d.dispatchRpc("updater.check", "", "{\"Force\":true}", false);
    defer res.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), fake.hits);
    const parsed = try shared.protocol.parse(shared.protocol.UpdaterStatusState, a, res.body);
    defer parsed.deinit();
    try std.testing.expectEqualStrings("available", parsed.value.check.status);
    try std.testing.expect(parsed.value.check.update_available);
    try std.testing.expectEqualStrings("9.9.9", parsed.value.check.latest.?.version);
    try std.testing.expectEqualStrings("https://example.test/p", parsed.value.check.latest.?.asset.?.download_url);

    // updater.status now reports the last check without a new request.
    const after = try d.dispatchRpc("updater.status", "", "{}", false);
    defer after.deinit(a);
    try std.testing.expectEqualStrings(res.body, after.body);
    try std.testing.expectEqual(@as(usize, 1), fake.hits);

    // No download is built: the daemon must not report one.
    try std.testing.expectError(error.UpdateDownloadNotAvailable, d.dispatchRpc("updater.download", "", "{}", false));
    try std.testing.expectError(error.UpdateDownloadNotAvailable, d.dispatchRpc("updater.apply", "", "{}", false));

    fake.found = false;
    const none = try d.dispatchRpc("updater.check", "", "{}", false);
    defer none.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, none.body, "\"status\":\"no_releases\"") != null);
}

test "updater version compare" {
    try std.testing.expect(isNewer("0.3.0", "0.2.0-zig"));
    try std.testing.expect(isNewer("v1.0.0", "0.9.9"));
    try std.testing.expect(!isNewer("0.2.0", "0.2.0-zig"));
    try std.testing.expect(!isNewer("0.1.9", "0.2.0"));
}
