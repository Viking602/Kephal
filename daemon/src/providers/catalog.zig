//! Provider model catalogs for providers.fetch_models and providers.test_connection.
//! Port of Go FetchProviderModels, TestProviderConnection and parseFetchedModels
//! (internal/app/model_providers.go, adcd38f). The functions only read remote
//! catalogs; they never change settings.
const std = @import("std");
const shared = @import("shared");
const http = @import("../net/http.zig");
const Allocator = std.mem.Allocator;

pub const user_agent = "Kephal/1.0";
pub const request_timeout_ms: u32 = 12_000;
const max_body_bytes: usize = 4 << 20;
const max_pages: usize = 50;

pub const Api = enum { openai_responses, openai_completions, google, anthropic, magpie, multi, jev };

fn anyEql(s: []const u8, opts: []const []const u8) bool {
    for (opts) |o| if (std.mem.eql(u8, s, o)) return true;
    return false;
}

pub fn normalizeApi(raw: []const u8) Api {
    var buf: [64]u8 = undefined;
    const t = std.mem.trim(u8, raw, " \t\r\n");
    if (t.len > buf.len) return .openai_completions;
    const low = buf[0..t.len];
    std.ascii.lowerString(low, t);
    if (anyEql(low, &.{ "openai-responses", "responses" })) return .openai_responses;
    if (anyEql(low, &.{ "google", "gemini", "google-generative-ai" })) return .google;
    if (anyEql(low, &.{ "anthropic", "anthropic-messages", "claude" })) return .anthropic;
    if (anyEql(low, &.{ "magpie", "magpie-gateway" })) return .magpie;
    if (anyEql(low, &.{ "multi", "multi-protocol", "opencode-go", "opencode_go", "opencode" })) return .multi;
    if (anyEql(low, &.{ "jev", "systemone", "jev-systemone", "typesafe-jev" })) return .jev;
    return .openai_completions;
}

/// True when a provider is a Magpie gateway provider: either explicitly configured
/// as a `magpie` / `magpie-*` provider under the standard `multi` protocol, or a
/// legacy saved config with `api = "magpie"`.
pub fn isMagpieProvider(id: []const u8, api_raw: []const u8) bool {
    const api = normalizeApi(api_raw);
    if (api == .magpie) return true;
    if (api != .multi) return false;
    const t = std.mem.trim(u8, id, " \t\r\n");
    return std.ascii.eqlIgnoreCase(t, "magpie") or std.ascii.startsWithIgnoreCase(t, "magpie-");
}

// ── URL helpers ─────────────────────────────────────────────────────────────

/// A split http(s) URL. All slices point into the input.
pub const Url = struct {
    scheme: []const u8,
    /// "scheme://host[:port]"
    origin: []const u8,
    /// Host without the port.
    host: []const u8,
    /// Path without query and fragment; "" or starts with "/".
    path: []const u8,

    pub fn parse(raw: []const u8) ?Url {
        const s = std.mem.trim(u8, raw, " \t\r\n");
        const sep = std.mem.indexOf(u8, s, "://") orelse return null;
        const scheme = s[0..sep];
        if (!std.ascii.eqlIgnoreCase(scheme, "http") and !std.ascii.eqlIgnoreCase(scheme, "https")) return null;
        const rest = s[sep + 3 ..];
        const auth_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
        var authority = rest[0..auth_end];
        if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| authority = authority[at + 1 ..];
        if (authority.len == 0) return null;
        var host = authority;
        if (host[0] == '[') {
            const close = std.mem.indexOfScalar(u8, host, ']') orelse return null;
            host = host[1..close];
        } else if (std.mem.lastIndexOfScalar(u8, host, ':')) |colon| host = host[0..colon];
        if (host.len == 0) return null;
        const after = rest[auth_end..];
        const path_end = std.mem.indexOfAny(u8, after, "?#") orelse after.len;
        return .{
            .scheme = scheme,
            .origin = s[0 .. sep + 3 + auth_end],
            .host = host,
            .path = after[0..path_end],
        };
    }
};

fn trimSlashes(s: []const u8) []const u8 {
    return std.mem.trimEnd(u8, s, "/");
}

fn endsWithFold(s: []const u8, suffix: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(s, suffix);
}

fn hostIs(host: []const u8, name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(host, name);
}

fn hostUnder(host: []const u8, domain: []const u8) bool {
    if (hostIs(host, domain)) return true;
    return host.len > domain.len + 1 and host[host.len - domain.len - 1] == '.' and endsWithFold(host, domain);
}

/// Go domain.NormalizeAnthropicSDKBaseURL: strip "/v1/messages", "/messages" or "/v1".
pub fn anthropicSdkRoot(path: []const u8) []const u8 {
    const p = trimSlashes(path);
    for ([_][]const u8{ "/v1/messages", "/messages", "/v1" }) |suf| {
        if (endsWithFold(p, suf)) return trimSlashes(p[0 .. p.len - suf.len]);
    }
    return p;
}

/// Go domain.MagpieBaseRootURL: strip a trailing "/v1beta" or "/v1".
pub fn magpieRoot(raw: []const u8) []const u8 {
    const p = trimSlashes(std.mem.trim(u8, raw, " \t\r\n"));
    for ([_][]const u8{ "/v1beta", "/v1" }) |suf| {
        if (endsWithFold(p, suf)) return trimSlashes(p[0 .. p.len - suf.len]);
    }
    return p;
}

/// Strip System One endpoint suffixes (`/v1/systemone`, `/systemone`, `/v1/decisions`,
/// `/decisions`, `/v1/models`, `/models`, `/v1`) to obtain the canonical Jev root path/URL.
pub fn jevRoot(raw: []const u8) []const u8 {
    const p = trimSlashes(std.mem.trim(u8, raw, " \t\r\n"));
    for ([_][]const u8{
        "/v1/systemone",
        "/systemone",
        "/v1/decisions",
        "/decisions",
        "/v1/models",
        "/models",
        "/v1",
    }) |suf| {
        if (endsWithFold(p, suf)) return trimSlashes(p[0 .. p.len - suf.len]);
    }
    return p;
}

pub fn isOpenCodeGoPath(path: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(path, "/inference/go") or std.ascii.startsWithIgnoreCase(path, "/zen/go");
}

pub fn isOpenCodeHost(host: []const u8) bool {
    return hostUnder(host, "opencode.ai");
}

/// Usage queries keep the legacy path for failover. Model discovery and
/// routing also map the legacy Go path to the current endpoint.
pub fn stripOpenCodeGoSuffixes(raw: []const u8) []const u8 {
    var u = trimSlashes(std.mem.trim(u8, raw, " \t\r\n"));
    while (true) {
        for ([_][]const u8{
            "/openai/v1/chat/completions", "/openai/v1/responses", "/openai/v1/models",    "/openai/v1",    "/openai",
            "/anthropic/v1/messages",      "/anthropic/v1/models", "/anthropic/v1",        "/anthropic",    "/google/v1beta/models",
            "/google/v1beta",              "/google",              "/v1/chat/completions", "/v1/responses", "/v1/messages",
            "/v1/models",                  "/google/v1",           "/v1/usage",            "/v1beta",       "/v1",
        }) |suf| {
            if (endsWithFold(u, suf)) {
                u = trimSlashes(u[0 .. u.len - suf.len]);
                break;
            }
        } else return u;
    }
}

pub fn openCodeGoRootAlloc(a: Allocator, raw: []const u8) ![]u8 {
    const u = stripOpenCodeGoSuffixes(raw);
    if (endsWithFold(u, "/zen/go")) return std.fmt.allocPrint(a, "{s}/inference/go", .{u[0 .. u.len - "/zen/go".len]});
    return a.dupe(u8, u);
}

const MultiPaths = struct {
    completions: []const u8,
    anthropic: []const u8,
    dim: bool = true,
};

/// Paths relative to the origin, shared by model discovery and routing.
pub fn multiPaths(u: Url) ?MultiPaths {
    const h = u.host;
    if (hostIs(h, "api.deepseek.com") or hostIs(h, "api.minimaxi.com") or hostIs(h, "api.minimax.io"))
        return .{ .completions = "/v1", .anthropic = "/anthropic" };
    if (hostIs(h, "api.siliconflow.cn") or hostIs(h, "api.siliconflow.com"))
        return .{ .completions = "/v1", .anthropic = "" };
    if (hostIs(h, "openrouter.ai") or hostIs(h, "www.openrouter.ai"))
        return .{ .completions = "/api/v1", .anthropic = "/api" };
    if (hostIs(h, "open.bigmodel.cn") or hostIs(h, "api.z.ai")) {
        const coding = std.ascii.findIgnoreCase(u.path, "/coding") != null;
        return .{ .completions = if (coding) "/api/coding/paas/v4" else "/api/paas/v4", .anthropic = "/api/anthropic" };
    }
    if ((hostIs(h, "api.kimi.com") or hostIs(h, "api.kimi.ai")) and std.ascii.findIgnoreCase(u.path, "/coding") != null)
        return .{ .completions = "/coding/v1", .anthropic = "/coding" };
    if (hostUnder(h, "dashscope.aliyuncs.com") or hostUnder(h, "maas.aliyuncs.com"))
        return .{ .completions = "/compatible-mode/v1", .anthropic = "/apps/anthropic", .dim = false };
    return null;
}

pub fn multiRoot(path: []const u8) []const u8 {
    const root = magpieRoot(path);
    return if (endsWithFold(root, "/anthropic")) trimSlashes(root[0 .. root.len - "/anthropic".len]) else root;
}

fn multiOpenAiBaseAlloc(a: Allocator, u: Url) ![]u8 {
    if (multiPaths(u)) |paths| return std.mem.concat(a, u8, &.{ u.origin, paths.completions });
    return std.fmt.allocPrint(a, "{s}{s}/v1", .{ u.origin, multiRoot(u.path) });
}

/// Resolves an environment reference ($NAME, braced $NAME, or env:NAME) to its
/// value. Any other text is the literal key.
pub fn resolveKeyRefAlloc(a: Allocator, raw: []const u8) ![]u8 {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    var name: ?[]const u8 = null;
    if (std.mem.startsWith(u8, s, "$")) name = std.mem.trim(u8, s[1..], "{}");
    if (std.ascii.startsWithIgnoreCase(s, "env:")) name = std.mem.trim(u8, s[4..], " \t");
    const n = name orelse return a.dupe(u8, s);
    if (n.len == 0 or n.len > 255) return a.dupe(u8, "");
    var buf: [256]u8 = undefined;
    @memcpy(buf[0..n.len], n);
    buf[n.len] = 0;
    const v = std.c.getenv(@ptrCast(&buf)) orelse return a.dupe(u8, "");
    return a.dupe(u8, std.mem.trim(u8, std.mem.span(v), " \t\r\n"));
}

/// Go domain.ResolveMagpieAuthToken for the Kephal client itself.
pub fn magpieToken(key: []const u8) []const u8 {
    const k = std.mem.trim(u8, key, " \t\r\n");
    if (k.len > 0 and !std.ascii.eqlIgnoreCase(k, "magpie")) return k;
    return "magpie-kephal";
}

fn appendQueryParam(a: Allocator, url: []const u8, key: []const u8, value: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, url);
    try out.append(a, if (std.mem.indexOfScalar(u8, url, '?') == null) '?' else '&');
    try out.appendSlice(a, key);
    try out.append(a, '=');
    for (value) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.' or ch == '~') {
            try out.append(a, ch);
        } else {
            try out.print(a, "%{X:0>2}", .{ch});
        }
    }
    return out.toOwnedSlice(a);
}

// ── Model inference (Go domain) ─────────────────────────────────────────────

fn containsAny(low: []const u8, kws: []const []const u8) bool {
    for (kws) |k| if (std.mem.indexOf(u8, low, k) != null) return true;
    return false;
}

pub fn inferReasoning(low: []const u8) bool {
    if (low.len == 0) return false;
    return containsAny(low, &.{
        "gpt-5",          "gpt-6",         "o1",              "o3",             "o4",         "codex",           "reasoner",
        "deepseek-r1",    "deepseek-v4",   "deepseek-flash",  "r1-",            "thinking",   "qwq",             "qwen3",
        "qwen-3",         "qwen4",         "qwen-4",          "claude-3-7",     "claude-3.7", "claude-sonnet-4", "claude-opus-4",
        "claude-haiku-4", "claude-opus-5", "claude-sonnet-5", "claude-haiku-5", "gemini-2.5", "gemini-3",        "gemini-4",
        "grok-3-mini",    "grok-4",        "glm-4.7",         "glm-5",          "kimi-k2",    "kimi-k3",         "kimi-for-coding",
        "minimax-m2",     "minimax-m1",    "minimax-m3",      "minimax-m4",     "mimo-v2",
    });
}

pub fn inferVision(low: []const u8) bool {
    if (low.len == 0) return false;
    return containsAny(low, &.{
        "gpt-4o", "gpt-4.1",  "gpt-5",   "gpt-6",         "o3",                "o4",             "codex", "claude-", "sonnet",  "opus",
        "haiku",  "gemini-",  "grok-4",  "grok-2-vision", "vision",            "-vl",            "vl-",   "pixtral", "llama-4", "llama4",
        "glm-4v", "glm-4.5v", "kimi-vl", "qvq",           "doubao-1-5-vision", "deepseek-flash",
    });
}

const deepseek_efforts = [_][]const u8{ "low", "high", "max" };
const openai_efforts = [_][]const u8{ "low", "medium", "high", "xhigh" };
const anthropic_efforts = [_][]const u8{ "low", "medium", "high", "max" };
const generic_efforts = [_][]const u8{ "low", "medium", "high" };

/// Reasoning levels for providers whose /models catalog omits effort metadata.
/// Known families keep their documented vocabulary; other reasoning-capable
/// models get the common OpenAI-compatible low/medium/high set.
pub fn inferEfforts(low: []const u8) []const []const u8 {
    if (containsAny(low, &.{"deepseek"})) return &deepseek_efforts;
    if (containsAny(low, &.{ "gpt-5", "gpt-6", "codex", "o1", "o3", "o4" })) return &openai_efforts;
    if (containsAny(low, &.{"claude"})) return &anthropic_efforts;
    return &generic_efforts;
}

pub fn inferMaxOutput(low: []const u8) i64 {
    if (containsAny(low, &.{ "gemini-2.5", "gemini-3", "gemini-4" })) return 65_536;
    if (containsAny(low, &.{ "gpt-5", "gpt-6", "codex", "o3", "o4" })) return 32_768;
    if (containsAny(low, &.{ "claude-opus-4", "claude-sonnet-4", "claude-opus-5", "claude-sonnet-5" })) return 32_768;
    if (containsAny(low, &.{ "claude-3-7", "claude-3.7", "claude-haiku-4" })) return 16_384;
    if (containsAny(low, &.{"kimi"})) return 32_768;
    if (containsAny(low, &.{ "deepseek-reasoner", "deepseek-r1", "glm-4.7", "glm-5", "minimax", "grok-4" })) return 16_384;
    if (containsAny(low, &.{ "deepseek-chat", "gpt-4o", "gpt-4.1", "qwen", "mistral", "llama" })) return 8_192;
    return 0;
}

/// Go domain.InferModelContextWindow("pi", id).
pub fn inferContextWindow(low: []const u8) i64 {
    if (std.mem.indexOf(u8, low, "[1m]") != null or std.mem.endsWith(u8, low, "-1m") or std.mem.indexOf(u8, low, "1m-context") != null) return 1_000_000;
    if (containsAny(low, &.{ "gemini", "orchestrator" })) return 1_000_000;
    if (containsAny(low, &.{"claude"}) or anyEql(low, &.{ "opus", "sonnet", "haiku", "fable" })) return 200_000;
    if (containsAny(low, &.{ "gpt-6", "gpt-5.4", "gpt-5.3" })) return 400_000;
    if (containsAny(low, &.{ "gpt-5", "codex" })) return 272_000;
    if (std.mem.startsWith(u8, low, "o1") or std.mem.startsWith(u8, low, "o3") or std.mem.startsWith(u8, low, "o4")) return 200_000;
    if (containsAny(low, &.{ "deepseek", "qwen", "kimi", "glm", "minimax" })) return 128_000;
    return 200_000;
}

fn isNonChatUtility(low: []const u8) bool {
    return containsAny(low, &.{
        "embedding",  "embed-",   "whisper",       "tts-", "dall-e", "gpt-image", "moderation", "rerank", "babbage", "davinci",
        "transcribe", "realtime", "audio-preview",
    });
}

fn isNonChatType(raw: []const u8, allow_decision: bool) bool {
    const t = std.mem.trim(u8, raw, " \t\r\n");
    if (allow_decision and (std.ascii.eqlIgnoreCase(t, "decision") or std.ascii.eqlIgnoreCase(t, "systemone"))) return false;
    for ([_][]const u8{ "embedding", "embeddings", "decision", "audio", "image", "moderation", "rerank" }) |k| {
        if (std.ascii.eqlIgnoreCase(t, k)) return true;
    }
    return false;
}

const effort_order = [_][]const u8{ "low", "medium", "high", "xhigh", "max" };

/// Valid effort levels, deduplicated, in canonical order.
fn normalizeEfforts(a: Allocator, raw: []const []const u8) ![]const []const u8 {
    var have: [effort_order.len]bool = @splat(false);
    var any = false;
    for (raw) |item| {
        const t = std.mem.trim(u8, item, " \t\r\n");
        for (effort_order, 0..) |e, i| if (std.ascii.eqlIgnoreCase(t, e)) {
            have[i] = true;
            any = true;
        };
    }
    if (!any) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (effort_order, 0..) |e, i| if (have[i]) try out.append(a, e);
    return out.toOwnedSlice(a);
}

/// "" (inherit), "default" (standard), "fast" or "ultrafast".
fn normalizeTier(raw: []const u8) []const u8 {
    const t = std.mem.trim(u8, raw, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(t, "fast") or std.ascii.eqlIgnoreCase(t, "priority")) return "fast";
    if (std.ascii.eqlIgnoreCase(t, "ultrafast")) return "ultrafast";
    if (std.ascii.eqlIgnoreCase(t, "default") or std.ascii.eqlIgnoreCase(t, "standard")) return "default";
    return "";
}

// ── Catalog entries ─────────────────────────────────────────────────────────

pub const ServiceTierOption = struct {
    tier: []const u8,
    name: []const u8,
    description: []const u8 = "",
};

/// The CustomModelEntry JSON shape (gui/src/app/protocol.zig).
pub const Entry = struct {
    id: []const u8,
    name: []const u8,
    enabled: bool = true,
    reasoning: bool = false,
    efforts: ?[]const []const u8 = null,
    service_tiers: ?[]const ServiceTierOption = null,
    default_service_tier: []const u8 = "",
    context_window: i64 = 0,
    max_tokens: i64 = 0,
    input_images: bool = false,
    tool_calling: ?bool = null,
    owned_by: []const u8 = "",
    is_group: bool = false,
    native_endpoints: ?[]const []const u8 = null,

    pub fn isRoutingGroup(e: Entry) bool {
        if (e.is_group) return true;
        if (std.ascii.startsWithIgnoreCase(e.id, "group/") or std.ascii.startsWithIgnoreCase(e.id, "auto/")) return true;
        return std.ascii.eqlIgnoreCase(std.mem.trim(u8, e.owned_by, " \t"), "group");
    }
};

const Draft = struct {
    id: []const u8,
    name: []const u8 = "",
    efforts: []const []const u8 = &.{},
    service_tiers: []const ServiceTierOption = &.{},
    default_service_tier: []const u8 = "",
    context_window: i64 = 0,
    max_tokens: i64 = 0,
    owned_by: []const u8 = "",
    is_group: bool = false,
    native_endpoints: []const []const u8 = &.{},
    reasoning: ?bool = null,
    vision: ?bool = null,
    tools: ?bool = null,
};

pub const Collector = struct {
    ar: Allocator,
    seen: std.StringHashMapUnmanaged(void) = .empty,
    all: std.ArrayList(Entry) = .empty,
    filtered: std.ArrayList(Entry) = .empty,

    fn add(self: *Collector, d: Draft) !void {
        const id = std.mem.trim(u8, d.id, " \t\r\n");
        if (id.len == 0) return;
        const low = try std.ascii.allocLowerString(self.ar, id);
        if (self.seen.contains(low)) return;
        try self.seen.put(self.ar, low, {});
        var efforts = try normalizeEfforts(self.ar, d.efforts);
        const reasoning = (d.reasoning orelse inferReasoning(low)) or efforts.len > 0;
        if (efforts.len == 0 and reasoning) efforts = try normalizeEfforts(self.ar, inferEfforts(low));
        const name = std.mem.trim(u8, d.name, " \t\r\n");
        const display_name = try shared.model_name.resolveDisplayName(self.ar, name, id);
        var e: Entry = .{
            .id = id,
            .name = if (display_name.len > 0) display_name else id,
            .context_window = if (d.context_window > 0) d.context_window else inferContextWindow(low),
            .max_tokens = if (d.max_tokens > 0) d.max_tokens else inferMaxOutput(low),
            .efforts = if (efforts.len > 0) efforts else null,
            .service_tiers = if (d.service_tiers.len > 0) d.service_tiers else null,
            .default_service_tier = d.default_service_tier,
            .reasoning = reasoning,
            .input_images = d.vision orelse inferVision(low),
            .tool_calling = d.tools,
            .owned_by = std.mem.trim(u8, d.owned_by, " \t\r\n"),
            .is_group = d.is_group,
            .native_endpoints = if (d.native_endpoints.len > 0) d.native_endpoints else null,
        };
        e.is_group = e.isRoutingGroup();
        try self.all.append(self.ar, e);
        if (!isNonChatUtility(low)) try self.filtered.append(self.ar, e);
    }
};

// JSON value helpers. A missing or wrong-typed field reads as empty.
fn obj(v: ?std.json.Value) ?std.json.ObjectMap {
    const x = v orelse return null;
    return if (x == .object) x.object else null;
}
const str = @import("shared").fields.trimmedString;
fn int(o: ?std.json.ObjectMap, key: []const u8) i64 {
    const m = o orelse return 0;
    const v = m.get(key) orelse return 0;
    return switch (v) {
        .integer => |i| i,
        .float => |f| if (f > 0 and f < 1e15) @intFromFloat(f) else 0,
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch 0,
        else => 0,
    };
}
fn boolOpt(o: ?std.json.ObjectMap, key: []const u8) ?bool {
    const m = o orelse return null;
    const v = m.get(key) orelse return null;
    return if (v == .bool) v.bool else null;
}
fn strList(ar: Allocator, o: ?std.json.ObjectMap, key: []const u8) ![]const []const u8 {
    const m = o orelse return &.{};
    const v = m.get(key) orelse return &.{};
    if (v != .array) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (v.array.items) |it| if (it == .string) {
        const t = std.mem.trim(u8, it.string, " \t\r\n");
        if (t.len > 0) try out.append(ar, t);
    };
    return out.toOwnedSlice(ar);
}

/// Reads effort level names from strings, arrays, or metadata objects such as
/// DeepSeek's {"effort":{"supported_levels":[...],"default_level":...}}.
fn appendEffortValues(ar: Allocator, out: *std.ArrayList([]const u8), v: std.json.Value) !void {
    switch (v) {
        .string => |s| {
            const t = std.mem.trim(u8, s, " \t\r\n");
            if (t.len > 0) try out.append(ar, t);
        },
        .array => |arr| for (arr.items) |it| try appendEffortValues(ar, out, it),
        .object => |o| {
            for ([_][]const u8{ "supported_levels", "levels", "efforts", "effort", "supported", "allowed_levels", "values" }) |k| {
                if (o.get(k)) |inner| try appendEffortValues(ar, out, inner);
            }
        },
        else => {},
    }
}

fn parseEfforts(ar: Allocator, m: std.json.ObjectMap, caps: ?std.json.ObjectMap) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{
        "reasoning_levels",
        "supported_reasoning_levels",
        "supported_reasoning_efforts",
        "supported_efforts",
        "reasoning_efforts",
        "efforts",
        "thinking_levels",
        "supported_thinking_levels",
        "effort",
    }) |key| {
        if (m.get(key)) |v| {
            try appendEffortValues(ar, &out, v);
            if (out.items.len > 0) break;
        }
    }
    if (out.items.len == 0) if (caps) |c| {
        for ([_][]const u8{ "reasoning", "effort", "thinking" }) |key| {
            if (c.get(key)) |v| {
                try appendEffortValues(ar, &out, v);
                if (out.items.len > 0) break;
            }
        }
    };
    return out.toOwnedSlice(ar);
}
fn containsFold(list: []const []const u8, target: []const u8) bool {
    for (list) |s| if (std.ascii.eqlIgnoreCase(s, target)) return true;
    return false;
}
fn hasImage(list: []const []const u8) bool {
    for (list) |s| if (std.ascii.eqlIgnoreCase(s, "image") or std.ascii.startsWithIgnoreCase(s, "image/")) return true;
    return false;
}

/// Go flexibleCapability: a bool, or an object with supported/enabled and effort(s).
const Capability = struct { supported: ?bool = null, efforts: []const []const u8 = &.{} };
fn capability(ar: Allocator, caps: ?std.json.ObjectMap, key: []const u8) !?Capability {
    const m = caps orelse return null;
    const v = m.get(key) orelse return null;
    switch (v) {
        .bool => |b| return .{ .supported = b },
        .object => |o| {
            var c: Capability = .{ .supported = boolOpt(o, "supported") orelse boolOpt(o, "enabled") };
            c.efforts = try strList(ar, o, "effort");
            if (c.efforts.len == 0) c.efforts = try strList(ar, o, "efforts");
            return c;
        },
        else => return null,
    }
}

fn capSupported(ar: Allocator, caps: ?std.json.ObjectMap, key: []const u8) !?bool {
    const c = (try capability(ar, caps, key)) orelse return null;
    return c.supported;
}

fn wireEndpoint(raw: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, raw, " \t\r\n");
    if (containsFold(&.{ "messages", "anthropic-messages", "anthropic_messages", "/v1/messages" }, t)) return "/v1/messages";
    if (containsFold(&.{ "responses", "openai-responses", "/v1/responses" }, t)) return "/v1/responses";
    if (containsFold(&.{ "chat-completions", "openai-completions", "/v1/chat/completions" }, t)) return "/v1/chat/completions";
    if (containsFold(&.{ "generate-content", "interactions", "google-generative-ai", "/v1beta/generatecontent" }, t)) return "/v1beta/generatecontent";
    return null;
}

fn strLess(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.order(u8, x, y) == .lt;
}

fn addTier(ar: Allocator, list: *std.ArrayList(ServiceTierOption), raw_id: []const u8, tier_name: []const u8, desc: []const u8) !void {
    const t = normalizeTier(raw_id);
    if (t.len == 0 or std.mem.eql(u8, t, "default")) return;
    for (list.items) |x| if (std.mem.eql(u8, x.tier, t)) return;
    var nm = std.mem.trim(u8, tier_name, " \t\r\n");
    if (nm.len == 0) nm = if (std.mem.eql(u8, t, "fast")) "Fast" else "Ultrafast";
    try list.append(ar, .{ .tier = t, .name = nm, .description = std.mem.trim(u8, desc, " \t\r\n") });
}

fn parseDataModel(ar: Allocator, c: *Collector, api: Api, m: std.json.ObjectMap) !void {
    const is_jev = api == .jev;
    const kind = str(m, "kind");
    if (kind.len > 0 and !std.ascii.eqlIgnoreCase(kind, "chat") and !(is_jev and (std.ascii.eqlIgnoreCase(kind, "decision") or std.ascii.eqlIgnoreCase(kind, "systemone")))) return;
    if (isNonChatType(str(m, "type"), is_jev)) return;
    var name = str(m, "magpie_label");
    if (name.len == 0) name = str(m, "display_name");
    if (name.len == 0) name = str(m, "name");
    const limit = obj(m.get("limit"));
    const top = obj(m.get("top_provider"));
    const caps = obj(m.get("capabilities"));
    var ctx_win = int(m, "context_window");
    if (ctx_win <= 0) ctx_win = int(m, "context_length");
    if (ctx_win <= 0) ctx_win = int(m, "max_input_tokens");
    if (ctx_win <= 0) ctx_win = int(limit, "context");
    if (ctx_win <= 0) ctx_win = int(top, "context_length");
    var max_tok = int(m, "max_output_tokens");
    if (max_tok <= 0) max_tok = int(m, "max_tokens");
    if (max_tok <= 0) max_tok = int(limit, "output");
    if (max_tok <= 0) max_tok = int(top, "max_completion_tokens");

    const raw_efforts = try parseEfforts(ar, m, caps);
    const reason_cap = try capability(ar, caps, "reasoning");
    const efforts = try normalizeEfforts(ar, raw_efforts);
    const params = try strList(ar, m, "supported_parameters");

    var reasoning: ?bool = null;
    if (boolOpt(m, "reasoning")) |r| {
        reasoning = r or efforts.len > 0;
    } else if (boolOpt(m, "supports_reasoning")) |r| {
        reasoning = r or efforts.len > 0;
    } else if (reason_cap != null and reason_cap.?.supported != null) {
        reasoning = reason_cap.?.supported.? or efforts.len > 0;
    } else if (containsFold(params, "reasoning") or containsFold(params, "include_reasoning") or efforts.len > 0) {
        reasoning = true;
    }

    var vision: ?bool = null;
    const modal_in = try strList(ar, obj(m.get("modalities")), "input");
    const arch_in = try strList(ar, obj(m.get("architecture")), "input_modalities");
    const top_in = try strList(ar, m, "input_modalities");
    if (modal_in.len > 0) {
        vision = hasImage(modal_in);
    } else if (arch_in.len > 0) {
        vision = hasImage(arch_in);
    } else if (top_in.len > 0) {
        vision = hasImage(top_in);
    } else if (boolOpt(m, "supports_vision")) |v| {
        vision = v;
    } else if (try capSupported(ar, caps, "vision")) |v| {
        vision = v;
    }

    var tools: ?bool = null;
    if (boolOpt(m, "supports_function_calling")) |t| {
        tools = t;
    } else if (try capSupported(ar, caps, "tools")) |t| {
        tools = t;
    } else if (try capSupported(ar, caps, "function_calling")) |t| {
        tools = t;
    } else if (params.len > 0) {
        tools = containsFold(params, "tools") or containsFold(params, "tool_choice");
    }

    var tiers: std.ArrayList(ServiceTierOption) = .empty;
    const st_v = m.get("service_tiers");
    if (st_v != null and st_v.? == .array and st_v.?.array.items.len > 0) {
        for (st_v.?.array.items) |it| if (it == .object) try addTier(ar, &tiers, str(it.object, "id"), str(it.object, "name"), str(it.object, "description"));
    } else {
        for (try strList(ar, m, "additional_speed_tiers")) |t| try addTier(ar, &tiers, t, "", "");
    }
    var def_tier: []const u8 = "";
    if (tiers.items.len > 0) {
        try tiers.insert(ar, 0, .{ .tier = "default", .name = "Standard" });
        const nd = normalizeTier(str(m, "default_service_tier"));
        if (nd.len > 0) for (tiers.items) |x| if (std.mem.eql(u8, x.tier, nd)) {
            def_tier = nd;
            break;
        };
    }

    const id = str(m, "id");
    const label = str(m, "magpie_label");
    const is_group = std.ascii.startsWithIgnoreCase(id, "group/") or std.ascii.startsWithIgnoreCase(id, "auto/") or
        std.ascii.eqlIgnoreCase(str(m, "owned_by"), "group") or endsWithFold(label, "routing group");

    var eps = try strList(ar, m, "native_endpoints");
    const rec = str(m, "recommended_api");
    const api_obj = obj(m.get("api"));
    if (eps.len == 0 and (rec.len > 0 or (api_obj != null and api_obj.?.count() > 0))) {
        var list: std.ArrayList([]const u8) = .empty;
        var keys: std.ArrayList([]const u8) = .empty;
        if (rec.len > 0) try keys.append(ar, rec);
        if (api_obj) |ao| {
            const start = keys.items.len;
            var it = ao.iterator();
            while (it.next()) |kv| try keys.append(ar, kv.key_ptr.*);
            std.mem.sort([]const u8, keys.items[start..], {}, strLess);
        }
        for (keys.items) |k| if (wireEndpoint(k)) |ep| {
            if (!containsFold(list.items, ep)) try list.append(ar, ep);
        };
        eps = try list.toOwnedSlice(ar);
    }

    try c.add(.{
        .id = id,
        .name = name,
        .efforts = efforts,
        .service_tiers = try tiers.toOwnedSlice(ar),
        .default_service_tier = def_tier,
        .context_window = ctx_win,
        .max_tokens = max_tok,
        .owned_by = str(m, "owned_by"),
        .is_group = is_group,
        .native_endpoints = eps,
        .reasoning = reasoning,
        .vision = vision,
        .tools = tools,
    });
}

/// One /models page into the collector.
pub fn parsePage(ar: Allocator, c: *Collector, api: Api, body: []const u8) !void {
    const root = std.json.parseFromSliceLeaky(std.json.Value, ar, body, .{}) catch
        return if (api == .google) error.InvalidGeminiModels else error.InvalidModels;
    if (root != .object) return if (api == .google) error.InvalidGeminiModels else error.InvalidModels;
    if (api == .google) {
        const models = root.object.get("models") orelse return;
        if (models != .array) return;
        for (models.array.items) |it| {
            if (it != .object) continue;
            const methods = try strList(ar, it.object, "supportedGenerationMethods");
            if (methods.len > 0 and !containsFold(methods, "generateContent")) continue;
            var id = str(it.object, "name");
            if (std.mem.startsWith(u8, id, "models/")) id = id["models/".len..];
            try c.add(.{
                .id = id,
                .name = str(it.object, "displayName"),
                .context_window = int(it.object, "inputTokenLimit"),
                .max_tokens = int(it.object, "outputTokenLimit"),
                .owned_by = "google",
            });
        }
        return;
    }
    const data = root.object.get("data");
    if (data != null and data.? == .array and data.?.array.items.len > 0) {
        for (data.?.array.items) |it| if (it == .object) try parseDataModel(ar, c, api, it.object);
        return;
    }
    const models = root.object.get("models") orelse return;
    if (models != .array) return;
    for (models.array.items) |it| {
        if (it != .object) continue;
        var id = str(it.object, "id");
        if (id.len == 0) id = str(it.object, "name");
        const ctx_win = int(it.object, "context_window");
        try c.add(.{ .id = id, .name = str(it.object, "name"), .context_window = ctx_win });
    }
}

const Cursor = struct { key: []const u8, value: []const u8 };

/// The pagination cursor of a page: Anthropic has_more/last_id, Gemini nextPageToken.
fn pageCursor(ar: Allocator, api: Api, body: []const u8) ?Cursor {
    if (api != .anthropic and api != .google) return null;
    const root = std.json.parseFromSliceLeaky(std.json.Value, ar, body, .{}) catch return null;
    if (root != .object) return null;
    if (api == .anthropic) {
        const more = boolOpt(root.object, "has_more") orelse false;
        const last = str(root.object, "last_id");
        if (more and last.len > 0) return .{ .key = "after_id", .value = last };
        return null;
    }
    const tok = str(root.object, "nextPageToken");
    if (tok.len > 0) return .{ .key = "pageToken", .value = tok };
    return null;
}

/// Sorted, filtered models of a collector. Magpie lists routing groups first.
pub fn finish(c: *Collector, api: Api) []Entry {
    const list = if (c.filtered.items.len > 0) c.filtered.items else c.all.items;
    const Sort = struct {
        magpie: bool,
        fn less(ctx: @This(), x: Entry, y: Entry) bool {
            if (ctx.magpie) {
                const gx = x.isRoutingGroup();
                const gy = y.isRoutingGroup();
                if (gx != gy) return gx;
            }
            return std.ascii.lessThanIgnoreCase(x.id, y.id);
        }
    };
    std.mem.sort(Entry, list, Sort{ .magpie = api == .magpie }, Sort.less);
    return list;
}

pub fn groupCount(list: []const Entry) i64 {
    var n: i64 = 0;
    for (list) |e| {
        if (e.isRoutingGroup()) n += 1;
    }
    return n;
}

// ── fetch_models ────────────────────────────────────────────────────────────

pub const FetchParams = struct {
    provider_id: []const u8 = "",
    api: []const u8 = "",
    base_url: []const u8 = "",
    auth_mode: []const u8 = "",
    api_key: []const u8 = "",
    headers: ?std.json.ArrayHashMap([]const u8) = null,
};

pub const FetchResult = struct {
    models: []const Entry = &.{},
    magpie_version: []const u8 = "",
    group_count: i64 = 0,
    err: []const u8 = "",
    /// HTTP status of the failed request, 0 when there was none.
    status: u16 = 0,
};

pub fn isOAuthMode(mode: []const u8) bool {
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, mode, " \t\r\n"), "oauth");
}

fn hasHeaderFold(p: FetchParams, name: []const u8) bool {
    const h = p.headers orelse return false;
    var it = h.map.iterator();
    while (it.next()) |kv| if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, kv.key_ptr.*, " \t"), name)) return true;
    return false;
}

fn fail(ar: Allocator, comptime fmt: []const u8, args: anytype) FetchResult {
    return .{ .err = std.fmt.allocPrint(ar, fmt, args) catch "Out of memory." };
}

/// Lists the models of a provider. ar is an arena: the result lives in it.
/// With auth_mode "oauth", api_key is the bearer access token.
pub fn fetchModels(ar: Allocator, p: FetchParams) FetchResult {
    return fetchModelsInner(ar, p) catch |e| switch (e) {
        error.InvalidGeminiModels => .{ .err = "failed to parse Gemini models response" },
        error.InvalidModels => .{ .err = "failed to parse models response" },
        else => fail(ar, "request failed: {s}", .{@errorName(e)}),
    };
}

fn fetchModelsInner(ar: Allocator, p: FetchParams) !FetchResult {
    const base_url = trimSlashes(std.mem.trim(u8, p.base_url, " \t\r\n"));
    if (base_url.len == 0) return .{ .err = "Base URL is required." };
    const u = Url.parse(base_url) orelse return .{ .err = "Base URL must be a valid http:// or https:// URL." };
    const api = if (isMagpieProvider(p.provider_id, p.api)) Api.magpie else normalizeApi(p.api);
    const oauth = isOAuthMode(p.auth_mode);
    var api_key: []const u8 = if (oauth) std.mem.trim(u8, p.api_key, " \t\r\n") else try resolveKeyRefAlloc(ar, p.api_key);

    const base_path = trimSlashes(u.path);
    var endpoint: []const u8 = try std.fmt.allocPrint(ar, "{s}{s}/models", .{ u.origin, base_path });
    switch (api) {
        .google => if (api_key.len > 0 and !oauth) {
            endpoint = try appendQueryParam(ar, endpoint, "key", api_key);
        },
        .anthropic => endpoint = try std.fmt.allocPrint(ar, "{s}{s}/v1/models", .{ u.origin, anthropicSdkRoot(u.path) }),
        .magpie => {
            endpoint = try std.fmt.allocPrint(ar, "{s}{s}/v1/models", .{ u.origin, magpieRoot(u.path) });
            api_key = magpieToken(api_key);
        },
        .multi => {
            if (isOpenCodeGoPath(u.path)) {
                endpoint = try std.fmt.allocPrint(ar, "{s}{s}/v1/models", .{ u.origin, try openCodeGoRootAlloc(ar, u.path) });
            } else {
                endpoint = try std.fmt.allocPrint(ar, "{s}/models", .{try multiOpenAiBaseAlloc(ar, u)});
            }
        },
        .jev => {
            endpoint = try std.fmt.allocPrint(ar, "{s}{s}/v1/models", .{ u.origin, jevRoot(u.path) });
        },
        .openai_responses, .openai_completions => {},
    }

    var c: Collector = .{ .ar = ar };
    var seen_cursors: std.StringHashMapUnmanaged(void) = .empty;
    var use_bearer = false;
    var page_url = endpoint;
    var pages: usize = 0;
    while (pages < max_pages) : (pages += 1) {
        var resp = try doRequest(ar, p, api, oauth, api_key, page_url, u, use_bearer);
        // Anthropic-compatible gateways often want a Bearer key: retry once and keep the scheme.
        if (api == .anthropic and api_key.len > 0 and !use_bearer and !oauth and (resp.status == 401 or resp.status == 403) and !hasHeaderFold(p, "Authorization")) {
            if (doRequest(ar, p, api, oauth, api_key, page_url, u, true)) |next| {
                if (next.status >= 200 and next.status < 300) {
                    resp = next;
                    use_bearer = true;
                }
            } else |_| {}
        }
        // Local OpenJev / MuDe servers may omit /v1/models and expose model info on /health.
        if (api == .jev and pages == 0 and (resp.status == 404 or resp.status == 405)) {
            const health_url = try std.fmt.allocPrint(ar, "{s}{s}/health", .{ u.origin, jevRoot(u.path) });
            if (doRequest(ar, p, api, oauth, api_key, health_url, u, false)) |hr| {
                if (hr.status >= 200 and hr.status < 300) {
                    if (try parseJevHealthModel(ar, &c, hr.body)) break;
                }
            } else |_| {}
        }
        if (resp.status < 200 or resp.status >= 300) {
            var msg = std.mem.trim(u8, resp.body, " \t\r\n");
            if (msg.len > 220) msg = try std.fmt.allocPrint(ar, "{s}…", .{msg[0..220]});
            var out = if (msg.len == 0) fail(ar, "HTTP {d}", .{resp.status}) else fail(ar, "HTTP {d}: {s}", .{ resp.status, msg });
            out.status = resp.status;
            return out;
        }
        try parsePage(ar, &c, api, resp.body);
        const cur = pageCursor(ar, api, resp.body) orelse break;
        if (seen_cursors.contains(cur.value)) return .{ .err = "The provider returned an invalid model pagination cursor." };
        try seen_cursors.put(ar, cur.value, {});
        page_url = try appendQueryParam(ar, endpoint, cur.key, cur.value);
    }

    const list = finish(&c, api);
    if (list.len == 0) {
        if (api == .magpie) return .{ .err = "Magpie is reachable, but no models are currently enabled in Magpie." };
        return .{ .err = "Endpoint returned no models." };
    }
    return .{ .models = list, .group_count = groupCount(list) };
}

const Resp = struct { status: u16, body: []const u8 };

fn doRequest(ar: Allocator, p: FetchParams, api: Api, oauth: bool, api_key: []const u8, url: []const u8, base: Url, bearer: bool) !Resp {
    var headers: std.ArrayList(http.HeaderKV) = .empty;
    try headers.append(ar, .{ .name = "Accept", .value = "application/json" });
    if (isOpenCodeHost(base.host) or api == .magpie) try headers.append(ar, .{ .name = "User-Agent", .value = user_agent });
    const auth = try std.fmt.allocPrint(ar, "Bearer {s}", .{api_key});
    switch (api) {
        .google => if (oauth and api_key.len > 0) try headers.append(ar, .{ .name = "Authorization", .value = auth }),
        .anthropic => {
            try headers.append(ar, .{ .name = "anthropic-version", .value = "2023-06-01" });
            if (api_key.len > 0) {
                if (oauth or bearer)
                    try headers.append(ar, .{ .name = "Authorization", .value = auth })
                else
                    try headers.append(ar, .{ .name = "x-api-key", .value = api_key });
            }
        },
        else => if (api_key.len > 0) try headers.append(ar, .{ .name = "Authorization", .value = auth }),
    }
    try appendCustomHeaders(ar, &headers, p.headers);
    const r = try http.fetch(ar, .{
        .url = url,
        .headers = headers.items,
        .timeout_ms = request_timeout_ms,
        .max_body_bytes = max_body_bytes,
    });
    return .{ .status = r.status, .body = r.body };
}

/// Adds the user headers. A user header replaces a default header with the same name.
pub fn appendCustomHeaders(ar: Allocator, headers: *std.ArrayList(http.HeaderKV), extra: ?std.json.ArrayHashMap([]const u8)) !void {
    const h = extra orelse return;
    var it = h.map.iterator();
    while (it.next()) |kv| {
        const k = std.mem.trim(u8, kv.key_ptr.*, " \t\r\n");
        const v = std.mem.trim(u8, kv.value_ptr.*, " \t\r\n");
        if (k.len == 0 or v.len == 0) continue;
        var i: usize = 0;
        while (i < headers.items.len) {
            if (std.ascii.eqlIgnoreCase(headers.items[i].name, k)) _ = headers.orderedRemove(i) else i += 1;
        }
        try headers.append(ar, .{ .name = k, .value = v });
    }
}

/// The providers.fetch_models reply.
pub fn fetchResultJsonAlloc(a: Allocator, r: FetchResult) ![]u8 {
    return std.json.Stringify.valueAlloc(a, .{
        .models = r.models,
        .magpie_version = r.magpie_version,
        .group_count = r.group_count,
        .@"error" = r.err,
    }, .{ .emit_null_optional_fields = false });
}

// ── test_connection ─────────────────────────────────────────────────────────

pub const TestResult = struct {
    ok: bool = false,
    latency_ms: i64 = 0,
    model_count: i64 = 0,
    group_count: i64 = 0,
    version: []const u8 = "",
    sample_model: []const u8 = "",
    @"error": []const u8 = "",
};

fn parseJevHealthModel(ar: Allocator, c: *Collector, body: []const u8) !bool {
    const root = std.json.parseFromSliceLeaky(std.json.Value, ar, body, .{}) catch return false;
    if (root != .object) return false;
    const ready = boolOpt(root.object, "ready") orelse true;
    const mid = str(root.object, "model");
    if (!ready and mid.len == 0) return false;
    const resolved_id = if (mid.len > 0) mid else "mude-1.0";
    var ctx_win = int(root.object, "max_input_tokens");
    if (ctx_win <= 0) ctx_win = int(root.object, "context_window");
    if (ctx_win <= 0) ctx_win = 32_000;
    try c.add(.{
        .id = resolved_id,
        .name = resolved_id,
        .context_window = ctx_win,
        .reasoning = false,
        .tools = false,
    });
    return true;
}

/// Connectivity test for Jev System One providers (`POST <root>/v1/systemone` fallback when
/// `/v1/models` and `/health` are not exposed by the upstream gateway).
pub fn probeJevSystemOne(ar: Allocator, p: FetchParams, test_model: []const u8, latency_ms: i64) TestResult {
    const base_url = trimSlashes(std.mem.trim(u8, p.base_url, " \t\r\n"));
    if (base_url.len == 0) return .{ .latency_ms = latency_ms, .@"error" = "Base URL is required." };
    const u = Url.parse(base_url) orelse return .{ .latency_ms = latency_ms, .@"error" = "Base URL must be a valid http:// or https:// URL." };
    const api_key = resolveKeyRefAlloc(ar, p.api_key) catch return .{ .latency_ms = latency_ms, .@"error" = "Out of memory." };
    const url = std.fmt.allocPrint(ar, "{s}{s}/v1/systemone", .{ u.origin, jevRoot(u.path) }) catch return .{ .latency_ms = latency_ms, .@"error" = "Out of memory." };
    const model_name = blk: {
        const trimmed = std.mem.trim(u8, test_model, " \t\r\n");
        if (trimmed.len > 0) break :blk trimmed;
        break :blk "jev-latest";
    };
    const payload = std.json.Stringify.valueAlloc(ar, .{
        .model = model_name,
        .state = "Kephal System One connectivity check.",
        .questions = .{
            .reachable = .{
                .type = "noul",
                .instructions = "Is this connectivity check payload valid?",
            },
        },
    }, .{}) catch return .{ .latency_ms = latency_ms, .@"error" = "Out of memory." };

    var headers: std.ArrayList(http.HeaderKV) = .empty;
    headers.append(ar, .{ .name = "Accept", .value = "application/json" }) catch return .{ .latency_ms = latency_ms, .@"error" = "Out of memory." };
    headers.append(ar, .{ .name = "Content-Type", .value = "application/json" }) catch return .{ .latency_ms = latency_ms, .@"error" = "Out of memory." };
    if (api_key.len > 0) {
        const auth = std.fmt.allocPrint(ar, "Bearer {s}", .{api_key}) catch return .{ .latency_ms = latency_ms, .@"error" = "Out of memory." };
        headers.append(ar, .{ .name = "Authorization", .value = auth }) catch return .{ .latency_ms = latency_ms, .@"error" = "Out of memory." };
    }
    appendCustomHeaders(ar, &headers, p.headers) catch return .{ .latency_ms = latency_ms, .@"error" = "Out of memory." };

    const resp = http.fetch(ar, .{
        .method = "POST",
        .url = url,
        .headers = headers.items,
        .body = payload,
        .timeout_ms = request_timeout_ms,
        .max_body_bytes = max_body_bytes,
    }) catch |e| return .{ .latency_ms = latency_ms, .@"error" = std.fmt.allocPrint(ar, "request failed: {s}", .{@errorName(e)}) catch "request failed" };

    if (resp.status < 200 or resp.status >= 300) {
        var msg = std.mem.trim(u8, resp.body, " \t\r\n");
        if (msg.len > 220) msg = std.fmt.allocPrint(ar, "{s}…", .{msg[0..220]}) catch msg;
        const err_str = if (msg.len == 0)
            std.fmt.allocPrint(ar, "HTTP {d}", .{resp.status}) catch "HTTP error"
        else
            std.fmt.allocPrint(ar, "HTTP {d}: {s}", .{ resp.status, msg }) catch "HTTP error";
        return .{ .latency_ms = latency_ms, .@"error" = err_str };
    }

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, ar, resp.body, .{}) catch
        return .{ .latency_ms = latency_ms, .@"error" = "Invalid System One JSON response." };
    if (parsed != .object or parsed.object.get("answers") == null) {
        return .{ .latency_ms = latency_ms, .@"error" = "Endpoint did not return a System One answers object." };
    }
    const resp_model = str(parsed.object, "model");
    return .{
        .ok = true,
        .latency_ms = latency_ms,
        .model_count = 1,
        .sample_model = if (resp_model.len > 0) resp_model else model_name,
    };
}

pub fn testResultFromFetch(r: FetchResult, latency_ms: i64) TestResult {
    if (r.err.len > 0) return .{ .latency_ms = latency_ms, .@"error" = r.err };
    return .{
        .ok = true,
        .latency_ms = latency_ms,
        .model_count = @intCast(r.models.len),
        .group_count = r.group_count,
        .version = r.magpie_version,
        .sample_model = if (r.models.len > 0) r.models[0].id else "",
    };
}

test "provider URL helpers follow the Go rules" {
    const a = std.testing.allocator;
    try std.testing.expectEqualStrings("/api", anthropicSdkRoot("/api/v1/messages/"));
    try std.testing.expectEqualStrings("", anthropicSdkRoot("/v1"));
    try std.testing.expectEqualStrings("/gw", magpieRoot("/gw/v1"));
    try std.testing.expectEqualStrings("", jevRoot("/v1/systemone/"));
    try std.testing.expectEqualStrings("/proxy", jevRoot("/proxy/v1/systemone"));
    try std.testing.expectEqualStrings("", jevRoot("/v1"));
    try std.testing.expect(normalizeApi("jev") == .jev);
    try std.testing.expect(normalizeApi("SystemOne") == .jev);
    try std.testing.expect(normalizeApi("jev-systemone") == .jev);
    const r1 = try openCodeGoRootAlloc(a, "/zen/go/v1/chat/completions");
    defer a.free(r1);
    try std.testing.expectEqualStrings("/inference/go", r1);
    const u = Url.parse("https://user@api.deepseek.com:443/v1?x=1").?;
    try std.testing.expectEqualStrings("api.deepseek.com", u.host);
    try std.testing.expectEqualStrings("/v1", u.path);
    const m = try multiOpenAiBaseAlloc(a, u);
    defer a.free(m);
    try std.testing.expectEqualStrings("https://user@api.deepseek.com:443/v1", m);
    try std.testing.expect(Url.parse("ftp://x") == null);
    try std.testing.expect(normalizeApi(" Claude ") == .anthropic);
    try std.testing.expect(normalizeApi("opencode-go") == .multi);
    try std.testing.expect(normalizeApi("whatever") == .openai_completions);
    try std.testing.expect(isMagpieProvider("magpie", "multi"));
    try std.testing.expect(isMagpieProvider("magpie-2", "multi"));
    try std.testing.expect(isMagpieProvider("my-gw", "magpie"));
    try std.testing.expect(!isMagpieProvider("magpie", "openai-completions"));
    try std.testing.expect(!isMagpieProvider("opencode-go", "multi"));
}

test "model parsing infers capabilities and filters utility models" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    var c: Collector = .{ .ar = ar };
    try parsePage(ar, &c, .openai_completions,
        \\{"data":[
        \\ {"id":"gpt-5.4","owned_by":"openai","supported_parameters":["tools","reasoning"],"reasoning_levels":["HIGH","low","bogus"],
        \\  "service_tiers":[{"id":"priority","name":""}],"default_service_tier":"fast"},
        \\ {"id":"text-embedding-3","owned_by":"openai"},
        \\ {"id":"group/fast","owned_by":"group","kind":"chat","limit":{"context":1000,"output":10}},
        \\ {"id":"img","type":"image"},
        \\ {"id":"GPT-5.4"}
        \\]}
    );
    try std.testing.expectEqual(@as(usize, 2), c.filtered.items.len);
    const g = c.filtered.items[0];
    try std.testing.expectEqualStrings("gpt-5.4", g.id);
    try std.testing.expectEqualStrings("GPT-5.4", g.name);
    try std.testing.expect(g.reasoning and g.input_images and g.tool_calling.?);
    try std.testing.expectEqual(@as(usize, 2), g.efforts.?.len);
    try std.testing.expectEqualStrings("low", g.efforts.?[0]);
    try std.testing.expectEqual(@as(i64, 400_000), g.context_window);
    try std.testing.expectEqualStrings("default", g.service_tiers.?[0].tier);
    try std.testing.expectEqualStrings("Fast", g.service_tiers.?[1].name);
    try std.testing.expectEqualStrings("fast", g.default_service_tier);
    const grp = c.filtered.items[1];
    try std.testing.expect(grp.is_group);
    try std.testing.expectEqual(@as(i64, 1000), grp.context_window);
    try std.testing.expectEqual(@as(i64, 10), grp.max_tokens);

    var gc: Collector = .{ .ar = ar };
    try parsePage(ar, &gc, .google,
        \\{"models":[{"name":"models/gemini-2.5-pro","displayName":"Gemini","supportedGenerationMethods":["generateContent"]},
        \\ {"name":"models/embedding-001","supportedGenerationMethods":["embedContent"]}]}
    );
    try std.testing.expectEqual(@as(usize, 1), gc.all.items.len);
    try std.testing.expectEqualStrings("gemini-2.5-pro", gc.all.items[0].id);
    try std.testing.expectEqual(@as(i64, 65_536), gc.all.items[0].max_tokens);

    // Decision models are dropped from non-Jev chat catalogs, but preserved for Jev providers.
    var chat_c: Collector = .{ .ar = ar };
    try parsePage(ar, &chat_c, .openai_completions,
        \\{"data":[{"id":"jev-1.16.0","name":"Jev 1.16","type":"decision","limit":{"context":262144}}]}
    );
    try std.testing.expectEqual(@as(usize, 0), chat_c.all.items.len);

    var jev_c: Collector = .{ .ar = ar };
    try parsePage(ar, &jev_c, .jev,
        \\{"data":[{"id":"jev-1.16.0","name":"Jev 1.16","type":"decision","limit":{"context":262144}},{"id":"text-embedding-3","type":"embedding"}]}
    );
    try std.testing.expectEqual(@as(usize, 1), jev_c.all.items.len);
    try std.testing.expectEqualStrings("jev-1.16.0", jev_c.all.items[0].id);
    try std.testing.expectEqual(@as(i64, 262_144), jev_c.all.items[0].context_window);
}

test "catalog reads DeepSeek effort metadata and fills levels for generic reasoning APIs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    var c: Collector = .{ .ar = ar };
    try parsePage(ar, &c, .openai_completions,
        \\{"object":"list","data":[
        \\ {"id":"deepseek-flash","object":"model","owned_by":"deepseek","name":"DeepSeek-V4.1-Flash","context_window":1048576,"max_output_tokens":393216,"input_modalities":["text","image"],"output_modalities":["text"],"effort":{"supported_levels":["low","high","max"],"default_level":"high"}},
        \\ {"id":"deepseek-v4-pro","object":"model","owned_by":"deepseek","name":"DeepSeek-V4-Pro","context_window":1048576,"max_output_tokens":393216,"input_modalities":["text"],"effort":{"supported_levels":["low","high","max"],"default_level":"high"}},
        \\ {"id":"deepseek-chat","object":"model","owned_by":"deepseek"},
        \\ {"id":"mystery-reasoner","owned_by":"relay"},
        \\ {"id":"vendor/gpt-5.4","owned_by":"relay"},
        \\ {"id":"vendor/claude-sonnet-5","owned_by":"relay"},
        \\ {"id":"vendor/llama-3.3-70b","owned_by":"relay"},
        \\ {"id":"gateway-thinking","reasoning":true,"supported_efforts":["medium","high"]}
        \\]}
    );
    const find = struct {
        fn byId(list: []const Entry, id: []const u8) ?Entry {
            for (list) |e| if (std.mem.eql(u8, e.id, id)) return e;
            return null;
        }
    }.byId;
    const flash = find(c.filtered.items, "deepseek-flash").?;
    try std.testing.expect(flash.reasoning and flash.input_images);
    try std.testing.expectEqual(@as(i64, 1_048_576), flash.context_window);
    try std.testing.expectEqual(@as(i64, 393_216), flash.max_tokens);
    try std.testing.expectEqual(@as(usize, 3), flash.efforts.?.len);
    try std.testing.expectEqualStrings("low", flash.efforts.?[0]);
    try std.testing.expectEqualStrings("high", flash.efforts.?[1]);
    try std.testing.expectEqualStrings("max", flash.efforts.?[2]);

    const pro = find(c.filtered.items, "deepseek-v4-pro").?;
    try std.testing.expect(pro.reasoning and !pro.input_images);
    try std.testing.expectEqualStrings("max", pro.efforts.?[2]);

    const chat = find(c.filtered.items, "deepseek-chat").?;
    try std.testing.expect(!chat.reasoning and chat.efforts == null);

    // A reasoning-capable model without advertised levels still receives the
    // common generic set instead of losing the thinking-depth selector.
    const generic = find(c.filtered.items, "mystery-reasoner").?;
    try std.testing.expect(generic.reasoning);
    try std.testing.expectEqual(@as(usize, 3), generic.efforts.?.len);
    try std.testing.expectEqualStrings("low", generic.efforts.?[0]);
    try std.testing.expectEqualStrings("medium", generic.efforts.?[1]);
    try std.testing.expectEqualStrings("high", generic.efforts.?[2]);

    const gpt = find(c.filtered.items, "vendor/gpt-5.4").?;
    try std.testing.expectEqualStrings("xhigh", gpt.efforts.?[3]);
    const claude = find(c.filtered.items, "vendor/claude-sonnet-5").?;
    try std.testing.expectEqualStrings("max", claude.efforts.?[3]);
    const llama = find(c.filtered.items, "vendor/llama-3.3-70b").?;
    try std.testing.expect(!llama.reasoning and llama.efforts == null);
    const explicit = find(c.filtered.items, "gateway-thinking").?;
    try std.testing.expectEqual(@as(usize, 2), explicit.efforts.?.len);
    try std.testing.expectEqualStrings("medium", explicit.efforts.?[0]);
    try std.testing.expectEqualStrings("high", explicit.efforts.?[1]);
}
