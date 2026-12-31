//! Updater: checks GitHub Releases, picks the release asset for this
//! platform, downloads it, verifies its SHA-256 and prepares the install.
//! Port of the Go internal/updater package. The status JSON matches
//! protocol/rpc-fixtures/updater_status.json.
//!
//! Install per platform:
//!   - Windows: a "*Setup*.exe" asset is ready to restart. "updater.apply"
//!     starts the Setup in interactive mode with "-dir <install dir>". The
//!     Setup waits for Kephal to exit, replaces the files and starts Kephal.
//!   - macOS and Linux: the job ends as "downloaded" with
//!     manual_install_required. "updater.open" opens the package.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
const http = @import("../net/http.zig");
pub const asset = @import("asset.zig");
const Allocator = std.mem.Allocator;

pub const default_repo = "Viking602/Kephal";
pub const github_api = "https://api.github.com";

/// Owns the module state (cached check, release and job).
const gpa = std.heap.page_allocator;
const progress_stride: i64 = 64 * 1024;
const download_timeout_ms: u32 = 30 * 60 * 1000;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

pub const os_name = switch (builtin.os.tag) {
    .macos => "darwin",
    .windows => "windows",
    .linux => "linux",
    else => "unknown",
};

pub const arch_name = switch (builtin.cpu.arch) {
    .aarch64 => "arm64",
    .x86_64 => "amd64",
    else => "unknown",
};

pub fn platformTag() []const u8 {
    return os_name ++ "-" ++ arch_name;
}

/// Daemon facts the updater needs.
pub const Ctx = struct {
    version: []const u8,
    /// Downloads go to "<data_dir>/updates/<version>/".
    data_dir: []const u8 = "",
    /// The running daemon executable. Sets the dev channel and the Windows install dir.
    self_exe: []const u8 = "",
    /// settings.updater.include_prerelease.
    include_prerelease: bool = false,
};

fn isDev(self_exe: []const u8) bool {
    if (self_exe.len > 0 and std.ascii.eqlIgnoreCase(std.fs.path.stem(std.fs.path.basename(self_exe)), "kephal-dev")) return true;
    if (std.c.getenv("KEPHAL_CHANNEL")) |ch| {
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, std.mem.span(ch), " \t\r\n"), "dev")) return true;
    }
    return false;
}

fn channelOf(ctx: Ctx) []const u8 {
    return if (isDev(ctx.self_exe)) "dev" else "stable";
}

// -- state -------------------------------------------------------------------

/// The release from the last check. All strings are owned by gpa.
const Release = struct {
    version: []u8,
    asset_name: []u8,
    url: []u8,
    size: i64,
    /// Lowercase SHA-256 hex, or empty when the release publishes none.
    sha256: []u8,

    fn make(version: []const u8, asset_name: []const u8, url: []const u8, size: i64, sha256: []const u8) !Release {
        const v = try gpa.dupe(u8, version);
        errdefer gpa.free(v);
        const n = try gpa.dupe(u8, asset_name);
        errdefer gpa.free(n);
        const u = try gpa.dupe(u8, url);
        errdefer gpa.free(u);
        return .{ .version = v, .asset_name = n, .url = u, .size = size, .sha256 = try gpa.dupe(u8, sha256) };
    }

    fn dupe(r: Release) !Release {
        return make(r.version, r.asset_name, r.url, r.size, r.sha256);
    }

    fn deinit(r: Release) void {
        gpa.free(r.version);
        gpa.free(r.asset_name);
        gpa.free(r.url);
        gpa.free(r.sha256);
    }
};

/// Download and install job. String fields are owned by gpa when not empty.
/// "status" is always a string literal.
const Job = struct {
    id: []const u8 = "",
    status: []const u8 = "idle",
    target_version: []const u8 = "",
    asset_name: []const u8 = "",
    downloaded_bytes: i64 = 0,
    total_bytes: i64 = 0,
    progress: f64 = 0,
    sha256_verified: bool = false,
    downloaded_path: []const u8 = "",
    installed_path: []const u8 = "",
    can_restart: bool = false,
    manual_install_required: bool = false,
    message: []const u8 = "",
    err: []const u8 = "",
    started_at: []const u8 = "",
    finished_at: []const u8 = "",

    fn set(field: *[]const u8, val: []const u8) void {
        if (field.len > 0) gpa.free(field.*);
        field.* = if (val.len > 0) (gpa.dupe(u8, val) catch "") else "";
    }

    fn clear(j: *Job) void {
        inline for (.{ "id", "target_version", "asset_name", "downloaded_path", "installed_path", "message", "err", "started_at", "finished_at" }) |name| {
            set(&@field(j, name), "");
        }
        j.* = .{};
    }
};

fn isActive(status: []const u8) bool {
    return std.mem.eql(u8, status, "downloading") or std.mem.eql(u8, status, "verifying") or std.mem.eql(u8, status, "installing");
}

var g_mu: std.Io.Mutex = .init;
/// Last "check" object JSON (gpa), or null before the first check.
var g_check: ?[]u8 = null;
var g_release: ?Release = null;
/// The "latest" object of the last good check (gpa); kept when a later check fails.
var g_latest: ?[]u8 = null;
var g_update_available: bool = false;
var g_job: Job = .{};
var g_seq: u64 = 0;
var g_cancel: std.atomic.Value(bool) = .init(false);
var g_running: std.atomic.Value(bool) = .init(false);

/// GitHub API base. Tests point it at a local fake release server.
pub var api_base: []const u8 = github_api;

/// Starts a detached program. Tests replace it to record the call.
pub var launcher: *const fn (argv: []const []const u8) anyerror!void = spawnDetached;

// -- JSON --------------------------------------------------------------------

fn defaultCheckJsonAlloc(a: Allocator, ctx: Ctx) ![]u8 {
    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.appendRaw(a, "{");
    try checkHeader(a, &rb, &f, "idle", ctx, default_repo);
    try rb.fieldBool(a, &f, "update_available", false);
    try rb.appendRaw(a, "}");
    return rb.buf.toOwnedSlice(a);
}

fn checkHeader(a: Allocator, rb: *shared.json_raw.RawBuilder, f: *bool, status: []const u8, ctx: Ctx, repo: []const u8) !void {
    try rb.fieldString(a, f, "status", status);
    try rb.fieldString(a, f, "current_version", ctx.version);
    try rb.fieldString(a, f, "channel", channelOf(ctx));
    try rb.fieldString(a, f, "platform", platformTag());
    try rb.fieldString(a, f, "repo", repo);
    const releases_url = try std.fmt.allocPrint(a, "https://github.com/{s}/releases", .{repo});
    defer a.free(releases_url);
    try rb.fieldString(a, f, "releases_url", releases_url);
}

fn jobJsonAlloc(a: Allocator, rb: *shared.json_raw.RawBuilder, j: *const Job) !void {
    var f = true;
    try rb.appendRaw(a, "{");
    try rb.fieldString(a, &f, "id", j.id);
    try rb.fieldString(a, &f, "status", j.status);
    try rb.fieldString(a, &f, "target_version", j.target_version);
    try rb.fieldString(a, &f, "asset_name", j.asset_name);
    try rb.fieldInt(a, &f, "downloaded_bytes", j.downloaded_bytes);
    try rb.fieldInt(a, &f, "total_bytes", j.total_bytes);
    var num: [64]u8 = undefined;
    const p = if (std.math.isFinite(j.progress)) std.math.clamp(j.progress, 0, 1) else 0;
    try rb.fieldRaw(a, &f, "progress", std.fmt.bufPrint(&num, "{d}", .{p}) catch "0");
    try rb.fieldBool(a, &f, "sha256_verified", j.sha256_verified);
    try rb.fieldString(a, &f, "downloaded_path", j.downloaded_path);
    try rb.fieldString(a, &f, "installed_path", j.installed_path);
    try rb.fieldBool(a, &f, "can_restart", j.can_restart);
    try rb.fieldBool(a, &f, "manual_install_required", j.manual_install_required);
    try rb.fieldString(a, &f, "message", j.message);
    try rb.fieldString(a, &f, "error", j.err);
    try rb.fieldString(a, &f, "started_at", j.started_at);
    try rb.fieldString(a, &f, "finished_at", j.finished_at);
    try rb.appendRaw(a, "}");
}

/// The full UpdaterStatusState JSON: the last check and the current job.
pub fn statusJsonAlloc(a: Allocator, ctx: Ctx) ![]u8 {
    g_mu.lockUncancelable(io());
    defer g_mu.unlock(io());
    return statusJsonLocked(a, ctx);
}

fn statusJsonLocked(a: Allocator, ctx: Ctx) ![]u8 {
    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    try rb.appendRaw(a, "{\"check\":");
    if (g_check) |c| {
        try rb.appendRaw(a, c);
    } else {
        const d = try defaultCheckJsonAlloc(a, ctx);
        defer a.free(d);
        try rb.appendRaw(a, d);
    }
    try rb.appendRaw(a, ",\"job\":");
    try jobJsonAlloc(a, &rb, &g_job);
    try rb.appendRaw(a, "}");
    return rb.buf.toOwnedSlice(a);
}

const str = @import("shared").fields.string;

fn int(obj: std.json.ObjectMap, key: []const u8) i64 {
    const v = obj.get(key) orelse return 0;
    return if (v == .integer) v.integer else 0;
}

// -- version -----------------------------------------------------------------

/// A parsed X.Y.Z[-pre] version (Go semver in internal/updater/version.go).
const Semver = struct { major: u64 = 0, minor: u64 = 0, patch: u64 = 0, pre: []const u8 = "" };

fn isVerChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '.' or c == '-';
}

fn digitsEnd(s: []const u8, from: usize) usize {
    var j = from;
    while (j < s.len and std.ascii.isDigit(s[j])) j += 1;
    return j;
}

/// Go parseSemver: the first "X.Y[.Z][-pre][+build]" match anywhere in the text,
/// so "v0.2.0", "release-v1.3.4-beta.1" and "v1.2" all parse. Null when none.
fn parseSemver(raw: []const u8) ?Semver {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (!std.ascii.isDigit(s[i])) continue;
        const maj_end = digitsEnd(s, i);
        if (maj_end + 1 >= s.len or s[maj_end] != '.' or !std.ascii.isDigit(s[maj_end + 1])) continue;
        const min_end = digitsEnd(s, maj_end + 1);
        var out: Semver = .{
            .major = std.fmt.parseInt(u64, s[i..maj_end], 10) catch return null,
            .minor = std.fmt.parseInt(u64, s[maj_end + 1 .. min_end], 10) catch return null,
        };
        var j = min_end;
        if (j + 1 < s.len and s[j] == '.' and std.ascii.isDigit(s[j + 1])) {
            const pat_end = digitsEnd(s, j + 1);
            out.patch = std.fmt.parseInt(u64, s[j + 1 .. pat_end], 10) catch return null;
            j = pat_end;
        }
        if (j + 1 < s.len and s[j] == '-' and isVerChar(s[j + 1])) {
            var k = j + 1;
            while (k < s.len and isVerChar(s[k])) k += 1;
            out.pre = s[j + 1 .. k];
        }
        return out;
    }
    return null;
}

/// Go NormalizeVersion: "X.Y.Z" or "X.Y.Z-pre"; "" when the text has no version.
fn normalizeVersionAlloc(a: Allocator, raw: []const u8) ![]const u8 {
    const v = parseSemver(raw) orelse return "";
    if (v.pre.len == 0) return std.fmt.allocPrint(a, "{d}.{d}.{d}", .{ v.major, v.minor, v.patch });
    return std.fmt.allocPrint(a, "{d}.{d}.{d}-{s}", .{ v.major, v.minor, v.patch, v.pre });
}

/// Go CompareVersions: -1, 0 or 1. An invalid version compares equal. A stable
/// release is newer than a prerelease of the same X.Y.Z.
fn compareVersions(a_raw: []const u8, b_raw: []const u8) i8 {
    const a = parseSemver(a_raw) orelse return 0;
    const b = parseSemver(b_raw) orelse return 0;
    inline for (.{ "major", "minor", "patch" }) |field| {
        if (@field(a, field) != @field(b, field)) return if (@field(a, field) < @field(b, field)) -1 else 1;
    }
    if (std.mem.eql(u8, a.pre, b.pre)) return 0;
    if (a.pre.len == 0) return 1;
    if (b.pre.len == 0) return -1;
    return comparePrerelease(a.pre, b.pre);
}

/// SemVer 2.0.0 §11.4: dot-separated identifiers; numbers sort before text.
fn comparePrerelease(a: []const u8, b: []const u8) i8 {
    var ia = std.mem.splitScalar(u8, a, '.');
    var ib = std.mem.splitScalar(u8, b, '.');
    while (true) {
        const pa = ia.next();
        const pb = ib.next();
        if (pa == null and pb == null) return 0;
        if (pa == null) return -1;
        if (pb == null) return 1;
        if (std.mem.eql(u8, pa.?, pb.?)) continue;
        const na = std.fmt.parseInt(i64, pa.?, 10) catch null;
        const nb = std.fmt.parseInt(i64, pb.?, 10) catch null;
        if (na != null and nb != null) return if (na.? < nb.?) -1 else 1;
        if (na != null) return -1;
        if (nb != null) return 1;
        return if (std.mem.order(u8, pa.?, pb.?) == .lt) -1 else 1;
    }
}

/// Go IsNewerVersion(current, latest).
pub fn isNewer(latest: []const u8, current: []const u8) bool {
    return compareVersions(current, latest) < 0;
}

// -- check -------------------------------------------------------------------

const gh_headers = [_]http.HeaderKV{
    .{ .name = "User-Agent", .value = "Kephal-Updater/0.2" },
    .{ .name = "Accept", .value = "application/vnd.github+json" },
};

/// Why the last check failed (check.error), as Go fetchGitHubReleases words it.
const CheckFailure = struct {
    buf: [256]u8 = undefined,
    len: usize = 0,

    fn set(self: *CheckFailure, comptime fmt: []const u8, args: anytype) error{UpdateCheckFailed} {
        self.len = if (std.fmt.bufPrint(&self.buf, fmt, args)) |s| s.len else |_| self.buf.len;
        return error.UpdateCheckFailed;
    }

    fn text(self: *const CheckFailure) []const u8 {
        return self.buf[0..self.len];
    }
};

const CheckOutcome = struct {
    /// "available", "up_to_date" or "no_releases".
    status: []const u8,
    update_available: bool = false,
    /// The "latest" object JSON, owned by gpa. Null when no release matched.
    latest: ?[]u8 = null,
    release: ?Release = null,
};

fn releaseJson(ar: Allocator, url: []const u8, fail: *CheckFailure) !?std.json.Value {
    const resp = http.fetch(ar, .{ .url = url, .headers = &gh_headers, .timeout_ms = 15_000, .max_body_bytes = 8 << 20 }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail.set("failed to reach GitHub Releases: {t}", .{err}),
    };
    if (resp.status == 404) return null;
    if (resp.status == 403 or resp.status == 429) return fail.set("GitHub API rate limit exceeded (HTTP {d})", .{resp.status});
    if (resp.status < 200 or resp.status >= 300) return fail.set("GitHub Releases returned HTTP {d}", .{resp.status});
    return std.json.parseFromSliceLeaky(std.json.Value, ar, resp.body, .{}) catch return fail.set("parse GitHub Releases JSON: invalid JSON", .{});
}

/// A commit ID has no semantic ordering. Only offer a versioned release to
/// a nightly installation if it was published after that exact nightly.
fn newerThanNightly(ar: Allocator, base: []const u8, repo: []const u8, current: []const u8, candidate: std.json.ObjectMap, fail: *CheckFailure) !bool {
    if (current.len < 7 or current.len > 40 or std.mem.indexOfNone(u8, current, "0123456789abcdef") != null) return false;
    const published = str(candidate, "published_at");
    if (published.len == 0) return false;
    const url = try std.fmt.allocPrint(ar, "{s}/repos/{s}/releases/tags/nightly-{s}", .{ base, repo, current });
    const entry = (try releaseJson(ar, url, fail)) orelse return false;
    if (entry != .object or flag(entry.object, "draft") or !flag(entry.object, "prerelease")) return false;
    // GitHub returns both timestamps in the same UTC ISO 8601 format.
    const installed = str(entry.object, "published_at");
    return installed.len != 0 and std.mem.order(u8, published, installed) == .gt;
}

const releases_per_page = 100;
const releases_path = std.fmt.comptimePrint("/releases?per_page={d}&page=", .{releases_per_page});

/// GitHub returns releases by date. A maintenance release can precede a higher
/// version on another page, and an entire page can consist of nightlies.
fn runCheck(a: Allocator, base_url: []const u8, repo: []const u8, ctx: Ctx, include_prerelease: bool, fail: *CheckFailure) !CheckOutcome {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const target = if (repo.len > 0) repo else default_repo;
    const best = blk: {
        var highest: ?Best = null;
        var page: usize = 1;
        while (true) : (page += 1) {
            var scratch = std.heap.ArenaAllocator.init(a);
            defer scratch.deinit();
            const tmp = scratch.allocator();
            const url = try std.fmt.allocPrint(tmp, "{s}/repos/{s}" ++ releases_path ++ "{d}", .{ base_url, target, page });
            const parsed = (try releaseJson(tmp, url, fail)) orelse return fail.set("GitHub repository {s} was not found (HTTP 404)", .{target});
            if (parsed != .array) return fail.set("parse GitHub Releases JSON: expected an array", .{});
            if (try selectBestRelease(tmp, parsed.array.items, include_prerelease)) |found| {
                if (highest == null or isNewer(found.version, highest.?.version)) {
                    // Keep only the best page alive for asset and checksum selection.
                    std.mem.swap(std.heap.ArenaAllocator, &arena, &scratch);
                    highest = found;
                }
            }
            if (parsed.array.items.len < releases_per_page) break;
        }
        break :blk highest orelse return .{ .status = "no_releases" };
    };
    const rel = best.obj;

    var list: std.ArrayList(asset.Asset) = .empty;
    if (rel.get("assets")) |v| {
        if (v == .array) for (v.array.items) |item| {
            if (item != .object) continue;
            try list.append(ar, .{
                .name = str(item.object, "name"),
                .url = str(item.object, "browser_download_url"),
                .size = int(item.object, "size"),
                .digest = str(item.object, "digest"),
            });
        };
    }

    var sha_buf: [64]u8 = undefined;
    var sha: []const u8 = "";
    var picked: ?asset.Asset = null;
    if (asset.select(list.items, os_name, arch_name, isDev(ctx.self_exe))) |sel| {
        picked = list.items[sel.index];
        if (sel.has_sha256) {
            sha_buf = sel.sha256;
            sha = &sha_buf;
        } else if (sel.checksum_url.len > 0) {
            if (fetchChecksum(ar, sel.checksum_url, list.items[sel.index].name)) |h| {
                sha_buf = h;
                sha = &sha_buf;
            }
        }
    }

    const newer = isNewer(best.version, ctx.version) or try newerThanNightly(ar, base_url, target, ctx.version, rel, fail);
    const release = try Release.make(best.version, if (picked) |p| p.name else "", if (picked) |p| p.url else "", if (picked) |p| p.size else 0, sha);
    errdefer release.deinit();
    const latest = try latestJsonAlloc(ar, target, rel, best.version, if (picked) |p| AssetJson{ .item = p, .sha256 = sha } else null);
    return .{ .status = if (newer) "available" else "up_to_date", .update_available = newer, .latest = latest, .release = release };
}

const Best = struct { obj: std.json.ObjectMap, version: []const u8 };

/// Go selectBestRelease: the highest version among non-draft releases. A
/// prerelease counts only when include_prerelease is set. The version comes from
/// tag_name, else from name; a release with neither is skipped.
fn selectBestRelease(ar: Allocator, items: []const std.json.Value, include_prerelease: bool) !?Best {
    var best: ?Best = null;
    for (items) |item| {
        if (item != .object) continue;
        const o = item.object;
        if (flag(o, "draft")) continue;
        if (flag(o, "prerelease") and !include_prerelease) continue;
        var ver = try normalizeVersionAlloc(ar, str(o, "tag_name"));
        if (ver.len == 0) ver = try normalizeVersionAlloc(ar, str(o, "name"));
        if (ver.len == 0) continue;
        if (best == null or compareVersions(best.?.version, ver) < 0) best = .{ .obj = o, .version = ver };
    }
    return best;
}

fn flag(o: std.json.ObjectMap, key: []const u8) bool {
    const v = o.get(key) orelse return false;
    return v == .bool and v.bool;
}

const AssetJson = struct { item: asset.Asset, sha256: []const u8 };

/// The "latest" object (Go buildReleaseInfo). Owned by gpa.
fn latestJsonAlloc(a: Allocator, repo: []const u8, rel: std.json.ObjectMap, version: []const u8, picked: ?AssetJson) ![]u8 {
    var rb: shared.json_raw.RawBuilder = .{};
    defer rb.deinit(a);
    var lf = true;
    const tag = std.mem.trim(u8, str(rel, "tag_name"), " \t\r\n");
    const name = std.mem.trim(u8, str(rel, "name"), " \t\r\n");
    var html_url = std.mem.trim(u8, str(rel, "html_url"), " \t\r\n");
    if (html_url.len == 0) html_url = try std.fmt.allocPrint(a, "https://github.com/{s}/releases", .{repo});
    try rb.appendRaw(a, "{");
    try rb.fieldString(a, &lf, "tag_name", tag);
    try rb.fieldString(a, &lf, "version", version);
    try rb.fieldString(a, &lf, "name", if (name.len > 0) name else tag);
    try rb.fieldString(a, &lf, "body", std.mem.trim(u8, str(rel, "body"), " \t\r\n"));
    try rb.fieldString(a, &lf, "html_url", html_url);
    try rb.fieldString(a, &lf, "published_at", std.mem.trim(u8, str(rel, "published_at"), " \t\r\n"));
    try rb.fieldBool(a, &lf, "prerelease", flag(rel, "prerelease"));
    if (picked) |p| {
        try rb.appendRaw(a, ",\"asset\":{");
        var af = true;
        try rb.fieldString(a, &af, "name", p.item.name);
        try rb.fieldString(a, &af, "download_url", p.item.url);
        try rb.fieldInt(a, &af, "size", p.item.size);
        if (p.sha256.len > 0) try rb.fieldString(a, &af, "sha256", p.sha256);
        try rb.appendRaw(a, "}");
    }
    try rb.appendRaw(a, "}");
    return gpa.dupe(u8, rb.bytes());
}

/// The "check" object. "latest" is raw JSON from latestJsonAlloc. Owned by gpa.
fn checkJsonAlloc(a: Allocator, ctx: Ctx, repo: []const u8, status: []const u8, update_available: bool, include_prerelease: bool, latest: ?[]const u8, err_text: []const u8) ![]u8 {
    var rb: shared.json_raw.RawBuilder = .{};
    defer rb.deinit(a);
    var f = true;
    try rb.appendRaw(a, "{");
    try checkHeader(a, &rb, &f, status, ctx, repo);
    try rb.fieldBool(a, &f, "include_prerelease", include_prerelease);
    try rb.fieldBool(a, &f, "update_available", update_available);
    const now = try nowIsoAlloc(a);
    defer a.free(now);
    try rb.fieldString(a, &f, "checked_at", now);
    if (err_text.len > 0) try rb.fieldString(a, &f, "error", err_text);
    if (latest) |l| {
        try rb.appendRaw(a, ",\"latest\":");
        try rb.appendRaw(a, l);
    }
    try rb.appendRaw(a, "}");
    return gpa.dupe(u8, rb.bytes());
}

/// Reads the SHA-256 for "asset_name" from a checksum asset. Null on any failure.
fn fetchChecksum(a: Allocator, url: []const u8, asset_name: []const u8) ?[64]u8 {
    const resp = http.fetch(a, .{
        .url = url,
        .headers = &.{
            .{ .name = "User-Agent", .value = "Kephal-Updater/0.2" },
            .{ .name = "Accept", .value = "text/plain, application/octet-stream" },
        },
        .timeout_ms = 8_000,
        .max_body_bytes = 1 << 20,
    }) catch return null;
    defer resp.deinit(a);
    if (resp.status < 200 or resp.status >= 300) return null;
    return asset.parseChecksumText(resp.body, asset_name);
}

/// Runs a check and stores the result for "updater.status" and "updater.download".
/// A failed check stores status "error" with the reason and keeps the last known
/// release, as Go Manager.Check does; it is not an RPC error.
fn checkAndStore(a: Allocator, ctx: Ctx, include_prerelease: bool) !void {
    var fail: CheckFailure = .{};
    const out = runCheck(a, api_base, default_repo, ctx, include_prerelease, &fail) catch |err| switch (err) {
        error.UpdateCheckFailed => {
            std.log.warn("updater: check failed: {s}", .{fail.text()});
            g_mu.lockUncancelable(io());
            defer g_mu.unlock(io());
            const json = try checkJsonAlloc(a, ctx, default_repo, "error", g_update_available, include_prerelease, g_latest, fail.text());
            if (g_check) |old| gpa.free(old);
            g_check = json;
            return;
        },
        else => return err,
    };
    errdefer if (out.latest) |l| gpa.free(l);
    errdefer if (out.release) |r| r.deinit();
    const json = try checkJsonAlloc(a, ctx, default_repo, out.status, out.update_available, include_prerelease, out.latest, "");
    g_mu.lockUncancelable(io());
    defer g_mu.unlock(io());
    if (g_check) |old| gpa.free(old);
    g_check = json;
    if (g_latest) |old| gpa.free(old);
    g_latest = out.latest;
    g_update_available = out.update_available;
    if (g_release) |old| old.deinit();
    g_release = out.release;
}

/// Go: include prereleases when the setting is on or the build is a dev build;
/// an explicit IncludePrerelease param wins.
fn includePrerelease(ctx: Ctx, override: ?bool) bool {
    return override orelse (ctx.include_prerelease or isDev(ctx.self_exe));
}

/// Reads settings.updater.include_prerelease. The settings JSON may be wrapped in {"settings":…}.
pub fn includePrereleaseFromSettings(a: Allocator, settings_json: []const u8) bool {
    const parsed = std.json.parseFromSlice(std.json.Value, a, settings_json, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const s = parsed.value.object.get("settings") orelse parsed.value;
    if (s != .object) return false;
    const u = s.object.get("updater") orelse return false;
    if (u != .object) return false;
    return flag(u.object, "include_prerelease");
}

// -- download job ------------------------------------------------------------

const JobArgs = struct {
    seq: u64,
    release: Release,
    dest_dir: []u8,
    self_exe: []u8,

    fn deinit(self: *JobArgs) void {
        self.release.deinit();
        gpa.free(self.dest_dir);
        gpa.free(self.self_exe);
        gpa.destroy(self);
    }
};

/// Keeps a readable failure text for job.error.
const Failure = struct {
    buf: [512]u8 = undefined,
    len: usize = 0,

    fn set(self: *Failure, comptime fmt: []const u8, args: anytype) error{UpdateJobFailed} {
        self.len = if (std.fmt.bufPrint(&self.buf, fmt, args)) |s| s.len else |_| self.buf.len;
        return error.UpdateJobFailed;
    }

    fn text(self: *const Failure) []const u8 {
        return self.buf[0..self.len];
    }
};

fn startDownloadAlloc(a: Allocator, ctx: Ctx, version: []const u8) ![]u8 {
    if (try activeStatusAlloc(a, ctx)) |s| return s;
    const want = std.mem.trim(u8, version, " \tvV");
    if (!try haveRelease(want)) try checkAndStore(a, ctx, includePrerelease(ctx, null));

    g_mu.lockUncancelable(io());
    defer g_mu.unlock(io());
    if (isActive(g_job.status)) return statusJsonLocked(a, ctx);
    const rel = g_release orelse return error.UpdateNoRelease;
    if (rel.url.len == 0) return error.UpdateNoAsset;
    if (ctx.data_dir.len == 0 or std.mem.eql(u8, ctx.data_dir, ":memory:")) return error.UpdateDirUnavailable;

    const args = try gpa.create(JobArgs);
    errdefer gpa.destroy(args);
    g_seq += 1;
    args.* = .{
        .seq = g_seq,
        .release = try rel.dupe(),
        .dest_dir = try updatesDirAlloc(ctx.data_dir, rel.version),
        .self_exe = try gpa.dupe(u8, ctx.self_exe),
    };

    g_job.clear();
    var id_buf: [32]u8 = undefined;
    Job.set(&g_job.id, std.fmt.bufPrint(&id_buf, "update-{d}", .{g_seq}) catch "update");
    g_job.status = "downloading";
    Job.set(&g_job.target_version, rel.version);
    Job.set(&g_job.asset_name, rel.asset_name);
    g_job.total_bytes = rel.size;
    if (nowIsoAlloc(a)) |now| {
        defer a.free(now);
        Job.set(&g_job.started_at, now);
    } else |_| {}
    var msg: [256]u8 = undefined;
    Job.set(&g_job.message, std.fmt.bufPrint(&msg, "Downloading {s}...", .{rel.asset_name}) catch "Downloading...");

    g_cancel.store(false, .release);
    g_running.store(true, .release);
    const th = std.Thread.spawn(.{}, runJob, .{args}) catch |err| {
        g_running.store(false, .release);
        g_job.status = "failed";
        Job.set(&g_job.err, @errorName(err));
        args.deinit();
        return statusJsonLocked(a, ctx);
    };
    th.detach();
    return statusJsonLocked(a, ctx);
}

fn activeStatusAlloc(a: Allocator, ctx: Ctx) !?[]u8 {
    g_mu.lockUncancelable(io());
    defer g_mu.unlock(io());
    if (!isActive(g_job.status)) return null;
    return try statusJsonLocked(a, ctx);
}

/// True when the cached check has a release that matches "want" (or any release when empty).
fn haveRelease(want: []const u8) !bool {
    g_mu.lockUncancelable(io());
    defer g_mu.unlock(io());
    const rel = g_release orelse return false;
    return want.len == 0 or std.mem.eql(u8, want, rel.version);
}

/// "<data_dir>/updates/<version>" with unsafe characters replaced by "_".
fn updatesDirAlloc(data_dir: []const u8, version: []const u8) ![]u8 {
    var clean: [64]u8 = undefined;
    const n = @min(version.len, clean.len);
    for (version[0..n], 0..) |c, i| {
        clean[i] = if (std.ascii.isAlphanumeric(c) or c == '.' or c == '-' or c == '_') c else '_';
    }
    const name = if (n == 0) "latest" else clean[0..n];
    return std.fs.path.join(gpa, &.{ data_dir, "updates", name });
}

fn safeFileName(name: []const u8) ?[]const u8 {
    const base = std.mem.trim(u8, name, " \t\r\n");
    if (base.len == 0 or std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..")) return null;
    if (std.mem.indexOfAny(u8, base, "/\\:") != null) return null;
    return base;
}

fn validateUrl(raw: []const u8) bool {
    const u = std.Uri.parse(std.mem.trim(u8, raw, " \t")) catch return false;
    if (!std.ascii.eqlIgnoreCase(u.scheme, "https") and !std.ascii.eqlIgnoreCase(u.scheme, "http")) return false;
    const host = u.host orelse return false;
    return switch (host) {
        .raw => |s| s.len > 0,
        .percent_encoded => |s| s.len > 0,
    };
}

/// Changes the job only while it is still job "seq".
fn updateJob(seq: u64, ctx: anytype, comptime mutate: anytype) void {
    g_mu.lockUncancelable(io());
    defer g_mu.unlock(io());
    if (g_seq != seq) return;
    mutate(&g_job, ctx);
}

fn runJob(args: *JobArgs) void {
    defer {
        args.deinit();
        g_running.store(false, .release);
    }
    var fail: Failure = .{};
    const done = downloadAndInstall(args, &fail) catch |err| {
        const cancelled = g_cancel.load(.acquire);
        const msg = if (err == error.UpdateJobFailed) fail.text() else @errorName(err);
        updateJob(args.seq, .{ cancelled, msg }, struct {
            fn f(j: *Job, c: struct { bool, []const u8 }) void {
                stampFinished(j);
                if (c[0]) {
                    j.status = "cancelled";
                    Job.set(&j.err, "");
                    Job.set(&j.message, "Update cancelled");
                } else {
                    j.status = "failed";
                    Job.set(&j.err, c[1]);
                    Job.set(&j.message, "");
                }
            }
        }.f);
        return;
    };
    updateJob(args.seq, done, struct {
        fn f(j: *Job, d: Installed) void {
            stampFinished(j);
            Job.set(&j.downloaded_path, d.path());
            Job.set(&j.installed_path, d.installedPath());
            Job.set(&j.message, d.message());
            Job.set(&j.err, "");
            j.sha256_verified = d.verified;
            j.can_restart = d.can_restart;
            j.manual_install_required = !d.can_restart;
            j.progress = 1;
            j.status = if (d.can_restart) "ready_to_restart" else "downloaded";
        }
    }.f);
}

fn stampFinished(j: *Job) void {
    const now = nowIsoAlloc(gpa) catch return;
    defer gpa.free(now);
    Job.set(&j.finished_at, now);
}

const Installed = struct {
    path_buf: [std.fs.max_path_bytes]u8 = undefined,
    path_len: usize = 0,
    dir_buf: [std.fs.max_path_bytes]u8 = undefined,
    dir_len: usize = 0,
    msg_buf: [384]u8 = undefined,
    msg_len: usize = 0,
    verified: bool = false,
    can_restart: bool = false,

    fn message(self: *const Installed) []const u8 {
        return self.msg_buf[0..self.msg_len];
    }

    fn path(self: *const Installed) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    fn installedPath(self: *const Installed) []const u8 {
        return self.dir_buf[0..self.dir_len];
    }
};

fn setStatus(seq: u64, comptime status: []const u8, comptime msg: []const u8) void {
    updateJob(seq, {}, struct {
        fn f(j: *Job, _: void) void {
            j.status = status;
            j.progress = 1;
            Job.set(&j.message, msg);
        }
    }.f);
}

fn downloadAndInstall(args: *JobArgs, fail: *Failure) !Installed {
    const rel = args.release;
    if (!validateUrl(rel.url)) return fail.set("invalid asset URL: {s}", .{rel.url});
    const file_name = safeFileName(rel.asset_name) orelse return fail.set("invalid release asset name {s}", .{rel.asset_name});
    std.Io.Dir.cwd().createDirPath(io(), args.dest_dir) catch |err| return fail.set("prepare update directory: {s}", .{@errorName(err)});

    var out: Installed = .{};
    const dest = std.fmt.bufPrint(&out.path_buf, "{s}{c}{s}", .{ args.dest_dir, std.fs.path.sep, file_name }) catch return fail.set("update path too long", .{});
    out.path_len = dest.len;

    // Reuse an earlier download when its size and SHA-256 still match.
    if (cachedFileOk(dest, rel.size, rel.sha256)) |verified| {
        out.verified = verified;
    } else {
        out.verified = try download(args, dest, fail);
    }
    if (g_cancel.load(.acquire)) return error.Cancelled;

    setStatus(args.seq, "installing", "Preparing update...");
    applyDownloaded(&out, rel, args.self_exe);
    return out;
}

/// Some(verified) when "path" can be reused, null when it must be downloaded.
fn cachedFileOk(path: []const u8, size: i64, sha: []const u8) ?bool {
    const st = std.Io.Dir.cwd().statFile(io(), path, .{}) catch return null;
    if (st.kind != .file or st.size == 0) return null;
    if (size > 0 and st.size != @as(u64, @intCast(size))) return null;
    if (sha.len > 0) {
        const got = fileSha256(path) catch return null;
        if (!std.ascii.eqlIgnoreCase(&got, sha)) return null;
        return true;
    }
    return if (size > 0) false else null;
}

fn fileSha256(path: []const u8) ![64]u8 {
    const f = try std.Io.Dir.cwd().openFile(io(), path, .{});
    defer f.close(io());
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = f.readStreaming(io(), &.{&buf}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        h.update(buf[0..n]);
    }
    return hexDigest(&h);
}

fn hexDigest(h: *std.crypto.hash.sha2.Sha256) [64]u8 {
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

const Sink = struct {
    file: std.Io.File,
    hasher: std.crypto.hash.sha2.Sha256 = .init(.{}),
    written: i64 = 0,
    reported: i64 = 0,
    total: i64,
    seq: u64,
    write_failed: bool = false,

    fn onChunk(ctx: *anyopaque, chunk: []const u8) bool {
        const self: *Sink = @ptrCast(@alignCast(ctx));
        if (g_cancel.load(.acquire)) return false;
        self.file.writeStreamingAll(io(), chunk) catch {
            self.write_failed = true;
            return false;
        };
        self.hasher.update(chunk);
        self.written += @intCast(chunk.len);
        if (self.written - self.reported >= progress_stride) {
            self.reported = self.written;
            reportProgress(self.seq, self.written, self.total);
        }
        return true;
    }
};

fn reportProgress(seq: u64, written: i64, total: i64) void {
    updateJob(seq, .{ written, total }, struct {
        fn f(j: *Job, c: struct { i64, i64 }) void {
            j.downloaded_bytes = c[0];
            j.total_bytes = if (c[1] > 0) c[1] else c[0];
            j.progress = if (c[1] > 0) @min(1.0, @as(f64, @floatFromInt(c[0])) / @as(f64, @floatFromInt(c[1]))) else 0;
        }
    }.f);
}

/// Streams the asset to "<dest>.part", checks the SHA-256 and renames the
/// file to "dest". Returns true when a published SHA-256 matched.
fn download(args: *JobArgs, dest: []const u8, fail: *Failure) !bool {
    const rel = args.release;
    var part_buf: [std.fs.max_path_bytes]u8 = undefined;
    const part = std.fmt.bufPrint(&part_buf, "{s}.part", .{dest}) catch return fail.set("update path too long", .{});
    const cwd = std.Io.Dir.cwd();
    const file = cwd.createFile(io(), part, .{}) catch |err| return fail.set("create temp download file: {s}", .{@errorName(err)});
    var keep = false;
    defer if (!keep) cwd.deleteFile(io(), part) catch {};
    var closed = false;
    defer if (!closed) file.close(io());

    var sink: Sink = .{ .file = file, .total = rel.size, .seq = args.seq };
    const status = http.fetchStream(gpa, .{
        .url = rel.url,
        .headers = &.{
            .{ .name = "User-Agent", .value = "Kephal-Updater/0.2" },
            .{ .name = "Accept", .value = "application/octet-stream" },
        },
        .timeout_ms = download_timeout_ms,
    }, .{ .ctx = &sink, .on_chunk = Sink.onChunk }) catch |err| {
        if (g_cancel.load(.acquire)) return error.Cancelled;
        if (sink.write_failed) return fail.set("write download file failed", .{});
        return fail.set("download failed: {s}", .{@errorName(err)});
    };
    if (g_cancel.load(.acquire)) return error.Cancelled;
    if (sink.write_failed) return fail.set("write download file failed", .{});
    if (status < 200 or status >= 300) return fail.set("download returned HTTP {d}", .{status});
    file.sync(io()) catch {};
    file.close(io());
    closed = true;
    reportProgress(args.seq, sink.written, if (rel.size > 0) rel.size else sink.written);

    setStatus(args.seq, "verifying", "Verifying downloaded package...");
    var verified = false;
    if (rel.sha256.len > 0) {
        const got = hexDigest(&sink.hasher);
        if (!std.ascii.eqlIgnoreCase(&got, rel.sha256)) {
            return fail.set("SHA-256 mismatch for {s} (got {s}, expected {s})", .{ rel.asset_name, got[0..12], rel.sha256[0..@min(12, rel.sha256.len)] });
        }
        verified = true;
    }
    std.Io.Dir.rename(cwd, part, cwd, dest, io()) catch |err| return fail.set("finalize downloaded file: {s}", .{@errorName(err)});
    keep = true;
    return verified;
}

// -- install -----------------------------------------------------------------

/// Decides how the downloaded package installs on this platform.
fn applyDownloaded(out: *Installed, rel: Release, self_exe: []const u8) void {
    const name = rel.asset_name;
    if (builtin.os.tag == .windows and std.ascii.endsWithIgnoreCase(name, ".exe") and std.ascii.findIgnoreCase(name, "setup") != null) {
        out.can_restart = true;
        out.dir_len = windowsInstallDir(&out.dir_buf, self_exe).len;
        out.msg_len = if (std.fmt.bufPrint(&out.msg_buf, "v{s} installer ready. Restart Kephal to apply the update.", .{rel.version})) |m| m.len else |_| 0;
        return;
    }
    const text = if (builtin.os.tag == .macos)
        std.fmt.bufPrint(&out.msg_buf, "Downloaded {s}. Open the disk image and drag Kephal.app into Applications to finish updating.", .{name})
    else
        std.fmt.bufPrint(&out.msg_buf, "Downloaded {s}. Open the package to install v{s}.", .{ name, rel.version });
    out.msg_len = if (text) |m| m.len else |_| 0;
}

/// The directory of the running executable when Setup can write to it.
/// Empty for temporary or build-cache executables; Setup then picks its default.
fn windowsInstallDir(buf: []u8, self_exe: []const u8) []const u8 {
    const dir = std.fs.path.dirname(std.mem.trim(u8, self_exe, " ")) orelse return "";
    if (std.ascii.findIgnoreCase(dir, "zig-cache") != null or std.ascii.findIgnoreCase(dir, "\\temp\\") != null) return "";
    var probe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const probe = std.fmt.bufPrint(&probe_buf, "{s}{c}.kephal-update-probe", .{ dir, std.fs.path.sep }) catch return "";
    const f = std.Io.Dir.cwd().createFile(io(), probe, .{}) catch return "";
    f.close(io());
    std.Io.Dir.cwd().deleteFile(io(), probe) catch {};
    if (dir.len > buf.len) return "";
    @memcpy(buf[0..dir.len], dir);
    return buf[0..dir.len];
}

/// Opens the downloaded package with the desktop handler, or shows it in its folder.
fn openPath(path: []const u8, reveal: bool) !void {
    switch (builtin.os.tag) {
        .macos => if (reveal) try launcher(&.{ "open", "-R", path }) else try launcher(&.{ "open", path }),
        .windows => {
            if (reveal) {
                var buf: [std.fs.max_path_bytes + 16]u8 = undefined;
                try launcher(&.{ "explorer.exe", try std.fmt.bufPrint(&buf, "/select,{s}", .{path}) });
            } else try launcher(&.{ "rundll32.exe", "url.dll,FileProtocolHandler", path });
        },
        else => try launcher(&.{ "xdg-open", if (reveal) (std.fs.path.dirname(path) orelse path) else path }),
    }
}

/// Starts the Windows Setup. Interactive mode on purpose: silent mode
/// refuses to run while Kephal runs, and interactive mode waits for it.
fn launchInstaller(setup_path: []const u8, install_dir: []const u8) !void {
    if (install_dir.len > 0) return launcher(&.{ setup_path, "-dir", install_dir });
    return launcher(&.{setup_path});
}

fn spawnDetached(argv: []const []const u8) anyerror!void {
    const child = try std.process.spawn(@import("../workspace/workspace.zig").sharedProcIo(), .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    // Reap the child in the background, so no zombie stays.
    const th = std.Thread.spawn(.{}, reap, .{child}) catch return;
    th.detach();
}

fn reap(child: std.process.Child) void {
    var c = child;
    _ = c.wait(io()) catch {};
}

const Snapshot = struct {
    path: [std.fs.max_path_bytes]u8 = undefined,
    path_len: usize = 0,
    dir: [std.fs.max_path_bytes]u8 = undefined,
    dir_len: usize = 0,
    can_restart: bool = false,
};

fn snapshotDownloaded() ?Snapshot {
    g_mu.lockUncancelable(io());
    defer g_mu.unlock(io());
    const p = std.mem.trim(u8, g_job.downloaded_path, " ");
    if (p.len == 0 or isActive(g_job.status)) return null;
    var s: Snapshot = .{ .can_restart = g_job.can_restart };
    if (p.len > s.path.len or g_job.installed_path.len > s.dir.len) return null;
    @memcpy(s.path[0..p.len], p);
    s.path_len = p.len;
    @memcpy(s.dir[0..g_job.installed_path.len], g_job.installed_path);
    s.dir_len = g_job.installed_path.len;
    return s;
}

// -- RPC ---------------------------------------------------------------------

const Params = struct {
    Force: bool = false,
    IncludePrerelease: ?bool = null,
    Version: []const u8 = "",
    Reveal: bool = false,
};

fn parseParams(a: Allocator, params_json: []const u8) !std.json.Parsed(Params) {
    const body = std.mem.trim(u8, params_json, " \t\r\n");
    const src = if (body.len == 0 or std.mem.eql(u8, body, "null")) "{}" else body;
    return std.json.parseFromSlice(Params, a, src, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch error.InvalidParams;
}

/// Handles one updater.* method. Runs without the core lock: network and
/// disk work happens here or in the job thread.
pub fn rpcAlloc(a: Allocator, method: []const u8, params_json: []const u8, ctx: Ctx) ![]u8 {
    const p = try parseParams(a, params_json);
    defer p.deinit();
    if (std.mem.eql(u8, method, "updater.check")) {
        try checkAndStore(a, ctx, includePrerelease(ctx, p.value.IncludePrerelease));
        return statusJsonAlloc(a, ctx);
    }
    if (std.mem.eql(u8, method, "updater.status")) return statusJsonAlloc(a, ctx);
    if (std.mem.eql(u8, method, "updater.download")) return startDownloadAlloc(a, ctx, p.value.Version);
    if (std.mem.eql(u8, method, "updater.cancel")) {
        g_cancel.store(true, .release);
        return statusJsonAlloc(a, ctx);
    }
    if (std.mem.eql(u8, method, "updater.open") or std.mem.eql(u8, method, "updater.open_downloaded")) {
        const s = snapshotDownloaded() orelse return error.UpdateNotDownloaded;
        try openPath(s.path[0..s.path_len], p.value.Reveal);
        return a.dupe(u8, "true");
    }
    if (std.mem.eql(u8, method, "updater.apply")) {
        const s = snapshotDownloaded() orelse return error.UpdateNotDownloaded;
        if (builtin.os.tag == .windows and s.can_restart) {
            try launchInstaller(s.path[0..s.path_len], s.dir[0..s.dir_len]);
        } else try openPath(s.path[0..s.path_len], false);
        return statusJsonAlloc(a, ctx);
    }
    return error.MethodNotFound;
}

fn nowIsoAlloc(a: Allocator) ![]u8 {
    const secs_i64 = std.Io.Clock.real.now(io()).toSeconds();
    const es = std.time.epoch.EpochSeconds{ .secs = if (secs_i64 > 0) @intCast(secs_i64) else 0 };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        yd.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
    });
}

/// Stops a running job and forgets all state (tests).
pub fn resetForTest() void {
    g_cancel.store(true, .release);
    var waited: usize = 0;
    while (g_running.load(.acquire) and waited < 400) : (waited += 1) {
        io().sleep(.fromMilliseconds(25), .awake) catch {};
    }
    g_mu.lockUncancelable(io());
    defer g_mu.unlock(io());
    if (g_check) |old| gpa.free(old);
    g_check = null;
    if (g_release) |old| old.deinit();
    g_release = null;
    if (g_latest) |old| gpa.free(old);
    g_latest = null;
    g_update_available = false;
    g_job.clear();
    g_cancel.store(false, .release);
}

// -- tests -------------------------------------------------------------------

test {
    _ = asset;
}

const t = std.testing;

test "UpdaterStatusState matches protocol/rpc-fixtures/updater_status.json schema" {
    const a = t.allocator;
    resetForTest();
    const s = try statusJsonAlloc(a, .{ .version = "0.2.0-zig" });
    defer a.free(s);
    const parsed = try shared.protocol.parse(shared.protocol.UpdaterStatusState, a, s);
    defer parsed.deinit();
    try t.expectEqualStrings("0.2.0-zig", parsed.value.check.current_version);
    try t.expectEqualStrings(default_repo, parsed.value.check.repo);
    try t.expectEqualStrings("idle", parsed.value.job.?.status);
}

test "isNewer compares versions as Go CompareVersions does" {
    try t.expect(isNewer("0.3.0", "0.2.0-zig"));
    try t.expect(isNewer("v1.0.0", "0.9.9"));
    try t.expect(!isNewer("0.1.9", "0.2.0"));
    try t.expect(!isNewer("0.2.0", "0.2.0"));
    // A stable release is newer than a prerelease of the same X.Y.Z.
    try t.expect(isNewer("0.2.0", "0.2.0-zig"));
    try t.expect(!isNewer("0.2.0-rc.1", "0.2.0"));
    // Prerelease identifiers: numbers compare as numbers and sort before text.
    try t.expect(isNewer("1.0.0-rc.10", "1.0.0-rc.2"));
    try t.expect(isNewer("1.0.0-rc.1", "1.0.0-1"));
    try t.expect(isNewer("1.0.0-alpha.1", "1.0.0-alpha"));
    // A version that does not parse compares equal.
    try t.expect(!isNewer("nightly", "0.1.0"));
    try t.expectEqual(@as(i8, 0), compareVersions("1.2", "v1.2.0+build.5"));

    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    try t.expectEqualStrings("1.3.4-beta.1", try normalizeVersionAlloc(ar, "release-v1.3.4-beta.1"));
    try t.expectEqualStrings("1.2.0", try normalizeVersionAlloc(ar, "v1.2"));
    try t.expectEqualStrings("", try normalizeVersionAlloc(ar, "Kephal"));
}

/// The full job, as the GUI reads it (gui/src/app/protocol.zig AppUpdateJob).
const TestState = struct {
    check: struct {
        status: []const u8 = "",
        latest: ?struct {
            version: []const u8 = "",
            asset: ?struct { name: []const u8 = "", download_url: []const u8 = "", sha256: []const u8 = "" } = null,
        } = null,
    } = .{},
    job: struct {
        status: []const u8 = "",
        downloaded_bytes: i64 = 0,
        progress: f64 = 0,
        sha256_verified: bool = false,
        downloaded_path: []const u8 = "",
        manual_install_required: bool = false,
        can_restart: bool = false,
        @"error": []const u8 = "",
    } = .{},
};

fn parseState(a: Allocator, body: []const u8) !std.json.Parsed(TestState) {
    return std.json.parseFromSlice(TestState, a, body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
}

/// Fake GitHub: a release list (a draft, a prerelease and a stable release with a
/// SHA256SUMS asset and the package), the checksum file and the package.
const FakeRelease = struct {
    port: u16 = 0,
    found: bool = true,
    nightly_page: bool = false,
    hotfix: []const u8 = "v9.8.1",
    /// A non-zero value makes the release list answer with this HTTP status.
    fail_status: u16 = 0,
    bad_sum: bool = false,
    dl_delay_ms: u64 = 0,
    dl_hits: usize = 0,
    payload: []const u8 = "",
    name_buf: [64]u8 = undefined,
    name_len: usize = 0,

    fn assetName(self: *const FakeRelease) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    fn init(self: *FakeRelease, payload: []const u8) void {
        self.payload = payload;
        const ext = if (builtin.os.tag == .macos) ".dmg" else ".tar.gz";
        self.name_len = (std.fmt.bufPrint(&self.name_buf, "kephal-{s}{s}", .{ platformTag(), ext }) catch unreachable).len;
    }

    fn handle(ctx: *anyopaque, req: http.HttpRequest, cfd: std.Io.net.Socket.Handle) void {
        const self: *FakeRelease = @ptrCast(@alignCast(ctx));
        const pa = std.heap.page_allocator;
        const releases = "/repos/" ++ default_repo ++ "/releases";
        if (std.mem.eql(u8, req.target, releases ++ "/tags/nightly-abc1234")) {
            return http.LoopbackServer.writeResponse(pa, cfd, 200, "application/json",
                \\{"prerelease":true,"published_at":"2026-11-01T00:00:00Z"}
            );
        }
        if (std.mem.eql(u8, req.target, releases ++ "/tags/nightly-1234abc")) {
            return http.LoopbackServer.writeResponse(pa, cfd, 200, "application/json",
                \\{"prerelease":true,"published_at":"2026-12-31T00:00:00Z"}
            );
        }
        const pages = "/repos/" ++ default_repo ++ releases_path;
        const first = std.mem.eql(u8, req.target, pages ++ "1");
        const second = std.mem.eql(u8, req.target, pages ++ "2");
        if (self.nightly_page and (first or second)) {
            const item = struct { tag_name: []const u8 = "nightly-abc1234", prerelease: bool = true }{};
            var entries: [releases_per_page]@TypeOf(item) = @splat(item);
            if (second) entries[0] = .{ .tag_name = self.hotfix, .prerelease = false };
            const body = std.json.Stringify.valueAlloc(pa, entries, .{}) catch return;
            defer pa.free(body);
            return http.LoopbackServer.writeResponse(pa, cfd, 200, "application/json", body);
        }
        if (first or (self.nightly_page and std.mem.eql(u8, req.target, pages ++ "3"))) {
            if (self.fail_status != 0) return http.LoopbackServer.writeResponse(pa, cfd, self.fail_status, "application/json", "{\"message\":\"boom\"}");
            if (!self.found) return http.LoopbackServer.writeResponse(pa, cfd, 200, "application/json", "[]");
            const ext = if (builtin.os.tag == .macos) ".dmg" else ".tar.gz";
            const body = std.fmt.allocPrint(pa,
                \\[{{"tag_name":"v11.0.0","name":"draft","draft":true,"prerelease":false,"assets":[]}},
                \\{{"tag_name":"v10.0.0-rc.2","name":"Kephal 10 RC","draft":false,"prerelease":true,"assets":[]}},
                \\{{"tag_name":"v9.9.9","name":"Kephal v9.9.9","body":"notes","html_url":"https://example.test/r","published_at":"2026-12-09T00:00:00Z","prerelease":false,"assets":[
                \\{{"name":"SHA256SUMS.txt","browser_download_url":"http://127.0.0.1:{d}/sums","size":10}},
                \\{{"name":"Kephal-Dev-{s}{s}","browser_download_url":"http://127.0.0.1:{d}/dev","size":1}},
                \\{{"name":"kephal-other-os-zz.zip","browser_download_url":"http://127.0.0.1:{d}/other","size":1}},
                \\{{"name":"{s}","browser_download_url":"http://127.0.0.1:{d}/dl","size":{d}}}]}},
                \\{{"tag_name":"","name":"Kephal v1.0.0","prerelease":false,"assets":[]}}]
            , .{ self.port, platformTag(), ext, self.port, self.port, self.assetName(), self.port, self.payload.len }) catch return;
            defer pa.free(body);
            return http.LoopbackServer.writeResponse(pa, cfd, 200, "application/json", body);
        }
        if (std.mem.eql(u8, req.target, "/sums")) {
            var h = std.crypto.hash.sha2.Sha256.init(.{});
            h.update(self.payload);
            if (self.bad_sum) h.update("x");
            const hex = hexDigest(&h);
            const body = std.fmt.allocPrint(pa, "{s}  other-file.zip\n{s}  {s}\n", .{ "0000000000000000000000000000000000000000000000000000000000000000", &hex, self.assetName() }) catch return;
            defer pa.free(body);
            return http.LoopbackServer.writeResponse(pa, cfd, 200, "text/plain", body);
        }
        if (std.mem.eql(u8, req.target, "/dl")) {
            self.dl_hits += 1;
            if (self.dl_delay_ms > 0) io().sleep(.fromMilliseconds(@intCast(self.dl_delay_ms)), .awake) catch {};
            return http.LoopbackServer.writeResponse(pa, cfd, 200, "application/octet-stream", self.payload);
        }
        http.LoopbackServer.writeResponse(pa, cfd, 404, "text/plain", "no");
    }
};

/// Records the last program "updater.open" and "updater.apply" start.
const Rec = struct {
    var argv0: [64]u8 = undefined;
    var argv0_len: usize = 0;
    var last: [std.fs.max_path_bytes]u8 = undefined;
    var last_len: usize = 0;
    var calls: usize = 0;

    fn launch(argv: []const []const u8) anyerror!void {
        calls += 1;
        argv0_len = @min(argv[0].len, argv0.len);
        @memcpy(argv0[0..argv0_len], argv[0][0..argv0_len]);
        const l = argv[argv.len - 1];
        last_len = l.len;
        @memcpy(last[0..l.len], l);
    }
};

/// Polls updater.status until the job leaves downloading/verifying/installing.
fn waitJobAlloc(a: Allocator, ctx: Ctx) ![]u8 {
    var i: usize = 0;
    while (i < 400) : (i += 1) {
        const body = try rpcAlloc(a, "updater.status", "{}", ctx);
        const st = try parseState(a, body);
        defer st.deinit();
        if (!isActive(st.value.job.status)) return body;
        a.free(body);
        io().sleep(.fromMilliseconds(25), .awake) catch {};
    }
    return error.Timeout;
}

const FakeEnv = struct {
    fake: FakeRelease = .{},
    srv: *http.LoopbackServer = undefined,
    base: []u8 = &.{},
    tmp: std.testing.TmpDir = undefined,
    data_dir: [:0]u8 = undefined,

    fn start(self: *FakeEnv, a: Allocator, payload: []const u8) !void {
        resetForTest();
        self.fake.init(payload);
        self.srv = try http.LoopbackServer.start(a, &self.fake, FakeRelease.handle);
        self.fake.port = self.srv.port;
        self.base = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{self.srv.port});
        api_base = self.base;
        launcher = Rec.launch;
        Rec.calls = 0;
        self.tmp = std.testing.tmpDir(.{});
        self.data_dir = try self.tmp.dir.realPathFileAlloc(t.io, ".", a);
    }

    fn stop(self: *FakeEnv, a: Allocator) void {
        resetForTest();
        api_base = github_api;
        launcher = spawnDetached;
        self.srv.stop();
        a.free(self.base);
        a.free(self.data_dir);
        self.tmp.cleanup();
    }

    fn ctx(self: *const FakeEnv) Ctx {
        return .{ .version = "0.2.0-zig", .data_dir = self.data_dir, .self_exe = "/tmp/kephal-zig" };
    }
};

fn testPayload(a: Allocator) ![]u8 {
    // Large enough for several progress reports.
    const p = try a.alloc(u8, 300 * 1024);
    for (p, 0..) |*b, i| b.* = @truncate(i *% 31);
    return p;
}

test "updater.check picks the platform asset and SHA256SUMS; download verifies, open and apply use the file" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = t.allocator;
    const payload = try testPayload(a);
    defer a.free(payload);
    var env: FakeEnv = .{};
    try env.start(a, payload);
    defer env.stop(a);

    // Wire through the real daemon dispatch.
    const Daemon = @import("../core/actor.zig").Daemon;
    const d = try Daemon.init(a, env.data_dir, "0.2.0-zig", "release:1", "/tmp/kephal-zig");
    defer d.deinit();

    const res = try d.dispatchRpc("updater.check", "", "{\"Force\":true}", false);
    defer res.deinit(a);
    const chk = try parseState(a, res.body);
    defer chk.deinit();
    try t.expectEqualStrings("available", chk.value.check.status);
    const got_asset = chk.value.check.latest.?.asset.?;
    try t.expectEqualStrings(env.fake.assetName(), got_asset.name);
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(payload);
    const want_sha = hexDigest(&h);
    try t.expectEqualStrings(&want_sha, got_asset.sha256);
    // The cached status still matches the protocol type.
    const st = try d.dispatchRpc("updater.status", "", "{}", false);
    defer st.deinit(a);
    const typed = try shared.protocol.parse(shared.protocol.UpdaterStatusState, a, st.body);
    defer typed.deinit();
    try t.expectEqualStrings("9.9.9", typed.value.check.latest.?.version);

    const started = try d.dispatchRpc("updater.download", "", "{\"Version\":\"9.9.9\"}", false);
    defer started.deinit(a);
    try t.expect(std.mem.indexOf(u8, started.body, "\"id\":\"update-") != null);

    const done_body = try waitJobAlloc(a, env.ctx());
    defer a.free(done_body);
    const done = try parseState(a, done_body);
    defer done.deinit();
    try t.expectEqualStrings("downloaded", done.value.job.status);
    try t.expect(done.value.job.sha256_verified);
    try t.expect(done.value.job.manual_install_required);
    try t.expect(!done.value.job.can_restart);
    try t.expectEqual(@as(i64, @intCast(payload.len)), done.value.job.downloaded_bytes);
    try t.expectEqual(@as(f64, 1), done.value.job.progress);
    const path = done.value.job.downloaded_path;
    try t.expect(std.mem.endsWith(u8, path, env.fake.assetName()));
    try t.expect(std.mem.indexOf(u8, path, "updates") != null);
    const on_disk = try std.Io.Dir.cwd().readFileAlloc(t.io, path, a, .limited(1 << 20));
    defer a.free(on_disk);
    try t.expectEqualSlices(u8, payload, on_disk);

    // Reveal selects the file in Finder on macOS (`open -R <path>`) and opens the
    // folder on Linux (`xdg-open <dir>`); apply opens the package directly.
    const opened = try d.dispatchRpc("updater.open_downloaded", "", "{\"Reveal\":true}", false);
    defer opened.deinit(a);
    try t.expectEqualStrings("true", opened.body);
    const want_reveal = if (builtin.os.tag == .macos) path else std.fs.path.dirname(path).?;
    try t.expectEqualStrings(want_reveal, Rec.last[0..Rec.last_len]);
    const applied = try d.dispatchRpc("updater.apply", "", "{}", false);
    defer applied.deinit(a);
    try t.expectEqualStrings(path, Rec.last[0..Rec.last_len]);
    try t.expectEqual(@as(usize, 2), Rec.calls);

    // A second download reuses the verified file.
    const again = try d.dispatchRpc("updater.download", "", "{}", false);
    defer again.deinit(a);
    const again_done = try waitJobAlloc(a, env.ctx());
    defer a.free(again_done);
    const again_st = try parseState(a, again_done);
    defer again_st.deinit();
    try t.expectEqualStrings("downloaded", again_st.value.job.status);
    try t.expect(again_st.value.job.sha256_verified);
    try t.expectEqual(@as(usize, 1), env.fake.dl_hits);
}

test "updater.download fails on a SHA-256 mismatch and keeps no file" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = t.allocator;
    var env: FakeEnv = .{};
    try env.start(a, "package bytes");
    defer env.stop(a);
    env.fake.bad_sum = true;

    const started = try rpcAlloc(a, "updater.download", "{}", env.ctx());
    a.free(started);
    const body = try waitJobAlloc(a, env.ctx());
    defer a.free(body);
    const st = try parseState(a, body);
    defer st.deinit();
    try t.expectEqualStrings("failed", st.value.job.status);
    try t.expect(std.mem.indexOf(u8, st.value.job.@"error", "SHA-256 mismatch") != null);
    try t.expectEqualStrings("", st.value.job.downloaded_path);
    try t.expectError(error.UpdateNotDownloaded, rpcAlloc(a, "updater.open", "{}", env.ctx()));

    const dir = try updatesDirAlloc(env.data_dir, "9.9.9");
    defer gpa.free(dir);
    const file_path = try std.fs.path.join(a, &.{ dir, env.fake.assetName() });
    defer a.free(file_path);
    try t.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(t.io, file_path, .{}));
}

test "updater.cancel stops a running download" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = t.allocator;
    var env: FakeEnv = .{};
    try env.start(a, "package bytes");
    defer env.stop(a);
    env.fake.dl_delay_ms = 400;

    const started = try rpcAlloc(a, "updater.download", "{}", env.ctx());
    a.free(started);
    const cancelled = try rpcAlloc(a, "updater.cancel", "{}", env.ctx());
    a.free(cancelled);
    const body = try waitJobAlloc(a, env.ctx());
    defer a.free(body);
    const st = try parseState(a, body);
    defer st.deinit();
    try t.expectEqualStrings("cancelled", st.value.job.status);
    try t.expectEqualStrings("", st.value.job.downloaded_path);
}

test "updater.download without a published release fails" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = t.allocator;
    var env: FakeEnv = .{};
    try env.start(a, "x");
    defer env.stop(a);
    env.fake.found = false;

    const body = try rpcAlloc(a, "updater.check", "{}", env.ctx());
    defer a.free(body);
    try t.expect(std.mem.indexOf(u8, body, "\"status\":\"no_releases\"") != null);
    try t.expectError(error.UpdateNoRelease, rpcAlloc(a, "updater.download", "{}", env.ctx()));
    try t.expectError(error.UpdateNotDownloaded, rpcAlloc(a, "updater.apply", "{}", env.ctx()));
}

test "updater.check looks past nightlies and dates stable upgrades for commit builds" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = t.allocator;
    var env: FakeEnv = .{};
    try env.start(a, "x");
    defer env.stop(a);
    env.fake.nightly_page = true;
    for ([_][]const u8{ "0.2.0", "abc1234", "1234abc", "deadbee" }, [_]bool{ true, true, false, false }) |version, expected| {
        var ctx = env.ctx();
        ctx.version = version;
        const body = try rpcAlloc(a, "updater.check", "{}", ctx);
        defer a.free(body);
        const st = try parseState(a, body);
        defer st.deinit();
        try t.expectEqualStrings("9.9.9", st.value.check.latest.?.version);
        try t.expectEqualStrings(if (expected) "available" else "up_to_date", st.value.check.status);
    }
}

test "updater.check keeps a higher version when later pages contain older versions" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = t.allocator;
    var env: FakeEnv = .{};
    try env.start(a, "x");
    defer env.stop(a);
    env.fake.nightly_page = true;
    env.fake.hotfix = "v10.0.1";
    const body = try rpcAlloc(a, "updater.check", "{}", env.ctx());
    defer a.free(body);
    const st = try parseState(a, body);
    defer st.deinit();
    try t.expectEqualStrings("10.0.1", st.value.check.latest.?.version);
}

test "updater.check reads the release list and honours include_prerelease" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = t.allocator;
    var env: FakeEnv = .{};
    try env.start(a, "x");
    defer env.stop(a);

    // Stable only: the draft (11.0.0) and the prerelease (10.0.0-rc.2) are skipped.
    {
        const body = try rpcAlloc(a, "updater.check", "{}", env.ctx());
        defer a.free(body);
        const st = try parseState(a, body);
        defer st.deinit();
        try t.expectEqualStrings("available", st.value.check.status);
        try t.expectEqualStrings("9.9.9", st.value.check.latest.?.version);
        try t.expect(std.mem.indexOf(u8, body, "\"include_prerelease\":false") != null);
    }
    // The setting turns prereleases on.
    {
        var ctx = env.ctx();
        ctx.include_prerelease = includePrereleaseFromSettings(a, "{\"settings\":{\"updater\":{\"include_prerelease\":true}}}");
        try t.expect(ctx.include_prerelease);
        const body = try rpcAlloc(a, "updater.check", "{}", ctx);
        defer a.free(body);
        const st = try parseState(a, body);
        defer st.deinit();
        try t.expectEqualStrings("10.0.0-rc.2", st.value.check.latest.?.version);
        try t.expect(std.mem.indexOf(u8, body, "\"prerelease\":true") != null);
        try t.expect(std.mem.indexOf(u8, body, "\"include_prerelease\":true") != null);
    }
    // The IncludePrerelease param wins over the setting.
    {
        var ctx = env.ctx();
        ctx.include_prerelease = true;
        const body = try rpcAlloc(a, "updater.check", "{\"IncludePrerelease\":false}", ctx);
        defer a.free(body);
        const st = try parseState(a, body);
        defer st.deinit();
        try t.expectEqualStrings("9.9.9", st.value.check.latest.?.version);
    }
    try t.expect(!includePrereleaseFromSettings(a, "{\"updater\":{}}"));
    try t.expect(includePrereleaseFromSettings(a, "{\"updater\":{\"include_prerelease\":true}}"));
}

test "a failed updater.check reports status error and keeps the last known release" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = t.allocator;
    var env: FakeEnv = .{};
    try env.start(a, "x");
    defer env.stop(a);

    const first = try rpcAlloc(a, "updater.check", "{}", env.ctx());
    a.free(first);

    env.fake.fail_status = 500;
    const body = try rpcAlloc(a, "updater.check", "{}", env.ctx());
    defer a.free(body);
    const st = try parseState(a, body);
    defer st.deinit();
    try t.expectEqualStrings("error", st.value.check.status);
    try t.expect(std.mem.indexOf(u8, body, "\"error\":\"GitHub Releases returned HTTP 500\"") != null);
    try t.expect(std.mem.indexOf(u8, body, "\"update_available\":true") != null);
    try t.expectEqualStrings("9.9.9", st.value.check.latest.?.version);
    // The status type keeps parsing, and the kept release still downloads.
    const typed = try shared.protocol.parse(shared.protocol.UpdaterStatusState, a, body);
    defer typed.deinit();
    try t.expectEqualStrings("GitHub Releases returned HTTP 500", typed.value.check.@"error");
    try t.expect(try haveRelease("9.9.9"));

    // Not found and rate limits read as Go words them.
    env.fake.fail_status = 404;
    const nf = try rpcAlloc(a, "updater.check", "{}", env.ctx());
    defer a.free(nf);
    try t.expect(std.mem.indexOf(u8, nf, "was not found (HTTP 404)") != null);
    env.fake.fail_status = 429;
    const rl = try rpcAlloc(a, "updater.check", "{}", env.ctx());
    defer a.free(rl);
    try t.expect(std.mem.indexOf(u8, rl, "\"error\":\"GitHub API rate limit exceeded (HTTP 429)\"") != null);
}
