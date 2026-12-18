//! OpenCode Console OAuth (device authorization) for providers.oauth.*.
//! Port of Go openCodeOAuthManager (internal/app/opencode_oauth.go, adcd38f).
//! Tokens live in <data_dir>/opencode-oauth.json (mode 0600), in the Go file format,
//! which the quota reader in providers.zig also reads.
const std = @import("std");
const builtin = @import("builtin");
const http = @import("../net/http.zig");
const catalog = @import("catalog.zig");
const Allocator = std.mem.Allocator;

pub const client_id = "kephal";
const grant_device = "urn:ietf:params:oauth:grant-type:device_code";
pub const file_name = "opencode-oauth.json";
const max_bytes: usize = 128 << 10;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}
fn nowMs() i64 {
    return std.Io.Clock.real.now(io()).toMilliseconds();
}

/// Go domain.SanitizeProviderSlug; "" maps to "opencode-go".
pub fn normalizeKeyAlloc(a: Allocator, provider_id: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var last_dash = false;
    for (std.mem.trim(u8, provider_id, " \t\r\n")) |ch0| {
        const ch = std.ascii.toLower(ch0);
        if ((ch >= 'a' and ch <= 'z') or (ch >= '0' and ch <= '9') or ch == '_') {
            try out.append(a, ch);
            last_dash = false;
        } else if (ch == '-' or ch == ' ' or ch == '.' or ch == '/') {
            if (!last_dash and out.items.len > 0) {
                try out.append(a, '-');
                last_dash = true;
            }
        }
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == '-') _ = out.pop();
    if (out.items.len == 0) {
        out.deinit(a);
        return a.dupe(u8, "opencode-go");
    }
    return out.toOwnedSlice(a);
}

/// Go domain.OpenCodeConsoleBaseURL.
pub fn consoleBaseAlloc(a: Allocator, provider_base_url: []const u8) ![]u8 {
    const default_console = "https://opencode.ai/console";
    const u = catalog.Url.parse(provider_base_url) orelse return a.dupe(u8, default_console);
    if (std.ascii.eqlIgnoreCase(u.host, "console.opencode.ai")) return a.dupe(u8, default_console);
    return std.fmt.allocPrint(a, "{s}/console", .{u.origin});
}

/// Go domain.ProviderSupportsOAuth.
pub fn providerSupportsOAuth(id: []const u8, base_url: []const u8) bool {
    const t = std.mem.trim(u8, id, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(t, "opencode-go") or std.ascii.startsWithIgnoreCase(t, "opencode-go-") or std.ascii.eqlIgnoreCase(t, "opencode")) return true;
    const u = catalog.Url.parse(base_url) orelse return false;
    return catalog.isOpenCodeHost(u.host) or catalog.isOpenCodeGoPath(u.path);
}

/// The verification link must stay on the console host (Go resolveOpenCodeVerificationURL).
fn verificationUrlAlloc(a: Allocator, server: []const u8, complete: []const u8, uri: []const u8) ![]u8 {
    const srv = catalog.Url.parse(server) orelse return error.InvalidConsoleUrl;
    var link = std.mem.trim(u8, complete, " \t\r\n");
    if (link.len == 0) link = std.mem.trim(u8, uri, " \t\r\n");
    if (link.len == 0) return error.EmptyVerificationUrl;
    if (std.mem.indexOf(u8, link, "://") != null) {
        const t = catalog.Url.parse(link) orelse return error.UnexpectedVerificationHost;
        const auth_start = std.mem.indexOf(u8, t.origin, "://").? + 3;
        if (std.mem.indexOfScalar(u8, t.origin[auth_start..], '@') != null) return error.UnexpectedVerificationHost;
        if (!std.ascii.eqlIgnoreCase(t.scheme, srv.scheme) or !std.ascii.eqlIgnoreCase(t.origin, srv.origin)) return error.UnexpectedVerificationHost;
        return a.dupe(u8, link);
    }
    if (link[0] == '/') return std.fmt.allocPrint(a, "{s}{s}", .{ srv.origin, link });
    return std.fmt.allocPrint(a, "{s}/{s}", .{ std.mem.trimEnd(u8, server, "/"), link });
}

/// Go computeTokenExpiryWindows: expiry and the refresh point 5 minutes (or half the lifetime) before it.
fn expiryWindows(now_ms: i64, expires_in_sec: f64) struct { expires_at: i64, refresh_after: i64 } {
    const secs = if (expires_in_sec <= 0) 3600 else expires_in_sec;
    var lifetime: i64 = @intFromFloat(@min(secs, 1e9) * 1000);
    if (lifetime < 5000) lifetime = 5000;
    var buffer: i64 = 5 * 60_000;
    if (buffer > @divTrunc(lifetime, 2)) buffer = @divTrunc(lifetime, 2);
    return .{ .expires_at = now_ms + lifetime, .refresh_after = now_ms + lifetime - buffer };
}

/// One stored credential (Go openCodeOAuthToken). All strings are owned by the manager.
pub const Token = struct {
    server: []const u8 = "",
    access: []const u8 = "",
    refresh: []const u8 = "",
    expires_at: i64 = 0,
    refresh_after: i64 = 0,
    account_id: []const u8 = "",
    email: []const u8 = "",
    org_id: []const u8 = "",
    org_name: []const u8 = "",
    updated_at: i64 = 0,
    needs_auth: bool = false,
    last_error: []const u8 = "",

    fn dupe(t: Token, a: Allocator) !Token {
        var out = t;
        inline for (.{ "server", "access", "refresh", "account_id", "email", "org_id", "org_name", "last_error" }) |f| {
            @field(out, f) = try a.dupe(u8, @field(t, f));
        }
        return out;
    }
    fn free(t: Token, a: Allocator) void {
        inline for (.{ "server", "access", "refresh", "account_id", "email", "org_id", "org_name", "last_error" }) |f| a.free(@field(t, f));
    }
};

const Job = struct {
    id: u64,
    state: []const u8 = "running",
    auth_url: []u8 = &.{},
    user_code: []u8 = &.{},
    message: []u8 = &.{},
    err: []u8 = &.{},
    cancelled: std.atomic.Value(bool) = .init(false),
    /// The poll thread ended while the job was still in the map (guarded by Manager.mu).
    /// Whoever removes such a job from the map frees it.
    thread_done: bool = false,

    fn setText(self: *Job, a: Allocator, field: enum { message, err }, text: []const u8) void {
        const dup = a.dupe(u8, text) catch return;
        switch (field) {
            .message => {
                a.free(self.message);
                self.message = dup;
            },
            .err => {
                a.free(self.err);
                self.err = dup;
            },
        }
    }
    fn free(self: *Job, a: Allocator) void {
        a.free(self.auth_url);
        a.free(self.user_code);
        a.free(self.message);
        a.free(self.err);
        a.destroy(self);
    }
};

/// The public, secret-free status of one provider (gui ProviderOAuthStatus).
pub const Status = struct {
    provider_id: []const u8 = "",
    connected: bool = false,
    email: []const u8 = "",
    account_id: []const u8 = "",
    org_id: []const u8 = "",
    org_name: []const u8 = "",
    server: []const u8 = "",
    expires_at: i64 = 0,
    needs_auth: bool = false,
    last_error: []const u8 = "",
    state: []const u8 = "",
    auth_url: []const u8 = "",
    user_code: []const u8 = "",
    message: []const u8 = "",
    @"error": []const u8 = "",
};

pub const Manager = struct {
    a: Allocator,
    mu: std.Io.Mutex = .init,
    /// Serializes refreshes and token writes (single-use refresh tokens).
    refresh_mu: std.Io.Mutex = .init,
    store_path: []u8,
    tokens: std.StringArrayHashMapUnmanaged(Token) = .empty,
    jobs: std.StringArrayHashMapUnmanaged(*Job) = .empty,
    next_job_id: u64 = 0,
    /// Lower bound of the poll interval. Tests lower it.
    min_poll_ms: i64 = 1000,
    http_timeout_ms: u32 = 20_000,

    pub fn init(a: Allocator, data_dir: []const u8) !*Manager {
        const m = try a.create(Manager);
        errdefer a.destroy(m);
        const dir = std.mem.trim(u8, data_dir, " \t\r\n");
        m.* = .{
            .a = a,
            .store_path = if (dir.len == 0 or std.mem.eql(u8, dir, ":memory:")) try a.dupe(u8, "") else try std.fs.path.join(a, &.{ dir, file_name }),
        };
        m.loadFromDisk();
        return m;
    }

    fn loadFromDisk(m: *Manager) void {
        if (m.store_path.len == 0) return;
        var arena = std.heap.ArenaAllocator.init(m.a);
        defer arena.deinit();
        const ar = arena.allocator();
        const raw = std.Io.Dir.cwd().readFileAlloc(io(), m.store_path, ar, .limited(max_bytes)) catch return;
        const Doc = struct { version: i64 = 0, providers: ?std.json.ArrayHashMap(Token) = null };
        const doc = std.json.parseFromSliceLeaky(Doc, ar, raw, .{ .ignore_unknown_fields = true }) catch return;
        const provs = doc.providers orelse return;
        var it = provs.map.iterator();
        while (it.next()) |kv| {
            const v = kv.value_ptr.*;
            if (std.mem.trim(u8, v.refresh, " ").len == 0 and std.mem.trim(u8, v.access, " ").len == 0 and !v.needs_auth) continue;
            const key = normalizeKeyAlloc(m.a, kv.key_ptr.*) catch continue;
            const tok = v.dupe(m.a) catch {
                m.a.free(key);
                continue;
            };
            m.putTokenLocked(key, tok) catch {};
        }
    }

    /// Takes ownership of key and tok.
    fn putTokenLocked(m: *Manager, key: []u8, tok: Token) !void {
        if (m.tokens.getPtr(key)) |old| {
            old.free(m.a);
            old.* = tok;
            m.a.free(key);
            return;
        }
        try m.tokens.put(m.a, key, tok);
    }

    fn persistLocked(m: *Manager) !void {
        if (m.store_path.len == 0) return;
        var arena = std.heap.ArenaAllocator.init(m.a);
        defer arena.deinit();
        const ar = arena.allocator();
        var map: std.json.ArrayHashMap(Token) = .{};
        var it = m.tokens.iterator();
        while (it.next()) |kv| try map.map.put(ar, kv.key_ptr.*, kv.value_ptr.*);
        const body = try std.json.Stringify.valueAlloc(ar, .{ .version = @as(i64, 1), .providers = map }, .{ .whitespace = .indent_2 });
        const full = try std.fmt.allocPrint(ar, "{s}\n", .{body});
        const tmp = try std.fmt.allocPrint(ar, "{s}.tmp", .{m.store_path});
        if (std.fs.path.dirname(m.store_path)) |d| try std.Io.Dir.cwd().createDirPath(io(), d);
        {
            const f = try std.Io.Dir.cwd().createFile(io(), tmp, .{
                .truncate = true,
                .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600),
            });
            defer f.close(io());
            var w = f.writerStreaming(io(), &.{});
            try w.interface.writeAll(full);
        }
        try std.Io.Dir.rename(std.Io.Dir.cwd(), tmp, std.Io.Dir.cwd(), m.store_path, io());
    }

    fn statusForLocked(m: *Manager, ar: Allocator, key: []const u8) !Status {
        var st: Status = .{ .provider_id = try ar.dupe(u8, key) };
        if (m.tokens.get(key)) |t| {
            st.email = try ar.dupe(u8, t.email);
            st.account_id = try ar.dupe(u8, t.account_id);
            st.org_id = try ar.dupe(u8, t.org_id);
            st.org_name = try ar.dupe(u8, t.org_name);
            st.server = try ar.dupe(u8, t.server);
            st.expires_at = t.expires_at;
            st.needs_auth = t.needs_auth;
            st.last_error = try ar.dupe(u8, t.last_error);
            st.connected = !t.needs_auth and std.mem.trim(u8, t.refresh, " ").len > 0 and std.mem.trim(u8, t.access, " ").len > 0;
        }
        if (m.jobs.get(key)) |j| {
            st.state = j.state;
            st.auth_url = try ar.dupe(u8, j.auth_url);
            st.user_code = try ar.dupe(u8, j.user_code);
            st.message = try ar.dupe(u8, j.message);
            st.@"error" = try ar.dupe(u8, j.err);
        }
        return st;
    }

    pub fn status(m: *Manager, ar: Allocator, provider_id: []const u8) !Status {
        const key = try normalizeKeyAlloc(ar, provider_id);
        m.mu.lockUncancelable(io());
        defer m.mu.unlock(io());
        return m.statusForLocked(ar, key);
    }

    /// {"providers":{key: status}} over stored tokens, jobs and the given provider IDs.
    pub fn allStatusesJsonAlloc(m: *Manager, a: Allocator, provider_ids: []const []const u8) ![]u8 {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const ar = arena.allocator();
        var map: std.json.ArrayHashMap(Status) = .{};
        m.mu.lockUncancelable(io());
        defer m.mu.unlock(io());
        for (m.tokens.keys()) |k| try map.map.put(ar, k, try m.statusForLocked(ar, k));
        for (m.jobs.keys()) |k| try map.map.put(ar, k, try m.statusForLocked(ar, k));
        for (provider_ids) |raw| {
            if (std.mem.trim(u8, raw, " \t").len == 0) continue;
            const k = try normalizeKeyAlloc(ar, raw);
            try map.map.put(ar, k, try m.statusForLocked(ar, k));
        }
        return std.json.Stringify.valueAlloc(a, .{ .providers = map }, .{});
    }

    fn postJson(m: *Manager, ar: Allocator, url: []const u8, payload: anytype, timeout_ms: u32) !http.Response {
        const body = try std.json.Stringify.valueAlloc(ar, payload, .{});
        return http.fetch(ar, .{
            .method = "POST",
            .url = url,
            .body = body,
            .headers = &.{
                .{ .name = "Accept", .value = "application/json" },
                .{ .name = "Content-Type", .value = "application/json" },
                .{ .name = "User-Agent", .value = catalog.user_agent },
            },
            .timeout_ms = @min(timeout_ms, m.http_timeout_ms),
            .max_body_bytes = max_bytes,
        });
    }

    fn getJson(m: *Manager, ar: Allocator, comptime T: type, url: []const u8, bearer: []const u8) !T {
        const auth = try std.fmt.allocPrint(ar, "Bearer {s}", .{bearer});
        const r = try http.fetch(ar, .{
            .url = url,
            .headers = &.{
                .{ .name = "Accept", .value = "application/json" },
                .{ .name = "User-Agent", .value = catalog.user_agent },
                .{ .name = "Authorization", .value = auth },
            },
            .timeout_ms = @min(8_000, m.http_timeout_ms),
            .max_body_bytes = max_bytes,
        });
        if (r.status < 200 or r.status >= 300) return error.HttpStatus;
        return std.json.parseFromSliceLeaky(T, ar, r.body, .{ .ignore_unknown_fields = true });
    }

    /// Starts device authorization and a background poll. Returns the status, or an
    /// error message in the "error" field when the console rejects the start.
    pub fn startLogin(m: *Manager, ar: Allocator, provider_id: []const u8, provider_base_url: []const u8) !Status {
        const key = try normalizeKeyAlloc(ar, provider_id);
        const server = std.mem.trimEnd(u8, try consoleBaseAlloc(ar, provider_base_url), "/");
        const url = try std.fmt.allocPrint(ar, "{s}/auth/device/code", .{server});
        const resp = m.postJson(ar, url, .{ .client_id = client_id, .supports_org_scope = true }, 15_000) catch |e|
            return m.failStart(ar, key, try std.fmt.allocPrint(ar, "failed to start OpenCode OAuth sign-in: {s}", .{@errorName(e)}));
        const Dev = struct {
            device_code: []const u8 = "",
            user_code: []const u8 = "",
            verification_uri: []const u8 = "",
            verification_uri_complete: []const u8 = "",
            expires_in: f64 = 0,
            interval: f64 = 0,
            @"error": []const u8 = "",
        };
        const dev = std.json.parseFromSliceLeaky(Dev, ar, resp.body, .{ .ignore_unknown_fields = true }) catch
            return m.failStart(ar, key, try std.fmt.allocPrint(ar, "OpenCode Console returned an invalid device response (HTTP {d})", .{resp.status}));
        const err_code = std.mem.trim(u8, dev.@"error", " \t");
        if (resp.status < 200 or resp.status >= 300 or err_code.len > 0) {
            return m.failStart(ar, key, if (err_code.len > 0)
                try std.fmt.allocPrint(ar, "OpenCode Console rejected sign-in start ({s})", .{err_code})
            else
                try std.fmt.allocPrint(ar, "OpenCode Console sign-in request failed (HTTP {d})", .{resp.status}));
        }
        const device_code = std.mem.trim(u8, dev.device_code, " \t");
        const user_code = std.mem.trim(u8, dev.user_code, " \t");
        if (device_code.len == 0 or user_code.len == 0) return m.failStart(ar, key, "OpenCode Console returned an incomplete device authorization code");
        const verify = verificationUrlAlloc(ar, server, dev.verification_uri_complete, dev.verification_uri) catch |e| switch (e) {
            error.EmptyVerificationUrl => return m.failStart(ar, key, "OpenCode Console returned an empty verification URL"),
            error.UnexpectedVerificationHost => return m.failStart(ar, key, "OpenCode Console returned a verification URL on an unexpected host"),
            else => return m.failStart(ar, key, "invalid OpenCode Console URL"),
        };
        const expires_in: i64 = if (dev.expires_in > 0) @intFromFloat(@min(dev.expires_in, 86_400)) else 600;
        var interval_ms: i64 = if (dev.interval > 0) @intFromFloat(@min(dev.interval, 60) * 1000) else 5000;
        interval_ms = std.math.clamp(interval_ms, m.min_poll_ms, 60_000);

        const job = try m.a.create(Job);
        job.* = .{ .id = 0 };
        errdefer job.free(m.a);
        job.auth_url = try m.a.dupe(u8, verify);
        job.user_code = try m.a.dupe(u8, user_code);
        job.message = try m.a.dupe(u8, "Open the OpenCode Console link, confirm the code, and select a workspace with Go.");
        const poll = try m.a.create(PollArgs);
        errdefer m.a.destroy(poll);
        poll.* = .{
            .m = m,
            .key = try m.a.dupe(u8, key),
            .server = try m.a.dupe(u8, server),
            .device_code = try m.a.dupe(u8, device_code),
            .interval_ms = interval_ms,
            .deadline_ms = nowMs() + expires_in * 1000,
            .job = job,
        };
        errdefer {
            m.a.free(poll.key);
            m.a.free(poll.server);
            m.a.free(poll.device_code);
        }
        const map_key = try m.a.dupe(u8, key);
        errdefer m.a.free(map_key);
        m.mu.lockUncancelable(io());
        m.jobs.ensureUnusedCapacity(m.a, 1) catch |e| {
            m.mu.unlock(io());
            return e;
        };
        // No error return after this point: the map owns the job.
        m.next_job_id += 1;
        job.id = m.next_job_id;
        if (m.jobs.getPtr(key)) |slot| {
            m.replaceJobLocked(slot.*);
            slot.* = job;
            m.a.free(map_key);
        } else {
            m.jobs.putAssumeCapacity(map_key, job);
        }
        m.mu.unlock(io());
        if (std.Thread.spawn(.{}, pollDeviceToken, .{poll})) |t| {
            t.detach();
        } else |e| {
            m.finishJob(poll, "failed", "OpenCode sign-in could not start.", @errorName(e));
            m.releaseJob(poll);
            poll.deinit(m.a);
        }
        m.mu.lockUncancelable(io());
        defer m.mu.unlock(io());
        return m.statusForLocked(ar, key) catch .{ .provider_id = key, .state = "running" };
    }

    /// Records a failed start as an ended job, so that the status poll shows the error.
    fn failStart(m: *Manager, ar: Allocator, key: []const u8, msg: []const u8) Status {
        const fallback: Status = .{ .provider_id = key, .state = "failed", .@"error" = msg, .message = msg };
        const job = m.a.create(Job) catch return fallback;
        job.* = .{ .id = 0, .state = "failed", .thread_done = true };
        job.message = m.a.dupe(u8, msg) catch &.{};
        job.err = m.a.dupe(u8, msg) catch &.{};
        m.mu.lockUncancelable(io());
        defer m.mu.unlock(io());
        m.next_job_id += 1;
        job.id = m.next_job_id;
        if (m.jobs.getPtr(key)) |slot| {
            m.replaceJobLocked(slot.*);
            slot.* = job;
        } else {
            const k = m.a.dupe(u8, key) catch {
                job.free(m.a);
                return fallback;
            };
            m.jobs.put(m.a, k, job) catch {
                m.a.free(k);
                job.free(m.a);
                return fallback;
            };
        }
        return m.statusForLocked(ar, key) catch fallback;
    }

    const PollArgs = struct {
        m: *Manager,
        key: []u8,
        server: []u8,
        device_code: []u8,
        interval_ms: i64,
        deadline_ms: i64,
        job: *Job,

        fn deinit(p: *PollArgs, a: Allocator) void {
            a.free(p.key);
            a.free(p.server);
            a.free(p.device_code);
            a.destroy(p);
        }
    };

    /// Sets the end state of a job, unless a newer job replaced it.
    fn finishJob(m: *Manager, p: *PollArgs, state: []const u8, msg: []const u8, err_msg: []const u8) void {
        m.mu.lockUncancelable(io());
        defer m.mu.unlock(io());
        const cur = m.jobs.get(p.key) orelse return;
        if (cur != p.job) return;
        if (!std.mem.eql(u8, cur.state, "running")) return;
        cur.state = state;
        cur.setText(m.a, .message, msg);
        cur.setText(m.a, .err, err_msg);
    }

    /// True when the job is still the current one and not cancelled.
    fn jobLive(m: *Manager, p: *PollArgs) bool {
        if (p.job.cancelled.load(.acquire)) return false;
        m.mu.lockUncancelable(io());
        defer m.mu.unlock(io());
        const cur = m.jobs.get(p.key) orelse return false;
        return cur == p.job and std.mem.eql(u8, cur.state, "running");
    }

    /// Called when a poll thread ends. A job that left the map is freed here; a job
    /// that is still in the map is freed later by whoever removes it.
    fn releaseJob(m: *Manager, p: *PollArgs) void {
        m.mu.lockUncancelable(io());
        defer m.mu.unlock(io());
        const still = if (m.jobs.get(p.key)) |cur| cur == p.job else false;
        if (still) p.job.thread_done = true else p.job.free(m.a);
    }

    /// Cancels a job that leaves the map. Frees it when its poll thread already ended.
    fn replaceJobLocked(m: *Manager, old: *Job) void {
        old.cancelled.store(true, .release);
        if (old.thread_done) old.free(m.a);
    }

    fn pollDeviceToken(p: *PollArgs) void {
        const m = p.m;
        defer {
            m.releaseJob(p);
            p.deinit(m.a);
        }
        var wait = p.interval_ms;
        while (true) {
            // Wait in short steps, so cancel and expiry stop the poll quickly.
            var left = @min(wait, p.deadline_ms - nowMs());
            if (left <= 0) return m.finishJob(p, "failed", "OpenCode sign-in code expired. Start sign-in again.", "expired_token");
            while (left > 0) {
                if (!m.jobLive(p)) return;
                const step = @min(left, 100);
                io().sleep(.fromMilliseconds(step), .awake) catch {};
                left -= step;
            }
            if (!m.jobLive(p)) return;
            if (nowMs() > p.deadline_ms) return m.finishJob(p, "failed", "OpenCode sign-in code expired. Start sign-in again.", "expired_token");

            var arena = std.heap.ArenaAllocator.init(m.a);
            defer arena.deinit();
            const ar = arena.allocator();
            const url = std.fmt.allocPrint(ar, "{s}/auth/device/token", .{p.server}) catch return;
            const resp = m.postJson(ar, url, .{ .grant_type = grant_device, .device_code = p.device_code, .client_id = client_id }, 15_000) catch continue;
            const Tok = struct {
                access_token: []const u8 = "",
                refresh_token: []const u8 = "",
                expires_in: f64 = 0,
                org_id: ?[]const u8 = null,
                @"error": []const u8 = "",
            };
            const tok = std.json.parseFromSliceLeaky(Tok, ar, resp.body, .{ .ignore_unknown_fields = true }) catch {
                if (resp.status >= 500) continue;
                const msg = std.fmt.allocPrint(ar, "OpenCode Console returned an invalid token response (HTTP {d}).", .{resp.status}) catch "invalid token response";
                return m.finishJob(p, "failed", msg, "invalid_response");
            };
            const code = std.mem.trim(u8, tok.@"error", " \t");
            if (code.len > 0) {
                if (std.mem.eql(u8, code, "authorization_pending")) continue;
                if (std.mem.eql(u8, code, "slow_down")) {
                    wait = @min(wait + 5000, 60_000);
                    continue;
                }
                if (std.mem.eql(u8, code, "access_denied")) return m.finishJob(p, "failed", "OpenCode sign-in was denied in the browser.", code);
                if (std.mem.eql(u8, code, "expired_token")) return m.finishJob(p, "failed", "OpenCode sign-in code expired. Start sign-in again.", code);
                const msg = std.fmt.allocPrint(ar, "OpenCode sign-in failed ({s}).", .{code}) catch "OpenCode sign-in failed.";
                return m.finishJob(p, "failed", msg, code);
            }
            if (resp.status < 200 or resp.status >= 300) {
                const msg = std.fmt.allocPrint(ar, "OpenCode sign-in failed (HTTP {d}).", .{resp.status}) catch "OpenCode sign-in failed.";
                const ec = std.fmt.allocPrint(ar, "http_{d}", .{resp.status}) catch "http";
                return m.finishJob(p, "failed", msg, ec);
            }
            const access = std.mem.trim(u8, tok.access_token, " \t");
            const refresh = std.mem.trim(u8, tok.refresh_token, " \t");
            if (access.len == 0 or refresh.len == 0) return m.finishJob(p, "failed", "OpenCode Console returned incomplete OAuth credentials.", "invalid_token");
            const now = nowMs();
            const win = expiryWindows(now, tok.expires_in);
            var rec: Token = .{
                .server = p.server,
                .access = access,
                .refresh = refresh,
                .expires_at = win.expires_at,
                .refresh_after = win.refresh_after,
                .updated_at = @divTrunc(now, 1000),
                .org_id = if (tok.org_id) |o| std.mem.trim(u8, o, " \t") else "",
            };
            m.populateAccount(ar, &rec);
            m.saveFromJob(p, rec);
            return;
        }
    }

    /// Best-effort account and workspace lookup. A failure keeps the sign-in.
    fn populateAccount(m: *Manager, ar: Allocator, rec: *Token) void {
        const User = struct { id: []const u8 = "", email: []const u8 = "" };
        const Org = struct { id: []const u8 = "", name: []const u8 = "" };
        const user_url = std.fmt.allocPrint(ar, "{s}/api/user", .{rec.server}) catch return;
        if (m.getJson(ar, User, user_url, rec.access)) |u| {
            if (std.mem.trim(u8, u.id, " ").len > 0) rec.account_id = std.mem.trim(u8, u.id, " ");
            if (std.mem.trim(u8, u.email, " ").len > 0) rec.email = std.mem.trim(u8, u.email, " ");
        } else |_| {}
        const orgs_url = std.fmt.allocPrint(ar, "{s}/api/orgs", .{rec.server}) catch return;
        const orgs = m.getJson(ar, []Org, orgs_url, rec.access) catch return;
        if (orgs.len == 0) return;
        if (rec.org_id.len > 0) {
            for (orgs) |o| if (std.mem.eql(u8, std.mem.trim(u8, o.id, " "), rec.org_id)) {
                rec.org_name = std.mem.trim(u8, o.name, " ");
                break;
            };
            return;
        }
        std.mem.sort(Org, orgs, {}, struct {
            fn less(_: void, x: Org, y: Org) bool {
                const o = std.ascii.orderIgnoreCase(std.mem.trim(u8, x.name, " "), std.mem.trim(u8, y.name, " "));
                if (o != .eq) return o == .lt;
                return std.mem.order(u8, x.id, y.id) == .lt;
            }
        }.less);
        rec.org_id = std.mem.trim(u8, orgs[0].id, " ");
        rec.org_name = std.mem.trim(u8, orgs[0].name, " ");
    }

    fn saveFromJob(m: *Manager, p: *PollArgs, rec: Token) void {
        m.refresh_mu.lockUncancelable(io());
        defer m.refresh_mu.unlock(io());
        m.mu.lockUncancelable(io());
        defer m.mu.unlock(io());
        const cur = m.jobs.get(p.key) orelse return;
        if (cur != p.job or p.job.cancelled.load(.acquire)) return;
        const key = m.a.dupe(u8, p.key) catch return;
        const tok = rec.dupe(m.a) catch {
            m.a.free(key);
            return;
        };
        m.putTokenLocked(key, tok) catch {
            m.a.free(key);
            tok.free(m.a);
            return;
        };
        if (m.persistLocked()) |_| {
            cur.state = "succeeded";
            cur.setText(m.a, .message, "Signed in to OpenCode.");
            cur.setText(m.a, .err, "");
        } else |e| {
            cur.state = "failed";
            var buf: [160]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "Failed to save OpenCode OAuth credentials: {s}", .{@errorName(e)}) catch "Failed to save OpenCode OAuth credentials.";
            cur.setText(m.a, .message, msg);
            cur.setText(m.a, .err, @errorName(e));
        }
    }

    pub fn cancelLogin(m: *Manager, ar: Allocator, provider_id: []const u8) !Status {
        const key = try normalizeKeyAlloc(ar, provider_id);
        m.mu.lockUncancelable(io());
        defer m.mu.unlock(io());
        if (m.jobs.get(key)) |j| {
            j.cancelled.store(true, .release);
            if (std.mem.eql(u8, j.state, "running")) {
                j.state = "cancelled";
                j.setText(m.a, .message, "OpenCode sign-in cancelled.");
                j.setText(m.a, .err, "");
            }
        }
        return m.statusForLocked(ar, key);
    }

    /// Removes the credential and revokes the refresh token (best effort, RFC 7009).
    pub fn logout(m: *Manager, ar: Allocator, provider_id: []const u8) !Status {
        const key = try normalizeKeyAlloc(ar, provider_id);
        var refresh: []const u8 = "";
        var server: []const u8 = "";
        var st: Status = undefined;
        {
            m.refresh_mu.lockUncancelable(io());
            defer m.refresh_mu.unlock(io());
            m.mu.lockUncancelable(io());
            defer m.mu.unlock(io());
            if (m.jobs.fetchSwapRemove(key)) |kv| {
                m.replaceJobLocked(kv.value);
                m.a.free(kv.key);
            }
            if (m.tokens.fetchSwapRemove(key)) |kv| {
                refresh = try ar.dupe(u8, std.mem.trim(u8, kv.value.refresh, " "));
                server = try ar.dupe(u8, std.mem.trimEnd(u8, std.mem.trim(u8, kv.value.server, " "), "/"));
                kv.value.free(m.a);
                m.a.free(kv.key);
            }
            m.persistLocked() catch {};
            st = try m.statusForLocked(ar, key);
        }
        if (refresh.len > 0) {
            if (server.len == 0) server = std.mem.trimEnd(u8, try consoleBaseAlloc(ar, ""), "/");
            const url = try std.fmt.allocPrint(ar, "{s}/auth/oauth/revoke", .{server});
            _ = m.postJson(ar, url, .{ .token = refresh, .token_type_hint = "refresh_token", .client_id = client_id }, 5_000) catch {};
        }
        return st;
    }

    pub const Bearer = struct { access: []const u8, org_id: []const u8 };

    /// A valid access token for the provider. Refreshes it when it is due, or when
    /// stale_access is the stored token (the upstream rejected it).
    pub fn resolveBearer(m: *Manager, ar: Allocator, provider_id: []const u8, provider_base_url: []const u8, stale_access: []const u8) !Bearer {
        return m.resolveBearerWithPost(ar, provider_id, provider_base_url, stale_access, null);
    }

    /// Keep one refresh lock and token store when a caller supplies its own HTTP transport.
    pub fn resolveBearerWithPost(m: *Manager, ar: Allocator, provider_id: []const u8, provider_base_url: []const u8, stale_access: []const u8, comptime post: anytype) !Bearer {
        const key = try normalizeKeyAlloc(ar, provider_id);
        m.refresh_mu.lockUncancelable(io());
        defer m.refresh_mu.unlock(io());
        var tok: Token = blk: {
            m.mu.lockUncancelable(io());
            defer m.mu.unlock(io());
            const t = m.tokens.get(key) orelse return error.OAuthNotSignedIn;
            break :blk try t.dupe(ar);
        };
        if (std.mem.trim(u8, tok.refresh, " ").len == 0) return error.OAuthNotSignedIn;
        if (tok.needs_auth) return error.OAuthExpired;
        var server = std.mem.trimEnd(u8, std.mem.trim(u8, tok.server, " "), "/");
        const supplied = @TypeOf(post) != @TypeOf(null);
        if (supplied and !std.ascii.eqlIgnoreCase(server, try consoleBaseAlloc(ar, provider_base_url))) return error.OAuthServerChanged;
        const now = nowMs();
        const stale = std.mem.trim(u8, stale_access, " ");
        const needs = tok.access.len == 0 or (tok.refresh_after > 0 and now >= tok.refresh_after) or
            (tok.expires_at > 0 and now >= tok.expires_at) or (stale.len > 0 and std.mem.eql(u8, tok.access, stale));
        if (!needs) return .{ .access = tok.access, .org_id = tok.org_id };
        if (server.len == 0) server = std.mem.trimEnd(u8, try consoleBaseAlloc(ar, provider_base_url), "/");
        const url = try std.fmt.allocPrint(ar, "{s}/auth/device/token", .{server});
        const payload = .{ .grant_type = "refresh_token", .refresh_token = tok.refresh, .client_id = client_id };
        const resp = (if (!supplied)
            m.postJson(ar, url, payload, 15_000)
        else
            post(ar, url, try std.json.Stringify.valueAlloc(ar, payload, .{}), @min(15_000, m.http_timeout_ms))) catch |e| {
            // An access token that has not expired and was not rejected stays usable.
            if (stale.len == 0 and tok.access.len > 0 and tok.expires_at > now) return .{ .access = tok.access, .org_id = tok.org_id };
            return e;
        };
        const Refreshed = struct { access_token: []const u8 = "", refresh_token: []const u8 = "", expires_in: f64 = 0, org_id: ?[]const u8 = null, @"error": []const u8 = "" };
        const r = std.json.parseFromSliceLeaky(Refreshed, ar, resp.body, .{ .ignore_unknown_fields = true }) catch return error.OAuthRefreshInvalid;
        if (resp.status == 400 and std.ascii.eqlIgnoreCase(std.mem.trim(u8, r.@"error", " "), "invalid_grant")) {
            tok.access = "";
            tok.needs_auth = true;
            tok.last_error = "Session expired or revoked. Sign in again.";
            tok.updated_at = @divTrunc(now, 1000);
            m.storeToken(key, tok) catch {};
            return error.OAuthExpired;
        }
        if (resp.status < 200 or resp.status >= 300 or std.mem.trim(u8, r.@"error", " ").len > 0) return error.OAuthRefreshFailed;
        const na = std.mem.trim(u8, r.access_token, " ");
        const nr = std.mem.trim(u8, r.refresh_token, " ");
        if (na.len == 0 or nr.len == 0) return error.OAuthRefreshIncomplete;
        const win = expiryWindows(now, r.expires_in);
        tok.access = na;
        tok.refresh = nr;
        tok.expires_at = win.expires_at;
        tok.refresh_after = win.refresh_after;
        tok.needs_auth = false;
        tok.last_error = "";
        tok.updated_at = @divTrunc(now, 1000);
        if (r.org_id) |o| if (std.mem.trim(u8, o, " ").len > 0 and !std.mem.eql(u8, std.mem.trim(u8, o, " "), tok.org_id)) {
            tok.org_id = std.mem.trim(u8, o, " ");
            tok.org_name = "";
        };
        // Persist the rotated refresh token before the lock goes.
        try m.storeToken(key, tok);
        return .{ .access = tok.access, .org_id = tok.org_id };
    }

    fn storeToken(m: *Manager, key: []const u8, tok: Token) !void {
        m.mu.lockUncancelable(io());
        defer m.mu.unlock(io());
        const k = try m.a.dupe(u8, key);
        const t = tok.dupe(m.a) catch |e| {
            m.a.free(k);
            return e;
        };
        m.putTokenLocked(k, t) catch |e| {
            m.a.free(k);
            t.free(m.a);
            return e;
        };
        try m.persistLocked();
    }
};

/// One manager per data dir for the process lifetime. Poll threads hold it, so it is never freed.
var g_mu: std.Io.Mutex = .init;
var g_managers: std.StringArrayHashMapUnmanaged(*Manager) = .empty;

pub fn forDataDir(data_dir: []const u8) !*Manager {
    const a = std.heap.c_allocator;
    g_mu.lockUncancelable(io());
    defer g_mu.unlock(io());
    if (g_managers.get(data_dir)) |m| return m;
    const m = try Manager.init(a, data_dir);
    try g_managers.put(a, try a.dupe(u8, data_dir), m);
    return m;
}

pub fn errorMessage(e: anyerror) []const u8 {
    return switch (e) {
        error.OAuthNotSignedIn => "OpenCode OAuth is not signed in. Sign in from Settings -> Model Providers.",
        error.OAuthExpired => "OpenCode OAuth session expired or was revoked. Please sign in again.",
        error.OAuthRefreshInvalid => "OpenCode OAuth refresh returned an invalid response",
        error.OAuthRefreshIncomplete => "OpenCode OAuth refresh returned incomplete credentials",
        error.OAuthRefreshFailed => "OpenCode OAuth refresh failed",
        else => @errorName(e),
    };
}

// ── Tests ────────────────────────────────────────────────────────────────────

const FakeConsole = struct {
    polls: std.atomic.Value(u32) = .init(0),
    revoked: std.atomic.Value(bool) = .init(false),
    refreshes: std.atomic.Value(u32) = .init(0),
    deny: bool = false,

    fn handle(ctx: *anyopaque, req: http.HttpRequest, fd: std.c.fd_t) void {
        const self: *FakeConsole = @ptrCast(@alignCast(ctx));
        const a = std.heap.c_allocator;
        const json = "application/json";
        if (std.mem.eql(u8, req.target, "/console/auth/device/code")) {
            return http.LoopbackServer.writeResponse(a, fd, 200, json,
                \\{"device_code":"dev-1","user_code":"ABCD-EFGH","verification_uri":"/console/device","verification_uri_complete":"/console/device?code=ABCD-EFGH","expires_in":60,"interval":1}
            );
        }
        if (std.mem.eql(u8, req.target, "/console/auth/device/token")) {
            if (std.mem.indexOf(u8, req.body, "refresh_token\",\"refresh_token") != null or std.mem.indexOf(u8, req.body, "\"grant_type\":\"refresh_token\"") != null) {
                _ = self.refreshes.fetchAdd(1, .monotonic);
                return http.LoopbackServer.writeResponse(a, fd, 200, json,
                    \\{"access_token":"acc-2","refresh_token":"ref-2","expires_in":3600}
                );
            }
            const n = self.polls.fetchAdd(1, .monotonic);
            if (self.deny) return http.LoopbackServer.writeResponse(a, fd, 400, json, "{\"error\":\"access_denied\"}");
            if (n == 0) return http.LoopbackServer.writeResponse(a, fd, 400, json, "{\"error\":\"authorization_pending\"}");
            return http.LoopbackServer.writeResponse(a, fd, 200, json,
                \\{"access_token":"acc-1","refresh_token":"ref-1","expires_in":3600}
            );
        }
        if (std.mem.eql(u8, req.target, "/console/api/user")) {
            return http.LoopbackServer.writeResponse(a, fd, 200, json, "{\"id\":\"u-1\",\"email\":\"dev@example.test\"}");
        }
        if (std.mem.eql(u8, req.target, "/console/api/orgs")) {
            return http.LoopbackServer.writeResponse(a, fd, 200, json, "[{\"id\":\"o-b\",\"name\":\"Beta\"},{\"id\":\"o-a\",\"name\":\"alpha\"}]");
        }
        if (std.mem.eql(u8, req.target, "/console/auth/oauth/revoke")) {
            self.revoked.store(true, .release);
            return http.LoopbackServer.writeResponse(a, fd, 200, json, "{}");
        }
        http.LoopbackServer.writeResponse(a, fd, 404, json, "{}");
    }
};

fn waitState(m: *Manager, ar: Allocator, pid: []const u8, want: []const u8) !Status {
    var i: usize = 0;
    while (i < 100) : (i += 1) {
        const st = try m.status(ar, pid);
        if (std.mem.eql(u8, st.state, want)) return st;
        io().sleep(.fromMilliseconds(50), .awake) catch {};
    }
    return error.Timeout;
}

test "opencode oauth: device sign-in, status, refresh and logout against a fake console" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", ar);

    var fake: FakeConsole = .{};
    const srv = try http.LoopbackServer.start(std.heap.c_allocator, &fake, FakeConsole.handle);
    defer srv.stop();
    const base = try std.fmt.allocPrint(ar, "http://127.0.0.1:{d}/zen/go/v1", .{srv.port});

    const m = try Manager.init(std.heap.c_allocator, dir);
    m.min_poll_ms = 50;
    const started = try m.startLogin(ar, "OpenCode Go", base);
    try std.testing.expectEqualStrings("opencode-go", started.provider_id);
    try std.testing.expectEqualStrings("running", started.state);
    try std.testing.expectEqualStrings("ABCD-EFGH", started.user_code);
    try std.testing.expect(std.mem.endsWith(u8, started.auth_url, "/console/device?code=ABCD-EFGH"));

    const done = try waitState(m, ar, "opencode-go", "succeeded");
    try std.testing.expect(done.connected);
    try std.testing.expectEqualStrings("dev@example.test", done.email);
    try std.testing.expectEqualStrings("o-a", done.org_id);
    try std.testing.expectEqualStrings("alpha", done.org_name);
    try std.testing.expect(fake.polls.load(.monotonic) >= 2);

    // The token file uses the Go format and a fresh manager reads it back.
    const raw = try tmp.dir.readFileAlloc(std.testing.io, file_name, ar, .limited(1 << 20));
    try std.testing.expect(std.mem.indexOf(u8, raw, "\"refresh\": \"ref-1\"") != null);
    const m2 = try Manager.init(std.heap.c_allocator, dir);
    const again = try m2.status(ar, "opencode-go");
    try std.testing.expect(again.connected);
    const all = try m2.allStatusesJsonAlloc(ar, &.{"other"});
    try std.testing.expect(std.mem.indexOf(u8, all, "\"opencode-go\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, all, "\"other\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, all, "ref-1") == null);

    // A rejected access token triggers a refresh; the rotated token is persisted.
    const b1 = try m.resolveBearer(ar, "opencode-go", base, "");
    try std.testing.expectEqualStrings("acc-1", b1.access);
    const b2 = try m.resolveBearer(ar, "opencode-go", base, "acc-1");
    try std.testing.expectEqualStrings("acc-2", b2.access);
    try std.testing.expectEqual(@as(u32, 1), fake.refreshes.load(.monotonic));

    const out = try m.logout(ar, "opencode-go");
    try std.testing.expect(!out.connected);
    try std.testing.expect(fake.revoked.load(.acquire));
    try std.testing.expectError(error.OAuthNotSignedIn, m.resolveBearer(ar, "opencode-go", base, ""));
}

test "opencode oauth: cancel and denial end the job" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    var fake: FakeConsole = .{ .deny = true };
    const srv = try http.LoopbackServer.start(std.heap.c_allocator, &fake, FakeConsole.handle);
    defer srv.stop();
    const base = try std.fmt.allocPrint(ar, "http://127.0.0.1:{d}/inference/go", .{srv.port});
    const m = try Manager.init(std.heap.c_allocator, "");
    m.min_poll_ms = 50;
    _ = try m.startLogin(ar, "opencode-go", base);
    const denied = try waitState(m, ar, "opencode-go", "failed");
    try std.testing.expectEqualStrings("access_denied", denied.@"error");

    m.min_poll_ms = 5000;
    _ = try m.startLogin(ar, "opencode-go", base);
    const cancelled = try m.cancelLogin(ar, "opencode-go");
    try std.testing.expectEqualStrings("cancelled", cancelled.state);
    try std.testing.expect(!cancelled.connected);
}

test "opencode oauth helpers" {
    const a = std.testing.allocator;
    const k = try normalizeKeyAlloc(a, " OpenCode.Go//x ");
    defer a.free(k);
    try std.testing.expectEqualStrings("opencode-go-x", k);
    const c = try consoleBaseAlloc(a, "https://opencode.ai/zen/go/v1");
    defer a.free(c);
    try std.testing.expectEqualStrings("https://opencode.ai/console", c);
    try std.testing.expect(providerSupportsOAuth("my", "https://opencode.ai/inference/go"));
    try std.testing.expect(!providerSupportsOAuth("my", "https://api.openai.com/v1"));
    try std.testing.expectError(error.UnexpectedVerificationHost, verificationUrlAlloc(a, "https://opencode.ai/console", "https://evil.test/x", ""));
    const w = expiryWindows(0, 3600);
    try std.testing.expectEqual(@as(i64, 3_600_000), w.expires_at);
    try std.testing.expectEqual(@as(i64, 3_300_000), w.refresh_after);
}
