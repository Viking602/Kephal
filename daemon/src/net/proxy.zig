//! Application proxy. One setting (`settings.proxy`) decides the proxy for three
//! kinds of traffic: the browser engine (CEF), backend HTTP requests of the daemon,
//! and agent child processes. The integrated terminal is out of scope.
//!
//! Modes (priority: manual setting, then supported environment variables, then direct):
//! - `manual`: the URL in the settings. An optional PAC URL applies to CEF only.
//! - `inherit` (default): HTTP_PROXY, HTTPS_PROXY and NO_PROXY of the daemon
//!   environment. Native desktop proxy settings are not read.
//! - `direct`: no proxy. CEF gets --no-proxy-server, so it skips the OS proxy too.
//!
//! HTTP, HTTPS, SOCKS5 (socks5://, local DNS) and SOCKS5h (socks5h://, proxy DNS)
//! proxies are supported. Other SOCKS versions, an unknown scheme, or an
//! environment with only ALL_PROXY gives a `problem`. With a problem, backend HTTP
//! requests fail with error.ProxyMisconfigured instead of a silent direct connection.
//! Loopback hosts (sidecar, broker, Computer Use driver, provider proxy) always go direct.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const EnvMap = std.process.Environ.Map;

pub const Mode = enum { inherit, manual, direct };

/// Where the effective proxy comes from. `none` is inherit mode with no proxy variable.
pub const Source = enum { manual, environment, direct, none };

pub const loopback_hosts = [_][]const u8{ "localhost", "127.0.0.1", "::1" };

const proxy_env_names = [_][]const u8{ "http_proxy", "HTTP_PROXY", "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY", "no_proxy", "NO_PROXY" };

/// The resolved proxy. All slices are owned.
pub const Resolved = struct {
    mode: Mode = .inherit,
    source: Source = .none,
    /// Proxy URL for http:// targets, or "" for direct.
    http: []const u8 = "",
    /// Proxy URL for https:// targets, or "" for direct.
    https: []const u8 = "",
    /// Comma-separated bypass hosts. Always contains the loopback hosts.
    no_proxy: []const u8 = "",
    /// CEF only.
    pac_url: []const u8 = "",
    /// Non-empty when the configuration cannot be used. Text for the person.
    problem: []const u8 = "",

    pub fn deinit(self: *Resolved, a: Allocator) void {
        for ([_][]const u8{ self.http, self.https, self.no_proxy, self.pac_url, self.problem }) |s| if (s.len > 0) a.free(s);
        self.* = .{};
    }

    pub fn cloneAlloc(self: *const Resolved, a: Allocator) !Resolved {
        var out: Resolved = .{ .mode = self.mode, .source = self.source };
        errdefer out.deinit(a);
        out.http = try dupeOrEmpty(a, self.http);
        out.https = try dupeOrEmpty(a, self.https);
        out.no_proxy = try dupeOrEmpty(a, self.no_proxy);
        out.pac_url = try dupeOrEmpty(a, self.pac_url);
        out.problem = try dupeOrEmpty(a, self.problem);
        return out;
    }

    /// The proxy URL a backend request to `host` uses: "" for direct.
    /// error.ProxyMisconfigured when the configuration has a problem and the host is not bypassed.
    pub fn proxyForHost(self: *const Resolved, host: []const u8, is_https: bool) error{ProxyMisconfigured}![]const u8 {
        if (isLoopbackHost(host) or bypasses(self.no_proxy, host)) return "";
        if (self.problem.len > 0) return error.ProxyMisconfigured;
        return if (is_https) self.https else self.http;
    }
};

fn dupeOrEmpty(a: Allocator, s: []const u8) ![]const u8 {
    return if (s.len == 0) "" else try a.dupe(u8, s);
}

pub fn isLoopbackHost(host_in: []const u8) bool {
    const host = std.mem.trim(u8, host_in, "[]");
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return true;
    if (std.mem.eql(u8, host, "::1")) return true;
    return std.mem.startsWith(u8, host, "127.");
}

/// NO_PROXY matching as curl does it: "*" matches all, an entry matches the host
/// itself and its subdomains, a leading "." is ignored, a ":port" suffix is ignored.
pub fn bypasses(no_proxy: []const u8, host_in: []const u8) bool {
    const host = std.mem.trim(u8, host_in, "[]");
    var it = std.mem.tokenizeAny(u8, no_proxy, ",; \t");
    while (it.next()) |raw| {
        if (std.mem.eql(u8, raw, "*")) return true;
        var e = std.mem.trimStart(u8, std.mem.trim(u8, raw, "[]"), ".");
        if (std.mem.indexOfScalar(u8, e, ':')) |c| {
            // Strip a port, but keep a bare IPv6 address.
            if (std.mem.indexOfScalar(u8, e[c + 1 ..], ':') == null) e = e[0..c];
        }
        e = std.mem.trim(u8, e, "[]");
        if (e.len == 0) continue;
        if (std.ascii.eqlIgnoreCase(host, e)) return true;
        if (host.len > e.len and host[host.len - e.len - 1] == '.' and std.ascii.eqlIgnoreCase(host[host.len - e.len ..], e)) return true;
    }
    return false;
}

const UrlCheck = union(enum) { ok: []u8, problem: []u8 };

/// Normalizes a proxy URL. A URL without a scheme is http://.
/// Only http, https, socks5 and socks5h pass.
fn checkProxyUrl(a: Allocator, raw_in: []const u8, what: []const u8) !UrlCheck {
    const raw = std.mem.trimEnd(u8, std.mem.trim(u8, raw_in, " \t\r\n"), "/");
    const sep = std.mem.indexOf(u8, raw, "://");
    const scheme = if (sep) |i| raw[0..i] else "http";
    const rest = if (sep) |i| raw[i + 3 ..] else raw;
    const is_socks5 = std.ascii.eqlIgnoreCase(scheme, "socks5") or std.ascii.eqlIgnoreCase(scheme, "socks5h");
    if (std.ascii.startsWithIgnoreCase(scheme, "socks") and !is_socks5) {
        return .{ .problem = try std.fmt.allocPrint(a, "{s} uses an unsupported SOCKS version ({s}). Kephal supports socks5:// and socks5h:// proxies.", .{ what, raw }) };
    }
    if (!std.ascii.eqlIgnoreCase(scheme, "http") and !std.ascii.eqlIgnoreCase(scheme, "https") and !is_socks5) {
        return .{ .problem = try std.fmt.allocPrint(a, "{s} has the unsupported scheme \"{s}\". Use http://, https://, socks5:// or socks5h://.", .{ what, scheme }) };
    }
    const host_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const authority = rest[0..host_end];
    const at = std.mem.lastIndexOfScalar(u8, authority, '@');
    const hostport = if (at) |i| authority[i + 1 ..] else authority;
    if (hostport.len == 0 or hostport[0] == ':') {
        return .{ .problem = try std.fmt.allocPrint(a, "{s} has no host ({s}).", .{ what, raw }) };
    }
    return .{ .ok = try std.fmt.allocPrint(a, "{s}://{s}", .{ scheme, rest }) };
}

fn envGet(env: *const EnvMap, lower: []const u8, upper: []const u8) []const u8 {
    for ([_][]const u8{ lower, upper }) |k| {
        if (env.get(k)) |v| {
            const tv = std.mem.trim(u8, v, " \t\r\n");
            if (tv.len > 0) return tv;
        }
    }
    return "";
}

/// User entries plus the loopback hosts, comma separated, without duplicates.
fn mergeNoProxyAlloc(a: Allocator, user: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var seen: std.ArrayList([]const u8) = .empty;
    defer seen.deinit(a);
    var it = std.mem.tokenizeAny(u8, user, ",; \t\r\n");
    while (it.next()) |e| try seen.append(a, e);
    for (loopback_hosts) |h| {
        var dup = false;
        for (seen.items) |e| if (std.ascii.eqlIgnoreCase(e, h)) {
            dup = true;
        };
        if (!dup) try seen.append(a, h);
    }
    for (seen.items, 0..) |e, i| {
        if (i > 0) try out.append(a, ',');
        try out.appendSlice(a, e);
    }
    return out.toOwnedSlice(a);
}

pub const Config = struct {
    mode: []const u8 = "",
    url: []const u8 = "",
    no_proxy: []const u8 = "",
    pac_url: []const u8 = "",
};

fn parseMode(s: []const u8) Mode {
    if (std.ascii.eqlIgnoreCase(s, "manual")) return .manual;
    if (std.ascii.eqlIgnoreCase(s, "direct")) return .direct;
    return .inherit;
}

/// Reads `settings.proxy` from the daemon settings JSON (with or without the
/// "settings" wrapper). A missing or broken object reads as inherit mode.
pub fn resolveFromSettingsAlloc(a: Allocator, settings_json: []const u8, env: *const EnvMap) !Resolved {
    const raw = if (std.mem.trim(u8, settings_json, " \t\r\n").len > 0) settings_json else "{}";
    var parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch return resolveAlloc(a, .{}, env);
    defer parsed.deinit();
    var cfg: Config = .{};
    if (parsed.value == .object) {
        const root = parsed.value.object.get("settings") orelse parsed.value;
        if (root == .object) if (root.object.get("proxy")) |pv| if (pv == .object) {
            inline for (.{ "mode", "url", "no_proxy", "pac_url" }) |k| {
                if (pv.object.get(k)) |v| if (v == .string) {
                    @field(cfg, k) = v.string;
                };
            }
        };
    }
    return resolveAlloc(a, cfg, env);
}

pub fn resolveAlloc(a: Allocator, cfg: Config, env: *const EnvMap) !Resolved {
    var r: Resolved = .{ .mode = parseMode(cfg.mode) };
    errdefer r.deinit(a);
    switch (r.mode) {
        .direct => {
            r.source = .direct;
            r.no_proxy = try mergeNoProxyAlloc(a, "");
        },
        .manual => {
            r.source = .manual;
            r.no_proxy = try mergeNoProxyAlloc(a, cfg.no_proxy);
            if (std.mem.trim(u8, cfg.url, " \t\r\n").len == 0) {
                r.problem = try a.dupe(u8, "Manual proxy mode needs a proxy URL, for example http://127.0.0.1:7890.");
                return r;
            }
            switch (try checkProxyUrl(a, cfg.url, "The proxy URL")) {
                .problem => |p| {
                    r.problem = p;
                    return r;
                },
                .ok => |u| {
                    r.http = u;
                    r.https = try a.dupe(u8, u);
                },
            }
            const pac = std.mem.trim(u8, cfg.pac_url, " \t\r\n");
            if (pac.len > 0) {
                const ok_scheme = for ([_][]const u8{ "http://", "https://", "file://", "data:" }) |pre| {
                    if (std.ascii.startsWithIgnoreCase(pac, pre)) break true;
                } else false;
                if (!ok_scheme) {
                    r.problem = try std.fmt.allocPrint(a, "The PAC URL must start with http://, https:// or file:// ({s}).", .{pac});
                    return r;
                }
                r.pac_url = try a.dupe(u8, pac);
            }
        },
        .inherit => {
            const http_v = envGet(env, "http_proxy", "HTTP_PROXY");
            const https_v = envGet(env, "https_proxy", "HTTPS_PROXY");
            r.no_proxy = try mergeNoProxyAlloc(a, envGet(env, "no_proxy", "NO_PROXY"));
            if (http_v.len == 0 and https_v.len == 0) {
                if (envGet(env, "all_proxy", "ALL_PROXY").len > 0) {
                    r.source = .environment;
                    r.problem = try a.dupe(u8, "Only ALL_PROXY is set. Kephal reads HTTP_PROXY, HTTPS_PROXY and NO_PROXY. Set those variables or use a manual proxy.");
                }
                return r;
            }
            r.source = .environment;
            if (http_v.len > 0) switch (try checkProxyUrl(a, http_v, "HTTP_PROXY")) {
                .problem => |p| {
                    r.problem = p;
                    return r;
                },
                .ok => |u| r.http = u,
            };
            if (https_v.len > 0) switch (try checkProxyUrl(a, https_v, "HTTPS_PROXY")) {
                .problem => |p| {
                    if (r.http.len > 0) a.free(r.http);
                    r.http = "";
                    r.problem = p;
                    return r;
                },
                .ok => |u| r.https = u,
            };
        },
    }
    return r;
}

/// Sets the proxy variables of an agent child process. With a problem the
/// environment stays as the person set it, and the settings page shows the problem.
pub fn applyToEnv(r: *const Resolved, env: *EnvMap) !void {
    if (r.problem.len > 0) return;
    switch (r.source) {
        .none => {},
        .direct => for (proxy_env_names) |k| {
            _ = env.swapRemove(k);
        },
        .manual => {
            _ = env.swapRemove("all_proxy");
            _ = env.swapRemove("ALL_PROXY");
            try putBoth(env, "http_proxy", "HTTP_PROXY", r.http);
            try putBoth(env, "https_proxy", "HTTPS_PROXY", r.https);
            try putBoth(env, "no_proxy", "NO_PROXY", r.no_proxy);
        },
        .environment => try putBoth(env, "no_proxy", "NO_PROXY", r.no_proxy),
    }
}

fn putBoth(env: *EnvMap, lower: []const u8, upper: []const u8, value: []const u8) !void {
    if (value.len == 0) {
        _ = env.swapRemove(lower);
        _ = env.swapRemove(upper);
        return;
    }
    try env.put(lower, value);
    // Windows keys are case-insensitive: one put sets both names.
    if (builtin.os.tag != .windows) try env.put(upper, value);
}

/// Chromium switches for the browser engine, one "--name" or "--name=value" each.
/// With a problem, no switch is given.
pub fn chromiumSwitchesAlloc(a: Allocator, r: *const Resolved) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |s| a.free(s);
        out.deinit(a);
    }
    if (r.problem.len > 0) return out.toOwnedSlice(a);
    if (r.pac_url.len > 0) {
        try out.append(a, try std.fmt.allocPrint(a, "--proxy-pac-url={s}", .{r.pac_url}));
    } else if (r.http.len == 0 and r.https.len == 0) {
        // Inherit mode reads only environment variables, so the OS proxy is skipped too.
        try out.append(a, try a.dupe(u8, "--no-proxy-server"));
        return out.toOwnedSlice(a);
    } else {
        var v: std.ArrayList(u8) = .empty;
        defer v.deinit(a);
        try v.appendSlice(a, "--proxy-server=");
        if (std.mem.eql(u8, r.http, r.https)) {
            try appendChromiumProxy(a, &v, r.http);
        } else {
            if (r.http.len > 0) {
                try v.appendSlice(a, "http=");
                try appendChromiumProxy(a, &v, r.http);
            }
            if (r.https.len > 0) {
                if (r.http.len > 0) try v.append(a, ';');
                try v.appendSlice(a, "https=");
                try appendChromiumProxy(a, &v, r.https);
            }
        }
        try out.append(a, try v.toOwnedSlice(a));
    }
    var bl: std.ArrayList(u8) = .empty;
    defer bl.deinit(a);
    try bl.appendSlice(a, "--proxy-bypass-list=");
    var it = std.mem.tokenizeScalar(u8, r.no_proxy, ',');
    var first = true;
    while (it.next()) |e| {
        if (!first) try bl.append(a, ';');
        first = false;
        const bare_v6 = std.mem.indexOfScalar(u8, e, ':') != null and e[0] != '[';
        if (bare_v6) try bl.print(a, "[{s}]", .{e}) else try bl.appendSlice(a, e);
    }
    try out.append(a, try bl.toOwnedSlice(a));
    return out.toOwnedSlice(a);
}

/// Chromium knows socks5:// and always resolves names at the proxy, so socks5h:// becomes socks5://.
fn appendChromiumProxy(a: Allocator, v: *std.ArrayList(u8), url: []const u8) !void {
    const h = "socks5h://";
    if (std.ascii.startsWithIgnoreCase(url, h)) {
        try v.appendSlice(a, "socks5://");
        try v.appendSlice(a, url[h.len..]);
    } else try v.appendSlice(a, url);
}

pub fn freeSwitches(a: Allocator, sw: [][]u8) void {
    for (sw) |s| a.free(s);
    a.free(sw);
}

// ── Process-wide state ───────────────────────────────────────────────────────

var g_mu: std.Io.Mutex = .init;
var g_current: ?Resolved = null;
/// The switches the running browser engine got, joined by "\n".
var g_engine_sig: ?[]u8 = null;
const g_alloc = std.heap.page_allocator;

fn lock() void {
    g_mu.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
}
fn unlock() void {
    g_mu.unlock(std.Io.Threaded.global_single_threaded.io());
}

/// Resolves `settings_json` against the process environment and makes it current.
pub fn installFromSettings(settings_json: []const u8) !void {
    var env = try processEnvMapAlloc(g_alloc);
    defer env.deinit();
    var r = try resolveFromSettingsAlloc(g_alloc, settings_json, &env);
    errdefer r.deinit(g_alloc);
    lock();
    defer unlock();
    if (g_current) |*old| old.deinit(g_alloc);
    g_current = r;
}

pub fn processEnvMapAlloc(a: Allocator) !EnvMap {
    return (std.process.Environ{
        .block = if (builtin.os.tag == .windows) .global else .{ .slice = std.mem.span(std.c.environ) },
    }).createMap(a);
}

/// A copy of the current configuration, or null before the daemon installed one
/// (tools and tests): then the HTTP client keeps its default environment handling.
/// Snapshot just the chosen URL under the settings lock. It stays valid
/// across a settings reload. A direct route performs no allocation.
pub fn requestUrlAlloc(a: Allocator, host: []const u8, is_https: bool, fallback: enum { environment, direct }) ![]const u8 {
    if (isLoopbackHost(host)) return "";
    {
        lock();
        defer unlock();
        if (g_current) |*cur| return dupeOrEmpty(a, try cur.proxyForHost(host, is_https));
    }
    if (fallback == .direct) return "";
    var env = try processEnvMapAlloc(a);
    defer env.deinit();
    var cfg = try resolveAlloc(a, .{}, &env);
    defer cfg.deinit(a);
    return dupeOrEmpty(a, try cfg.proxyForHost(host, is_https));
}

pub fn currentAlloc(a: Allocator) !?Resolved {
    lock();
    defer unlock();
    const cur = g_current orelse return null;
    return try cur.cloneAlloc(a);
}

/// Applies the current configuration to an agent child environment.
pub fn applyCurrentToEnv(env: *EnvMap) !void {
    lock();
    defer unlock();
    if (g_current) |*cur| try applyToEnv(cur, env);
}

/// Browser engine switches for the current configuration. Records them, so the
/// settings page can say when the running engine needs a restart.
pub fn engineSwitchesAlloc(a: Allocator) ![][]u8 {
    lock();
    defer unlock();
    const cur = g_current orelse return a.alloc([]u8, 0);
    const sw = try chromiumSwitchesAlloc(a, &cur);
    errdefer freeSwitches(a, sw);
    const sig = try std.mem.join(g_alloc, "\n", sw);
    if (g_engine_sig) |old| g_alloc.free(old);
    g_engine_sig = sig;
    return sw;
}

/// Tests only: forget the installed configuration, so the HTTP client returns to
/// its default environment handling, as before installFromSettings.
pub fn resetForTesting() void {
    lock();
    defer unlock();
    if (g_current) |*old| old.deinit(g_alloc);
    g_current = null;
}

/// Call when the browser engine stops.
pub fn noteEngineStopped() void {
    lock();
    defer unlock();
    if (g_engine_sig) |old| g_alloc.free(old);
    g_engine_sig = null;
}

fn engineRestartRequiredLocked(a: Allocator) !bool {
    const sig = g_engine_sig orelse return false;
    const cur = g_current orelse return false;
    const sw = try chromiumSwitchesAlloc(a, &cur);
    defer freeSwitches(a, sw);
    const now = try std.mem.join(a, "\n", sw);
    defer a.free(now);
    return !std.mem.eql(u8, now, sig);
}

/// JSON object for `settings.get` (key "proxy_status").
pub fn statusJsonAlloc(a: Allocator) ![]u8 {
    lock();
    defer unlock();
    const cur: Resolved = g_current orelse .{};
    const restart = try engineRestartRequiredLocked(a);
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    var js: std.json.Stringify = .{ .writer = &out.writer };
    try js.beginObject();
    try js.objectField("mode");
    try js.write(@tagName(cur.mode));
    try js.objectField("source");
    try js.write(@tagName(cur.source));
    try js.objectField("http");
    try js.write(cur.http);
    try js.objectField("https");
    try js.write(cur.https);
    try js.objectField("no_proxy");
    try js.write(cur.no_proxy);
    try js.objectField("pac_url");
    try js.write(cur.pac_url);
    try js.objectField("problem");
    try js.write(cur.problem);
    try js.objectField("browser_restart_required");
    try js.write(restart);
    try js.endObject();
    return out.toOwnedSlice();
}

// ── Tests ────────────────────────────────────────────────────────────────────

const t = std.testing;

fn testEnv(pairs: []const [2][]const u8) !EnvMap {
    var env = EnvMap.init(t.allocator);
    errdefer env.deinit();
    for (pairs) |p| try env.put(p[0], p[1]);
    return env;
}

test "per-request proxy URL survives reload and direct requests allocate nothing" {
    resetForTesting();
    defer resetForTesting();
    var empty = std.heap.FixedBufferAllocator.init(&.{});
    try t.expectEqualStrings("", try requestUrlAlloc(empty.allocator(), "example.org", true, .direct));
    try installFromSettings(
        \\{"proxy":{"mode":"manual","url":"127.0.0.1:7890","no_proxy":"corp.example"}}
    );
    try t.expectEqualStrings("", try requestUrlAlloc(empty.allocator(), "dev.corp.example", true, .environment));
    const snapshot = try requestUrlAlloc(t.allocator, "example.org", true, .direct);
    defer t.allocator.free(snapshot);
    try installFromSettings(
        \\{"proxy":{"mode":"direct"}}
    );
    try t.expectEqualStrings("http://127.0.0.1:7890", snapshot);
    try t.expectEqualStrings("", try requestUrlAlloc(empty.allocator(), "example.org", true, .environment));
}

test "manual mode wins over the environment and keeps loopback direct" {
    var env = try testEnv(&.{.{ "HTTPS_PROXY", "http://env:1" }});
    defer env.deinit();
    var r = try resolveFromSettingsAlloc(t.allocator,
        \\{"settings":{"proxy":{"mode":"manual","url":"127.0.0.1:7890","no_proxy":"corp.example"}}}
    , &env);
    defer r.deinit(t.allocator);
    try t.expectEqual(Source.manual, r.source);
    try t.expectEqualStrings("http://127.0.0.1:7890", r.https);
    try t.expectEqualStrings("corp.example,localhost,127.0.0.1,::1", r.no_proxy);
    try t.expectEqualStrings("http://127.0.0.1:7890", try r.proxyForHost("api.github.com", true));
    try t.expectEqualStrings("", try r.proxyForHost("git.corp.example", true));
    try t.expectEqualStrings("", try r.proxyForHost("127.0.0.1", false));
    try t.expectEqualStrings("", try r.proxyForHost("[::1]", false));
}

test "inherit mode reads HTTP_PROXY, HTTPS_PROXY and NO_PROXY only" {
    var env = try testEnv(&.{ .{ "http_proxy", "http://h:1/" }, .{ "HTTPS_PROXY", "https://s:2" }, .{ "NO_PROXY", ".internal" } });
    defer env.deinit();
    var r = try resolveFromSettingsAlloc(t.allocator, "{}", &env);
    defer r.deinit(t.allocator);
    try t.expectEqual(Source.environment, r.source);
    try t.expectEqualStrings("http://h:1", r.http);
    try t.expectEqualStrings("https://s:2", r.https);
    try t.expectEqualStrings("", try r.proxyForHost("a.internal", true));
    try t.expectEqualStrings("https://s:2", try r.proxyForHost("example.com", true));

    var none_env = try testEnv(&.{});
    defer none_env.deinit();
    var n = try resolveFromSettingsAlloc(t.allocator, "{}", &none_env);
    defer n.deinit(t.allocator);
    try t.expectEqual(Source.none, n.source);
    try t.expectEqualStrings("", try n.proxyForHost("example.com", true));
}

test "SOCKS4, unknown schemes and ALL_PROXY give a problem, never a silent direct route" {
    var env = try testEnv(&.{.{ "ALL_PROXY", "socks5://127.0.0.1:1080" }});
    defer env.deinit();
    var r = try resolveFromSettingsAlloc(t.allocator, "{}", &env);
    defer r.deinit(t.allocator);
    try t.expect(std.mem.indexOf(u8, r.problem, "ALL_PROXY") != null);
    try t.expectError(error.ProxyMisconfigured, r.proxyForHost("example.com", true));
    try t.expectEqualStrings("", try r.proxyForHost("localhost", false));

    var empty = try testEnv(&.{});
    defer empty.deinit();
    var s = try resolveFromSettingsAlloc(t.allocator,
        \\{"proxy":{"mode":"manual","url":"socks4://127.0.0.1:1080"}}
    , &empty);
    defer s.deinit(t.allocator);
    try t.expect(std.mem.indexOf(u8, s.problem, "SOCKS") != null);
    try t.expectError(error.ProxyMisconfigured, s.proxyForHost("example.com", false));

    var env2 = try testEnv(&.{.{ "HTTPS_PROXY", "ftp://x:1" }});
    defer env2.deinit();
    var u = try resolveFromSettingsAlloc(t.allocator, "{}", &env2);
    defer u.deinit(t.allocator);
    try t.expect(std.mem.indexOf(u8, u.problem, "unsupported scheme") != null);

    var m = try resolveFromSettingsAlloc(t.allocator,
        \\{"proxy":{"mode":"manual"}}
    , &empty);
    defer m.deinit(t.allocator);
    try t.expect(m.problem.len > 0);
}

test "agent environment follows the mode" {
    var r_manual = try resolveAlloc(t.allocator, .{ .mode = "manual", .url = "http://p:3" }, &EnvMap.init(t.allocator));
    defer r_manual.deinit(t.allocator);
    var env = try testEnv(&.{ .{ "ALL_PROXY", "socks5://x:1" }, .{ "HOME", "/h" } });
    defer env.deinit();
    try applyToEnv(&r_manual, &env);
    try t.expectEqualStrings("http://p:3", env.get("HTTPS_PROXY").?);
    try t.expectEqualStrings("http://p:3", env.get("http_proxy").?);
    try t.expect(env.get("ALL_PROXY") == null);
    try t.expect(std.mem.indexOf(u8, env.get("NO_PROXY").?, "127.0.0.1") != null);

    var r_direct = try resolveAlloc(t.allocator, .{ .mode = "direct" }, &EnvMap.init(t.allocator));
    defer r_direct.deinit(t.allocator);
    try applyToEnv(&r_direct, &env);
    for (proxy_env_names) |k| try t.expect(env.get(k) == null);
    try t.expectEqualStrings("/h", env.get("HOME").?);
}

test "socks5 and socks5h proxy URLs pass for HTTP, agent environment and backend requests" {
    var empty = try testEnv(&.{});
    defer empty.deinit();
    for ([_][]const u8{ "socks5://127.0.0.1:1080", "SOCKS5H://user:pw@proxy.lan:9050/" }) |url| {
        var r = try resolveAlloc(t.allocator, .{ .mode = "manual", .url = url }, &empty);
        defer r.deinit(t.allocator);
        try t.expectEqualStrings("", r.problem);
        const want = std.mem.trimEnd(u8, url, "/");
        try t.expectEqualStrings(want, try r.proxyForHost("example.com", true));
        try t.expectEqualStrings(want, try r.proxyForHost("example.com", false));
        try t.expectEqualStrings("", try r.proxyForHost("127.0.0.1", false));
    }
    var env = try testEnv(&.{.{ "HTTPS_PROXY", "socks5h://127.0.0.1:1080" }});
    defer env.deinit();
    var e = try resolveFromSettingsAlloc(t.allocator, "{}", &env);
    defer e.deinit(t.allocator);
    try t.expectEqualStrings("", e.problem);
    try t.expectEqualStrings("socks5h://127.0.0.1:1080", e.https);
}

test "browser engine switches: proxy, PAC, direct and inherit without variables" {
    const a = t.allocator;
    var empty = try testEnv(&.{});
    defer empty.deinit();
    const cases = [_]struct { cfg: Config, want: []const u8 }{
        .{ .cfg = .{ .mode = "manual", .url = "http://p:3", .no_proxy = "a.b" }, .want = "--proxy-server=http://p:3\n--proxy-bypass-list=a.b;localhost;127.0.0.1;[::1]" },
        .{ .cfg = .{ .mode = "manual", .url = "http://p:3", .pac_url = "http://pac/x.pac" }, .want = "--proxy-pac-url=http://pac/x.pac\n--proxy-bypass-list=localhost;127.0.0.1;[::1]" },
        .{ .cfg = .{ .mode = "direct" }, .want = "--no-proxy-server" },
        .{ .cfg = .{}, .want = "--no-proxy-server" },
        .{ .cfg = .{ .mode = "manual", .url = "socks5://p:1" }, .want = "--proxy-server=socks5://p:1\n--proxy-bypass-list=localhost;127.0.0.1;[::1]" },
        .{ .cfg = .{ .mode = "manual", .url = "socks5h://p:1" }, .want = "--proxy-server=socks5://p:1\n--proxy-bypass-list=localhost;127.0.0.1;[::1]" },
        .{ .cfg = .{ .mode = "manual", .url = "socks4://p:1" }, .want = "" },
    };
    for (cases) |c| {
        var r = try resolveAlloc(a, c.cfg, &empty);
        defer r.deinit(a);
        const sw = try chromiumSwitchesAlloc(a, &r);
        defer freeSwitches(a, sw);
        const got = try std.mem.join(a, "\n", sw);
        defer a.free(got);
        try t.expectEqualStrings(c.want, got);
    }
    var env = try testEnv(&.{ .{ "HTTP_PROXY", "http://h:1" }, .{ "HTTPS_PROXY", "http://s:2" } });
    defer env.deinit();
    var r = try resolveAlloc(a, .{}, &env);
    defer r.deinit(a);
    const sw = try chromiumSwitchesAlloc(a, &r);
    defer freeSwitches(a, sw);
    try t.expectEqualStrings("--proxy-server=http=http://h:1;https=http://s:2", sw[0]);
}

test "NO_PROXY matching" {
    try t.expect(bypasses("*", "x.y"));
    try t.expect(bypasses(".example.com", "a.example.com"));
    try t.expect(bypasses("example.com:443", "example.com"));
    try t.expect(!bypasses("example.com", "badexample.com"));
    try t.expect(bypasses("::1", "[::1]"));
    try t.expect(isLoopbackHost("127.0.0.53"));
}
