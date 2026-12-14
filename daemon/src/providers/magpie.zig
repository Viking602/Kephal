//! Read-only detection of a yetone/magpie gateway for providers.detect_magpie and
//! the Magpie branch of providers.test_connection. Port of Go ProbeMagpie,
//! DetectLocalMagpie and ResolveLocalMagpieConfig (internal/app/magpie.go, adcd38f).
//! Auto-sync of the found models into settings is not part of this port.
const std = @import("std");
const http = @import("../net/http.zig");
const catalog = @import("catalog.zig");
const Allocator = std.mem.Allocator;

pub const Status = struct {
    /// The Zig GUI reads "found" (gui/src/desktop/data.zig): true when the gateway answers.
    found: bool = false,
    installed: bool = false,
    running: bool = false,
    base_url: []const u8 = "",
    source: []const u8 = "",
    version: []const u8 = "",
    latency_ms: i64 = 0,
    model_count: i64 = 0,
    group_count: i64 = 0,
    quota_count: i64 = 0,
    models: []const catalog.Entry = &.{},
    @"error": []const u8 = "",
    /// True when this detection wrote the found models into settings (auto-sync).
    synced: bool = false,
};

pub fn statusJsonAlloc(a: Allocator, st: Status) ![]u8 {
    var out = st;
    out.found = st.running and st.@"error".len == 0;
    return std.json.Stringify.valueAlloc(a, out, .{ .emit_null_optional_fields = false });
}

/// Go normalizeMagpieListenAddr: add a scheme, map ":port" and 0.0.0.0 to 127.0.0.1, strip /v1.
pub fn normalizeListenAddrAlloc(ar: Allocator, raw: []const u8) ![]const u8 {
    var s: []const u8 = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return "";
    const has_scheme = std.ascii.startsWithIgnoreCase(s, "http://") or std.ascii.startsWithIgnoreCase(s, "https://");
    if (!has_scheme) {
        s = if (s[0] == ':') try std.fmt.allocPrint(ar, "http://127.0.0.1{s}", .{s}) else try std.fmt.allocPrint(ar, "http://{s}", .{s});
    } else if (std.ascii.startsWithIgnoreCase(s, "http://:")) {
        s = try std.fmt.allocPrint(ar, "http://127.0.0.1:{s}", .{s["http://:".len..]});
    } else if (std.ascii.startsWithIgnoreCase(s, "https://:")) {
        s = try std.fmt.allocPrint(ar, "https://127.0.0.1:{s}", .{s["https://:".len..]});
    }
    if (std.mem.indexOf(u8, s, "://0.0.0.0:")) |i| {
        s = try std.fmt.allocPrint(ar, "{s}://127.0.0.1:{s}", .{ s[0..i], s[i + "://0.0.0.0:".len ..] });
    }
    const root = catalog.magpieRoot(s);
    return if (root.len > 0) root else std.mem.trimEnd(u8, s, "/");
}

fn envValue(name: [:0]const u8) []const u8 {
    const v = std.c.getenv(name) orelse return "";
    return std.mem.trim(u8, std.mem.span(v), " \t\r\n");
}

/// Go resolveMagpieConfigDir: $XDG_CONFIG_HOME/magpie or <home>/.config/magpie.
fn configDirAlloc(ar: Allocator, home_override: []const u8) !?[]const u8 {
    const xdg = envValue("XDG_CONFIG_HOME");
    if (xdg.len > 0 and std.fs.path.isAbsolute(xdg)) return try std.fs.path.join(ar, &.{ xdg, "magpie" });
    var home = std.mem.trim(u8, home_override, " \t\r\n");
    if (home.len == 0) home = envValue("HOME");
    if (home.len == 0) home = envValue("USERPROFILE");
    if (home.len == 0) return null;
    return try std.fs.path.join(ar, &.{ home, ".config", "magpie" });
}

pub const LocalConfig = struct { base_url: []const u8, source: []const u8, config_found: bool };

/// Finds the local gateway URL from MAGPIE_ADDR and the Magpie config dir (read-only).
pub fn resolveLocalConfig(ar: Allocator, home: []const u8) !LocalConfig {
    const io = std.Io.Threaded.global_single_threaded.io();
    const cfg_dir = try configDirAlloc(ar, home);
    var found = false;
    if (cfg_dir) |dir| for ([_][]const u8{ "settings.json", "providers.json", "logins.json" }) |f| {
        const p = try std.fs.path.join(ar, &.{ dir, f });
        const st = std.Io.Dir.cwd().statFile(io, p, .{}) catch continue;
        if (st.kind != .directory) {
            found = true;
            break;
        }
    };
    const addr = envValue("MAGPIE_ADDR");
    if (addr.len > 0) return .{ .base_url = try normalizeListenAddrAlloc(ar, addr), .source = "env", .config_found = true };
    if (cfg_dir) |dir| {
        const p = try std.fs.path.join(ar, &.{ dir, "settings.json" });
        if (std.Io.Dir.cwd().readFileAlloc(io, p, ar, .limited(1 << 20))) |raw| {
            const Cfg = struct { port: i64 = 0 };
            if (std.json.parseFromSliceLeaky(Cfg, ar, raw, .{ .ignore_unknown_fields = true })) |cfg| {
                if (cfg.port >= 1024 and cfg.port <= 65535)
                    return .{ .base_url = try std.fmt.allocPrint(ar, "http://127.0.0.1:{d}", .{cfg.port}), .source = "config", .config_found = true };
            } else |_| {}
        } else |_| {}
    }
    return .{ .base_url = "http://127.0.0.1:3425", .source = "default", .config_found = found };
}

fn requestHeaders(ar: Allocator, token: []const u8, extra: ?std.json.ArrayHashMap([]const u8)) ![]const http.HeaderKV {
    var h: std.ArrayList(http.HeaderKV) = .empty;
    try h.append(ar, .{ .name = "Accept", .value = "application/json" });
    try h.append(ar, .{ .name = "User-Agent", .value = catalog.user_agent });
    if (token.len > 0) try h.append(ar, .{ .name = "Authorization", .value = try std.fmt.allocPrint(ar, "Bearer {s}", .{token}) });
    try catalog.appendCustomHeaders(ar, &h, extra);
    return h.toOwnedSlice(ar);
}

fn nowMs() i64 {
    return std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io()).toMilliseconds();
}

/// Probes a gateway read-only: /api/hello, /v1/models, then the cached quota list.
/// ar is an arena: the status lives in it.
pub fn probe(ar: Allocator, raw_base: []const u8, source: []const u8, config_found: bool, raw_key: []const u8, extra: ?std.json.ArrayHashMap([]const u8), timeout_ms: u32) Status {
    return probeInner(ar, raw_base, source, config_found, raw_key, extra, timeout_ms) catch |e| .{
        .base_url = raw_base,
        .source = source,
        .installed = config_found,
        .@"error" = std.fmt.allocPrint(ar, "probe failed: {s}", .{@errorName(e)}) catch "probe failed",
    };
}

fn probeInner(ar: Allocator, raw_base: []const u8, source: []const u8, config_found: bool, raw_key: []const u8, extra: ?std.json.ArrayHashMap([]const u8), timeout_ms: u32) !Status {
    const base = try normalizeListenAddrAlloc(ar, raw_base);
    var st: Status = .{ .installed = config_found, .base_url = base, .source = source };
    if (base.len == 0) {
        st.@"error" = "Magpie gateway URL is required.";
        return st;
    }
    const started = nowMs();
    const key = try catalog.resolveKeyRefAlloc(ar, raw_key);
    const headers = try requestHeaders(ar, catalog.magpieToken(key), extra);

    // 1. /api/hello identifies Magpie and its version. Older builds lack it.
    var hello = false;
    if (http.fetch(ar, .{ .url = try std.fmt.allocPrint(ar, "{s}/api/hello", .{base}), .headers = headers, .timeout_ms = timeout_ms, .max_body_bytes = 64 << 10 })) |r| {
        if (r.status >= 200 and r.status < 300) {
            const Hello = struct { name: []const u8 = "", version: []const u8 = "" };
            if (std.json.parseFromSliceLeaky(Hello, ar, r.body, .{ .ignore_unknown_fields = true })) |doc| {
                if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, doc.name, " \t"), "magpie")) {
                    hello = true;
                    st.installed = true;
                    st.running = true;
                    st.version = std.mem.trim(u8, doc.version, " \t");
                }
            } else |_| {}
        }
    } else |_| {}

    // 2. /v1/models lists the enabled models and routing groups.
    const models_resp = http.fetch(ar, .{ .url = try std.fmt.allocPrint(ar, "{s}/v1/models", .{base}), .headers = headers, .timeout_ms = timeout_ms, .max_body_bytes = 4 << 20 }) catch |e| {
        st.latency_ms = @max(1, nowMs() - started);
        st.@"error" = try std.fmt.allocPrint(ar, "request failed: {s}", .{@errorName(e)});
        return st;
    };
    st.latency_ms = @max(1, nowMs() - started);
    if (models_resp.status < 200 or models_resp.status >= 300) {
        var msg = std.mem.trim(u8, models_resp.body, " \t\r\n");
        if (msg.len > 200) msg = try std.fmt.allocPrint(ar, "{s}…", .{msg[0..200]});
        st.@"error" = if (msg.len > 0)
            try std.fmt.allocPrint(ar, "HTTP {d}: {s}", .{ models_resp.status, msg })
        else
            try std.fmt.allocPrint(ar, "HTTP {d}", .{models_resp.status});
        // An auth failure keeps running=false, so a wrong key is visible.
        if (models_resp.status == 401 or models_resp.status == 403) st.running = false;
        return st;
    }
    const Item = struct { id: []const u8 = "", object: []const u8 = "", magpie_label: []const u8 = "" };
    const Envelope = struct { object: []const u8 = "", data: ?[]const Item = null };
    const env = std.json.parseFromSliceLeaky(Envelope, ar, models_resp.body, .{ .ignore_unknown_fields = true }) catch {
        st.@"error" = "unexpected /v1/models payload";
        return st;
    };
    const items = env.data orelse {
        st.@"error" = "unexpected /v1/models payload";
        return st;
    };
    if (!hello and !config_found and !std.ascii.eqlIgnoreCase(std.mem.trim(u8, env.object, " \t"), "list")) {
        const looks = for (items) |it| {
            if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, it.object, " \t"), "model") or
                std.mem.trim(u8, it.magpie_label, " \t").len > 0 or std.mem.trim(u8, it.id, " \t").len > 0) break true;
        } else false;
        if (!looks) {
            st.@"error" = "endpoint does not match Magpie /v1/models schema";
            return st;
        }
    }
    var c: catalog.Collector = .{ .ar = ar };
    catalog.parsePage(ar, &c, .magpie, models_resp.body) catch {
        st.@"error" = "failed to parse models response";
        return st;
    };
    const list = catalog.finish(&c, .magpie);
    st.installed = true;
    st.running = true;
    st.models = list;
    st.model_count = @intCast(list.len);
    st.group_count = catalog.groupCount(list);

    // 3. Cached quota snapshot (kept=1 makes no upstream calls). Best effort.
    if (http.fetch(ar, .{ .url = try std.fmt.allocPrint(ar, "{s}/v1/magpie/quotas?kept=1", .{base}), .headers = headers, .timeout_ms = 800, .max_body_bytes = 1 << 20 })) |r| {
        if (r.status >= 200 and r.status < 300) {
            const Q = struct { data: ?[]const std.json.Value = null };
            if (std.json.parseFromSliceLeaky(Q, ar, r.body, .{ .ignore_unknown_fields = true })) |q| {
                if (q.data) |d| st.quota_count = @intCast(d.len);
            } else |_| {}
        }
    } else |_| {}
    return st;
}

/// The Magpie result for providers.test_connection.
pub fn testResult(st: Status) catalog.TestResult {
    if (!st.running or st.@"error".len > 0) return .{
        .latency_ms = @max(1, st.latency_ms),
        .@"error" = if (st.@"error".len > 0) st.@"error" else "Magpie gateway is not reachable.",
    };
    return .{
        .ok = true,
        .latency_ms = @max(1, st.latency_ms),
        .model_count = st.model_count,
        .group_count = st.group_count,
        .version = st.version,
        .sample_model = if (st.models.len > 0) st.models[0].id else "",
    };
}

test "magpie listen address normalization" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    try std.testing.expectEqualStrings("http://127.0.0.1:3425", try normalizeListenAddrAlloc(ar, ":3425"));
    try std.testing.expectEqualStrings("http://127.0.0.1:9000", try normalizeListenAddrAlloc(ar, "http://0.0.0.0:9000/v1/"));
    try std.testing.expectEqualStrings("http://gw.lan:8080", try normalizeListenAddrAlloc(ar, "gw.lan:8080"));
    try std.testing.expectEqualStrings("https://127.0.0.1:443", try normalizeListenAddrAlloc(ar, "https://:443"));
}
