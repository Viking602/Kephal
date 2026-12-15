//! Release asset selection and checksum parsing. Port of the Go
//! internal/updater/asset.go: score every release asset for the running
//! OS, arch and channel, and find the SHA-256 for the chosen asset.
const std = @import("std");

pub const Asset = struct {
    name: []const u8,
    url: []const u8,
    size: i64 = 0,
    /// GitHub "digest" field, for example "sha256:<hex>".
    digest: []const u8 = "",
};

pub const Selection = struct {
    /// Index of the chosen asset in the input slice.
    index: usize,
    /// Lowercase SHA-256 hex from the asset digest, or empty.
    sha256: [64]u8 = undefined,
    has_sha256: bool = false,
    /// URL of a companion checksum asset when the digest is missing.
    checksum_url: []const u8 = "",

    pub fn sha256Hex(self: *const Selection) []const u8 {
        return if (self.has_sha256) &self.sha256 else "";
    }
};

/// Picks the best downloadable asset for "os" ("linux", "darwin", "windows")
/// and "arch" ("amd64", "arm64"). Returns null when no asset fits.
pub fn select(assets: []const Asset, os: []const u8, arch: []const u8, is_dev: bool) ?Selection {
    const goos = trim(os);
    const goarch = trim(arch);
    var best_score: i32 = -1;
    var best: usize = 0;
    for (assets, 0..) |item, i| {
        if (trim(item.name).len == 0 or trim(item.url).len == 0) continue;
        if (isMetadataOrChecksum(item.name)) continue;
        const score = scoreAsset(item.name, goos, goarch, is_dev);
        if (score > best_score) {
            best_score = score;
            best = i;
        }
    }
    if (best_score < 0) return null;
    var out: Selection = .{ .index = best };
    if (parseDigest(assets[best].digest)) |hex| {
        out.sha256 = hex;
        out.has_sha256 = true;
    } else {
        out.checksum_url = findChecksumUrl(assets, assets[best].name);
    }
    return out;
}

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

fn has(low: []const u8, needle: []const u8) bool {
    return std.ascii.findIgnoreCase(low, needle) != null;
}

fn hasAny(low: []const u8, needles: []const []const u8) bool {
    for (needles) |n| if (has(low, n)) return true;
    return false;
}

fn ends(low: []const u8, suffix: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(low, suffix);
}

fn isMetadataOrChecksum(name: []const u8) bool {
    const low = trim(name);
    if (low.len == 0) return true;
    const exts = [_][]const u8{ ".sha256", ".sha256sum", ".sha512", ".sig", ".asc", ".minisig", ".txt", ".json", ".yml", ".yaml", ".md", ".blockmap" };
    for (exts) |ext| if (ends(low, ext)) return true;
    return has(low, "checksums") or has(low, "sha256sums");
}

fn isDevName(name: []const u8) bool {
    return hasAny(name, &.{ "kephal-dev", "kephal_dev", "kephal dev" });
}

fn scoreAsset(name: []const u8, goos: []const u8, goarch: []const u8, is_dev: bool) i32 {
    const low = trim(name);
    const dev_named = isDevName(low);
    if (!is_dev and dev_named) return -1;
    const format_score = matchOsAndFormat(low, goos) orelse return -1;
    const arch_score = matchArch(low, goos, goarch);
    if (arch_score < 0) return -1;
    var score = format_score + arch_score;
    if (is_dev) {
        if (dev_named) score += 200;
    } else score += 100;
    if (has(low, "kephal")) score += 10;
    return score;
}

/// The format score when the name fits "goos", or null.
fn matchOsAndFormat(low: []const u8, goos: []const u8) ?i32 {
    const darwin = hasAny(low, &.{ "darwin", "macos", "osx", "-mac-", ".dmg" });
    const windows = hasAny(low, &.{ "windows", "win64", "win32", "-win-", "_win_", ".exe", ".msi" });
    const linux = hasAny(low, &.{ "linux", ".appimage", ".deb", ".rpm", ".pkg.tar.zst", ".pkg.tar.xz" });
    if (std.ascii.eqlIgnoreCase(goos, "darwin")) {
        if (windows or linux or !darwin) return null;
        if (ends(low, ".dmg")) return 90;
        if (ends(low, ".zip")) return 75;
        if (ends(low, ".tar.gz") or ends(low, ".tgz")) return 70;
        if (ends(low, ".pkg")) return 60;
        return null;
    }
    if (std.ascii.eqlIgnoreCase(goos, "windows")) {
        if (darwin or linux or !windows) return null;
        if (ends(low, ".exe") and has(low, "setup")) return 95;
        if (ends(low, ".exe")) return 85;
        if (ends(low, ".msi")) return 75;
        if (ends(low, ".zip")) return 65;
        return null;
    }
    if (std.ascii.eqlIgnoreCase(goos, "linux")) {
        if (darwin or windows or !linux) return null;
        if (ends(low, ".tar.gz") or ends(low, ".tgz")) return 85;
        if (ends(low, ".appimage")) return 80;
        if (ends(low, ".pkg.tar.zst") or ends(low, ".pkg.tar.xz")) return 75;
        if (ends(low, ".deb")) return 70;
        if (ends(low, ".rpm")) return 65;
        if (ends(low, ".zip")) return 60;
        return null;
    }
    return null;
}

fn matchArch(low: []const u8, goos: []const u8, goarch: []const u8) i32 {
    const arm64 = hasAny(low, &.{ "arm64", "aarch64", "apple-silicon", "apple_silicon" });
    const amd64 = hasAny(low, &.{ "amd64", "x86_64", "x64", "win64", "intel" });
    const universal = hasAny(low, &.{ "universal", "all-arch" });
    const darwin = std.ascii.eqlIgnoreCase(goos, "darwin");
    if (std.ascii.eqlIgnoreCase(goarch, "arm64")) {
        if (arm64) return 50;
        if (darwin and universal) return 35;
        if (amd64) return -1;
        return 10;
    }
    if (std.ascii.eqlIgnoreCase(goarch, "amd64")) {
        if (amd64) return 50;
        if (darwin and universal) return 35;
        if (arm64) return -1;
        return 10;
    }
    if (goarch.len > 0 and has(low, goarch)) return 50;
    if (!arm64 and !amd64) return 10;
    return -1;
}

/// Parses "sha256:<64 hex>" into lowercase hex.
pub fn parseDigest(digest: []const u8) ?[64]u8 {
    const d = trim(digest);
    if (!std.ascii.startsWithIgnoreCase(d, "sha256:")) return null;
    return lowerHex64(trim(d["sha256:".len..]));
}

fn lowerHex64(s: []const u8) ?[64]u8 {
    if (s.len != 64) return null;
    var out: [64]u8 = undefined;
    for (s, 0..) |c, i| {
        if (!std.ascii.isHex(c)) return null;
        out[i] = std.ascii.toLower(c);
    }
    return out;
}

/// A "<asset>.sha256" asset wins; otherwise the first SHA256SUMS or
/// checksums file. Empty when the release has none.
fn findChecksumUrl(assets: []const Asset, target_name: []const u8) []const u8 {
    const target = trim(target_name);
    var generic: []const u8 = "";
    for (assets) |item| {
        if (trim(item.url).len == 0) continue;
        const low = trim(item.name);
        if (low.len > target.len and std.ascii.startsWithIgnoreCase(low, target)) {
            const rest = low[target.len..];
            if (std.ascii.eqlIgnoreCase(rest, ".sha256") or std.ascii.eqlIgnoreCase(rest, ".sha256sum")) return item.url;
        }
        if (generic.len == 0 and (has(low, "sha256sums") or has(low, "checksums"))) generic = item.url;
    }
    return generic;
}

fn baseName(p: []const u8) []const u8 {
    const i = std.mem.lastIndexOfAny(u8, p, "/\\") orelse return p;
    return p[i + 1 ..];
}

fn isWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// The first word in "line" that is exactly 64 hex characters.
fn findHex64(line: []const u8) ?[64]u8 {
    var i: usize = 0;
    while (i < line.len) {
        if (!isWordChar(line[i])) {
            i += 1;
            continue;
        }
        const start = i;
        while (i < line.len and isWordChar(line[i])) i += 1;
        if (lowerHex64(line[start..i])) |hex| return hex;
    }
    return null;
}

/// Finds the SHA-256 for "target_name" in a SHA256SUMS text. Supports
/// "<hash>  <file>", "<hash> *<file>", "SHA256 (<file>) = <hash>", and a
/// single-line "*.sha256" file that holds only the hash.
pub fn parseChecksumText(body: []const u8, target_name: []const u8) ?[64]u8 {
    const target = baseName(trim(target_name));
    var single: ?[64]u8 = null;
    var non_empty: usize = 0;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |raw| {
        const line = trim(raw);
        if (line.len == 0 or line[0] == '#') continue;
        non_empty += 1;
        const hash = findHex64(line) orelse continue;
        var fields = std.mem.tokenizeAny(u8, line, " \t\r");
        var count: usize = 0;
        var matched = false;
        while (fields.next()) |f| {
            count += 1;
            var cand = std.mem.trimStart(u8, f, "*");
            cand = std.mem.trim(u8, cand, "()");
            if (std.ascii.eqlIgnoreCase(baseName(cand), target)) matched = true;
        }
        if (count == 1) {
            single = hash;
            continue;
        }
        if (matched) return hash;
    }
    if (non_empty == 1) return single;
    return null;
}

// -- tests -------------------------------------------------------------------

const t = std.testing;

const release_assets = [_]Asset{
    .{ .name = "SHA256SUMS.txt", .url = "https://x/sums" },
    .{ .name = "Kephal-Setup-windows-amd64.exe", .url = "https://x/setup" },
    .{ .name = "Kephal-Dev-Setup-windows-amd64.exe", .url = "https://x/dev-setup" },
    .{ .name = "Kephal-darwin-arm64.dmg", .url = "https://x/mac-arm" },
    .{ .name = "Kephal-darwin-amd64.dmg", .url = "https://x/mac-x64" },
    .{ .name = "kephal-linux-amd64.tar.gz", .url = "https://x/linux-x64" },
    .{ .name = "kephal-linux-arm64.tar.gz", .url = "https://x/linux-arm", .digest = "sha256:ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef0123456789" },
};

fn pick(os: []const u8, arch: []const u8, dev: bool) []const u8 {
    const s = select(&release_assets, os, arch, dev) orelse return "";
    return release_assets[s.index].name;
}

test "select picks the release asset for each platform and channel" {
    try t.expectEqualStrings("kephal-linux-amd64.tar.gz", pick("linux", "amd64", false));
    try t.expectEqualStrings("kephal-linux-arm64.tar.gz", pick("linux", "arm64", false));
    try t.expectEqualStrings("Kephal-darwin-arm64.dmg", pick("darwin", "arm64", false));
    try t.expectEqualStrings("Kephal-darwin-amd64.dmg", pick("darwin", "amd64", false));
    try t.expectEqualStrings("Kephal-Setup-windows-amd64.exe", pick("windows", "amd64", false));
    try t.expectEqualStrings("Kephal-Dev-Setup-windows-amd64.exe", pick("windows", "amd64", true));
    try t.expectEqualStrings("", pick("windows", "arm64", false));
    try t.expect(select(&release_assets, "freebsd", "amd64", false) == null);
}

test "select uses the asset digest, else the SHA256SUMS asset" {
    const arm = select(&release_assets, "linux", "arm64", false).?;
    try t.expectEqualStrings("abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789", arm.sha256Hex());
    try t.expectEqualStrings("", arm.checksum_url);

    const x64 = select(&release_assets, "linux", "amd64", false).?;
    try t.expectEqualStrings("", x64.sha256Hex());
    try t.expectEqualStrings("https://x/sums", x64.checksum_url);

    // A per-asset ".sha256" file wins over SHA256SUMS.
    const with_own = [_]Asset{
        .{ .name = "checksums.txt", .url = "https://x/generic" },
        .{ .name = "kephal-linux-amd64.tar.gz", .url = "https://x/pkg" },
        .{ .name = "kephal-linux-amd64.tar.gz.sha256", .url = "https://x/own" },
    };
    try t.expectEqualStrings("https://x/own", select(&with_own, "linux", "amd64", false).?.checksum_url);
}

test "parseChecksumText reads sha256sum, BSD and single-hash formats" {
    const h1 = "1111111111111111111111111111111111111111111111111111111111111111";
    const h2 = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
    const sums = "# comment\n" ++ h1 ++ "  kephal-linux-arm64.tar.gz\n" ++ h2 ++ " *dist/kephal-linux-amd64.tar.gz\n";
    try t.expectEqualStrings("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", &(parseChecksumText(sums, "kephal-linux-amd64.tar.gz").?));
    try t.expectEqualStrings(h1, &(parseChecksumText(sums, "kephal-linux-arm64.tar.gz").?));
    try t.expect(parseChecksumText(sums, "Kephal-darwin-arm64.dmg") == null);

    const bsd = "SHA256 (Kephal-darwin-arm64.dmg) = " ++ h1 ++ "\n";
    try t.expectEqualStrings(h1, &(parseChecksumText(bsd, "Kephal-darwin-arm64.dmg").?));

    try t.expectEqualStrings(h1, &(parseChecksumText(h1 ++ "\n", "anything.exe").?));
    // A 65-character word is not a SHA-256.
    try t.expect(parseChecksumText(h1 ++ "1  kephal-linux-amd64.tar.gz\n", "kephal-linux-amd64.tar.gz") == null);
}
