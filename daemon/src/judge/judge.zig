//! System-1 Judgment HTTP Client (TypeSafe AI Jev / OpenJev / `mude-1.0` `/v1/systemone`).
//!
//! Resolves configured `api = "jev"` providers from `settings.json` together with the
//! opt-in `settings.jev` switches (`dag_judge_enabled`, `handoff_prune_enabled`,
//! `bot_approval_enabled`). Every automated consumer requires BOTH an enabled Jev
//! provider AND its explicit opt-in switch to be enabled.
const std = @import("std");
const http = @import("../net/http.zig");
const catalog = @import("../providers/catalog.zig");
const Allocator = std.mem.Allocator;

pub const default_port: u16 = 8790;
pub const default_timeout_ms: u32 = 15_000;

pub const ResolvedProvider = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    endpoint: []const u8 = "",
    api_key: []const u8 = "",
    model: []const u8 = "",
    headers: []const http.HeaderKV = &.{},
};

pub const Config = struct {
    provider: ?ResolvedProvider = null,
    dag_judge_enabled: bool = false,
    handoff_prune_enabled: bool = false,
    bot_approval_enabled: bool = false,

    pub fn isConfigured(self: Config) bool {
        return self.provider != null;
    }

    pub fn canUseForDag(self: Config) bool {
        return self.provider != null and self.dag_judge_enabled;
    }

    pub fn canUseForHandoff(self: Config) bool {
        return self.provider != null and self.handoff_prune_enabled;
    }

    pub fn canUseForBotApproval(self: Config) bool {
        return self.provider != null and self.bot_approval_enabled;
    }
};

pub const Answer = struct {
    type: []const u8 = "",
    choice: []const u8 = "",
    noul: ?f64 = null,
    score: ?f64 = null,
    confidence: f64 = 0,
    probabilities: std.StringHashMapUnmanaged(f64) = .empty,
};

pub const Response = struct {
    model: []const u8 = "",
    answers: std.StringHashMapUnmanaged(Answer) = .empty,
    input_tokens: i64 = 0,
    output_tokens: i64 = 0,
    latency_ms: i64 = 0,

    /// Only an explicit probability may authorize an action.
    pub fn probability(self: *const Response, key: []const u8) ?f64 {
        const answer = self.answers.get(key) orelse return null;
        if (answer.type.len != 0 and !std.mem.eql(u8, answer.type, "noul")) return null;
        const p = answer.noul orelse return null;
        return if (p >= 0 and p <= 1) p else null;
    }
};

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

const jsonStr = @import("shared").fields.trimmedString;

fn jsonBool(obj: std.json.ObjectMap, key: []const u8, default: bool) bool {
    const v = obj.get(key) orelse return default;
    return if (v == .bool) v.bool else default;
}

fn jsonFloat(v: ?std.json.Value) ?f64 {
    const x = v orelse return null;
    return switch (x) {
        .float => |f| if (std.math.isFinite(f)) f else null,
        .integer => |i| @floatFromInt(i),
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

fn jsonInt(obj: std.json.ObjectMap, key: []const u8) i64 {
    const v = obj.get(key) orelse return 0;
    return switch (v) {
        .integer => |i| i,
        .float => |f| if (std.math.isFinite(f) and f >= 0 and f < 1e15) @intFromFloat(f) else 0,
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch 0,
        else => 0,
    };
}

fn stripProviderPrefix(provider_id: []const u8, model_id: []const u8) []const u8 {
    const m = trim(model_id);
    if (provider_id.len > 0 and m.len > provider_id.len + 1 and
        std.ascii.startsWithIgnoreCase(m, provider_id) and m[provider_id.len] == '/')
    {
        return trim(m[provider_id.len + 1 ..]);
    }
    return m;
}

fn firstEnabledModel(prov_obj: std.json.ObjectMap) []const u8 {
    const mv = prov_obj.get("models") orelse return "";
    if (mv != .array) return "";
    for (mv.array.items) |it| {
        if (it != .object) continue;
        if (!jsonBool(it.object, "enabled", true)) continue;
        const mid = jsonStr(it.object, "id");
        if (mid.len > 0) return mid;
    }
    return "";
}

fn buildProvider(ar: Allocator, obj: std.json.ObjectMap, preferred_model: []const u8) ?ResolvedProvider {
    const base_raw = jsonStr(obj, "base_url");
    if (base_raw.len == 0) return null;
    const u = catalog.Url.parse(base_raw) orelse return null;
    const root_path = catalog.jevRoot(u.path);
    const endpoint = std.fmt.allocPrint(ar, "{s}{s}/v1/systemone", .{ u.origin, root_path }) catch return null;
    const id = jsonStr(obj, "id");
    const name = jsonStr(obj, "name");
    const key = catalog.resolveKeyRefAlloc(ar, jsonStr(obj, "api_key")) catch return null;

    var hdrs: std.ArrayList(http.HeaderKV) = .empty;
    if (obj.get("headers")) |hv| if (hv == .object) {
        var it = hv.object.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.* != .string) continue;
            const hk = trim(kv.key_ptr.*);
            const hval = trim(kv.value_ptr.string);
            if (hk.len == 0 or hval.len == 0) continue;
            hdrs.append(ar, .{ .name = hk, .value = hval }) catch return null;
        }
    };

    const pref = stripProviderPrefix(id, preferred_model);
    const fallback_model = firstEnabledModel(obj);
    const default_model = if (std.ascii.eqlIgnoreCase(u.host, "127.0.0.1") or std.ascii.eqlIgnoreCase(u.host, "localhost"))
        "mude-1.0"
    else
        "jev-latest";
    const model = if (pref.len > 0) pref else if (fallback_model.len > 0) fallback_model else default_model;

    return .{
        .id = id,
        .name = if (name.len > 0) name else id,
        .endpoint = endpoint,
        .api_key = key,
        .model = model,
        .headers = hdrs.items,
    };
}

/// Resolve the active Jev provider and opt-in feature flags from daemon `settings_json`.
/// All returned slices live in `ar`.
pub fn resolveConfig(ar: Allocator, settings_json: []const u8) Config {
    return resolveForModel(ar, settings_json, "");
}

/// A named provider is an endpoint constraint. Only unqualified requests
/// without a configured provider may select the first available Jev endpoint.
pub fn resolveForModel(ar: Allocator, settings_json: []const u8, model_override: []const u8) Config {
    const trimmed = trim(settings_json);
    if (trimmed.len < 2 or trimmed[0] != '{') return .{};
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, ar, trimmed, .{ .allocate = .alloc_always }) catch return .{};
    if (parsed != .object) return .{};
    const root = if (parsed.object.get("settings")) |s| (if (s == .object) s.object else parsed.object) else parsed.object;

    var cfg: Config = .{};
    var preferred_provider: []const u8 = "";
    var preferred_model: []const u8 = "";
    if (root.get("jev")) |jv| if (jv == .object) {
        preferred_provider = jsonStr(jv.object, "provider_id");
        preferred_model = jsonStr(jv.object, "model");
        cfg.dag_judge_enabled = jsonBool(jv.object, "dag_judge_enabled", false);
        cfg.handoff_prune_enabled = jsonBool(jv.object, "handoff_prune_enabled", false);
        cfg.bot_approval_enabled = jsonBool(jv.object, "bot_approval_enabled", false);
    };

    const model = trim(model_override);
    if (std.mem.indexOfScalar(u8, model, '/')) |slash| {
        preferred_provider = trim(model[0..slash]);
        preferred_model = trim(model[slash + 1 ..]);
        if (preferred_provider.len == 0 or preferred_model.len == 0) return cfg;
    } else if (model.len != 0) {
        preferred_model = model;
    }
    const mp = root.get("model_providers") orelse return cfg;
    if (mp != .array) return cfg;

    for (mp.array.items) |it| {
        if (it != .object) continue;
        if (!jsonBool(it.object, "enabled", false)) continue;
        if (catalog.normalizeApi(jsonStr(it.object, "api")) != .jev) continue;
        if (catalog.Url.parse(jsonStr(it.object, "base_url")) == null) continue;
        if (preferred_provider.len != 0 and !std.ascii.eqlIgnoreCase(jsonStr(it.object, "id"), preferred_provider)) continue;
        cfg.provider = buildProvider(ar, it.object, preferred_model);
        break;
    }
    return cfg;
}

const nowMs = @import("shared").time.awakeMs;

/// Execute a raw `POST /v1/systemone` call against `prov`, attaching Bearer auth and custom headers.
pub fn postSystemOneAlloc(ar: Allocator, prov: ResolvedProvider, payload_json: []const u8, timeout_ms: u32) ![]u8 {
    return postSystemOneWithCancelAlloc(ar, prov, payload_json, timeout_ms, null);
}

pub fn postSystemOneWithCancelAlloc(
    ar: Allocator,
    prov: ResolvedProvider,
    payload_json: []const u8,
    timeout_ms: u32,
    cancel: ?*const std.atomic.Value(bool),
) ![]u8 {
    var headers: std.ArrayList(http.HeaderKV) = .empty;
    try headers.append(ar, .{ .name = "Accept", .value = "application/json" });
    try headers.append(ar, .{ .name = "Content-Type", .value = "application/json" });
    if (prov.api_key.len > 0) {
        const auth = try std.fmt.allocPrint(ar, "Bearer {s}", .{prov.api_key});
        try headers.append(ar, .{ .name = "Authorization", .value = auth });
    }
    for (prov.headers) |h| {
        var i: usize = 0;
        while (i < headers.items.len) {
            if (std.ascii.eqlIgnoreCase(headers.items[i].name, h.name)) _ = headers.orderedRemove(i) else i += 1;
        }
        try headers.append(ar, h);
    }
    const resp = try http.fetch(ar, .{
        .method = "POST",
        .url = prov.endpoint,
        .headers = headers.items,
        .body = payload_json,
        .timeout_ms = if (timeout_ms > 0) timeout_ms else default_timeout_ms,
        .cancel = cancel,
    });
    if (resp.status < 200 or resp.status >= 300) return error.JudgeFailed;
    return ar.dupe(u8, resp.body);
}

/// Parse a System One `/v1/systemone` response JSON into typed `Response`.
pub fn parseResponse(ar: Allocator, raw_json: []const u8, latency_ms: i64) !Response {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, ar, raw_json, .{ .allocate = .alloc_always }) catch return error.InvalidJudgeResponse;
    if (parsed != .object) return error.InvalidJudgeResponse;
    var out: Response = .{
        .model = jsonStr(parsed.object, "model"),
        .latency_ms = latency_ms,
    };
    if (parsed.object.get("usage")) |uv| if (uv == .object) {
        out.input_tokens = jsonInt(uv.object, "input_tokens");
        out.output_tokens = jsonInt(uv.object, "output_tokens");
    };
    const av = parsed.object.get("answers") orelse return error.InvalidJudgeResponse;
    if (av != .object) return error.InvalidJudgeResponse;
    var it = av.object.iterator();
    while (it.next()) |kv| {
        if (kv.value_ptr.* != .object) continue;
        const ao = kv.value_ptr.object;
        var ans: Answer = .{
            .type = jsonStr(ao, "type"),
            .choice = jsonStr(ao, "choice"),
            .noul = jsonFloat(ao.get("noul")),
            .score = jsonFloat(ao.get("score")),
            .confidence = jsonFloat(ao.get("confidence")) orelse 0,
        };
        if (ao.get("probabilities")) |pv| if (pv == .object) {
            var pit = pv.object.iterator();
            while (pit.next()) |pkv| {
                if (jsonFloat(pkv.value_ptr.*)) |prob| {
                    try ans.probabilities.put(ar, pkv.key_ptr.*, prob);
                }
            }
        };
        if (ans.confidence == 0 and ans.choice.len > 0) {
            if (ans.probabilities.get(ans.choice)) |prob| ans.confidence = prob;
        }
        try out.answers.put(ar, kv.key_ptr.*, ans);
    }
    return out;
}

/// Send a System One payload to `prov` and return the parsed structured `Response`.
pub fn decide(ar: Allocator, prov: ResolvedProvider, payload_json: []const u8, timeout_ms: u32) !Response {
    return decideWithCancel(ar, prov, payload_json, timeout_ms, null);
}

pub fn decideWithCancel(
    ar: Allocator,
    prov: ResolvedProvider,
    payload_json: []const u8,
    timeout_ms: u32,
    cancel: ?*const std.atomic.Value(bool),
) !Response {
    const started = nowMs();
    const raw = try postSystemOneWithCancelAlloc(ar, prov, payload_json, timeout_ms, cancel);
    return parseResponse(ar, raw, @max(1, nowMs() - started));
}

pub fn evaluateJsonAlloc(a: Allocator, base_url: []const u8, payload_json: []const u8) ![]u8 {
    const base_raw = if (base_url.len > 0) trim(base_url) else "http://127.0.0.1:8790";
    const url = blk: {
        if (catalog.Url.parse(base_raw)) |u| {
            break :blk try std.fmt.allocPrint(a, "{s}{s}/v1/systemone", .{ u.origin, catalog.jevRoot(u.path) });
        }
        break :blk try std.fmt.allocPrint(a, "{s}/v1/systemone", .{std.mem.trimEnd(u8, base_raw, "/")});
    };
    defer a.free(url);
    const resp = try http.fetch(a, .{
        .method = "POST",
        .url = url,
        .headers = &.{.{ .name = "Content-Type", .value = "application/json" }},
        .body = payload_json,
        .timeout_ms = 60_000,
    });
    defer resp.deinit(a);
    if (resp.status < 200 or resp.status >= 300) return error.JudgeFailed;
    return a.dupe(u8, resp.body);
}

/// Used by `judge.eval`: uses the configured Jev provider (with API key + headers) when
/// `base_url` is omitted, otherwise falls back to direct `evaluateJsonAlloc`.
pub fn evaluateWithSettingsAlloc(a: Allocator, settings_json: []const u8, base_url: []const u8, payload_json: []const u8) ![]u8 {
    if (trim(base_url).len == 0 and settings_json.len > 0) {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const ar = arena.allocator();
        const cfg = resolveConfig(ar, settings_json);
        if (cfg.provider) |prov| {
            const raw = try postSystemOneAlloc(ar, prov, payload_json, 60_000);
            return a.dupe(u8, raw);
        }
    }
    return evaluateJsonAlloc(a, base_url, payload_json);
}

test "resolveConfig enforces configured Jev provider gate and parses URL, auth, and opt-in switches" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    // 1. Even if all switches are true, no enabled Jev provider means every capability stays gated off.
    const no_prov = resolveConfig(ar,
        \\{"settings":{"jev":{"dag_judge_enabled":true,"handoff_prune_enabled":true,"bot_approval_enabled":true},"model_providers":[
        \\  {"id":"openai","api":"openai-responses","base_url":"https://api.openai.com/v1","enabled":true},
        \\  {"id":"typesafe-jev","api":"jev","base_url":"https://api.typesafe.ai","enabled":false}
        \\]}}
    );
    try t.expect(!no_prov.isConfigured());
    try t.expect(!no_prov.canUseForDag());
    try t.expect(!no_prov.canUseForHandoff());
    try t.expect(!no_prov.canUseForBotApproval());

    // 2. Enabled Jev provider with switches off (default): configured, but every opt-in switch stays off.
    const default_off = resolveConfig(ar,
        \\{"settings":{"model_providers":[
        \\  {"id":"typesafe-jev","name":"TypeSafe AI (Jev)","api":"jev","base_url":"https://api.typesafe.ai/v1/systemone/","api_key":"jv_live_123","headers":{"TypeSafe-Danger-Zone-Long-Context":"true"},"enabled":true,"models":[{"id":"jev-1.16.0","enabled":true}]}
        \\]}}
    );
    try t.expect(default_off.isConfigured());
    try t.expect(!default_off.canUseForDag());
    try t.expect(!default_off.canUseForHandoff());
    try t.expect(!default_off.canUseForBotApproval());
    try t.expectEqualStrings("https://api.typesafe.ai/v1/systemone", default_off.provider.?.endpoint);
    try t.expectEqualStrings("jv_live_123", default_off.provider.?.api_key);
    try t.expectEqualStrings("jev-1.16.0", default_off.provider.?.model);
    try t.expectEqual(@as(usize, 1), default_off.provider.?.headers.len);

    // 3. Enabled Jev provider + explicit switches enabled + provider/model override.
    const enabled = resolveConfig(ar,
        \\{"settings":{"jev":{"provider_id":"openjev","model":"openjev-9b","dag_judge_enabled":true,"handoff_prune_enabled":true,"bot_approval_enabled":false},"model_providers":[
        \\  {"id":"typesafe-jev","api":"jev","base_url":"https://api.typesafe.ai","enabled":true},
        \\  {"id":"openjev","api":"jev","base_url":"http://127.0.0.1:8790","enabled":true,"models":[{"id":"mude-1.0","enabled":true},{"id":"openjev-9b","enabled":true}]}
        \\]}}
    );
    try t.expect(enabled.canUseForDag());
    try t.expect(enabled.canUseForHandoff());
    try t.expect(!enabled.canUseForBotApproval());
    try t.expectEqualStrings("openjev", enabled.provider.?.id);
    try t.expectEqualStrings("http://127.0.0.1:8790/v1/systemone", enabled.provider.?.endpoint);
    try t.expectEqualStrings("openjev-9b", enabled.provider.?.model);
}

test "explicit Jev endpoints cannot fall back to another provider" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const settings =
        \\{"jev":{"provider_id":"local","dag_judge_enabled":true},"model_providers":[
        \\ {"id":"local","api":"jev","base_url":"http://localhost:8790","enabled":true},
        \\ {"id":"off","api":"jev","base_url":"https://disabled.invalid","enabled":false},
        \\ {"id":"bad","api":"jev","base_url":"","enabled":true},
        \\ {"id":"other","api":"jev","base_url":"https://other.invalid","enabled":true}]}
    ;
    for ([_][]const u8{ "missing/m", "off/m", "bad/m", "local/", "/m" }) |name| {
        try std.testing.expect(!resolveForModel(ar, settings, name).canUseForDag());
    }
    const selected = resolveForModel(ar, settings, "other/m").provider.?;
    try std.testing.expectEqualStrings("other", selected.id);
    try std.testing.expectEqualStrings("m", selected.model);
    try std.testing.expectEqualStrings("local", resolveForModel(ar, settings, "m").provider.?.id);
}

test "partial Jev approvals never imply zero risk" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const resp = try parseResponse(arena.allocator(),
        \\{"answers":{"decision":{"choice":"acceptForSession","confidence":0.98},
        \\ "wrong":{"type":"choice","noul":0},"invalid":{"noul":-1},"safe":{"type":"noul","noul":0}}}
    , 0);
    for ([_][]const u8{ "is_dangerous", "decision", "wrong", "invalid" }) |key| {
        try std.testing.expect(resp.probability(key) == null);
    }
    try std.testing.expectEqual(@as(f64, 0), resp.probability("safe").?);
}

test "parseResponse decodes choice, noul, probabilities, confidence, and usage" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    const resp = try parseResponse(ar,
        \\{"model":"jev-1.16.0","answers":{
        \\  "risk":{"type":"noul","noul":0.12},
        \\  "route":{"type":"choice","choice":"accepted","probabilities":{"accepted":0.94,"retry":0.06},"confidence":0.94}
        \\},"usage":{"input_tokens":128,"output_tokens":0}}
    , 27);
    try t.expectEqualStrings("jev-1.16.0", resp.model);
    try t.expectEqual(@as(i64, 128), resp.input_tokens);
    try t.expectEqual(@as(i64, 27), resp.latency_ms);
    const risk = resp.answers.get("risk").?;
    try t.expectApproxEqAbs(@as(f64, 0.12), risk.noul.?, 0.0001);
    const route = resp.answers.get("route").?;
    try t.expectEqualStrings("accepted", route.choice);
    try t.expectApproxEqAbs(@as(f64, 0.94), route.confidence, 0.0001);
}
