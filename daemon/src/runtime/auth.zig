//! Per-runtime account/login and quota probing,
//! ported from Go `backend/internal/runtime/{codex/auth_local.go,codex_auth.go,claude/status.go,agy/status.go,pi/probe.go,dim/probe.go}`.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
const command = @import("command_process.zig");
const credentials = @import("credential_files.zig");
const build_info = @import("../build_info.zig");
const pty_mod = @import("../pty/pty.zig");
const Allocator = std.mem.Allocator;

const is_windows = builtin.os.tag == .windows;

pub const OAuthProviderStatus = struct {
    credential_id: []u8 = &.{},
    id: []u8 = &.{},
    name: []u8 = &.{},
    connected: bool = false,
    email: []u8 = &.{},
    expires_at: i64 = 0,
    auth_type: []u8 = &.{},
    needs_relogin: bool = false,
    status: []u8 = &.{},
    status_message: []u8 = &.{},

    pub fn isExpired(self: *const OAuthProviderStatus) bool {
        return @import("shared").account.isExpired(self.needs_relogin, self.status, self.auth_type);
    }

    pub fn isUsable(self: *const OAuthProviderStatus) bool {
        return self.connected and !self.isExpired();
    }

    pub fn deinit(self: *OAuthProviderStatus, a: Allocator) void {
        if (self.credential_id.len > 0) a.free(self.credential_id);
        if (self.id.len > 0) a.free(self.id);
        if (self.name.len > 0) a.free(self.name);
        if (self.email.len > 0) a.free(self.email);
        if (self.auth_type.len > 0) a.free(self.auth_type);
        if (self.status.len > 0) a.free(self.status);
        if (self.status_message.len > 0) a.free(self.status_message);
        self.* = .{};
    }
};

pub const AccountInfo = struct {
    logged_in: bool = false,
    auth_method: []u8 = &.{},
    email: []u8 = &.{},
    plan: []u8 = &.{},
    workspace: []u8 = &.{},
    endpoint: []u8 = &.{},
    status: []u8 = &.{},
    needs_relogin: bool = false,
    status_message: []u8 = &.{},
    expires_at: i64 = 0,
    checked_at: i64 = 0,
    oauth_providers: []OAuthProviderStatus = &.{},

    pub fn isExpired(self: *const AccountInfo) bool {
        return @import("shared").account.isExpired(self.needs_relogin, self.status, "");
    }

    pub fn isUsable(self: *const AccountInfo) bool {
        return self.logged_in and !self.isExpired();
    }

    /// Quotas belong to a login and workspace. A new usable login alone does
    /// not tell us that the previous credit balance still applies.
    pub fn canReuseQuota(self: *const AccountInfo, cached: ?std.json.Value) bool {
        if (!self.isUsable() or self.email.len == 0) return false;
        const prev = cached orelse return false;
        if (prev != .object or !jsonBoolField(prev.object, "logged_in")) return false;
        if (shared.account.isExpired(jsonBoolField(prev.object, "needs_relogin"), jsonTrimmedStr(prev.object, "status"), "")) return false;
        return std.ascii.eqlIgnoreCase(self.email, jsonTrimmedStr(prev.object, "email")) and
            std.mem.eql(u8, self.auth_method, jsonTrimmedStr(prev.object, "auth_method")) and
            std.mem.eql(u8, self.workspace, jsonTrimmedStr(prev.object, "workspace")) and
            std.mem.eql(u8, self.plan, jsonTrimmedStr(prev.object, "plan")) and
            std.mem.eql(u8, self.endpoint, jsonTrimmedStr(prev.object, "endpoint"));
    }

    pub fn markExpired(self: *AccountInfo, a: Allocator, status_code: []const u8, msg: []const u8) !void {
        self.logged_in = false;
        self.needs_relogin = true;
        try replaceOwned(a, &self.status, if (status_code.len > 0) status_code else "expired");
        if (msg.len > 0) try replaceOwned(a, &self.status_message, msg);
        if (self.checked_at == 0) self.checked_at = nowUnixSeconds();
    }

    pub fn deinit(self: *AccountInfo, a: Allocator) void {
        if (self.auth_method.len > 0) a.free(self.auth_method);
        if (self.email.len > 0) a.free(self.email);
        if (self.plan.len > 0) a.free(self.plan);
        if (self.workspace.len > 0) a.free(self.workspace);
        if (self.endpoint.len > 0) a.free(self.endpoint);
        if (self.status.len > 0) a.free(self.status);
        if (self.status_message.len > 0) a.free(self.status_message);
        for (self.oauth_providers) |*op| op.deinit(a);
        if (self.oauth_providers.len > 0) a.free(self.oauth_providers);
        self.* = .{};
    }

    pub fn toJsonAlloc(self: *const AccountInfo, a: Allocator) ![]u8 {
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        try rb.fieldBool(a, &f, "logged_in", self.logged_in);
        if (self.auth_method.len > 0) try rb.fieldString(a, &f, "auth_method", self.auth_method);
        if (self.email.len > 0) try rb.fieldString(a, &f, "email", self.email);
        if (self.plan.len > 0) try rb.fieldString(a, &f, "plan", self.plan);
        if (self.workspace.len > 0) try rb.fieldString(a, &f, "workspace", self.workspace);
        if (self.endpoint.len > 0) try rb.fieldString(a, &f, "endpoint", self.endpoint);
        if (self.status.len > 0) try rb.fieldString(a, &f, "status", self.status);
        if (self.needs_relogin) try rb.fieldBool(a, &f, "needs_relogin", true);
        if (self.status_message.len > 0) try rb.fieldString(a, &f, "status_message", self.status_message);
        if (self.expires_at > 0) try rb.fieldInt(a, &f, "expires_at", self.expires_at);
        if (self.checked_at > 0) try rb.fieldInt(a, &f, "checked_at", self.checked_at);
        if (self.oauth_providers.len > 0) {
            try rb.fieldKey(a, &f, "oauth_providers");
            try rb.beginArray(a);
            var af = true;
            for (self.oauth_providers) |op| {
                try rb.appendArrayRawItem(a, &af, "");
                var of = true;
                try rb.beginObject(a);
                try rb.fieldString(a, &of, "id", op.id);
                if (op.credential_id.len > 0) try rb.fieldString(a, &of, "credential_id", op.credential_id);
                if (op.name.len > 0) try rb.fieldString(a, &of, "name", op.name);
                try rb.fieldBool(a, &of, "connected", op.connected);
                if (op.email.len > 0) try rb.fieldString(a, &of, "email", op.email);
                if (op.expires_at > 0) try rb.fieldInt(a, &of, "expires_at", op.expires_at);
                if (op.auth_type.len > 0) try rb.fieldString(a, &of, "auth_type", op.auth_type);
                if (op.needs_relogin) try rb.fieldBool(a, &of, "needs_relogin", true);
                if (op.status.len > 0) try rb.fieldString(a, &of, "status", op.status);
                if (op.status_message.len > 0) try rb.fieldString(a, &of, "status_message", op.status_message);
                try rb.endObject(a);
            }
            try rb.endArray(a);
        }
        try rb.endObject(a);
        return rb.buf.toOwnedSlice(a);
    }
};

pub const QuotaBucket = struct {
    id: []u8 = &.{},
    group: []u8 = &.{},
    label: []u8 = &.{},
    used_percent: f64 = 0,
    resets_at: i64 = 0,
    window_minutes: i64 = 0,
    description: []u8 = &.{},

    pub fn deinit(self: *QuotaBucket, a: Allocator) void {
        if (self.id.len > 0) a.free(self.id);
        if (self.group.len > 0) a.free(self.group);
        if (self.label.len > 0) a.free(self.label);
        if (self.description.len > 0) a.free(self.description);
        self.* = .{};
    }
};

pub const QuotaResetCredit = struct {
    id: []u8 = &.{},
    title: []u8 = &.{},
    status: []u8 = &.{},
    granted_at: i64 = 0,
    expires_at: i64 = 0,

    pub fn deinit(self: *QuotaResetCredit, a: Allocator) void {
        if (self.id.len > 0) a.free(self.id);
        if (self.title.len > 0) a.free(self.title);
        if (self.status.len > 0) a.free(self.status);
        self.* = .{};
    }
};

pub const QuotaInfo = struct {
    buckets: []QuotaBucket = &.{},
    credits: []u8 = &.{},
    unlimited: bool = false,
    reset_credits: i64 = 0,
    reset_credits_known: bool = false,
    reset_cards: []QuotaResetCredit = &.{},
    note: []u8 = &.{},
    updated_at: i64 = 0,

    pub fn deinit(self: *QuotaInfo, a: Allocator) void {
        for (self.buckets) |*b| b.deinit(a);
        if (self.buckets.len > 0) a.free(self.buckets);
        if (self.credits.len > 0) a.free(self.credits);
        for (self.reset_cards) |*rc| rc.deinit(a);
        if (self.reset_cards.len > 0) a.free(self.reset_cards);
        if (self.note.len > 0) a.free(self.note);
        self.* = .{};
    }

    pub fn toJsonAlloc(self: *const QuotaInfo, a: Allocator) ![]u8 {
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        if (self.buckets.len > 0) {
            try rb.fieldKey(a, &f, "buckets");
            try rb.buf.append(a, '[');
            for (self.buckets, 0..) |b, i| {
                if (i > 0) try rb.buf.append(a, ',');
                var bf = true;
                try rb.beginObject(a);
                if (b.id.len > 0) try rb.fieldString(a, &bf, "id", b.id);
                if (b.group.len > 0) try rb.fieldString(a, &bf, "group", b.group);
                if (b.label.len > 0) try rb.fieldString(a, &bf, "label", b.label);
                try rb.fieldKey(a, &bf, "used_percent");
                const pct = try std.fmt.allocPrint(a, "{d:.4}", .{b.used_percent});
                defer a.free(pct);
                try rb.appendRaw(a, pct);
                if (b.resets_at > 0) try rb.fieldInt(a, &bf, "resets_at", b.resets_at);
                if (b.window_minutes > 0) try rb.fieldInt(a, &bf, "window_minutes", b.window_minutes);
                if (b.description.len > 0) try rb.fieldString(a, &bf, "description", b.description);
                try rb.endObject(a);
            }
            try rb.buf.append(a, ']');
        }
        if (self.credits.len > 0) try rb.fieldString(a, &f, "credits", self.credits);
        if (self.unlimited) try rb.fieldBool(a, &f, "unlimited", true);
        if (self.reset_credits > 0 or self.reset_credits_known) {
            try rb.fieldInt(a, &f, "reset_credits", self.reset_credits);
            try rb.fieldBool(a, &f, "reset_credits_known", true);
        }
        if (self.reset_cards.len > 0) {
            try rb.fieldKey(a, &f, "reset_cards");
            try rb.buf.append(a, '[');
            for (self.reset_cards, 0..) |rc, i| {
                if (i > 0) try rb.buf.append(a, ',');
                var rf = true;
                try rb.beginObject(a);
                try rb.fieldString(a, &rf, "id", rc.id);
                if (rc.title.len > 0) try rb.fieldString(a, &rf, "title", rc.title);
                if (rc.status.len > 0) try rb.fieldString(a, &rf, "status", rc.status);
                if (rc.granted_at > 0) try rb.fieldInt(a, &rf, "granted_at", rc.granted_at);
                if (rc.expires_at > 0) try rb.fieldInt(a, &rf, "expires_at", rc.expires_at);
                try rb.endObject(a);
            }
            try rb.buf.append(a, ']');
        }
        if (self.note.len > 0) try rb.fieldString(a, &f, "note", self.note);
        if (self.updated_at > 0) try rb.fieldInt(a, &f, "updated_at", self.updated_at);
        try rb.endObject(a);
        return rb.buf.toOwnedSlice(a);
    }
};

pub const StatusProbeResult = struct {
    account: ?AccountInfo = null,
    quota: ?QuotaInfo = null,
    account_changed: bool = false,

    pub fn deinit(self: *StatusProbeResult, a: Allocator) void {
        if (self.account) |*acc| acc.deinit(a);
        if (self.quota) |*q| q.deinit(a);
        self.* = .{};
    }
};

pub const CliRunResult = struct {
    stdout: []u8 = &.{},
    stderr: []u8 = &.{},
    exit_code: u32 = 255,

    pub fn deinit(self: *CliRunResult, a: Allocator) void {
        if (self.stdout.len > 0) a.free(self.stdout);
        if (self.stderr.len > 0) a.free(self.stderr);
        self.* = .{};
    }
};

// ── Shared helpers ───────────────────────────────────────────────────────────

fn nowUnixSeconds() i64 {
    return std.Io.Clock.real.now(std.Io.Threaded.global_single_threaded.io()).toSeconds();
}

fn normalizeUnixSeconds(raw: i64) i64 {
    return if (raw >= 1_000_000_000_000) @divTrunc(raw, 1000) else raw;
}

pub fn looksLikeVerificationRequired(text: []const u8) bool {
    if (text.len == 0) return false;
    for ([_][]const u8{
        "verification required",
        "verify your account",
        "account verification",
        "validation_required",
    }) |needle| {
        if (containsIgnoreCase(text, needle)) return true;
    }
    return false;
}

pub fn looksLikeExpiredSession(text: []const u8) bool {
    if (text.len == 0) return false;
    for ([_][]const u8{
        "invalid_grant",
        "refresh_token_reused",
        "invalid refresh token",
        "refresh token expired",
        "refresh token revoked",
        "failed to refresh token",
        "unable to refresh",
        "could not refresh",
        "token expired",
        "token has expired",
        "oauth token has expired",
        "access token expired",
        "session expired",
        "session has expired",
        "credentials expired",
        "credentials have expired",
        "token revoked",
        "has been revoked",
        "account_deactivated",
        "account deactivated",
        "account suspended",
        "re-authenticate",
        "reauthenticate",
        "sign in again",
        "log in again",
        "expired_token",
        "invalid_token",
        "auth_expired",
        "401 unauthorized",
        "http 401",
        "status 401",
        "error 401",
        "authentication_error",
        "authentication failed",
        "invalid api key",
        "invalid_api_key",
    }) |needle| {
        if (containsIgnoreCase(text, needle)) return true;
    }
    return false;
}

pub fn looksLikeAuthFailure(text: []const u8) bool {
    if (text.len == 0) return false;
    if (looksLikeVerificationRequired(text) or looksLikeExpiredSession(text)) return true;
    for ([_][]const u8{
        "unauthenticated",
        "not authenticated",
        "authentication required",
        "unauthorized",
        "not logged in",
        "not signed in",
        "login required",
        "please log in",
        "please login",
        "no valid credentials",
        "needs_auth",
        "invalid credentials",
    }) |needle| {
        if (containsIgnoreCase(text, needle)) return true;
    }
    return false;
}

fn parseJwtExp(a: Allocator, token: []const u8) i64 {
    const trimmed = std.mem.trim(u8, token, " \t\r\n");
    var parts = std.mem.splitScalar(u8, trimmed, '.');
    _ = parts.next() orelse return 0;
    const payload_b64 = parts.next() orelse return 0;
    if (payload_b64.len == 0) return 0;
    const decoded_len = std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(payload_b64) catch return 0;
    const payload = a.alloc(u8, decoded_len) catch return 0;
    defer a.free(payload);
    std.base64.url_safe_no_pad.Decoder.decode(payload, payload_b64) catch return 0;
    const ExpClaim = struct { exp: ?i64 = null };
    const parsed = std.json.parseFromSlice(ExpClaim, a, payload, .{ .ignore_unknown_fields = true }) catch return 0;
    defer parsed.deinit();
    return normalizeUnixSeconds(parsed.value.exp orelse 0);
}

fn extractJsonRpcErrorAlloc(a: Allocator, root: std.json.ObjectMap) ?[]u8 {
    const ev = root.get("error") orelse return null;
    switch (ev) {
        .string => |s| {
            const t = std.mem.trim(u8, s, " \t\r\n");
            return if (t.len > 0) a.dupe(u8, t) catch null else null;
        },
        .object => |eo| {
            const msg = if (eo.get("message")) |mv| (if (mv == .string) std.mem.trim(u8, mv.string, " \t\r\n") else "") else "";
            const code = if (eo.get("code")) |cv| (jsonInt(cv) orelse 0) else 0;
            const data_s = if (eo.get("data")) |dv| switch (dv) {
                .string => |s| std.mem.trim(u8, s, " \t\r\n"),
                .object => |dob| if (dob.get("message")) |dm| (if (dm == .string) std.mem.trim(u8, dm.string, " \t\r\n") else "") else "",
                else => "",
            } else "";
            if (msg.len > 0 and data_s.len > 0 and !containsIgnoreCase(msg, data_s)) {
                return std.fmt.allocPrint(a, "{s}: {s}", .{ msg, data_s }) catch null;
            }
            if (msg.len > 0) return a.dupe(u8, msg) catch null;
            if (data_s.len > 0) return a.dupe(u8, data_s) catch null;
            if (code == 401 or code == -32001) return a.dupe(u8, "HTTP 401 Unauthorized") catch null;
            return null;
        },
        else => return null,
    }
}

fn getEnvTrimmed(env: *const std.process.Environ.Map, key: []const u8) ?[]const u8 {
    const v = env.get(key) orelse return null;
    const t = std.mem.trim(u8, v, " \t\r\n");
    return if (t.len == 0) null else t;
}

pub fn homeDirFromEnv(env: *const std.process.Environ.Map) ?[]const u8 {
    if (is_windows) {
        if (getEnvTrimmed(env, "USERPROFILE")) |h| return h;
    }
    return getEnvTrimmed(env, "HOME");
}

fn replaceOwned(a: Allocator, slot: *[]u8, val: []const u8) !void {
    const t = std.mem.trim(u8, val, " \t\r\n");
    if (t.len == 0) return;
    const copy = try a.dupe(u8, t);
    if (slot.len > 0) a.free(slot.*);
    slot.* = copy;
}

fn setIfEmpty(a: Allocator, slot: *[]u8, val: []const u8) !void {
    if (slot.len > 0) return;
    try replaceOwned(a, slot, val);
}

/// Run a CLI executable (supporting Windows `.cmd`/`.bat` shims safely) with bounded timeout.
pub fn runCliAlloc(
    a: Allocator,
    path: []const u8,
    args: []const []const u8,
    timeout_ms: i64,
    environ_map: *const std.process.Environ.Map,
    cwd: ?[]const u8,
    cancel: command.Cancel,
) !CliRunResult {
    var batch_env: ?std.process.Environ.Map = null;
    defer if (batch_env) |*e| e.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();

    const ext = std.fs.path.extension(path);
    var argv_list: std.ArrayList([]const u8) = .empty;
    if (is_windows and (std.ascii.eqlIgnoreCase(ext, ".cmd") or std.ascii.eqlIgnoreCase(ext, ".bat"))) {
        batch_env = try environ_map.clone(a);
        try batch_env.?.put("KEPHAL_PROBE_CLI", try std.fmt.allocPrint(temp, "\"{s}\"", .{path}));
        const system = try std.unicode.wtf16LeToWtf8Alloc(temp, std.os.windows.getSystemDirectoryWtf16Le());
        const cmd = try std.fs.path.join(temp, &.{ system, "cmd.exe" });
        try argv_list.appendSlice(temp, &.{ cmd, "/d", "/v:off", "/c", "%KEPHAL_PROBE_CLI%" });
    } else {
        try argv_list.append(temp, path);
    }
    try argv_list.appendSlice(temp, args);

    const run = try command.run(a, .{
        .argv = argv_list.items,
        .cwd = if (cwd) |c| .{ .path = c } else .inherit,
        .environ_map = if (batch_env) |*e| e else environ_map,
        .stdout_limit = 4 << 20,
        .stderr_limit = 512 << 10,
        .timeout_ms = timeout_ms,
        .cancel = cancel,
    }, null);
    defer a.free(run.stdout);
    defer a.free(run.stderr);
    const code: u32 = switch (run.term) {
        .exited => |c| c,
        else => 255,
    };
    const stdout = try @import("command_output.zig").dupeUtf8(a, run.stdout);
    errdefer a.free(stdout);
    const stderr = try @import("command_output.zig").dupeUtf8(a, run.stderr);
    return .{ .stdout = stdout, .stderr = stderr, .exit_code = code };
}

/// Apply `settings.runtimes.<id>.env` overrides to a cloned environment map, removing `strip_keys`.
pub fn buildRuntimeEnvAlloc(
    a: Allocator,
    base_env: *const std.process.Environ.Map,
    settings: ?std.json.Value,
    runtime_id: []const u8,
    strip_keys: []const []const u8,
) !std.process.Environ.Map {
    var env = try base_env.clone(a);
    errdefer env.deinit();
    for (strip_keys) |k| _ = env.swapRemove(k);
    if (settings) |root| if (root == .object) {
        const s = root.object.get("settings") orelse root;
        if (s == .object) {
            if (s.object.get("runtimes")) |rts| if (rts == .object) {
                if (rts.object.get(runtime_id)) |rt| if (rt == .object) {
                    if (rt.object.get("env")) |ev| if (ev == .array) {
                        for (ev.array.items) |item| {
                            if (item != .object) continue;
                            const k = if (item.object.get("key")) |kv| (if (kv == .string) std.mem.trim(u8, kv.string, " \t\r\n") else "") else "";
                            const v = if (item.object.get("value")) |vv| (if (vv == .string) vv.string else "") else "";
                            if (k.len > 0) try env.put(k, v);
                        }
                    };
                };
            };
        }
    };
    // Even "agy usage --json" can spawn a detached updater that opens its own
    // terminal for a version check. CREATE_NO_WINDOW covers only our direct child.
    if (is_windows and std.mem.eql(u8, runtime_id, "agy")) try env.put("AGY_CLI_DISABLE_AUTO_UPDATE", "true");
    return env;
}

/// Use the profile selected for account probing when starting the matching
/// runtime. Only propagate its directory override, leaving routing and
/// sandbox environment construction to their respective callers.
pub fn applyProfileSetting(
    a: Allocator,
    env: *std.process.Environ.Map,
    settings_json: []const u8,
    runtime_id: []const u8,
    key: []const u8,
) !void {
    if (std.mem.indexOf(u8, settings_json, "\"env\"") == null) return;
    const settings = try std.json.parseFromSlice(std.json.Value, a, settings_json, .{ .duplicate_field_behavior = .use_last });
    defer settings.deinit();
    var empty = std.process.Environ.Map.init(a);
    defer empty.deinit();
    var overrides = try buildRuntimeEnvAlloc(a, &empty, settings.value, runtime_id, &.{});
    defer overrides.deinit();
    if (overrides.get(key)) |dir| try env.put(key, std.mem.trim(u8, dir, " \t\r\n"));
}

test "Windows AGY status probes suppress the updater without changing the parent environment" {
    if (!is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var parent = std.process.Environ.Map.init(a);
    defer parent.deinit();
    try parent.put("AGY_CLI_DISABLE_AUTO_UPDATE", "false");
    var child = try buildRuntimeEnvAlloc(a, &parent, null, "agy", &.{});
    defer child.deinit();
    try std.testing.expectEqualStrings("true", child.get("AGY_CLI_DISABLE_AUTO_UPDATE").?);
    try std.testing.expectEqualStrings("false", parent.get("AGY_CLI_DISABLE_AUTO_UPDATE").?);
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    return std.ascii.findIgnoreCase(haystack, needle) != null;
}

fn optStr(s: ?[]const u8) []const u8 {
    return s orelse "";
}

fn readFileLimitedAlloc(a: Allocator, path: []const u8, max_bytes: usize) ?[]u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    return std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_bytes)) catch null;
}

// ── 1. Codex Auth ────────────────────────────────────────────────────────────

pub fn formatCodexPlan(a: Allocator, raw: []const u8) ![]u8 {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return &.{};
    if (std.ascii.eqlIgnoreCase(s, "free")) return a.dupe(u8, "Free");
    if (std.ascii.eqlIgnoreCase(s, "plus")) return a.dupe(u8, "Plus");
    if (std.ascii.eqlIgnoreCase(s, "pro")) return a.dupe(u8, "Pro");
    if (std.ascii.eqlIgnoreCase(s, "team")) return a.dupe(u8, "Team");
    if (std.ascii.eqlIgnoreCase(s, "enterprise")) return a.dupe(u8, "Enterprise");
    if (std.ascii.eqlIgnoreCase(s, "edu")) return a.dupe(u8, "Edu");
    const out = try a.dupe(u8, s);
    out[0] = std.ascii.toUpper(out[0]);
    return out;
}

const OpenAIJwtClaims = struct {
    email: []u8 = &.{},
    plan: []u8 = &.{},
    workspace: []u8 = &.{},
    exp: i64 = 0,

    fn deinit(self: *OpenAIJwtClaims, a: Allocator) void {
        if (self.email.len > 0) a.free(self.email);
        if (self.plan.len > 0) a.free(self.plan);
        if (self.workspace.len > 0) a.free(self.workspace);
        self.* = .{};
    }
};

pub fn parseOpenAIJwtClaimsAlloc(a: Allocator, token: []const u8) !OpenAIJwtClaims {
    var out: OpenAIJwtClaims = .{};
    errdefer out.deinit(a);
    const trimmed = std.mem.trim(u8, token, " \t\r\n");
    var parts = std.mem.splitScalar(u8, trimmed, '.');
    _ = parts.next() orelse return out;
    const payload_b64 = parts.next() orelse return out;
    if (payload_b64.len == 0) return out;

    const decoded_len = std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(payload_b64) catch return out;
    const payload = try a.alloc(u8, decoded_len);
    defer a.free(payload);
    std.base64.url_safe_no_pad.Decoder.decode(payload, payload_b64) catch return out;

    const Org = struct {
        title: ?[]const u8 = null,
        is_default: ?bool = null,
    };
    const AuthClaim = struct {
        chatgpt_plan_type: ?[]const u8 = null,
        organizations: ?[]const Org = null,
    };
    const ProfileClaim = struct {
        email: ?[]const u8 = null,
    };
    const Claims = struct {
        email: ?[]const u8 = null,
        exp: ?i64 = null,
        @"https://api.openai.com/auth": ?AuthClaim = null,
        @"https://api.openai.com/profile": ?ProfileClaim = null,
    };

    const parsed = std.json.parseFromSlice(Claims, a, payload, .{ .ignore_unknown_fields = true }) catch return out;
    defer parsed.deinit();

    out.exp = normalizeUnixSeconds(parsed.value.exp orelse 0);
    const raw_email = blk: {
        const e1 = std.mem.trim(u8, optStr(parsed.value.email), " \t\r\n");
        if (e1.len > 0) break :blk e1;
        if (parsed.value.@"https://api.openai.com/profile") |prof| {
            break :blk std.mem.trim(u8, optStr(prof.email), " \t\r\n");
        }
        break :blk "";
    };
    if (raw_email.len > 0) {
        out.email = try a.dupe(u8, raw_email[0..@min(raw_email.len, 200)]);
    }
    if (parsed.value.@"https://api.openai.com/auth") |auth_c| {
        out.plan = try formatCodexPlan(a, optStr(auth_c.chatgpt_plan_type));
        if (auth_c.organizations) |orgs| {
            for (orgs) |org| {
                const title = std.mem.trim(u8, optStr(org.title), " \t\r\n");
                if ((org.is_default orelse false) and title.len > 0 and !std.ascii.eqlIgnoreCase(title, "personal")) {
                    out.workspace = try a.dupe(u8, title);
                    break;
                }
            }
        }
    }
    return out;
}

pub fn parseCodexAuthJsonAlloc(a: Allocator, raw: []const u8) !?AccountInfo {
    const parsed = std.json.parseFromSlice(credentials.CodexAuthFile, a, raw, .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();

    const now_s = nowUnixSeconds();
    const method = parsed.value.method();
    switch (method) {
        .invalid => return null,
        .oauth => {},
        else => {
            var account: AccountInfo = .{ .logged_in = true, .checked_at = now_s };
            errdefer account.deinit(a);
            account.auth_method = try a.dupe(u8, @tagName(method));
            account.status = try a.dupe(u8, "valid");
            return account;
        },
    }
    if (parsed.value.tokens) |tok| {
        const id_tok = optStr(tok.id_token);
        const acc_tok = optStr(tok.access_token);
        const ref_tok = optStr(tok.refresh_token);
        const has_id = std.mem.trim(u8, id_tok, " \t\r\n").len > 0;
        const has_acc = std.mem.trim(u8, acc_tok, " \t\r\n").len > 0;
        const has_ref = std.mem.trim(u8, ref_tok, " \t\r\n").len > 0;
        if (has_id or has_acc or has_ref) {
            var id_claims = try parseOpenAIJwtClaimsAlloc(a, id_tok);
            defer id_claims.deinit(a);
            var acc_claims = try parseOpenAIJwtClaimsAlloc(a, acc_tok);
            defer acc_claims.deinit(a);

            const exp_s = if (acc_claims.exp > 0) acc_claims.exp else id_claims.exp;
            var acc: AccountInfo = .{
                .logged_in = true,
                .expires_at = exp_s,
                .checked_at = now_s,
            };
            errdefer acc.deinit(a);
            const raw_mode = std.mem.trim(u8, optStr(parsed.value.auth_mode), " \t\r\n");
            if (raw_mode.len > 0) {
                const lower = try a.alloc(u8, raw_mode.len);
                for (raw_mode, lower) |ch, *dst| dst.* = std.ascii.toLower(ch);
                acc.auth_method = lower;
            } else {
                acc.auth_method = try a.dupe(u8, "chatgpt");
            }
            try setIfEmpty(a, &acc.email, id_claims.email);
            try setIfEmpty(a, &acc.email, acc_claims.email);
            try setIfEmpty(a, &acc.plan, id_claims.plan);
            try setIfEmpty(a, &acc.plan, acc_claims.plan);
            try setIfEmpty(a, &acc.workspace, id_claims.workspace);
            try setIfEmpty(a, &acc.workspace, acc_claims.workspace);
            if (!has_ref and exp_s > 0 and exp_s <= now_s + 30) {
                try acc.markExpired(a, "expired", "Codex OAuth token has expired. Sign in again.");
            } else {
                try replaceOwned(a, &acc.status, "valid");
            }
            return acc;
        }
    }
    return null;
}

pub fn codexAuthPathAlloc(a: Allocator, env: *const std.process.Environ.Map) !?[]u8 {
    return if (getEnvTrimmed(env, "CODEX_HOME")) |ch|
        try std.fs.path.join(a, &.{ ch, "auth.json" })
    else if (homeDirFromEnv(env)) |home|
        try std.fs.path.join(a, &.{ home, ".codex", "auth.json" })
    else
        null;
}

/// Fast read-only lookup of Codex credentials from `$CODEX_HOME/auth.json` (or `~/.codex/auth.json`)
/// and `OPENAI_API_KEY`.
pub fn readCodexLocalAccountAlloc(a: Allocator, env: *const std.process.Environ.Map) !?AccountInfo {
    const auth_path = try codexAuthPathAlloc(a, env);
    defer if (auth_path) |p| a.free(p);

    if (auth_path) |p| {
        if (readFileLimitedAlloc(a, p, 256 << 10)) |raw| {
            defer a.free(raw);
            if (try parseCodexAuthJsonAlloc(a, raw)) |acc| return acc;
        }
    }
    if (getEnvTrimmed(env, "OPENAI_API_KEY") != null) {
        return .{
            .logged_in = true,
            .auth_method = try a.dupe(u8, "api_key"),
        };
    }
    return null;
}

fn formatCreditsAlloc(a: Allocator, raw: []const u8) ![]u8 {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return &.{};
    const f = std.fmt.parseFloat(f64, s) catch return a.dupe(u8, s);
    if (std.math.isNan(f) or std.math.isInf(f)) return a.dupe(u8, s);
    const neg = f < 0;
    const abs_f = @abs(f);
    if (abs_f >= 100.0) {
        const whole: u64 = @intFromFloat(@round(abs_f));
        var raw_digits: [32]u8 = undefined;
        const digits = std.fmt.bufPrint(&raw_digits, "{d}", .{whole}) catch return a.dupe(u8, s);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        if (neg) try out.append(a, '-');
        for (digits, 0..) |ch, i| {
            const rem = digits.len - i;
            if (i > 0 and rem % 3 == 0) try out.append(a, ',');
            try out.append(a, ch);
        }
        return out.toOwnedSlice(a);
    }
    if (abs_f >= 10.0) return std.fmt.allocPrint(a, "{s}{d:.1}", .{ if (neg) "-" else "", abs_f });
    return std.fmt.allocPrint(a, "{s}{d:.2}", .{ if (neg) "-" else "", abs_f });
}

fn formatCodexWindowLabelAlloc(a: Allocator, mins: i64) ![]u8 {
    if (mins <= 0) return a.dupe(u8, "Quota");
    if (mins == 300) return a.dupe(u8, "5h");
    if (mins == 10080) return a.dupe(u8, "7d");
    if (mins >= 1440 and @rem(mins, 1440) == 0) return std.fmt.allocPrint(a, "{d}d", .{@divTrunc(mins, 1440)});
    if (mins >= 60 and @rem(mins, 60) == 0) return std.fmt.allocPrint(a, "{d}h", .{@divTrunc(mins, 60)});
    return std.fmt.allocPrint(a, "{d}m", .{mins});
}

fn jsonFloat(v: std.json.Value) ?f64 {
    return switch (v) {
        .float => |fl| fl,
        .integer => |i| @floatFromInt(i),
        else => null,
    };
}

fn jsonInt(v: std.json.Value) ?i64 {
    return switch (v) {
        .integer => |i| i,
        .float => |fl| @intFromFloat(fl),
        else => null,
    };
}

pub fn parseCodexRateLimitsResultAlloc(a: Allocator, result_obj: std.json.ObjectMap) !?QuotaInfo {
    var buckets: std.ArrayList(QuotaBucket) = .empty;
    errdefer {
        for (buckets.items) |*b| b.deinit(a);
        buckets.deinit(a);
    }
    var reset_cards: std.ArrayList(QuotaResetCredit) = .empty;
    errdefer {
        for (reset_cards.items) |*rc| rc.deinit(a);
        reset_cards.deinit(a);
    }
    var credits_str: []u8 = &.{};
    errdefer if (credits_str.len > 0) a.free(credits_str);
    var unlimited = false;
    var reset_credits: i64 = 0;
    var reset_credits_known = false;
    var seen_ids: std.StringHashMapUnmanaged(void) = .empty;
    defer seen_ids.deinit(a);

    const appendSnap = struct {
        fn run(
            alloc: Allocator,
            snap_obj: std.json.ObjectMap,
            fallback_id: []const u8,
            default_group: []const u8,
            bks: *std.ArrayList(QuotaBucket),
            seen: *std.StringHashMapUnmanaged(void),
            cred_slot: *[]u8,
            unlim: *bool,
        ) !void {
            const lid_raw = if (snap_obj.get("limitId")) |v| (if (v == .string) std.mem.trim(u8, v.string, " \t") else "") else "";
            const lid = if (lid_raw.len > 0) lid_raw else fallback_id;
            if (lid.len > 0) {
                if (seen.contains(lid)) return;
                try seen.put(alloc, lid, {});
            }
            const lname = if (snap_obj.get("limitName")) |v| (if (v == .string) std.mem.trim(u8, v.string, " \t") else "") else "";
            const grp = if (lname.len > 0) lname else default_group;

            const wins = [_]struct { key: []const u8, suffix: []const u8 }{
                .{ .key = "primary", .suffix = ":primary" },
                .{ .key = "secondary", .suffix = ":secondary" },
            };
            for (wins) |wspec| {
                const wv = snap_obj.get(wspec.key) orelse continue;
                if (wv != .object) continue;
                const used = if (wv.object.get("usedPercent")) |uv| (jsonFloat(uv) orelse 0) else 0;
                const mins = if (wv.object.get("windowDurationMins")) |mv| (jsonInt(mv) orelse 0) else 0;
                const resets = if (wv.object.get("resetsAt")) |rv| (jsonInt(rv) orelse 0) else 0;
                var b = QuotaBucket{
                    .id = try std.fmt.allocPrint(alloc, "{s}{s}", .{ lid, wspec.suffix }),
                    .group = if (grp.len > 0) try alloc.dupe(u8, grp) else &.{},
                    .label = try formatCodexWindowLabelAlloc(alloc, mins),
                    .used_percent = std.math.clamp(used, 0.0, 100.0),
                    .resets_at = resets,
                    .window_minutes = mins,
                };
                errdefer b.deinit(alloc);
                try bks.append(alloc, b);
            }
            if (snap_obj.get("credits")) |cv| if (cv == .object) {
                const has_c = if (cv.object.get("hasCredits")) |hb| (hb == .bool and hb.bool) else false;
                if (has_c) {
                    if (cv.object.get("unlimited")) |ub| if (ub == .bool and ub.bool) {
                        unlim.* = true;
                    };
                    if (!unlim.* and cred_slot.len == 0) {
                        if (cv.object.get("balance")) |bv| if (bv == .string) {
                            const fmt_c = try formatCreditsAlloc(alloc, bv.string);
                            if (fmt_c.len > 0) cred_slot.* = fmt_c;
                        };
                    }
                }
            };
        }
    }.run;

    if (result_obj.get("rateLimits")) |rl| if (rl == .object) {
        try appendSnap(a, rl.object, "codex", "Codex", &buckets, &seen_ids, &credits_str, &unlimited);
    };
    if (result_obj.get("rateLimitsByLimitId")) |mval| if (mval == .object) {
        var it = mval.object.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.* != .object) continue;
            const grp = if (!std.mem.eql(u8, kv.key_ptr.*, "codex")) kv.key_ptr.* else "Codex";
            try appendSnap(a, kv.value_ptr.object, kv.key_ptr.*, grp, &buckets, &seen_ids, &credits_str, &unlimited);
        }
    };
    if (result_obj.get("rateLimitResetCredits")) |rc| if (rc == .object) {
        reset_credits_known = true;
        if (rc.object.get("availableCount")) |ac| {
            reset_credits = @max(0, jsonInt(ac) orelse 0);
        }
        if (rc.object.get("credits")) |arr| if (arr == .array) {
            for (arr.array.items) |item| {
                if (item != .object) continue;
                const cid = if (item.object.get("id")) |v| (if (v == .string) std.mem.trim(u8, v.string, " \t") else "") else "";
                if (cid.len == 0) continue;
                var card = QuotaResetCredit{
                    .id = try a.dupe(u8, cid),
                    .title = if (item.object.get("title")) |v| (if (v == .string and v.string.len > 0) try a.dupe(u8, v.string) else &.{}) else &.{},
                    .status = if (item.object.get("status")) |v| (if (v == .string and v.string.len > 0) try a.dupe(u8, v.string) else &.{}) else &.{},
                    .granted_at = if (item.object.get("grantedAt")) |v| (jsonInt(v) orelse 0) else 0,
                    .expires_at = if (item.object.get("expiresAt")) |v| (jsonInt(v) orelse 0) else 0,
                };
                errdefer card.deinit(a);
                try reset_cards.append(a, card);
            }
        };
    };

    if (buckets.items.len == 0 and credits_str.len == 0 and !unlimited and !reset_credits_known) {
        return null;
    }
    return .{
        .buckets = try buckets.toOwnedSlice(a),
        .credits = credits_str,
        .unlimited = unlimited,
        .reset_credits = reset_credits,
        .reset_credits_known = reset_credits_known,
        .reset_cards = try reset_cards.toOwnedSlice(a),
        .updated_at = std.Io.Clock.real.now(std.Io.Threaded.global_single_threaded.io()).toSeconds(),
    };
}

/// Fast read-only check for whether host Codex `auth.json` has a non-empty OAuth refresh token.
fn codexAuthHasRefreshToken(a: Allocator, env: *const std.process.Environ.Map) bool {
    const auth_path = (codexAuthPathAlloc(a, env) catch return false) orelse return false;
    defer a.free(auth_path);
    const raw = readFileLimitedAlloc(a, auth_path, 256 << 10) orelse return false;
    defer a.free(raw);
    const parsed = std.json.parseFromSlice(credentials.CodexAuthFile, a, raw, .{ .ignore_unknown_fields = true }) catch return false;
    defer parsed.deinit();
    if (parsed.value.method() != .oauth) return false;
    const tok = parsed.value.tokens orelse return false;
    return std.mem.trim(u8, optStr(tok.refresh_token), " \t\r\n").len > 0;
}

/// Terminal OAuth revocation errors that cannot be recovered via `refreshToken: true`.
pub fn looksLikeHardAuthRevocation(text: []const u8) bool {
    if (text.len == 0) return false;
    for ([_][]const u8{
        "invalid_grant",
        "refresh_token_reused",
        "invalid refresh token",
        "refresh token expired",
        "refresh token revoked",
        "account_deactivated",
        "account deactivated",
        "account suspended",
    }) |needle| {
        if (containsIgnoreCase(text, needle)) return true;
    }
    return false;
}

const CodexAppServerProbe = struct {
    quota: ?QuotaInfo = null,
    auth_failed: bool = false,
    auth_error: []u8 = &.{},
    refreshed: bool = false,

    fn deinit(self: *CodexAppServerProbe, a: Allocator) void {
        if (self.quota) |*q| q.deinit(a);
        if (self.auth_error.len > 0) a.free(self.auth_error);
        self.* = .{};
    }
};

pub fn inspectCodexAppServerResponseAlloc(a: Allocator, id_num: i64, root: std.json.ObjectMap, out: *CodexAppServerProbe) void {
    if (extractJsonRpcErrorAlloc(a, root)) |err_msg| {
        defer a.free(err_msg);
        if (looksLikeAuthFailure(err_msg)) {
            out.auth_failed = true;
            if (out.auth_error.len > 0) a.free(out.auth_error);
            out.auth_error = a.dupe(u8, err_msg) catch &.{};
        }
        return;
    }
    const rv = root.get("result") orelse return;
    if (rv != .object) return;
    if (id_num == 2 or id_num == 5) {
        if (out.quota == null) {
            out.quota = parseCodexRateLimitsResultAlloc(a, rv.object) catch null;
        }
    } else if (id_num == 3 or id_num == 4) {
        // `account/read`: `{ "account": null, "requiresOpenaiAuth": true }` means Codex rejects the stored session.
        const req_auth = if (rv.object.get("requiresOpenaiAuth")) |v| (v == .bool and v.bool) else false;
        const has_acc = if (rv.object.get("account")) |v| (v != .null) else true;
        if (req_auth and !has_acc) {
            out.auth_failed = true;
            if (out.auth_error.len == 0) {
                out.auth_error = a.dupe(u8, "Codex session expired or not authenticated. Sign in again.") catch &.{};
            }
        }
    }
}

fn probeCodexAppServerAlloc(
    a: Allocator,
    cli_path: []const u8,
    host_env: *const std.process.Environ.Map,
    data_dir: []const u8,
    can_refresh: bool,
    cancel: command.Cancel,
) CodexAppServerProbe {
    var out: CodexAppServerProbe = .{};
    const io = @import("../workspace/workspace.zig").sharedProcIo();

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();

    // Clone host_env so configuring the isolated `.probe` CODEX_HOME never
    // mutates the caller's environment (needed for fallback host checks & syncBack).
    var child_env = host_env.clone(a) catch return out;
    defer child_env.deinit();
    const sqlite_home = @import("codex_profile.zig").configureServer(temp, io, data_dir, .probe, &child_env) catch return out;

    const ext = std.fs.path.extension(cli_path);
    var argv_list: std.ArrayList([]const u8) = .empty;
    if (is_windows and (std.ascii.eqlIgnoreCase(ext, ".cmd") or std.ascii.eqlIgnoreCase(ext, ".bat"))) {
        const quoted = std.fmt.allocPrint(temp, "\"{s}\"", .{cli_path}) catch return out;
        child_env.put("KEPHAL_PROBE_CLI", quoted) catch return out;
        const system = std.unicode.wtf16LeToWtf8Alloc(temp, std.os.windows.getSystemDirectoryWtf16Le()) catch return out;
        const cmd = std.fs.path.join(temp, &.{ system, "cmd.exe" }) catch return out;
        argv_list.appendSlice(temp, &.{ cmd, "/d", "/v:off", "/c", "%KEPHAL_PROBE_CLI%" }) catch return out;
    } else {
        argv_list.append(temp, cli_path) catch return out;
    }
    argv_list.appendSlice(temp, &.{ "app-server", "--listen", "stdio://", "-c", sqlite_home }) catch return out;

    if (command.canceled(cancel)) return out;
    var child = std.process.spawn(io, .{
        .argv = argv_list.items,
        .environ_map = &child_env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .pgid = @import("thread_lock.zig").child_pgid,
        .create_no_window = true,
    }) catch return out;

    // Defer syncBack BEFORE watch.finish so LIFO order kills/waits the child
    // first and then promotes any refreshed OAuth token back to host auth.json.
    defer @import("codex_profile.zig").syncBack(temp, io, data_dir, .probe, host_env);

    var watch: command.Watch = undefined;
    watch.start(&child, io, 9_000, cancel) catch return out;
    defer watch.finish(&child);

    const req1 = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"clientInfo\":{\"name\":\"kephal\",\"title\":\"kephal\",\"version\":\"" ++ build_info.version ++ "\"},\"capabilities\":{\"experimentalApi\":true}}}\n";
    const req2 = "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"account/rateLimits/read\",\"params\":{}}\n{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"account/read\",\"params\":{\"refreshToken\":false}}\n";
    const req4_refresh = "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"account/read\",\"params\":{\"refreshToken\":true}}\n";
    const req5_quota = "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"account/rateLimits/read\",\"params\":{}}\n";

    var stdin_file = child.stdin orelse return out;
    var stdout_file = child.stdout orelse return out;
    stdin_file.writeStreamingAll(io, req1) catch return out;

    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(a);
    var sent_req2 = false;
    var got_id2 = false;
    var got_id3 = false;
    var retried_refresh = false;
    var read_chunk: [4096]u8 = undefined;

    while (true) {
        const n = stdout_file.readStreaming(io, &.{&read_chunk}) catch break;
        if (n == 0) break;
        line_buf.appendSlice(a, read_chunk[0..n]) catch break;
        if (line_buf.items.len > 1 << 20) break;

        while (std.mem.indexOfScalar(u8, line_buf.items, '\n')) |nl| {
            const line = std.mem.trim(u8, line_buf.items[0..nl], " \t\r");
            if (line.len > 0 and line[0] == '{') {
                if (std.json.parseFromSlice(std.json.Value, a, line, .{})) |parsed| {
                    defer parsed.deinit();
                    if (parsed.value == .object) {
                        if (parsed.value.object.get("id")) |id_v| {
                            const id_num = jsonInt(id_v) orelse 0;
                            if (id_num == 1 and !sent_req2) {
                                sent_req2 = true;
                                stdin_file.writeStreamingAll(io, req2) catch {};
                            } else if (id_num == 2 or id_num == 3) {
                                inspectCodexAppServerResponseAlloc(a, id_num, parsed.value.object, &out);
                                if (id_num == 2) got_id2 = true;
                                if (id_num == 3) got_id3 = true;
                                if (got_id2 and got_id3) {
                                    if (out.auth_failed and can_refresh and !retried_refresh and !looksLikeHardAuthRevocation(out.auth_error)) {
                                        // Recoverable 401 (e.g. expired access_token while refresh_token is valid):
                                        // ask Codex to refresh once before declaring the session expired.
                                        retried_refresh = true;
                                        out.auth_failed = false;
                                        stdin_file.writeStreamingAll(io, req4_refresh) catch {
                                            out.auth_failed = true;
                                            return out;
                                        };
                                    } else {
                                        return out;
                                    }
                                }
                            } else if (id_num == 4 and retried_refresh) {
                                inspectCodexAppServerResponseAlloc(a, id_num, parsed.value.object, &out);
                                if (out.auth_failed) return out;
                                out.refreshed = true;
                                if (out.auth_error.len > 0) {
                                    a.free(out.auth_error);
                                    out.auth_error = &.{};
                                }
                                stdin_file.writeStreamingAll(io, req5_quota) catch return out;
                            } else if (id_num == 5 and retried_refresh) {
                                inspectCodexAppServerResponseAlloc(a, id_num, parsed.value.object, &out);
                                return out;
                            }
                        }
                    }
                } else |_| {}
            }
            const rest = line_buf.items.len - (nl + 1);
            if (rest > 0) std.mem.copyForwards(u8, line_buf.items[0..rest], line_buf.items[nl + 1 ..]);
            line_buf.items.len = rest;
        }
    }
    return out;
}

fn probeCodexStatusAlloc(
    a: Allocator,
    cli_path: []const u8,
    env: *const std.process.Environ.Map,
    data_dir: []const u8,
    allow_cli: bool,
    cancel: command.Cancel,
) !StatusProbeResult {
    const now_s = nowUnixSeconds();
    const profile = @import("codex_profile.zig");
    const io = @import("../workspace/workspace.zig").sharedProcIo();
    profile.reconcileHostFromProfiles(a, io, data_dir, env);
    const before = if (allow_cli and cli_path.len > 0) profile.authIdentityFingerprint(a, io, env) else 0;
    var acc_opt = try readCodexLocalAccountAlloc(a, env);
    errdefer if (acc_opt) |*acc| acc.deinit(a);
    // Fallback for OS-keyring-only Codex login stores (`codex login status`).
    if (acc_opt == null and allow_cli and cli_path.len > 0) {
        if (runCliAlloc(a, cli_path, &.{ "login", "status" }, 3_000, env, null, cancel)) |run_val| {
            var run = run_val;
            defer run.deinit(a);
            const combined = try std.fmt.allocPrint(a, "{s}\n{s}", .{ run.stdout, run.stderr });
            defer a.free(combined);
            if (containsIgnoreCase(combined, "logged in") and !containsIgnoreCase(combined, "not logged in")) {
                const method = if (containsIgnoreCase(combined, "chatgpt"))
                    "chatgpt"
                else if (containsIgnoreCase(combined, "api key"))
                    "api_key"
                else
                    "oauth";
                acc_opt = .{
                    .logged_in = true,
                    .auth_method = try a.dupe(u8, method),
                    .status = try a.dupe(u8, "valid"),
                    .checked_at = now_s,
                };
            } else if (looksLikeExpiredSession(combined)) {
                var expired_acc: AccountInfo = .{
                    .logged_in = false,
                    .auth_method = try a.dupe(u8, "chatgpt"),
                    .checked_at = now_s,
                };
                errdefer expired_acc.deinit(a);
                try expired_acc.markExpired(a, "expired", "Codex session expired. Sign in again.");
                acc_opt = expired_acc;
            }
        } else |_| {}
    }
    if (acc_opt) |*acc| {
        acc.checked_at = now_s;
        const has_quota = std.mem.eql(u8, acc.auth_method, "chatgpt") or std.mem.eql(u8, acc.auth_method, "chatgptauthtokens") or
            std.mem.eql(u8, acc.auth_method, "oauth") or std.mem.eql(u8, acc.auth_method, "personal_access_token");
        if (acc.isUsable() and allow_cli and cli_path.len > 0 and has_quota) {
            const can_refresh = codexAuthHasRefreshToken(a, env);
            var live = probeCodexAppServerAlloc(a, cli_path, env, data_dir, can_refresh, cancel);
            defer live.deinit(a);
            if (before != profile.authIdentityFingerprint(a, io, env)) {
                // Neither a quota nor a 401 from the previous app-server can
                // establish the state of a login made while it was running.
                var current = (try readCodexLocalAccountAlloc(a, env)) orelse AccountInfo{
                    .status = try a.dupe(u8, "signed_out"),
                };
                current.checked_at = now_s;
                acc.deinit(a);
                acc_opt = null;
                return .{ .account = current, .account_changed = true };
            }
            if (live.refreshed) {
                if (try readCodexLocalAccountAlloc(a, env)) |fresh| {
                    acc.deinit(a);
                    acc.* = fresh;
                    acc.checked_at = now_s;
                }
            }
            if (live.auth_failed) {
                const msg = if (live.auth_error.len > 0) live.auth_error else "Codex session expired or unauthorized. Sign in again.";
                try acc.markExpired(a, "expired", msg);
                const res_acc = acc.*;
                acc_opt = null;
                return .{ .account = res_acc, .quota = null };
            }
            if (live.quota) |q| {
                live.quota = null;
                const res_acc = acc.*;
                acc_opt = null;
                return .{ .account = res_acc, .quota = q };
            }
            // If app-server returned no quota and no explicit error, verify against the unmutated host env.
            if (runCliAlloc(a, cli_path, &.{ "login", "status" }, 3_000, env, null, cancel)) |run_val| {
                var run = run_val;
                defer run.deinit(a);
                const combined = try std.fmt.allocPrint(a, "{s}\n{s}", .{ run.stdout, run.stderr });
                defer a.free(combined);
                if (containsIgnoreCase(combined, "not logged in") or looksLikeAuthFailure(combined)) {
                    try acc.markExpired(a, "expired", "Codex login is no longer valid. Sign in again.");
                }
            } else |_| {}
        }
        const res_acc = acc.*;
        acc_opt = null;
        return .{ .account = res_acc };
    }
    return .{ .account = .{
        .logged_in = false,
        .status = try a.dupe(u8, "signed_out"),
        .checked_at = now_s,
    } };
}

// ── 2. Claude Code Auth ──────────────────────────────────────────────────────

pub fn formatClaudePlan(a: Allocator, sub: []const u8, tier: []const u8) ![]u8 {
    const s = std.mem.trim(u8, sub, " \t\r\n");
    const t = std.mem.trim(u8, tier, " \t\r\n");
    if (containsIgnoreCase(t, "max_20x") or containsIgnoreCase(t, "20x")) return a.dupe(u8, "Max 20x");
    if (containsIgnoreCase(t, "max_5x") or containsIgnoreCase(t, "5x")) return a.dupe(u8, "Max 5x");
    if (std.ascii.eqlIgnoreCase(s, "max") or containsIgnoreCase(t, "max")) return a.dupe(u8, "Max");
    if (std.ascii.eqlIgnoreCase(s, "pro") or containsIgnoreCase(t, "pro")) return a.dupe(u8, "Pro");
    if (std.ascii.eqlIgnoreCase(s, "team") or containsIgnoreCase(t, "team")) return a.dupe(u8, "Team");
    if (std.ascii.eqlIgnoreCase(s, "enterprise") or containsIgnoreCase(t, "enterprise")) return a.dupe(u8, "Enterprise");
    if (s.len > 0) {
        const out = try a.dupe(u8, s);
        out[0] = std.ascii.toUpper(out[0]);
        return out;
    }
    return &.{};
}

pub fn parseClaudeAuthJsonAlloc(a: Allocator, raw_in: []const u8) !?AccountInfo {
    var raw = std.mem.trim(u8, raw_in, " \t\r\n");
    if (raw.len == 0) return null;
    if (std.mem.indexOfScalar(u8, raw, '{')) |idx| raw = raw[idx..];
    const Status = struct {
        loggedIn: ?bool = null,
        authMethod: ?[]const u8 = null,
        email: ?[]const u8 = null,
        orgName: ?[]const u8 = null,
        subscriptionType: ?[]const u8 = null,
        rateLimitTier: ?[]const u8 = null,
    };
    const parsed = std.json.parseFromSlice(Status, a, raw, .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();

    var acc: AccountInfo = .{ .logged_in = parsed.value.loggedIn orelse false };
    errdefer acc.deinit(a);
    try replaceOwned(a, &acc.auth_method, optStr(parsed.value.authMethod));
    try replaceOwned(a, &acc.email, optStr(parsed.value.email));
    try replaceOwned(a, &acc.workspace, optStr(parsed.value.orgName));
    acc.plan = try formatClaudePlan(a, optStr(parsed.value.subscriptionType), optStr(parsed.value.rateLimitTier));
    return acc;
}

pub fn mergeClaudeAuthText(a: Allocator, acc: *AccountInfo, raw: []const u8) !void {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return;
    var lines = std.mem.splitScalar(u8, trimmed, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t\r");
        if (line.len == 0) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const key = std.mem.trim(u8, line[0..colon], " \t");
        const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (val.len == 0) continue;

        if (containsIgnoreCase(key, "base url")) {
            try setIfEmpty(a, &acc.endpoint, val);
        } else if (containsIgnoreCase(key, "email")) {
            try setIfEmpty(a, &acc.email, val);
        } else if (containsIgnoreCase(key, "organization")) {
            try setIfEmpty(a, &acc.workspace, val);
        } else if (containsIgnoreCase(key, "auth token")) {
            if (acc.auth_method.len == 0 or std.ascii.eqlIgnoreCase(acc.auth_method, "oauth_token")) {
                if (std.ascii.eqlIgnoreCase(val, "ANTHROPIC_AUTH_TOKEN")) {
                    try replaceOwned(a, &acc.auth_method, "auth_token");
                }
            }
            acc.logged_in = true;
        } else if (containsIgnoreCase(key, "api key")) {
            if (acc.auth_method.len == 0) {
                try replaceOwned(a, &acc.auth_method, "api_key");
            }
            acc.logged_in = true;
        }
    }
}

fn readClaudeSettingsEnvValueAlloc(a: Allocator, config_dir: ?[]const u8, key: []const u8) ?[]u8 {
    const p = std.fs.path.join(a, &.{ config_dir orelse return null, "settings.json" }) catch return null;
    defer a.free(p);
    const raw = readFileLimitedAlloc(a, p, 256 << 10) orelse return null;
    defer a.free(raw);
    const parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const env_v = parsed.value.object.get("env") orelse return null;
    if (env_v != .object) return null;
    const val = env_v.object.get(key) orelse return null;
    if (val != .string) return null;
    const t = std.mem.trim(u8, val.string, " \t\r\n");
    return if (t.len > 0) a.dupe(u8, t) catch null else null;
}

fn enrichClaudeAccountFromFiles(a: Allocator, acc: *AccountInfo, state_dir: ?[]const u8) !void {
    const p = try std.fs.path.join(a, &.{ state_dir orelse return, ".claude.json" });
    defer a.free(p);
    const raw = readFileLimitedAlloc(a, p, 2 << 20) orelse return;
    defer a.free(raw);
    const OAuthAcc = struct {
        emailAddress: ?[]const u8 = null,
        displayName: ?[]const u8 = null,
        organizationName: ?[]const u8 = null,
    };
    const Root = struct {
        oauthAccount: ?OAuthAcc = null,
    };
    const parsed = std.json.parseFromSlice(Root, a, raw, .{ .ignore_unknown_fields = true }) catch return;
    defer parsed.deinit();
    const oa = parsed.value.oauthAccount orelse return;
    if (acc.email.len == 0) {
        const e = std.mem.trim(u8, optStr(oa.emailAddress), " \t\r\n");
        if (e.len > 0) {
            try replaceOwned(a, &acc.email, e);
        } else {
            try setIfEmpty(a, &acc.email, optStr(oa.displayName));
        }
    }
    try setIfEmpty(a, &acc.workspace, optStr(oa.organizationName));
}

const ClaudeCredsMeta = struct {
    has_creds: bool = false,
    has_refresh: bool = false,
    expires_at: i64 = 0,
};

fn readClaudeCredentialsMeta(a: Allocator, config_dir: ?[]const u8) ClaudeCredsMeta {
    const p = std.fs.path.join(a, &.{ config_dir orelse return .{}, ".credentials.json" }) catch return .{};
    defer a.free(p);
    const raw = readFileLimitedAlloc(a, p, 256 << 10) orelse return .{};
    defer a.free(raw);
    const OAuthCred = struct {
        accessToken: ?[]const u8 = null,
        refreshToken: ?[]const u8 = null,
        expiresAt: ?i64 = null,
    };
    const Doc = struct {
        claudeAiOauth: ?OAuthCred = null,
    };
    const parsed = std.json.parseFromSlice(Doc, a, raw, .{ .ignore_unknown_fields = true }) catch return .{};
    defer parsed.deinit();
    const oa = parsed.value.claudeAiOauth orelse return .{};
    const acc_tok = std.mem.trim(u8, optStr(oa.accessToken), " \t\r\n");
    const ref_tok = std.mem.trim(u8, optStr(oa.refreshToken), " \t\r\n");
    if (acc_tok.len == 0 and ref_tok.len == 0) return .{};
    const raw_exp = normalizeUnixSeconds(oa.expiresAt orelse 0);
    const exp_s = if (raw_exp > 0) raw_exp else parseJwtExp(a, acc_tok);
    return .{
        .has_creds = true,
        .has_refresh = ref_tok.len > 0,
        .expires_at = exp_s,
    };
}

fn probeClaudeStatusAlloc(
    a: Allocator,
    cli_path: []const u8,
    base_env: *const std.process.Environ.Map,
    settings: ?std.json.Value,
    allow_cli: bool,
    cancel: command.Cancel,
) !StatusProbeResult {
    const now_s = nowUnixSeconds();
    var env = try buildRuntimeEnvAlloc(a, base_env, settings, "claude", &.{ "CLAUDECODE", "CODEX_THREAD_ID" });
    defer env.deinit();
    if (env.get("DISABLE_AUTOUPDATER") == null) try env.put("DISABLE_AUTOUPDATER", "1");

    var json_out: []u8 = &.{};
    defer if (json_out.len > 0) a.free(json_out);
    var json_err: []u8 = &.{};
    defer if (json_err.len > 0) a.free(json_err);
    var text_out: []u8 = &.{};
    defer if (text_out.len > 0) a.free(text_out);
    var text_err: []u8 = &.{};
    defer if (text_err.len > 0) a.free(text_err);

    if (allow_cli and cli_path.len > 0) {
        const CliJob = struct {
            cancel: command.Cancel,
            a: Allocator,
            path: []const u8,
            flag: []const u8,
            env: *const std.process.Environ.Map,
            out: []u8 = &.{},
            err_out: []u8 = &.{},

            fn run(self: *@This()) void {
                if (runCliAlloc(self.a, self.path, &.{ "auth", "status", self.flag }, 4_000, self.env, null, self.cancel)) |r_val| {
                    var r = r_val;
                    self.out = r.stdout;
                    self.err_out = r.stderr;
                    r.stdout = &.{};
                    r.stderr = &.{};
                    r.deinit(self.a);
                } else |_| {}
            }
        };
        var j_json: CliJob = .{ .cancel = cancel, .a = a, .path = cli_path, .flag = "--json", .env = &env };
        var j_text: CliJob = .{ .cancel = cancel, .a = a, .path = cli_path, .flag = "--text", .env = &env };
        const t = std.Thread.spawn(shared.worker_thread, CliJob.run, .{&j_text}) catch null;
        j_json.run();
        if (t) |th| th.join() else j_text.run();
        json_out = j_json.out;
        json_err = j_json.err_out;
        text_out = j_text.out;
        text_err = j_text.err_out;
    }

    const parsed_json_acc = try parseClaudeAuthJsonAlloc(a, json_out);
    const cli_parsed_json = parsed_json_acc != null;
    var acc = parsed_json_acc orelse AccountInfo{};
    errdefer acc.deinit(a);
    acc.checked_at = now_s;
    try mergeClaudeAuthText(a, &acc, text_out);

    // The default state file is ~/.claude.json, outside ~/.claude. A custom
    // profile keeps its state, settings and credentials together. Never mix
    // a configured account with the default profile's login or endpoint.
    const custom = getEnvTrimmed(&env, "CLAUDE_CONFIG_DIR");
    const home = homeDirFromEnv(&env);
    const default_dir = if (custom == null and home != null) try std.fs.path.join(a, &.{ home.?, ".claude" }) else null;
    defer if (default_dir) |dir| a.free(dir);
    const config_dir: ?[]const u8 = custom orelse default_dir;
    const state_dir = custom orelse home;
    const creds = readClaudeCredentialsMeta(a, config_dir);
    if (creds.expires_at > 0) acc.expires_at = creds.expires_at;

    if (acc.endpoint.len == 0) {
        if (getEnvTrimmed(&env, "ANTHROPIC_BASE_URL")) |u| {
            try replaceOwned(a, &acc.endpoint, u);
        } else if (readClaudeSettingsEnvValueAlloc(a, config_dir, "ANTHROPIC_BASE_URL")) |u| {
            defer a.free(u);
            try replaceOwned(a, &acc.endpoint, u);
        }
    }
    if (!acc.logged_in) {
        const key_method: ?[]const u8 = blk: {
            if (getEnvTrimmed(&env, "ANTHROPIC_AUTH_TOKEN") != null) break :blk "auth_token";
            if (getEnvTrimmed(&env, "ANTHROPIC_API_KEY") != null) break :blk "api_key";
            if (readClaudeSettingsEnvValueAlloc(a, config_dir, "ANTHROPIC_AUTH_TOKEN")) |v| {
                a.free(v);
                break :blk "auth_token";
            }
            if (readClaudeSettingsEnvValueAlloc(a, config_dir, "ANTHROPIC_API_KEY")) |v| {
                a.free(v);
                break :blk "api_key";
            }
            break :blk null;
        };
        if (key_method) |km| {
            acc.logged_in = true;
            if (acc.auth_method.len == 0 or std.ascii.eqlIgnoreCase(acc.auth_method, "none")) {
                try replaceOwned(a, &acc.auth_method, km);
            }
        }
    }
    const had_prior_method = acc.auth_method.len > 0 and !std.ascii.eqlIgnoreCase(acc.auth_method, "none");
    const cli_expired = looksLikeExpiredSession(json_out) or looksLikeExpiredSession(json_err) or
        looksLikeExpiredSession(text_out) or looksLikeExpiredSession(text_err);
    const cli_responded_signed_out = cli_parsed_json or
        looksLikeAuthFailure(json_out) or looksLikeAuthFailure(json_err) or
        looksLikeAuthFailure(text_out) or looksLikeAuthFailure(text_err);

    if (acc.logged_in) {
        try enrichClaudeAccountFromFiles(a, &acc, state_dir);
        const oauth_method = std.ascii.eqlIgnoreCase(acc.auth_method, "claudeai") or
            std.ascii.eqlIgnoreCase(acc.auth_method, "oauth") or
            std.ascii.eqlIgnoreCase(acc.auth_method, "oauth_token") or
            acc.auth_method.len == 0;
        if (oauth_method and creds.has_creds and !creds.has_refresh and creds.expires_at > 0 and creds.expires_at <= now_s + 30) {
            try acc.markExpired(a, "expired", "Claude Code OAuth token has expired. Sign in again.");
        } else {
            try replaceOwned(a, &acc.status, "valid");
        }
    } else {
        // Check whether a previously signed-in Claude OAuth account expired / was invalidated.
        // Only treat a missing login as expired when the CLI actually responded (never on a transient timeout).
        try enrichClaudeAccountFromFiles(a, &acc, state_dir);
        const creds_expired = creds.has_creds and (!creds.has_refresh and creds.expires_at > 0 and creds.expires_at <= now_s + 30);
        if (cli_expired or creds_expired or (allow_cli and cli_responded_signed_out and (creds.has_creds or acc.email.len > 0 or had_prior_method))) {
            if (acc.auth_method.len == 0 or std.ascii.eqlIgnoreCase(acc.auth_method, "none")) {
                try replaceOwned(a, &acc.auth_method, "claudeai");
            }
            try acc.markExpired(a, "expired", "Claude Code session expired or invalidated. Sign in again.");
        } else if (allow_cli and !cli_responded_signed_out and (creds.has_creds or acc.email.len > 0 or had_prior_method)) {
            acc.logged_in = true;
            if (acc.auth_method.len == 0 or std.ascii.eqlIgnoreCase(acc.auth_method, "none")) {
                try replaceOwned(a, &acc.auth_method, "claudeai");
            }
            try replaceOwned(a, &acc.status, "valid");
        } else {
            if (acc.auth_method.len == 0) try replaceOwned(a, &acc.auth_method, "none");
            try replaceOwned(a, &acc.status, "signed_out");
        }
    }
    return .{ .account = acc };
}

// ── 3. AGY Auth & Quota ──────────────────────────────────────────────────────

/// Parse an RFC3339 timestamp (`YYYY-MM-DDTHH:MM:SS[.frac](Z|±HH:MM)`) into Unix seconds.
pub fn parseRfc3339Unix(raw: []const u8) i64 {
    return (@import("shared").time.parse(std.mem.trim(u8, raw, " \t\r\n"), .{ .allow_space = true, .allow_leap_second = true }) orelse return 0).seconds;
}

fn stripGlogLinesAlloc(a: Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var it = std.mem.splitScalar(u8, raw, '\n');
    var first = true;
    while (it.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r");
        const is_glog = t.len > 20 and
            (t[0] == 'I' or t[0] == 'W' or t[0] == 'E' or t[0] == 'F') and
            std.ascii.isDigit(t[1]) and t[5] == ' ' and
            std.mem.indexOfScalar(u8, t, ']') != null;
        if (is_glog) continue;
        if (!first) try out.append(a, '\n');
        first = false;
        try out.appendSlice(a, line);
    }
    return out.toOwnedSlice(a);
}

fn normalizeAgyWindow(window: []const u8, name: []const u8, id: []const u8) struct { label: []const u8, mins: i64 } {
    const w = std.mem.trim(u8, window, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(w, "5h") or std.ascii.eqlIgnoreCase(w, "five_hour") or std.ascii.eqlIgnoreCase(w, "five_hours") or std.ascii.eqlIgnoreCase(w, "session") or
        (w.len == 0 and (containsIgnoreCase(name, "five hour") or containsIgnoreCase(name, "5-hour") or containsIgnoreCase(name, "5h") or containsIgnoreCase(id, "5h"))))
    {
        return .{ .label = "5h", .mins = 300 };
    }
    if (std.ascii.eqlIgnoreCase(w, "weekly") or std.ascii.eqlIgnoreCase(w, "week") or std.ascii.eqlIgnoreCase(w, "7d") or std.ascii.eqlIgnoreCase(w, "seven_days") or
        (w.len == 0 and (containsIgnoreCase(name, "weekly") or containsIgnoreCase(name, "7d") or containsIgnoreCase(id, "weekly"))))
    {
        return .{ .label = "7d", .mins = 10080 };
    }
    if (std.ascii.eqlIgnoreCase(w, "daily") or std.ascii.eqlIgnoreCase(w, "24h") or
        (w.len == 0 and (containsIgnoreCase(name, "daily") or containsIgnoreCase(name, "24h"))))
    {
        return .{ .label = "24h", .mins = 1440 };
    }
    if (w.len > 0) return .{ .label = w, .mins = 0 };
    const nt = std.mem.trim(u8, name, " \t\r\n");
    if (nt.len > 0) return .{ .label = nt, .mins = 0 };
    const it = std.mem.trim(u8, id, " \t\r\n");
    if (it.len > 0) return .{ .label = it, .mins = 0 };
    return .{ .label = "Quota", .mins = 0 };
}

pub fn parseAgyUsageJsonAlloc(a: Allocator, raw: []const u8) !StatusProbeResult {
    const cleaned = try stripGlogLinesAlloc(a, raw);
    defer a.free(cleaned);
    var trimmed = std.mem.trim(u8, cleaned, " \t\r\n");
    if (trimmed.len == 0) return .{};
    if (std.mem.indexOfScalar(u8, trimmed, '{')) |idx| trimmed = trimmed[idx..];

    const BucketRaw = struct {
        id: ?[]const u8 = null,
        name: ?[]const u8 = null,
        description: ?[]const u8 = null,
        window: ?[]const u8 = null,
        remaining_fraction: ?f64 = null,
        reset_time: ?[]const u8 = null,
    };
    const GroupRaw = struct {
        name: ?[]const u8 = null,
        buckets: ?[]const BucketRaw = null,
    };
    const DataRaw = struct {
        groups: ?[]const GroupRaw = null,
    };
    const CommandRaw = struct {
        name: ?[]const u8 = null,
        data: ?DataRaw = null,
    };
    const Resp = struct {
        status: ?[]const u8 = null,
        command: ?CommandRaw = null,
        groups: ?[]const GroupRaw = null,
    };

    const parsed = std.json.parseFromSlice(Resp, a, trimmed, .{ .ignore_unknown_fields = true }) catch return .{};
    defer parsed.deinit();

    const status_str = optStr(parsed.value.status);
    const groups: []const GroupRaw = blk: {
        if (parsed.value.command) |cmd| {
            const g = if (cmd.data) |d| (d.groups orelse &.{}) else &.{};
            if (!std.ascii.eqlIgnoreCase(status_str, "SUCCESS") and g.len == 0) return .{};
            break :blk g;
        }
        if (parsed.value.groups) |g| break :blk g;
        return .{};
    };

    var buckets: std.ArrayList(QuotaBucket) = .empty;
    errdefer {
        for (buckets.items) |*b| b.deinit(a);
        buckets.deinit(a);
    }

    for (groups) |g| {
        const g_name = std.mem.trim(u8, optStr(g.name), " \t\r\n");
        const g_buckets = g.buckets orelse continue;
        const start_idx = buckets.items.len;
        for (g_buckets) |b| {
            const rem = std.math.clamp(b.remaining_fraction orelse 1.0, 0.0, 1.0);
            const used = std.math.clamp((1.0 - rem) * 100.0, 0.0, 100.0);
            const win = normalizeAgyWindow(optStr(b.window), optStr(b.name), optStr(b.id));
            const id_val = std.mem.trim(u8, optStr(b.id), " \t\r\n");
            const desc_val = std.mem.trim(u8, optStr(b.description), " \t\r\n");
            var qb: QuotaBucket = .{
                .used_percent = used,
                .resets_at = parseRfc3339Unix(optStr(b.reset_time)),
                .window_minutes = win.mins,
            };
            errdefer qb.deinit(a);
            if (id_val.len > 0) qb.id = try a.dupe(u8, id_val);
            if (g_name.len > 0) qb.group = try a.dupe(u8, g_name);
            if (win.label.len > 0) qb.label = try a.dupe(u8, win.label);
            if (desc_val.len > 0) qb.description = try a.dupe(u8, desc_val);
            try buckets.append(a, qb);
        }
        // Order shorter windows (5h) before longer windows (7d) within each group.
        const group_slice = buckets.items[start_idx..];
        std.mem.sort(QuotaBucket, group_slice, {}, struct {
            fn lt(_: void, x: QuotaBucket, y: QuotaBucket) bool {
                const xm = if (x.window_minutes > 0) x.window_minutes else std.math.maxInt(i64);
                const ym = if (y.window_minutes > 0) y.window_minutes else std.math.maxInt(i64);
                return xm < ym;
            }
        }.lt);
    }

    if (buckets.items.len == 0 and !std.ascii.eqlIgnoreCase(status_str, "SUCCESS")) return .{};

    const io = std.Io.Threaded.global_single_threaded.io();
    const now_sec = std.Io.Clock.real.now(io).toSeconds();
    var acc: AccountInfo = .{
        .logged_in = true,
        .auth_method = try a.dupe(u8, "google"),
    };
    errdefer acc.deinit(a);

    const quota: ?QuotaInfo = if (buckets.items.len > 0) .{
        .buckets = try buckets.toOwnedSlice(a),
        .updated_at = now_sec,
    } else blk: {
        buckets.deinit(a);
        break :blk null;
    };
    return .{ .account = acc, .quota = quota };
}

fn looksLikeAgyVerificationRequired(stdout: []const u8, stderr: []const u8) bool {
    for ([_][]const u8{
        "verification required",
        "verify your account",
        "account verification",
        "validation_required",
    }) |needle| {
        if (containsIgnoreCase(stdout, needle) or containsIgnoreCase(stderr, needle)) return true;
    }
    return false;
}

fn looksLikeAgyUnauthenticated(stdout: []const u8, stderr: []const u8) bool {
    for ([_][]const u8{
        "not signed in",
        "not logged in",
        "sign in",
        "please log in",
        "unauthenticated",
        "authentication required",
        "no valid credentials",
        "oauth login",
        "opening browser",
    }) |needle| {
        if (containsIgnoreCase(stdout, needle) or containsIgnoreCase(stderr, needle)) return true;
    }
    return false;
}

fn enrichAgyAccountFromSettings(a: Allocator, acc: *AccountInfo, env: *const std.process.Environ.Map) !bool {
    var found = false;
    var candidates: [2]?[]u8 = .{ null, null };
    defer for (candidates) |p| if (p) |s| a.free(s);
    if (getEnvTrimmed(env, "GEMINI_HOME")) |gh| {
        candidates[0] = try std.fs.path.join(a, &.{ gh, "antigravity-cli", "settings.json" });
    }
    if (homeDirFromEnv(env)) |home| {
        candidates[1] = try std.fs.path.join(a, &.{ home, ".gemini", "antigravity-cli", "settings.json" });
    }
    const Cfg = struct {
        authType: ?[]const u8 = null,
        email: ?[]const u8 = null,
        tier: ?[]const u8 = null,
    };
    for (candidates) |maybe_p| {
        const p = maybe_p orelse continue;
        const raw = readFileLimitedAlloc(a, p, 256 << 10) orelse continue;
        defer a.free(raw);
        const parsed = std.json.parseFromSlice(Cfg, a, raw, .{ .ignore_unknown_fields = true }) catch continue;
        defer parsed.deinit();
        if (std.mem.trim(u8, optStr(parsed.value.authType), " \t\r\n").len > 0) {
            try replaceOwned(a, &acc.auth_method, optStr(parsed.value.authType));
        }
        if (std.mem.trim(u8, optStr(parsed.value.email), " \t\r\n").len > 0) {
            try setIfEmpty(a, &acc.email, optStr(parsed.value.email));
            found = true;
        }
        if (std.mem.trim(u8, optStr(parsed.value.tier), " \t\r\n").len > 0) {
            try setIfEmpty(a, &acc.plan, optStr(parsed.value.tier));
            found = true;
        }
        return found;
    }
    return false;
}

fn readDisplayEmailFileAlloc(a: Allocator, path: []const u8) ?[]u8 {
    const raw = readFileLimitedAlloc(a, path, 16 << 10) orelse return null;
    defer a.free(raw);
    const Doc = struct { email: ?[]const u8 = null };
    const parsed = std.json.parseFromSlice(Doc, a, raw, .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();
    const e = std.mem.trim(u8, optStr(parsed.value.email), " \t\r\n");
    if (e.len > 0 and std.mem.indexOfScalar(u8, e, '@') != null) {
        return a.dupe(u8, e) catch null;
    }
    return null;
}

fn enrichAgyAccountFromDisplayCache(a: Allocator, acc: *AccountInfo, data_dir: []const u8, real_home: ?[]const u8) !void {
    if ((!acc.logged_in and !acc.needs_relogin) or acc.email.len > 0) return;
    if (data_dir.len > 0 and !std.mem.eql(u8, data_dir, ":memory:")) {
        const p = try std.fs.path.join(a, &.{ data_dir, "runtime-profiles", "agy", "display_account.json" });
        defer a.free(p);
        if (readDisplayEmailFileAlloc(a, p)) |email| {
            acc.email = email;
            return;
        }
    }
    // Read-only fallback for dev-channel sessions (`.kephal-dev`) when the user
    // previously signed into AGY from the default `~/.kephal` profile.
    if (real_home) |home| {
        const p = try std.fs.path.join(a, &.{ home, ".kephal", "runtime-profiles", "agy", "display_account.json" });
        defer a.free(p);
        if (readDisplayEmailFileAlloc(a, p)) |email| {
            acc.email = email;
            return;
        }
    }
}

fn parseAgyLoginStatusEmail(raw: []const u8) []const u8 {
    // Parse output like `Signed in as vikingchen602@gmail.com (Google OAuth).`
    var tok_it = std.mem.tokenizeAny(u8, raw, " \t\r\n()[]<>\"',;:");
    while (tok_it.next()) |tok| {
        const clean = std.mem.trimEnd(u8, tok, ".");
        const at = std.mem.indexOfScalar(u8, clean, '@') orelse continue;
        if (at == 0 or at + 3 >= clean.len) continue;
        if (std.mem.indexOfScalarPos(u8, clean, at + 1, '.') == null) continue;
        return clean;
    }
    return "";
}

fn saveAgyDisplayEmail(a: Allocator, data_dir: []const u8, email: []const u8) void {
    const trimmed = std.mem.trim(u8, email, " \t\r\n");
    if (data_dir.len == 0 or std.mem.eql(u8, data_dir, ":memory:") or trimmed.len == 0) return;
    if (std.mem.indexOfScalar(u8, trimmed, '@') == null) return;
    const dir_p = std.fs.path.join(a, &.{ data_dir, "runtime-profiles", "agy" }) catch return;
    defer a.free(dir_p);
    const io = std.Io.Threaded.global_single_threaded.io();
    std.Io.Dir.cwd().createDirPath(io, dir_p) catch return;
    const file_p = std.fs.path.join(a, &.{ dir_p, "display_account.json" }) catch return;
    defer a.free(file_p);
    var rb: shared.json_raw.RawBuilder = .{};
    defer rb.deinit(a);
    var f = true;
    rb.beginObject(a) catch return;
    rb.fieldString(a, &f, "email", trimmed) catch return;
    rb.endObject(a) catch return;
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file_p, .data = rb.bytes() }) catch {};
}

fn clearAgyAuthCaches(a: Allocator, data_dir: []const u8, is_logout: bool) void {
    if (data_dir.len == 0 or std.mem.eql(u8, data_dir, ":memory:")) return;
    const io = std.Io.Threaded.global_single_threaded.io();
    // Clear stale display email so the next probe fetches the newly signed-in account email cleanly.
    if (std.fs.path.join(a, &.{ data_dir, "runtime-profiles", "agy", "display_account.json" })) |p| {
        defer a.free(p);
        std.Io.Dir.cwd().deleteFile(io, p) catch {};
    } else |_| {}
    // Clear cached AGY userInfo/onboarding in Kephal's probe-home and ACP profile dirs.
    for ([_][]const []const u8{
        &.{ data_dir, "runtime-profiles", "agy", "probe-home", ".gemini", "antigravity-cli", "cache" },
        &.{ data_dir, "runtime-profiles", "agy", "acp", "antigravity-cli", "cache" },
    }) |parts| {
        if (std.fs.path.join(a, parts)) |p| {
            defer a.free(p);
            std.Io.Dir.cwd().deleteTree(io, p) catch {};
        } else |_| {}
    }
    if (is_logout) {
        for (credentials.agy_tokens) |name| {
            const p = std.fs.path.join(a, &.{ data_dir, "runtime-profiles", "agy", "probe-home", ".gemini", "antigravity-cli", name }) catch continue;
            defer a.free(p);
            std.Io.Dir.cwd().deleteFile(io, p) catch {};
            // ACP normally uses links. Never delete an independent regular
            // file in that profile or follow the link into the user's home.
            if (!is_windows) {
                const link = std.fs.path.join(a, &.{ data_dir, "runtime-profiles", "agy", "acp", "antigravity-cli", name }) catch continue;
                defer a.free(link);
                const st = std.Io.Dir.cwd().statFile(io, link, .{ .follow_symlinks = false }) catch continue;
                if (st.kind == .sym_link) std.Io.Dir.cwd().deleteFile(io, link) catch {};
            }
        }
        if (std.fs.path.join(a, &.{ data_dir, "runtime-profiles", "agy", "probe-home", ".config", "gcloud", "application_default_credentials.json" })) |p| {
            defer a.free(p);
            std.Io.Dir.cwd().deleteFile(io, p) catch {};
        } else |_| {}
    }
}

fn enrichAgyAccountFromLoginStatus(
    a: Allocator,
    cli_path: []const u8,
    cli_env: *const std.process.Environ.Map,
    cwd: ?[]const u8,
    acc: *AccountInfo,
    timeout_ms: i64,
    data_dir: []const u8,
    cancel: command.Cancel,
) !void {
    if ((!acc.logged_in and !acc.needs_relogin) or cli_path.len == 0) return;
    const run_val = runCliAlloc(a, cli_path, &.{ "login", "--status" }, @min(timeout_ms, 3_500), cli_env, cwd, cancel) catch return;
    var run = run_val;
    defer run.deinit(a);
    const email = if (parseAgyLoginStatusEmail(run.stdout).len > 0)
        parseAgyLoginStatusEmail(run.stdout)
    else
        parseAgyLoginStatusEmail(run.stderr);
    if (email.len > 0) {
        try replaceOwned(a, &acc.email, email);
        if (acc.logged_in) saveAgyDisplayEmail(a, data_dir, email);
    }
}

fn copyFileIfExists(a: Allocator, src: []const u8, dst: []const u8) void {
    const io = std.Io.Threaded.global_single_threaded.io();
    const raw = std.Io.Dir.cwd().readFileAlloc(io, src, a, .limited(256 << 10)) catch return;
    defer a.free(raw);
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dst, .data = raw }) catch {};
}

fn ensureSymlinkIfExists(src: []const u8, dst: []const u8) void {
    if (is_windows) return;
    const io = std.Io.Threaded.global_single_threaded.io();
    _ = std.Io.Dir.cwd().statFile(io, src, .{}) catch return;
    if (std.fs.path.dirname(dst)) |parent| {
        std.Io.Dir.cwd().createDirPath(io, parent) catch {};
    }
    std.Io.Dir.cwd().symLink(io, src, dst, .{}) catch {};
}

pub fn prepareAgyProbeHomeAlloc(a: Allocator, data_dir: []const u8, real_home: ?[]const u8) !?struct { dir: []u8, is_temp: bool } {
    const home = real_home orelse return null;
    const io = std.Io.Threaded.global_single_threaded.io();
    var probe_home: []u8 = undefined;
    var is_temp = false;
    if (data_dir.len > 0 and !std.mem.eql(u8, data_dir, ":memory:")) {
        probe_home = try std.fs.path.join(a, &.{ data_dir, "runtime-profiles", "agy", "probe-home" });
    } else {
        const base_tmp = if (is_windows)
            (if (std.c.getenv("TEMP")) |v| std.mem.span(v) else "C:\\Windows\\Temp")
        else
            "/tmp";
        const stamp = std.Io.Clock.awake.now(io).nanoseconds;
        const name = try std.fmt.allocPrint(a, "kephal-agy-probe-{d}", .{stamp});
        defer a.free(name);
        probe_home = try std.fs.path.join(a, &.{ base_tmp, name });
        is_temp = true;
    }
    errdefer {
        if (is_temp) std.Io.Dir.cwd().deleteTree(io, probe_home) catch {};
        a.free(probe_home);
    }

    const cfg_dir = try std.fs.path.join(a, &.{ probe_home, ".gemini", "config" });
    defer a.free(cfg_dir);
    const app_dir = try std.fs.path.join(a, &.{ probe_home, ".gemini", "antigravity-cli" });
    defer a.free(app_dir);
    try std.Io.Dir.cwd().createDirPath(io, cfg_dir);
    try std.Io.Dir.cwd().createDirPath(io, app_dir);

    const real_app = try std.fs.path.join(a, &.{ home, ".gemini", "antigravity-cli" });
    defer a.free(real_app);
    for (credentials.agy_tokens ++ [_][]const u8{"installation_id"}) |fname| {
        const src = try std.fs.path.join(a, &.{ real_app, fname });
        defer a.free(src);
        const dst = try std.fs.path.join(a, &.{ app_dir, fname });
        defer a.free(dst);
        if (std.mem.eql(u8, fname, "installation_id")) {
            copyFileIfExists(a, src, dst);
        } else {
            try credentials.mirror(a, io, src, dst);
        }
    }
    if (!is_windows) {
        for ([_][]const u8{ "bin", "builtin" }) |dname| {
            const src = try std.fs.path.join(a, &.{ real_app, dname });
            defer a.free(src);
            const dst = try std.fs.path.join(a, &.{ app_dir, dname });
            defer a.free(dst);
            ensureSymlinkIfExists(src, dst);
        }
        if (builtin.os.tag == .macos) {
            const src = try std.fs.path.join(a, &.{ home, "Library", "Keychains" });
            defer a.free(src);
            const dst = try std.fs.path.join(a, &.{ probe_home, "Library", "Keychains" });
            defer a.free(dst);
            ensureSymlinkIfExists(src, dst);
        } else if (builtin.os.tag == .linux) {
            const src = try std.fs.path.join(a, &.{ home, ".local", "share", "keyrings" });
            defer a.free(src);
            const dst = try std.fs.path.join(a, &.{ probe_home, ".local", "share", "keyrings" });
            defer a.free(dst);
            ensureSymlinkIfExists(src, dst);
        }
        const adc_src = try std.fs.path.join(a, &.{ home, ".config", "gcloud", "application_default_credentials.json" });
        defer a.free(adc_src);
        const adc_dst_dir = try std.fs.path.join(a, &.{ probe_home, ".config", "gcloud" });
        defer a.free(adc_dst_dir);
        std.Io.Dir.cwd().createDirPath(io, adc_dst_dir) catch {};
        const adc_dst = try std.fs.path.join(a, &.{ adc_dst_dir, "application_default_credentials.json" });
        defer a.free(adc_dst);
        try credentials.mirror(a, io, adc_src, adc_dst);
    }
    return .{ .dir = probe_home, .is_temp = is_temp };
}

fn hasAgyLocalToken(a: Allocator, real_home: ?[]const u8) bool {
    const home = real_home orelse return false;
    const io = std.Io.Threaded.global_single_threaded.io();
    for (credentials.agy_tokens) |name| {
        const tok_p = std.fs.path.join(a, &.{ home, ".gemini", "antigravity-cli", name }) catch return false;
        defer a.free(tok_p);
        const st = std.Io.Dir.cwd().statFile(io, tok_p, .{}) catch continue;
        if (st.kind == .file and st.size != 0) return true;
    }
    return false;
}

pub fn classifyAgyCliFailureAlloc(
    a: Allocator,
    stdout: []const u8,
    stderr: []const u8,
    has_local_creds: bool,
) !?AccountInfo {
    const now_s = nowUnixSeconds();
    if (looksLikeAgyVerificationRequired(stdout, stderr)) {
        var acc: AccountInfo = .{
            .logged_in = false,
            .auth_method = try a.dupe(u8, "google"),
            .checked_at = now_s,
        };
        errdefer acc.deinit(a);
        try acc.markExpired(a, "verification_required", "AGY requires account verification (HTTP 403). Sign in again to complete verification.");
        return acc;
    }
    if (looksLikeAgyUnauthenticated(stdout, stderr) or looksLikeAuthFailure(stdout) or looksLikeAuthFailure(stderr)) {
        var acc: AccountInfo = .{
            .logged_in = false,
            .auth_method = try a.dupe(u8, "google"),
            .checked_at = now_s,
        };
        errdefer acc.deinit(a);
        if (has_local_creds or looksLikeExpiredSession(stdout) or looksLikeExpiredSession(stderr)) {
            try acc.markExpired(a, "expired", "AGY session expired or revoked. Sign in again.");
        } else {
            try replaceOwned(a, &acc.status, "signed_out");
        }
        return acc;
    }
    return null;
}

fn probeAgyStatusAlloc(
    a: Allocator,
    cli_path: []const u8,
    base_env: *const std.process.Environ.Map,
    settings: ?std.json.Value,
    data_dir: []const u8,
    timeout_ms: i64,
    allow_cli: bool,
    cancel: command.Cancel,
) !StatusProbeResult {
    const now_s = nowUnixSeconds();
    var env = try buildRuntimeEnvAlloc(a, base_env, settings, "agy", &.{"CLOUD_CODE_URL"});
    defer env.deinit();
    const real_home = homeDirFromEnv(&env);
    const has_token_file = hasAgyLocalToken(a, real_home);

    if (allow_cli and cli_path.len > 0) {
        const probe_home = try prepareAgyProbeHomeAlloc(a, data_dir, real_home);
        defer if (probe_home) |ph| {
            if (ph.is_temp) {
                const io = std.Io.Threaded.global_single_threaded.io();
                std.Io.Dir.cwd().deleteTree(io, ph.dir) catch {};
            }
            a.free(ph.dir);
        };

        var cli_env = try env.clone(a);
        defer cli_env.deinit();
        try cli_env.put("BROWSER", "false");
        if (probe_home) |ph| {
            try cli_env.put("HOME", ph.dir);
            if (is_windows) try cli_env.put("USERPROFILE", ph.dir);
        }

        const cli_timeout = @min(timeout_ms, 7_000);
        const cwd = if (probe_home) |ph| ph.dir else null;
        if (runCliAlloc(a, cli_path, &.{ "usage", "--json" }, cli_timeout, &cli_env, cwd, cancel)) |run_val| {
            var run = run_val;
            defer run.deinit(a);
            if (run.stdout.len > 0) {
                var parsed = try parseAgyUsageJsonAlloc(a, run.stdout);
                if (parsed.account != null) {
                    parsed.account.?.checked_at = now_s;
                    try replaceOwned(a, &parsed.account.?.status, "valid");
                    _ = try enrichAgyAccountFromSettings(a, &parsed.account.?, &env);
                    try enrichAgyAccountFromLoginStatus(a, cli_path, &cli_env, cwd, &parsed.account.?, timeout_ms, data_dir, cancel);
                    try enrichAgyAccountFromDisplayCache(a, &parsed.account.?, data_dir, real_home);
                    return parsed;
                }
                parsed.deinit(a);
            }
            if (try classifyAgyCliFailureAlloc(a, run.stdout, run.stderr, has_token_file)) |failed_acc| {
                var acc = failed_acc;
                errdefer acc.deinit(a);
                const had_settings = try enrichAgyAccountFromSettings(a, &acc, &env);
                if (!acc.needs_relogin and (had_settings or acc.email.len > 0)) {
                    try acc.markExpired(a, "expired", "AGY session expired or revoked. Sign in again.");
                }
                if (acc.needs_relogin) {
                    try enrichAgyAccountFromLoginStatus(a, cli_path, &cli_env, cwd, &acc, timeout_ms, data_dir, cancel);
                    try enrichAgyAccountFromDisplayCache(a, &acc, data_dir, real_home);
                }
                return .{ .account = acc };
            }
            // Unrecognized non-zero `usage --json` failure: verify with fast `agy login --status`
            // rather than blindly assuming local settings/token files are still valid.
            if (run.exit_code != 0) {
                if (runCliAlloc(a, cli_path, &.{ "login", "--status" }, @min(timeout_ms, 3_500), &cli_env, cwd, cancel)) |st_val| {
                    var st = st_val;
                    defer st.deinit(a);
                    if (try classifyAgyCliFailureAlloc(a, st.stdout, st.stderr, has_token_file)) |failed_acc| {
                        var acc = failed_acc;
                        errdefer acc.deinit(a);
                        const had_settings = try enrichAgyAccountFromSettings(a, &acc, &env);
                        if (!acc.needs_relogin and (had_settings or acc.email.len > 0)) {
                            try acc.markExpired(a, "expired", "AGY session expired or revoked. Sign in again.");
                        }
                        if (acc.needs_relogin) try enrichAgyAccountFromDisplayCache(a, &acc, data_dir, real_home);
                        return .{ .account = acc };
                    }
                    const st_email = if (parseAgyLoginStatusEmail(st.stdout).len > 0)
                        parseAgyLoginStatusEmail(st.stdout)
                    else
                        parseAgyLoginStatusEmail(st.stderr);
                    if (st.exit_code == 0 and st_email.len > 0) {
                        var acc: AccountInfo = .{
                            .logged_in = true,
                            .auth_method = try a.dupe(u8, "google"),
                            .status = try a.dupe(u8, "valid"),
                            .checked_at = now_s,
                        };
                        errdefer acc.deinit(a);
                        try replaceOwned(a, &acc.email, st_email);
                        saveAgyDisplayEmail(a, data_dir, st_email);
                        _ = try enrichAgyAccountFromSettings(a, &acc, &env);
                        return .{ .account = acc };
                    }
                } else |_| {}
            }
        } else |_| {}
    }

    // Fallback: non-secret settings.json / oauth token presence check when CLI probe did not run or timed out.
    var acc: AccountInfo = .{
        .logged_in = true,
        .auth_method = try a.dupe(u8, "google"),
        .status = try a.dupe(u8, "valid"),
        .checked_at = now_s,
    };
    errdefer acc.deinit(a);
    const has_settings = try enrichAgyAccountFromSettings(a, &acc, &env);
    if (has_settings) {
        try enrichAgyAccountFromDisplayCache(a, &acc, data_dir, real_home);
        return .{ .account = acc };
    }
    if (has_token_file) {
        try enrichAgyAccountFromDisplayCache(a, &acc, data_dir, real_home);
        return .{ .account = acc };
    }
    acc.deinit(a);
    return .{ .account = .{
        .logged_in = false,
        .auth_method = try a.dupe(u8, "google"),
        .status = try a.dupe(u8, "signed_out"),
        .checked_at = now_s,
    } };
}

// ── 4. Pi Auth ───────────────────────────────────────────────────────────────

const PiEnvHint = struct {
    env_key: []const u8,
    provider: []const u8,
};

const pi_provider_env_hints = [_]PiEnvHint{
    .{ .env_key = "ANTHROPIC_API_KEY", .provider = "anthropic" },
    .{ .env_key = "ANTHROPIC_AUTH_TOKEN", .provider = "anthropic" },
    .{ .env_key = "OPENAI_API_KEY", .provider = "openai" },
    .{ .env_key = "GEMINI_API_KEY", .provider = "google" },
    .{ .env_key = "GOOGLE_API_KEY", .provider = "google" },
    .{ .env_key = "OPENROUTER_API_KEY", .provider = "openrouter" },
    .{ .env_key = "XAI_API_KEY", .provider = "xai" },
    .{ .env_key = "GROQ_API_KEY", .provider = "groq" },
    .{ .env_key = "MISTRAL_API_KEY", .provider = "mistral" },
    .{ .env_key = "DEEPSEEK_API_KEY", .provider = "deepseek" },
    .{ .env_key = "CEREBRAS_API_KEY", .provider = "cerebras" },
    .{ .env_key = "COPILOT_GITHUB_TOKEN", .provider = "github-copilot" },
    .{ .env_key = "GH_TOKEN", .provider = "github-copilot" },
    .{ .env_key = "AZURE_OPENAI_API_KEY", .provider = "azure-openai-responses" },
    .{ .env_key = "AWS_ACCESS_KEY_ID", .provider = "amazon-bedrock" },
    .{ .env_key = "AWS_BEARER_TOKEN_BEDROCK", .provider = "amazon-bedrock" },
    .{ .env_key = "GOOGLE_CLOUD_PROJECT", .provider = "google-vertex" },
    .{ .env_key = "KIMI_API_KEY", .provider = "kimi-coding" },
    .{ .env_key = "MINIMAX_API_KEY", .provider = "minimax" },
    .{ .env_key = "OPENCODE_API_KEY", .provider = "opencode" },
};

fn formatPiProviderDisplayName(prov: []const u8) []const u8 {
    if (std.ascii.eqlIgnoreCase(prov, "anthropic")) return "Anthropic";
    if (std.ascii.eqlIgnoreCase(prov, "magpie")) return "Magpie";
    if (std.ascii.eqlIgnoreCase(prov, "openai-codex")) return "OpenAI (Codex)";
    if (std.ascii.eqlIgnoreCase(prov, "openai")) return "OpenAI";
    if (std.ascii.eqlIgnoreCase(prov, "google") or std.ascii.eqlIgnoreCase(prov, "google-gemini-cli") or std.ascii.eqlIgnoreCase(prov, "google-vertex")) return "Google Gemini";
    if (std.ascii.eqlIgnoreCase(prov, "openrouter")) return "OpenRouter";
    if (std.ascii.eqlIgnoreCase(prov, "deepseek")) return "DeepSeek";
    if (std.ascii.eqlIgnoreCase(prov, "xai")) return "xAI";
    if (std.ascii.eqlIgnoreCase(prov, "siliconflow")) return "SiliconFlow";
    if (std.ascii.eqlIgnoreCase(prov, "ollama")) return "Ollama";
    if (std.ascii.eqlIgnoreCase(prov, "github-copilot")) return "GitHub Copilot";
    return prov;
}

fn addUniqueLower(a: Allocator, list: *std.ArrayList([]u8), seen: *std.StringHashMapUnmanaged(void), raw: []const u8) !void {
    const t = std.mem.trim(u8, raw, " \t\r\n");
    if (t.len == 0) return;
    const lower = try a.alloc(u8, t.len);
    for (t, lower) |ch, *dst| dst.* = std.ascii.toLower(ch);
    if (seen.contains(lower)) {
        a.free(lower);
        return;
    }
    errdefer a.free(lower);
    try seen.put(a, lower, {});
    try list.append(a, lower);
}

const PiBuiltinOAuth = struct {
    id: []const u8,
    name: []const u8,
    alias: []const u8 = "",
};

/// Native multi-OAuth providers supported by Pi (`@earendil-works/pi-coding-agent` 1.9+).
/// Each provider signs in independently via `pi auth login <id>` and stores credentials in `~/.pi/agent/auth.json`.
pub const pi_builtin_oauth_providers = [_]PiBuiltinOAuth{
    .{ .id = "google-ai-ultra", .name = "Google AI Ultra" },
    .{ .id = "openai-codex", .name = "OpenAI Codex" },
    .{ .id = "anthropic", .name = "Anthropic" },
    .{ .id = "github-copilot", .name = "GitHub Copilot" },
    .{ .id = "xai", .name = "xAI", .alias = "xai-auth" },
    .{ .id = "kimi-coding", .name = "Kimi Coding" },
    .{ .id = "meta", .name = "Meta (Muse)" },
    .{ .id = "openrouter", .name = "OpenRouter" },
    .{ .id = "openai", .name = "OpenAI (ChatGPT)" },
};

fn canonicalPiOAuthId(raw: []const u8) []const u8 {
    for (pi_builtin_oauth_providers) |spec| {
        if (std.ascii.eqlIgnoreCase(raw, spec.id)) return spec.id;
        if (spec.alias.len > 0 and std.ascii.eqlIgnoreCase(raw, spec.alias)) return spec.id;
    }
    return raw;
}

fn piOAuthDisplayName(id: []const u8) []const u8 {
    for (pi_builtin_oauth_providers) |spec| {
        if (std.ascii.eqlIgnoreCase(id, spec.id) or (spec.alias.len > 0 and std.ascii.eqlIgnoreCase(id, spec.alias))) {
            return spec.name;
        }
    }
    return formatPiProviderDisplayName(id);
}

pub fn piAgentDirAlloc(a: Allocator, env: *const std.process.Environ.Map) !?[]u8 {
    if (getEnvTrimmed(env, "PI_CODING_AGENT_DIR")) |dir| return try a.dupe(u8, dir);
    const home = homeDirFromEnv(env) orelse return null;
    return try std.fs.path.join(a, &.{ home, ".pi", "agent" });
}

// Pi's logout command removes credentials by their literal storage key, including
// API keys. Resolve the current OAuth entry before invoking it, even for a stale card.
fn piLogoutKeyAlloc(a: Allocator, dir: []const u8, provider: []const u8) !?[]u8 {
    const path = try std.fs.path.join(a, &.{ dir, "auth.json" });
    defer a.free(path);
    const raw = std.Io.Dir.cwd().readFileAlloc(std.Io.Threaded.global_single_threaded.io(), path, a, .limited(256 << 10)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer a.free(raw);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidAuthFile;
    var it = parsed.value.object.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        if (!std.ascii.eqlIgnoreCase(canonicalPiOAuthId(key), canonicalPiOAuthId(provider))) continue;
        if (kv.value_ptr.* != .object) continue;
        const kind = kv.value_ptr.object.get("type") orelse continue;
        if (kind != .string or !std.mem.eql(u8, kind.string, "oauth")) continue;
        if (!isValidProviderToken(key) or key[0] == '-') return error.InvalidParams;
        return try a.dupe(u8, key);
    }
    return null;
}

pub fn canonicalOAuthProviderId(runtime_id: []const u8, raw: []const u8) []const u8 {
    if (std.ascii.eqlIgnoreCase(runtime_id, "pi")) return canonicalPiOAuthId(raw);
    return std.mem.trim(u8, raw, " \t\r\n");
}

fn jsonBoolField(obj: std.json.ObjectMap, key: []const u8) bool {
    const v = obj.get(key) orelse return false;
    return v == .bool and v.bool;
}

const jsonTrimmedStr = @import("shared").fields.trimmedString;

// OAuthProviderStatus.email is the per-connection display string (OpenCode
// labels can be handles). Never promote it to the runtime's billing identity.
fn displayableIdentity(value: []const u8) bool {
    if (value.len == 0 or value.len > 254 or !std.unicode.utf8ValidateSlice(value)) return false;
    for (value) |ch| if (std.ascii.isControl(ch)) return false;
    for ([_][]const u8{ "cred_", "sk-", "sk_", "ghp_", "gho_", "github_pat_", "eyJ", "Bearer ", "oauth:", "ya29." }) |prefix| {
        if (std.ascii.startsWithIgnoreCase(value, prefix)) return false;
    }
    if (std.mem.indexOfAny(u8, value, "/\\=?") != null) return false;
    if (value.len >= 32 and std.mem.indexOfAny(u8, value, "@ ") == null) return false;
    return true;
}

fn identityField(obj: std.json.ObjectMap, keys: []const []const u8, depth: u8) []const u8 {
    for (keys) |key| {
        const v = jsonTrimmedStr(obj, key);
        if (displayableIdentity(v)) return v;
    }
    if (depth > 0) {
        for ([_][]const u8{ "account", "user", "profile", "metadata" }) |key| {
            const child = obj.get(key) orelse continue;
            if (child != .object) continue;
            const v = identityField(child.object, keys, depth - 1);
            if (v.len > 0) return v;
        }
    }
    return "";
}

fn oauthIdentityAlloc(a: Allocator, obj: std.json.ObjectMap, source: enum { pi, opencode }) ![]u8 {
    const mail = identityField(obj, &.{ "email", "emailAddress", "email_address", "accountEmail", "account_email" }, 2);
    if (mail.len != 0) return a.dupe(u8, mail);

    // Only use claims for display. Login state, expiry and logout targeting
    // are determined independently by the runtime. Never use refresh tokens.
    if (source == .pi) {
        for ([_][]const u8{ "idToken", "id_token", "access" }) |key| {
            const token = jsonTrimmedStr(obj, key);
            if (token.len == 0 or token.len > 32 * 1024 or std.mem.countScalar(u8, token, '.') != 2) continue;
            var claims = try parseOpenAIJwtClaimsAlloc(a, token);
            defer claims.deinit(a);
            if (displayableIdentity(claims.email)) return a.dupe(u8, claims.email);
        }
    }
    const handle = identityField(obj, &.{ "username", "userName", "user_name", "preferred_username", "login", "displayName", "display_name" }, 2);
    if (handle.len != 0) return a.dupe(u8, handle);
    for ([_][]const u8{ "user", "account", "profile" }) |key| {
        const child = obj.get(key) orelse continue;
        if (child != .object) continue;
        const name = jsonTrimmedStr(child.object, "name");
        if (displayableIdentity(name)) return a.dupe(u8, name);
    }
    const label = jsonTrimmedStr(obj, "label");
    if (displayableIdentity(label) and !std.ascii.eqlIgnoreCase(label, "oauth") and !std.ascii.eqlIgnoreCase(label, "default")) return a.dupe(u8, label);

    // Explicit account IDs only. A connection's "id" is a credential locator.
    for ([_][]const u8{ "accountId", "account_id", "userId", "user_id" }) |key| {
        const raw = jsonTrimmedStr(obj, key);
        if (raw.len < 6 or raw.len > 128 or std.mem.startsWith(u8, raw, "cred_")) continue;
        for (raw) |ch| {
            if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_') break;
        } else return std.fmt.allocPrint(a, "…{s}", .{raw[raw.len - 4 ..]});
    }
    return &.{};
}

fn jsonExpiryUnix(obj: std.json.ObjectMap) i64 {
    for ([_][]const u8{ "expires", "expiresAt", "expires_at" }) |k| {
        if (obj.get(k)) |ev| {
            const raw: i64 = switch (ev) {
                .integer => |n| n,
                .float => |fl| @intFromFloat(fl),
                else => 0,
            };
            if (raw > 0) return normalizeUnixSeconds(raw);
        }
    }
    return 0;
}

fn isExpiredStatusString(raw: []const u8) bool {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return false;
    return std.ascii.eqlIgnoreCase(s, "needs_auth") or
        std.ascii.eqlIgnoreCase(s, "expired") or
        std.ascii.eqlIgnoreCase(s, "revoked") or
        std.ascii.eqlIgnoreCase(s, "invalid") or
        std.ascii.eqlIgnoreCase(s, "unauthenticated") or
        std.ascii.eqlIgnoreCase(s, "error");
}

fn probePiStatusAlloc(
    a: Allocator,
    base_env: *const std.process.Environ.Map,
    settings: ?std.json.Value,
) !StatusProbeResult {
    const now_s = nowUnixSeconds();
    var env = try buildRuntimeEnvAlloc(a, base_env, settings, "pi", &.{});
    defer env.deinit();

    const OAuthHit = struct {
        id: []u8,
        email: []u8 = &.{},
        expires_at: i64 = 0,
        expired: bool = false,
        status_message: []u8 = &.{},
    };
    var oauth_hits: std.ArrayList(OAuthHit) = .empty;
    defer {
        for (oauth_hits.items) |h| {
            a.free(h.id);
            if (h.email.len > 0) a.free(h.email);
            if (h.status_message.len > 0) a.free(h.status_message);
        }
        oauth_hits.deinit(a);
    }
    var key_providers: std.ArrayList([]u8) = .empty;
    defer {
        for (key_providers.items) |p| a.free(p);
        key_providers.deinit(a);
    }
    var seen_keys: std.StringHashMapUnmanaged(void) = .empty;
    defer seen_keys.deinit(a);

    const agent_dir = try piAgentDirAlloc(a, &env);
    defer if (agent_dir) |d| a.free(d);

    // Read ONLY Pi's own `auth.json` — Codex and all other OAuth providers sign in independently via `pi auth login <provider>`.
    if (agent_dir) |dir| {
        const auth_path = try std.fs.path.join(a, &.{ dir, "auth.json" });
        defer a.free(auth_path);
        if (readFileLimitedAlloc(a, auth_path, 256 << 10)) |raw| {
            defer a.free(raw);
            if (std.json.parseFromSlice(std.json.Value, a, raw, .{})) |parsed| {
                defer parsed.deinit();
                if (parsed.value == .object) {
                    var it = parsed.value.object.iterator();
                    while (it.next()) |kv| {
                        if (kv.value_ptr.* != .object) continue;
                        const obj = kv.value_ptr.object;
                        const ctype = jsonTrimmedStr(obj, "type");
                        if (std.mem.eql(u8, ctype, "oauth")) {
                            const acc_tok = jsonTrimmedStr(obj, "access");
                            const ref_tok = jsonTrimmedStr(obj, "refresh");
                            const needs_flag = jsonBoolField(obj, "needs_auth") or jsonBoolField(obj, "needsAuth");
                            const st_str = jsonTrimmedStr(obj, "status");
                            const err_str = blk: {
                                const e1 = jsonTrimmedStr(obj, "error");
                                if (e1.len > 0) break :blk e1;
                                const e2 = jsonTrimmedStr(obj, "last_error");
                                if (e2.len > 0) break :blk e2;
                                break :blk jsonTrimmedStr(obj, "lastError");
                            };
                            const explicit_expired = needs_flag or isExpiredStatusString(st_str) or err_str.len > 0;
                            if (acc_tok.len == 0 and ref_tok.len == 0 and !explicit_expired) continue;

                            const canon = canonicalPiOAuthId(kv.key_ptr.*);
                            const dup = for (oauth_hits.items) |h| {
                                if (std.ascii.eqlIgnoreCase(h.id, canon)) break true;
                            } else false;
                            if (dup) continue;

                            var exp_s = jsonExpiryUnix(obj);
                            if (exp_s == 0 and acc_tok.len > 0) exp_s = parseJwtExp(a, acc_tok);
                            const time_expired = ref_tok.len == 0 and exp_s > 0 and exp_s <= now_s + 30;
                            const is_expired = explicit_expired or time_expired;

                            const hit_email = try oauthIdentityAlloc(a, obj, .pi);
                            errdefer if (hit_email.len > 0) a.free(hit_email);

                            var hit_msg: []u8 = &.{};
                            if (is_expired) {
                                const msg_src = if (err_str.len > 0) err_str else "OAuth token expired. Sign in again.";
                                hit_msg = try a.dupe(u8, msg_src);
                            }
                            errdefer if (hit_msg.len > 0) a.free(hit_msg);

                            const id_copy = try a.alloc(u8, canon.len);
                            for (canon, id_copy) |ch, *dst| dst.* = std.ascii.toLower(ch);
                            errdefer a.free(id_copy);
                            try oauth_hits.append(a, .{
                                .id = id_copy,
                                .email = hit_email,
                                .expires_at = exp_s,
                                .expired = is_expired,
                                .status_message = hit_msg,
                            });
                        } else if (std.mem.eql(u8, ctype, "api_key")) {
                            const key_tok = jsonTrimmedStr(obj, "key");
                            if (key_tok.len > 0) try addUniqueLower(a, &key_providers, &seen_keys, kv.key_ptr.*);
                        }
                    }
                }
            } else |_| {}
        }
    }

    for (pi_provider_env_hints) |hint| {
        if (getEnvTrimmed(&env, hint.env_key) != null) {
            try addUniqueLower(a, &key_providers, &seen_keys, hint.provider);
        }
    }

    // Build ordered multi-OAuth status list (all built-in Pi OAuth providers + any extra OAuth entries in auth.json).
    var list: std.ArrayList(OAuthProviderStatus) = .empty;
    errdefer {
        for (list.items) |*item| item.deinit(a);
        list.deinit(a);
    }
    var usable_oauth: usize = 0;
    var expired_oauth: usize = 0;
    for (oauth_hits.items) |h| {
        if (h.expired) expired_oauth += 1 else usable_oauth += 1;
    }

    for (pi_builtin_oauth_providers) |spec| {
        var entry = OAuthProviderStatus{
            .id = try a.dupe(u8, spec.id),
            .name = try a.dupe(u8, spec.name),
            .connected = false,
            .auth_type = try a.dupe(u8, "oauth"),
        };
        errdefer entry.deinit(a);
        for (oauth_hits.items) |h| {
            if (std.ascii.eqlIgnoreCase(h.id, spec.id)) {
                entry.expires_at = h.expires_at;
                if (h.email.len > 0) entry.email = try a.dupe(u8, h.email);
                if (h.expired) {
                    entry.connected = false;
                    entry.needs_relogin = true;
                    try replaceOwned(a, &entry.auth_type, "needs_auth");
                    try replaceOwned(a, &entry.status, "expired");
                    if (h.status_message.len > 0) entry.status_message = try a.dupe(u8, h.status_message);
                } else {
                    entry.connected = true;
                    try replaceOwned(a, &entry.status, "valid");
                }
                break;
            }
        }
        try list.append(a, entry);
    }
    for (oauth_hits.items) |h| {
        const is_builtin = for (pi_builtin_oauth_providers) |spec| {
            if (std.ascii.eqlIgnoreCase(h.id, spec.id)) break true;
        } else false;
        if (is_builtin) continue;
        var extra = OAuthProviderStatus{
            .id = try a.dupe(u8, h.id),
            .name = try a.dupe(u8, piOAuthDisplayName(h.id)),
            .connected = !h.expired,
            .expires_at = h.expires_at,
            .auth_type = try a.dupe(u8, if (h.expired) "needs_auth" else "oauth"),
            .needs_relogin = h.expired,
            .status = try a.dupe(u8, if (h.expired) "expired" else "valid"),
        };
        errdefer extra.deinit(a);
        if (h.email.len > 0) extra.email = try a.dupe(u8, h.email);
        if (h.expired and h.status_message.len > 0) extra.status_message = try a.dupe(u8, h.status_message);
        try list.append(a, extra);
    }

    const total = usable_oauth + key_providers.items.len;
    const method = if (usable_oauth > 0 and key_providers.items.len > 0)
        "oauth+api_key"
    else if (usable_oauth > 0 or expired_oauth > 0)
        "oauth"
    else if (key_providers.items.len > 0)
        "api_key"
    else
        "pi";

    var acc: AccountInfo = .{
        .logged_in = total > 0,
        .auth_method = try a.dupe(u8, method),
        .checked_at = now_s,
        .oauth_providers = try list.toOwnedSlice(a),
    };
    errdefer acc.deinit(a);
    if (total > 0) {
        try replaceOwned(a, &acc.status, "valid");
    } else if (expired_oauth > 0) {
        try acc.markExpired(a, "expired", "Pi OAuth credentials expired. Sign in again.");
    } else {
        try replaceOwned(a, &acc.status, "signed_out");
    }
    return .{ .account = acc };
}

// ── 5. DimAgent Auth ─────────────────────────────────────────────────────────

pub fn parseDimAuthJsonAlloc(a: Allocator, raw: []const u8) !?AccountInfo {
    const parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const root = parsed.value.object;
    const now_s = nowUnixSeconds();

    var state_str: []const u8 = "";
    var state_subject: []const u8 = "";
    var state_error: []const u8 = "";
    if (root.get("dimAccountState")) |v| if (v == .object) {
        state_str = jsonTrimmedStr(v.object, "state");
        state_error = jsonTrimmedStr(v.object, "error");
        if (state_error.len == 0) state_error = jsonTrimmedStr(v.object, "message");
        if (v.object.get("identity")) |iv| if (iv == .object) {
            state_subject = jsonTrimmedStr(iv.object, "subject");
        };
    };
    const state_expired = isExpiredStatusString(state_str);

    // Preferred native Dim OAuth (`nextApiOauth`), then `openaiCodex`, then any other OAuth entry.
    const preferred = [_]struct { key: []const u8, plan: []const u8 }{
        .{ .key = "nextApiOauth", .plan = "Dim OAuth" },
        .{ .key = "openaiCodex", .plan = "OpenAI ChatGPT" },
    };
    for (preferred) |pref| {
        if (root.get(pref.key)) |v| if (v == .object) {
            if (try extractDimOAuthEntryAlloc(a, v.object, pref.plan, state_expired and std.mem.eql(u8, pref.key, "nextApiOauth"), state_error, now_s)) |acc| {
                return acc;
            }
        };
    }
    var it = root.iterator();
    while (it.next()) |kv| {
        if (std.mem.eql(u8, kv.key_ptr.*, "dimAccountState")) continue;
        if (kv.value_ptr.* != .object) continue;
        if (try extractDimOAuthEntryAlloc(a, kv.value_ptr.object, kv.key_ptr.*, state_expired, state_error, now_s)) |acc| return acc;
    }
    if (std.ascii.eqlIgnoreCase(state_str, "authenticated")) {
        var acc: AccountInfo = .{
            .logged_in = true,
            .auth_method = try a.dupe(u8, "oauth"),
            .plan = try a.dupe(u8, "Dim OAuth"),
            .status = try a.dupe(u8, "valid"),
            .checked_at = now_s,
        };
        errdefer acc.deinit(a);
        try setIfEmpty(a, &acc.workspace, state_subject);
        return acc;
    }
    if (state_expired) {
        var acc: AccountInfo = .{
            .logged_in = false,
            .auth_method = try a.dupe(u8, "oauth"),
            .plan = try a.dupe(u8, "Dim OAuth"),
            .checked_at = now_s,
        };
        errdefer acc.deinit(a);
        try setIfEmpty(a, &acc.workspace, state_subject);
        try acc.markExpired(a, "expired", if (state_error.len > 0) state_error else "DimAgent session expired. Sign in again.");
        return acc;
    }
    return null;
}

fn extractDimOAuthEntryAlloc(
    a: Allocator,
    obj: std.json.ObjectMap,
    plan_name: []const u8,
    state_expired: bool,
    state_error: []const u8,
    now_s: i64,
) !?AccountInfo {
    const ctype = jsonTrimmedStr(obj, "type");
    if (!std.ascii.eqlIgnoreCase(ctype, "oauth")) return null;
    const access = jsonTrimmedStr(obj, "access");
    const refresh = jsonTrimmedStr(obj, "refresh");
    const needs_flag = jsonBoolField(obj, "needs_auth") or jsonBoolField(obj, "needsAuth");
    const st_str = jsonTrimmedStr(obj, "status");
    const err_str = blk: {
        const e1 = jsonTrimmedStr(obj, "error");
        if (e1.len > 0) break :blk e1;
        const e2 = jsonTrimmedStr(obj, "lastError");
        if (e2.len > 0) break :blk e2;
        break :blk jsonTrimmedStr(obj, "last_error");
    };
    const explicit_expired = state_expired or needs_flag or isExpiredStatusString(st_str) or err_str.len > 0;
    if (access.len == 0 and refresh.len == 0 and !explicit_expired) return null;

    var exp_s = jsonExpiryUnix(obj);
    if (exp_s == 0 and access.len > 0) exp_s = parseJwtExp(a, access);
    const time_expired = refresh.len == 0 and exp_s > 0 and exp_s <= now_s + 30;
    const is_expired = explicit_expired or time_expired;

    var acc: AccountInfo = .{
        .logged_in = !is_expired,
        .auth_method = try a.dupe(u8, "oauth"),
        .expires_at = exp_s,
        .checked_at = now_s,
    };
    errdefer acc.deinit(a);
    if (obj.get("email")) |v| if (v == .string) try setIfEmpty(a, &acc.email, v.string);
    if (obj.get("accountLabel")) |v| if (v == .string) {
        if (std.mem.indexOfScalar(u8, v.string, '@') != null) {
            try setIfEmpty(a, &acc.email, v.string);
        } else {
            try setIfEmpty(a, &acc.workspace, v.string);
        }
    };
    if (obj.get("relayBaseUrl")) |v| if (v == .string) try setIfEmpty(a, &acc.endpoint, v.string);
    try setIfEmpty(a, &acc.plan, plan_name);
    if (is_expired) {
        const msg = if (err_str.len > 0) err_str else if (state_error.len > 0) state_error else "DimAgent session expired. Sign in again.";
        try acc.markExpired(a, "expired", msg);
    } else {
        try replaceOwned(a, &acc.status, "valid");
    }
    return acc;
}

/// Dim installs several channels side by side. A missing or signed-out
/// account in one of them must not expose an account from another one.
fn dimChannelHome(cli_path: []const u8, cli_version: []const u8) []const u8 {
    // Kephal's native archives call every channel "dimcode". Use the
    // installed version when available, and the launcher name offline.
    const version = @import("version.zig").extractSemver(cli_version);
    if (version.len > 0) {
        if (std.mem.indexOf(u8, version, "-alpha") != null) return ".dimcode-alpha";
        if (std.mem.indexOf(u8, version, "-nightly") != null) return ".dimcode-nightly";
        return ".dimcode";
    }
    const exe = std.fs.path.stem(cli_path);
    if (std.ascii.eqlIgnoreCase(exe, "dima") or std.ascii.eqlIgnoreCase(exe, "dimcode-alpha")) return ".dimcode-alpha";
    if (std.ascii.eqlIgnoreCase(exe, "dimn") or std.ascii.eqlIgnoreCase(exe, "dim-nightly") or
        std.ascii.eqlIgnoreCase(exe, "dimcode-nightly")) return ".dimcode-nightly";
    return ".dimcode";
}

fn dimAuthExists(a: Allocator, dir: []const u8) !bool {
    const path = try std.fs.path.join(a, &.{ dir, "auth.json" });
    defer a.free(path);
    std.Io.Dir.cwd().access(std.Io.Threaded.global_single_threaded.io(), path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

/// The configured directory is authoritative even when empty. Prefer a
/// managed account to CLI discovery and keep signed-out files authoritative.
fn dimAccountHomeAlloc(a: Allocator, env: *const std.process.Environ.Map, data_dir: []const u8, fallback: ?[]const u8) !?[]u8 {
    if (getEnvTrimmed(env, "DIMCODE_HOME")) |dir| return try a.dupe(u8, dir);
    if (data_dir.len > 0 and !std.mem.eql(u8, data_dir, ":memory:")) {
        const managed = try std.fs.path.join(a, &.{ data_dir, "runtime-profiles", "dim", "home" });
        errdefer a.free(managed);
        if (try dimAuthExists(a, managed)) return managed;
        a.free(managed);
    }
    // Interactive sign-in lets the installed CLI choose its native directory.
    const channel = fallback orelse return null;
    const home = homeDirFromEnv(env) orelse return null;
    const dir = try std.fs.path.join(a, &.{ home, channel });
    errdefer a.free(dir);
    if (std.mem.eql(u8, channel, ".dimcode") and !try dimAuthExists(a, dir)) {
        const legacy = try std.fs.path.join(a, &.{ dir, "v2" });
        errdefer a.free(legacy);
        if (try dimAuthExists(a, legacy)) {
            a.free(dir);
            return legacy;
        }
        a.free(legacy);
    }
    return dir;
}

pub fn probeDimStatusAlloc(
    a: Allocator,
    cli_path: []const u8,
    base_env: *const std.process.Environ.Map,
    settings: ?std.json.Value,
    data_dir: []const u8,
    cli_version: []const u8,
) !StatusProbeResult {
    const now_s = nowUnixSeconds();
    var env = try buildRuntimeEnvAlloc(a, base_env, settings, "dim", &.{});
    defer env.deinit();

    // Read DimAgent's `auth.json` directly instead of invoking `dima account`,
    // which would auto-spawn a detached `dimcode-server` daemon holding stdout pipes open.
    const product_home = try dimAccountHomeAlloc(a, &env, data_dir, dimChannelHome(cli_path, cli_version));
    defer if (product_home) |h| a.free(h);

    if (product_home) |ph| {
        const auth_path = try std.fs.path.join(a, &.{ ph, "auth.json" });
        defer a.free(auth_path);
        if (readFileLimitedAlloc(a, auth_path, 256 << 10)) |raw| {
            defer a.free(raw);
            if (try parseDimAuthJsonAlloc(a, raw)) |acc| {
                return .{ .account = acc };
            }
        }
    }

    if (getEnvTrimmed(&env, "DIM_API_KEY") != null or getEnvTrimmed(&env, "DIM_AUTH_TOKEN") != null) {
        return .{ .account = .{
            .logged_in = true,
            .auth_method = try a.dupe(u8, "api_key"),
            .status = try a.dupe(u8, "valid"),
            .checked_at = now_s,
        } };
    }
    return .{ .account = .{
        .logged_in = false,
        .status = try a.dupe(u8, "signed_out"),
        .checked_at = now_s,
    } };
}

// ── Public dispatcher ────────────────────────────────────────────────────────

// OpenCode 2 stores accounts in its own database. Only consume the public
// auth list projection; an integration may have multiple saved credentials.
fn parseOpenCodeAccounts(a: Allocator, raw: []const u8) !AccountInfo {
    const Integration = struct { id: []const u8, connections: []const std.json.Value = &.{} };
    const parsed = try std.json.parseFromSlice([]const Integration, a, raw, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    var list: std.ArrayList(OAuthProviderStatus) = .empty;
    defer {
        for (list.items) |*op| op.deinit(a);
        list.deinit(a);
    }
    const now_s = nowUnixSeconds();
    var acc: AccountInfo = .{ .checked_at = now_s };
    errdefer acc.deinit(a);
    var any_expired = false;
    for (shared.protocol.opencode_oauth) |spec| {
        const start = list.items.len;
        for (parsed.value) |integration| {
            if (!std.mem.eql(u8, integration.id, spec.id)) continue;
            for (integration.connections) |item| {
                if (item != .object) continue;
                const conn = item.object;
                if (!std.mem.eql(u8, jsonTrimmedStr(conn, "type"), "credential") or !std.mem.eql(u8, jsonTrimmedStr(conn, "method"), "oauth")) continue;
                const credential = jsonTrimmedStr(conn, "id");
                if (!std.mem.startsWith(u8, credential, "cred_") or !isValidProviderToken(credential)) continue;
                const op = try list.addOne(a);
                const status = conn.get("status") orelse std.json.Value.null;
                const status_s = if (status == .object) jsonTrimmedStr(status.object, "status") else jsonTrimmedStr(conn, "status");
                const status_msg = if (status == .object) jsonTrimmedStr(status.object, "message") else "";
                const expired = isExpiredStatusString(status_s);
                op.* = .{
                    .connected = !expired,
                    .needs_relogin = expired,
                };
                op.credential_id = try a.dupe(u8, credential);
                op.email = try oauthIdentityAlloc(a, conn, .opencode);
                op.auth_type = try a.dupe(u8, if (expired) "needs_auth" else "oauth");
                op.status = try a.dupe(u8, if (expired) "expired" else "valid");
                if (expired) {
                    any_expired = true;
                    op.status_message = try a.dupe(u8, if (status_msg.len > 0) status_msg else "OpenCode OAuth credential expired. Sign in again.");
                } else {
                    acc.logged_in = true;
                }
            }
        }
        if (list.items.len == start) try list.append(a, .{});
        for (list.items[start..]) |*op| {
            op.id = try a.dupe(u8, spec.id);
            op.name = try a.dupe(u8, spec.name);
        }
    }
    if (acc.logged_in) {
        acc.auth_method = try a.dupe(u8, "oauth");
        try replaceOwned(a, &acc.status, "valid");
    } else if (any_expired) {
        acc.auth_method = try a.dupe(u8, "oauth");
        try acc.markExpired(a, "expired", "OpenCode OAuth account expired. Sign in again.");
    } else {
        try replaceOwned(a, &acc.status, "signed_out");
    }
    acc.oauth_providers = try list.toOwnedSlice(a);
    return acc;
}

fn openCodeAccountAlloc(a: Allocator, exe: []const u8, env: *const std.process.Environ.Map, timeout_ms: i64, cancel: command.Cancel) !AccountInfo {
    var res = try runCliAlloc(a, exe, &.{ "auth", "list", "--format", "json", "--standalone" }, timeout_ms, env, homeDirFromEnv(env), cancel);
    defer res.deinit(a);
    if (res.exit_code != 0) return error.OpenCodeAccountProbeFailed;
    return parseOpenCodeAccounts(a, res.stdout);
}

fn openCodeArgs(a: Allocator, provider: []const u8, credential: []const u8, logout: bool, no_browser: bool) ![]const []const u8 {
    for (shared.protocol.opencode_oauth) |spec| {
        if (!std.mem.eql(u8, provider, spec.id)) continue;
        if (logout) {
            if (!std.mem.startsWith(u8, credential, "cred_") or !isValidProviderToken(credential)) return error.InvalidParams;
            return a.dupe([]const u8, &.{ "auth", "logout", spec.id, credential, "--standalone" });
        }
        const method = if (no_browser and std.mem.eql(u8, provider, "openai")) "chatgpt-headless" else spec.method;
        if (spec.answer.len > 0) return a.dupe([]const u8, &.{ "auth", "login", spec.id, "--method", method, "--answer", spec.answer, "--standalone" });
        return a.dupe([]const u8, &.{ "auth", "login", spec.id, "--method", method, "--standalone" });
    }
    return error.InvalidParams;
}

pub fn probeRuntimeStatusAlloc(
    a: Allocator,
    runtime_id: []const u8,
    cli_path: []const u8,
    base_env: *const std.process.Environ.Map,
    settings: ?std.json.Value,
    data_dir: []const u8,
    timeout_ms: i64,
    allow_cli: bool,
    cancel: command.Cancel,
) !StatusProbeResult {
    if (std.mem.eql(u8, runtime_id, "opencode")) {
        if (!allow_cli or cli_path.len == 0) return .{};
        var env = try buildRuntimeEnvAlloc(a, base_env, settings, runtime_id, &.{});
        defer env.deinit();
        _ = try @import("opencode.zig").applyProbeEnv(a, std.Io.Threaded.global_single_threaded.io(), data_dir, &env);
        return .{ .account = try openCodeAccountAlloc(a, cli_path, &env, @max(timeout_ms, 5000), cancel) };
    }
    if (std.mem.eql(u8, runtime_id, "codex")) {
        var env = try buildRuntimeEnvAlloc(a, base_env, settings, "codex", &.{});
        defer env.deinit();
        return probeCodexStatusAlloc(a, cli_path, &env, data_dir, allow_cli, cancel);
    }
    if (std.mem.eql(u8, runtime_id, "claude")) {
        return probeClaudeStatusAlloc(a, cli_path, base_env, settings, allow_cli, cancel);
    }
    if (std.mem.eql(u8, runtime_id, "agy")) {
        return probeAgyStatusAlloc(a, cli_path, base_env, settings, data_dir, timeout_ms, allow_cli, cancel);
    }
    if (std.mem.eql(u8, runtime_id, "pi")) {
        return probePiStatusAlloc(a, base_env, settings);
    }
    if (std.mem.eql(u8, runtime_id, "dim")) {
        return probeDimStatusAlloc(a, cli_path, base_env, settings, data_dir, "");
    }
    return .{};
}

/// Read Codex host account JSON for `settings.get` / `settings.save` (`codex_auth`).
pub fn codexAuthJsonAlloc(a: Allocator, settings_json: []const u8) ![]u8 {
    var base_env = try (std.process.Environ{
        .block = if (is_windows) .global else .{ .slice = std.mem.span(std.c.environ) },
    }).createMap(a);
    defer base_env.deinit();
    var settings = std.json.parseFromSlice(std.json.Value, a, if (settings_json.len > 0) settings_json else "{}", .{}) catch null;
    defer if (settings) |*s| s.deinit();
    var env = try buildRuntimeEnvAlloc(a, &base_env, if (settings) |s| s.value else null, "codex", &.{});
    defer env.deinit();
    var acc = (try readCodexLocalAccountAlloc(a, &env)) orelse AccountInfo{ .logged_in = false };
    defer acc.deinit(a);
    return acc.toJsonAlloc(a);
}

// ── Interactive PTY OAuth Job Manager (`runtime.auth.*`) ─────────────────────

pub const AuthNotifyFn = *const fn (ctx: *anyopaque, runtime_id: []const u8, finished: bool) void;

pub fn isValidProviderToken(raw: []const u8) bool {
    if (raw.len == 0 or raw.len > 64) return false;
    for (raw) |ch| {
        const ok = std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_';
        if (!ok) return false;
    }
    return true;
}

/// Strip ANSI CSI / OSC escape sequences and control bytes (preserving `\n` and printable UTF-8).
pub fn appendStrippedAnsi(a: Allocator, dst: *std.ArrayList(u8), chunk: []const u8, max_bytes: usize) !void {
    var i: usize = 0;
    while (i < chunk.len) {
        const b = chunk[i];
        if (b == 0x1b) {
            i += 1;
            if (i >= chunk.len) break;
            if (chunk[i] == '[') {
                i += 1;
                while (i < chunk.len and (chunk[i] < 0x40 or chunk[i] > 0x7e)) : (i += 1) {}
                if (i < chunk.len) i += 1;
            } else if (chunk[i] == ']') {
                i += 1;
                while (i < chunk.len) : (i += 1) {
                    if (chunk[i] == 0x07) {
                        i += 1;
                        break;
                    }
                    if (chunk[i] == 0x1b and i + 1 < chunk.len and chunk[i + 1] == '\\') {
                        i += 2;
                        break;
                    }
                }
            } else {
                i += 1;
            }
            continue;
        }
        if (b == '\r') {
            i += 1;
            continue;
        }
        if (b < 0x20 and b != '\n' and b != '\t') {
            i += 1;
            continue;
        }
        try dst.append(a, b);
        i += 1;
    }
    if (dst.items.len > max_bytes) {
        const drop = dst.items.len - max_bytes;
        std.mem.copyForwards(u8, dst.items[0..max_bytes], dst.items[drop..]);
        dst.items.len = max_bytes;
    }
}

pub const ParsedAuthHints = struct {
    url: []const u8 = "",
    code: []const u8 = "",
    message: []const u8 = "",
};

/// Parse interactive CLI OAuth output for authorization URL, device code, and latest status line.
pub fn parseAuthOutputHints(text: []const u8) ParsedAuthHints {
    var out: ParsedAuthHints = .{};

    // 1. Prefer an OAuth/login https:// URL (skip non-auth terms URLs when a better URL is present).
    var pos: usize = 0;
    while (pos < text.len) {
        const idx = std.mem.indexOfPos(u8, text, pos, "https://") orelse break;
        var end = idx + 8;
        while (end < text.len) : (end += 1) {
            const ch = text[end];
            if (ch <= 0x20 or ch == '"' or ch == '\'' or ch == '<' or ch == '>' or ch == ')') break;
        }
        const cand = std.mem.trimEnd(u8, text[idx..end], ".,;:]");
        if (cand.len > 12) {
            const is_terms = std.mem.indexOf(u8, cand, "/terms") != null or std.mem.indexOf(u8, cand, "ai.google.dev/gemini-api/terms") != null;
            if (out.url.len == 0 or (!is_terms and (std.mem.indexOf(u8, out.url, "/terms") != null))) {
                out.url = cand;
            }
        }
        pos = end;
    }

    // 2. Scan lines for device code (`enter code: XXXX-XXXX`, `code: ABCD-1234`) & latest readable status line.
    var lit = std.mem.splitScalar(u8, text, '\n');
    while (lit.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        if (out.code.len == 0) {
            const lower_markers = [_][]const u8{ "enter code:", "user code:", "code:" };
            for (lower_markers) |mk| {
                if (std.ascii.findIgnoreCase(line, mk)) |mi| {
                    const tail = std.mem.trimStart(u8, line[mi + mk.len ..], " \t");
                    var cend: usize = 0;
                    while (cend < tail.len) : (cend += 1) {
                        const ch = tail[cend];
                        if (!std.ascii.isAlphanumeric(ch) and ch != '-') break;
                    }
                    const tok = tail[0..cend];
                    if (tok.len >= 4 and tok.len <= 16) {
                        out.code = tok;
                        break;
                    }
                }
            }
        }
        if (!std.mem.startsWith(u8, line, "https://") and !std.mem.startsWith(u8, line, "Error: Failed to load extension") and !std.mem.startsWith(u8, line, "Warning: Extension")) {
            out.message = line;
        }
    }
    return out;
}

pub const RuntimeAuthManager = struct {
    allocator: Allocator,
    data_dir: []const u8 = "",
    mu: std.Io.Mutex = .init,
    shutting_down: std.atomic.Value(bool) = .init(false),
    jobs: std.StringHashMapUnmanaged(*LiveAuthJob) = .empty,
    notify_fn: ?AuthNotifyFn = null,
    notify_ctx: ?*anyopaque = null,

    const LiveAuthJob = struct {
        mgr: *RuntimeAuthManager,
        runtime: []u8,
        provider: []u8 = &.{},
        pi_logout_dir: []u8 = &.{},
        codex_home: []u8 = &.{},
        action: []u8 = &.{},
        state: []u8 = &.{},
        message: []u8 = &.{},
        auth_url: []u8 = &.{},
        user_code: []u8 = &.{},
        output: std.ArrayList(u8) = .empty,
        session: ?*pty_mod.PtySession = null,
        exit_code: ?i32 = null,
        cancelled: bool = false,

        fn deinit(self: *LiveAuthJob, a: Allocator) void {
            if (self.session) |s| {
                s.detachCallbacks();
                s.stop(true);
                s.release();
                self.session = null;
            }
            a.free(self.runtime);
            if (self.provider.len > 0) a.free(self.provider);
            if (self.pi_logout_dir.len > 0) a.free(self.pi_logout_dir);
            if (self.codex_home.len > 0) a.free(self.codex_home);
            if (self.action.len > 0) a.free(self.action);
            if (self.state.len > 0) a.free(self.state);
            if (self.message.len > 0) a.free(self.message);
            if (self.auth_url.len > 0) a.free(self.auth_url);
            if (self.user_code.len > 0) a.free(self.user_code);
            self.output.deinit(a);
            a.destroy(self);
        }
    };

    pub fn setNotify(self: *RuntimeAuthManager, ctx: *anyopaque, cb: AuthNotifyFn) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        self.notify_ctx = ctx;
        self.notify_fn = cb;
    }

    pub fn deinit(self: *RuntimeAuthManager) void {
        self.shutting_down.store(true, .release);
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        var jobs = self.jobs;
        self.jobs = .empty;
        self.mu.unlock(io);

        // A reader may already be waiting for the manager lock. Drain its
        // callbacks outside that lock before destroying any borrowed context.
        var it = jobs.valueIterator();
        while (it.next()) |jp| jp.*.deinit(self.allocator);
        jobs.deinit(self.allocator);
    }

    fn replaceStr(a: Allocator, slot: *[]u8, val: []const u8) void {
        const dup: []u8 = if (val.len > 0) (a.dupe(u8, val) catch return) else &.{};
        if (slot.*.len > 0) a.free(slot.*);
        slot.* = dup;
    }

    fn notify(self: *RuntimeAuthManager, runtime_id: []const u8, finished: bool) void {
        if (self.shutting_down.load(.acquire)) return;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        const cb = self.notify_fn;
        const ctx = self.notify_ctx;
        self.mu.unlock(io);
        if (cb) |f| if (ctx) |c| f(c, runtime_id, finished);
    }

    fn onPtyOutput(ctx: *anyopaque, _: []const u8, chunk: []const u8) void {
        const job: *LiveAuthJob = @ptrCast(@alignCast(ctx));
        const mgr = job.mgr;
        if (mgr.shutting_down.load(.acquire)) return;
        const io = std.Io.Threaded.global_single_threaded.io();
        var should_notify = false;
        var rt_buf: [32]u8 = undefined;
        var rt_len: usize = 0;
        {
            mgr.mu.lockUncancelable(io);
            defer mgr.mu.unlock(io);
            if (mgr.shutting_down.load(.acquire)) return;
            // Verify job is still active for its runtime key
            if (mgr.jobs.get(job.runtime) != job or job.cancelled or !std.mem.eql(u8, job.state, "running")) return;
            appendStrippedAnsi(mgr.allocator, &job.output, chunk, 16 * 1024) catch return;
            const hints = parseAuthOutputHints(job.output.items);
            if (hints.url.len > 0 and !std.mem.eql(u8, job.auth_url, hints.url)) {
                replaceStr(mgr.allocator, &job.auth_url, hints.url);
                should_notify = true;
            }
            if (hints.code.len > 0 and !std.mem.eql(u8, job.user_code, hints.code)) {
                replaceStr(mgr.allocator, &job.user_code, hints.code);
                should_notify = true;
            }
            if (hints.message.len > 0 and !std.mem.eql(u8, job.message, hints.message)) {
                replaceStr(mgr.allocator, &job.message, hints.message);
                should_notify = true;
            }
            rt_len = @min(job.runtime.len, rt_buf.len);
            @memcpy(rt_buf[0..rt_len], job.runtime[0..rt_len]);
        }
        if (should_notify and rt_len > 0) mgr.notify(rt_buf[0..rt_len], false);
    }

    fn syncCodexAuth(self: *RuntimeAuthManager, job: *LiveAuthJob, sess: *pty_mod.PtySession, io: std.Io) !void {
        var env = std.process.Environ.Map.init(self.allocator);
        defer env.deinit();
        const is_logout = blk: {
            self.mu.lockUncancelable(io);
            defer self.mu.unlock(io);
            if (self.shutting_down.load(.acquire) or self.jobs.get("codex") != job or
                job.session != sess or job.cancelled) return;
            // Use the exact directory selected when this CLI was launched.
            // Never fall back to a different host account if allocation fails.
            if (job.codex_home.len == 0) return error.MissingHome;
            try env.put("CODEX_HOME", job.codex_home);
            break :blk std.mem.eql(u8, job.action, "logout");
        };
        try @import("codex_profile.zig").syncAfterHostAuthChange(self.allocator, io, self.data_dir, &env, is_logout);
    }

    fn onPtyExit(ctx: *anyopaque, sess: *pty_mod.PtySession, exit_code: i32) void {
        const job: *LiveAuthJob = @ptrCast(@alignCast(ctx));
        const mgr = job.mgr;
        if (mgr.shutting_down.load(.acquire)) return;
        const io = std.Io.Threaded.global_single_threaded.io();
        var rt_buf: [32]u8 = undefined;
        var rt_len: usize = 0;
        var active = false;
        var auth_changed = false;
        // Do file I/O outside the manager mutex, before publishing success.
        const sync_failed = if (exit_code == 0 and std.mem.eql(u8, job.runtime, "codex")) blk: {
            mgr.syncCodexAuth(job, sess, io) catch break :blk true;
            break :blk false;
        } else false;
        // Pi can exit 0 even when it didn't remove any credential.
        const logout_verified = if (exit_code == 0 and job.pi_logout_dir.len > 0) blk: {
            const remaining = piLogoutKeyAlloc(mgr.allocator, job.pi_logout_dir, job.provider) catch break :blk false;
            if (remaining) |key| mgr.allocator.free(key);
            break :blk remaining == null;
        } else true;
        {
            mgr.mu.lockUncancelable(io);
            defer mgr.mu.unlock(io);
            if (mgr.shutting_down.load(.acquire)) return;
            if (mgr.jobs.get(job.runtime) != job) return;
            if (job.session != sess) return;
            active = true;
            job.exit_code = exit_code;
            // Clear one-time OAuth URL & device code once the interactive process exits.
            replaceStr(mgr.allocator, &job.auth_url, "");
            replaceStr(mgr.allocator, &job.user_code, "");
            if (job.cancelled) {
                replaceStr(mgr.allocator, &job.state, "cancelled");
                replaceStr(mgr.allocator, &job.message, "Authentication cancelled.");
                job.output.clearRetainingCapacity();
            } else if (sync_failed) {
                auth_changed = true;
                replaceStr(mgr.allocator, &job.state, "failed");
                replaceStr(mgr.allocator, &job.message, "Could not sync the Codex login. Check file permissions and retry.");
                job.output.clearRetainingCapacity();
            } else if (!logout_verified) {
                job.output.clearRetainingCapacity();
                replaceStr(mgr.allocator, &job.state, "failed");
                replaceStr(mgr.allocator, &job.message, "Could not verify Pi sign-out. Check the selected provider's credentials.");
            } else if (exit_code == 0) {
                auth_changed = true;
                const is_logout = std.mem.eql(u8, job.action, "logout");
                if (std.mem.eql(u8, job.runtime, "agy")) {
                    const observed_email = if (!is_logout) parseAgyLoginStatusEmail(job.output.items) else "";
                    clearAgyAuthCaches(mgr.allocator, mgr.data_dir, is_logout);
                    if (observed_email.len > 0) saveAgyDisplayEmail(mgr.allocator, mgr.data_dir, observed_email);
                }
                replaceStr(mgr.allocator, &job.state, "succeeded");
                replaceStr(mgr.allocator, &job.message, if (is_logout) "Signed out." else "Authentication completed.");
                job.output.clearRetainingCapacity();
            } else {
                replaceStr(mgr.allocator, &job.state, "failed");
                // The last PTY line may still be a prompt, callback URL or echoed
                // one-time code. Publish a diagnosis rather than replaying it.
                replaceStr(mgr.allocator, &job.message, failureReason(job.output.items));
                job.output.clearRetainingCapacity();
            }
            rt_len = @min(job.runtime.len, rt_buf.len);
            @memcpy(rt_buf[0..rt_len], job.runtime[0..rt_len]);
        }
        if (auth_changed) _ = @import("warm_pool.zig").evictRuntime(rt_buf[0..rt_len]);
        if (active and rt_len > 0) mgr.notify(rt_buf[0..rt_len], true);
    }

    fn failureReason(output: []const u8) []const u8 {
        for ([_]struct { []const u8, []const u8 }{
            .{ "access_denied", "AuthDenied" },            .{ "authorization denied", "AuthDenied" },
            .{ "expired", "AuthExpired" },                 .{ "invalid_grant", "AuthExpired" },
            .{ "timed out", "Timeout" },                   .{ "timeout", "Timeout" },
            .{ "permission denied", "AccessDenied" },      .{ "EACCES", "AccessDenied" },
            .{ "network", "AuthNetworkError" },            .{ "ECONN", "AuthNetworkError" },
            .{ "address already in use", "AddressInUse" },
        }) |pair| if (std.ascii.findIgnoreCase(output, pair[0]) != null) return pair[1];
        return "Authentication failed.";
    }

    pub fn startAction(
        self: *RuntimeAuthManager,
        runtime_id: []const u8,
        provider_in: []const u8,
        credential: []const u8,
        cli_exe: []const u8,
        is_logout: bool,
        no_browser: bool,
        settings_json: []const u8,
    ) !void {
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        if (cli_exe.len == 0) return error.RuntimeNotFound;

        const is_pi = std.mem.eql(u8, runtime_id, "pi");
        const trimmed = std.mem.trim(u8, provider_in, " \t\r\n");
        const provider = if (is_pi and trimmed.len == 0) "openai-codex" else trimmed;
        if (is_pi and (!isValidProviderToken(provider) or provider[0] == '-')) return error.InvalidParams;

        // Build CLI argument string safely (validated tokens only).
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const temp = scratch.allocator();
        var exe = cli_exe;
        var args: []const []const u8 = &.{};
        var overrides: std.ArrayList(pty_mod.SpawnOptions.EnvOverride) = .empty;
        var pi_logout_dir: []const u8 = "";
        var already_signed_out = false;
        var codex_home: []const u8 = "";
        const custom_args: []const u8 = if (std.mem.eql(u8, runtime_id, "opencode")) blk: {
            const auth_args = try openCodeArgs(temp, provider, credential, is_logout, no_browser);
            var env = try (std.process.Environ{
                .block = if (is_windows) .global else .{ .slice = std.mem.span(std.c.environ) },
            }).createMap(temp);
            try @import("opencode.zig").applyProfileEnv(temp, io, self.data_dir, &env);
            try @import("discover.zig").requireOpenCode2(temp, cli_exe, &env);
            if (is_logout) {
                const acc = try openCodeAccountAlloc(temp, cli_exe, &env, 5000, null);
                // Never remove an API key from the OAuth account card; allow signing out expired OAuth creds too.
                for (acc.oauth_providers) |op| {
                    if ((op.connected or op.needs_relogin) and std.mem.eql(u8, op.id, provider) and std.mem.eql(u8, op.credential_id, credential)) break;
                } else return error.NotFound;
            }
            const argv = try @import("discover.zig").fixedCliArgv(temp, cli_exe, auth_args, &env);
            exe = argv[0];
            args = argv[1..];
            for ([_][:0]const u8{ "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME", "XDG_STATE_HOME", "KEPHAL_PROBE_CLI" }) |key| {
                if (env.get(key)) |value| try overrides.append(temp, .{ .key = key, .value = try temp.dupeSentinel(u8, value, 0) });
            }
            break :blk "";
        } else if (is_pi) blk: {
            const settings = try std.json.parseFromSliceLeaky(std.json.Value, temp, settings_json, .{});
            const base = try @import("discover.zig").Env.initProcess(temp);
            var env = try buildRuntimeEnvAlloc(temp, &base.map, settings, "pi", &.{});
            const dir = try piAgentDirAlloc(temp, &env) orelse return error.MissingHome;
            try env.put("PI_CODING_AGENT_DIR", dir);
            const target = if (is_logout) key: {
                pi_logout_dir = dir;
                break :key try piLogoutKeyAlloc(temp, dir, provider) orelse {
                    // Publish a new outcome, even when the account disappeared
                    // before the user clicked. Never replay an older login job.
                    already_signed_out = true;
                    break :blk "";
                };
            } else provider;
            const auth_args: []const []const u8 = if (is_logout)
                &.{ "auth", "logout", target }
            else if (no_browser)
                &.{ "auth", "login", target, "--no-browser" }
            else
                &.{ "auth", "login", target };
            const argv = try @import("discover.zig").fixedCliArgv(temp, cli_exe, auth_args, &env);
            exe = argv[0];
            args = argv[1..];
            for ([_][:0]const u8{ "PI_CODING_AGENT_DIR", "KEPHAL_PROBE_CLI" }) |key| {
                if (env.get(key)) |value| try overrides.append(temp, .{ .key = key, .value = try temp.dupeSentinel(u8, value, 0) });
            }
            break :blk "";
        } else if (std.mem.eql(u8, runtime_id, "codex")) blk: {
            if (!is_logout) detachLegacyCodexAuthHardlinks(a, self.data_dir);
            const settings = try std.json.parseFromSliceLeaky(std.json.Value, temp, if (settings_json.len > 0) settings_json else "{}", .{});
            const empty = std.process.Environ.Map.init(temp);
            const configured = try buildRuntimeEnvAlloc(temp, &empty, settings, "codex", &.{});
            var base = try @import("discover.zig").Env.initProcess(temp);
            var entries = configured.iterator();
            while (entries.next()) |entry| {
                const key = entry.key_ptr.*;
                const value = entry.value_ptr.*;
                try base.map.put(key, value);
                try overrides.append(temp, .{
                    .key = try temp.dupeSentinel(u8, key, 0),
                    .value = try temp.dupeSentinel(u8, value, 0),
                });
            }
            if (try codexAuthPathAlloc(temp, &base.map)) |path| codex_home = std.fs.path.dirname(path) orelse "";
            break :blk if (is_logout) "logout" else if (no_browser) "login --device-auth" else "login";
        } else if (std.mem.eql(u8, runtime_id, "claude")) blk: {
            var profile = std.process.Environ.Map.init(temp);
            try applyProfileSetting(temp, &profile, settings_json, runtime_id, "CLAUDE_CONFIG_DIR");
            if (profile.get("CLAUDE_CONFIG_DIR")) |dir| {
                try overrides.append(temp, .{ .key = "CLAUDE_CONFIG_DIR", .value = try temp.dupeSentinel(u8, dir, 0) });
            }
            break :blk if (is_logout) "auth logout" else "auth login";
        } else if (std.mem.eql(u8, runtime_id, "agy")) blk: {
            break :blk if (is_logout) "logout" else "login";
        } else if (std.mem.eql(u8, runtime_id, "dim")) blk: {
            const base = try @import("discover.zig").Env.initProcess(temp);
            const settings = try std.json.parseFromSliceLeaky(std.json.Value, temp, if (settings_json.len > 0) settings_json else "{}", .{});
            const env = try buildRuntimeEnvAlloc(temp, &base.map, settings, "dim", &.{});
            if (try dimAccountHomeAlloc(temp, &env, self.data_dir, null)) |dir| {
                try overrides.append(temp, .{ .key = "DIMCODE_HOME", .value = try temp.dupeSentinel(u8, dir, 0) });
            }
            break :blk if (is_logout) "logout" else "login";
        } else return error.InvalidParams;

        const job = try a.create(LiveAuthJob);
        job.* = .{ .mgr = self, .runtime = &.{} };
        errdefer job.deinit(a);
        job.runtime = try a.dupe(u8, runtime_id);
        job.provider = try a.dupe(u8, provider);
        job.pi_logout_dir = try a.dupe(u8, pi_logout_dir);
        job.codex_home = try a.dupe(u8, codex_home);
        job.action = try a.dupe(u8, if (is_logout) "logout" else "login");
        job.state = try a.dupe(u8, if (already_signed_out) "succeeded" else "running");
        job.message = try a.dupe(u8, if (already_signed_out) "Signed out." else if (is_logout) "Signing out…" else "Starting sign-in…");

        // Spawn PTY while holding `self.mu` and only insert into `self.jobs` once spawned,
        // so callbacks observe the registered job and spawn errors never leave dangling entries.
        var old_job: ?*LiveAuthJob = null;
        {
            self.mu.lockUncancelable(io);
            defer self.mu.unlock(io);
            if (self.shutting_down.load(.acquire)) return error.DaemonStopping;
            if (self.jobs.get(runtime_id)) |active_job| {
                if (std.mem.eql(u8, active_job.state, "running")) return error.AuthAlreadyRunning;
            }
            try self.jobs.ensureUnusedCapacity(a, 1);
            if (!already_signed_out) job.session = try pty_mod.PtySession.spawnEx(a, job.runtime, .{
                .shell_path = exe,
                .args = args,
                .env_overrides = overrides.items,
                .cwd = "",
                .agent_kind = "shell",
                .custom_args = custom_args,
                .title = job.runtime,
                .cols = 120,
                .rows = 30,
                .login_shell = false,
                .on_output = onPtyOutput,
                .on_output_ctx = job,
                .on_exit = onPtyExit,
                .on_exit_ctx = job,
            });
            if (self.jobs.fetchRemove(runtime_id)) |kv| {
                old_job = kv.value;
            }
            self.jobs.putAssumeCapacity(job.runtime, job);
        }
        if (old_job) |oj| oj.deinit(a);
        if (already_signed_out) _ = @import("warm_pool.zig").evictRuntime(runtime_id);
        self.notify(runtime_id, already_signed_out);
    }

    pub fn sendInput(self: *RuntimeAuthManager, runtime_id: []const u8, text: []const u8) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        const sess: ?*pty_mod.PtySession = blk: {
            self.mu.lockUncancelable(io);
            defer self.mu.unlock(io);
            const job = self.jobs.get(runtime_id) orelse return error.NotFound;
            if (!std.mem.eql(u8, job.state, "running") or !std.mem.eql(u8, job.action, "login")) return error.NotFound;
            const s = job.session orelse return error.NotFound;
            s.retain();
            break :blk s;
        };
        if (sess) |s| {
            defer s.release();
            try s.write(text);
            try s.write("\r");
        }
    }

    pub fn cancel(self: *RuntimeAuthManager, runtime_id: []const u8) bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        var sess_to_stop: ?*pty_mod.PtySession = null;
        {
            self.mu.lockUncancelable(io);
            defer self.mu.unlock(io);
            const job = self.jobs.get(runtime_id) orelse return false;
            if (!std.mem.eql(u8, job.state, "running") and !std.mem.eql(u8, job.state, "failed")) return false;
            job.cancelled = true;
            replaceStr(self.allocator, &job.state, "cancelled");
            replaceStr(self.allocator, &job.message, "Authentication cancelled.");
            replaceStr(self.allocator, &job.auth_url, "");
            replaceStr(self.allocator, &job.user_code, "");
            job.output.clearRetainingCapacity();
            if (job.session) |s| {
                s.retain();
                sess_to_stop = s;
            }
        }
        if (sess_to_stop) |s| {
            defer s.release();
            s.stop(false);
        }
        self.notify(runtime_id, true);
        return true;
    }

    /// Login and logout jobs still in progress. A restart must wait for them.
    pub fn runningJobCount(self: *RuntimeAuthManager) usize {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        var n: usize = 0;
        var it = self.jobs.valueIterator();
        while (it.next()) |job| {
            if (std.mem.eql(u8, job.*.state, "running")) n += 1;
        }
        return n;
    }

    pub fn statusJsonAlloc(self: *RuntimeAuthManager, a: Allocator) ![]u8 {
        return self.statusForClient(a, false);
    }

    pub fn statusForClient(self: *RuntimeAuthManager, a: Allocator, include_finished: bool) ![]u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);

        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(a);
        var rf = true;
        try rb.beginObject(a);
        try rb.fieldKey(a, &rf, "jobs");
        try rb.beginObject(a);
        var jf = true;
        var it = self.jobs.iterator();
        while (it.next()) |kv| {
            const job = kv.value_ptr.*;
            const is_running = std.mem.eql(u8, job.state, "running");
            const is_failed = std.mem.eql(u8, job.state, "failed");
            if (!include_finished and !is_running and !is_failed) continue;
            try rb.fieldKey(a, &jf, job.runtime);
            var f = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &f, "runtime", job.runtime);
            if (job.provider.len > 0) try rb.fieldString(a, &f, "provider", job.provider);
            try rb.fieldString(a, &f, "action", job.action);
            try rb.fieldString(a, &f, "state", job.state);
            if (job.message.len > 0 and !(include_finished and is_running)) try rb.fieldString(a, &f, "message", job.message);
            if (is_failed) if (job.exit_code) |code| try rb.fieldInt(a, &f, "exit_code", code);
            if (!include_finished and is_running and job.output.items.len > 0) try rb.fieldString(a, &f, "output", job.output.items);
            if (is_running and job.auth_url.len > 0) try rb.fieldString(a, &f, "auth_url", job.auth_url);
            if (is_running and job.user_code.len > 0) try rb.fieldString(a, &f, "user_code", job.user_code);
            try rb.endObject(a);
        }
        try rb.endObject(a);
        try rb.endObject(a);
        return rb.buf.toOwnedSlice(a);
    }
};

const WinCodexLink = if (is_windows) struct {
    const HANDLE = std.os.windows.HANDLE;
    const DWORD = std.os.windows.DWORD;
    const FILETIME = extern struct { dwLowDateTime: DWORD, dwHighDateTime: DWORD };
    const BY_HANDLE_FILE_INFORMATION = extern struct {
        dwFileAttributes: DWORD,
        ftCreationTime: FILETIME,
        ftLastAccessTime: FILETIME,
        ftLastWriteTime: FILETIME,
        dwVolumeSerialNumber: DWORD,
        nFileSizeHigh: DWORD,
        nFileSizeLow: DWORD,
        nNumberOfLinks: DWORD,
        nFileIndexHigh: DWORD,
        nFileIndexLow: DWORD,
    };
    const INVALID_HANDLE_VALUE: HANDLE = @ptrFromInt(std.math.maxInt(usize));
    extern "kernel32" fn CreateFileW(
        lpFileName: [*:0]const u16,
        dwDesiredAccess: DWORD,
        dwShareMode: DWORD,
        lpSecurityAttributes: ?*anyopaque,
        dwCreationDisposition: DWORD,
        dwFlagsAndAttributes: DWORD,
        hTemplateFile: ?HANDLE,
    ) callconv(.winapi) HANDLE;
    extern "kernel32" fn GetFileInformationByHandle(hFile: HANDLE, lpFileInformation: *BY_HANDLE_FILE_INFORMATION) callconv(.winapi) i32;
    extern "kernel32" fn CloseHandle(hObject: HANDLE) callconv(.winapi) i32;

    const FileId = struct {
        vol: DWORD,
        hi: DWORD,
        lo: DWORD,
        links: DWORD,
        fn same(x: FileId, y: FileId) bool {
            return x.vol == y.vol and x.hi == y.hi and x.lo == y.lo;
        }
    };

    fn queryFileId(a: Allocator, path: []const u8) ?FileId {
        const wpath = std.unicode.utf8ToUtf16LeAllocZ(a, path) catch return null;
        defer a.free(wpath);
        // dwDesiredAccess=0 queries metadata only, never opens the file for write.
        const h = CreateFileW(wpath.ptr, 0, 0x00000007, null, 3, 0x00000080, null);
        if (h == INVALID_HANDLE_VALUE) return null;
        defer _ = CloseHandle(h);
        var info: BY_HANDLE_FILE_INFORMATION = undefined;
        if (GetFileInformationByHandle(h, &info) == 0) return null;
        return .{
            .vol = info.dwVolumeSerialNumber,
            .hi = info.nFileIndexHigh,
            .lo = info.nFileIndexLow,
            .links = info.nNumberOfLinks,
        };
    }
} else void;

/// Legacy Go Kephal / Vortex created NTFS hardlinks from `~/.codex/auth.json` into
/// `runtime-profiles/codex/*/auth.json` when unprivileged Windows symlinks failed.
/// Codex CLI >= 0.177 refuses atomic replacement on files with `nNumberOfLinks > 1`
/// (`atomic credential replacement does not support hard-linked files`).
/// Pure-Zig Kephal is strictly 0-invasive (never touches `~/.codex`), so we only
/// detach stale hardlink entries inside `runtime-profiles/codex/` whose NTFS file
/// identity matches the host `auth.json` — leaving `~/.codex/auth.json` untouched.
pub fn detachLegacyCodexAuthHardlinks(a: Allocator, data_dir: []const u8) void {
    if (!is_windows) return;
    if (data_dir.len == 0 or std.mem.eql(u8, data_dir, ":memory:")) return;
    const host_auth = blk: {
        if (std.c.getenv("CODEX_HOME")) |v| {
            const trimmed = std.mem.trim(u8, std.mem.span(v), " \t\r\n");
            if (trimmed.len > 0) break :blk std.fs.path.join(a, &.{ trimmed, "auth.json" }) catch return;
        }
        const home = if (std.c.getenv("USERPROFILE")) |p| std.mem.span(p) else return;
        if (home.len == 0) return;
        break :blk std.fs.path.join(a, &.{ home, ".codex", "auth.json" }) catch return;
    };
    defer a.free(host_auth);
    detachLegacyCodexAuthHardlinksIn(a, data_dir, host_auth);
}

fn detachLegacyCodexAuthHardlinksIn(a: Allocator, data_dir: []const u8, host_auth: []const u8) void {
    if (!is_windows) return;
    const host_id = WinCodexLink.queryFileId(a, host_auth) orelse return;
    if (host_id.links <= 1) return;

    const io = std.Io.Threaded.global_single_threaded.io();
    const current_root = std.fs.path.join(a, &.{ data_dir, "runtime-profiles", "codex" }) catch return;
    defer a.free(current_root);
    const legacy_root: ?[]u8 = if (std.ascii.eqlIgnoreCase(std.fs.path.basename(data_dir), ".kephal"))
        std.fs.path.join(a, &.{ std.fs.path.dirname(data_dir) orelse ".", ".vortex", "runtime-profiles", "codex" }) catch null
    else
        null;
    defer if (legacy_root) |p| a.free(p);

    for ([_]?[]const u8{ current_root, legacy_root }) |maybe_root| {
        const root = maybe_root orelse continue;
        var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind != .directory) continue;
            const cand = std.fs.path.join(a, &.{ root, entry.name, "auth.json" }) catch continue;
            defer a.free(cand);
            if (std.ascii.eqlIgnoreCase(cand, host_auth)) continue;
            const cid = WinCodexLink.queryFileId(a, cand) orelse continue;
            if (cid.links > 1 and WinCodexLink.FileId.same(cid, host_id)) {
                std.Io.Dir.cwd().deleteFile(io, cand) catch {};
            }
        }
    }
}

// ── Tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "parseCodexAuthJson decodes ChatGPT JWT email, plan, and default workspace" {
    const a = testing.allocator;
    const payload_json =
        \\{"email":"dev@example.com","https://api.openai.com/auth":{"chatgpt_plan_type":"pro","organizations":[{"title":"Personal","is_default":false},{"title":"Acme Corp","is_default":true}]}}
    ;
    const b64_len = std.base64.url_safe_no_pad.Encoder.calcSize(payload_json.len);
    const b64 = try a.alloc(u8, b64_len);
    defer a.free(b64);
    _ = std.base64.url_safe_no_pad.Encoder.encode(b64, payload_json);
    const auth_json = try std.fmt.allocPrint(a, "{{\"auth_mode\":\"chatgpt\",\"OPENAI_API_KEY\":null,\"tokens\":{{\"id_token\":\"hdr.{s}.sig\",\"access_token\":\"tok\"}}}}", .{b64});
    defer a.free(auth_json);

    var acc = (try parseCodexAuthJsonAlloc(a, auth_json)).?;
    defer acc.deinit(a);
    try testing.expect(acc.logged_in);
    try testing.expectEqualStrings("chatgpt", acc.auth_method);
    try testing.expectEqualStrings("dev@example.com", acc.email);
    try testing.expectEqualStrings("Pro", acc.plan);
    try testing.expectEqualStrings("Acme Corp", acc.workspace);
}

test "Claude auth JSON and text merge cleanly including custom auth token and base URL" {
    const a = testing.allocator;
    var acc = (try parseClaudeAuthJsonAlloc(a, "{\"loggedIn\":true,\"authMethod\":\"oauth_token\",\"apiProvider\":\"firstParty\"}")).?;
    defer acc.deinit(a);
    try mergeClaudeAuthText(a, &acc, "Auth token: ANTHROPIC_AUTH_TOKEN\nAnthropic base URL: http://127.0.0.1:3425\n");
    try testing.expect(acc.logged_in);
    try testing.expectEqualStrings("auth_token", acc.auth_method);
    try testing.expectEqualStrings("http://127.0.0.1:3425", acc.endpoint);
}

test "AGY probe follows unified and legacy tokens through migration, fallback and logout" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const host = ".gemini/antigravity-cli/";
    const probe = "data/runtime-profiles/agy/probe-home/.gemini/antigravity-cli/";
    const unified = "antigravity-oauth-token-unified";
    const legacy = "antigravity-oauth-token";
    try tmp.dir.createDirPath(io, host);
    try tmp.dir.writeFile(io, .{ .sub_path = host ++ "installation_id", .data = "instance" });
    try tmp.dir.writeFile(io, .{ .sub_path = host ++ unified, .data = "u1" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const data = try std.fs.path.join(a, &.{ root, "data" });
    defer a.free(data);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put(if (is_windows) "USERPROFILE" else "HOME", root);
    var res = try probeAgyStatusAlloc(a, "", &env, null, data, 0, false, null);
    defer res.deinit(a);
    try testing.expect(res.account.?.isUsable());

    const Check = struct {
        fn prepare(alloc: Allocator, dir: []const u8, home: []const u8) !void {
            const profile = (try prepareAgyProbeHomeAlloc(alloc, dir, home)).?;
            defer alloc.free(profile.dir);
            try testing.expect(!profile.is_temp);
        }
        fn contents(dir: std.Io.Dir, path: []const u8, want: []const u8) !void {
            const actual = try dir.readFileAlloc(testing.io, path, testing.allocator, .limited(100));
            defer testing.allocator.free(actual);
            try testing.expectEqualStrings(want, actual);
        }
    };
    try Check.prepare(a, data, root);
    try Check.contents(tmp.dir, probe ++ unified, "u1");
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, probe ++ legacy, .{}));
    try tmp.dir.writeFile(io, .{ .sub_path = host ++ legacy, .data = "old" });
    try tmp.dir.writeFile(io, .{ .sub_path = host ++ unified, .data = "u2" });
    try Check.prepare(a, data, root);
    try Check.contents(tmp.dir, probe ++ unified, "u2");
    try Check.contents(tmp.dir, probe ++ legacy, "old");
    try tmp.dir.deleteFile(io, host ++ unified);
    try Check.prepare(a, data, root);
    try testing.expect(hasAgyLocalToken(a, root));
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, probe ++ unified, .{}));
    try Check.contents(tmp.dir, probe ++ legacy, "old");
    try tmp.dir.deleteFile(io, host ++ legacy);
    try Check.prepare(a, data, root);
    try testing.expect(!hasAgyLocalToken(a, root));
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, probe ++ legacy, .{}));

    try tmp.dir.writeFile(io, .{ .sub_path = host ++ unified, .data = "new" });
    try tmp.dir.writeFile(io, .{ .sub_path = host ++ legacy, .data = "old" });
    try Check.prepare(a, data, root);
    clearAgyAuthCaches(a, data, true);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, probe ++ legacy, .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, probe ++ unified, .{}));
    try Check.contents(tmp.dir, probe ++ "installation_id", "instance");
    try Check.contents(tmp.dir, host ++ unified, "new");
    try Check.contents(tmp.dir, host ++ legacy, "old");
}

test "parseAgyUsageJson parses groups, buckets, used_percent, and RFC3339 resets_at" {
    const a = testing.allocator;
    const sample =
        \\I1210 22:20:00.123456 1234 main.go:10] some glog line
        \\{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.57,"reset_time":"2026-12-16T05:33:34Z"},{"id":"gemini-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":0.99,"reset_time":"2026-12-10T19:21:55Z"}]}]}}}
    ;
    var res = try parseAgyUsageJsonAlloc(a, sample);
    defer res.deinit(a);
    try testing.expect(res.account != null);
    try testing.expect(res.account.?.logged_in);
    try testing.expectEqualStrings("google", res.account.?.auth_method);
    try testing.expect(res.quota != null);
    try testing.expectEqual(@as(usize, 2), res.quota.?.buckets.len);
    // 5h sorted before weekly
    try testing.expectEqualStrings("5h", res.quota.?.buckets[0].label);
    try testing.expectEqual(@as(i64, 300), res.quota.?.buckets[0].window_minutes);
    try testing.expectApproxEqAbs(@as(f64, 1.0), res.quota.?.buckets[0].used_percent, 0.01);
    try testing.expectEqualStrings("7d", res.quota.?.buckets[1].label);
    try testing.expectEqual(@as(i64, 10080), res.quota.?.buckets[1].window_minutes);
    try testing.expectApproxEqAbs(@as(f64, 43.0), res.quota.?.buckets[1].used_percent, 0.01);
    try testing.expect(res.quota.?.buckets[1].resets_at > 1_790_000_000);
}

test "parseRfc3339Unix handles UTC and timezone offsets" {
    try testing.expectEqual(@as(i64, 0), parseRfc3339Unix("1970-01-01T00:00:00Z"));
    try testing.expectEqual(@as(i64, 1700000000), parseRfc3339Unix("2023-11-14T22:13:20Z"));
    try testing.expectEqual(@as(i64, 1700000000), parseRfc3339Unix("2023-11-15T06:13:20+08:00"));
}

test "OpenCode projects human identities per credential and excludes secrets" {
    const a = testing.allocator;
    var acc = try parseOpenCodeAccounts(a,
        \\[{"id":"openai","connections":[
        \\ {"type":"credential","method":"oauth","id":"cred_a","label":"OAuth","metadata":{"user":{"email":" dev@example.test "}}},
        \\ {"type":"credential","method":"oauth","id":"cred_b","account":{"username":"dev-two"},"status":"expired"},
        \\ {"type":"credential","method":"oauth","id":"cred_c","label":"Work"},
        \\ {"type":"credential","method":"oauth","id":"cred_d","label":"sk-private","accountId":"tenant-8842"},
        \\ {"type":"credential","method":"oauth","id":"cred_e","label":"cred_hidden","access":"not-for-display","refresh":"secret"},
        \\ {"type":"credential","method":"oauth","id":"cred_f","profile":{"name":"小明"}},
        \\ {"type":"credential","method":"key","id":"cred_key","email":"api@example.test"}]}]
    );
    defer acc.deinit(a);
    const expected = [_][]const u8{ "dev@example.test", "dev-two", "Work", "…8842", "", "小明" };
    var i: usize = 0;
    for (acc.oauth_providers) |op| {
        if (op.credential_id.len == 0) continue;
        try testing.expect(i < expected.len);
        try testing.expectEqualStrings(expected[i], op.email);
        try testing.expectEqual(i == 1, op.isExpired());
        i += 1;
    }
    try testing.expectEqual(expected.len, i);
    const json = try acc.toJsonAlloc(a);
    defer a.free(json);
    for ([_][]const u8{ "sk-private", "tenant-", "cred_hidden", "not-for-display", "secret", "api@example.test" }) |private| {
        try testing.expect(std.mem.indexOf(u8, json, private) == null);
    }
}

test "Pi uses only the selected profile's OAuth identities and clears them on logout" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    defer a.free(home);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("PI_CODING_AGENT_DIR", home);
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "auth.json",
        .data =
        \\{
        \\ "openai-codex":{"type":"oauth","access":"h.eyJodHRwczovL2FwaS5vcGVuYWkuY29tL3Byb2ZpbGUiOnsiZW1haWwiOiJvbmVAZXhhbXBsZS50ZXN0In19.s","accountId":"acct-9823"},
        \\ "google-ai-ultra":{"type":"oauth","access":"opaque","idToken":"h.eyJlbWFpbCI6InR3b0BleGFtcGxlLnRlc3QifQ.s"},
        \\ "xai-auth":{"type":"oauth","access":"opaque","profile":{"email":"x@example.test"},"id_token":"h.eyJlbWFpbCI6InR3b0BleGFtcGxlLnRlc3QifQ.s"},
        \\ "github-copilot":{"type":"oauth","refresh":"secret","user":{"login":"dev-octocat"}},
        \\ "extra":{"type":"oauth","access":"h.invalid.s","accountId":"acct-123456"},
        \\ "unknown":{"type":"oauth","access":"opaque","refresh":"h.eyJlbWFpbCI6InR3b0BleGFtcGxlLnRlc3QifQ.s"},
        \\ "other":{"type":"api_key","key":"private","email":"api@example.test"}
        \\}
        ,
    });
    var res = try probePiStatusAlloc(a, &env, null);
    defer res.deinit(a);
    const acc = res.account.?;
    try testing.expect(acc.isUsable());
    try testing.expectEqualStrings("", acc.email);
    var found: usize = 0;
    for (acc.oauth_providers) |op| {
        if (!op.isUsable()) continue;
        const expected: []const u8 = if (std.mem.eql(u8, op.id, "openai-codex")) "one@example.test" else if (std.mem.eql(u8, op.id, "google-ai-ultra")) "two@example.test" else if (std.mem.eql(u8, op.id, "xai")) "x@example.test" else if (std.mem.eql(u8, op.id, "github-copilot")) "dev-octocat" else if (std.mem.eql(u8, op.id, "extra")) "…3456" else "";
        try testing.expectEqualStrings(expected, op.email);
        found += 1;
    }
    try testing.expectEqual(@as(usize, 6), found);
    const json = try acc.toJsonAlloc(a);
    defer a.free(json);
    for ([_][]const u8{ "opaque", "secret", "acct-", "private", "api@example.test", "h." }) |private| {
        try testing.expect(std.mem.indexOf(u8, json, private) == null);
    }
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "auth.json", .data = "{}" });
    var signed_out = try probePiStatusAlloc(a, &env, null);
    defer signed_out.deinit(a);
    try testing.expect(!signed_out.account.?.isUsable());
    for (signed_out.account.?.oauth_providers) |op| try testing.expectEqualStrings("", op.email);
}

test "OpenCode 2 lists only OAuth credentials, targets the chosen account and uses method IDs" {
    const a = testing.allocator;
    var acc = try parseOpenCodeAccounts(a,
        \\[{"id":"openai","connections":[{"type":"credential","id":"cred_a","label":"First","method":"oauth"},{"type":"credential","id":"cred_b","label":"Second","method":"oauth"},{"type":"credential","method":"key","id":"cred_secret"}]},{"id":"xai","connections":[{"type":"env","name":"XAI_API_KEY"},{"type":"credential","id":"cred_stale","method":"oauth","status":{"status":"needs_auth"}}]}]
    );
    defer acc.deinit(a);
    try testing.expect(acc.logged_in);
    try testing.expectEqual(shared.protocol.opencode_oauth.len + 1, acc.oauth_providers.len);
    const json = try acc.toJsonAlloc(a);
    defer a.free(json);
    try testing.expect(std.mem.indexOf(u8, json, "needs_auth") != null);
    try testing.expect(std.mem.indexOf(u8, json, "cred_secret") == null);
    try testing.expect(std.mem.indexOf(u8, json, "cred_b") != null);
    try testing.expectError(error.InvalidParams, openCodeArgs(a, "openai --help", "", false, false));
    try testing.expectError(error.InvalidParams, openCodeArgs(a, "openai", "", true, false));
    const logout = try openCodeArgs(a, "openai", "cred_b", true, false);
    defer a.free(logout);
    try testing.expectEqualStrings("cred_b", logout[3]);
    const login = try openCodeArgs(a, "github-copilot", "", false, false);
    defer a.free(login);
    try testing.expectEqualStrings("github-copilot", login[2]);
    try testing.expectEqualStrings("device", login[4]);
    try testing.expectEqualStrings("deploymentType=github.com", login[6]);
}

test "OpenCode 2 OAuth PTY preserves method ID and targets the same XDG profile" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    defer a.free(root);
    const dir = "runtime-profiles/opencode/data";
    try tmp.dir.createDirPath(testing.io, dir ++ "/opencode");
    const name = if (is_windows) "mock-opencode.cmd" else "mock-opencode";
    const script = if (is_windows)
        "@echo off\r\nif \"%~1\"==\"--version\" (echo opencode v2.5.1 & exit /b 0)\r\nif not \"%~3\"==\"openai\" exit /b 1\r\nif not \"%~5\"==\"chatgpt-token-sharing\" exit /b 2\r\necho ok>\"%XDG_DATA_HOME%\\called\"\r\n"
    else
        "#!/bin/sh\nif [ \"$1\" = --version ]; then echo 'opencode v2.5.1'; exit; fi\n[ \"$3\" = openai ] && [ \"$5\" = chatgpt-token-sharing ] && echo ok > \"$XDG_DATA_HOME/called\"\n";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = script, .flags = .{ .permissions = .executable_file } });
    const exe = try std.fs.path.join(a, &.{ root, name });
    defer a.free(exe);
    var mgr = RuntimeAuthManager{ .allocator = a, .data_dir = root };
    defer mgr.deinit();
    try mgr.startAction("opencode", "openai", "", exe, false, false, "{}");
    for (0..500) |_| {
        if (mgr.runningJobCount() == 0) break;
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    _ = try tmp.dir.statFile(testing.io, dir ++ "/called", .{});
}

test "Pi multi-OAuth reads google-ai-ultra, openai-codex, and xai-auth independently without bridging Codex" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".codex");
    try tmp.dir.createDirPath(io, ".pi/agent");
    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(home);

    // Put a Codex ChatGPT Pro login in ~/.codex/auth.json — Pi MUST NOT bridge or inherit it!
    const payload_json = "{\"email\":\"bridge@example.com\",\"https://api.openai.com/auth\":{\"chatgpt_plan_type\":\"pro\"}}";
    const b64_len = std.base64.url_safe_no_pad.Encoder.calcSize(payload_json.len);
    const b64 = try a.alloc(u8, b64_len);
    defer a.free(b64);
    _ = std.base64.url_safe_no_pad.Encoder.encode(b64, payload_json);
    const auth_json = try std.fmt.allocPrint(a, "{{\"auth_mode\":\"chatgpt\",\"tokens\":{{\"id_token\":\"h.{s}.s\",\"access_token\":\"t\"}}}}", .{b64});
    defer a.free(auth_json);
    try tmp.dir.writeFile(io, .{ .sub_path = ".codex/auth.json", .data = auth_json });

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put(if (is_windows) "USERPROFILE" else "HOME", home);

    // 1. Empty Pi auth.json -> NOT logged in even though ~/.codex/auth.json exists!
    {
        var res0 = try probePiStatusAlloc(a, &env, null);
        defer res0.deinit(a);
        try testing.expect(res0.account != null);
        try testing.expect(!res0.account.?.logged_in);
        try testing.expectEqualStrings("", res0.account.?.email);
        try testing.expectEqualStrings("", res0.account.?.plan);
        try testing.expect(res0.account.?.oauth_providers.len >= 8);
        try testing.expectEqualStrings("google-ai-ultra", res0.account.?.oauth_providers[0].id);
        try testing.expect(!res0.account.?.oauth_providers[0].connected);
    }

    // 2. Populate Pi auth.json with google-ai-ultra + openai-codex + legacy xai-auth!
    try tmp.dir.writeFile(io, .{
        .sub_path = ".pi/agent/auth.json",
        .data =
        \\{
        \\  "google-ai-ultra": {"type":"oauth","access":"ga-tok","refresh":"ga-ref","expires":1800000000000},
        \\  "openai-codex": {"type":"oauth","access":"cx-tok","refresh":"cx-ref","expires":1800000000000},
        \\  "xai-auth": {"type":"oauth","access":"xa-tok","refresh":"xa-ref","expires":1800000000000}
        \\}
        ,
    });
    var res = try probePiStatusAlloc(a, &env, null);
    defer res.deinit(a);
    try testing.expect(res.account != null);
    try testing.expect(res.account.?.logged_in);
    try testing.expectEqualStrings("oauth", res.account.?.auth_method);
    try testing.expectEqualStrings("", res.account.?.email);
    try testing.expectEqualStrings("", res.account.?.plan);

    var ultra_ok = false;
    var codex_ok = false;
    var xai_ok = false;
    var anth_ok = false;
    for (res.account.?.oauth_providers) |op| {
        if (std.mem.eql(u8, op.id, "google-ai-ultra")) ultra_ok = op.connected;
        if (std.mem.eql(u8, op.id, "openai-codex")) codex_ok = op.connected;
        if (std.mem.eql(u8, op.id, "xai")) xai_ok = op.connected;
        if (std.mem.eql(u8, op.id, "anthropic")) anth_ok = op.connected;
    }
    try testing.expect(ultra_ok and codex_ok and xai_ok and !anth_ok);
}

test "parseAuthOutputHints extracts Google AI Ultra auth URL and OpenAI device code while ignoring terms URL" {
    const sample =
        \\Open this URL to sign in:
        \\  https://accounts.google.com/o/oauth2/v2/auth?client_id=abc&state=123
        \\Requests on the Google AI Ultra plan follow Google's Unpaid Services terms: https://ai.google.dev/gemini-api/terms#unpaid-services
        \\Open https://auth.openai.com/codex/device and enter code: WXYZ-9876
        \\Waiting for authentication...
    ;
    const hints = parseAuthOutputHints(sample);
    try testing.expectEqualStrings("https://accounts.google.com/o/oauth2/v2/auth?client_id=abc&state=123", hints.url);
    try testing.expectEqualStrings("WXYZ-9876", hints.code);
    try testing.expectEqualStrings("Waiting for authentication...", hints.message);
}

test "Dim account discovery follows the selected channel and never revives an unrelated login" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(root);
    const data = try std.fs.path.join(a, &.{ root, "data" });
    defer a.free(data);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put(if (is_windows) "USERPROFILE" else "HOME", root);
    const Fixture = struct {
        fn login(dir: std.Io.Dir, folder: []const u8, email: []const u8) !void {
            try dir.createDirPath(t.io, folder);
            const path = try std.fs.path.join(t.allocator, &.{ folder, "auth.json" });
            defer t.allocator.free(path);
            const bytes = try std.json.Stringify.valueAlloc(t.allocator, .{
                .nextApiOauth = .{ .type = "oauth", .access = "fixture", .email = email },
                .dimAccountState = .{ .state = "authenticated" },
            }, .{});
            defer t.allocator.free(bytes);
            try dir.writeFile(t.io, .{ .sub_path = path, .data = bytes });
        }
        fn expect(base_env: *const std.process.Environ.Map, dir: []const u8, cli: []const u8, email: []const u8) !void {
            var result = try probeRuntimeStatusAlloc(t.allocator, "dim", cli, base_env, null, dir, 0, false, null);
            defer result.deinit(t.allocator);
            const account = result.account orelse return error.MissingAccount;
            try t.expectEqual(email.len > 0, account.isUsable());
            try t.expectEqualStrings(email, account.email);
        }
    };
    try Fixture.login(tmp.dir, ".dimcode-alpha", "alpha@example.invalid");
    try Fixture.expect(&env, data, "dima", "alpha@example.invalid");
    try Fixture.expect(&env, data, "dimn", "");
    try Fixture.login(tmp.dir, ".dimcode-nightly", "nightly@example.invalid");
    try Fixture.login(tmp.dir, ".dimcode/v2", "legacy@example.invalid");
    try Fixture.expect(&env, data, "dimcode", "legacy@example.invalid");
    try Fixture.login(tmp.dir, ".dimcode", "stable@example.invalid");
    try Fixture.expect(&env, data, "dim", "stable@example.invalid");
    try Fixture.expect(&env, data, "dima.cmd", "alpha@example.invalid");
    try Fixture.expect(&env, data, "dimn.exe", "nightly@example.invalid");
    try Fixture.expect(&env, data, "bin/dim-nightly", "nightly@example.invalid");
    for ([_][2][]const u8{
        .{ "dimcode 0.1.0-alpha.37", "alpha@example.invalid" },
        .{ "dimcode 0.1.0-nightly.5", "nightly@example.invalid" },
        .{ "dimcode 0.6.0-beta.0", "stable@example.invalid" },
    }) |case| {
        var result = try probeDimStatusAlloc(a, "bin/dimcode", &env, null, data, case[0]);
        defer result.deinit(a);
        try t.expectEqualStrings(case[1], result.account.?.email);
    }
    try t.expect(try dimAccountHomeAlloc(a, &env, data, null) == null);
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".dimcode-alpha/auth.json", .data =
        \\{"dimAccountState":{"state":"signed_out"}}
    });
    try Fixture.expect(&env, data, "dima", "");
    try Fixture.login(tmp.dir, "data/runtime-profiles/dim/home", "isolated@example.invalid");
    try Fixture.expect(&env, data, "dim", "isolated@example.invalid");
    const selected = try std.fs.path.join(a, &.{ root, "selected dim" });
    defer a.free(selected);
    try env.put("DIMCODE_HOME", selected);
    const login_dir = (try dimAccountHomeAlloc(a, &env, data, null)).?;
    defer a.free(login_dir);
    try t.expectEqualStrings(selected, login_dir);
    try Fixture.expect(&env, data, "dim", "");
    try Fixture.login(tmp.dir, "selected dim", "selected@example.invalid");
    try Fixture.expect(&env, data, "dim", "selected@example.invalid");
}

test "parseDimAuthJson distinguishes signed out vs authenticated OAuth entries" {
    const a = testing.allocator;
    try testing.expect((try parseDimAuthJsonAlloc(a, "{\"dimAccountState\":{\"state\":\"signed_out\"}}")) == null);
    var acc = (try parseDimAuthJsonAlloc(a,
        \\{"nextApiOauth":{"type":"oauth","access":"tok","email":"user@dim.dev","relayBaseUrl":"https://dimagent.cn/v1"},"dimAccountState":{"state":"authenticated"}}
    )).?;
    defer acc.deinit(a);
    try testing.expect(acc.logged_in);
    try testing.expectEqualStrings("oauth", acc.auth_method);
    try testing.expectEqualStrings("user@dim.dev", acc.email);
    try testing.expectEqualStrings("Dim OAuth", acc.plan);
    try testing.expectEqualStrings("https://dimagent.cn/v1", acc.endpoint);
}

test "parseCodexRateLimitsResult parses windows, comma credits, and reset cards" {
    const a = testing.allocator;
    const raw =
        \\{"rateLimits":{"limitId":"codex","limitName":"Codex","secondary":{"usedPercent":100,"windowDurationMins":10080,"resetsAt":1797233760},"credits":{"hasCredits":true,"unlimited":false,"balance":"39916"}},"rateLimitResetCredits":{"availableCount":1,"credits":[{"id":"c1","title":"Weekly Reset","status":"available","expiresAt":1798000000}]}}
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
    defer parsed.deinit();
    var q = (try parseCodexRateLimitsResultAlloc(a, parsed.value.object)).?;
    defer q.deinit(a);
    try testing.expectEqual(@as(usize, 1), q.buckets.len);
    try testing.expectEqualStrings("7d", q.buckets[0].label);
    try testing.expectEqualStrings("39,916", q.credits);
    try testing.expectEqual(@as(i64, 1), q.reset_credits);
    try testing.expectEqual(@as(usize, 1), q.reset_cards.len);
    try testing.expectEqualStrings("c1", q.reset_cards[0].id);
}

test "parseAgyLoginStatusEmail extracts email from agy login --status output" {
    try testing.expectEqualStrings("vikingchen602@gmail.com", parseAgyLoginStatusEmail("Signed in as vikingchen602@gmail.com (Google OAuth).\n"));
    try testing.expectEqualStrings("", parseAgyLoginStatusEmail("Not signed in.\n"));
}

test "Codex sign-out reports profile cleanup failure even after CLI exit zero" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    defer a.free(root);
    try tmp.dir.createDirPath(testing.io, "runtime-profiles/codex/probe/auth.json");
    var mgr: RuntimeAuthManager = .{ .allocator = a, .data_dir = root };
    defer mgr.deinit();
    var sentinel: pty_mod.PtySession = undefined;
    const job = try a.create(RuntimeAuthManager.LiveAuthJob);
    job.* = .{
        .mgr = &mgr,
        .runtime = try a.dupe(u8, "codex"),
        .codex_home = try a.dupe(u8, root),
        .action = try a.dupe(u8, "logout"),
        .state = try a.dupe(u8, "running"),
        .session = &sentinel,
    };
    try mgr.jobs.put(a, job.runtime, job);
    defer job.session = null;
    RuntimeAuthManager.onPtyExit(job, &sentinel, 0);
    try testing.expectEqualStrings("failed", job.state);
    try testing.expect(std.mem.startsWith(u8, job.message, "Could not sync the Codex login"));
}

test "RuntimeAuthManager statusJsonAlloc omits succeeded/cancelled jobs and hides auth URL when failed" {
    const a = testing.allocator;
    var mgr: RuntimeAuthManager = .{ .allocator = a };
    defer mgr.deinit();

    const ok_job = try a.create(RuntimeAuthManager.LiveAuthJob);
    ok_job.* = .{
        .mgr = &mgr,
        .runtime = try a.dupe(u8, "pi"),
        .provider = try a.dupe(u8, "google-ai-ultra"),
        .action = try a.dupe(u8, "login"),
        .state = try a.dupe(u8, "succeeded"),
        .message = try a.dupe(u8, "Authentication completed."),
        .auth_url = try a.dupe(u8, "https://accounts.google.com/o/oauth2/v2/auth?x=1"),
    };
    try mgr.jobs.put(a, ok_job.runtime, ok_job);

    const fail_job = try a.create(RuntimeAuthManager.LiveAuthJob);
    fail_job.* = .{
        .mgr = &mgr,
        .runtime = try a.dupe(u8, "codex"),
        .action = try a.dupe(u8, "login"),
        .state = try a.dupe(u8, "failed"),
        .message = try a.dupe(u8, "Authentication failed."),
        .auth_url = try a.dupe(u8, "https://auth.openai.com/device"),
    };
    try mgr.jobs.put(a, fail_job.runtime, fail_job);

    const run_job = try a.create(RuntimeAuthManager.LiveAuthJob);
    run_job.* = .{
        .mgr = &mgr,
        .runtime = try a.dupe(u8, "agy"),
        .action = try a.dupe(u8, "login"),
        .state = try a.dupe(u8, "running"),
        .auth_url = try a.dupe(u8, "https://accounts.google.com/o/oauth2/v2/auth?agy=1"),
    };
    try mgr.jobs.put(a, run_job.runtime, run_job);

    const json1 = try mgr.statusJsonAlloc(a);
    defer a.free(json1);
    try testing.expect(std.mem.indexOf(u8, json1, "\"pi\"") == null);
    try testing.expect(std.mem.indexOf(u8, json1, "\"codex\"") != null);
    try testing.expect(std.mem.indexOf(u8, json1, "auth.openai.com") == null);
    try testing.expect(std.mem.indexOf(u8, json1, "\"agy\"") != null);
    try testing.expect(std.mem.indexOf(u8, json1, "accounts.google.com/o/oauth2/v2/auth?agy=1") != null);

    try testing.expect(!mgr.cancel("pi"));
    try testing.expectError(error.AuthAlreadyRunning, mgr.startAction("agy", "", "", "test-only", false, true, "{}"));
    const full = try mgr.statusForClient(a, true);
    defer a.free(full);
    try testing.expect(std.mem.indexOf(u8, full, "\"state\":\"succeeded\"") != null);
    try testing.expect(std.mem.indexOf(u8, full, "auth?x=1") == null);
    try testing.expectEqualStrings("AuthDenied", RuntimeAuthManager.failureReason("access_denied\ncode=hidden"));
    try testing.expectEqualStrings("Authentication failed.", RuntimeAuthManager.failureReason("https://localhost/?code=hidden"));

    // Dismissing a failed job clears it from statusJsonAlloc too.
    try testing.expect(mgr.cancel("codex"));
    const json2 = try mgr.statusJsonAlloc(a);
    defer a.free(json2);
    try testing.expect(std.mem.indexOf(u8, json2, "\"codex\"") == null);
}

test "parseCodexAuthJsonAlloc flags expired JWT without refresh token as needs_relogin while preserving identity" {
    const a = testing.allocator;
    const payload = "{\"email\":\"expired@codex.test\",\"exp\":1000000000,\"https://api.openai.com/auth\":{\"chatgpt_plan_type\":\"pro\"}}";
    var b64_buf: [256]u8 = undefined;
    const b64 = std.base64.url_safe_no_pad.Encoder.encode(&b64_buf, payload);
    const raw = try std.fmt.allocPrint(a, "{{\"auth_mode\":\"chatgpt\",\"tokens\":{{\"access_token\":\"hdr.{s}.sig\"}}}}", .{b64});
    defer a.free(raw);

    var acc = (try parseCodexAuthJsonAlloc(a, raw)).?;
    defer acc.deinit(a);
    try testing.expect(!acc.logged_in);
    try testing.expect(acc.needs_relogin);
    try testing.expect(acc.isExpired());
    try testing.expect(!acc.isUsable());
    try testing.expectEqualStrings("expired", acc.status);
    try testing.expectEqualStrings("expired@codex.test", acc.email);
    try testing.expectEqualStrings("Pro", acc.plan);
    try testing.expectEqual(@as(i64, 1000000000), acc.expires_at);

    const json = try acc.toJsonAlloc(a);
    defer a.free(json);
    try testing.expect(std.mem.indexOf(u8, json, "\"needs_relogin\":true") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"status\":\"expired\"") != null);
}

test "inspectCodexAppServerResponseAlloc marks 401 and account/read null as auth failure" {
    const a = testing.allocator;
    {
        var out: CodexAppServerProbe = .{};
        defer out.deinit(a);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, "{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":401,\"message\":\"HTTP 401 Unauthorized: token expired\"}}", .{});
        defer parsed.deinit();
        inspectCodexAppServerResponseAlloc(a, 2, parsed.value.object, &out);
        try testing.expect(out.auth_failed);
        try testing.expect(containsIgnoreCase(out.auth_error, "401"));
    }
    {
        var out: CodexAppServerProbe = .{};
        defer out.deinit(a);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"account\":null,\"requiresOpenaiAuth\":true}}", .{});
        defer parsed.deinit();
        inspectCodexAppServerResponseAlloc(a, 3, parsed.value.object, &out);
        try testing.expect(out.auth_failed);
    }
}

test "classifyAgyCliFailureAlloc marks verification_required and expired local creds as needs_relogin and not logged_in" {
    const a = testing.allocator;
    {
        var acc = (try classifyAgyCliFailureAlloc(a, "", "HTTP 403 Account verification required", true)).?;
        defer acc.deinit(a);
        try testing.expect(!acc.logged_in);
        try testing.expect(acc.needs_relogin);
        try testing.expectEqualStrings("verification_required", acc.status);
    }
    {
        var acc = (try classifyAgyCliFailureAlloc(a, "", "Unauthenticated: token revoked", true)).?;
        defer acc.deinit(a);
        try testing.expect(!acc.logged_in);
        try testing.expect(acc.needs_relogin);
        try testing.expectEqualStrings("expired", acc.status);
    }
    {
        var acc = (try classifyAgyCliFailureAlloc(a, "Not signed in.", "", false)).?;
        defer acc.deinit(a);
        try testing.expect(!acc.logged_in);
        try testing.expect(!acc.needs_relogin);
        try testing.expectEqualStrings("signed_out", acc.status);
    }
}

test "probePiStatusAlloc marks expired OAuth providers as needs_relogin while preserving valid ones" {
    const a = testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".pi/agent");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".pi/agent/auth.json",
        .data =
        \\{
        \\  "anthropic": {"type":"oauth","access":"old-tok","expires":1000000000,"email":"anth@pi.test"},
        \\  "openai-codex": {"type":"oauth","access":"ok-tok","refresh":"ok-ref","expires":1900000000}
        \\}
        ,
    });
    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(home);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put(if (is_windows) "USERPROFILE" else "HOME", home);

    var res = try probePiStatusAlloc(a, &env, null);
    defer res.deinit(a);
    const acc = res.account.?;
    try testing.expect(acc.logged_in);
    try testing.expect(!acc.needs_relogin);
    var saw_expired_anth = false;
    var saw_valid_codex = false;
    for (acc.oauth_providers) |op| {
        if (std.mem.eql(u8, op.id, "anthropic")) {
            saw_expired_anth = !op.connected and op.needs_relogin and std.mem.eql(u8, op.auth_type, "needs_auth") and std.mem.eql(u8, op.status, "expired");
        }
        if (std.mem.eql(u8, op.id, "openai-codex")) {
            saw_valid_codex = op.connected and !op.needs_relogin;
        }
    }
    try testing.expect(saw_expired_anth and saw_valid_codex);

    // When all Pi OAuth providers are expired, the account itself becomes needs_relogin and logged_in=false.
    try tmp.dir.writeFile(io, .{
        .sub_path = ".pi/agent/auth.json",
        .data =
        \\{"anthropic": {"type":"oauth","access":"old-tok","expires":1000000000}}
        ,
    });
    var res_all = try probePiStatusAlloc(a, &env, null);
    defer res_all.deinit(a);
    try testing.expect(!res_all.account.?.logged_in);
    try testing.expect(res_all.account.?.needs_relogin);
    try testing.expectEqualStrings("expired", res_all.account.?.status);
}

test "parseDimAuthJsonAlloc and parseOpenCodeAccounts mark expired sessions as needs_relogin" {
    const a = testing.allocator;
    {
        var dim = (try parseDimAuthJsonAlloc(a,
            \\{"nextApiOauth":{"type":"oauth","access":"tok","expires":1000000000,"email":"user@dim.dev"},"dimAccountState":{"state":"expired"}}
        )).?;
        defer dim.deinit(a);
        try testing.expect(!dim.logged_in);
        try testing.expect(dim.needs_relogin);
        try testing.expectEqualStrings("expired", dim.status);
        try testing.expectEqualStrings("user@dim.dev", dim.email);
    }
    {
        var oc = try parseOpenCodeAccounts(a,
            \\[{"id":"openai","connections":[{"type":"credential","id":"cred_1","method":"oauth","label":"me@openai.test","status":{"status":"needs_auth"}}]}]
        );
        defer oc.deinit(a);
        try testing.expect(!oc.logged_in);
        try testing.expect(oc.needs_relogin);
        try testing.expectEqualStrings("expired", oc.status);
        var found_openai_expired = false;
        for (oc.oauth_providers) |op| {
            if (std.mem.eql(u8, op.id, "openai")) {
                found_openai_expired = !op.connected and op.needs_relogin and std.mem.eql(u8, op.status, "expired");
            }
        }
        try testing.expect(found_openai_expired);
    }
}

test "detachLegacyCodexAuthHardlinks unlinks stale Codex auth hardlinks without touching host auth.json or standalone files" {
    if (!is_windows) return error.SkipZigTest;
    const WinLink = struct {
        extern "kernel32" fn CreateHardLinkW(lpFileName: [*:0]const u16, lpExistingFileName: [*:0]const u16, lpSecurityAttributes: ?*anyopaque) callconv(.winapi) i32;
    };
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".codex");
    try tmp.dir.createDirPath(io, ".kephal/runtime-profiles/codex/home");
    try tmp.dir.createDirPath(io, ".kephal/runtime-profiles/codex/standalone");
    try tmp.dir.createDirPath(io, ".vortex/runtime-profiles/codex/home");

    try tmp.dir.writeFile(io, .{ .sub_path = ".codex/auth.json", .data = "{\"auth_mode\":\"chatgpt\"}" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".kephal/runtime-profiles/codex/standalone/auth.json", .data = "{\"keep\":true}" });

    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const host_auth = try std.fs.path.join(a, &.{ root, ".codex", "auth.json" });
    defer a.free(host_auth);
    const data_dir = try std.fs.path.join(a, &.{ root, ".kephal" });
    defer a.free(data_dir);
    const kephal_link = try std.fs.path.join(a, &.{ root, ".kephal", "runtime-profiles", "codex", "home", "auth.json" });
    defer a.free(kephal_link);
    const vortex_link = try std.fs.path.join(a, &.{ root, ".vortex", "runtime-profiles", "codex", "home", "auth.json" });
    defer a.free(vortex_link);

    const w_host = try std.unicode.utf8ToUtf16LeAllocZ(a, host_auth);
    defer a.free(w_host);
    for ([_][]const u8{ kephal_link, vortex_link }) |dst| {
        const w_dst = try std.unicode.utf8ToUtf16LeAllocZ(a, dst);
        defer a.free(w_dst);
        try testing.expect(WinLink.CreateHardLinkW(w_dst.ptr, w_host.ptr, null) != 0);
    }

    try testing.expectEqual(@as(u32, 3), WinCodexLink.queryFileId(a, host_auth).?.links);
    detachLegacyCodexAuthHardlinksIn(a, data_dir, host_auth);
    try testing.expectEqual(@as(u32, 1), WinCodexLink.queryFileId(a, host_auth).?.links);

    // Host auth.json and unrelated standalone file remain intact; legacy hardlinks are gone.
    const host_raw = try tmp.dir.readFileAlloc(io, ".codex/auth.json", a, .limited(256));
    defer a.free(host_raw);
    try testing.expectEqualStrings("{\"auth_mode\":\"chatgpt\"}", host_raw);
    const keep_raw = try tmp.dir.readFileAlloc(io, ".kephal/runtime-profiles/codex/standalone/auth.json", a, .limited(256));
    defer a.free(keep_raw);
    try testing.expectEqualStrings("{\"keep\":true}", keep_raw);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, ".kephal/runtime-profiles/codex/home/auth.json", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, ".vortex/runtime-profiles/codex/home/auth.json", .{}));
}

test "looksLikeHardAuthRevocation separates terminal refresh failures from recoverable 401s" {
    try testing.expect(looksLikeHardAuthRevocation("refresh_token_reused: token family revoked"));
    try testing.expect(looksLikeHardAuthRevocation("HTTP 400 invalid_grant"));
    try testing.expect(looksLikeHardAuthRevocation("account_deactivated"));
    try testing.expect(!looksLikeHardAuthRevocation("HTTP 401 Unauthorized: access token expired"));
    try testing.expect(!looksLikeHardAuthRevocation("Codex session expired or not authenticated. Sign in again."));
}

test "runtime launches use the same configured profile as probes without inheriting unrelated settings" {
    const a = testing.allocator;
    const settings =
        \\{"settings":{"runtimes":{
        \\  "codex":{"env":[{"key":"CODEX_HOME","value":"selected codex"}]},
        \\  "claude":{"env":[{"key":"CLAUDE_CONFIG_DIR","value":"selected claude"},{"key":"ANTHROPIC_API_KEY","value":"separate"}]},
        \\  "pi":{"env":[{"key":"PI_CODING_AGENT_DIR","value":"selected pi"}]}
        \\}}}
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, a, settings, .{});
    defer parsed.deinit();
    const Item = struct { runtime: []const u8, key: []const u8 };
    for ([_]Item{
        .{ .runtime = "codex", .key = "CODEX_HOME" },
        .{ .runtime = "claude", .key = "CLAUDE_CONFIG_DIR" },
        .{ .runtime = "pi", .key = "PI_CODING_AGENT_DIR" },
    }) |item| {
        var env = std.process.Environ.Map.init(a);
        defer env.deinit();
        try env.put(item.key, "inherited");
        try applyProfileSetting(a, &env, "{}", item.runtime, item.key);
        try testing.expectEqualStrings("inherited", env.get(item.key).?);
        var probe = try buildRuntimeEnvAlloc(a, &env, parsed.value, item.runtime, &.{});
        defer probe.deinit();
        try applyProfileSetting(a, &env, settings, item.runtime, item.key);
        try testing.expectEqualStrings(probe.get(item.key).?, env.get(item.key).?);
        try testing.expect(!std.mem.eql(u8, "inherited", env.get(item.key).?));
        try testing.expect(env.get("ANTHROPIC_API_KEY") == null);
    }
}

test "Claude fallback reads only the selected config directory and respects an empty profile" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".claude");
    try tmp.dir.createDirPath(io, "other profile");
    try tmp.dir.writeFile(io, .{ .sub_path = ".claude/settings.json", .data =
        \\{"env":{"ANTHROPIC_API_KEY":"default-only","ANTHROPIC_BASE_URL":"https://default.test"}}
    });
    try tmp.dir.writeFile(io, .{ .sub_path = ".claude.json", .data =
        \\{"oauthAccount":{"emailAddress":"default@claude.test"}}
    });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const custom = try tmp.dir.realPathFileAlloc(io, "other profile", a);
    defer a.free(custom);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put(if (is_windows) "USERPROFILE" else "HOME", root);
    try env.put("CLAUDE_CONFIG_DIR", custom);
    var empty = try probeClaudeStatusAlloc(a, "", &env, null, true, null);
    defer empty.deinit(a);
    try testing.expect(!empty.account.?.logged_in and !empty.account.?.needs_relogin);
    try testing.expect(empty.account.?.email.len == 0 and empty.account.?.endpoint.len == 0);

    try tmp.dir.writeFile(io, .{ .sub_path = "other profile/.credentials.json", .data =
        \\{"claudeAiOauth":{"accessToken":"local","refreshToken":"refresh","expiresAt":4102444800000}}
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "other profile/settings.json", .data =
        \\{"env":{"ANTHROPIC_BASE_URL":"https://other.test"}}
    });
    var fallback = try probeClaudeStatusAlloc(a, "", &env, null, true, null);
    defer fallback.deinit(a);
    try testing.expect(fallback.account.?.isUsable());
    try testing.expectEqualStrings("https://other.test", fallback.account.?.endpoint);
    try testing.expectEqual(4102444800, fallback.account.?.expires_at);
    try testing.expectEqualStrings("", fallback.account.?.email);
    try tmp.dir.writeFile(io, .{ .sub_path = "other profile/.claude.json", .data =
        \\{"oauthAccount":{"emailAddress":"other@claude.test"}}
    });
    var selected = try probeClaudeStatusAlloc(a, "", &env, null, true, null);
    defer selected.deinit(a);
    try testing.expectEqualStrings("other@claude.test", selected.account.?.email);
}

test "probeClaudeStatusAlloc preserves valid local credentials when CLI probe produces no output" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".claude");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".claude/.credentials.json",
        .data = "{\"claudeAiOauth\":{\"accessToken\":\"tok\",\"refreshToken\":\"ref\",\"expiresAt\":1999999999}}",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = ".claude.json",
        .data = "{\"oauthAccount\":{\"emailAddress\":\"dev@claude.test\"}}",
    });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const missing_cli = try std.fs.path.join(a, &.{ root, "nonexistent-claude" });
    defer a.free(missing_cli);

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put(if (is_windows) "USERPROFILE" else "HOME", root);
    if (is_windows) {
        try env.put("SystemRoot", if (std.c.getenv("SystemRoot")) |sr| std.mem.span(sr) else "C:\\Windows");
        try env.put("TEMP", root);
    }

    var res = try probeClaudeStatusAlloc(a, missing_cli, &env, null, true, null);
    defer res.deinit(a);
    try testing.expect(res.account != null);
    try testing.expect(res.account.?.logged_in);
    try testing.expect(!res.account.?.needs_relogin);
    try testing.expectEqualStrings("valid", res.account.?.status);
    try testing.expectEqualStrings("dev@claude.test", res.account.?.email);
}

test "probeCodexStatusAlloc recovers from 401 via refreshToken retry, promotes refreshed auth to host, and preserves caller env" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".codex");
    try tmp.dir.createDirPath(io, "data/runtime-profiles/codex/probe");

    const initial_host =
        \\{"auth_mode":"chatgpt","tokens":{"access_token":"acc-1","refresh_token":"rt-1","account_id":"acct-1"},"last_refresh":"2026-12-21T10:00:00Z"}
    ;
    const stale_probe =
        \\{"auth_mode":"chatgpt","tokens":{"access_token":"acc-0","refresh_token":"rt-0","account_id":"acct-1"},"last_refresh":"2026-12-03T10:00:00Z"}
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = ".codex/auth.json", .data = initial_host });
    try tmp.dir.writeFile(io, .{ .sub_path = "data/runtime-profiles/codex/probe/auth.json", .data = stale_probe });

    const refreshed =
        \\{"auth_mode":"chatgpt","tokens":{"access_token":"acc-2","refresh_token":"rt-2","account_id":"acct-1"},"last_refresh":"2026-12-21T15:00:00Z"}
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "data/runtime-profiles/codex/probe/mock-refreshed.json", .data = refreshed });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const data_dir = try std.fs.path.join(a, &.{ root, "data" });
    defer a.free(data_dir);
    const probe_home = try tmp.dir.realPathFileAlloc(io, "data/runtime-profiles/codex/probe", a);
    defer a.free(probe_home);
    const mock_exe = @import("test_options").mock_codex_probe;

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("KEPHAL_TEST_PROBE_HOME", probe_home);
    try env.put(if (is_windows) "USERPROFILE" else "HOME", root);
    if (is_windows) {
        try env.put("SystemRoot", if (std.c.getenv("SystemRoot")) |sr| std.mem.span(sr) else "C:\\Windows");
        try env.put("TEMP", root);
    }

    var res = try probeCodexStatusAlloc(a, mock_exe, &env, data_dir, true, null);
    defer res.deinit(a);

    try testing.expect(env.get("CODEX_HOME") == null);
    try testing.expect(res.account != null);
    try testing.expect(res.account.?.logged_in);
    try testing.expect(!res.account.?.needs_relogin);
    try testing.expect(res.quota != null);
    try testing.expectEqual(@as(usize, 1), res.quota.?.buckets.len);
    try testing.expectApproxEqAbs(@as(f64, 12.0), res.quota.?.buckets[0].used_percent, 0.01);

    const host_after = try tmp.dir.readFileAlloc(io, ".codex/auth.json", a, .limited(4096));
    defer a.free(host_after);
    try testing.expectEqualStrings(refreshed, host_after);

    // Repeat the 401 and refresh, this time changing the host account between
    // the refresh and the quota reply. All writes stay inside the fixture.
    try tmp.dir.createDirPath(io, "data/runtime-profiles/codex/probe/mock-host");
    const mock_host = try tmp.dir.realPathFileAlloc(io, "data/runtime-profiles/codex/probe/mock-host", a);
    defer a.free(mock_host);
    try env.put("CODEX_HOME", mock_host);
    try env.put("KEPHAL_TEST_SWITCH_ACCOUNT", "1");
    const switched =
        \\{"auth_mode":"chatgpt","tokens":{"access_token":"other","refresh_token":"other-rt","account_id":"acct-2"}}
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "data/runtime-profiles/codex/probe/mock-host/auth.json", .data = initial_host });
    try tmp.dir.writeFile(io, .{ .sub_path = "data/runtime-profiles/codex/probe/mock-refreshed.json", .data = refreshed });
    try tmp.dir.writeFile(io, .{ .sub_path = "data/runtime-profiles/codex/probe/mock-switch.json", .data = switched });
    var changed = try probeCodexStatusAlloc(a, mock_exe, &env, data_dir, true, null);
    defer changed.deinit(a);
    try testing.expect(changed.account_changed);
    try testing.expect(changed.account.?.isUsable());
    try testing.expect(changed.quota == null);
    const new_host = try tmp.dir.readFileAlloc(io, "data/runtime-profiles/codex/probe/mock-host/auth.json", a, .limited(4096));
    defer a.free(new_host);
    try testing.expectEqualStrings(switched, new_host);
}

test "interactive auth records an already signed out Pi provider without invoking the CLI" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    defer a.free(dir);
    const settings = try std.json.Stringify.valueAlloc(a, .{ .runtimes = .{ .pi = .{
        .env = &.{.{ .key = "PI_CODING_AGENT_DIR", .value = dir }},
    } } }, .{});
    defer a.free(settings);
    var mgr = RuntimeAuthManager{ .allocator = a };
    defer mgr.deinit();
    try mgr.startAction("pi", "xai", "", "missing-test-cli", true, false, settings);
    const status = try mgr.statusForClient(a, true);
    defer a.free(status);
    try testing.expect(std.mem.indexOf(u8, status, "\"action\":\"logout\"") != null);
    try testing.expect(std.mem.indexOf(u8, status, "\"state\":\"succeeded\"") != null);
    try testing.expectEqual(0, mgr.runningJobCount());
}
