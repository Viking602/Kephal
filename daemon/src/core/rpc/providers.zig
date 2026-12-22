//! providers.* RPC methods: model catalogs, connection tests, Magpie detection and
//! OpenCode OAuth. The logic lives in providers/catalog.zig, providers/magpie.zig and
//! providers/opencode_oauth.zig. Methods that call the network are blocking
//! (registry.zig): they run without actor_mu.
const std = @import("std");
const rpc = @import("registry.zig");
const catalog = @import("../../providers/catalog.zig");
const magpie = @import("../../providers/magpie.zig");
const oauth = @import("../../providers/opencode_oauth.zig");
const magpie_sync = @import("../../providers/magpie_sync.zig");
const Daemon = @import("../actor.zig").Daemon;
const http = @import("../../net/http.zig");
const Allocator = std.mem.Allocator;

pub const methods = [_]rpc.Method{
    .{ .method = "providers.fetch_models", .handle = fetchModels, .blocking = true },
    .{ .method = "providers.test_connection", .handle = testConnection, .blocking = true },
    .{ .method = "providers.detect_magpie", .handle = detectMagpie, .blocking = true },
    .{ .method = "providers.oauth.start", .handle = oauthStart, .blocking = true },
    .{ .method = "providers.oauth.logout", .handle = oauthLogout, .blocking = true },
    .{ .method = "providers.oauth.status", .handle = oauthStatus },
    .{ .method = "providers.oauth.cancel", .handle = oauthCancel },
};

const nowMs = @import("shared").time.awakeMs;

/// A settings provider: id and base URL.
const SettingsProvider = struct { id: []const u8 = "", base_url: []const u8 = "" };

/// Model providers from the settings JSON ({"settings":{...}} or the bare object).
fn settingsProviders(ar: Allocator, settings_json: []const u8) []const SettingsProvider {
    const root = std.json.parseFromSliceLeaky(std.json.Value, ar, settings_json, .{}) catch return &.{};
    if (root != .object) return &.{};
    const s = if (root.object.get("settings")) |v| (if (v == .object) v.object else root.object) else root.object;
    const list = s.get("model_providers") orelse return &.{};
    if (list != .array) return &.{};
    var out: std.ArrayList(SettingsProvider) = .empty;
    for (list.array.items) |it| {
        if (it != .object) continue;
        const id = it.object.get("id") orelse continue;
        const base = it.object.get("base_url");
        out.append(ar, .{
            .id = if (id == .string) id.string else "",
            .base_url = if (base != null and base.? == .string) base.?.string else "",
        }) catch break;
    }
    return out.items;
}

/// Fetches models. With auth_mode "oauth" it uses the stored OpenCode token and
/// retries once with a refreshed token after HTTP 401 (Go fetchProviderModels).
fn fetchWithAuth(ar: Allocator, d: *Daemon, p: catalog.FetchParams) catalog.FetchResult {
    if (!catalog.isOAuthMode(p.auth_mode)) return catalog.fetchModels(ar, p);
    const m = oauth.forDataDir(d.data_dir) catch |e| return .{ .err = @errorName(e) };
    var q = p;
    const b = m.resolveBearer(ar, p.provider_id, p.base_url, "") catch |e| return .{ .err = oauth.errorMessage(e) };
    q.api_key = b.access;
    q.headers = headersWithOrg(ar, p.headers, b.org_id) catch p.headers;
    const res = catalog.fetchModels(ar, q);
    if (res.status != 401) return res;
    const b2 = m.resolveBearer(ar, p.provider_id, p.base_url, b.access) catch return res;
    if (b2.access.len == 0 or std.mem.eql(u8, b2.access, b.access)) return res;
    q.api_key = b2.access;
    q.headers = headersWithOrg(ar, p.headers, b2.org_id) catch p.headers;
    return catalog.fetchModels(ar, q);
}

/// Go cloneHeadersWithOrg: drop Authorization and x-opencode-org-id, then set the org.
fn headersWithOrg(ar: Allocator, src: ?std.json.ArrayHashMap([]const u8), org_id: []const u8) !?std.json.ArrayHashMap([]const u8) {
    var out: std.json.ArrayHashMap([]const u8) = .{};
    if (src) |h| {
        var it = h.map.iterator();
        while (it.next()) |kv| {
            const k = std.mem.trim(u8, kv.key_ptr.*, " \t");
            if (std.ascii.eqlIgnoreCase(k, "authorization") or std.ascii.eqlIgnoreCase(k, "x-opencode-org-id")) continue;
            try out.map.put(ar, kv.key_ptr.*, kv.value_ptr.*);
        }
    }
    const org = std.mem.trim(u8, org_id, " \t");
    if (org.len > 0) try out.map.put(ar, "x-opencode-org-id", org);
    return out;
}

fn fetchModels(ctx: *const rpc.Ctx) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(ctx.a);
    defer arena.deinit();
    const ar = arena.allocator();
    const p = try parseLeaky(ctx, ar, catalog.FetchParams);
    return catalog.fetchResultJsonAlloc(ctx.a, fetchWithAuth(ar, ctx.daemon, p));
}

const TestParams = struct {
    provider_id: []const u8 = "",
    api: []const u8 = "",
    base_url: []const u8 = "",
    auth_mode: []const u8 = "",
    api_key: []const u8 = "",
    headers: ?std.json.ArrayHashMap([]const u8) = null,
    test_model: []const u8 = "",
};

fn testConnection(ctx: *const rpc.Ctx) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(ctx.a);
    defer arena.deinit();
    const ar = arena.allocator();
    const p = try parseLeaky(ctx, ar, TestParams);
    const started = nowMs();
    const result: catalog.TestResult = if (catalog.isMagpieProvider(p.provider_id, p.api))
        magpie.testResult(magpie.probe(ar, p.base_url, "custom", false, p.api_key, p.headers, 12_000))
    else if (catalog.normalizeApi(p.api) == .jev) blk: {
        const fp: catalog.FetchParams = .{
            .provider_id = p.provider_id,
            .api = p.api,
            .base_url = p.base_url,
            .auth_mode = p.auth_mode,
            .api_key = p.api_key,
            .headers = p.headers,
        };
        const fetched = fetchWithAuth(ar, ctx.daemon, fp);
        if (fetched.err.len == 0) break :blk catalog.testResultFromFetch(fetched, @max(1, nowMs() - started));
        if (fetched.status == 404 or fetched.status == 405 or fetched.status == 0) {
            const probed = catalog.probeJevSystemOne(ar, fp, p.test_model, @max(1, nowMs() - started));
            if (probed.ok or fetched.status == 404 or fetched.status == 405) break :blk probed;
        }
        break :blk catalog.testResultFromFetch(fetched, @max(1, nowMs() - started));
    } else catalog.testResultFromFetch(fetchWithAuth(ar, ctx.daemon, .{
        .provider_id = p.provider_id,
        .api = p.api,
        .base_url = p.base_url,
        .auth_mode = p.auth_mode,
        .api_key = p.api_key,
        .headers = p.headers,
    }), @max(1, nowMs() - started));
    return std.json.Stringify.valueAlloc(ctx.a, result, .{});
}

fn detectMagpie(ctx: *const rpc.Ctx) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(ctx.a);
    defer arena.deinit();
    const ar = arena.allocator();
    const P = struct { base_url: []const u8 = "", api_key: []const u8 = "", headers: ?std.json.ArrayHashMap([]const u8) = null };
    const p = try parseLeaky(ctx, ar, P);
    if (std.mem.trim(u8, p.base_url, " \t").len > 0)
        return magpie.statusJsonAlloc(ctx.a, magpie.probe(ar, p.base_url, "custom", false, p.api_key, p.headers, 6_000));
    // Local detection also syncs the found models into settings (Go detectLocalMagpie).
    const local = try magpie.resolveLocalConfig(ar, "");
    var st = magpie.probe(ar, local.base_url, local.source, local.config_found, "", null, 1_500);
    st.synced = syncMagpieSettings(ctx.daemon, ar, st);
    return magpie.statusJsonAlloc(ctx.a, st);
}

// -- Magpie auto-sync triggers (Go App.syncLocalMagpie) ----------------------

/// Go autoMagpieSync: on in the daemon, off in tests so that a test never probes
/// the Magpie gateway of the host. Tests that cover the trigger turn it on.
pub var auto_sync_enabled: bool = !@import("builtin").is_test;
/// A non-forced sync is skipped this soon after the last one (Go
/// localMagpieAutoSyncCooldown).
const auto_sync_cooldown_ms: i64 = 15_000;
var g_last_auto_sync_ms = std.atomic.Value(i64).init(0);

/// Detects the local Magpie gateway and merges its models into settings (Go
/// App.syncLocalMagpie). Runs without actor_mu. True when settings changed.
pub fn syncLocalMagpie(d: *Daemon, force: bool) bool {
    if (!auto_sync_enabled or std.mem.eql(u8, d.data_dir, ":memory:")) return false;
    const now = nowMs();
    const last = g_last_auto_sync_ms.load(.acquire);
    if (!force and last != 0 and now - last < auto_sync_cooldown_ms) return false;
    g_last_auto_sync_ms.store(now, .release);
    var arena = std.heap.ArenaAllocator.init(d.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const local = magpie.resolveLocalConfig(ar, "") catch return false;
    const st = magpie.probe(ar, local.base_url, local.source, local.config_found, "", null, 1_500);
    return syncMagpieSettings(d, ar, st);
}

/// Go probeRuntimes: a forced probe of all runtimes, or of one runtime that can
/// use a Magpie provider, syncs first.
pub fn syncOnForcedProbe(d: *Daemon, runtime: []const u8) bool {
    if (runtime.len > 0 and !magpie_sync.isMagpieAgent(runtime)) return false;
    return syncLocalMagpie(d, true);
}

/// Go WarmProbes: one sync in the background after the daemon starts. The
/// caller joins the thread before the daemon is freed.
pub fn startStartupSync(d: *Daemon) ?std.Thread {
    if (!auto_sync_enabled) return null;
    return std.Thread.spawn(@import("shared").worker_thread, startupSyncMain, .{d}) catch null;
}

fn startupSyncMain(d: *Daemon) void {
    _ = syncLocalMagpie(d, false);
}

/// Periodic silent background quota poller: warms runtime & custom provider
/// quotas shortly after daemon startup and refreshes them every 3 minutes,
/// broadcasting `QuotaUpdated` so the GUI shows up-to-date quotas on open
/// without auto-fetching on every click.
pub const QuotaPoller = struct {
    d: *Daemon,
    stop_flag: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    initial_delay_ms: i64 = 5_000,
    period_ms: i64 = 3 * 60_000,

    pub fn start(a: Allocator, d: *Daemon) !*QuotaPoller {
        const self = try a.create(QuotaPoller);
        errdefer a.destroy(self);
        self.* = .{ .d = d };
        self.thread = try std.Thread.spawn(@import("shared").worker_thread, loop, .{self});
        return self;
    }

    pub fn stop(self: *QuotaPoller, a: Allocator) void {
        self.stop_flag.store(true, .release);
        if (self.thread) |t| t.join();
        a.destroy(self);
    }

    fn wait(self: *QuotaPoller, ms: i64) bool {
        const lio = std.Io.Threaded.global_single_threaded.io();
        var left = ms;
        while (left > 0) {
            if (self.stop_flag.load(.acquire) or self.d.stopping.load(.acquire)) return false;
            const step = @min(left, 250);
            lio.sleep(.fromMilliseconds(step), .awake) catch {};
            left -= step;
        }
        return !self.stop_flag.load(.acquire) and !self.d.stopping.load(.acquire);
    }

    fn loop(self: *QuotaPoller) void {
        if (!self.wait(self.initial_delay_ms)) return;
        while (true) {
            self.d.refreshBackgroundQuotas();
            if (!self.wait(self.period_ms)) return;
        }
    }
};

/// Keep the merge and the targeted provider update under the same actor lock.
fn syncMagpieSettings(d: *Daemon, ar: Allocator, st: magpie.Status) bool {
    if (!st.running or st.models.len == 0) return false;
    const io = std.Io.Threaded.global_single_threaded.io();
    d.actor_mu.lockUncancelable(io);
    defer d.actor_mu.unlock(io);
    var root = std.json.parseFromSliceLeaky(std.json.Value, ar, d.settings_json, .{}) catch return false;
    if (root != .object) return false;
    const inner: *std.json.ObjectMap = if (root.object.getPtr("settings")) |v| (if (v.* == .object) &v.object else &root.object) else &root.object;
    const changed = (magpie_sync.applyProvider(ar, inner, st) catch return false) orelse return false;
    const next = std.json.Stringify.valueAlloc(ar, changed, .{}) catch return false;
    const res = d.handleCoreLocked("providers.save", "", next, false) catch return false;
    res.deinit(d.allocator);
    return true;
}

fn parseLeaky(ctx: *const rpc.Ctx, ar: Allocator, comptime P: type) !P {
    const raw = if (ctx.params_json.len > 0 and !std.mem.eql(u8, ctx.params_json, "null")) ctx.params_json else "{}";
    return std.json.parseFromSliceLeaky(P, ar, raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
}

const OAuthParams = struct { provider_id: []const u8 = "", base_url: []const u8 = "" };

fn statusJson(a: Allocator, st: oauth.Status) ![]u8 {
    return std.json.Stringify.valueAlloc(a, st, .{});
}

/// The OAuth status of one provider, or of every OAuth-capable settings provider.
/// Runs with actor_mu held, so it reads settings_json directly.
fn oauthStatus(ctx: *const rpc.Ctx) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(ctx.a);
    defer arena.deinit();
    const ar = arena.allocator();
    const p = try parseLeaky(ctx, ar, OAuthParams);
    const m = try oauth.forDataDir(ctx.daemon.data_dir);
    const pid = std.mem.trim(u8, p.provider_id, " \t");
    if (pid.len > 0) {
        const st = try m.status(ar, pid);
        var map: std.json.ArrayHashMap(oauth.Status) = .{};
        try map.map.put(ar, st.provider_id, st);
        return std.json.Stringify.valueAlloc(ctx.a, .{ .providers = map }, .{});
    }
    var ids: std.ArrayList([]const u8) = .empty;
    for (settingsProviders(ar, ctx.daemon.settings_json)) |sp| {
        if (oauth.providerSupportsOAuth(sp.id, sp.base_url)) try ids.append(ar, sp.id);
    }
    return m.allStatusesJsonAlloc(ctx.a, ids.items);
}

fn oauthStart(ctx: *const rpc.Ctx) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(ctx.a);
    defer arena.deinit();
    const ar = arena.allocator();
    const p = try parseLeaky(ctx, ar, OAuthParams);
    const pid = std.mem.trim(u8, p.provider_id, " \t");
    var base = std.mem.trim(u8, p.base_url, " \t");
    if (base.len == 0 and pid.len > 0) {
        const snap = try ctx.daemon.snapshotSettingsJsonAlloc();
        defer ctx.daemon.allocator.free(snap);
        for (settingsProviders(ar, try ar.dupe(u8, snap))) |sp| {
            if (std.ascii.eqlIgnoreCase(sp.id, pid)) {
                base = sp.base_url;
                break;
            }
        }
    }
    const m = try oauth.forDataDir(ctx.daemon.data_dir);
    return statusJson(ctx.a, try m.startLogin(ar, pid, base));
}

fn oauthCancel(ctx: *const rpc.Ctx) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(ctx.a);
    defer arena.deinit();
    const ar = arena.allocator();
    const p = try parseLeaky(ctx, ar, OAuthParams);
    const m = try oauth.forDataDir(ctx.daemon.data_dir);
    return statusJson(ctx.a, try m.cancelLogin(ar, p.provider_id));
}

fn oauthLogout(ctx: *const rpc.Ctx) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(ctx.a);
    defer arena.deinit();
    const ar = arena.allocator();
    const p = try parseLeaky(ctx, ar, OAuthParams);
    const m = try oauth.forDataDir(ctx.daemon.data_dir);
    return statusJson(ctx.a, try m.logout(ar, p.provider_id));
}

test "QuotaPoller starts and stops promptly without blocking shutdown" {
    const a = std.testing.allocator;
    const d = try Daemon.init(a, ":memory:", "0.1.0", "test-quota-poller", "");
    defer d.deinit();
    const poller = try QuotaPoller.start(a, d);
    poller.stop(a);
}

test {
    _ = @import("providers_tests.zig");
    _ = catalog;
    _ = magpie;
    _ = oauth;
    _ = magpie_sync;
    _ = http;
}
