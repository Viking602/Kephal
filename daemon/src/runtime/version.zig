//! Upstream runtime CLI version checks & semver comparison, ported from Go
//! `backend/internal/runtime/version.go`.
const std = @import("std");
const builtin = @import("builtin");
const http = @import("../net/http.zig");
const Allocator = std.mem.Allocator;

pub const VersionCheckResult = struct {
    latest: []u8 = &.{},
    update_available: bool = false,

    pub fn deinit(self: *VersionCheckResult, a: Allocator) void {
        if (self.latest.len > 0) a.free(self.latest);
        self.* = .{};
    }
};

/// Pulls the first `X.Y.Z[-prerelease]` token from a CLI version string such as
/// `"codex-cli 0.174.0"`, `"2.1.337 (Claude Code)"`, `"rust-v0.175.0"`, or
/// `"dimcode 0.1.0-alpha.32"`. Returns `""` if no valid semver token is found.
pub fn extractSemver(raw: []const u8) []const u8 {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (!std.ascii.isDigit(s[i])) continue;
        // Require start of numeric run (do not start mid-number).
        if (i > 0 and std.ascii.isDigit(s[i - 1])) continue;
        var j = i;
        while (j < s.len and std.ascii.isDigit(s[j])) : (j += 1) {}
        if (j >= s.len or s[j] != '.') continue;
        j += 1;
        const minor_start = j;
        while (j < s.len and std.ascii.isDigit(s[j])) : (j += 1) {}
        if (j == minor_start or j >= s.len or s[j] != '.') continue;
        j += 1;
        const patch_start = j;
        while (j < s.len and std.ascii.isDigit(s[j])) : (j += 1) {}
        if (j == patch_start) continue;

        // Optional `-prerelease` matching SemVer 2.0.0 `[0-9A-Za-z.-]+`
        if (j + 1 < s.len and s[j] == '-' and isPreStartChar(s[j + 1])) {
            var k = j + 1;
            while (k < s.len and isPreChar(s[k])) : (k += 1) {}
            while (k > j + 1 and (s[k - 1] == '.' or s[k - 1] == '-')) : (k -= 1) {}
            j = k;
        }
        return s[i..j];
    }
    return "";
}

fn isPreStartChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c);
}

fn isPreChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '.' or c == '-';
}

/// Returns the parsed major version number, or `0` if `raw` contains no valid semver.
pub fn majorVersion(raw: []const u8) u64 {
    const p = parseSemver(raw);
    return if (p.valid) p.major else 0;
}

const ParsedSemver = struct {
    major: u64 = 0,
    minor: u64 = 0,
    patch: u64 = 0,
    pre: []const u8 = "",
    valid: bool = false,
};

fn parseSemver(raw: []const u8) ParsedSemver {
    const sv = extractSemver(raw);
    if (sv.len == 0) return .{};
    const dash = std.mem.indexOfScalar(u8, sv, '-');
    const core = if (dash) |d| sv[0..d] else sv;
    const pre = if (dash) |d| sv[d + 1 ..] else "";
    var it = std.mem.splitScalar(u8, core, '.');
    const p0 = it.next() orelse return .{};
    const p1 = it.next() orelse return .{};
    const p2 = it.next() orelse return .{};
    if (it.next() != null) return .{};
    const maj = std.fmt.parseInt(u64, p0, 10) catch return .{};
    const min = std.fmt.parseInt(u64, p1, 10) catch return .{};
    const pat = std.fmt.parseInt(u64, p2, 10) catch return .{};
    return .{ .major = maj, .minor = min, .patch = pat, .pre = pre, .valid = true };
}

/// Reports whether `latest` is strictly newer than `installed`.
pub fn isNewerVersion(installed: []const u8, latest: []const u8) bool {
    const a = parseSemver(installed);
    const b = parseSemver(latest);
    if (!a.valid or !b.valid) return false;
    if (a.major != b.major) return b.major > a.major;
    if (a.minor != b.minor) return b.minor > a.minor;
    if (a.patch != b.patch) return b.patch > a.patch;
    // Stable release is newer than pre-release of the same core version.
    if (a.pre.len > 0 and b.pre.len == 0) return true;
    if (a.pre.len == 0 and b.pre.len > 0) return false;
    return comparePreRelease(a.pre, b.pre) == .lt;
}

fn comparePreRelease(a: []const u8, b: []const u8) std.math.Order {
    if (std.mem.eql(u8, a, b)) return .eq;
    var ia = std.mem.splitScalar(u8, a, '.');
    var ib = std.mem.splitScalar(u8, b, '.');
    while (true) {
        const pa = ia.next();
        const pb = ib.next();
        if (pa == null and pb == null) return .eq;
        if (pa == null) return .lt;
        if (pb == null) return .gt;
        if (std.mem.eql(u8, pa.?, pb.?)) continue;
        const na = std.fmt.parseInt(u64, pa.?, 10) catch null;
        const nb = std.fmt.parseInt(u64, pb.?, 10) catch null;
        if (na != null and nb != null) return std.math.order(na.?, nb.?);
        return std.mem.order(u8, pa.?, pb.?);
    }
}

// ── In-memory 15-minute version cache (zero heap allocations) ───────────────

const version_cache_ttl_ms: i64 = 15 * 60 * 1000;
const cache_keys = [_][]const u8{ "codex", "claude", "agy", "pi", "dim", "opencode" };

const CacheSlot = struct {
    buf: [64]u8 = @splat(0),
    len: u8 = 0,
    fetched_ms: i64 = 0,
    valid: bool = false,

    fn slice(self: *const CacheSlot) []const u8 {
        return self.buf[0..self.len];
    }

    fn set(self: *CacheSlot, ver: []const u8, now_ms: i64) void {
        const n = @min(ver.len, self.buf.len);
        @memcpy(self.buf[0..n], ver[0..n]);
        self.len = @intCast(n);
        self.fetched_ms = now_ms;
        self.valid = n > 0;
    }

    fn clear(self: *CacheSlot) void {
        self.len = 0;
        self.fetched_ms = 0;
        self.valid = false;
    }
};

var cache_mu: std.Io.Mutex = .init;
var cache_slots: [cache_keys.len]CacheSlot = @splat(.{});

fn slotIndex(runtime_id: []const u8) ?usize {
    const trimmed = std.mem.trim(u8, runtime_id, " \t\r\n");
    for (cache_keys, 0..) |k, idx| {
        if (std.ascii.eqlIgnoreCase(trimmed, k)) return idx;
    }
    return null;
}

/// Clears cached upstream latest-version checks so the next live probe fetches
/// fresh release metadata. Empty `runtime_id` clears all runtimes.
pub fn invalidateVersionCache(runtime_id: []const u8) void {
    const io = std.Io.Threaded.global_single_threaded.io();
    cache_mu.lockUncancelable(io);
    defer cache_mu.unlock(io);
    const trimmed = std.mem.trim(u8, runtime_id, " \t\r\n");
    if (trimmed.len == 0) {
        for (&cache_slots) |*s| s.clear();
        return;
    }
    if (slotIndex(trimmed)) |idx| cache_slots[idx].clear();
}

/// Fetches (with a 15-minute in-memory cache) the latest official CLI version for
/// `runtime_id` and reports whether it is strictly newer than `installed`.
pub fn checkLatestVersionAlloc(
    a: Allocator,
    runtime_id: []const u8,
    installed: []const u8,
    home_dir: ?[]const u8,
    codex_home: ?[]const u8,
    timeout_ms: u32,
) !VersionCheckResult {
    const idx = slotIndex(runtime_id) orelse return .{};
    const io = std.Io.Threaded.global_single_threaded.io();
    const now_ms = std.Io.Clock.awake.now(io).toMilliseconds();

    {
        cache_mu.lockUncancelable(io);
        defer cache_mu.unlock(io);
        const slot = &cache_slots[idx];
        if (slot.valid and now_ms - slot.fetched_ms < version_cache_ttl_ms) {
            const latest = try a.dupe(u8, slot.slice());
            return .{ .latest = latest, .update_available = isNewerVersion(installed, latest) };
        }
    }

    const latest = fetchLatestVersionAlloc(a, cache_keys[idx], home_dir, codex_home, @min(timeout_ms, 3500)) orelse return .{};
    errdefer a.free(latest);

    if (latest.len > 0) {
        const after_ms = std.Io.Clock.awake.now(io).toMilliseconds();
        cache_mu.lockUncancelable(io);
        cache_slots[idx].set(latest, after_ms);
        cache_mu.unlock(io);
    }
    return .{ .latest = latest, .update_available = isNewerVersion(installed, latest) };
}

fn fetchLatestVersionAlloc(
    a: Allocator,
    runtime_id: []const u8,
    home_dir: ?[]const u8,
    codex_home: ?[]const u8,
    timeout_ms: u32,
) ?[]u8 {
    if (std.mem.eql(u8, runtime_id, "codex")) {
        if (fetchJsonTagVersionAlloc(a, "https://releases.openai.com/codex/channels/latest", timeout_ms)) |v| return v;
        if (fetchJsonTagVersionAlloc(a, "https://api.github.com/repos/openai/codex/releases/latest", timeout_ms)) |v| return v;
        return readLocalCodexLatestVersionAlloc(a, home_dir, codex_home);
    }
    if (std.mem.eql(u8, runtime_id, "claude")) {
        const body = fetchShortTextAlloc(a, "https://downloads.claude.ai/claude-code-releases/latest", timeout_ms) orelse return null;
        defer a.free(body);
        const sv = extractSemver(body);
        return if (sv.len > 0) a.dupe(u8, sv) catch null else null;
    }
    if (std.mem.eql(u8, runtime_id, "agy")) {
        const plat = agyManifestPlatform() orelse return null;
        const url = std.fmt.allocPrint(a, "https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/{s}.json", .{plat}) catch return null;
        defer a.free(url);
        const body = fetchShortTextAlloc(a, url, timeout_ms) orelse return null;
        defer a.free(body);
        return parseTagOrVersionAlloc(a, body);
    }
    if (std.mem.eql(u8, runtime_id, "pi")) {
        if (fetchJsonTagVersionAlloc(a, "https://registry.npmjs.org/@earendil-works/pi-coding-agent/latest", timeout_ms)) |v| return v;
        return fetchJsonTagVersionAlloc(a, "https://api.github.com/repos/earendil-works/pi/releases/latest", timeout_ms);
    }
    if (std.mem.eql(u8, runtime_id, "dim")) {
        if (fetchJsonTagVersionAlloc(a, "https://registry.npmjs.org/dimcode-alpha/alpha", timeout_ms)) |v| return v;
        return fetchGitHubReleaseArrayVersionAlloc(a, "https://api.github.com/repos/arcships/dim/releases?per_page=5", timeout_ms);
    }
    if (std.mem.eql(u8, runtime_id, "opencode")) {
        if (fetchOpenCode2JsonVersionAlloc(a, "https://opencode.ai/update/api/latest/cli/npm", timeout_ms)) |v| return v;
        if (fetchOpenCode2JsonVersionAlloc(a, "https://registry.npmjs.org/@opencode/cli/latest", timeout_ms)) |v| return v;
        if (fetchShortTextAlloc(a, "https://api.github.com/repos/anomalyco/opencode/releases?per_page=20", timeout_ms)) |body| {
            defer a.free(body);
            return parseOpenCode2GitHubReleasesAlloc(a, body);
        }
        return null;
    }
    return null;
}

fn agyManifestPlatform() ?[]const u8 {
    const os_name = switch (builtin.os.tag) {
        .windows => "windows",
        .macos => "darwin",
        .linux => "linux",
        else => return null,
    };
    const arch_name = switch (builtin.cpu.arch) {
        .x86_64 => "amd64",
        .aarch64 => "arm64",
        else => return null,
    };
    return os_name ++ "_" ++ arch_name;
}

fn fetchShortTextAlloc(a: Allocator, url: []const u8, timeout_ms: u32) ?[]u8 {
    const resp = http.fetch(a, .{
        .url = url,
        .headers = &.{.{ .name = "User-Agent", .value = "kephal" }},
        .timeout_ms = timeout_ms,
        .max_body_bytes = 1 << 20, // 1 MiB (Codex release JSON includes a large assets list)
    }) catch return null;
    defer resp.deinit(a);
    if (resp.status < 200 or resp.status >= 300) return null;
    const trimmed = std.mem.trim(u8, resp.body, " \t\r\n");
    if (trimmed.len == 0) return null;
    return a.dupe(u8, trimmed) catch null;
}

fn fetchJsonTagVersionAlloc(a: Allocator, url: []const u8, timeout_ms: u32) ?[]u8 {
    const body = fetchShortTextAlloc(a, url, timeout_ms) orelse return null;
    defer a.free(body);
    return parseTagOrVersionAlloc(a, body);
}

fn fetchGitHubReleaseArrayVersionAlloc(a: Allocator, url: []const u8, timeout_ms: u32) ?[]u8 {
    const body = fetchShortTextAlloc(a, url, timeout_ms) orelse return null;
    defer a.free(body);
    return parseGitHubReleaseArrayVersionAlloc(a, body);
}

pub fn parseTagOrVersionAlloc(a: Allocator, body: []const u8) ?[]u8 {
    const Rel = struct {
        tag_name: ?[]const u8 = null,
        version: ?[]const u8 = null,
    };
    const parsed = std.json.parseFromSlice(Rel, a, body, .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();
    const t = extractSemver(parsed.value.tag_name orelse "");
    if (t.len > 0) return a.dupe(u8, t) catch null;
    const v = extractSemver(parsed.value.version orelse "");
    if (v.len > 0) return a.dupe(u8, v) catch null;
    return null;
}

fn fetchOpenCode2JsonVersionAlloc(a: Allocator, url: []const u8, timeout_ms: u32) ?[]u8 {
    const v = fetchJsonTagVersionAlloc(a, url, timeout_ms) orelse return null;
    if (majorVersion(v) >= 2) return v;
    a.free(v);
    return null;
}

/// Parses `anomalyco/opencode` GitHub releases array, skipping drafts, prereleases,
/// monorepo non-CLI tags (`process-daemon-v*`, `cli-rs-*`, `vscode-*`), and v1.x tags.
pub fn parseOpenCode2GitHubReleasesAlloc(a: Allocator, body: []const u8) ?[]u8 {
    const Entry = struct {
        tag_name: ?[]const u8 = null,
        draft: ?bool = null,
        prerelease: ?bool = null,
    };
    const parsed = std.json.parseFromSlice([]const Entry, a, body, .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();
    for (parsed.value) |rel| {
        if ((rel.draft orelse false) or (rel.prerelease orelse false)) continue;
        const tag = std.mem.trim(u8, rel.tag_name orelse "", " \t\r\n");
        if (tag.len == 0) continue;
        const bare = std.mem.trimStart(u8, tag, "vV");
        if (bare.len == 0 or !std.ascii.isDigit(bare[0])) continue;
        const sv = extractSemver(bare);
        if (sv.len == 0 or !std.mem.eql(u8, sv, bare)) continue;
        if (majorVersion(sv) < 2) continue;
        return a.dupe(u8, sv) catch null;
    }
    return null;
}

pub fn parseGitHubReleaseArrayVersionAlloc(a: Allocator, body: []const u8) ?[]u8 {
    const Entry = struct {
        tag_name: ?[]const u8 = null,
        draft: ?bool = null,
    };
    const parsed = std.json.parseFromSlice([]const Entry, a, body, .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();
    for (parsed.value) |rel| {
        if (rel.draft orelse false) continue;
        const v = extractSemver(rel.tag_name orelse "");
        if (v.len > 0) return a.dupe(u8, v) catch null;
    }
    return null;
}

pub fn readLocalCodexLatestVersionAlloc(a: Allocator, home_dir: ?[]const u8, codex_home: ?[]const u8) ?[]u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    const path = if (codex_home) |ch|
        std.fs.path.join(a, &.{ ch, "version.json" }) catch return null
    else if (home_dir) |hd|
        std.fs.path.join(a, &.{ hd, ".codex", "version.json" }) catch return null
    else
        return null;
    defer a.free(path);

    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 << 10)) catch return null;
    defer a.free(raw);
    const Cached = struct { latest_version: ?[]const u8 = null };
    const parsed = std.json.parseFromSlice(Cached, a, raw, .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();
    const sv = extractSemver(parsed.value.latest_version orelse "");
    return if (sv.len > 0) a.dupe(u8, sv) catch null else null;
}

// ── Tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "extractSemver parses all runtime CLI version formats" {
    try testing.expectEqualStrings("0.174.0", extractSemver("codex-cli 0.174.0"));
    try testing.expectEqualStrings("2.1.337", extractSemver("2.1.337 (Claude Code)"));
    try testing.expectEqualStrings("0.175.0", extractSemver("rust-v0.175.0"));
    try testing.expectEqualStrings("1.5.28", extractSemver("1.5.28"));
    try testing.expectEqualStrings("0.1.0-alpha.32", extractSemver("dimcode 0.1.0-alpha.32"));
    try testing.expectEqualStrings("2.2.5", extractSemver("opencode v2.2.5"));
    try testing.expectEqualStrings("2.5.2-beta-19", extractSemver("opencode v2.5.2-beta-19"));
    try testing.expectEqualStrings("", extractSemver("no version here"));
    try testing.expectEqual(@as(u64, 1), majorVersion("1.19.6"));
    try testing.expectEqual(@as(u64, 2), majorVersion("opencode v2.5.1"));
    try testing.expectEqual(@as(u64, 3), majorVersion("opencode v3.0.0"));
}

test "isNewerVersion compares core and prerelease versions accurately" {
    try testing.expect(isNewerVersion("codex-cli 0.174.0", "0.175.0"));
    try testing.expect(isNewerVersion("opencode v2.2.5", "2.5.1"));
    try testing.expect(isNewerVersion("opencode v2.5.2-beta-1", "2.5.2-beta-2"));
    try testing.expect(isNewerVersion("opencode v2.5.2-beta-2", "2.5.2"));
    try testing.expect(!isNewerVersion("opencode v2.5.1", "2.5.1"));
    try testing.expect(slotIndex("opencode") != null);
    try testing.expect(isNewerVersion("2.1.337 (Claude Code)", "2.1.341"));
    try testing.expect(!isNewerVersion("1.5.28", "1.5.28"));
    try testing.expect(!isNewerVersion("1.5.29", "1.5.28"));
    try testing.expect(isNewerVersion("1.8.0", "1.9.0"));
    try testing.expect(isNewerVersion("dimcode 0.1.0-alpha.32", "0.1.0-alpha.34"));
    try testing.expect(isNewerVersion("0.1.0-alpha.9", "0.1.0-alpha.10"));
    try testing.expect(isNewerVersion("0.1.0-alpha.34", "0.1.0"));
    try testing.expect(!isNewerVersion("0.1.0", "0.1.0-alpha.34"));
    try testing.expect(!isNewerVersion("", "0.175.0"));
    try testing.expect(!isNewerVersion("0.174.0", ""));
}

test "JSON release parsers extract versions cleanly" {
    const a = testing.allocator;
    const v1 = parseTagOrVersionAlloc(a, "{\"assets\":[{\"name\":\"a\"}],\"tag_name\":\"rust-v0.175.0\"}").?;
    defer a.free(v1);
    try testing.expectEqualStrings("0.175.0", v1);

    const v2 = parseTagOrVersionAlloc(a, "{\"version\":\"1.9.0\",\"name\":\"@earendil-works/pi-coding-agent\"}").?;
    defer a.free(v2);
    try testing.expectEqualStrings("1.9.0", v2);

    const v3 = parseGitHubReleaseArrayVersionAlloc(a, "[{\"tag_name\":\"v0.1.0-alpha.35\",\"draft\":true},{\"tag_name\":\"v0.1.0-alpha.34\",\"draft\":false}]").?;
    defer a.free(v3);
    try testing.expectEqualStrings("0.1.0-alpha.34", v3);

    const v4 = parseTagOrVersionAlloc(a, "{\"name\":\"@opencode/cli\",\"version\":\"2.5.1\"}").?;
    defer a.free(v4);
    try testing.expectEqualStrings("2.5.1", v4);

    const v5 = parseTagOrVersionAlloc(a, "{\"tag_name\":\"v2.5.1\"}").?;
    defer a.free(v5);
    try testing.expectEqualStrings("2.5.1", v5);

    const v6 = parseTagOrVersionAlloc(a, "{\"channel\":\"latest\",\"name\":\"cli\",\"distribution\":\"npm\",\"version\":\"2.6.0\"}").?;
    defer a.free(v6);
    try testing.expectEqualStrings("2.6.0", v6);

    const oc_gh =
        \\[{"tag_name":"process-daemon-v0.6.1","draft":false,"prerelease":false},{"tag_name":"cli-rs-v0.1.0-preview.6","draft":false,"prerelease":true},{"tag_name":"vscode-v2.9.0","draft":false,"prerelease":false},{"tag_name":"v1.19.6","draft":false,"prerelease":false},{"tag_name":"v2.6.0","draft":false,"prerelease":false}]
    ;
    const v7 = parseOpenCode2GitHubReleasesAlloc(a, oc_gh).?;
    defer a.free(v7);
    try testing.expectEqualStrings("2.6.0", v7);
}
