//! Per-runtime account/login & quota probing for all 5 runtimes (`codex`, `claude`, `agy`, `pi`, `dim`),
//! ported from Go `backend/internal/runtime/{codex/auth_local.go,codex_auth.go,claude/status.go,agy/status.go,pi/probe.go,dim/probe.go}`.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
const Allocator = std.mem.Allocator;

const is_windows = builtin.os.tag == .windows;

pub const AccountInfo = struct {
    logged_in: bool = false,
    auth_method: []u8 = &.{},
    email: []u8 = &.{},
    plan: []u8 = &.{},
    workspace: []u8 = &.{},
    endpoint: []u8 = &.{},

    pub fn deinit(self: *AccountInfo, a: Allocator) void {
        if (self.auth_method.len > 0) a.free(self.auth_method);
        if (self.email.len > 0) a.free(self.email);
        if (self.plan.len > 0) a.free(self.plan);
        if (self.workspace.len > 0) a.free(self.workspace);
        if (self.endpoint.len > 0) a.free(self.endpoint);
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

fn sanitizeUtf8Alloc(a: Allocator, s: []const u8) ![]u8 {
    const out = try a.dupe(u8, s);
    if (std.unicode.utf8ValidateSlice(out)) return out;
    var i: usize = 0;
    while (i < out.len) {
        const n = std.unicode.utf8ByteSequenceLength(out[i]) catch {
            out[i] = '?';
            i += 1;
            continue;
        };
        if (i + n > out.len or !std.unicode.utf8ValidateSlice(out[i .. i + n])) {
            out[i] = '?';
            i += 1;
            continue;
        }
        i += n;
    }
    return out;
}

/// Run a CLI executable (supporting Windows `.cmd`/`.bat` shims safely) with bounded timeout.
pub fn runCliAlloc(
    a: Allocator,
    path: []const u8,
    args: []const []const u8,
    timeout_ms: i64,
    environ_map: *const std.process.Environ.Map,
    cwd: ?[]const u8,
) !CliRunResult {
    var threaded = std.Io.Threaded.init(a, .{ .environ = .{
        .block = if (is_windows) .global else .{ .slice = std.mem.span(std.c.environ) },
    } });
    defer threaded.deinit();
    const io = threaded.io();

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

    const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake } };
    const run = try std.process.run(a, io, .{
        .argv = argv_list.items,
        .cwd = if (cwd) |c| .{ .path = c } else .inherit,
        .environ_map = if (batch_env) |*e| e else environ_map,
        .stdout_limit = .limited(512 << 10),
        .stderr_limit = .limited(256 << 10),
        .timeout = timeout.toDeadline(io),
    });
    defer a.free(run.stdout);
    defer a.free(run.stderr);
    const code: u32 = switch (run.term) {
        .exited => |c| c,
        else => 255,
    };
    const stdout = try sanitizeUtf8Alloc(a, run.stdout);
    errdefer a.free(stdout);
    const stderr = try sanitizeUtf8Alloc(a, run.stderr);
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
    return env;
}

fn settingsBridgeCodexToPi(settings: ?std.json.Value) bool {
    const root = settings orelse return true;
    if (root != .object) return true;
    const s = root.object.get("settings") orelse root;
    if (s != .object) return true;
    const v = s.object.get("bridge_codex_to_pi") orelse return true;
    return switch (v) {
        .bool => |b| b,
        else => true,
    };
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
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
        @"https://api.openai.com/auth": ?AuthClaim = null,
        @"https://api.openai.com/profile": ?ProfileClaim = null,
    };

    const parsed = std.json.parseFromSlice(Claims, a, payload, .{ .ignore_unknown_fields = true }) catch return out;
    defer parsed.deinit();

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
    const Tokens = struct {
        id_token: ?[]const u8 = null,
        access_token: ?[]const u8 = null,
        refresh_token: ?[]const u8 = null,
    };
    const Doc = struct {
        auth_mode: ?[]const u8 = null,
        OPENAI_API_KEY: ?[]const u8 = null,
        tokens: ?Tokens = null,
    };
    const parsed = std.json.parseFromSlice(Doc, a, raw, .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();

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

            var acc: AccountInfo = .{ .logged_in = true };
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
            return acc;
        }
    }
    if (std.mem.trim(u8, optStr(parsed.value.OPENAI_API_KEY), " \t\r\n").len > 0) {
        return .{
            .logged_in = true,
            .auth_method = try a.dupe(u8, "api_key"),
        };
    }
    return null;
}

/// Fast read-only lookup of Codex credentials from `$CODEX_HOME/auth.json` (or `~/.codex/auth.json`)
/// and `OPENAI_API_KEY`.
pub fn readCodexLocalAccountAlloc(a: Allocator, env: *const std.process.Environ.Map) !?AccountInfo {
    const auth_path: ?[]u8 = if (getEnvTrimmed(env, "CODEX_HOME")) |ch|
        try std.fs.path.join(a, &.{ ch, "auth.json" })
    else if (homeDirFromEnv(env)) |home|
        try std.fs.path.join(a, &.{ home, ".codex", "auth.json" })
    else
        null;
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

fn probeCodexRateLimitsAlloc(
    a: Allocator,
    cli_path: []const u8,
    env: *const std.process.Environ.Map,
) ?QuotaInfo {
    var threaded = std.Io.Threaded.init(a, .{ .environ = .{
        .block = if (is_windows) .global else .{ .slice = std.mem.span(std.c.environ) },
    } });
    defer threaded.deinit();
    const io = threaded.io();

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();

    var batch_env: ?std.process.Environ.Map = null;
    defer if (batch_env) |*e| e.deinit();
    const ext = std.fs.path.extension(cli_path);
    var argv_list: std.ArrayList([]const u8) = .empty;
    if (is_windows and (std.ascii.eqlIgnoreCase(ext, ".cmd") or std.ascii.eqlIgnoreCase(ext, ".bat"))) {
        batch_env = env.clone(a) catch return null;
        const quoted = std.fmt.allocPrint(temp, "\"{s}\"", .{cli_path}) catch return null;
        batch_env.?.put("KEPHAL_PROBE_CLI", quoted) catch return null;
        const system = std.unicode.wtf16LeToWtf8Alloc(temp, std.os.windows.getSystemDirectoryWtf16Le()) catch return null;
        const cmd = std.fs.path.join(temp, &.{ system, "cmd.exe" }) catch return null;
        argv_list.appendSlice(temp, &.{ cmd, "/d", "/v:off", "/c", "%KEPHAL_PROBE_CLI%" }) catch return null;
    } else {
        argv_list.append(temp, cli_path) catch return null;
    }
    argv_list.appendSlice(temp, &.{ "app-server", "--listen", "stdio://" }) catch return null;

    var child = std.process.spawn(io, .{
        .argv = argv_list.items,
        .environ_map = if (batch_env) |*e| e else env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch return null;

    const WatchCtx = struct {
        done: std.atomic.Value(bool) = .init(false),
        child: *std.process.Child,
        io: std.Io,
        fn run(ctx: *@This()) void {
            var waited_ms: i64 = 0;
            while (waited_ms < 7_000 and !ctx.done.load(.acquire)) : (waited_ms += 100) {
                std.Io.sleep(ctx.io, .fromMilliseconds(100), .awake) catch break;
            }
            if (!ctx.done.load(.acquire)) ctx.child.kill(ctx.io);
        }
    };
    var wctx = WatchCtx{ .child = &child, .io = io };
    const wthread = std.Thread.spawn(.{}, WatchCtx.run, .{&wctx}) catch null;
    defer {
        wctx.done.store(true, .release);
        child.kill(io);
        if (wthread) |wt| wt.join();
    }

    const req1 = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"clientInfo\":{\"name\":\"kephal\",\"title\":\"kephal\",\"version\":\"0.2.0\"},\"capabilities\":{\"experimentalApi\":true}}}\n";
    const req2 = "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"account/rateLimits/read\",\"params\":{}}\n";

    var stdin_file = child.stdin orelse return null;
    var stdout_file = child.stdout orelse return null;
    stdin_file.writeStreamingAll(io, req1) catch return null;

    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(a);
    var sent_req2 = false;
    var read_chunk: [4096]u8 = undefined;

    while (true) {
        const n = stdout_file.readStreaming(io, &.{&read_chunk}) catch break;
        if (n == 0) break;
        line_buf.appendSlice(a, read_chunk[0..n]) catch break;
        if (line_buf.items.len > 1 << 20) break;

        while (std.mem.indexOfScalar(u8, line_buf.items, '\n')) |nl| {
            const line = std.mem.trim(u8, line_buf.items[0..nl], " \t\r");
            var found_quota: ?QuotaInfo = null;
            var got_id2 = false;
            if (line.len > 0 and line[0] == '{') {
                if (std.json.parseFromSlice(std.json.Value, a, line, .{})) |parsed| {
                    defer parsed.deinit();
                    if (parsed.value == .object) {
                        if (parsed.value.object.get("id")) |id_v| {
                            const id_num = jsonInt(id_v) orelse 0;
                            if (id_num == 1 and !sent_req2) {
                                sent_req2 = true;
                                stdin_file.writeStreamingAll(io, req2) catch {};
                            } else if (id_num == 2) {
                                got_id2 = true;
                                if (parsed.value.object.get("result")) |rv| if (rv == .object) {
                                    found_quota = parseCodexRateLimitsResultAlloc(a, rv.object) catch null;
                                };
                            }
                        }
                    }
                } else |_| {}
            }
            const rest = line_buf.items.len - (nl + 1);
            if (rest > 0) std.mem.copyForwards(u8, line_buf.items[0..rest], line_buf.items[nl + 1 ..]);
            line_buf.items.len = rest;
            if (got_id2) return found_quota;
        }
    }
    return null;
}

fn probeCodexStatusAlloc(
    a: Allocator,
    cli_path: []const u8,
    env: *const std.process.Environ.Map,
    allow_cli: bool,
) !StatusProbeResult {
    var acc_opt = try readCodexLocalAccountAlloc(a, env);
    errdefer if (acc_opt) |*acc| acc.deinit(a);
    // Fallback for OS-keyring-only Codex login stores (`codex login status`).
    if (acc_opt == null and allow_cli and cli_path.len > 0) {
        if (runCliAlloc(a, cli_path, &.{ "login", "status" }, 3_000, env, null)) |run_val| {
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
                };
            }
        } else |_| {}
    }
    if (acc_opt) |acc| {
        const want_quota = allow_cli and cli_path.len > 0 and acc.logged_in and !std.ascii.eqlIgnoreCase(acc.auth_method, "api_key");
        const quota = if (want_quota) probeCodexRateLimitsAlloc(a, cli_path, env) else null;
        return .{ .account = acc, .quota = quota };
    }
    return .{ .account = .{ .logged_in = false } };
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

fn readClaudeSettingsEnvValueAlloc(a: Allocator, home: ?[]const u8, key: []const u8) ?[]u8 {
    const h = home orelse return null;
    const p = std.fs.path.join(a, &.{ h, ".claude", "settings.json" }) catch return null;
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

fn enrichClaudeAccountFromFiles(a: Allocator, acc: *AccountInfo, home: ?[]const u8) !void {
    const h = home orelse return;
    const p = try std.fs.path.join(a, &.{ h, ".claude.json" });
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

fn probeClaudeStatusAlloc(
    a: Allocator,
    cli_path: []const u8,
    base_env: *const std.process.Environ.Map,
    settings: ?std.json.Value,
    allow_cli: bool,
) !StatusProbeResult {
    var env = try buildRuntimeEnvAlloc(a, base_env, settings, "claude", &.{ "CLAUDECODE", "CODEX_THREAD_ID" });
    defer env.deinit();
    if (env.get("DISABLE_AUTOUPDATER") == null) try env.put("DISABLE_AUTOUPDATER", "1");

    var json_out: []u8 = &.{};
    defer if (json_out.len > 0) a.free(json_out);
    var text_out: []u8 = &.{};
    defer if (text_out.len > 0) a.free(text_out);

    if (allow_cli and cli_path.len > 0) {
        const CliJob = struct {
            a: Allocator,
            path: []const u8,
            flag: []const u8,
            env: *const std.process.Environ.Map,
            out: []u8 = &.{},

            fn run(self: *@This()) void {
                if (runCliAlloc(self.a, self.path, &.{ "auth", "status", self.flag }, 4_000, self.env, null)) |r_val| {
                    var r = r_val;
                    self.out = r.stdout;
                    r.stdout = &.{};
                    r.deinit(self.a);
                } else |_| {}
            }
        };
        var j_json: CliJob = .{ .a = a, .path = cli_path, .flag = "--json", .env = &env };
        var j_text: CliJob = .{ .a = a, .path = cli_path, .flag = "--text", .env = &env };
        const t = std.Thread.spawn(.{}, CliJob.run, .{&j_text}) catch null;
        j_json.run();
        if (t) |th| th.join() else j_text.run();
        json_out = j_json.out;
        text_out = j_text.out;
    }

    var acc = (try parseClaudeAuthJsonAlloc(a, json_out)) orelse AccountInfo{};
    errdefer acc.deinit(a);
    try mergeClaudeAuthText(a, &acc, text_out);

    const home = homeDirFromEnv(&env);
    if (acc.endpoint.len == 0) {
        if (getEnvTrimmed(&env, "ANTHROPIC_BASE_URL")) |u| {
            try replaceOwned(a, &acc.endpoint, u);
        } else if (readClaudeSettingsEnvValueAlloc(a, home, "ANTHROPIC_BASE_URL")) |u| {
            defer a.free(u);
            try replaceOwned(a, &acc.endpoint, u);
        }
    }
    if (!acc.logged_in) {
        const key_method: ?[]const u8 = blk: {
            if (getEnvTrimmed(&env, "ANTHROPIC_AUTH_TOKEN") != null) break :blk "auth_token";
            if (getEnvTrimmed(&env, "ANTHROPIC_API_KEY") != null) break :blk "api_key";
            if (readClaudeSettingsEnvValueAlloc(a, home, "ANTHROPIC_AUTH_TOKEN")) |v| {
                a.free(v);
                break :blk "auth_token";
            }
            if (readClaudeSettingsEnvValueAlloc(a, home, "ANTHROPIC_API_KEY")) |v| {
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
    if (acc.logged_in) {
        try enrichClaudeAccountFromFiles(a, &acc, home);
    } else if (acc.auth_method.len == 0) {
        try replaceOwned(a, &acc.auth_method, "none");
    }
    return .{ .account = acc };
}

// ── 3. AGY Auth & Quota ──────────────────────────────────────────────────────

/// Parse an RFC3339 timestamp (`YYYY-MM-DDTHH:MM:SS[.frac](Z|±HH:MM)`) into Unix seconds.
pub fn parseRfc3339Unix(raw: []const u8) i64 {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len < 20) return 0;
    if (s[4] != '-' or s[7] != '-' or (s[10] != 'T' and s[10] != 't' and s[10] != ' ') or s[13] != ':' or s[16] != ':') return 0;
    const year = std.fmt.parseInt(i64, s[0..4], 10) catch return 0;
    const month = std.fmt.parseInt(i64, s[5..7], 10) catch return 0;
    const day = std.fmt.parseInt(i64, s[8..10], 10) catch return 0;
    const hour = std.fmt.parseInt(i64, s[11..13], 10) catch return 0;
    const min = std.fmt.parseInt(i64, s[14..16], 10) catch return 0;
    const sec = std.fmt.parseInt(i64, s[17..19], 10) catch return 0;
    if (month < 1 or month > 12 or day < 1 or day > 31 or hour > 23 or min > 59 or sec > 60) return 0;

    var pos: usize = 19;
    if (pos < s.len and s[pos] == '.') {
        pos += 1;
        while (pos < s.len and std.ascii.isDigit(s[pos])) : (pos += 1) {}
    }
    var tz_offset: i64 = 0;
    if (pos < s.len) {
        if (s[pos] == 'Z' or s[pos] == 'z') {
            tz_offset = 0;
        } else if ((s[pos] == '+' or s[pos] == '-') and pos + 6 <= s.len and s[pos + 3] == ':') {
            const sign: i64 = if (s[pos] == '+') 1 else -1;
            const oh = std.fmt.parseInt(i64, s[pos + 1 .. pos + 3], 10) catch return 0;
            const om = std.fmt.parseInt(i64, s[pos + 4 .. pos + 6], 10) catch return 0;
            tz_offset = sign * (oh * 3600 + om * 60);
        } else return 0;
    }

    // Howard Hinnant's days-from-civil algorithm (days since 1970-01-01).
    const y = year - @as(i64, if (month <= 2) 1 else 0);
    const era = @divFloor(y, 400);
    const yoe: u64 = @intCast(y - era * 400);
    const m_adj: u64 = @intCast(if (month > 2) month - 3 else month + 9);
    const doy: u64 = (153 * m_adj + 2) / 5 + @as(u64, @intCast(day)) - 1;
    const doe: u64 = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    const days: i64 = era * 146097 + @as(i64, @intCast(doe)) - 719468;
    return days * 86400 + hour * 3600 + min * 60 + sec - tz_offset;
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
    if (!acc.logged_in or acc.email.len > 0) return;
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

fn prepareAgyProbeHomeAlloc(a: Allocator, data_dir: []const u8, real_home: ?[]const u8) !?struct { dir: []u8, is_temp: bool } {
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
    errdefer a.free(probe_home);

    const cfg_dir = try std.fs.path.join(a, &.{ probe_home, ".gemini", "config" });
    defer a.free(cfg_dir);
    const app_dir = try std.fs.path.join(a, &.{ probe_home, ".gemini", "antigravity-cli" });
    defer a.free(app_dir);
    std.Io.Dir.cwd().createDirPath(io, cfg_dir) catch return null;
    std.Io.Dir.cwd().createDirPath(io, app_dir) catch return null;

    const real_app = try std.fs.path.join(a, &.{ home, ".gemini", "antigravity-cli" });
    defer a.free(real_app);
    for ([_][]const u8{ "antigravity-oauth-token", "installation_id" }) |fname| {
        const src = try std.fs.path.join(a, &.{ real_app, fname });
        defer a.free(src);
        const dst = try std.fs.path.join(a, &.{ app_dir, fname });
        defer a.free(dst);
        copyFileIfExists(a, src, dst);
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
        copyFileIfExists(a, adc_src, adc_dst);
    }
    return .{ .dir = probe_home, .is_temp = is_temp };
}

fn probeAgyStatusAlloc(
    a: Allocator,
    cli_path: []const u8,
    base_env: *const std.process.Environ.Map,
    settings: ?std.json.Value,
    data_dir: []const u8,
    timeout_ms: i64,
    allow_cli: bool,
) !StatusProbeResult {
    var env = try buildRuntimeEnvAlloc(a, base_env, settings, "agy", &.{"CLOUD_CODE_URL"});
    defer env.deinit();
    const real_home = homeDirFromEnv(&env);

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
        if (runCliAlloc(a, cli_path, &.{ "usage", "--json" }, cli_timeout, &cli_env, cwd)) |run_val| {
            var run = run_val;
            defer run.deinit(a);
            if (run.stdout.len > 0) {
                var parsed = try parseAgyUsageJsonAlloc(a, run.stdout);
                if (parsed.account != null) {
                    _ = try enrichAgyAccountFromSettings(a, &parsed.account.?, &env);
                    try enrichAgyAccountFromDisplayCache(a, &parsed.account.?, data_dir, real_home);
                    return parsed;
                }
                parsed.deinit(a);
            }
            if (looksLikeAgyVerificationRequired(run.stdout, run.stderr)) {
                var acc: AccountInfo = .{
                    .logged_in = true,
                    .auth_method = try a.dupe(u8, "google"),
                };
                errdefer acc.deinit(a);
                _ = try enrichAgyAccountFromSettings(a, &acc, &env);
                try enrichAgyAccountFromDisplayCache(a, &acc, data_dir, real_home);
                return .{
                    .account = acc,
                    .quota = .{ .note = try a.dupe(u8, "AGY requires account verification (HTTP 403). Run `agy` in a terminal to complete verification in your browser.") },
                };
            }
            if (looksLikeAgyUnauthenticated(run.stdout, run.stderr)) {
                var acc: AccountInfo = .{
                    .logged_in = false,
                    .auth_method = try a.dupe(u8, "google"),
                };
                errdefer acc.deinit(a);
                _ = try enrichAgyAccountFromSettings(a, &acc, &env);
                return .{
                    .account = acc,
                    .quota = .{ .note = try a.dupe(u8, "AGY is not signed in. Run `agy` in a terminal to sign in.") },
                };
            }
        } else |_| {}
    }

    // Fallback: non-secret settings.json / oauth token presence check when CLI usage probe did not complete.
    var acc: AccountInfo = .{
        .logged_in = true,
        .auth_method = try a.dupe(u8, "google"),
    };
    errdefer acc.deinit(a);
    const has_settings = try enrichAgyAccountFromSettings(a, &acc, &env);
    if (has_settings) {
        try enrichAgyAccountFromDisplayCache(a, &acc, data_dir, real_home);
        return .{ .account = acc };
    }
    if (real_home) |home| {
        const tok_p = try std.fs.path.join(a, &.{ home, ".gemini", "antigravity-cli", "antigravity-oauth-token" });
        defer a.free(tok_p);
        const io = std.Io.Threaded.global_single_threaded.io();
        if (std.Io.Dir.cwd().statFile(io, tok_p, .{})) |_| {
            try enrichAgyAccountFromDisplayCache(a, &acc, data_dir, real_home);
            return .{ .account = acc };
        } else |_| {}
    }
    acc.deinit(a);
    return .{};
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

fn probePiStatusAlloc(
    a: Allocator,
    base_env: *const std.process.Environ.Map,
    settings: ?std.json.Value,
) !StatusProbeResult {
    var env = try buildRuntimeEnvAlloc(a, base_env, settings, "pi", &.{});
    defer env.deinit();

    var oauth_providers: std.ArrayList([]u8) = .empty;
    defer {
        for (oauth_providers.items) |p| a.free(p);
        oauth_providers.deinit(a);
    }
    var key_providers: std.ArrayList([]u8) = .empty;
    defer {
        for (key_providers.items) |p| a.free(p);
        key_providers.deinit(a);
    }
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(a);

    var email: []u8 = &.{};
    defer if (email.len > 0) a.free(email);
    var codex_plan: []u8 = &.{};
    defer if (codex_plan.len > 0) a.free(codex_plan);
    var workspace: []u8 = &.{};
    defer if (workspace.len > 0) a.free(workspace);
    var codex_bridged = false;

    const agent_dir: ?[]u8 = if (getEnvTrimmed(&env, "PI_CODING_AGENT_DIR")) |d|
        try a.dupe(u8, d)
    else if (homeDirFromEnv(&env)) |home|
        try std.fs.path.join(a, &.{ home, ".pi", "agent" })
    else
        null;
    defer if (agent_dir) |d| a.free(d);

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
                        const ctype = if (kv.value_ptr.object.get("type")) |v| (if (v == .string) v.string else "") else "";
                        if (std.mem.eql(u8, ctype, "oauth")) {
                            const acc_tok = if (kv.value_ptr.object.get("access")) |v| (if (v == .string) std.mem.trim(u8, v.string, " \t\r\n") else "") else "";
                            if (acc_tok.len > 0) try addUniqueLower(a, &oauth_providers, &seen, kv.key_ptr.*);
                        } else if (std.mem.eql(u8, ctype, "api_key")) {
                            const key_tok = if (kv.value_ptr.object.get("key")) |v| (if (v == .string) std.mem.trim(u8, v.string, " \t\r\n") else "") else "";
                            if (key_tok.len > 0) try addUniqueLower(a, &key_providers, &seen, kv.key_ptr.*);
                        }
                    }
                }
            } else |_| {}
        }
    }

    if (settingsBridgeCodexToPi(settings)) {
        var codex_env = try buildRuntimeEnvAlloc(a, base_env, settings, "codex", &.{});
        defer codex_env.deinit();
        if (try readCodexLocalAccountAlloc(a, &codex_env)) |cx_val| {
            var cx = cx_val;
            defer cx.deinit(a);
            if (cx.logged_in and !std.ascii.eqlIgnoreCase(cx.auth_method, "api_key")) {
                try addUniqueLower(a, &oauth_providers, &seen, "openai-codex");
                codex_bridged = true;
                try setIfEmpty(a, &email, cx.email);
                try setIfEmpty(a, &codex_plan, cx.plan);
                try setIfEmpty(a, &workspace, cx.workspace);
            } else if (cx.logged_in) {
                try addUniqueLower(a, &key_providers, &seen, "openai");
            }
        }
    }

    for (pi_provider_env_hints) |hint| {
        if (getEnvTrimmed(&env, hint.env_key) != null) {
            try addUniqueLower(a, &key_providers, &seen, hint.provider);
        }
    }

    const total = oauth_providers.items.len + key_providers.items.len;
    if (total == 0) {
        return .{ .account = .{
            .logged_in = false,
            .auth_method = try a.dupe(u8, "pi"),
        } };
    }

    const strLess = struct {
        fn lt(_: void, x: []u8, y: []u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt;
    std.mem.sort([]u8, oauth_providers.items, {}, strLess);
    std.mem.sort([]u8, key_providers.items, {}, strLess);

    var acc: AccountInfo = .{ .logged_in = true };
    errdefer acc.deinit(a);
    try setIfEmpty(a, &acc.email, email);
    try setIfEmpty(a, &acc.workspace, workspace);

    if (oauth_providers.items.len == 1 and std.mem.eql(u8, oauth_providers.items[0], "openai-codex") and key_providers.items.len == 0) {
        acc.auth_method = try a.dupe(u8, if (codex_bridged) "codex_bridge" else "openai");
        try setIfEmpty(a, &acc.plan, codex_plan);
        return .{ .account = acc };
    }
    if (oauth_providers.items.len == 0 and key_providers.items.len == 1 and std.mem.eql(u8, key_providers.items[0], "openai")) {
        acc.auth_method = try a.dupe(u8, "openai_api_key");
        acc.plan = try a.dupe(u8, "OpenAI");
        return .{ .account = acc };
    }
    if (codex_bridged and codex_plan.len > 0) {
        acc.auth_method = try a.dupe(u8, "codex_bridge");
        acc.plan = try a.dupe(u8, codex_plan);
        return .{ .account = acc };
    }

    const method = if (oauth_providers.items.len > 0 and key_providers.items.len > 0)
        "oauth+api_key"
    else if (oauth_providers.items.len > 0)
        "oauth"
    else
        "api_key";
    acc.auth_method = try a.dupe(u8, method);

    var plan_buf: std.ArrayList(u8) = .empty;
    defer plan_buf.deinit(a);
    var shown: usize = 0;
    for ([_][]const []u8{ oauth_providers.items, key_providers.items }) |group| {
        for (group) |prov| {
            if (shown < 3) {
                if (shown > 0) try plan_buf.appendSlice(a, ", ");
                try plan_buf.appendSlice(a, formatPiProviderDisplayName(prov));
            }
            shown += 1;
        }
    }
    if (shown > 3) {
        const extra = try std.fmt.allocPrint(a, " +{d}", .{shown - 3});
        defer a.free(extra);
        try plan_buf.appendSlice(a, extra);
    }
    acc.plan = try plan_buf.toOwnedSlice(a);
    return .{ .account = acc };
}

// ── 5. DimAgent Auth ─────────────────────────────────────────────────────────

pub fn parseDimAuthJsonAlloc(a: Allocator, raw: []const u8) !?AccountInfo {
    const parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const root = parsed.value.object;

    // Preferred native Dim OAuth (`nextApiOauth`), then `openaiCodex`, then any other OAuth entry.
    const preferred = [_]struct { key: []const u8, plan: []const u8 }{
        .{ .key = "nextApiOauth", .plan = "Dim OAuth" },
        .{ .key = "openaiCodex", .plan = "OpenAI ChatGPT" },
    };
    for (preferred) |pref| {
        if (root.get(pref.key)) |v| if (v == .object) {
            if (try extractDimOAuthEntryAlloc(a, v.object, pref.plan)) |acc| return acc;
        };
    }
    var it = root.iterator();
    while (it.next()) |kv| {
        if (std.mem.eql(u8, kv.key_ptr.*, "dimAccountState")) continue;
        if (kv.value_ptr.* != .object) continue;
        if (try extractDimOAuthEntryAlloc(a, kv.value_ptr.object, kv.key_ptr.*)) |acc| return acc;
    }
    if (root.get("dimAccountState")) |v| if (v == .object) {
        const st = if (v.object.get("state")) |sv| (if (sv == .string) sv.string else "") else "";
        if (std.ascii.eqlIgnoreCase(st, "authenticated")) {
            var acc: AccountInfo = .{
                .logged_in = true,
                .auth_method = try a.dupe(u8, "oauth"),
                .plan = try a.dupe(u8, "Dim OAuth"),
            };
            errdefer acc.deinit(a);
            if (v.object.get("identity")) |iv| if (iv == .object) {
                if (iv.object.get("subject")) |sub| if (sub == .string) {
                    try setIfEmpty(a, &acc.workspace, sub.string);
                };
            };
            return acc;
        }
    };
    return null;
}

fn extractDimOAuthEntryAlloc(a: Allocator, obj: std.json.ObjectMap, plan_name: []const u8) !?AccountInfo {
    const ctype = if (obj.get("type")) |v| (if (v == .string) v.string else "") else "";
    if (!std.ascii.eqlIgnoreCase(ctype, "oauth")) return null;
    const access = if (obj.get("access")) |v| (if (v == .string) std.mem.trim(u8, v.string, " \t\r\n") else "") else "";
    const refresh = if (obj.get("refresh")) |v| (if (v == .string) std.mem.trim(u8, v.string, " \t\r\n") else "") else "";
    if (access.len == 0 and refresh.len == 0) return null;

    var acc: AccountInfo = .{
        .logged_in = true,
        .auth_method = try a.dupe(u8, "oauth"),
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
    return acc;
}

fn probeDimStatusAlloc(
    a: Allocator,
    _: []const u8,
    base_env: *const std.process.Environ.Map,
    settings: ?std.json.Value,
    data_dir: []const u8,
    _: bool,
) !StatusProbeResult {
    var env = try buildRuntimeEnvAlloc(a, base_env, settings, "dim", &.{});
    defer env.deinit();

    // Read DimAgent's `auth.json` directly instead of invoking `dima account`,
    // which would auto-spawn a detached `dimcode-server` daemon holding stdout pipes open.
    const product_home: ?[]u8 = if (getEnvTrimmed(&env, "DIMCODE_HOME")) |h|
        try a.dupe(u8, h)
    else if (data_dir.len > 0 and !std.mem.eql(u8, data_dir, ":memory:"))
        try std.fs.path.join(a, &.{ data_dir, "runtime-profiles", "dim", "home" })
    else
        null;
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
        } };
    }
    return .{ .account = .{ .logged_in = false } };
}

// ── Public dispatcher ────────────────────────────────────────────────────────

pub fn probeRuntimeStatusAlloc(
    a: Allocator,
    runtime_id: []const u8,
    cli_path: []const u8,
    base_env: *const std.process.Environ.Map,
    settings: ?std.json.Value,
    data_dir: []const u8,
    timeout_ms: i64,
    allow_cli: bool,
) !StatusProbeResult {
    if (std.mem.eql(u8, runtime_id, "codex")) {
        var env = try buildRuntimeEnvAlloc(a, base_env, settings, "codex", &.{});
        defer env.deinit();
        return probeCodexStatusAlloc(a, cli_path, &env, allow_cli);
    }
    if (std.mem.eql(u8, runtime_id, "claude")) {
        return probeClaudeStatusAlloc(a, cli_path, base_env, settings, allow_cli);
    }
    if (std.mem.eql(u8, runtime_id, "agy")) {
        return probeAgyStatusAlloc(a, cli_path, base_env, settings, data_dir, timeout_ms, allow_cli);
    }
    if (std.mem.eql(u8, runtime_id, "pi")) {
        return probePiStatusAlloc(a, base_env, settings);
    }
    if (std.mem.eql(u8, runtime_id, "dim")) {
        return probeDimStatusAlloc(a, cli_path, base_env, settings, data_dir, allow_cli);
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

test "Pi bridges Codex local auth when bridge_codex_to_pi is enabled" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".codex");
    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(home);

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

    var res = try probePiStatusAlloc(a, &env, null);
    defer res.deinit(a);
    try testing.expect(res.account != null);
    try testing.expect(res.account.?.logged_in);
    try testing.expectEqualStrings("codex_bridge", res.account.?.auth_method);
    try testing.expectEqualStrings("bridge@example.com", res.account.?.email);
    try testing.expectEqualStrings("Pro", res.account.?.plan);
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
