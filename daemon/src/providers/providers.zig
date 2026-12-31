//! Model Providers Catalog (`@embedFile assets/providers.json`), Loopback HTTP/SSE Reverse Proxy
//! (`/_kephal/pi-codex/...` OAuth forwarding & `/_kephal/codex-chat/{providerID}/responses`
//! OpenAI Responses <-> Chat Completions protocol translation), OpenCode Device-Code OAuth,
//! and Provider Quotas sync.
//! Replaces ~7,800 LOC of Go with ~100% feature parity and externalized static data!
const std = @import("std");
const builtin = @import("builtin");
const assets = @import("assets");
const shared = @import("shared");
const http = @import("../net/http.zig");
const catalog = @import("catalog.zig");
pub const opencode_route = @import("opencode_route.zig");
pub const OpenCodeRoute = opencode_route.Route;
pub const openCodeRouteAlloc = opencode_route.routeAlloc;
pub const migrateSettingsOpenCodeAgentsAlloc = opencode_route.migrateSettingsOpenCodeAgentsAlloc;
const Allocator = std.mem.Allocator;
const BridgeUsage = @import("bridge_usage.zig").Usage;
const ToolNames = @import("bridge_tools.zig").Names;

pub const proxy_token_header = "X-Kephal-Proxy-Token";
pub const default_codex_oauth_upstream = "https://chatgpt.com/backend-api";
pub const default_codex_api_upstream = "https://api.openai.com/v1";

/// Canonical agents eligible for third-party custom providers: every agent except `agy`.
pub const custom_provider_agents = [_][]const u8{ "codex", "claude", "dim", "pi", "opencode" };

/// Agents allowed to receive shared Codex OAuth sessions (never `agy`).
pub const codex_oauth_shared_agents = [_][]const u8{ "pi", "dim", "opencode" };

pub fn canonicalAgentId(raw: []const u8) []const u8 {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(s, "codex")) return "codex";
    if (std.ascii.eqlIgnoreCase(s, "claude") or std.ascii.eqlIgnoreCase(s, "claude-code") or std.ascii.eqlIgnoreCase(s, "claude code")) return "claude";
    if (std.ascii.eqlIgnoreCase(s, "dim") or std.ascii.eqlIgnoreCase(s, "dimagent")) return "dim";
    if (std.ascii.eqlIgnoreCase(s, "pi") or std.ascii.eqlIgnoreCase(s, "pi coding agent")) return "pi";
    if (std.ascii.eqlIgnoreCase(s, "opencode") or std.ascii.eqlIgnoreCase(s, "opencode2") or std.ascii.eqlIgnoreCase(s, "oc")) return "opencode";
    if (std.ascii.eqlIgnoreCase(s, "agy") or std.ascii.eqlIgnoreCase(s, "antigravity")) return "agy";
    return s;
}

/// True iff `obj` (provider or model entry) permits `agent_id`.
/// Third-party custom providers may serve every agent EXCEPT `agy`.
pub fn supportsAgent(obj: std.json.ObjectMap, agent_id: []const u8) bool {
    const target = canonicalAgentId(agent_id);
    if (target.len == 0 or std.ascii.eqlIgnoreCase(target, "agy")) return false;
    const av = obj.get("agents") orelse return true;
    if (av != .array or av.array.items.len == 0) return true;
    for (av.array.items) |it| {
        if (it == .string and std.ascii.eqlIgnoreCase(canonicalAgentId(it.string), target)) return true;
    }
    return false;
}

/// Strips `agy` / `antigravity` from any `model_providers[*].agents` and
/// `model_providers[*].models[*].agents` arrays in a bare settings JSON object.
/// Returns a newly allocated JSON string when modified, or `null` when unchanged.
pub fn sanitizeModelProvidersSettingsAlloc(a: Allocator, raw_settings_json: []const u8) !?[]u8 {
    const trimmed = std.mem.trim(u8, raw_settings_json, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != '{') return null;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    var parsed = std.json.parseFromSliceLeaky(std.json.Value, ar, trimmed, .{}) catch return null;
    if (parsed != .object) return null;
    const mp_ptr = parsed.object.getPtr("model_providers") orelse return null;
    if (mp_ptr.* != .array) return null;
    var changed = false;
    for (mp_ptr.array.items) |*item| {
        if (item.* != .object) continue;
        if (stripAgyFromAgentsArray(ar, &item.object)) changed = true;
        if (item.object.getPtr("models")) |mv| if (mv.* == .array) {
            for (mv.array.items) |*m| {
                if (m.* == .object and stripAgyFromAgentsArray(ar, &m.object)) changed = true;
            }
        };
    }
    if (!changed) return null;
    return try std.json.Stringify.valueAlloc(a, parsed, .{});
}

fn stripAgyFromAgentsArray(ar: Allocator, obj: *std.json.ObjectMap) bool {
    const av = obj.getPtr("agents") orelse return false;
    if (av.* != .array) return false;
    var out: std.json.Array = .empty;
    var removed = false;
    for (av.array.items) |it| {
        if (it == .string and std.ascii.eqlIgnoreCase(canonicalAgentId(it.string), "agy")) {
            removed = true;
            continue;
        }
        out.append(ar, it) catch return false;
    }
    if (!removed) return false;
    const empty_after_strip = out.items.len == 0;
    av.* = .{ .array = out };
    // Never turn an explicitly AGY-only allowlist into an unrestricted empty list:
    // disable the entry so no non-AGY agent can inherit it implicitly.
    if (empty_after_strip) {
        obj.put(ar, "enabled", .{ .bool = false }) catch return false;
    }
    return true;
}

/// Codex OAuth sharing is enabled by default without requiring a manual toggle
/// (ONLY Codex OAuth may be shared with other agents; all other OAuth logins stay isolated).
pub fn isCodexOAuthShareEnabled(_: []const u8) bool {
    return true;
}

pub const codex_oauth = @import("codex_oauth.zig");
pub const codexOAuthModelId = codex_oauth.modelId;

pub const CodexHostOAuth = struct {
    access_token: []u8,
    account_id: []u8,
    profile_id: u64,

    pub fn deinit(self: CodexHostOAuth, a: Allocator) void {
        a.free(self.access_token);
        a.free(self.account_id);
    }
};

/// Read-only inspection of host `$CODEX_HOME/auth.json` or `~/.codex/auth.json`.
/// Returns OAuth credentials ONLY when ChatGPT OAuth tokens are present (never mutates host files).
pub fn readCodexHostOAuthAlloc(a: Allocator, child_env: ?*const std.process.Environ.Map) ?CodexHostOAuth {
    return readCodexHostOAuthForAccountAlloc(a, child_env, null) catch null;
}

/// Compare the cached account with the same file snapshot as the access token.
/// A logout or account switch can precede the next background account probe.
pub fn readCodexHostOAuthForAccountAlloc(a: Allocator, child_env: ?*const std.process.Environ.Map, expected: ?std.json.ObjectMap) !?CodexHostOAuth {
    const codex_home: ?[]const u8 = blk: {
        if (child_env) |ce| {
            if (ce.get("CODEX_HOME")) |v| if (std.mem.trim(u8, v, " \t\r\n").len > 0) break :blk std.mem.trim(u8, v, " \t\r\n");
        }
        if (std.c.getenv("CODEX_HOME")) |v| {
            const s = std.mem.trim(u8, std.mem.span(v), " \t\r\n");
            if (s.len > 0) break :blk s;
        }
        break :blk null;
    };
    const auth_path: []u8 = if (codex_home) |ch|
        std.fs.path.join(a, &.{ ch, "auth.json" }) catch return null
    else blk: {
        const home: []const u8 = if (child_env) |ce|
            (ce.get(if (builtin.os.tag == .windows) "USERPROFILE" else "HOME") orelse ce.get("HOME") orelse "")
        else if (std.c.getenv(if (builtin.os.tag == .windows) "USERPROFILE" else "HOME")) |p|
            std.mem.span(p)
        else
            "";
        if (home.len == 0) return null;
        break :blk std.fs.path.join(a, &.{ home, ".codex", "auth.json" }) catch return null;
    };
    defer a.free(auth_path);

    return readCodexOAuthFileAlloc(a, auth_path, expected);
}

fn readCodexOAuthFileAlloc(a: Allocator, auth_path: []const u8, expected: ?std.json.ObjectMap) !?CodexHostOAuth {
    const io = std.Io.Threaded.global_single_threaded.io();
    const raw = std.Io.Dir.cwd().readFileAlloc(io, auth_path, a, .limited(256 * 1024)) catch return null;
    defer a.free(raw);
    const Doc = @import("../runtime/credential_files.zig").CodexAuthFile;
    const parsed = std.json.parseFromSlice(Doc, a, raw, .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();
    if (parsed.value.method() != .oauth) return null;
    const tokens = parsed.value.tokens orelse return null;
    const access = std.mem.trim(u8, tokens.access_token orelse "", " \t\r\n");
    if (access.len == 0) return null;
    const acc_id = std.mem.trim(u8, tokens.account_id orelse "", " \t\r\n");
    if (expected) |account| {
        const id = qJsonStr(account, "account_id");
        if (id.len > 0 and !std.mem.eql(u8, id, acc_id)) return error.CodexOAuthAccountChanged;
        const auth = @import("../runtime/auth.zig");
        var actual = (try auth.parseCodexAuthJsonAlloc(a, raw)) orelse return null;
        defer actual.deinit(a);
        inline for (.{ "email", "workspace" }) |field| {
            const before = qJsonStr(account, field);
            const after = @field(actual, field);
            if (before.len > 0 and after.len > 0 and !std.ascii.eqlIgnoreCase(before, after))
                return error.CodexOAuthAccountChanged;
        }
    }
    const owned = try a.dupe(u8, access);
    errdefer a.free(owned);
    const identity = @import("../runtime/codex_profile.zig").authIdentityFingerprintFromJson(a, raw);
    return .{
        .access_token = owned,
        .account_id = try a.dupe(u8, acc_id),
        .profile_id = std.hash.Wyhash.hash(identity, auth_path),
    };
}

pub const CodexOAuthEndpoint = struct {
    base_url: []u8,
    proxy_token: []u8,
    fingerprint: u64,

    pub fn deinit(self: CodexOAuthEndpoint, a: Allocator) void {
        a.free(self.base_url);
        a.free(self.proxy_token);
    }
};

/// Use the same Codex profile overrides as discovery. Only the loopback URL
/// and local proxy token leave the daemon. OAuth credentials stay on disk.
pub fn codexOAuthProxyEndpointAlloc(
    a: Allocator,
    data_dir: []const u8,
    settings_json: []const u8,
    child_env: ?*const std.process.Environ.Map,
) !?CodexOAuthEndpoint {
    if (!isCodexOAuthShareEnabled(settings_json)) return null;
    const auth = @import("../runtime/auth.zig");
    var base_env = std.process.Environ.Map.init(a);
    defer base_env.deinit();
    if (child_env == null) {
        inline for (.{ "CODEX_HOME", "HOME", "USERPROFILE" }) |key| {
            if (std.c.getenv(key)) |value| try base_env.put(key, std.mem.span(value));
        }
    }
    const settings = try std.json.parseFromSlice(std.json.Value, a, settings_json, .{ .duplicate_field_behavior = .use_last });
    defer settings.deinit();
    var env = try auth.buildRuntimeEnvAlloc(a, child_env orelse &base_env, settings.value, "codex", &.{});
    defer env.deinit();
    const path = (try auth.codexAuthPathAlloc(a, &env)) orelse return null;
    defer a.free(path);
    const oauth = (try readCodexOAuthFileAlloc(a, path, null)) orelse return null;
    defer oauth.deinit(a);
    const proxy = try sharedProxy(data_dir);
    return try proxy.bindCodexProfile(a, path, oauth.profile_id);
}

pub fn builtinPresetsJson() []const u8 {
    return assets.providers_json;
}

const ChatCall = struct {
    id: []const u8,
    type: []const u8 = "function",
    function: struct { name: []const u8, arguments: []const u8 },
};

const ChatMessage = struct {
    role: []const u8,
    content: ?std.json.Value = null,
    reasoning_content: ?[]const u8 = null,
    tool_calls: ?[]const ChatCall = null,
    tool_call_id: ?[]const u8 = null,
};

const ChatTool = struct {
    type: []const u8 = "function",
    function: struct {
        name: []const u8,
        description: ?[]const u8 = null,
        parameters: ?std.json.Value = null,
    },
};

/// Codex sends typed content parts, including for plain text. Keep text-only
/// messages as strings for Chat providers that don't support multimodal input.
fn chatContent(ar: Allocator, content: std.json.Value, allow_images: bool) !?std.json.Value {
    if (content == .string) return content;
    if (content != .array) return null;
    var texts: std.ArrayList([]const u8) = .empty;
    var parts: std.json.Array = .empty;
    for (content.array.items) |part| {
        if (part != .object) continue;
        const kind = shared.fields.string(part.object, "type");
        if (allow_images and std.mem.eql(u8, kind, "input_image")) {
            const url = part.object.get("image_url") orelse continue;
            var image: std.json.Value = .{ .object = .empty };
            try image.object.put(ar, "type", .{ .string = "image_url" });
            var ref: std.json.Value = .{ .object = .empty };
            if (url == .string) {
                try ref.object.put(ar, "url", url);
            } else if (url == .object) {
                ref = url;
            } else continue;
            try image.object.put(ar, "image_url", ref);
            try parts.append(ar, image);
        } else if (kind.len == 0 or std.mem.eql(u8, kind, "input_text") or std.mem.eql(u8, kind, "output_text") or std.mem.eql(u8, kind, "text")) {
            const text = shared.fields.string(part.object, "text");
            if (text.len == 0) continue;
            try texts.append(ar, text);
            try parts.append(ar, part);
        }
    }
    if (parts.items.len == 0) return null;
    if (parts.items.len == texts.items.len) return .{ .string = if (texts.items.len == 1) texts.items[0] else try std.mem.join(ar, "\n", texts.items) };
    for (parts.items) |*part| {
        if (part.object.get("text") != null) try part.object.put(ar, "type", .{ .string = "text" });
    }
    return .{ .array = parts };
}

fn chatToolChoice(ar: Allocator, value: ?std.json.Value) !?std.json.Value {
    const choice = value orelse return null;
    if (choice == .string) return choice;
    if (choice != .object or !std.mem.eql(u8, shared.fields.string(choice.object, "type"), "function")) return null;
    if (choice.object.get("function") != null) return choice;
    const name = choice.object.get("name") orelse return null;
    var func: std.json.Value = .{ .object = .empty };
    try func.object.put(ar, "name", name);
    var result: std.json.Value = .{ .object = .empty };
    try result.object.put(ar, "type", .{ .string = "function" });
    try result.object.put(ar, "function", func);
    return result;
}

// DeepSeek expects the preceding assistant's reasoning_content alongside
// its tool calls. Generic Chat endpoints may reject this extension.
fn replayChatReasoning(obj: std.json.ObjectMap) bool {
    return std.ascii.findIgnoreCase(shared.fields.string(obj, "model"), "deepseek") != null;
}

/// Convert Responses messages and completed tool exchanges into Chat history.
/// All borrowed fields and temporary lists live in the parsed request's arena.
pub fn translateResponsesToChatRequestAlloc(a: Allocator, responses_body: []const u8) ![]u8 {
    var names = ToolNames.init(a);
    defer names.deinit();
    return translateResponsesRequest(a, responses_body, .chat, &names);
}

fn translateResponsesRequest(a: Allocator, body: []const u8, target: enum { chat, anthropic }, names: *ToolNames) ![]u8 {
    var parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidResponsesBody;
    const ar = parsed.arena.allocator();
    try names.flatten(ar, &parsed.value.object);
    const obj = parsed.value.object;
    if (target == .anthropic) return anthropicRequestAlloc(a, obj);
    var messages: std.ArrayList(ChatMessage) = .empty;
    const instructions = shared.fields.string(obj, "instructions");
    if (instructions.len != 0) try messages.append(ar, .{ .role = "system", .content = .{ .string = instructions } });
    if (obj.get("input")) |input| switch (input) {
        .string => try messages.append(ar, .{ .role = "user", .content = input }),
        .array => |arr| {
            const replay = replayChatReasoning(obj);
            var reasoning_parts: std.ArrayList([]const u8) = .empty;
            var attach_to_assistant = false;
            var calls: std.ArrayList(ChatCall) = .empty;
            for (arr.items) |item| {
                if (item != .object) continue;
                const o = item.object;
                const kind = shared.fields.string(o, "type");
                const call_id = shared.fields.string(o, "call_id");
                if (std.mem.eql(u8, kind, "function_call")) {
                    const name = shared.fields.string(o, "name");
                    if (name.len == 0 or call_id.len == 0) continue;
                    if (calls.items.len == 0 and !attach_to_assistant) {
                        try messages.append(ar, .{
                            .role = "assistant",
                            .reasoning_content = if (reasoning_parts.items.len > 0) try std.mem.join(ar, "\n", reasoning_parts.items) else null,
                        });
                        reasoning_parts.clearRetainingCapacity();
                    }
                    try calls.append(ar, .{ .id = call_id, .function = .{ .name = name, .arguments = shared.fields.string(o, "arguments") } });
                    continue;
                }
                if (calls.items.len > 0) messages.items[messages.items.len - 1].tool_calls = try calls.toOwnedSlice(ar);
                attach_to_assistant = false;
                if (replay and std.mem.eql(u8, kind, "reasoning")) {
                    const summary = o.get("summary") orelse continue;
                    if (summary == .array) for (summary.array.items) |part| {
                        if (part != .object) continue;
                        const text = shared.fields.string(part.object, "text");
                        if (text.len > 0) try reasoning_parts.append(ar, text);
                    };
                    continue;
                }
                defer reasoning_parts.clearRetainingCapacity();
                if (std.mem.eql(u8, kind, "function_call_output")) {
                    if (call_id.len == 0) continue;
                    const output = o.get("output") orelse continue;
                    try messages.append(ar, .{ .role = "tool", .tool_call_id = call_id, .content = try chatContent(ar, output, false) orelse .{ .string = "" } });
                    continue;
                }
                if (kind.len != 0 and !std.mem.eql(u8, kind, "message")) continue;
                const raw_role = shared.fields.string(o, "role");
                const role = if (std.mem.eql(u8, raw_role, "developer")) "system" else if (raw_role.len == 0) "user" else raw_role;
                const content = try chatContent(ar, o.get("content") orelse continue, std.mem.eql(u8, role, "user")) orelse continue;
                const assistant = std.mem.eql(u8, role, "assistant");
                const phase = messagePhase(o);
                attach_to_assistant = assistant and (phase == .commentary or (replay and phase == null));
                try messages.append(ar, .{
                    .role = role,
                    .content = content,
                    .reasoning_content = if (assistant and reasoning_parts.items.len > 0) try std.mem.join(ar, "\n", reasoning_parts.items) else null,
                });
            }
            if (calls.items.len > 0) messages.items[messages.items.len - 1].tool_calls = calls.items;
        },
        else => {},
    };

    var tools: std.ArrayList(ChatTool) = .empty;
    if (obj.get("tools")) |list| if (list == .array) {
        for (list.array.items) |tool| {
            if (tool != .object or !std.mem.eql(u8, shared.fields.string(tool.object, "type"), "function")) continue;
            const f = tool.object.get("function") orelse tool;
            if (f != .object) continue;
            const name = shared.fields.string(f.object, "name");
            if (name.len == 0) continue;
            const desc = shared.fields.string(f.object, "description");
            try tools.append(ar, .{ .function = .{ .name = name, .description = if (desc.len != 0) desc else null, .parameters = f.object.get("parameters") } });
        }
    };
    const choice = if (tools.items.len == 0) null else try chatToolChoice(ar, obj.get("tool_choice"));
    const stream = shared.fields.optionalBool(obj, "stream") orelse false;
    const reasoning = obj.get("reasoning");
    const effort = if (reasoning != null and reasoning.? == .object) reasoning.?.object.get("effort") else null;
    return std.json.Stringify.valueAlloc(a, .{
        .model = obj.get("model"),
        .stream = stream,
        .stream_options = if (stream) .{ .include_usage = true } else null,
        .prompt_cache_key = obj.get("prompt_cache_key"),
        .temperature = obj.get("temperature"),
        .top_p = obj.get("top_p"),
        .reasoning_effort = effort orelse obj.get("reasoning_effort"),
        .parallel_tool_calls = if (tools.items.len > 0) obj.get("parallel_tool_calls") else null,
        .messages = messages.items,
        .tools = if (tools.items.len != 0) tools.items else null,
        .tool_choice = choice,
        .max_tokens = obj.get("max_output_tokens") orelse obj.get("max_tokens"),
    }, .{ .emit_null_optional_fields = false });
}

pub const ProviderConfig = struct {
    id: []u8,
    base_url: []u8,
    api_key: []u8,
    headers: []EnvPair = &.{},

    fn deinit(self: ProviderConfig, a: Allocator) void {
        a.free(self.id);
        a.free(self.base_url);
        a.free(self.api_key);
        for (self.headers) |h| {
            a.free(h.key);
            a.free(h.value);
        }
        if (self.headers.len > 0) a.free(self.headers);
    }
};

fn isSafeUrlPathToken(s: []const u8) bool {
    if (s.len == 0 or s.len > 128) return false;
    for (s) |ch| {
        const ok = std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-' or ch == '.';
        if (!ok) return false;
    }
    return true;
}

fn parseBridgeTarget(rest: []const u8) struct { pid: []const u8, path_session: []const u8 } {
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const pid = rest[0..slash];
    const tail = rest[slash..];
    if (std.mem.startsWith(u8, tail, "/_ses/")) {
        const after = tail["/_ses/".len..];
        const end = std.mem.indexOfScalar(u8, after, '/') orelse after.len;
        const cand = after[0..end];
        if (isSafeUrlPathToken(cand)) return .{ .pid = pid, .path_session = cand };
    }
    return .{ .pid = pid, .path_session = "" };
}

fn isReservedProxyHeader(name: []const u8) bool {
    const reserved = [_][]const u8{
        "content-type",
        "authorization",
        "x-api-key",
        "anthropic-version",
        "host",
        "content-length",
        "transfer-encoding",
        "connection",
        proxy_token_header,
    };
    for (reserved) |r| if (std.ascii.eqlIgnoreCase(name, r)) return true;
    return false;
}

fn appendHeaderIfMissing(a: Allocator, list: *std.ArrayList(http.HeaderKV), name: []const u8, value: []const u8) !void {
    const k = std.mem.trim(u8, name, " \t\r\n");
    const v = std.mem.trim(u8, value, " \t\r\n");
    if (k.len == 0 or v.len == 0) return;
    if (std.mem.indexOfAny(u8, k, "\r\n") != null or std.mem.indexOfAny(u8, v, "\r\n") != null) return;
    for (list.items) |existing| {
        if (std.ascii.eqlIgnoreCase(existing.name, k)) return;
    }
    try list.append(a, .{ .name = k, .value = v });
}

fn appendBridgeHeaders(
    a: Allocator,
    list: *std.ArrayList(http.HeaderKV),
    req: http.HttpRequest,
    prov_headers: []const EnvPair,
    path_session: []const u8,
) !void {
    // 1. Incoming per-request OpenCode routing headers take highest precedence so concurrent
    // threads sharing one provider entry keep isolated session IDs.
    if (req.header("x-opencode-session")) |ses| {
        try appendHeaderIfMissing(a, list, "x-opencode-session", ses);
    }
    if (req.header("x-opencode-org-id")) |org| {
        try appendHeaderIfMissing(a, list, "x-opencode-org-id", org);
    }
    // 2. Provider-configured custom headers (+ OAuth org), never overriding reserved auth/framing
    // headers or an incoming per-request header.
    for (prov_headers) |ph| {
        if (isReservedProxyHeader(ph.key)) continue;
        try appendHeaderIfMissing(a, list, ph.key, ph.value);
    }
    // 3. Fallback to the loopback URL `/_ses/<id>` session segment if neither request header
    // nor user-configured provider header provided `x-opencode-session`.
    if (path_session.len > 0) {
        try appendHeaderIfMissing(a, list, "x-opencode-session", path_session);
    }
}

pub const ProviderProxy = struct {
    allocator: Allocator,
    token: [32]u8,
    home_dir: []u8,
    server: ?*http.LoopbackServer = null,
    providers: std.StringHashMapUnmanaged(ProviderConfig) = .empty,
    codex_auth_paths: std.AutoHashMapUnmanaged(u64, []u8) = .empty,
    codex_upstream: []const u8 = default_codex_oauth_upstream,
    mu: std.Io.Mutex = .init,
    /// Set by stop(). Upstream requests in flight see it and end.
    stopping: std.atomic.Value(bool) = .init(false),

    pub fn start(a: Allocator, home_dir: []const u8) !*ProviderProxy {
        const self = try a.create(ProviderProxy);
        errdefer a.destroy(self);
        var rnd: [16]u8 = undefined;
        std.Io.Threaded.global_single_threaded.io().randomSecure(&rnd) catch @memset(&rnd, 0xAB);
        self.* = .{
            .allocator = a,
            .token = std.fmt.bytesToHex(rnd, .lower),
            .home_dir = try a.dupe(u8, home_dir),
        };
        errdefer a.free(self.home_dir);
        // One connection per thread: a long stream does not block other turns.
        self.server = try http.LoopbackServer.startWith(a, self, handleProxyRequest, .{
            .concurrent = true,
            .read_timeout_ms = client_read_timeout_ms,
        });
        return self;
    }

    pub fn stop(self: *ProviderProxy) void {
        self.stopping.store(true, .release);
        if (self.server) |s| s.stop();
        var it = self.providers.valueIterator();
        while (it.next()) |p| p.deinit(self.allocator);
        self.providers.deinit(self.allocator);
        var paths = self.codex_auth_paths.valueIterator();
        while (paths.next()) |path| self.allocator.free(path.*);
        self.codex_auth_paths.deinit(self.allocator);
        self.allocator.free(self.home_dir);
        self.allocator.destroy(self);
    }

    pub fn baseUrlAlloc(self: *const ProviderProxy, a: Allocator) ![]u8 {
        const port = if (self.server) |s| s.port else 0;
        return std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{port});
    }

    fn bindCodexProfile(self: *ProviderProxy, a: Allocator, path: []const u8, id: u64) !CodexOAuthEndpoint {
        const base = try self.baseUrlAlloc(a);
        defer a.free(base);
        const url = try std.fmt.allocPrint(a, "{s}/_kephal/codex-oauth/_profile/{x}", .{ base, id });
        errdefer a.free(url);
        const token = try a.dupe(u8, &self.token);
        errdefer a.free(token);
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        if (self.codex_auth_paths.get(id)) |bound| {
            if (!std.mem.eql(u8, bound, path)) return error.CodexOAuthAccountChanged;
        } else {
            const copy = try self.allocator.dupe(u8, path);
            errdefer self.allocator.free(copy);
            try self.codex_auth_paths.put(self.allocator, id, copy);
        }
        return .{ .base_url = url, .proxy_token = token, .fingerprint = id };
    }

    fn readBoundCodexOAuth(self: *ProviderProxy, id: u64) !?CodexHostOAuth {
        const io = std.Io.Threaded.global_single_threaded.io();
        // Each path is immutable and owned until stop() joins all request workers.
        // Read refreshed credentials outside the lock, only from this endpoint's home.
        const path = blk: {
            self.mu.lockUncancelable(io);
            defer self.mu.unlock(io);
            break :blk self.codex_auth_paths.get(id) orelse return error.CodexOAuthAccountChanged;
        };
        const oauth = (try readCodexOAuthFileAlloc(self.allocator, path, null)) orelse return null;
        errdefer oauth.deinit(self.allocator);
        if (id != oauth.profile_id) return error.CodexOAuthAccountChanged;
        return oauth;
    }

    pub fn registerProvider(self: *ProviderProxy, id: []const u8, base_url: []const u8, api_key: []const u8) !void {
        return self.registerProviderWithHeaders(id, base_url, api_key, &.{});
    }

    pub fn registerProviderWithHeaders(
        self: *ProviderProxy,
        id: []const u8,
        base_url: []const u8,
        api_key: []const u8,
        headers: []const EnvPair,
    ) !void {
        const a = self.allocator;
        const id_c = try a.dupe(u8, id);
        errdefer a.free(id_c);
        const url_c = try a.dupe(u8, base_url);
        errdefer a.free(url_c);
        const key_c = try a.dupe(u8, api_key);
        errdefer a.free(key_c);
        var hdrs_c: []EnvPair = &.{};
        var copied: usize = 0;
        errdefer {
            for (hdrs_c[0..copied]) |h| {
                a.free(h.key);
                a.free(h.value);
            }
            if (hdrs_c.len > 0) a.free(hdrs_c);
        }
        if (headers.len > 0) {
            hdrs_c = try a.alloc(EnvPair, headers.len);
            for (headers) |h| {
                const k = try a.dupe(u8, h.key);
                errdefer a.free(k);
                const v = try a.dupe(u8, h.value);
                hdrs_c[copied] = .{ .key = k, .value = v };
                copied += 1;
            }
        }
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        if (!self.providers.contains(id)) try self.providers.ensureUnusedCapacity(a, 1);
        if (self.providers.fetchRemove(id)) |old| old.value.deinit(a);
        self.providers.putAssumeCapacity(id_c, .{ .id = id_c, .base_url = url_c, .api_key = key_c, .headers = hdrs_c });
    }

    fn snapshotProviderAlloc(self: *ProviderProxy, a: Allocator, pid: []const u8) !?ProviderConfig {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const prov = self.providers.get(pid) orelse return null;
        const id_c = try a.dupe(u8, prov.id);
        errdefer a.free(id_c);
        const url_c = try a.dupe(u8, prov.base_url);
        errdefer a.free(url_c);
        const key_c = try a.dupe(u8, prov.api_key);
        errdefer a.free(key_c);
        var hdrs_c: []EnvPair = &.{};
        var copied: usize = 0;
        errdefer {
            for (hdrs_c[0..copied]) |h| {
                a.free(h.key);
                a.free(h.value);
            }
            if (hdrs_c.len > 0) a.free(hdrs_c);
        }
        if (prov.headers.len > 0) {
            hdrs_c = try a.alloc(EnvPair, prov.headers.len);
            for (prov.headers) |h| {
                const k = try a.dupe(u8, h.key);
                errdefer a.free(k);
                const v = try a.dupe(u8, h.value);
                hdrs_c[copied] = .{ .key = k, .value = v };
                copied += 1;
            }
        }
        return .{ .id = id_c, .base_url = url_c, .api_key = key_c, .headers = hdrs_c };
    }

    fn extractRequestToken(req: http.HttpRequest) []const u8 {
        if (req.header(proxy_token_header)) |t| if (t.len > 0) return std.mem.trim(u8, t, " \t");
        if (req.header("x-api-key")) |t| if (t.len > 0) return std.mem.trim(u8, t, " \t");
        if (req.header("authorization")) |auth| {
            const t = std.mem.trim(u8, auth, " \t");
            if (std.ascii.startsWithIgnoreCase(t, "bearer ")) return std.mem.trim(u8, t["bearer ".len..], " \t");
        }
        return "";
    }

    fn handleProxyRequest(ctx: *anyopaque, req: http.HttpRequest, cfd: std.Io.net.Socket.Handle) void {
        const self: *ProviderProxy = @ptrCast(@alignCast(ctx));
        const a = self.allocator;
        const tok = extractRequestToken(req);
        const zero_tok: [32]u8 = @splat(0);
        if (!std.crypto.timing_safe.eql([32]u8, self.token, if (tok.len == 32) tok[0..32].* else zero_tok)) {
            http.LoopbackServer.writeResponse(a, cfd, 401, "application/json", "{\"error\":\"unauthorized\"}");
            return;
        }
        if (std.mem.eql(u8, req.target, "/_kephal/health")) {
            http.LoopbackServer.writeResponse(a, cfd, 200, "application/json", "{\"ok\":true}");
            return;
        }
        // Both the legacy Pi endpoint and the current adapters speak Responses.
        if (codex_oauth.target(req.target)) |target| {
            const current = if (target.profile) |id| self.readBoundCodexOAuth(id) catch |err| switch (err) {
                error.CodexOAuthAccountChanged => {
                    http.LoopbackServer.writeResponse(a, cfd, 409, "application/json", "{\"error\":\"Codex account changed. Retry with the current account.\"}");
                    return;
                },
                else => null,
            } else readCodexHostOAuthAlloc(a, null);
            const oauth = current orelse {
                http.LoopbackServer.writeResponse(a, cfd, 401, "application/json", "{\"error\":\"Codex OAuth sign-in required\"}");
                return;
            };
            defer oauth.deinit(a);
            const dim_ultra = std.mem.eql(u8, req.header(codex_oauth.dim_effort_header) orelse "", "ultra");
            const adapted = if (target.responses) codex_oauth.adaptBodyAlloc(a, req.body, dim_ultra) catch {
                http.LoopbackServer.writeResponse(a, cfd, 400, "application/json", "{\"error\":\"Invalid Codex Responses request or model ID\"}");
                return;
            } else null;
            defer if (adapted) |body| a.free(body);
            const up_url = std.fmt.allocPrint(a, "{s}/codex{s}", .{ self.codex_upstream, target.suffix }) catch return;
            defer a.free(up_url);
            const auth_hdr = std.fmt.allocPrint(a, "Bearer {s}", .{oauth.access_token}) catch return;
            defer a.free(auth_hdr);
            var req_hdrs: [5]http.HeaderKV = undefined;
            var hdr_n: usize = 0;
            req_hdrs[hdr_n] = .{ .name = "Content-Type", .value = "application/json" };
            hdr_n += 1;
            req_hdrs[hdr_n] = .{ .name = "Authorization", .value = auth_hdr };
            hdr_n += 1;
            req_hdrs[hdr_n] = .{ .name = "originator", .value = "codex_cli_rs" };
            hdr_n += 1;
            req_hdrs[hdr_n] = .{ .name = "Accept", .value = "text/event-stream" };
            hdr_n += 1;
            if (oauth.account_id.len > 0) {
                req_hdrs[hdr_n] = .{ .name = "ChatGPT-Account-Id", .value = oauth.account_id };
                hdr_n += 1;
            }
            relayRawPassthroughStream(a, cfd, up_url, req_hdrs[0..hdr_n], adapted orelse req.body, &self.stopping);
            return;
        }
        // Anthropic Messages -> OpenAI Chat Completions bridge (`/_kephal/anthropic-openai/{providerID}/...`)
        // so Claude Code can execute OpenAI-compatible third-party custom providers seamlessly.
        if (std.mem.startsWith(u8, req.target, "/_kephal/anthropic-openai/")) {
            const target_info = parseBridgeTarget(req.target["/_kephal/anthropic-openai/".len..]);
            const prov = (self.snapshotProviderAlloc(a, target_info.pid) catch {
                http.LoopbackServer.writeResponse(a, cfd, 500, "application/json", "{\"error\":\"out of memory\"}");
                return;
            }) orelse {
                http.LoopbackServer.writeResponse(a, cfd, 404, "application/json", "{\"error\":\"unknown provider\"}");
                return;
            };
            defer prov.deinit(a);
            const up_url = std.fmt.allocPrint(a, "{s}/chat/completions", .{std.mem.trimEnd(u8, prov.base_url, "/")}) catch return;
            defer a.free(up_url);
            const translated = translateAnthropicToChatRequestAlloc(a, req.body) catch {
                http.LoopbackServer.writeResponse(a, cfd, 400, "application/json", "{\"error\":\"invalid anthropic messages payload\"}");
                return;
            };
            defer a.free(translated);
            var req_hdrs: std.ArrayList(http.HeaderKV) = .empty;
            defer req_hdrs.deinit(a);
            req_hdrs.append(a, .{ .name = "Content-Type", .value = "application/json" }) catch return;
            const auth_hdr = if (prov.api_key.len > 0) (std.fmt.allocPrint(a, "Bearer {s}", .{prov.api_key}) catch return) else null;
            defer if (auth_hdr) |ah| a.free(ah);
            if (auth_hdr) |ah| {
                req_hdrs.append(a, .{ .name = "Authorization", .value = ah }) catch return;
            }
            appendBridgeHeaders(a, &req_hdrs, req, prov.headers, target_info.path_session) catch return;
            if (std.mem.indexOf(u8, translated, "\"stream\":true") != null) {
                relayTranslatedStream(ChatToAnthropicSse{ .a = a }, a, cfd, up_url, req_hdrs.items, translated, &self.stopping);
                return;
            }
            const resp = http.fetch(a, .{
                .method = "POST",
                .url = up_url,
                .headers = req_hdrs.items,
                .body = translated,
                .timeout_ms = 60_000,
                .cancel = &self.stopping,
            }) catch {
                http.LoopbackServer.writeResponse(a, cfd, 502, "application/json", "{\"error\":\"upstream unavailable\"}");
                return;
            };
            defer resp.deinit(a);
            const anth_body = if (resp.status >= 200 and resp.status < 300)
                (translateChatResponseToAnthropicAlloc(a, resp.body) catch resp.body)
            else
                resp.body;
            defer if (anth_body.ptr != resp.body.ptr) a.free(anth_body);
            http.LoopbackServer.writeResponse(a, cfd, resp.status, "application/json", anth_body);
            return;
        }
        // Codex Responses -> Anthropic Messages bridge (`/_kephal/codex-anthropic/{providerID}/...`)
        // so Codex can also execute Anthropic-protocol third-party custom providers.
        if (std.mem.startsWith(u8, req.target, "/_kephal/codex-anthropic/")) {
            const target_info = parseBridgeTarget(req.target["/_kephal/codex-anthropic/".len..]);
            const prov = (self.snapshotProviderAlloc(a, target_info.pid) catch {
                http.LoopbackServer.writeResponse(a, cfd, 500, "application/json", "{\"error\":\"out of memory\"}");
                return;
            }) orelse {
                http.LoopbackServer.writeResponse(a, cfd, 404, "application/json", "{\"error\":\"unknown provider\"}");
                return;
            };
            defer prov.deinit(a);
            const up_url = blk: {
                const trimmed = std.mem.trimEnd(u8, prov.base_url, "/");
                if (std.ascii.endsWithIgnoreCase(trimmed, "/v1")) {
                    break :blk std.fmt.allocPrint(a, "{s}/messages", .{trimmed}) catch return;
                }
                break :blk std.fmt.allocPrint(a, "{s}/v1/messages", .{trimmed}) catch return;
            };
            defer a.free(up_url);
            var names = ToolNames.init(a);
            defer names.deinit();
            const translated = translateResponsesRequest(a, req.body, .anthropic, &names) catch {
                http.LoopbackServer.writeResponse(a, cfd, 400, "application/json", "{\"error\":\"invalid responses payload\"}");
                return;
            };
            defer a.free(translated);
            var req_hdrs: std.ArrayList(http.HeaderKV) = .empty;
            defer req_hdrs.deinit(a);
            req_hdrs.append(a, .{ .name = "Content-Type", .value = "application/json" }) catch return;
            req_hdrs.append(a, .{ .name = "anthropic-version", .value = "2023-06-01" }) catch return;
            if (prov.api_key.len > 0) {
                req_hdrs.append(a, .{ .name = "x-api-key", .value = prov.api_key }) catch return;
            }
            appendBridgeHeaders(a, &req_hdrs, req, prov.headers, target_info.path_session) catch return;
            if (std.mem.indexOf(u8, translated, "\"stream\":true") != null) {
                relayTranslatedStream(ResponsesSse{ .a = a, .source = .anthropic, .names = &names }, a, cfd, up_url, req_hdrs.items, translated, &self.stopping);
                return;
            }
            const resp = http.fetch(a, .{
                .method = "POST",
                .url = up_url,
                .headers = req_hdrs.items,
                .body = translated,
                .timeout_ms = 60_000,
                .cancel = &self.stopping,
            }) catch {
                http.LoopbackServer.writeResponse(a, cfd, 502, "application/json", "{\"error\":\"upstream unavailable\"}");
                return;
            };
            defer resp.deinit(a);
            const resp_body = if (resp.status >= 200 and resp.status < 300)
                (fromAnthropicResponse(a, resp.body, &names) catch resp.body)
            else
                resp.body;
            defer if (resp_body.ptr != resp.body.ptr) a.free(resp_body);
            http.LoopbackServer.writeResponse(a, cfd, resp.status, "application/json", resp_body);
            return;
        }
        if (std.mem.startsWith(u8, req.target, "/_kephal/codex-chat/")) {
            const target_info = parseBridgeTarget(req.target["/_kephal/codex-chat/".len..]);
            const prov = (self.snapshotProviderAlloc(a, target_info.pid) catch {
                http.LoopbackServer.writeResponse(a, cfd, 500, "application/json", "{\"error\":\"out of memory\"}");
                return;
            }) orelse {
                http.LoopbackServer.writeResponse(a, cfd, 404, "application/json", "{\"error\":\"unknown provider\"}");
                return;
            };
            defer prov.deinit(a);
            const up_url = std.fmt.allocPrint(a, "{s}/chat/completions", .{std.mem.trimEnd(u8, prov.base_url, "/")}) catch return;
            defer a.free(up_url);
            var names = ToolNames.init(a);
            defer names.deinit();
            const translated = translateResponsesRequest(a, req.body, .chat, &names) catch {
                http.LoopbackServer.writeResponse(a, cfd, 400, "application/json", "{\"error\":\"invalid responses payload\"}");
                return;
            };
            defer a.free(translated);
            var req_hdrs: std.ArrayList(http.HeaderKV) = .empty;
            defer req_hdrs.deinit(a);
            req_hdrs.append(a, .{ .name = "Content-Type", .value = "application/json" }) catch return;
            const auth_hdr = if (prov.api_key.len > 0) (std.fmt.allocPrint(a, "Bearer {s}", .{prov.api_key}) catch return) else null;
            defer if (auth_hdr) |ah| a.free(ah);
            if (auth_hdr) |ah| {
                req_hdrs.append(a, .{ .name = "Authorization", .value = ah }) catch return;
            }
            appendBridgeHeaders(a, &req_hdrs, req, prov.headers, target_info.path_session) catch return;
            // Codex asks for a stream; answer with Responses API events as
            // upstream chunks arrive.
            if (std.mem.indexOf(u8, translated, "\"stream\":true") != null) {
                relayTranslatedStream(ResponsesSse{ .a = a, .source = .chat, .names = &names }, a, cfd, up_url, req_hdrs.items, translated, &self.stopping);
                return;
            }
            const resp = fetchBufferedChat(a, .{
                .method = "POST",
                .url = up_url,
                .headers = req_hdrs.items,
                .body = translated,
                .timeout_ms = 60_000,
                .cancel = &self.stopping,
            }) catch {
                http.LoopbackServer.writeResponse(a, cfd, 502, "application/json", "{\"error\":\"upstream unavailable\"}");
                return;
            };
            defer resp.deinit(a);
            if (resp.status != 200) {
                http.LoopbackServer.writeResponse(a, cfd, resp.status, "application/json", resp.body);
                return;
            }
            const body = fromChatResponse(a, resp.body, &names) catch {
                http.LoopbackServer.writeResponse(a, cfd, 502, "application/json", "{\"error\":\"invalid upstream Chat response\"}");
                return;
            };
            defer a.free(body);
            http.LoopbackServer.writeResponse(a, cfd, resp.status, "application/json", body);
            return;
        }
        http.LoopbackServer.writeResponse(a, cfd, 404, "application/json", "{\"error\":\"not found\"}");
    }
};

/// Upper bound for one streamed turn.
const stream_timeout_ms: u32 = 30 * 60_000;
/// An upstream that sends no byte for this long is dropped (Go transport
/// ResponseHeaderTimeout is 120 s).
const upstream_idle_timeout_ms: u32 = 120_000;
/// A client that does not send its request within this time is dropped (Go
/// server ReadHeaderTimeout is 30 s).
const client_read_timeout_ms: u32 = 30_000;
/// Upper bound for a buffered upstream error body.
const max_error_body: usize = 1 << 20;

// Some compatible endpoints reject optional Chat fields. Retry once, only
// after explicit validation failure and before sending any downstream data.
fn compatibleChatBody(a: Allocator, body: []const u8, status: u16, reason: []const u8) !?[]u8 {
    if (status != 400 and status != 422) return null;
    for ([_][]const u8{ "unsupported", "not supported", "does not support", "unknown", "unrecognized", "not permitted", "extra_forbidden", "unexpected", "not allowed" }) |marker| {
        if (std.ascii.findIgnoreCase(reason, marker) != null) break;
    } else return null;
    var parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    var removed = false;
    for ([_][]const u8{ "stream_options", "prompt_cache_key", "reasoning_effort", "parallel_tool_calls" }) |key| {
        if (std.ascii.findIgnoreCase(reason, key) == null and
            !(std.mem.eql(u8, key, "stream_options") and std.ascii.findIgnoreCase(reason, "include_usage") != null)) continue;
        if (parsed.value.object.orderedRemove(key)) removed = true;
    }
    if (!removed) return null;
    return try std.json.Stringify.valueAlloc(a, parsed.value, .{});
}

fn fetchBufferedChat(a: Allocator, opts: http.RequestOptions) !http.Response {
    const resp = try http.fetch(a, opts);
    const body = compatibleChatBody(a, opts.body, resp.status, resp.body) catch return resp;
    if (body) |reduced| {
        defer a.free(reduced);
        resp.deinit(a);
        var retry = opts;
        retry.body = reduced;
        return http.fetch(a, retry);
    }
    return resp;
}

/// Send translated events as they arrive. Only unfinished lines stay in the transport buffer.
fn relayTranslatedStream(translation: anytype, a: Allocator, cfd: std.Io.net.Socket.Handle, url: []const u8, headers: []const http.HeaderKV, body: []const u8, cancel: ?*const std.atomic.Value(bool)) void {
    const Translation = @TypeOf(translation);
    const Relay = struct {
        a: Allocator,
        cfd: std.Io.net.Socket.Handle,
        status: u16 = 0,
        started: bool = false,
        failed: bool = false,
        sse: Translation,
        pending: std.ArrayList(u8) = .empty,
        err_body: std.ArrayList(u8) = .empty,

        fn deinit(self: *@This()) void {
            self.sse.deinit();
            self.pending.deinit(self.a);
            self.err_body.deinit(self.a);
        }
        fn onStatus(ctx: *anyopaque, status: u16) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.status = status;
            if (status == 200 and !self.started) self.start();
        }
        fn onChunk(ctx: *anyopaque, chunk: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.status != 200) {
                const room = max_error_body -| self.err_body.items.len;
                self.err_body.appendSlice(self.a, chunk[0..@min(room, chunk.len)]) catch return false;
                return true;
            }
            self.pending.appendSlice(self.a, chunk) catch return false;
            var used: usize = 0;
            while (std.mem.indexOfScalarPos(u8, self.pending.items, used, '\n')) |nl| {
                self.line(self.pending.items[used..nl]);
                used = nl + 1;
            }
            if (used > 0) self.pending.replaceRangeAssumeCapacity(0, used, &.{});
            return !self.failed;
        }
        fn start(self: *@This()) void {
            self.started = true;
            self.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n");
            if (Translation == ChatToAnthropicSse) {
                const event = Translation.initialEvent();
                self.write(&event);
            }
        }
        fn finish(self: *@This()) void {
            if (self.failed or self.sse.done) return;
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(self.a);
            self.sse.finish(&out) catch {
                self.failed = true;
                return;
            };
            if (out.items.len > 0) self.write(out.items);
        }
        fn line(self: *@This(), raw: []const u8) void {
            if (self.failed or self.sse.done) return;
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(self.a);
            self.sse.feedLine(raw, &out) catch {
                self.failed = true;
                return;
            };
            if (out.items.len > 0) self.write(out.items);
        }
        fn write(self: *@This(), bytes: []const u8) void {
            if (self.failed) return;
            const io = std.Io.Threaded.global_single_threaded.io();
            const stream: std.Io.net.Stream = .{ .socket = .{ .handle = self.cfd, .address = .{ .ip4 = .loopback(0) } } };
            var wbuf: [1024]u8 = undefined;
            var w = stream.writer(io, &wbuf);
            w.interface.writeAll(bytes) catch {
                self.failed = true;
                return;
            };
            w.interface.flush() catch {
                self.failed = true;
            };
        }
    };
    var r: Relay = .{ .a = a, .cfd = cfd, .sse = translation };
    defer r.deinit();
    var fallback: ?[]u8 = null;
    defer if (fallback) |reduced| a.free(reduced);
    while (true) {
        const status = http.fetchStream(a, .{
            .method = "POST",
            .url = url,
            .headers = headers,
            .body = fallback orelse body,
            .timeout_ms = stream_timeout_ms,
            .idle_timeout_ms = upstream_idle_timeout_ms,
            .cancel = cancel,
        }, .{ .ctx = &r, .on_chunk = Relay.onChunk, .on_status = Relay.onStatus }) catch {
            if (!r.started) {
                http.LoopbackServer.writeResponse(a, cfd, 502, "application/json", "{\"error\":\"upstream unavailable\"}");
            } else if (r.status == 200) {
                // Do not guess a final answer for a transport failure.
                r.finish();
            }
            return;
        };
        if (status == 200) break;
        if (!r.started and fallback == null and (Translation == ChatToAnthropicSse or translation.source == .chat)) {
            fallback = compatibleChatBody(a, body, status, r.err_body.items) catch null;
            if (fallback != null) {
                r.err_body.clearRetainingCapacity();
                continue;
            }
        }
        http.LoopbackServer.writeResponse(a, cfd, status, "application/json", r.err_body.items);
        return;
    }
    // An empty response body may skip the status callback.
    if (!r.started) r.start();
    if (r.pending.items.len > 0) r.line(r.pending.items);
    r.finish();
}

fn relayRawPassthroughStream(a: Allocator, cfd: std.Io.net.Socket.Handle, url: []const u8, headers: []const http.HeaderKV, body: []const u8, cancel: ?*const std.atomic.Value(bool)) void {
    const Passthrough = struct {
        a: Allocator,
        cfd: std.Io.net.Socket.Handle,
        status: u16 = 0,
        started: bool = false,
        failed: bool = false,
        err_body: std.ArrayList(u8) = .empty,

        fn onStatus(ctx: *anyopaque, status: u16) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.status = status;
            if (status == 200 and !self.started) {
                self.started = true;
                self.writeRaw("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n");
            }
        }
        fn onChunk(ctx: *anyopaque, chunk: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.status != 200) {
                const room = max_error_body -| self.err_body.items.len;
                self.err_body.appendSlice(self.a, chunk[0..@min(room, chunk.len)]) catch return false;
                return true;
            }
            self.writeRaw(chunk);
            return !self.failed;
        }
        fn writeRaw(self: *@This(), bytes: []const u8) void {
            if (self.failed or bytes.len == 0) return;
            const io = std.Io.Threaded.global_single_threaded.io();
            const stream: std.Io.net.Stream = .{ .socket = .{ .handle = self.cfd, .address = .{ .ip4 = .loopback(0) } } };
            var wbuf: [2048]u8 = undefined;
            var w = stream.writer(io, &wbuf);
            w.interface.writeAll(bytes) catch {
                self.failed = true;
                return;
            };
            w.interface.flush() catch {
                self.failed = true;
            };
        }
    };
    var pt: Passthrough = .{ .a = a, .cfd = cfd };
    defer pt.err_body.deinit(a);
    const status = http.fetchStream(a, .{
        .method = "POST",
        .url = url,
        .headers = headers,
        .body = body,
        .timeout_ms = stream_timeout_ms,
        .idle_timeout_ms = upstream_idle_timeout_ms,
        .cancel = cancel,
    }, .{ .ctx = &pt, .on_chunk = Passthrough.onChunk, .on_status = Passthrough.onStatus }) catch {
        if (!pt.started) http.LoopbackServer.writeResponse(a, cfd, 502, "application/json", "{\"error\":\"upstream unavailable\"}");
        return;
    };
    if (status != 200) {
        http.LoopbackServer.writeResponse(a, cfd, status, "application/json", pt.err_body.items);
    }
}

/// Translates an OpenAI Responses request body into an Anthropic `/v1/messages` payload,
/// preserving system/developer instructions, function `tools`, `tool_choice`, `function_call`
/// (`tool_use`), `function_call_output` (`tool_result`), text, and input images while
/// coalescing consecutive same-role turns into single Anthropic messages.
pub fn translateResponsesToAnthropicRequestAlloc(a: Allocator, responses_body: []const u8) ![]u8 {
    var names = ToolNames.init(a);
    defer names.deinit();
    return translateResponsesRequest(a, responses_body, .anthropic, &names);
}

fn copyRequestFields(a: Allocator, rb: *shared.json_raw.RawBuilder, first: *bool, obj: std.json.ObjectMap, keys: []const []const u8) !void {
    for (keys) |key| {
        const v = obj.get(key) orelse continue;
        if (v == .null) continue;
        const raw = try std.json.Stringify.valueAlloc(a, v, .{});
        defer a.free(raw);
        try rb.fieldRaw(a, first, key, raw);
    }
}

fn anthropicRequestAlloc(a: Allocator, obj: std.json.ObjectMap) ![]u8 {
    var sys_buf: std.ArrayList(u8) = .empty;
    defer sys_buf.deinit(a);
    if (obj.get("instructions")) |ins| if (ins == .string and ins.string.len > 0) {
        try sys_buf.appendSlice(a, ins.string);
    };
    if (obj.get("input")) |inp| if (inp == .array) {
        for (inp.array.items) |item| {
            if (item != .object) continue;
            const role_raw = if (item.object.get("role")) |r| (if (r == .string) r.string else "") else "";
            if (!std.ascii.eqlIgnoreCase(role_raw, "system") and !std.ascii.eqlIgnoreCase(role_raw, "developer")) continue;
            if (item.object.get("content")) |cv| switch (cv) {
                .string => |s| if (s.len > 0) {
                    if (sys_buf.items.len > 0) try sys_buf.appendSlice(a, "\n\n");
                    try sys_buf.appendSlice(a, s);
                },
                .array => |carr| for (carr.items) |part| if (part == .object) {
                    if (part.object.get("text")) |tv| if (tv == .string and tv.string.len > 0) {
                        if (sys_buf.items.len > 0) try sys_buf.appendSlice(a, "\n\n");
                        try sys_buf.appendSlice(a, tv.string);
                    };
                },
                else => {},
            };
        }
    };

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    var first = true;
    try rb.beginObject(a);
    if (obj.get("model")) |m| if (m == .string) try rb.fieldString(a, &first, "model", m.string);
    const max_out: i64 = if (obj.get("max_output_tokens")) |mt| (if (mt == .integer and mt.integer > 0) mt.integer else 8192) else 8192;
    try rb.fieldInt(a, &first, "max_tokens", max_out);
    const stream = if (obj.get("stream")) |s| (s == .bool and s.bool) else false;
    try rb.fieldBool(a, &first, "stream", stream);
    try copyRequestFields(a, &rb, &first, obj, &.{ "temperature", "top_p", "cache_control" });
    if (sys_buf.items.len > 0) {
        try rb.fieldString(a, &first, "system", sys_buf.items);
    }

    // Translate OpenAI Responses `tools` (both flat `{type:"function",name,description,parameters}`
    // and nested `{type:"function",function:{...}}`) to Anthropic `tools`.
    if (obj.get("tools")) |tv| if (tv == .array and tv.array.items.len > 0) {
        var tools_rb: shared.json_raw.RawBuilder = .{};
        defer tools_rb.deinit(a);
        var tf = true;
        var tool_count: usize = 0;
        for (tv.array.items) |t_item| {
            if (t_item != .object) continue;
            const fn_obj = if (t_item.object.get("function")) |fv| (if (fv == .object) fv.object else t_item.object) else t_item.object;
            const tname = if (fn_obj.get("name")) |v| (if (v == .string) v.string else "") else "";
            if (tname.len == 0) continue;
            const tdesc = if (fn_obj.get("description")) |v| (if (v == .string) v.string else "") else "";
            const schema_raw = if (fn_obj.get("parameters")) |pv|
                (if (pv == .object) try std.json.Stringify.valueAlloc(a, pv, .{}) else try a.dupe(u8, "{\"type\":\"object\",\"properties\":{}}"))
            else
                try a.dupe(u8, "{\"type\":\"object\",\"properties\":{}}");
            defer a.free(schema_raw);
            if (!tf) try tools_rb.appendByte(a, ',') else tf = false;
            var bf = true;
            try tools_rb.beginObject(a);
            try tools_rb.fieldString(a, &bf, "name", tname);
            if (tdesc.len > 0) try tools_rb.fieldString(a, &bf, "description", tdesc);
            try tools_rb.fieldRaw(a, &bf, "input_schema", schema_raw);
            try tools_rb.endObject(a);
            tool_count += 1;
        }
        if (tool_count > 0) {
            try rb.fieldKey(a, &first, "tools");
            try rb.beginArray(a);
            try rb.appendRaw(a, tools_rb.bytes());
            try rb.endArray(a);
        }
    };

    if (obj.get("tool_choice")) |tcv| switch (tcv) {
        .string => |s| {
            if (std.ascii.eqlIgnoreCase(s, "auto")) {
                try rb.fieldRaw(a, &first, "tool_choice", "{\"type\":\"auto\"}");
            } else if (std.ascii.eqlIgnoreCase(s, "required")) {
                try rb.fieldRaw(a, &first, "tool_choice", "{\"type\":\"any\"}");
            } else if (std.ascii.eqlIgnoreCase(s, "none")) {
                try rb.fieldRaw(a, &first, "tool_choice", "{\"type\":\"none\"}");
            }
        },
        .object => |tco| {
            const fn_obj = if (tco.get("function")) |fv| (if (fv == .object) fv.object else tco) else tco;
            if (fn_obj.get("name")) |nv| if (nv == .string and nv.string.len > 0) {
                try rb.fieldKey(a, &first, "tool_choice");
                var cf = true;
                try rb.beginObject(a);
                try rb.fieldString(a, &cf, "type", "tool");
                try rb.fieldString(a, &cf, "name", nv.string);
                try rb.endObject(a);
            };
        },
        else => {},
    };

    const MsgWriter = struct {
        a: Allocator,
        rb: *shared.json_raw.RawBuilder,
        cur_role: ?[]const u8 = null,
        msg_first: bool = true,
        blk_first: bool = true,

        fn beginBlock(self: *@This(), role: []const u8) !void {
            if (self.cur_role) |cr| {
                if (!std.mem.eql(u8, cr, role)) {
                    try self.rb.endArray(self.a);
                    try self.rb.endObject(self.a);
                    self.cur_role = null;
                }
            }
            if (self.cur_role == null) {
                if (!self.msg_first) try self.rb.appendByte(self.a, ',') else self.msg_first = false;
                var rf = true;
                try self.rb.beginObject(self.a);
                try self.rb.fieldString(self.a, &rf, "role", role);
                try self.rb.fieldKey(self.a, &rf, "content");
                try self.rb.beginArray(self.a);
                self.cur_role = role;
                self.blk_first = true;
            }
            if (!self.blk_first) try self.rb.appendByte(self.a, ',') else self.blk_first = false;
        }

        fn finish(self: *@This()) !void {
            if (self.cur_role != null) {
                try self.rb.endArray(self.a);
                try self.rb.endObject(self.a);
                self.cur_role = null;
            }
        }
    };

    try rb.fieldKey(a, &first, "messages");
    try rb.beginArray(a);
    var mw: MsgWriter = .{ .a = a, .rb = &rb };
    if (obj.get("input")) |inp| {
        switch (inp) {
            .string => |txt| if (txt.len > 0) {
                try mw.beginBlock("user");
                var bf = true;
                try rb.beginObject(a);
                try rb.fieldString(a, &bf, "type", "text");
                try rb.fieldString(a, &bf, "text", txt);
                try rb.endObject(a);
            },
            .array => |arr| for (arr.items) |item| {
                if (item != .object) continue;
                const itype = if (item.object.get("type")) |tv| (if (tv == .string) tv.string else "") else "";
                if (std.mem.eql(u8, itype, "function_call")) {
                    const cname = if (item.object.get("name")) |v| (if (v == .string) v.string else "") else "";
                    if (cname.len == 0) continue;
                    const cid = if (item.object.get("call_id")) |v|
                        (if (v == .string and v.string.len > 0) v.string else "toolu_kephal")
                    else if (item.object.get("id")) |v|
                        (if (v == .string and v.string.len > 0) v.string else "toolu_kephal")
                    else
                        "toolu_kephal";
                    var input_owned: ?[]u8 = null;
                    defer if (input_owned) |io_buf| a.free(io_buf);
                    var input_raw: []const u8 = "{}";
                    if (item.object.get("arguments")) |av| switch (av) {
                        .string => |s| {
                            const trimmed = std.mem.trim(u8, s, " \t\r\n");
                            if (trimmed.len > 0) {
                                if (std.json.parseFromSlice(std.json.Value, a, trimmed, .{})) |ap| {
                                    defer ap.deinit();
                                    if (ap.value == .object) input_raw = trimmed;
                                } else |_| {}
                            }
                        },
                        .object => {
                            input_owned = try std.json.Stringify.valueAlloc(a, av, .{});
                            input_raw = input_owned.?;
                        },
                        else => {},
                    };
                    try mw.beginBlock("assistant");
                    var bf = true;
                    try rb.beginObject(a);
                    try rb.fieldString(a, &bf, "type", "tool_use");
                    try rb.fieldString(a, &bf, "id", cid);
                    try rb.fieldString(a, &bf, "name", cname);
                    try rb.fieldRaw(a, &bf, "input", input_raw);
                    try rb.endObject(a);
                    continue;
                }
                if (std.mem.eql(u8, itype, "function_call_output")) {
                    const cid = if (item.object.get("call_id")) |v|
                        (if (v == .string and v.string.len > 0) v.string else "toolu_kephal")
                    else if (item.object.get("id")) |v|
                        (if (v == .string and v.string.len > 0) v.string else "toolu_kephal")
                    else
                        "toolu_kephal";
                    var out_txt: std.ArrayList(u8) = .empty;
                    defer out_txt.deinit(a);
                    if (item.object.get("output")) |ov| switch (ov) {
                        .string => |s| try out_txt.appendSlice(a, s),
                        .array => |oarr| for (oarr.items) |op| if (op == .object) {
                            if (op.object.get("text")) |tv| if (tv == .string) {
                                if (out_txt.items.len > 0) try out_txt.append(a, '\n');
                                try out_txt.appendSlice(a, tv.string);
                            };
                        },
                        .object => {
                            const js = try std.json.Stringify.valueAlloc(a, ov, .{});
                            defer a.free(js);
                            try out_txt.appendSlice(a, js);
                        },
                        else => {},
                    };
                    try mw.beginBlock("user");
                    var bf = true;
                    try rb.beginObject(a);
                    try rb.fieldString(a, &bf, "type", "tool_result");
                    try rb.fieldString(a, &bf, "tool_use_id", cid);
                    try rb.fieldString(a, &bf, "content", out_txt.items);
                    try rb.endObject(a);
                    continue;
                }

                const role_raw = if (item.object.get("role")) |r| (if (r == .string) r.string else "user") else "user";
                if (std.ascii.eqlIgnoreCase(role_raw, "system") or std.ascii.eqlIgnoreCase(role_raw, "developer")) continue;
                const role = if (std.ascii.eqlIgnoreCase(role_raw, "assistant")) "assistant" else "user";
                if (item.object.get("content")) |cv| switch (cv) {
                    .string => |s| if (s.len > 0) {
                        try mw.beginBlock(role);
                        var bf = true;
                        try rb.beginObject(a);
                        try rb.fieldString(a, &bf, "type", "text");
                        try rb.fieldString(a, &bf, "text", s);
                        try rb.endObject(a);
                    },
                    .array => |carr| for (carr.items) |part| if (part == .object) {
                        const ptype = if (part.object.get("type")) |v| (if (v == .string) v.string else "") else "";
                        if (std.mem.eql(u8, ptype, "input_image")) {
                            const url_str: []const u8 = if (part.object.get("image_url")) |iv| switch (iv) {
                                .string => |s| s,
                                .object => |io_obj| if (io_obj.get("url")) |u| (if (u == .string) u.string else "") else "",
                                else => "",
                            } else "";
                            if (std.mem.startsWith(u8, url_str, "data:")) {
                                if (std.mem.indexOf(u8, url_str, ";base64,")) |sep| {
                                    const media_type = if (sep > 5) url_str[5..sep] else "image/png";
                                    const b64 = url_str[sep + ";base64,".len ..];
                                    if (b64.len > 0) {
                                        try mw.beginBlock(role);
                                        var bf = true;
                                        try rb.beginObject(a);
                                        try rb.fieldString(a, &bf, "type", "image");
                                        try rb.fieldKey(a, &bf, "source");
                                        var sf = true;
                                        try rb.beginObject(a);
                                        try rb.fieldString(a, &sf, "type", "base64");
                                        try rb.fieldString(a, &sf, "media_type", media_type);
                                        try rb.fieldString(a, &sf, "data", b64);
                                        try rb.endObject(a);
                                        try rb.endObject(a);
                                    }
                                }
                            } else if (url_str.len > 0) {
                                try mw.beginBlock(role);
                                var bf = true;
                                try rb.beginObject(a);
                                try rb.fieldString(a, &bf, "type", "image");
                                try rb.fieldKey(a, &bf, "source");
                                var sf = true;
                                try rb.beginObject(a);
                                try rb.fieldString(a, &sf, "type", "url");
                                try rb.fieldString(a, &sf, "url", url_str);
                                try rb.endObject(a);
                                try rb.endObject(a);
                            }
                        } else if (part.object.get("text")) |tv| if (tv == .string and tv.string.len > 0) {
                            try mw.beginBlock(role);
                            var bf = true;
                            try rb.beginObject(a);
                            try rb.fieldString(a, &bf, "type", "text");
                            try rb.fieldString(a, &bf, "text", tv.string);
                            try rb.endObject(a);
                        };
                    },
                    else => {},
                };
            },
            else => {},
        }
    }
    try mw.finish();
    try rb.endArray(a);
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

// Some compatible endpoints ignore stream=true and send one JSON response.
fn streamPayload(raw: []const u8, accept_json: bool) ?[]const u8 {
    const line = std.mem.trim(u8, raw, " \t\r");
    if (std.mem.startsWith(u8, line, "data:")) return std.mem.trimStart(u8, line[5..], " \t");
    if (accept_json and std.mem.startsWith(u8, line, "{")) return line;
    return null;
}

fn chatText(obj: std.json.ObjectMap) []const u8 {
    const text = shared.fields.string(obj, "content");
    return if (text.len > 0) text else shared.fields.string(obj, "refusal");
}

fn chatReasoning(obj: std.json.ObjectMap) []const u8 {
    for ([_][]const u8{ "reasoning_content", "reasoning", "reasoning_text" }) |key| {
        const text = shared.fields.string(obj, key);
        if (text.len > 0) return text;
    }
    return "";
}

fn appendEvent(a: Allocator, out: *std.ArrayList(u8), payload: anytype) !void {
    const json = try std.json.Stringify.valueAlloc(a, payload, .{});
    defer a.free(json);
    try out.appendSlice(a, "event: ");
    try out.appendSlice(a, payload.type);
    try out.appendSlice(a, "\ndata: ");
    try out.appendSlice(a, json);
    try out.appendSlice(a, "\n\n");
}

fn messagePhase(obj: std.json.ObjectMap) ?shared.protocol.AssistantPhase {
    return std.meta.stringToEnum(shared.protocol.AssistantPhase, shared.fields.string(obj, "phase"));
}

/// Buffered replies share the same item serialization and usage accounting as SSE.
pub fn translateAnthropicResponseToResponsesAlloc(a: Allocator, anth_body: []const u8) ![]u8 {
    return fromAnthropicResponse(a, anth_body, null);
}

fn fromAnthropicResponse(a: Allocator, anth_body: []const u8, names: ?*const ToolNames) ![]u8 {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, anth_body, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidAnthropicBody;
    const obj = parsed.value.object;
    var sse: ResponsesSse = .{ .a = a, .names = names };
    defer sse.deinit();
    try sse.identity(obj);
    try sse.stop_reason.appendSlice(a, shared.fields.string(obj, "stop_reason"));
    sse.usage.observe(obj, .anthropic);
    if (obj.get("content")) |content| if (content == .array) {
        for (content.array.items, 0..) |part, index| {
            if (part != .object) continue;
            const o = part.object;
            const kind = shared.fields.string(o, "type");
            if (std.mem.eql(u8, kind, "text")) {
                const blk = try sse.newBlock(.text, @intCast(index));
                blk.phase = messagePhase(o);
                try blk.buf.appendSlice(a, shared.fields.string(o, "text"));
            } else if (std.mem.eql(u8, kind, "thinking")) {
                const text = shared.fields.string(o, "thinking");
                if (text.len > 0) {
                    const blk = try sse.newBlock(.reasoning, @intCast(index));
                    try blk.buf.appendSlice(a, text);
                }
            } else if (std.mem.eql(u8, kind, "tool_use")) {
                const name = shared.fields.string(o, "name");
                if (name.len == 0) continue;
                const blk = try sse.newTool(@intCast(index), shared.fields.string(o, "id"), name);
                if (o.get("input")) |v| {
                    const args = try std.json.Stringify.valueAlloc(a, v, .{});
                    defer a.free(args);
                    try blk.buf.appendSlice(a, args);
                }
            } else continue;
            if (sse.incompleteReason() != null and index + 1 == content.array.items.len and sse.blocks.items.len > 0)
                sse.blocks.items[sse.blocks.items.len - 1].item_incomplete = true;
        }
    };
    return sse.bufferedResponse();
}

fn translateChatResponseToResponsesAlloc(a: Allocator, chat_body: []const u8) ![]u8 {
    return fromChatResponse(a, chat_body, null);
}

fn fromChatResponse(a: Allocator, chat_body: []const u8, names: ?*const ToolNames) ![]u8 {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, chat_body, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidChatBody;
    var sse: ResponsesSse = .{ .a = a, .source = .chat, .names = names };
    defer sse.deinit();
    var events: std.ArrayList(u8) = .empty;
    defer events.deinit(a);
    try sse.feedChat(parsed.value.object, &events);
    if (!sse.done) try sse.finishChat(&events);
    if (sse.done) return error.InvalidChatBody;
    if (sse.incompleteReason() != null and sse.blocks.items.len > 0)
        sse.blocks.items[sse.blocks.items.len - 1].item_incomplete = true;
    return sse.bufferedResponse();
}

/// Emit the same Responses item lifecycle for Chat Completions and Anthropic Messages.
const ResponsesSse = struct {
    const BlockKind = enum { text, tool_use, reasoning };
    const Block = struct {
        anth_index: i64,
        output_index: usize,
        kind: BlockKind,
        id: [36]u8,
        phase: ?shared.protocol.AssistantPhase = null,
        closed: bool = false,
        item_incomplete: bool = false,
        call_id: std.ArrayList(u8) = .empty,
        name: std.ArrayList(u8) = .empty,
        buf: std.ArrayList(u8) = .empty,

        fn deinit(self: *Block, a: Allocator) void {
            self.call_id.deinit(a);
            self.name.deinit(a);
            self.buf.deinit(a);
        }
    };

    a: Allocator,
    source: enum { anthropic, chat } = .anthropic,
    names: ?*const ToolNames = null,
    tool_slots: std.ArrayList(ChatToolSlot) = .empty,
    resp_id: std.ArrayList(u8) = .empty,
    model: std.ArrayList(u8) = .empty,
    stop_reason: std.ArrayList(u8) = .empty,
    usage: BridgeUsage = .{},
    chat_phase: ?shared.protocol.AssistantPhase = null,
    terminal_seen: bool = false,
    created_sent: bool = false,
    done: bool = false,
    last_started_is_tracked: bool = false,
    pending_close_index: ?usize = null,
    blocks: std.ArrayList(Block) = .empty,

    fn deinit(self: *ResponsesSse) void {
        for (self.tool_slots.items) |*slot| slot.deinit(self.a);
        self.tool_slots.deinit(self.a);
        self.resp_id.deinit(self.a);
        self.model.deinit(self.a);
        self.stop_reason.deinit(self.a);
        for (self.blocks.items) |*blk| blk.deinit(self.a);
        self.blocks.deinit(self.a);
    }

    fn incompleteReason(self: *const ResponsesSse) ?[]const u8 {
        if (std.mem.eql(u8, self.stop_reason.items, "max_tokens") or std.mem.eql(u8, self.stop_reason.items, "length")) return "max_output_tokens";
        if (std.mem.eql(u8, self.stop_reason.items, "refusal") or std.mem.eql(u8, self.stop_reason.items, "content_filter")) return "content_filter";
        return null;
    }

    fn isBlockTruncatedTool(self: *const ResponsesSse, blk: *const Block) bool {
        if (blk.kind != .tool_use or blk.buf.items.len == 0) return false;
        if (std.json.parseFromSlice(std.json.Value, self.a, blk.buf.items, .{})) |p| {
            p.deinit();
            return false;
        } else |_| return true;
    }

    fn identity(self: *ResponsesSse, obj: std.json.ObjectMap) !void {
        try self.resp_id.appendSlice(self.a, shared.fields.string(obj, "id"));
        try self.model.appendSlice(self.a, shared.fields.string(obj, "model"));
    }

    fn writeToolName(self: *const ResponsesSse, rb: *shared.json_raw.RawBuilder, first: *bool, name: []const u8) !void {
        if (self.names) |names| if (names.lookup(name)) |original| {
            try rb.fieldString(self.a, first, "name", original.name);
            try rb.fieldString(self.a, first, "namespace", original.namespace);
            try rb.fieldRaw(self.a, first, "encrypted_function_args", "[]");
            return;
        };
        try rb.fieldString(self.a, first, "name", name);
    }

    // An output index restarts at zero for every HTTP response. Codex and
    // Kephal key items by ID across all tool rounds in the same turn.
    fn newBlock(self: *ResponsesSse, kind: BlockKind, index: i64) !*Block {
        const output_index = self.blocks.items.len;
        const id = switch (kind) {
            .text => nextWireId("msg_"),
            .tool_use => nextWireId("fc_k"),
            .reasoning => nextWireId("rs_k"),
        };
        try self.blocks.append(self.a, .{ .anth_index = index, .output_index = output_index, .kind = kind, .id = id });
        self.last_started_is_tracked = true;
        return &self.blocks.items[output_index];
    }

    fn newTool(self: *ResponsesSse, index: i64, call_id: []const u8, name: []const u8) !*Block {
        const blk = try self.newBlock(.tool_use, index);
        try blk.call_id.appendSlice(self.a, if (call_id.len == 0) &nextWireId("call_") else call_id);
        try blk.name.appendSlice(self.a, name);
        return blk;
    }

    fn markLastText(self: *ResponsesSse, phase: shared.protocol.AssistantPhase) void {
        var i = self.blocks.items.len;
        while (i > 0) {
            i -= 1;
            const blk = &self.blocks.items[i];
            if (blk.kind == .reasoning) continue;
            if (blk.kind == .text and blk.phase == null) blk.phase = phase;
            return;
        }
    }

    fn bufferedResponse(self: *ResponsesSse) ![]u8 {
        if (self.resp_id.items.len == 0) try self.resp_id.appendSlice(self.a, &nextWireId("resp_"));
        var has_later_item = false;
        var i = self.blocks.items.len;
        while (i > 0) {
            i -= 1;
            const blk = &self.blocks.items[i];
            if (blk.kind == .reasoning) continue;
            if (blk.kind == .text and blk.phase == null) {
                if (has_later_item) blk.phase = .commentary else if (self.incompleteReason() == null) blk.phase = .final_answer;
            }
            has_later_item = true;
        }
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(self.a);
        try self.writeResponse(&rb, true);
        return rb.buf.toOwnedSlice(self.a);
    }

    fn ensureCreated(self: *ResponsesSse, out: *std.ArrayList(u8)) !void {
        if (self.created_sent) return;
        if (self.resp_id.items.len == 0) try self.resp_id.appendSlice(self.a, &nextWireId("resp_"));
        self.created_sent = true;
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(self.a);
        try rb.appendRaw(self.a, "event: response.created\ndata: ");
        var f = true;
        try rb.beginObject(self.a);
        try rb.fieldString(self.a, &f, "type", "response.created");
        try rb.fieldKey(self.a, &f, "response");
        var rf = true;
        try rb.beginObject(self.a);
        try rb.fieldString(self.a, &rf, "id", self.resp_id.items);
        try rb.fieldString(self.a, &rf, "object", "response");
        try rb.fieldString(self.a, &rf, "status", "in_progress");
        if (self.model.items.len > 0) try rb.fieldString(self.a, &rf, "model", self.model.items);
        try rb.fieldRaw(self.a, &rf, "output", "[]");
        try rb.endObject(self.a);
        try rb.endObject(self.a);
        try rb.appendRaw(self.a, "\n\n");
        try out.appendSlice(self.a, rb.bytes());
    }

    fn findBlock(self: *ResponsesSse, anth_index: i64) ?*Block {
        for (self.blocks.items) |*blk| {
            if (blk.anth_index == anth_index) return blk;
        }
        return null;
    }

    fn appendItemJson(self: *ResponsesSse, rb: *shared.json_raw.RawBuilder, blk: *const Block, status_str: []const u8) !void {
        switch (blk.kind) {
            .text => {
                const item_id = &blk.id;
                var mf = true;
                try rb.beginObject(self.a);
                try rb.fieldString(self.a, &mf, "id", item_id);
                try rb.fieldString(self.a, &mf, "type", "message");
                try rb.fieldString(self.a, &mf, "status", status_str);
                try rb.fieldString(self.a, &mf, "role", "assistant");
                if (blk.phase) |phase| try rb.fieldString(self.a, &mf, "phase", @tagName(phase));
                try rb.fieldKey(self.a, &mf, "content");
                try rb.beginArray(self.a);
                var pf = true;
                try rb.beginObject(self.a);
                try rb.fieldString(self.a, &pf, "type", "output_text");
                try rb.fieldString(self.a, &pf, "text", blk.buf.items);
                try rb.fieldRaw(self.a, &pf, "annotations", "[]");
                try rb.endObject(self.a);
                try rb.endArray(self.a);
                try rb.endObject(self.a);
            },
            .reasoning => {
                const item = try std.json.Stringify.valueAlloc(self.a, .{
                    .id = @as([]const u8, &blk.id),
                    .type = "reasoning",
                    .status = status_str,
                    .summary = .{.{ .type = "summary_text", .text = blk.buf.items }},
                }, .{});
                defer self.a.free(item);
                try rb.appendRaw(self.a, item);
            },
            .tool_use => {
                const item_id = &blk.id;
                const args = if (blk.buf.items.len > 0) blk.buf.items else "{}";
                var ff = true;
                try rb.beginObject(self.a);
                try rb.fieldString(self.a, &ff, "id", item_id);
                try rb.fieldString(self.a, &ff, "type", "function_call");
                try rb.fieldString(self.a, &ff, "status", status_str);
                try rb.fieldString(self.a, &ff, "call_id", blk.call_id.items);
                try self.writeToolName(rb, &ff, blk.name.items);
                try rb.fieldString(self.a, &ff, "arguments", args);
                try rb.endObject(self.a);
            },
        }
    }

    fn closeBlock(self: *ResponsesSse, blk: *Block, out: *std.ArrayList(u8), force_incomplete: bool) !void {
        if (blk.closed) return;
        blk.closed = true;
        blk.item_incomplete = force_incomplete or self.isBlockTruncatedTool(blk);
        switch (blk.kind) {
            .text => {
                const item_id = &blk.id;
                {
                    var rb: shared.json_raw.RawBuilder = .{};
                    defer rb.deinit(self.a);
                    try rb.appendRaw(self.a, "event: response.output_text.done\ndata: ");
                    var f = true;
                    try rb.beginObject(self.a);
                    try rb.fieldString(self.a, &f, "type", "response.output_text.done");
                    try rb.fieldString(self.a, &f, "item_id", item_id);
                    try rb.fieldInt(self.a, &f, "output_index", blk.output_index);
                    try rb.fieldInt(self.a, &f, "content_index", 0);
                    try rb.fieldString(self.a, &f, "text", blk.buf.items);
                    try rb.endObject(self.a);
                    try rb.appendRaw(self.a, "\n\n");
                    try out.appendSlice(self.a, rb.bytes());
                }
                {
                    var rb: shared.json_raw.RawBuilder = .{};
                    defer rb.deinit(self.a);
                    try rb.appendRaw(self.a, "event: response.content_part.done\ndata: ");
                    var f = true;
                    try rb.beginObject(self.a);
                    try rb.fieldString(self.a, &f, "type", "response.content_part.done");
                    try rb.fieldString(self.a, &f, "item_id", item_id);
                    try rb.fieldInt(self.a, &f, "output_index", blk.output_index);
                    try rb.fieldInt(self.a, &f, "content_index", 0);
                    try rb.fieldKey(self.a, &f, "part");
                    var pf = true;
                    try rb.beginObject(self.a);
                    try rb.fieldString(self.a, &pf, "type", "output_text");
                    try rb.fieldString(self.a, &pf, "text", blk.buf.items);
                    try rb.fieldRaw(self.a, &pf, "annotations", "[]");
                    try rb.endObject(self.a);
                    try rb.endObject(self.a);
                    try rb.appendRaw(self.a, "\n\n");
                    try out.appendSlice(self.a, rb.bytes());
                }
            },
            .reasoning => {
                try appendEvent(self.a, out, .{
                    .type = "response.reasoning_summary_text.done",
                    .item_id = @as([]const u8, &blk.id),
                    .output_index = blk.output_index,
                    .summary_index = 0,
                    .text = blk.buf.items,
                });
                try appendEvent(self.a, out, .{
                    .type = "response.reasoning_summary_part.done",
                    .item_id = @as([]const u8, &blk.id),
                    .output_index = blk.output_index,
                    .summary_index = 0,
                    .part = .{ .type = "summary_text", .text = blk.buf.items },
                });
            },
            .tool_use => {
                const item_id = &blk.id;
                const args = if (blk.buf.items.len > 0) blk.buf.items else "{}";
                var rb: shared.json_raw.RawBuilder = .{};
                defer rb.deinit(self.a);
                try rb.appendRaw(self.a, "event: response.function_call_arguments.done\ndata: ");
                var f = true;
                try rb.beginObject(self.a);
                try rb.fieldString(self.a, &f, "type", "response.function_call_arguments.done");
                try rb.fieldString(self.a, &f, "item_id", item_id);
                try rb.fieldInt(self.a, &f, "output_index", blk.output_index);
                try rb.fieldString(self.a, &f, "call_id", blk.call_id.items);
                try self.writeToolName(&rb, &f, blk.name.items);
                try rb.fieldString(self.a, &f, "arguments", args);
                try rb.endObject(self.a);
                try rb.appendRaw(self.a, "\n\n");
                try out.appendSlice(self.a, rb.bytes());
            },
        }
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(self.a);
        try rb.appendRaw(self.a, "event: response.output_item.done\ndata: ");
        var f = true;
        try rb.beginObject(self.a);
        try rb.fieldString(self.a, &f, "type", "response.output_item.done");
        try rb.fieldInt(self.a, &f, "output_index", blk.output_index);
        const close_status: []const u8 = if (blk.item_incomplete) "incomplete" else "completed";
        try rb.fieldKey(self.a, &f, "item");
        try self.appendItemJson(&rb, blk, close_status);
        try rb.endObject(self.a);
        try rb.appendRaw(self.a, "\n\n");
        try out.appendSlice(self.a, rb.bytes());
    }

    fn flushPendingClose(self: *ResponsesSse, out: *std.ArrayList(u8), force_incomplete: bool) !void {
        if (self.pending_close_index) |pi| {
            self.pending_close_index = null;
            if (pi < self.blocks.items.len) {
                try self.closeBlock(&self.blocks.items[pi], out, force_incomplete);
            }
        }
    }

    /// Unlike Anthropic, Chat has no explicit content block boundaries. Start a
    /// message on its first visible delta, then close it before any tool items.
    fn feedChat(self: *ResponsesSse, obj: std.json.ObjectMap, out: *std.ArrayList(u8)) !void {
        if (!self.created_sent) {
            try self.identity(obj);
            try self.ensureCreated(out);
        }
        if (obj.get("error")) |e| if (e != .null) {
            return self.failResponse(out, "provider_error", "Chat provider reported an error while streaming the reply.");
        };
        // A final usage packet can have an empty choices array.
        self.usage.observe(obj, .chat);
        const choices = obj.get("choices") orelse return;
        if (choices != .array or choices.array.items.len == 0 or choices.array.items[0] != .object) return;
        const choice = choices.array.items[0].object;
        const reason = shared.fields.string(choice, "finish_reason");
        if (reason.len != 0) {
            self.stop_reason.clearRetainingCapacity();
            try self.stop_reason.appendSlice(self.a, reason);
        }
        const delta = choice.get("delta") orelse choice.get("message") orelse return;
        if (delta != .object) return;
        const phase = messagePhase(delta.object) orelse messagePhase(choice);
        if (phase != null) self.chat_phase = phase;
        const reasoning = chatReasoning(delta.object);
        if (reasoning.len > 0) try self.reasoningDelta(-1, reasoning, out);
        const text = chatText(delta.object);
        if (text.len > 0) {
            if (self.findBlock(-1)) |blk| try self.closeBlock(blk, out, false);
            if (self.findBlock(0) == null) try self.beginText(0, self.chat_phase, out);
            try self.textDelta(self.findBlock(0).?, text, out);
        }
        if (self.chat_phase) |known| {
            if (self.findBlock(0)) |blk| blk.phase = known;
        }
        if (delta.object.get("tool_calls")) |calls| if (calls == .array) {
            for (calls.array.items, 0..) |call, i| {
                if (call == .object) try addChatToolCall(self.a, &self.tool_slots, call.object, @intCast(i));
            }
        };
    }

    fn failResponse(self: *ResponsesSse, out: *std.ArrayList(u8), code: []const u8, message: []const u8) !void {
        self.done = true;
        try self.ensureCreated(out);
        const event = try std.json.Stringify.valueAlloc(self.a, .{
            .type = "response.failed",
            .response = .{
                .id = self.resp_id.items,
                .object = "response",
                .status = "failed",
                .@"error" = .{ .code = code, .message = message },
            },
        }, .{});
        defer self.a.free(event);
        try out.appendSlice(self.a, "event: response.failed\ndata: ");
        try out.appendSlice(self.a, event);
        try out.appendSlice(self.a, "\n\n");
    }

    fn finishChat(self: *ResponsesSse, out: *std.ArrayList(u8)) !void {
        const truncated = self.incompleteReason() != null;
        const text = if (self.findBlock(0)) |blk| blk.buf.items else "";
        if (!truncated and self.tool_slots.items.len == 0 and std.mem.trim(u8, text, " \t\r\n").len == 0) {
            return self.failResponse(out, "empty_response", "Chat provider returned no assistant text or tool calls.");
        }
        // Parallel Chat calls can interleave across packets. Codex consumes one
        // active output item at a time, so publish each complete call in order.
        if (self.tool_slots.items.len == 0) return;
        self.markLastText(.commentary);
        for (self.blocks.items) |*blk| try self.closeBlock(blk, out, false);
        for (self.tool_slots.items) |call| {
            if (call.name.items.len == 0) return self.failResponse(out, "invalid_tool_call", "Chat provider returned a tool call with no name.");
            try self.beginTool(call.slot, call.id.items, call.name.items, out);
            const blk = &self.blocks.items[self.blocks.items.len - 1];
            if (call.args.items.len > 0) try self.toolDelta(blk, call.args.items, out);
            try self.closeBlock(blk, out, truncated);
        }
    }

    fn reasoningDelta(self: *ResponsesSse, index: i64, text: []const u8, out: *std.ArrayList(u8)) !void {
        if (text.len == 0) return;
        const blk = self.findBlock(index) orelse blk: {
            const item = try self.newBlock(.reasoning, index);
            const id: []const u8 = &item.id;
            try appendEvent(self.a, out, .{
                .type = "response.output_item.added",
                .output_index = item.output_index,
                .item = .{ .id = id, .type = "reasoning", .status = "in_progress", .summary = [0]std.json.Value{} },
            });
            try appendEvent(self.a, out, .{
                .type = "response.reasoning_summary_part.added",
                .output_index = item.output_index,
                .item_id = id,
                .summary_index = 0,
                .part = .{ .type = "summary_text", .text = "" },
            });
            break :blk item;
        };
        if (blk.kind != .reasoning or blk.closed) return;
        try blk.buf.appendSlice(self.a, text);
        try appendEvent(self.a, out, .{
            .type = "response.reasoning_summary_text.delta",
            .output_index = blk.output_index,
            .item_id = @as([]const u8, &blk.id),
            .summary_index = 0,
            .delta = text,
        });
    }

    fn beginText(self: *ResponsesSse, anth_idx: i64, phase: ?shared.protocol.AssistantPhase, out: *std.ArrayList(u8)) !void {
        const blk = try self.newBlock(.text, anth_idx);
        blk.phase = phase;
        const out_idx = blk.output_index;
        const item_id = &blk.id;
        {
            var rb: shared.json_raw.RawBuilder = .{};
            defer rb.deinit(self.a);
            try rb.appendRaw(self.a, "event: response.output_item.added\ndata: ");
            var f = true;
            try rb.beginObject(self.a);
            try rb.fieldString(self.a, &f, "type", "response.output_item.added");
            try rb.fieldInt(self.a, &f, "output_index", out_idx);
            try rb.fieldKey(self.a, &f, "item");
            var mf = true;
            try rb.beginObject(self.a);
            try rb.fieldString(self.a, &mf, "id", item_id);
            try rb.fieldString(self.a, &mf, "type", "message");
            try rb.fieldString(self.a, &mf, "status", "in_progress");
            try rb.fieldString(self.a, &mf, "role", "assistant");
            if (phase) |known| try rb.fieldString(self.a, &mf, "phase", @tagName(known));
            try rb.fieldRaw(self.a, &mf, "content", "[]");
            try rb.endObject(self.a);
            try rb.endObject(self.a);
            try rb.appendRaw(self.a, "\n\n");
            try out.appendSlice(self.a, rb.bytes());
        }
        {
            var rb: shared.json_raw.RawBuilder = .{};
            defer rb.deinit(self.a);
            try rb.appendRaw(self.a, "event: response.content_part.added\ndata: ");
            var f = true;
            try rb.beginObject(self.a);
            try rb.fieldString(self.a, &f, "type", "response.content_part.added");
            try rb.fieldString(self.a, &f, "item_id", item_id);
            try rb.fieldInt(self.a, &f, "output_index", out_idx);
            try rb.fieldInt(self.a, &f, "content_index", 0);
            try rb.fieldRaw(self.a, &f, "part", "{\"type\":\"output_text\",\"text\":\"\",\"annotations\":[]}");
            try rb.endObject(self.a);
            try rb.appendRaw(self.a, "\n\n");
            try out.appendSlice(self.a, rb.bytes());
        }
    }

    fn beginTool(self: *ResponsesSse, anth_idx: i64, call_id: []const u8, fname: []const u8, out: *std.ArrayList(u8)) !void {
        const blk = try self.newTool(anth_idx, call_id, fname);
        const out_idx = blk.output_index;
        const item_id = &blk.id;
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(self.a);
        try rb.appendRaw(self.a, "event: response.output_item.added\ndata: ");
        var f = true;
        try rb.beginObject(self.a);
        try rb.fieldString(self.a, &f, "type", "response.output_item.added");
        try rb.fieldInt(self.a, &f, "output_index", out_idx);
        try rb.fieldKey(self.a, &f, "item");
        var ff = true;
        try rb.beginObject(self.a);
        try rb.fieldString(self.a, &ff, "id", item_id);
        try rb.fieldString(self.a, &ff, "type", "function_call");
        try rb.fieldString(self.a, &ff, "status", "in_progress");
        try rb.fieldString(self.a, &ff, "call_id", blk.call_id.items);
        try self.writeToolName(&rb, &ff, blk.name.items);
        try rb.fieldString(self.a, &ff, "arguments", "");
        try rb.endObject(self.a);
        try rb.endObject(self.a);
        try rb.appendRaw(self.a, "\n\n");
        try out.appendSlice(self.a, rb.bytes());
    }

    fn textDelta(self: *ResponsesSse, blk: *Block, text: []const u8, out: *std.ArrayList(u8)) !void {
        try blk.buf.appendSlice(self.a, text);
        const item_id = &blk.id;
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(self.a);
        try rb.appendRaw(self.a, "event: response.output_text.delta\ndata: ");
        var f = true;
        try rb.beginObject(self.a);
        try rb.fieldString(self.a, &f, "type", "response.output_text.delta");
        try rb.fieldString(self.a, &f, "item_id", item_id);
        try rb.fieldInt(self.a, &f, "output_index", blk.output_index);
        try rb.fieldInt(self.a, &f, "content_index", 0);
        try rb.fieldString(self.a, &f, "delta", text);
        try rb.endObject(self.a);
        try rb.appendRaw(self.a, "\n\n");
        try out.appendSlice(self.a, rb.bytes());
    }

    fn toolDelta(self: *ResponsesSse, blk: *Block, args: []const u8, out: *std.ArrayList(u8)) !void {
        try blk.buf.appendSlice(self.a, args);
        const item_id = &blk.id;
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(self.a);
        try rb.appendRaw(self.a, "event: response.function_call_arguments.delta\ndata: ");
        var f = true;
        try rb.beginObject(self.a);
        try rb.fieldString(self.a, &f, "type", "response.function_call_arguments.delta");
        try rb.fieldString(self.a, &f, "item_id", item_id);
        try rb.fieldInt(self.a, &f, "output_index", blk.output_index);
        try rb.fieldString(self.a, &f, "delta", args);
        try rb.endObject(self.a);
        try rb.appendRaw(self.a, "\n\n");
        try out.appendSlice(self.a, rb.bytes());
    }

    fn feedLine(self: *ResponsesSse, raw: []const u8, out: *std.ArrayList(u8)) !void {
        if (self.done) return;
        const data = streamPayload(raw, self.source == .chat) orelse return;
        if (self.source == .chat and std.mem.eql(u8, data, "[DONE]")) {
            self.terminal_seen = true;
            return self.finish(out);
        }
        const parsed = std.json.parseFromSlice(std.json.Value, self.a, data, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        if (self.source == .chat) return self.feedChat(parsed.value.object, out);
        const typ = if (parsed.value.object.get("type")) |tv| (if (tv == .string) tv.string else "") else "";

        if (std.mem.eql(u8, typ, "message_start")) {
            if (parsed.value.object.get("message")) |mv| if (mv == .object) {
                if (mv.object.get("id")) |v| if (v == .string and v.string.len > 0) {
                    self.resp_id.clearRetainingCapacity();
                    try self.resp_id.appendSlice(self.a, v.string);
                };
                if (mv.object.get("model")) |v| if (v == .string and v.string.len > 0) {
                    self.model.clearRetainingCapacity();
                    try self.model.appendSlice(self.a, v.string);
                };
                self.usage.observe(mv.object, .anthropic);
            };
            try self.ensureCreated(out);
            return;
        }

        if (std.mem.eql(u8, typ, "content_block_start")) {
            try self.ensureCreated(out);
            // An assistant message preceding another message or tool is progress.
            const anth_idx: i64 = if (parsed.value.object.get("index")) |iv| (if (iv == .integer) iv.integer else @intCast(self.blocks.items.len)) else @intCast(self.blocks.items.len);
            const cbv = parsed.value.object.get("content_block") orelse return;
            if (cbv != .object) return;
            const ctype = if (cbv.object.get("type")) |v| (if (v == .string) v.string else "") else "";
            if (std.mem.eql(u8, ctype, "text") or std.mem.eql(u8, ctype, "tool_use")) self.markLastText(.commentary);
            try self.flushPendingClose(out, false);
            if (std.mem.eql(u8, ctype, "text")) {
                try self.beginText(anth_idx, messagePhase(cbv.object), out);
                const text = shared.fields.string(cbv.object, "text");
                if (text.len != 0) try self.textDelta(&self.blocks.items[self.blocks.items.len - 1], text, out);
            } else if (std.mem.eql(u8, ctype, "tool_use")) {
                try self.beginTool(anth_idx, shared.fields.string(cbv.object, "id"), shared.fields.string(cbv.object, "name"), out);
                // Standard start events use {} and stream the arguments later.
                if (cbv.object.get("input")) |v| if (v == .object and v.object.count() > 0) {
                    const args = try std.json.Stringify.valueAlloc(self.a, v, .{});
                    defer self.a.free(args);
                    try self.toolDelta(&self.blocks.items[self.blocks.items.len - 1], args, out);
                };
            } else {
                // Redacted/empty blocks have no visible summary and cannot
                // retroactively truncate the preceding item.
                self.last_started_is_tracked = false;
                if (std.mem.eql(u8, ctype, "thinking"))
                    try self.reasoningDelta(anth_idx, shared.fields.string(cbv.object, "thinking"), out);
            }
            return;
        }

        if (std.mem.eql(u8, typ, "content_block_delta")) {
            try self.ensureCreated(out);
            const anth_idx: i64 = if (parsed.value.object.get("index")) |iv| (if (iv == .integer) iv.integer else 0) else 0;
            const dv = parsed.value.object.get("delta") orelse return;
            if (dv != .object) return;
            const dtype = if (dv.object.get("type")) |v| (if (v == .string) v.string else "") else "";
            if (std.mem.eql(u8, dtype, "thinking_delta")) {
                try self.reasoningDelta(anth_idx, shared.fields.string(dv.object, "thinking"), out);
            } else if (std.mem.eql(u8, dtype, "text_delta") or dv.object.get("text") != null) {
                const text = shared.fields.string(dv.object, "text");
                if (text.len == 0) return;
                const blk = self.findBlock(anth_idx) orelse blk: {
                    try self.flushPendingClose(out, false);
                    try self.beginText(anth_idx, messagePhase(dv.object), out);
                    break :blk &self.blocks.items[self.blocks.items.len - 1];
                };
                if (blk.kind == .text) try self.textDelta(blk, text, out);
            } else if (std.mem.eql(u8, dtype, "input_json_delta") or dv.object.get("partial_json") != null) {
                const blk = self.findBlock(anth_idx) orelse return;
                const args = shared.fields.string(dv.object, "partial_json");
                if (blk.kind == .tool_use and args.len != 0) try self.toolDelta(blk, args, out);
            }
            return;
        }

        if (std.mem.eql(u8, typ, "content_block_stop")) {
            const anth_idx: i64 = if (parsed.value.object.get("index")) |iv| (if (iv == .integer) iv.integer else 0) else 0;
            for (self.blocks.items, 0..) |*blk, idx| {
                if (blk.anth_index == anth_idx) {
                    if (self.pending_close_index != null and self.pending_close_index.? != idx) {
                        try self.flushPendingClose(out, false);
                    }
                    // Defer emitting `output_item.done` until either the next block starts
                    // or `message_delta`/`message_stop` supplies `stop_reason`.
                    self.pending_close_index = idx;
                    break;
                }
            }
            return;
        }

        if (std.mem.eql(u8, typ, "message_delta")) {
            var saw_stop_reason = false;
            if (parsed.value.object.get("delta")) |dv| if (dv == .object) {
                if (dv.object.get("stop_reason")) |sr| if (sr == .string and sr.string.len > 0) {
                    self.stop_reason.clearRetainingCapacity();
                    try self.stop_reason.appendSlice(self.a, sr.string);
                    saw_stop_reason = true;
                };
            };
            self.usage.observe(parsed.value.object, .anthropic);
            if (saw_stop_reason) {
                if (self.incompleteReason() == null) self.markLastText(.final_answer);
                try self.flushPendingClose(out, self.incompleteReason() != null and self.last_started_is_tracked);
            }
            return;
        }

        if (std.mem.eql(u8, typ, "error")) return self.failResponse(out, "provider_error", "Messages provider reported an error while streaming the reply.");
        if (std.mem.eql(u8, typ, "message_stop")) {
            self.terminal_seen = true;
            self.usage.observe(parsed.value.object, .anthropic);
            try self.finish(out);
            return;
        }
    }

    fn finish(self: *ResponsesSse, out: *std.ArrayList(u8)) !void {
        if (self.done) return;
        try self.ensureCreated(out);
        if (self.source == .chat) {
            try self.finishChat(out);
            if (self.done) return;
        }
        self.done = true;
        const inc_reason = self.incompleteReason();
        if (inc_reason == null and (self.terminal_seen or self.stop_reason.items.len > 0)) self.markLastText(.final_answer);
        try self.flushPendingClose(out, inc_reason != null and self.last_started_is_tracked);
        for (self.blocks.items, 0..) |*blk, idx| {
            const is_last_tracked = self.last_started_is_tracked and idx + 1 == self.blocks.items.len;
            try self.closeBlock(blk, out, inc_reason != null and is_last_tracked);
        }
        const event_name: []const u8 = if (inc_reason != null) "response.incomplete" else "response.completed";
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(self.a);
        try rb.appendRaw(self.a, "event: ");
        try rb.appendRaw(self.a, event_name);
        try rb.appendRaw(self.a, "\ndata: ");
        var f = true;
        try rb.beginObject(self.a);
        try rb.fieldString(self.a, &f, "type", event_name);
        try rb.fieldKey(self.a, &f, "response");
        try self.writeResponse(&rb, false);
        try rb.endObject(self.a);
        try rb.appendRaw(self.a, "\n\n");
        try out.appendSlice(self.a, rb.bytes());
    }
    fn writeResponse(self: *ResponsesSse, rb: *shared.json_raw.RawBuilder, buffered: bool) !void {
        const inc_reason = self.incompleteReason();
        const resp_status: []const u8 = if (inc_reason != null) "incomplete" else "completed";
        var rf = true;
        try rb.beginObject(self.a);
        try rb.fieldString(self.a, &rf, "id", self.resp_id.items);
        try rb.fieldString(self.a, &rf, "object", "response");
        try rb.fieldString(self.a, &rf, "status", resp_status);
        if (inc_reason) |ir| {
            try rb.fieldKey(self.a, &rf, "incomplete_details");
            var idf = true;
            try rb.beginObject(self.a);
            try rb.fieldString(self.a, &idf, "reason", ir);
            try rb.endObject(self.a);
        }
        if (self.model.items.len > 0) try rb.fieldString(self.a, &rf, "model", self.model.items);
        try rb.fieldKey(self.a, &rf, "output");
        try rb.beginArray(self.a);
        for (self.blocks.items, 0..) |*blk, idx| {
            if (idx > 0) try rb.appendByte(self.a, ',');
            const item_status: []const u8 = if (blk.item_incomplete) "incomplete" else "completed";
            try self.appendItemJson(rb, blk, item_status);
        }
        try rb.endArray(self.a);
        const usage_json = try std.json.Stringify.valueAlloc(self.a, self.usage.responses(), .{});
        defer self.a.free(usage_json);
        try rb.fieldRaw(self.a, &rf, "usage", usage_json);
        if (buffered) {
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(self.a);
            for (self.blocks.items) |blk| {
                if (blk.kind == .text) try text.appendSlice(self.a, blk.buf.items);
            }
            try rb.fieldString(self.a, &rf, "output_text", text.items);
        }
        try rb.endObject(self.a);
    }
};

/// Translates an Anthropic `/v1/messages` request body into an OpenAI Chat Completions payload
/// (preserving system prompts, text, tools, tool_use, tool_result, and base64 images).
pub fn translateAnthropicToChatRequestAlloc(a: Allocator, anthropic_body: []const u8) ![]u8 {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, anthropic_body, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidAnthropicBody;
    const obj = parsed.value.object;

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    var first = true;
    try rb.beginObject(a);
    if (obj.get("model")) |m| if (m == .string) try rb.fieldString(a, &first, "model", m.string);
    if (obj.get("max_tokens")) |mt| if (mt == .integer and mt.integer > 0) try rb.fieldInt(a, &first, "max_tokens", mt.integer);
    const stream = if (obj.get("stream")) |s| (s == .bool and s.bool) else false;
    try rb.fieldBool(a, &first, "stream", stream);
    if (stream) try rb.fieldRaw(a, &first, "stream_options", "{\"include_usage\":true}");
    try copyRequestFields(a, &rb, &first, obj, &.{ "temperature", "top_p", "prompt_cache_key" });
    if (obj.get("stop_sequences")) |stops| if (stops == .array and stops.array.items.len > 0) {
        const raw = try std.json.Stringify.valueAlloc(a, stops, .{});
        defer a.free(raw);
        try rb.fieldRaw(a, &first, "stop", raw);
    };

    if (obj.get("tools")) |tools_v| if (tools_v == .array and tools_v.array.items.len > 0) {
        try rb.fieldKey(a, &first, "tools");
        try rb.beginArray(a);
        var tf = true;
        for (tools_v.array.items) |tv| {
            if (tv != .object) continue;
            const tname = if (tv.object.get("name")) |nv| (if (nv == .string) nv.string else "") else "";
            if (tname.len == 0) continue;
            if (!tf) try rb.appendByte(a, ',') else tf = false;
            var of = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &of, "type", "function");
            try rb.fieldKey(a, &of, "function");
            var ff = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &ff, "name", tname);
            if (tv.object.get("description")) |dv| if (dv == .string and dv.string.len > 0) {
                try rb.fieldString(a, &ff, "description", dv.string);
            };
            if (tv.object.get("input_schema")) |sv| {
                const schema_raw = try std.json.Stringify.valueAlloc(a, sv, .{});
                defer a.free(schema_raw);
                try rb.fieldRaw(a, &ff, "parameters", schema_raw);
            }
            try rb.endObject(a);
            try rb.endObject(a);
        }
        try rb.endArray(a);
    };

    if (obj.get("tool_choice")) |choice| if (choice == .object) {
        const kind = shared.fields.string(choice.object, "type");
        const name = shared.fields.string(choice.object, "name");
        if (std.mem.eql(u8, kind, "tool") and name.len > 0) {
            const raw = try std.json.Stringify.valueAlloc(a, .{ .type = "function", .function = .{ .name = name } }, .{});
            defer a.free(raw);
            try rb.fieldRaw(a, &first, "tool_choice", raw);
        } else if (std.mem.eql(u8, kind, "any")) {
            try rb.fieldString(a, &first, "tool_choice", "required");
        } else if (std.mem.eql(u8, kind, "none") or std.mem.eql(u8, kind, "auto")) {
            try rb.fieldString(a, &first, "tool_choice", kind);
        }
        if (shared.fields.optionalBool(choice.object, "disable_parallel_tool_use")) |disabled|
            try rb.fieldBool(a, &first, "parallel_tool_calls", !disabled);
    };
    try rb.fieldKey(a, &first, "messages");
    try rb.beginArray(a);
    var mf = true;
    if (obj.get("system")) |sys| {
        var sys_txt: std.ArrayList(u8) = .empty;
        defer sys_txt.deinit(a);
        switch (sys) {
            .string => |s| try sys_txt.appendSlice(a, s),
            .array => |arr| for (arr.items) |blk| if (blk == .object) {
                if (blk.object.get("text")) |tv| if (tv == .string) {
                    if (sys_txt.items.len > 0) try sys_txt.append(a, '\n');
                    try sys_txt.appendSlice(a, tv.string);
                };
            },
            else => {},
        }
        if (sys_txt.items.len > 0) {
            if (!mf) try rb.appendByte(a, ',') else mf = false;
            var sf = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &sf, "role", "system");
            try rb.fieldString(a, &sf, "content", sys_txt.items);
            try rb.endObject(a);
        }
    }
    if (obj.get("messages")) |msgs| if (msgs == .array) {
        for (msgs.array.items) |msg| {
            if (msg != .object) continue;
            const role = if (msg.object.get("role")) |r| (if (r == .string) r.string else "user") else "user";
            const cv = msg.object.get("content") orelse continue;
            if (cv == .string) {
                if (!mf) try rb.appendByte(a, ',') else mf = false;
                var sf = true;
                try rb.beginObject(a);
                try rb.fieldString(a, &sf, "role", role);
                try rb.fieldString(a, &sf, "content", cv.string);
                try rb.endObject(a);
                continue;
            }
            if (cv != .array) continue;

            if (std.ascii.eqlIgnoreCase(role, "assistant")) {
                var content_txt: std.ArrayList(u8) = .empty;
                defer content_txt.deinit(a);
                var thinking: std.ArrayList(u8) = .empty;
                defer thinking.deinit(a);
                var tool_calls_rb: shared.json_raw.RawBuilder = .{};
                defer tool_calls_rb.deinit(a);
                var tc_count: usize = 0;
                for (cv.array.items) |blk| {
                    if (blk != .object) continue;
                    const btype = if (blk.object.get("type")) |tv| (if (tv == .string) tv.string else "") else "";
                    if (std.mem.eql(u8, btype, "tool_use")) {
                        const tid = if (blk.object.get("id")) |v| (if (v == .string) v.string else "call_kephal") else "call_kephal";
                        const tname = if (blk.object.get("name")) |v| (if (v == .string) v.string else "") else "";
                        if (tname.len == 0) continue;
                        const input_raw = if (blk.object.get("input")) |iv| try std.json.Stringify.valueAlloc(a, iv, .{}) else try a.dupe(u8, "{}");
                        defer a.free(input_raw);
                        if (tc_count > 0) try tool_calls_rb.appendByte(a, ',');
                        var tcf = true;
                        try tool_calls_rb.beginObject(a);
                        try tool_calls_rb.fieldString(a, &tcf, "id", tid);
                        try tool_calls_rb.fieldString(a, &tcf, "type", "function");
                        try tool_calls_rb.fieldKey(a, &tcf, "function");
                        var fnf = true;
                        try tool_calls_rb.beginObject(a);
                        try tool_calls_rb.fieldString(a, &fnf, "name", tname);
                        try tool_calls_rb.fieldString(a, &fnf, "arguments", input_raw);
                        try tool_calls_rb.endObject(a);
                        try tool_calls_rb.endObject(a);
                        tc_count += 1;
                    } else if (std.mem.eql(u8, btype, "thinking") and replayChatReasoning(obj)) {
                        try thinking.appendSlice(a, shared.fields.string(blk.object, "thinking"));
                    } else if (blk.object.get("text")) |tv| if (tv == .string) {
                        if (content_txt.items.len > 0) try content_txt.append(a, '\n');
                        try content_txt.appendSlice(a, tv.string);
                    };
                }
                if (!mf) try rb.appendByte(a, ',') else mf = false;
                var sf = true;
                try rb.beginObject(a);
                try rb.fieldString(a, &sf, "role", "assistant");
                if (thinking.items.len > 0) try rb.fieldString(a, &sf, "reasoning_content", thinking.items);
                if (content_txt.items.len > 0 or tc_count == 0) {
                    try rb.fieldString(a, &sf, "content", content_txt.items);
                } else {
                    try rb.fieldRaw(a, &sf, "content", "null");
                }
                if (tc_count > 0) {
                    try rb.fieldKey(a, &sf, "tool_calls");
                    try rb.beginArray(a);
                    try rb.appendRaw(a, tool_calls_rb.bytes());
                    try rb.endArray(a);
                }
                try rb.endObject(a);
            } else {
                // User message: emit tool_result blocks as OpenAI `role: "tool"` messages,
                // and collect any remaining text/image blocks into a user message.
                var user_txt: std.ArrayList(u8) = .empty;
                defer user_txt.deinit(a);
                var parts_rb: shared.json_raw.RawBuilder = .{};
                defer parts_rb.deinit(a);
                var has_image = false;
                var part_first = true;
                for (cv.array.items) |blk| {
                    if (blk != .object) continue;
                    const btype = if (blk.object.get("type")) |tv| (if (tv == .string) tv.string else "") else "";
                    if (std.mem.eql(u8, btype, "tool_result")) {
                        const tid = if (blk.object.get("tool_use_id")) |v| (if (v == .string) v.string else "") else "";
                        var res_txt: std.ArrayList(u8) = .empty;
                        defer res_txt.deinit(a);
                        if (blk.object.get("content")) |rcv| switch (rcv) {
                            .string => |s| try res_txt.appendSlice(a, s),
                            .array => |rarr| for (rarr.items) |rb_item| if (rb_item == .object) {
                                if (rb_item.object.get("text")) |tv| if (tv == .string) {
                                    if (res_txt.items.len > 0) try res_txt.append(a, '\n');
                                    try res_txt.appendSlice(a, tv.string);
                                };
                            },
                            else => {},
                        };
                        if (!mf) try rb.appendByte(a, ',') else mf = false;
                        var tf = true;
                        try rb.beginObject(a);
                        try rb.fieldString(a, &tf, "role", "tool");
                        if (tid.len > 0) try rb.fieldString(a, &tf, "tool_call_id", tid);
                        try rb.fieldString(a, &tf, "content", res_txt.items);
                        try rb.endObject(a);
                    } else if (std.mem.eql(u8, btype, "image")) {
                        if (blk.object.get("source")) |sv| if (sv == .object) {
                            const stype = if (sv.object.get("type")) |v| (if (v == .string) v.string else "base64") else "base64";
                            var img_url_owned: ?[]u8 = null;
                            defer if (img_url_owned) |u| a.free(u);
                            var img_url: []const u8 = "";
                            if (std.mem.eql(u8, stype, "base64")) {
                                const data_str = if (sv.object.get("data")) |v| (if (v == .string) v.string else "") else "";
                                const media_raw = if (sv.object.get("media_type")) |v| (if (v == .string and v.string.len > 0) v.string else "image/png") else "image/png";
                                if (data_str.len > 0) {
                                    img_url_owned = try std.fmt.allocPrint(a, "data:{s};base64,{s}", .{ media_raw, data_str });
                                    img_url = img_url_owned.?;
                                }
                            } else if (std.mem.eql(u8, stype, "url")) {
                                img_url = if (sv.object.get("url")) |v| (if (v == .string) v.string else "") else "";
                            }
                            if (img_url.len > 0) {
                                if (!part_first) try parts_rb.appendByte(a, ',') else part_first = false;
                                var pf = true;
                                try parts_rb.beginObject(a);
                                try parts_rb.fieldString(a, &pf, "type", "image_url");
                                try parts_rb.fieldKey(a, &pf, "image_url");
                                var uf = true;
                                try parts_rb.beginObject(a);
                                try parts_rb.fieldString(a, &uf, "url", img_url);
                                try parts_rb.endObject(a);
                                try parts_rb.endObject(a);
                                has_image = true;
                            }
                        };
                    } else if (blk.object.get("text")) |tv| if (tv == .string) {
                        if (user_txt.items.len > 0) try user_txt.append(a, '\n');
                        try user_txt.appendSlice(a, tv.string);
                        if (!part_first) try parts_rb.appendByte(a, ',') else part_first = false;
                        var pf = true;
                        try parts_rb.beginObject(a);
                        try parts_rb.fieldString(a, &pf, "type", "text");
                        try parts_rb.fieldString(a, &pf, "text", tv.string);
                        try parts_rb.endObject(a);
                    };
                }
                if (has_image) {
                    if (!mf) try rb.appendByte(a, ',') else mf = false;
                    var sf = true;
                    try rb.beginObject(a);
                    try rb.fieldString(a, &sf, "role", role);
                    try rb.fieldKey(a, &sf, "content");
                    try rb.beginArray(a);
                    try rb.appendRaw(a, parts_rb.bytes());
                    try rb.endArray(a);
                    try rb.endObject(a);
                } else if (user_txt.items.len > 0) {
                    if (!mf) try rb.appendByte(a, ',') else mf = false;
                    var sf = true;
                    try rb.beginObject(a);
                    try rb.fieldString(a, &sf, "role", role);
                    try rb.fieldString(a, &sf, "content", user_txt.items);
                    try rb.endObject(a);
                }
            }
        }
    };
    try rb.endArray(a);
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

// Item IDs span multiple HTTP requests and even parallel tool rounds.
// Claude also uses each message ID as a boundary for token accounting.
var wire_item_seq = std.atomic.Value(u64).init(0);
const AnthropicMessageId = [36]u8;

fn nextWireId(comptime prefix: []const u8) [prefix.len + 32]u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    var bytes: [16]u8 = undefined;
    io.randomSecure(bytes[0..8]) catch std.mem.writeInt(i64, bytes[0..8], std.Io.Clock.real.now(io).toMilliseconds(), .big);
    std.mem.writeInt(u64, bytes[8..], wire_item_seq.fetchAdd(1, .monotonic), .big);
    return prefix[0..prefix.len].* ++ std.fmt.bytesToHex(bytes, .lower);
}

const ChatStop = enum {
    end_turn,
    max_tokens,
    refusal,
    tool_use,

    fn from(choice: std.json.ObjectMap) ChatStop {
        const reason = shared.fields.string(choice, "finish_reason");
        if (std.mem.eql(u8, reason, "length")) return .max_tokens;
        if (std.mem.eql(u8, reason, "content_filter")) return .refusal;
        if (std.mem.eql(u8, reason, "tool_calls")) return .tool_use;
        return .end_turn;
    }

    fn label(self: ChatStop, has_tools: bool) []const u8 {
        return if (self == .end_turn and has_tools) "tool_use" else @tagName(self);
    }
};

fn translateChatResponseToAnthropicAlloc(a: Allocator, chat_body: []const u8) ![]u8 {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, chat_body, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidChatBody;
    var usage: BridgeUsage = .{};
    usage.observe(parsed.value.object, .chat);
    var stop: ChatStop = .end_turn;
    var thinking: []const u8 = "";
    var text: []const u8 = "";
    var tool_calls: ?[]const std.json.Value = null;
    if (parsed.value.object.get("choices")) |ch| if (ch == .array and ch.array.items.len > 0 and ch.array.items[0] == .object) {
        stop = ChatStop.from(ch.array.items[0].object);
        if (ch.array.items[0].object.get("message")) |m| if (m == .object) {
            thinking = chatReasoning(m.object);
            text = chatText(m.object);
            if (m.object.get("tool_calls")) |tc| if (tc == .array and tc.array.items.len > 0) {
                tool_calls = tc.array.items;
            };
        };
    };
    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    const message_id = nextWireId("msg_");
    try rb.appendRaw(a, "{\"id\":\"");
    try rb.appendRaw(a, &message_id);
    try rb.appendRaw(a, "\",\"type\":\"message\",\"role\":\"assistant\",\"content\":[");
    var cf = true;
    if (thinking.len > 0) {
        try rb.appendRaw(a, "{\"type\":\"thinking\",\"thinking\":");
        try rb.appendQuoted(a, thinking);
        try rb.appendByte(a, '}');
        cf = false;
    }
    if (text.len > 0 or (tool_calls == null and thinking.len == 0)) {
        if (!cf) try rb.appendByte(a, ',') else cf = false;
        try rb.appendRaw(a, "{\"type\":\"text\",\"text\":");
        try rb.appendQuoted(a, text);
        try rb.appendByte(a, '}');
    }
    var has_tools = false;
    if (tool_calls) |calls| {
        for (calls) |tc| {
            if (tc != .object) continue;
            const call_id = shared.fields.string(tc.object, "id");
            const tid = if (call_id.len > 0) call_id else &nextWireId("toolu_");
            const fn_v = tc.object.get("function") orelse continue;
            if (fn_v != .object) continue;
            const fname = if (fn_v.object.get("name")) |v| (if (v == .string) v.string else "") else "";
            if (fname.len == 0) continue;
            const args_raw = if (fn_v.object.get("arguments")) |v| (if (v == .string and v.string.len > 0) v.string else "{}") else "{}";
            if (!cf) try rb.appendByte(a, ',') else cf = false;
            var bf = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &bf, "type", "tool_use");
            try rb.fieldString(a, &bf, "id", tid);
            try rb.fieldString(a, &bf, "name", fname);
            if (std.json.parseFromSlice(std.json.Value, a, args_raw, .{})) |ap| {
                ap.deinit();
                try rb.fieldRaw(a, &bf, "input", args_raw);
            } else |_| {
                try rb.fieldRaw(a, &bf, "input", "{}");
            }
            try rb.endObject(a);
            has_tools = true;
        }
    }
    try rb.appendRaw(a, "],\"stop_reason\":");
    try rb.appendQuoted(a, stop.label(has_tools));
    var first = false;
    const model = shared.fields.string(parsed.value.object, "model");
    if (model.len > 0) try rb.fieldString(a, &first, "model", model);
    const usage_json = try std.json.Stringify.valueAlloc(a, usage.messages(), .{});
    defer a.free(usage_json);
    try rb.fieldRaw(a, &first, "usage", usage_json);
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

/// Stateful translator from OpenAI Chat Completions SSE lines to Anthropic Messages SSE.
/// Text deltas stream immediately while parallel tool calls are accumulated by OpenAI `index`
/// so interleaved tool-call argument chunks stay intact and emit as valid sequential Anthropic
/// `tool_use` content blocks.
const ChatToolSlot = struct {
    slot: i64,
    id: std.ArrayList(u8) = .empty,
    name: std.ArrayList(u8) = .empty,
    args: std.ArrayList(u8) = .empty,

    fn deinit(self: *ChatToolSlot, a: Allocator) void {
        self.id.deinit(a);
        self.name.deinit(a);
        self.args.deinit(a);
    }
};

/// Upstream Chat may interleave fragments from several function calls.
fn addChatToolCall(a: Allocator, slots: *std.ArrayList(ChatToolSlot), obj: std.json.ObjectMap, fallback: i64) !void {
    const index = if (obj.get("index")) |v| (if (v == .integer) v.integer else fallback) else fallback;
    const slot = for (slots.items) |*slot| {
        if (slot.slot == index) break slot;
    } else blk: {
        try slots.append(a, .{ .slot = index });
        break :blk &slots.items[slots.items.len - 1];
    };
    if (slot.id.items.len == 0) try slot.id.appendSlice(a, shared.fields.string(obj, "id"));
    const func = obj.get("function") orelse return;
    if (func != .object) return;
    if (slot.name.items.len == 0) try slot.name.appendSlice(a, shared.fields.string(func.object, "name"));
    try slot.args.appendSlice(a, shared.fields.string(func.object, "arguments"));
}

const ChatToAnthropicSse = struct {
    const start_prefix = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"";
    const start_suffix = "\",\"type\":\"message\",\"role\":\"assistant\",\"content\":[],\"usage\":{\"input_tokens\":0,\"output_tokens\":0}}}\n\n";

    fn initialEvent() [start_prefix.len + @sizeOf(AnthropicMessageId) + start_suffix.len]u8 {
        return start_prefix.* ++ nextWireId("msg_") ++ start_suffix.*;
    }

    a: Allocator,
    text_open: bool = false,
    thinking_open: bool = false,
    usage: BridgeUsage = .{},
    stop: ChatStop = .end_turn,
    text_block_idx: usize = 0,
    next_block_idx: usize = 0,
    done: bool = false,
    tool_slots: std.ArrayList(ChatToolSlot) = .empty,

    fn deinit(self: *ChatToAnthropicSse) void {
        for (self.tool_slots.items) |*ts| ts.deinit(self.a);
        self.tool_slots.deinit(self.a);
    }

    fn closeTextBlock(self: *ChatToAnthropicSse, out: *std.ArrayList(u8)) !void {
        if (!self.text_open and !self.thinking_open) return;
        self.thinking_open = false;
        var buf: [128]u8 = undefined;
        const msg = try std.fmt.bufPrint(&buf, "event: content_block_stop\ndata: {{\"type\":\"content_block_stop\",\"index\":{d}}}\n\n", .{self.text_block_idx});
        try out.appendSlice(self.a, msg);
        self.text_open = false;
    }

    fn ensureTextBlock(self: *ChatToAnthropicSse, out: *std.ArrayList(u8)) !void {
        if (self.text_open) return;
        try self.closeTextBlock(out);
        self.text_block_idx = self.next_block_idx;
        self.next_block_idx += 1;
        self.text_open = true;
        var buf: [192]u8 = undefined;
        const msg = try std.fmt.bufPrint(&buf, "event: content_block_start\ndata: {{\"type\":\"content_block_start\",\"index\":{d},\"content_block\":{{\"type\":\"text\",\"text\":\"\"}}}}\n\n", .{self.text_block_idx});
        try out.appendSlice(self.a, msg);
    }

    fn feedLine(self: *ChatToAnthropicSse, raw: []const u8, out: *std.ArrayList(u8)) !void {
        if (self.done) return;
        const data = streamPayload(raw, true) orelse return;
        if (std.mem.eql(u8, data, "[DONE]")) {
            try self.finish(out);
            return;
        }
        const parsed = std.json.parseFromSlice(std.json.Value, self.a, data, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        self.usage.observe(parsed.value.object, .chat);
        if (parsed.value.object.get("error")) |err| if (err != .null) {
            self.done = true;
            return appendEvent(self.a, out, .{ .type = "error", .@"error" = .{ .type = "api_error", .message = "Upstream Chat stream failed." } });
        };
        const choices = parsed.value.object.get("choices") orelse return;
        if (choices != .array or choices.array.items.len == 0 or choices.array.items[0] != .object) return;
        const choice = choices.array.items[0].object;
        if (shared.fields.string(choice, "finish_reason").len != 0) self.stop = ChatStop.from(choice);
        const delta = choice.get("delta") orelse choice.get("message") orelse return;
        if (delta != .object) return;
        const thinking = chatReasoning(delta.object);
        if (thinking.len > 0) {
            if (!self.thinking_open) {
                try self.closeTextBlock(out);
                self.text_block_idx = self.next_block_idx;
                self.next_block_idx += 1;
                self.thinking_open = true;
                try appendEvent(self.a, out, .{ .type = "content_block_start", .index = self.text_block_idx, .content_block = .{ .type = "thinking", .thinking = "" } });
            }
            try appendEvent(self.a, out, .{ .type = "content_block_delta", .index = self.text_block_idx, .delta = .{ .type = "thinking_delta", .thinking = thinking } });
        }

        const text = chatText(delta.object);
        if (text.len > 0) {
            try self.ensureTextBlock(out);
            try appendEvent(self.a, out, .{
                .type = "content_block_delta",
                .index = self.text_block_idx,
                .delta = .{ .type = "text_delta", .text = text },
            });
        }

        if (delta.object.get("tool_calls")) |tcs| if (tcs == .array) {
            for (tcs.array.items, 0..) |tc, i| {
                if (tc != .object) continue;
                try self.closeTextBlock(out);
                try addChatToolCall(self.a, &self.tool_slots, tc.object, @intCast(i));
            }
        };
    }

    fn finish(self: *ChatToAnthropicSse, out: *std.ArrayList(u8)) !void {
        if (self.done) return;
        self.done = true;
        try self.closeTextBlock(out);
        for (self.tool_slots.items) |ts| {
            const blk_idx = self.next_block_idx;
            self.next_block_idx += 1;
            const tid = if (ts.id.items.len > 0) ts.id.items else &nextWireId("toolu_");
            var ibuf: [32]u8 = undefined;
            const idx_s = try std.fmt.bufPrint(&ibuf, "{d}", .{blk_idx});
            {
                var rb: shared.json_raw.RawBuilder = .{};
                defer rb.deinit(self.a);
                try rb.appendRaw(self.a, "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":");
                try rb.appendRaw(self.a, idx_s);
                try rb.appendRaw(self.a, ",\"content_block\":{\"type\":\"tool_use\",\"id\":");
                try rb.appendQuoted(self.a, tid);
                try rb.appendRaw(self.a, ",\"name\":");
                try rb.appendQuoted(self.a, ts.name.items);
                try rb.appendRaw(self.a, ",\"input\":{}}}\n\n");
                try out.appendSlice(self.a, rb.bytes());
            }
            if (ts.args.items.len > 0) {
                var rb: shared.json_raw.RawBuilder = .{};
                defer rb.deinit(self.a);
                try rb.appendRaw(self.a, "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":");
                try rb.appendRaw(self.a, idx_s);
                try rb.appendRaw(self.a, ",\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":");
                try rb.appendQuoted(self.a, ts.args.items);
                try rb.appendRaw(self.a, "}}\n\n");
                try out.appendSlice(self.a, rb.bytes());
            }
            var sbuf: [128]u8 = undefined;
            const stop_msg = try std.fmt.bufPrint(&sbuf, "event: content_block_stop\ndata: {{\"type\":\"content_block_stop\",\"index\":{d}}}\n\n", .{blk_idx});
            try out.appendSlice(self.a, stop_msg);
        }
        try appendEvent(self.a, out, .{
            .type = "message_delta",
            .delta = .{ .stop_reason = self.stop.label(self.tool_slots.items.len > 0) },
            .usage = self.usage.messages(),
        });
        try appendEvent(self.a, out, .{ .type = "message_stop" });
    }
};

// -- Shared proxy for custom providers ---------------------------------------
// One proxy serves the whole daemon. It starts on the first Codex turn that
// uses a custom Chat Completions provider. `stopSharedProxy` ends it at
// daemon shutdown.

var g_proxy_mu: std.Io.Mutex = .init;
var g_proxy: ?*ProviderProxy = null;

fn sharedProxy(home_dir: []const u8) !*ProviderProxy {
    const io = std.Io.Threaded.global_single_threaded.io();
    g_proxy_mu.lockUncancelable(io);
    defer g_proxy_mu.unlock(io);
    if (g_proxy) |p| return p;
    const p = try ProviderProxy.start(std.heap.page_allocator, home_dir);
    g_proxy = p;
    return p;
}

/// Stop the shared proxy if it runs. Safe to call more than once.
pub fn stopSharedProxy() void {
    const io = std.Io.Threaded.global_single_threaded.io();
    g_proxy_mu.lockUncancelable(io);
    defer g_proxy_mu.unlock(io);
    if (g_proxy) |p| p.stop();
    g_proxy = null;
}

pub const EnvPair = struct {
    key: []const u8,
    value: []const u8,
};

/// Codex `-c` overrides and child environment variables that route one turn to a
/// custom model provider (direct `openai-responses` or Chat Completions bridge).
pub const CodexRoute = struct {
    args: []const []const u8,
    env_vars: []const EnvPair = &.{},
    upstream_model: ?[]const u8 = null,
    fingerprint: u64 = 0,

    pub fn deinit(self: CodexRoute, a: Allocator) void {
        for (self.args) |s| a.free(s);
        a.free(self.args);
        for (self.env_vars) |ev| {
            a.free(ev.key);
            a.free(ev.value);
        }
        if (self.env_vars.len > 0) a.free(self.env_vars);
        if (self.upstream_model) |m| a.free(m);
    }
};

fn jsonEnabled(obj: std.json.ObjectMap) bool {
    const v = obj.get("enabled") orelse return true;
    return v != .bool or v.bool;
}

fn supportsCodexAgent(obj: std.json.ObjectMap) bool {
    return supportsAgent(obj, "codex");
}

fn safeProviderKey(id: []const u8) bool {
    if (id.len == 0) return false;
    for (id) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    }
    return true;
}

fn tomlQuoteAlloc(a: Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.append(a, '"');
    for (raw) |ch| {
        switch (ch) {
            '\\' => try out.appendSlice(a, "\\\\"),
            '"' => try out.appendSlice(a, "\\\""),
            '\n' => try out.appendSlice(a, "\\n"),
            '\r' => try out.appendSlice(a, "\\r"),
            '\t' => try out.appendSlice(a, "\\t"),
            else => try out.append(a, ch),
        }
    }
    try out.append(a, '"');
    return out.toOwnedSlice(a);
}

fn providerEnvKeyNameAlloc(a: Allocator, pid: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "KEPHAL_PROVIDER_");
    for (pid) |ch| {
        if (std.ascii.isAlphanumeric(ch)) {
            try out.append(a, std.ascii.toUpper(ch));
        } else {
            try out.append(a, '_');
        }
    }
    try out.appendSlice(a, "_API_KEY");
    return out.toOwnedSlice(a);
}

fn protocolUrl(obj: std.json.ObjectMap, proto: []const u8) []const u8 {
    const pv = obj.get("protocol_urls") orelse return "";
    if (pv != .object) return "";
    return qJsonStr(pv.object, proto);
}

fn modelPrefersResponses(model_obj: std.json.ObjectMap) bool {
    const ev = model_obj.get("native_endpoints") orelse return false;
    if (ev != .array) return false;
    for (ev.array.items) |it| {
        if (it != .string) continue;
        if (std.ascii.endsWithIgnoreCase(std.mem.trimEnd(u8, it.string, "/"), "/responses")) return true;
    }
    return false;
}

fn computeRouteFingerprint(args: []const []const u8, env_vars: []const EnvPair, upstream_model: ?[]const u8) u64 {
    var h = std.hash.Wyhash.init(0xc0de7007);
    for (args) |s| {
        h.update(s);
        h.update(&.{0});
    }
    for (env_vars) |ev| {
        h.update(ev.key);
        h.update(&.{1});
        h.update(ev.value);
        h.update(&.{0});
    }
    if (upstream_model) |m| h.update(m);
    return h.final();
}

/// Find the enabled custom provider that serves `model` for Codex — supporting
/// both native OpenAI Responses (`openai-responses` / default / `multi` with
/// Responses endpoint) and Chat Completions (`openai-completions` / `multi`
/// bridged through the local loopback proxy).
/// Returns null when no enabled custom provider serves `model`.
fn hasCustomHeaderFold(item_obj: std.json.ObjectMap, name: []const u8) bool {
    const hv = item_obj.get("headers") orelse return false;
    if (hv != .object) return false;
    var it = hv.object.iterator();
    while (it.next()) |kv| {
        if (kv.value_ptr.* != .string) continue;
        const hk = std.mem.trim(u8, kv.key_ptr.*, " \t\r\n");
        const hv_s = std.mem.trim(u8, kv.value_ptr.string, " \t\r\n");
        if (hk.len > 0 and hv_s.len > 0 and std.ascii.eqlIgnoreCase(hk, name)) return true;
    }
    return false;
}

fn formatOpenCodeSessionHeaderAlloc(a: Allocator, session_hint: []const u8) !?[]u8 {
    const clean = std.mem.trim(u8, session_hint, " \t\r\n");
    if (clean.len == 0 or std.mem.indexOfAny(u8, clean, "\r\n") != null) return null;
    if (std.mem.startsWith(u8, clean, "ses_")) return try a.dupe(u8, clean);
    return try std.fmt.allocPrint(a, "ses_{s}", .{clean});
}

fn collectStaticProviderHeadersAlloc(a: Allocator, item_obj: std.json.ObjectMap, oauth_org: []const u8) ![]EnvPair {
    var list: std.ArrayList(EnvPair) = .empty;
    errdefer {
        for (list.items) |h| {
            a.free(h.key);
            a.free(h.value);
        }
        list.deinit(a);
    }
    var has_org = false;
    if (item_obj.get("headers")) |hv| if (hv == .object) {
        var hit = hv.object.iterator();
        while (hit.next()) |kv| {
            if (kv.value_ptr.* != .string) continue;
            const hk = std.mem.trim(u8, kv.key_ptr.*, " \t\r\n");
            const hv_str = std.mem.trim(u8, kv.value_ptr.string, " \t\r\n");
            if (hk.len == 0 or hv_str.len == 0) continue;
            if (std.ascii.eqlIgnoreCase(hk, "x-opencode-org-id")) has_org = true;
            const kd = try a.dupe(u8, hk);
            errdefer a.free(kd);
            const vd = try a.dupe(u8, hv_str);
            try list.append(a, .{ .key = kd, .value = vd });
        }
    };
    if (oauth_org.len > 0 and !has_org) {
        const kd = try a.dupe(u8, "x-opencode-org-id");
        errdefer a.free(kd);
        const vd = try a.dupe(u8, oauth_org);
        try list.append(a, .{ .key = kd, .value = vd });
    }
    return list.toOwnedSlice(a);
}

fn freeEnvPairs(a: Allocator, pairs: []const EnvPair) void {
    for (pairs) |p| {
        a.free(p.key);
        a.free(p.value);
    }
    if (pairs.len > 0) a.free(pairs);
}

pub fn codexRouteAlloc(
    a: Allocator,
    data_dir: []const u8,
    settings_json: []const u8,
    model: []const u8,
    session_hint: []const u8,
    child_env: ?*const std.process.Environ.Map,
) !?CodexRoute {
    if (model.len == 0) return null;
    const parsed = std.json.parseFromSlice(std.json.Value, a, std.mem.trim(u8, settings_json, " \t\r\n"), .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const root_obj = if (parsed.value.object.get("settings")) |sv| (if (sv == .object) sv.object else parsed.value.object) else parsed.value.object;
    const mp_v = root_obj.get("model_providers") orelse return null;
    if (mp_v != .array) return null;

    var fallback_env: ?std.process.Environ.Map = null;
    defer if (fallback_env) |*fe| fe.deinit();
    const env_ptr: *const std.process.Environ.Map = if (child_env) |ce| ce else blk: {
        fallback_env = (std.process.Environ{
            .block = if (builtin.os.tag == .windows) .global else .{ .slice = std.mem.span(std.c.environ) },
        }).createMap(a) catch std.process.Environ.Map.init(a);
        break :blk &fallback_env.?;
    };

    for (mp_v.array.items) |item| {
        if (item != .object or !jsonEnabled(item.object) or !supportsCodexAgent(item.object)) continue;
        const pid = qJsonStr(item.object, "id");
        const api_raw = qJsonStr(item.object, "api");
        const api = if (api_raw.len == 0) "openai-responses" else api_raw;
        if (catalog.normalizeApi(api) == .jev) continue;
        const base_url = std.mem.trimEnd(u8, qJsonStr(item.object, "base_url"), "/");
        if (!safeProviderKey(pid)) continue;
        const is_responses = std.mem.eql(u8, api, "openai-responses");
        const is_completions = std.mem.eql(u8, api, "openai-completions");
        const is_magpie = catalog.isMagpieProvider(pid, api);
        const is_multi = std.mem.eql(u8, api, "multi") or is_magpie;
        const is_anthropic = std.mem.eql(u8, api, "anthropic-messages") or std.mem.eql(u8, api, "anthropic");
        const is_google = std.mem.eql(u8, api, "google-generative-ai") or std.mem.eql(u8, api, "google");
        if (!is_responses and !is_completions and !is_multi and !is_anthropic and !is_google) continue;

        const models = item.object.get("models") orelse continue;
        if (models != .array) continue;

        var matched_model: ?std.json.ObjectMap = null;
        var matched_id: []const u8 = "";
        for (models.array.items) |m| {
            if (m != .object or !jsonEnabled(m.object) or !supportsCodexAgent(m.object)) continue;
            const mid = qJsonStr(m.object, "id");
            if (mid.len == 0) continue;
            if (std.mem.eql(u8, mid, model)) {
                matched_model = m.object;
                matched_id = mid;
                break;
            }
            // Also accept "<provider_id>/<model_id>" prefixed selection and strip to upstream model ID.
            if (model.len > pid.len + 1 and std.mem.startsWith(u8, model, pid) and model[pid.len] == '/' and std.mem.eql(u8, model[pid.len + 1 ..], mid)) {
                matched_model = m.object;
                matched_id = mid;
                break;
            }
        }
        const m_obj = matched_model orelse continue;

        const resp_proto_url = std.mem.trimEnd(u8, protocolUrl(item.object, "openai-responses"), "/");
        const chat_proto_url = std.mem.trimEnd(u8, protocolUrl(item.object, "openai-completions"), "/");
        const use_direct_responses = is_responses or (is_multi and (resp_proto_url.len > 0 or is_magpie or modelPrefersResponses(m_obj)));

        // Resolve API credential (OAuth for OpenCode Go or API key / $ENV ref).
        const adapter_url = if (base_url.len > 0) base_url else if (resp_proto_url.len > 0) resp_proto_url else chat_proto_url;
        const adapter = detectQuotaAdapter(pid, adapter_url);
        const is_oauth = std.ascii.eqlIgnoreCase(qJsonStr(item.object, "auth_mode"), "oauth");
        var resolved_key: []u8 = &.{};
        defer if (resolved_key.len > 0) a.free(resolved_key);
        var oauth_org: []u8 = &.{};
        defer if (oauth_org.len > 0) a.free(oauth_org);
        if (is_oauth and std.mem.eql(u8, adapter, "opencode-go")) {
            if (loadOpenCodeOAuthTokenAlloc(a, data_dir, pid)) |tok_val| {
                var tok = tok_val;
                defer tok.deinit(a);
                if (!tok.needs_auth and tok.access.len > 0) resolved_key = try a.dupe(u8, tok.access);
                if (tok.org_id.len > 0) oauth_org = try a.dupe(u8, tok.org_id);
            }
        }
        if (resolved_key.len == 0) {
            resolved_key = try resolveApiKeyRefAlloc(a, qJsonStr(item.object, "api_key"), env_ptr);
        }

        const display_name = if (qJsonStr(item.object, "name").len > 0) qJsonStr(item.object, "name") else pid;

        var args: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (args.items) |s| a.free(s);
            args.deinit(a);
        }
        var env_vars: std.ArrayList(EnvPair) = .empty;
        errdefer {
            for (env_vars.items) |ev| {
                a.free(ev.key);
                a.free(ev.value);
            }
            env_vars.deinit(a);
        }

        if (use_direct_responses) {
            var target_owned: ?[]u8 = null;
            defer if (target_owned) |t| a.free(t);
            const target_url: []const u8 = if (resp_proto_url.len > 0)
                resp_proto_url
            else if (base_url.len > 0) blk: {
                if (is_multi and std.mem.eql(u8, adapter, "opencode-go") and !std.ascii.endsWithIgnoreCase(base_url, "/v1")) {
                    target_owned = try std.fmt.allocPrint(a, "{s}/openai/v1", .{base_url});
                    break :blk target_owned.?;
                }
                if (is_magpie and !std.ascii.endsWithIgnoreCase(base_url, "/v1")) {
                    target_owned = try std.fmt.allocPrint(a, "{s}/v1", .{base_url});
                    break :blk target_owned.?;
                }
                break :blk base_url;
            } else continue;

            const q_name = try tomlQuoteAlloc(a, display_name);
            defer a.free(q_name);
            const q_url = try tomlQuoteAlloc(a, target_url);
            defer a.free(q_url);

            try args.append(a, try a.dupe(u8, "-c"));
            try args.append(a, try std.fmt.allocPrint(a, "model_provider=\"kephal-{s}\"", .{pid}));
            try args.append(a, try a.dupe(u8, "-c"));
            try args.append(a, try std.fmt.allocPrint(a, "model_providers.kephal-{s}.name={s}", .{ pid, q_name }));
            try args.append(a, try a.dupe(u8, "-c"));
            try args.append(a, try std.fmt.allocPrint(a, "model_providers.kephal-{s}.base_url={s}", .{ pid, q_url }));
            try args.append(a, try a.dupe(u8, "-c"));
            try args.append(a, try std.fmt.allocPrint(a, "model_providers.kephal-{s}.wire_api=\"responses\"", .{pid}));

            if (resolved_key.len > 0) {
                const env_key_name = try providerEnvKeyNameAlloc(a, pid);
                errdefer a.free(env_key_name);
                const env_val = try a.dupe(u8, resolved_key);
                errdefer a.free(env_val);
                try args.append(a, try a.dupe(u8, "-c"));
                try args.append(a, try std.fmt.allocPrint(a, "model_providers.kephal-{s}.env_key=\"{s}\"", .{ pid, env_key_name }));
                try env_vars.append(a, .{ .key = env_key_name, .value = env_val });
            }

            // Forward custom headers (+ x-opencode-org-id when OAuth org is present + x-opencode-session for OpenCode Go).
            const is_opencode_go = std.mem.eql(u8, adapter, "opencode-go");
            const oc_session = if (is_opencode_go and !hasCustomHeaderFold(item.object, "x-opencode-session"))
                try formatOpenCodeSessionHeaderAlloc(a, session_hint)
            else
                null;
            defer if (oc_session) |s| a.free(s);

            var hdr_buf: std.ArrayList(u8) = .empty;
            defer hdr_buf.deinit(a);
            var hdr_count: usize = 0;
            const has_org = hasCustomHeaderFold(item.object, "x-opencode-org-id");
            if (item.object.get("headers")) |hv| if (hv == .object) {
                var hit = hv.object.iterator();
                while (hit.next()) |kv| {
                    if (kv.value_ptr.* != .string) continue;
                    const hk = std.mem.trim(u8, kv.key_ptr.*, " \t\r\n");
                    const hv_str = std.mem.trim(u8, kv.value_ptr.string, " \t\r\n");
                    if (hk.len == 0 or hv_str.len == 0) continue;
                    const qk = try tomlQuoteAlloc(a, hk);
                    defer a.free(qk);
                    const qv = try tomlQuoteAlloc(a, hv_str);
                    defer a.free(qv);
                    if (hdr_count > 0) try hdr_buf.appendSlice(a, ", ");
                    try hdr_buf.appendSlice(a, qk);
                    try hdr_buf.appendSlice(a, " = ");
                    try hdr_buf.appendSlice(a, qv);
                    hdr_count += 1;
                }
            };
            if (oauth_org.len > 0 and !has_org) {
                const qv = try tomlQuoteAlloc(a, oauth_org);
                defer a.free(qv);
                if (hdr_count > 0) try hdr_buf.appendSlice(a, ", ");
                try hdr_buf.appendSlice(a, "\"x-opencode-org-id\" = ");
                try hdr_buf.appendSlice(a, qv);
                hdr_count += 1;
            }
            if (oc_session) |ses| {
                const qv = try tomlQuoteAlloc(a, ses);
                defer a.free(qv);
                if (hdr_count > 0) try hdr_buf.appendSlice(a, ", ");
                try hdr_buf.appendSlice(a, "\"x-opencode-session\" = ");
                try hdr_buf.appendSlice(a, qv);
                hdr_count += 1;
            }
            if (hdr_count > 0) {
                try args.append(a, try a.dupe(u8, "-c"));
                try args.append(a, try std.fmt.allocPrint(a, "model_providers.kephal-{s}.http_headers={{ {s} }}", .{ pid, hdr_buf.items }));
            }

            const up_model = try a.dupe(u8, matched_id);
            const args_slice = try args.toOwnedSlice(a);
            const env_slice = try env_vars.toOwnedSlice(a);
            const fp = computeRouteFingerprint(args_slice, env_slice, up_model);
            return .{ .args = args_slice, .env_vars = env_slice, .upstream_model = up_model, .fingerprint = fp };
        }

        // Bridge non-Responses protocols (Chat Completions, Google OpenAI-compat, or Anthropic Messages)
        // via local loopback proxy so Codex can serve any third-party custom provider.
        var chat_owned: ?[]u8 = null;
        defer if (chat_owned) |t| a.free(t);
        const upstream_url: []const u8 = if (is_anthropic) blk: {
            if (base_url.len == 0) continue;
            break :blk base_url;
        } else if (is_google) blk: {
            if (base_url.len == 0) continue;
            if (std.ascii.endsWithIgnoreCase(base_url, "/openai")) break :blk base_url;
            chat_owned = try std.fmt.allocPrint(a, "{s}/openai", .{base_url});
            break :blk chat_owned.?;
        } else if (chat_proto_url.len > 0)
            chat_proto_url
        else if (base_url.len > 0) blk: {
            if (is_multi and std.mem.eql(u8, adapter, "opencode-go") and !std.ascii.endsWithIgnoreCase(base_url, "/v1")) {
                chat_owned = try std.fmt.allocPrint(a, "{s}/openai/v1", .{base_url});
                break :blk chat_owned.?;
            }
            break :blk base_url;
        } else continue;

        const static_hdrs = try collectStaticProviderHeadersAlloc(a, item.object, oauth_org);
        defer freeEnvPairs(a, static_hdrs);
        const proxy = try sharedProxy(data_dir);
        try proxy.registerProviderWithHeaders(pid, upstream_url, resolved_key, static_hdrs);
        const base = try proxy.baseUrlAlloc(a);
        defer a.free(base);
        const proxy_route = if (is_anthropic) "codex-anthropic" else "codex-chat";

        const is_opencode_go = std.mem.eql(u8, adapter, "opencode-go");
        const oc_session = if (is_opencode_go and !hasCustomHeaderFold(item.object, "x-opencode-session"))
            try formatOpenCodeSessionHeaderAlloc(a, session_hint)
        else
            null;
        defer if (oc_session) |s| a.free(s);

        var hdr_buf: std.ArrayList(u8) = .empty;
        defer hdr_buf.deinit(a);
        try hdr_buf.print(a, "\"{s}\" = \"{s}\"", .{ proxy_token_header, @as([]const u8, &proxy.token) });
        if (oauth_org.len > 0 and !hasCustomHeaderFold(item.object, "x-opencode-org-id")) {
            const qv = try tomlQuoteAlloc(a, oauth_org);
            defer a.free(qv);
            try hdr_buf.appendSlice(a, ", \"x-opencode-org-id\" = ");
            try hdr_buf.appendSlice(a, qv);
        }
        if (oc_session) |ses| {
            const qv = try tomlQuoteAlloc(a, ses);
            defer a.free(qv);
            try hdr_buf.appendSlice(a, ", \"x-opencode-session\" = ");
            try hdr_buf.appendSlice(a, qv);
        }
        const bridge_base = if (oc_session) |ses|
            (if (isSafeUrlPathToken(ses))
                try std.fmt.allocPrint(a, "{s}/_kephal/{s}/{s}/_ses/{s}", .{ base, proxy_route, pid, ses })
            else
                try std.fmt.allocPrint(a, "{s}/_kephal/{s}/{s}", .{ base, proxy_route, pid }))
        else
            try std.fmt.allocPrint(a, "{s}/_kephal/{s}/{s}", .{ base, proxy_route, pid });
        defer a.free(bridge_base);

        const q_name = try tomlQuoteAlloc(a, display_name);
        defer a.free(q_name);
        const values = [_][]u8{
            try std.fmt.allocPrint(a, "model_provider=\"kephal-{s}\"", .{pid}),
            try std.fmt.allocPrint(a, "model_providers.kephal-{s}.name={s}", .{ pid, q_name }),
            try std.fmt.allocPrint(a, "model_providers.kephal-{s}.base_url=\"{s}\"", .{ pid, bridge_base }),
            try std.fmt.allocPrint(a, "model_providers.kephal-{s}.wire_api=\"responses\"", .{pid}),
            try std.fmt.allocPrint(a, "model_providers.kephal-{s}.http_headers={{ {s} }}", .{ pid, hdr_buf.items }),
        };
        for (values) |v| {
            try args.append(a, try a.dupe(u8, "-c"));
            try args.append(a, v);
        }
        const up_model = try a.dupe(u8, matched_id);
        const args_slice = try args.toOwnedSlice(a);
        const fp = computeRouteFingerprint(args_slice, &.{}, up_model);
        return .{ .args = args_slice, .upstream_model = up_model, .fingerprint = fp };
    }
    return null;
}

/// Environment overrides that route one Claude Code turn to a custom model provider
/// (native Anthropic/Magpie/OpenCode Go `/anthropic` or loopback OpenAI Chat bridge).
pub const ClaudeRoute = struct {
    env_vars: []const EnvPair = &.{},
    strip_env: []const []const u8 = &.{},
    upstream_model: []const u8,
    fingerprint: u64 = 0,

    pub fn deinit(self: ClaudeRoute, a: Allocator) void {
        for (self.env_vars) |ev| {
            a.free(ev.key);
            a.free(ev.value);
        }
        if (self.env_vars.len > 0) a.free(self.env_vars);
        a.free(self.upstream_model);
    }
};

const claude_cloud_strip_env = [_][]const u8{
    "CLAUDE_CODE_USE_BEDROCK",
    "CLAUDE_CODE_USE_VERTEX",
    "CLAUDE_CODE_USE_FOUNDRY",
    "CLAUDE_CODE_USE_ANTHROPIC_AWS",
    "CLAUDE_CODE_USE_ANTHROPIC_GOOGLE_CLOUD",
};

fn isOfficialAnthropicBase(raw: []const u8) bool {
    const u = std.mem.trimEnd(u8, std.mem.trim(u8, raw, " \t\r\n"), "/");
    return std.ascii.eqlIgnoreCase(u, "https://api.anthropic.com") or std.ascii.eqlIgnoreCase(u, "https://api.anthropic.com/v1");
}

pub fn claudeRouteAlloc(
    a: Allocator,
    data_dir: []const u8,
    settings_json: []const u8,
    model: []const u8,
    session_hint: []const u8,
    child_env: ?*const std.process.Environ.Map,
) !?ClaudeRoute {
    if (model.len == 0) return null;
    const parsed = std.json.parseFromSlice(std.json.Value, a, std.mem.trim(u8, settings_json, " \t\r\n"), .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const root_obj = if (parsed.value.object.get("settings")) |sv| (if (sv == .object) sv.object else parsed.value.object) else parsed.value.object;
    const mp_v = root_obj.get("model_providers") orelse return null;
    if (mp_v != .array) return null;

    var fallback_env: ?std.process.Environ.Map = null;
    defer if (fallback_env) |*fe| fe.deinit();
    const env_ptr: *const std.process.Environ.Map = if (child_env) |ce| ce else blk: {
        fallback_env = (std.process.Environ{
            .block = if (builtin.os.tag == .windows) .global else .{ .slice = std.mem.span(std.c.environ) },
        }).createMap(a) catch std.process.Environ.Map.init(a);
        break :blk &fallback_env.?;
    };

    for (mp_v.array.items) |item| {
        if (item != .object or !jsonEnabled(item.object) or !supportsAgent(item.object, "claude")) continue;
        const pid = qJsonStr(item.object, "id");
        if (!safeProviderKey(pid)) continue;
        const api_raw = qJsonStr(item.object, "api");
        const api = if (api_raw.len == 0) "openai-responses" else api_raw;
        if (catalog.normalizeApi(api) == .jev) continue;
        const base_url = std.mem.trimEnd(u8, qJsonStr(item.object, "base_url"), "/");
        const models = item.object.get("models") orelse continue;
        if (models != .array) continue;

        var matched_id: []const u8 = "";
        for (models.array.items) |m| {
            if (m != .object or !jsonEnabled(m.object) or !supportsAgent(m.object, "claude")) continue;
            const mid = qJsonStr(m.object, "id");
            if (mid.len == 0) continue;
            if (std.mem.eql(u8, mid, model)) {
                matched_id = mid;
                break;
            }
            if (model.len > pid.len + 1 and std.mem.startsWith(u8, model, pid) and model[pid.len] == '/' and std.mem.eql(u8, model[pid.len + 1 ..], mid)) {
                matched_id = mid;
                break;
            }
        }
        if (matched_id.len == 0) continue;

        const anth_proto_url = std.mem.trimEnd(u8, protocolUrl(item.object, "anthropic-messages"), "/");
        const adapter = detectQuotaAdapter(pid, if (base_url.len > 0) base_url else anth_proto_url);
        const is_oauth = std.ascii.eqlIgnoreCase(qJsonStr(item.object, "auth_mode"), "oauth");
        var resolved_key: []u8 = &.{};
        defer if (resolved_key.len > 0) a.free(resolved_key);
        var oauth_org: []u8 = &.{};
        defer if (oauth_org.len > 0) a.free(oauth_org);
        if (is_oauth and std.mem.eql(u8, adapter, "opencode-go")) {
            if (loadOpenCodeOAuthTokenAlloc(a, data_dir, pid)) |tok_val| {
                var tok = tok_val;
                defer tok.deinit(a);
                if (!tok.needs_auth and tok.access.len > 0) resolved_key = try a.dupe(u8, tok.access);
                if (tok.org_id.len > 0) oauth_org = try a.dupe(u8, tok.org_id);
            }
        }
        if (resolved_key.len == 0) {
            resolved_key = try resolveApiKeyRefAlloc(a, qJsonStr(item.object, "api_key"), env_ptr);
        }

        const is_anthropic = std.mem.eql(u8, api, "anthropic-messages") or std.mem.eql(u8, api, "anthropic");
        const is_magpie = catalog.isMagpieProvider(pid, api);
        const is_multi = std.mem.eql(u8, api, "multi");
        const is_google = std.mem.eql(u8, api, "google-generative-ai") or std.mem.eql(u8, api, "google");
        var derived_anth: ?[]u8 = null;
        defer if (derived_anth) |d| a.free(d);
        if (is_multi and anth_proto_url.len == 0 and base_url.len > 0) {
            if (std.mem.eql(u8, adapter, "opencode-go")) {
                derived_anth = try std.fmt.allocPrint(a, "{s}/anthropic", .{base_url});
            } else if (std.ascii.findIgnoreCase(base_url, "api.deepseek.com") != null) {
                derived_anth = try a.dupe(u8, "https://api.deepseek.com/anthropic");
            } else if (std.ascii.findIgnoreCase(base_url, "openrouter.ai") != null) {
                derived_anth = try a.dupe(u8, "https://openrouter.ai/api");
            } else if (std.ascii.findIgnoreCase(base_url, "open.bigmodel.cn") != null) {
                derived_anth = try a.dupe(u8, "https://open.bigmodel.cn/api/anthropic");
            } else if (std.ascii.findIgnoreCase(base_url, "api.z.ai") != null) {
                derived_anth = try a.dupe(u8, "https://api.z.ai/api/anthropic");
            } else if (std.ascii.findIgnoreCase(base_url, "api.minimaxi.com") != null) {
                derived_anth = try a.dupe(u8, "https://api.minimaxi.com/anthropic");
            } else if (std.ascii.findIgnoreCase(base_url, "api.minimax.io") != null) {
                derived_anth = try a.dupe(u8, "https://api.minimax.io/anthropic");
            } else if (std.ascii.findIgnoreCase(base_url, "api.kimi.com/coding") != null) {
                derived_anth = try a.dupe(u8, "https://api.kimi.com/coding");
            } else if (std.ascii.findIgnoreCase(base_url, "api.siliconflow.cn") != null) {
                derived_anth = try a.dupe(u8, "https://api.siliconflow.cn");
            } else if (std.ascii.findIgnoreCase(base_url, "dashscope.aliyuncs.com") != null) {
                derived_anth = try a.dupe(u8, "https://dashscope.aliyuncs.com/apps/anthropic");
            }
        }
        const direct_anthropic = is_anthropic or is_magpie or (is_multi and (anth_proto_url.len > 0 or derived_anth != null));

        var env_vars: std.ArrayList(EnvPair) = .empty;
        errdefer {
            for (env_vars.items) |ev| {
                a.free(ev.key);
                a.free(ev.value);
            }
            env_vars.deinit(a);
        }

        const is_opencode_go = std.mem.eql(u8, adapter, "opencode-go");
        const oc_session = if (is_opencode_go and !hasCustomHeaderFold(item.object, "x-opencode-session"))
            try formatOpenCodeSessionHeaderAlloc(a, session_hint)
        else
            null;
        defer if (oc_session) |s| a.free(s);

        if (direct_anthropic) {
            const target_url: []const u8 = if (anth_proto_url.len > 0)
                anth_proto_url
            else if (derived_anth) |da|
                da
            else if (base_url.len > 0)
                base_url
            else
                continue;

            try env_vars.append(a, .{ .key = try a.dupe(u8, "ANTHROPIC_BASE_URL"), .value = try a.dupe(u8, target_url) });
            const key_val: []const u8 = if (resolved_key.len > 0) resolved_key else if (is_magpie) "magpie-claude" else "";
            if (key_val.len > 0) {
                const env_name = if (isOfficialAnthropicBase(target_url)) "ANTHROPIC_API_KEY" else "ANTHROPIC_AUTH_TOKEN";
                try env_vars.append(a, .{ .key = try a.dupe(u8, env_name), .value = try a.dupe(u8, key_val) });
            }
            var hdrs: std.ArrayList(u8) = .empty;
            defer hdrs.deinit(a);
            const has_org = hasCustomHeaderFold(item.object, "x-opencode-org-id");
            if (item.object.get("headers")) |hv| if (hv == .object) {
                var hit = hv.object.iterator();
                while (hit.next()) |kv| {
                    if (kv.value_ptr.* != .string) continue;
                    const hk = std.mem.trim(u8, kv.key_ptr.*, " \t\r\n");
                    const hv_str = std.mem.trim(u8, kv.value_ptr.string, " \t\r\n");
                    if (hk.len == 0 or hv_str.len == 0) continue;
                    if (hdrs.items.len > 0) try hdrs.append(a, '\n');
                    try hdrs.print(a, "{s}: {s}", .{ hk, hv_str });
                }
            };
            if (oauth_org.len > 0 and !has_org) {
                if (hdrs.items.len > 0) try hdrs.append(a, '\n');
                try hdrs.print(a, "x-opencode-org-id: {s}", .{oauth_org});
            }
            if (oc_session) |ses| {
                if (hdrs.items.len > 0) try hdrs.append(a, '\n');
                try hdrs.print(a, "x-opencode-session: {s}", .{ses});
            }
            if (hdrs.items.len > 0) {
                try env_vars.append(a, .{ .key = try a.dupe(u8, "ANTHROPIC_CUSTOM_HEADERS"), .value = try a.dupe(u8, hdrs.items) });
            }
        } else {
            // Bridge OpenAI-compatible or Google OpenAI-compat custom providers to Claude Code via loopback proxy.
            if (base_url.len == 0) continue;
            var bridge_owned: ?[]u8 = null;
            defer if (bridge_owned) |b| a.free(b);
            const bridge_url: []const u8 = if (is_google and !std.ascii.endsWithIgnoreCase(base_url, "/openai")) blk: {
                bridge_owned = try std.fmt.allocPrint(a, "{s}/openai", .{base_url});
                break :blk bridge_owned.?;
            } else base_url;
            const static_hdrs = try collectStaticProviderHeadersAlloc(a, item.object, oauth_org);
            defer freeEnvPairs(a, static_hdrs);
            const proxy = try sharedProxy(data_dir);
            try proxy.registerProviderWithHeaders(pid, bridge_url, resolved_key, static_hdrs);
            const base = try proxy.baseUrlAlloc(a);
            defer a.free(base);
            const anth_url = if (oc_session) |ses|
                (if (isSafeUrlPathToken(ses))
                    try std.fmt.allocPrint(a, "{s}/_kephal/anthropic-openai/{s}/_ses/{s}", .{ base, pid, ses })
                else
                    try std.fmt.allocPrint(a, "{s}/_kephal/anthropic-openai/{s}", .{ base, pid }))
            else
                try std.fmt.allocPrint(a, "{s}/_kephal/anthropic-openai/{s}", .{ base, pid });
            try env_vars.append(a, .{ .key = try a.dupe(u8, "ANTHROPIC_BASE_URL"), .value = anth_url });
            try env_vars.append(a, .{ .key = try a.dupe(u8, "ANTHROPIC_AUTH_TOKEN"), .value = try a.dupe(u8, &proxy.token) });
            var hdrs: std.ArrayList(u8) = .empty;
            defer hdrs.deinit(a);
            if (oauth_org.len > 0 and !hasCustomHeaderFold(item.object, "x-opencode-org-id")) {
                try hdrs.print(a, "x-opencode-org-id: {s}", .{oauth_org});
            }
            if (oc_session) |ses| {
                if (hdrs.items.len > 0) try hdrs.append(a, '\n');
                try hdrs.print(a, "x-opencode-session: {s}", .{ses});
            }
            if (hdrs.items.len > 0) {
                try env_vars.append(a, .{ .key = try a.dupe(u8, "ANTHROPIC_CUSTOM_HEADERS"), .value = try a.dupe(u8, hdrs.items) });
            }
        }

        const up_model = try a.dupe(u8, matched_id);
        const env_slice = try env_vars.toOwnedSlice(a);
        const fp = computeRouteFingerprint(&.{}, env_slice, up_model);
        return .{
            .env_vars = env_slice,
            .strip_env = &claude_cloud_strip_env,
            .upstream_model = up_model,
            .fingerprint = fp,
        };
    }
    return null;
}

/// Isolated ephemeral Pi agent dir + `--provider`/`--model` selection for either
/// a third-party custom provider or shared Codex OAuth (`bridge_codex_to_pi`).
pub const PiRoute = struct {
    agent_dir: []u8,
    provider_id: []u8,
    upstream_model: []u8,
    fingerprint: u64 = 0,

    pub fn deinit(self: PiRoute, a: Allocator) void {
        a.free(self.agent_dir);
        a.free(self.provider_id);
        a.free(self.upstream_model);
    }
};

fn stageIsolatedPiDirAlloc(
    a: Allocator,
    data_dir: []const u8,
    child_env: *const std.process.Environ.Map,
    slug: []const u8,
    models_json: []const u8,
) ![]u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    const dir = try std.fs.path.join(a, &.{ data_dir, "runtime-profiles", "pi", "routed", slug });
    errdefer a.free(dir);
    try std.Io.Dir.cwd().createDirPath(io, dir);
    // Use the same source as Pi's status and login commands. A route may
    // survive logout, so invalidate a stale copy even when HOME is absent.
    const dst_auth = try std.fs.path.join(a, &.{ dir, "auth.json" });
    defer a.free(dst_auth);
    if (try @import("../runtime/auth.zig").piAgentDirAlloc(a, child_env)) |source| {
        defer a.free(source);
        const src_auth = try std.fs.path.join(a, &.{ source, "auth.json" });
        defer a.free(src_auth);
        if (!std.mem.eql(u8, src_auth, dst_auth))
            try @import("../runtime/credential_files.zig").mirror(a, io, src_auth, dst_auth);
    } else {
        std.Io.Dir.cwd().deleteFile(io, dst_auth) catch |err| if (err != error.FileNotFound) return err;
    }
    const models_path = try std.fs.path.join(a, &.{ dir, "models.json" });
    defer a.free(models_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = models_path, .data = models_json });
    return dir;
}

pub fn piRouteAlloc(
    a: Allocator,
    data_dir: []const u8,
    settings_json: []const u8,
    model: []const u8,
    session_hint: []const u8,
    child_env: ?*const std.process.Environ.Map,
) !?PiRoute {
    return piRouteWithCodexAlloc(a, data_dir, settings_json, model, session_hint, child_env, .{});
}

pub fn piRouteWithCodexAlloc(
    a: Allocator,
    data_dir: []const u8,
    settings_json: []const u8,
    model: []const u8,
    session_hint: []const u8,
    child_env: ?*const std.process.Environ.Map,
    selection: codex_oauth.Selection,
) !?PiRoute {
    if (model.len == 0 or data_dir.len == 0 or std.mem.eql(u8, data_dir, ":memory:")) return null;

    var fallback_env: ?std.process.Environ.Map = null;
    defer if (fallback_env) |*fe| fe.deinit();
    const env_ptr: *const std.process.Environ.Map = if (child_env) |ce| ce else blk: {
        fallback_env = (std.process.Environ{
            .block = if (builtin.os.tag == .windows) .global else .{ .slice = std.mem.span(std.c.environ) },
        }).createMap(a) catch std.process.Environ.Map.init(a);
        break :blk &fallback_env.?;
    };

    // 1. Third-party custom providers supporting `pi`.
    if (std.json.parseFromSlice(std.json.Value, a, std.mem.trim(u8, settings_json, " \t\r\n"), .{})) |parsed_val| {
        var parsed = parsed_val;
        defer parsed.deinit();
        if (parsed.value == .object) {
            const root_obj = if (parsed.value.object.get("settings")) |sv| (if (sv == .object) sv.object else parsed.value.object) else parsed.value.object;
            if (root_obj.get("model_providers")) |mp_v| if (mp_v == .array) {
                for (mp_v.array.items) |item| {
                    if (item != .object or !jsonEnabled(item.object) or !supportsAgent(item.object, "pi")) continue;
                    const pid = qJsonStr(item.object, "id");
                    if (!safeProviderKey(pid)) continue;
                    const api_raw = qJsonStr(item.object, "api");
                    const api = if (api_raw.len == 0) "openai-completions" else api_raw;
                    if (catalog.normalizeApi(api) == .jev) continue;
                    const base_url = std.mem.trimEnd(u8, qJsonStr(item.object, "base_url"), "/");
                    const models = item.object.get("models") orelse continue;
                    if (models != .array) continue;

                    var matched_obj: ?std.json.ObjectMap = null;
                    var matched_id: []const u8 = "";
                    for (models.array.items) |m| {
                        if (m != .object or !jsonEnabled(m.object) or !supportsAgent(m.object, "pi")) continue;
                        const mid = qJsonStr(m.object, "id");
                        if (mid.len == 0) continue;
                        if (std.mem.eql(u8, mid, model)) {
                            matched_obj = m.object;
                            matched_id = mid;
                            break;
                        }
                        if (model.len > pid.len + 1 and std.mem.startsWith(u8, model, pid) and model[pid.len] == '/' and std.mem.eql(u8, model[pid.len + 1 ..], mid)) {
                            matched_obj = m.object;
                            matched_id = mid;
                            break;
                        }
                    }
                    const m_obj = matched_obj orelse continue;

                    const pi_probe_url = if (base_url.len > 0)
                        base_url
                    else if (protocolUrl(item.object, "openai-responses").len > 0)
                        protocolUrl(item.object, "openai-responses")
                    else if (protocolUrl(item.object, "openai-completions").len > 0)
                        protocolUrl(item.object, "openai-completions")
                    else
                        protocolUrl(item.object, "anthropic-messages");
                    const adapter = detectQuotaAdapter(pid, pi_probe_url);
                    const is_oauth = std.ascii.eqlIgnoreCase(qJsonStr(item.object, "auth_mode"), "oauth");
                    var resolved_key: []u8 = &.{};
                    defer if (resolved_key.len > 0) a.free(resolved_key);
                    var oauth_org: []u8 = &.{};
                    defer if (oauth_org.len > 0) a.free(oauth_org);
                    if (is_oauth and std.mem.eql(u8, adapter, "opencode-go")) {
                        if (loadOpenCodeOAuthTokenAlloc(a, data_dir, pid)) |tok_val| {
                            var tok = tok_val;
                            defer tok.deinit(a);
                            if (!tok.needs_auth and tok.access.len > 0) resolved_key = try a.dupe(u8, tok.access);
                            if (tok.org_id.len > 0) oauth_org = try a.dupe(u8, tok.org_id);
                        }
                    }
                    if (resolved_key.len == 0) {
                        resolved_key = try resolveApiKeyRefAlloc(a, qJsonStr(item.object, "api_key"), env_ptr);
                    }

                    const is_magpie = catalog.isMagpieProvider(pid, api);
                    const is_multi = std.mem.eql(u8, api, "multi") or is_magpie;
                    var url_owned: ?[]u8 = null;
                    defer if (url_owned) |u| a.free(u);
                    var pi_api: []const u8 = "openai-completions";
                    const target_url: []const u8 = if (std.mem.eql(u8, api, "anthropic-messages")) blk: {
                        pi_api = "anthropic-messages";
                        break :blk base_url;
                    } else if (std.mem.eql(u8, api, "google-generative-ai") or std.mem.eql(u8, api, "google")) blk: {
                        pi_api = "google-generative-ai";
                        break :blk base_url;
                    } else if (std.mem.eql(u8, api, "openai-responses")) blk: {
                        pi_api = "openai-responses";
                        break :blk base_url;
                    } else if (is_multi) blk: {
                        const resp_url = std.mem.trimEnd(u8, protocolUrl(item.object, "openai-responses"), "/");
                        const chat_url = std.mem.trimEnd(u8, protocolUrl(item.object, "openai-completions"), "/");
                        const anth_url = std.mem.trimEnd(u8, protocolUrl(item.object, "anthropic-messages"), "/");
                        if (modelPrefersResponses(m_obj)) {
                            pi_api = "openai-responses";
                            if (resp_url.len > 0) break :blk resp_url;
                            if (std.mem.eql(u8, adapter, "opencode-go") and base_url.len > 0) {
                                url_owned = try std.fmt.allocPrint(a, "{s}/openai/v1", .{base_url});
                                break :blk url_owned.?;
                            }
                            if (is_magpie and base_url.len > 0 and !std.ascii.endsWithIgnoreCase(base_url, "/v1")) {
                                url_owned = try std.fmt.allocPrint(a, "{s}/v1", .{base_url});
                                break :blk url_owned.?;
                            }
                            break :blk base_url;
                        }
                        if (chat_url.len > 0) {
                            pi_api = "openai-completions";
                            break :blk chat_url;
                        }
                        if (std.mem.eql(u8, adapter, "opencode-go") and base_url.len > 0) {
                            pi_api = "openai-completions";
                            url_owned = try std.fmt.allocPrint(a, "{s}/openai/v1", .{base_url});
                            break :blk url_owned.?;
                        }
                        if (anth_url.len > 0) {
                            pi_api = "anthropic-messages";
                            break :blk anth_url;
                        }
                        if (is_magpie) {
                            pi_api = "openai-responses";
                            if (base_url.len > 0 and !std.ascii.endsWithIgnoreCase(base_url, "/v1")) {
                                url_owned = try std.fmt.allocPrint(a, "{s}/v1", .{base_url});
                                break :blk url_owned.?;
                            }
                            break :blk base_url;
                        }
                        pi_api = "openai-completions";
                        break :blk base_url;
                    } else base_url;
                    if (target_url.len == 0) continue;

                    const pi_prov_id = try std.fmt.allocPrint(a, "kephal-{s}", .{pid});
                    errdefer a.free(pi_prov_id);
                    const ctx_win = if (qJsonInt(m_obj.get("context_window") orelse .null)) |v| (if (v > 0) v else @as(i64, 128_000)) else 128_000;
                    const max_tok = if (qJsonInt(m_obj.get("max_tokens") orelse .null)) |v| (if (v > 0) v else @as(i64, 16_384)) else 16_384;
                    const reasoning = if (m_obj.get("reasoning")) |rv| (rv == .bool and rv.bool) else false;
                    const vision = if (m_obj.get("input_images")) |vv| (vv == .bool and vv.bool) else false;
                    const key_out = if (resolved_key.len > 0) resolved_key else "kephal-local";

                    var rb: shared.json_raw.RawBuilder = .{};
                    defer rb.deinit(a);
                    var tf = true;
                    try rb.beginObject(a);
                    try rb.fieldKey(a, &tf, "providers");
                    var pf = true;
                    try rb.beginObject(a);
                    try rb.fieldKey(a, &pf, pi_prov_id);
                    var of = true;
                    try rb.beginObject(a);
                    try rb.fieldString(a, &of, "baseUrl", target_url);
                    try rb.fieldString(a, &of, "api", pi_api);
                    try rb.fieldString(a, &of, "apiKey", key_out);
                    const is_opencode_go = std.mem.eql(u8, adapter, "opencode-go");
                    const oc_session = if (is_opencode_go and !hasCustomHeaderFold(item.object, "x-opencode-session"))
                        try formatOpenCodeSessionHeaderAlloc(a, session_hint)
                    else
                        null;
                    defer if (oc_session) |s| a.free(s);
                    const has_org = hasCustomHeaderFold(item.object, "x-opencode-org-id");
                    if (oauth_org.len > 0 or oc_session != null or (item.object.get("headers") != null and item.object.get("headers").? == .object)) {
                        try rb.fieldKey(a, &of, "headers");
                        var hf = true;
                        try rb.beginObject(a);
                        if (item.object.get("headers")) |hv| if (hv == .object) {
                            var hit = hv.object.iterator();
                            while (hit.next()) |kv| {
                                if (kv.value_ptr.* != .string) continue;
                                const hk = std.mem.trim(u8, kv.key_ptr.*, " \t\r\n");
                                const hv_s = std.mem.trim(u8, kv.value_ptr.string, " \t\r\n");
                                if (hk.len > 0 and hv_s.len > 0) try rb.fieldString(a, &hf, hk, hv_s);
                            }
                        };
                        if (oauth_org.len > 0 and !has_org) try rb.fieldString(a, &hf, "x-opencode-org-id", oauth_org);
                        if (oc_session) |ses| try rb.fieldString(a, &hf, "x-opencode-session", ses);
                        try rb.endObject(a);
                    }
                    try rb.fieldKey(a, &of, "models");
                    try rb.beginArray(a);
                    var mf = true;
                    try rb.beginObject(a);
                    try rb.fieldString(a, &mf, "id", matched_id);
                    try rb.fieldString(a, &mf, "name", if (qJsonStr(m_obj, "name").len > 0) qJsonStr(m_obj, "name") else matched_id);
                    try rb.fieldBool(a, &mf, "reasoning", reasoning);
                    try rb.fieldKey(a, &mf, "input");
                    try rb.appendRaw(a, if (vision) "[\"text\",\"image\"]" else "[\"text\"]");
                    try rb.fieldInt(a, &mf, "contextWindow", ctx_win);
                    try rb.fieldInt(a, &mf, "maxTokens", max_tok);
                    try rb.endObject(a);
                    try rb.endArray(a);
                    try rb.endObject(a);
                    try rb.endObject(a);
                    try rb.endObject(a);

                    const fp = std.hash.Wyhash.hash(0x9191c0de, rb.bytes());
                    const slug = try std.fmt.allocPrint(a, "{s}-{x}", .{ pid, fp });
                    defer a.free(slug);
                    const agent_dir = try stageIsolatedPiDirAlloc(a, data_dir, env_ptr, slug, rb.bytes());
                    return .{
                        .agent_dir = agent_dir,
                        .provider_id = pi_prov_id,
                        .upstream_model = try a.dupe(u8, matched_id),
                        .fingerprint = fp,
                    };
                }
            };
        }
    } else |_| {}

    // 2. Shared Codex OAuth bridge (ONLY Codex OAuth is allowed to be shared with other agents).
    if (selection.resolve(model)) |codex_mid| {
        if (try codexOAuthProxyEndpointAlloc(a, data_dir, settings_json, env_ptr)) |ep| {
            defer ep.deinit(a);
            const pi_prov_id = try a.dupe(u8, codex_oauth.provider_id);
            errdefer a.free(pi_prov_id);
            // Pi clamps xhigh and max to high unless they have an explicit
            // thinkingLevelMap entry. Its highest CLI level is named max.
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const ar = arena.allocator();
            var thinking: std.json.ObjectMap = .empty;
            for (try selection.levels(ar, null)) |level| {
                if (!std.mem.eql(u8, level, "ultra")) try thinking.put(ar, level, .{ .string = level });
            }
            if (selection.useUltra()) try thinking.put(ar, "max", .{ .string = "ultra" });
            const inputs: []const []const u8 = if (selection.model.input_images) &.{ "text", "image" } else &.{"text"};
            const config = try std.json.Stringify.valueAlloc(ar, .{ .providers = .{ .@"kephal-codex-oauth" = .{
                .baseUrl = ep.base_url,
                .api = "openai-responses",
                .apiKey = ep.proxy_token,
                .models = .{.{
                    .id = codex_mid,
                    .name = codex_mid,
                    .reasoning = selection.model.reasoning,
                    .thinkingLevelMap = std.json.Value{ .object = thinking },
                    .input = inputs,
                    .contextWindow = selection.model.context(),
                    .maxTokens = selection.model.output(),
                }},
            } } }, .{});
            const fp = std.hash.Wyhash.hash(0x91c0de0a, config);
            const slug = try std.fmt.allocPrint(a, "codex-oauth-{x}", .{fp});
            defer a.free(slug);
            const agent_dir = try stageIsolatedPiDirAlloc(a, data_dir, env_ptr, slug, config);
            errdefer a.free(agent_dir);
            return .{
                .agent_dir = agent_dir,
                .provider_id = pi_prov_id,
                .upstream_model = try a.dupe(u8, codex_mid),
                .fingerprint = fp,
            };
        }
    }
    return null;
}

// ── Custom Model Provider Quotas (`providers.quotas`) ────────────────────────

const ProviderQuotaCache = struct {
    mu: std.Io.Mutex = .init,
    cached_at_ms: i64 = 0,
    cfg_hash: u64 = 0,
    json: ?[]u8 = null,
};
var g_quota_cache = ProviderQuotaCache{};

const qJsonStr = @import("shared").fields.trimmedString;

fn qJsonFloat(v: std.json.Value) ?f64 {
    return switch (v) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        .string => |s| std.fmt.parseFloat(f64, std.mem.trim(u8, s, " \t\r\n")) catch null,
        else => null,
    };
}

fn qJsonInt(v: std.json.Value) ?i64 {
    return switch (v) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        .string => |s| std.fmt.parseInt(i64, std.mem.trim(u8, s, " \t\r\n"), 10) catch null,
        else => null,
    };
}

fn parseQuotaTimestamp(v: std.json.Value) i64 {
    switch (v) {
        .integer => |i| return if (i >= 1_000_000_000_000) @divTrunc(i, 1000) else i,
        .float => |f| {
            const i: i64 = @intFromFloat(f);
            return if (i >= 1_000_000_000_000) @divTrunc(i, 1000) else i;
        },
        .string => |raw| {
            const s = std.mem.trim(u8, raw, " \t\r\n");
            if (s.len == 0) return 0;
            if (std.fmt.parseInt(i64, s, 10)) |i| {
                return if (i >= 1_000_000_000_000) @divTrunc(i, 1000) else i;
            } else |_| {}
            return (@import("shared").time.parseStored(s) orelse return 0).seconds;
        },
        else => return 0,
    }
}

fn openCodeGoRootAlloc(a: Allocator, base_url: []const u8) !?[]u8 {
    const root = catalog.stripOpenCodeGoSuffixes(base_url);
    if (root.len == 0) return null;
    return try a.dupe(u8, root);
}

fn openCodeGoFallbackRootAlloc(a: Allocator, root: []const u8) !?[]u8 {
    const uri = std.Uri.parse(root) catch return null;
    const host = switch (uri.host orelse return null) {
        .raw => |s| s,
        .percent_encoded => |s| s,
    };
    if (!std.ascii.eqlIgnoreCase(host, "opencode.ai") and !std.ascii.endsWithIgnoreCase(host, ".opencode.ai")) return null;
    const path = std.mem.trimEnd(u8, switch (uri.path) {
        .raw => |s| s,
        .percent_encoded => |s| s,
    }, "/");
    if (path.len == 0 or std.ascii.eqlIgnoreCase(path, "/zen/go") or std.ascii.eqlIgnoreCase(path, "/zen")) {
        return try std.fmt.allocPrint(a, "{s}://{s}/inference/go", .{ uri.scheme, host });
    }
    if (std.ascii.eqlIgnoreCase(path, "/inference/go")) {
        return try std.fmt.allocPrint(a, "{s}://{s}/zen/go", .{ uri.scheme, host });
    }
    return null;
}

fn buildQuotaErrorJsonAlloc(a: Allocator, pid: []const u8, pname: []const u8, plan: []const u8, emsg: []const u8, now_sec: i64) ![]u8 {
    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    try rb.fieldString(a, &f, "provider_id", pid);
    try rb.fieldString(a, &f, "provider_name", pname);
    try rb.fieldString(a, &f, "kind", "buckets");
    if (plan.len > 0) try rb.fieldString(a, &f, "plan", plan);
    try rb.fieldString(a, &f, "error", emsg);
    try rb.fieldInt(a, &f, "updated_at", now_sec);
    try rb.endObject(a);
    return try rb.buf.toOwnedSlice(a);
}

fn detectQuotaAdapter(id: []const u8, base_url: []const u8) []const u8 {
    const uri = std.Uri.parse(std.mem.trim(u8, base_url, " \t\r\n")) catch return "";
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") and !std.ascii.eqlIgnoreCase(uri.scheme, "https")) return "";
    const host = switch (uri.host orelse return "") {
        .raw => |s| s,
        .percent_encoded => |s| s,
    };
    const path = switch (uri.path) {
        .raw => |s| s,
        .percent_encoded => |s| s,
    };
    if (std.ascii.endsWithIgnoreCase(host, "opencode.ai") or
        std.ascii.startsWithIgnoreCase(path, "/inference/go") or
        std.ascii.startsWithIgnoreCase(path, "/zen/go") or
        std.ascii.eqlIgnoreCase(id, "opencode-go") or
        std.ascii.startsWithIgnoreCase(id, "opencode-go-"))
    {
        return "opencode-go";
    }
    if (std.ascii.eqlIgnoreCase(host, "openrouter.ai") or std.ascii.endsWithIgnoreCase(host, ".openrouter.ai")) return "openrouter";
    if (std.ascii.eqlIgnoreCase(host, "api.deepseek.com") or std.ascii.endsWithIgnoreCase(host, ".deepseek.com")) return "deepseek";
    if (std.ascii.endsWithIgnoreCase(host, "siliconflow.cn") or std.ascii.endsWithIgnoreCase(host, "siliconflow.com")) return "siliconflow";
    if (std.ascii.endsWithIgnoreCase(host, "moonshot.cn") or std.ascii.endsWithIgnoreCase(host, "moonshot.ai")) return "moonshot";
    if (std.ascii.endsWithIgnoreCase(host, "minimax.io") or std.ascii.endsWithIgnoreCase(host, "minimaxi.com")) return "minimax";
    return "";
}

fn resolveApiKeyRefAlloc(a: Allocator, raw: []const u8, env: *const std.process.Environ.Map) ![]u8 {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return &.{};
    if (std.mem.startsWith(u8, s, "$")) {
        const key_name = std.mem.trim(u8, s[1..], "{} ");
        if (env.get(key_name)) |v| return a.dupe(u8, std.mem.trim(u8, v, " \t\r\n"));
        return &.{};
    }
    if (std.ascii.startsWithIgnoreCase(s, "env:")) {
        const key_name = std.mem.trim(u8, s[4..], " \t");
        if (env.get(key_name)) |v| return a.dupe(u8, std.mem.trim(u8, v, " \t\r\n"));
        return &.{};
    }
    return a.dupe(u8, s);
}

const OAuthDiskToken = struct {
    access: []u8 = &.{},
    org_id: []u8 = &.{},
    needs_auth: bool = false,

    fn deinit(self: *OAuthDiskToken, a: Allocator) void {
        if (self.access.len > 0) a.free(self.access);
        if (self.org_id.len > 0) a.free(self.org_id);
        self.* = .{};
    }
};

fn loadOpenCodeOAuthTokenAlloc(a: Allocator, data_dir: []const u8, provider_id: []const u8) ?OAuthDiskToken {
    if (data_dir.len == 0 or std.mem.eql(u8, data_dir, ":memory:")) return null;
    const io = std.Io.Threaded.global_single_threaded.io();
    const p = std.fs.path.join(a, &.{ data_dir, "opencode-oauth.json" }) catch return null;
    defer a.free(p);
    const raw = std.Io.Dir.cwd().readFileAlloc(io, p, a, .limited(256 << 10)) catch return null;
    defer a.free(raw);
    const parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const pv = parsed.value.object.get("providers") orelse return null;
    if (pv != .object) return null;
    const tv = pv.object.get(provider_id) orelse return null;
    if (tv != .object) return null;
    const acc = qJsonStr(tv.object, "access");
    const org = qJsonStr(tv.object, "org_id");
    const needs = if (tv.object.get("needs_auth")) |nb| (nb == .bool and nb.bool) else false;
    if (acc.len == 0 and !needs) return null;
    return .{
        .access = if (acc.len > 0) (a.dupe(u8, acc) catch &.{}) else &.{},
        .org_id = if (org.len > 0) (a.dupe(u8, org) catch &.{}) else &.{},
        .needs_auth = needs,
    };
}

fn fetchProviderQuotaEntryJsonAlloc(
    a: Allocator,
    data_dir: []const u8,
    prov_obj: std.json.ObjectMap,
    env: *const std.process.Environ.Map,
    now_sec: i64,
    cancel: ?*const std.atomic.Value(bool),
) !?[]u8 {
    if (prov_obj.get("enabled")) |ev| if (ev == .bool and !ev.bool) return null;
    const pid = qJsonStr(prov_obj, "id");
    const pname_raw = qJsonStr(prov_obj, "name");
    const pname = if (pname_raw.len > 0) pname_raw else pid;
    const base_url = qJsonStr(prov_obj, "base_url");
    if (pid.len == 0 or base_url.len == 0) return null;
    const adapter = detectQuotaAdapter(pid, base_url);
    if (adapter.len == 0) return null;

    const auth_mode = qJsonStr(prov_obj, "auth_mode");
    const is_oauth = std.ascii.eqlIgnoreCase(auth_mode, "oauth");

    var bearer: []u8 = &.{};
    defer if (bearer.len > 0) a.free(bearer);
    var org_id: []u8 = &.{};
    defer if (org_id.len > 0) a.free(org_id);

    if (is_oauth and std.mem.eql(u8, adapter, "opencode-go")) {
        var tok = loadOpenCodeOAuthTokenAlloc(a, data_dir, pid) orelse return null;
        defer tok.deinit(a);
        if (tok.needs_auth or tok.access.len == 0) {
            var rb: shared.json_raw.RawBuilder = .{};
            errdefer rb.deinit(a);
            var f = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &f, "provider_id", pid);
            try rb.fieldString(a, &f, "provider_name", pname);
            try rb.fieldString(a, &f, "kind", "buckets");
            try rb.fieldString(a, &f, "plan", "Go");
            try rb.fieldString(a, &f, "error", "OAuth sign-in required");
            try rb.fieldInt(a, &f, "updated_at", now_sec);
            try rb.endObject(a);
            return try rb.buf.toOwnedSlice(a);
        }
        bearer = try a.dupe(u8, tok.access);
        if (tok.org_id.len > 0) org_id = try a.dupe(u8, tok.org_id);
    } else {
        bearer = try resolveApiKeyRefAlloc(a, qJsonStr(prov_obj, "api_key"), env);
        if (bearer.len == 0) return null;
    }

    var hdrs: std.ArrayList(http.HeaderKV) = .empty;
    defer hdrs.deinit(a);
    try hdrs.append(a, .{ .name = "Accept", .value = "application/json" });
    const auth_val = try std.fmt.allocPrint(a, "Bearer {s}", .{bearer});
    defer a.free(auth_val);
    try hdrs.append(a, .{ .name = "Authorization", .value = auth_val });
    if (org_id.len > 0) {
        try hdrs.append(a, .{ .name = "x-opencode-org-id", .value = org_id });
    }

    if (std.mem.eql(u8, adapter, "opencode-go")) {
        const root = (try openCodeGoRootAlloc(a, base_url)) orelse return null;
        defer a.free(root);
        var endpoint = try std.fmt.allocPrint(a, "{s}/v1/usage", .{root});
        defer a.free(endpoint);
        var resp = http.fetch(a, .{ .url = endpoint, .headers = hdrs.items, .timeout_ms = 7_000, .cancel = cancel }) catch {
            return try buildQuotaErrorJsonAlloc(a, pid, pname, "Go", "Usage endpoint unreachable", now_sec);
        };
        if (resp.status == 404) {
            if (try openCodeGoFallbackRootAlloc(a, root)) |alt_root| {
                defer a.free(alt_root);
                const alt_endpoint = try std.fmt.allocPrint(a, "{s}/v1/usage", .{alt_root});
                if (http.fetch(a, .{ .url = alt_endpoint, .headers = hdrs.items, .timeout_ms = 7_000, .cancel = cancel })) |alt_resp| {
                    resp.deinit(a);
                    resp = alt_resp;
                    a.free(endpoint);
                    endpoint = alt_endpoint;
                } else |_| {
                    a.free(alt_endpoint);
                }
            }
        }
        defer resp.deinit(a);
        if (resp.status == 401 or resp.status == 403 or resp.status < 200 or resp.status >= 300) {
            var diag_buf: [160]u8 = undefined;
            const emsg: []const u8 = if (resp.status == 401)
                (if (is_oauth) "OAuth session expired" else "Invalid API key")
            else if (resp.status == 403)
                "No active Go subscription"
            else
                std.fmt.bufPrint(&diag_buf, "Usage request failed (HTTP {d}: {s})", .{ resp.status, endpoint }) catch "Usage request failed";
            return try buildQuotaErrorJsonAlloc(a, pid, pname, "Go", emsg, now_sec);
        }
        const parsed = std.json.parseFromSlice(std.json.Value, a, resp.body, .{}) catch return null;
        defer parsed.deinit();
        if (parsed.value != .object) return null;
        const uobj = if (parsed.value.object.get("usage")) |uv| (if (uv == .object) uv.object else parsed.value.object) else parsed.value.object;
        const specs = [_]struct { key: []const u8, label: []const u8, mins: i64 }{
            .{ .key = "rolling", .label = "5h window", .mins = 300 },
            .{ .key = "weekly", .label = "Weekly", .mins = 10080 },
            .{ .key = "monthly", .label = "Monthly", .mins = 43200 },
        };
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &f, "provider_id", pid);
        try rb.fieldString(a, &f, "provider_name", pname);
        try rb.fieldString(a, &f, "kind", "buckets");
        try rb.fieldString(a, &f, "plan", "Go");
        try rb.fieldKey(a, &f, "quota");
        var fq = true;
        try rb.beginObject(a);
        try rb.fieldKey(a, &fq, "buckets");
        try rb.beginArray(a);
        var bcount: usize = 0;
        for (specs) |sp| {
            const wv = uobj.get(sp.key) orelse continue;
            if (wv != .object) continue;
            if (bcount > 0) try rb.appendByte(a, ',');
            bcount += 1;
            const used = std.math.clamp(if (wv.object.get("percent")) |pv| (qJsonFloat(pv) orelse 0) else 0, 0.0, 100.0);
            const resets = if (wv.object.get("resetsAt")) |rv| parseQuotaTimestamp(rv) else 0;
            var bf = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &bf, "id", sp.key);
            try rb.fieldString(a, &bf, "label", sp.label);
            try rb.fieldKey(a, &bf, "used_percent");
            const pct_s = try std.fmt.allocPrint(a, "{d:.2}", .{used});
            defer a.free(pct_s);
            try rb.appendRaw(a, pct_s);
            if (resets > 0) try rb.fieldInt(a, &bf, "resets_at", resets);
            try rb.fieldInt(a, &bf, "window_minutes", sp.mins);
            try rb.endObject(a);
        }
        try rb.endArray(a);
        try rb.fieldInt(a, &fq, "updated_at", now_sec);
        try rb.endObject(a);
        try rb.fieldInt(a, &f, "updated_at", now_sec);
        try rb.endObject(a);
        if (bcount == 0) {
            rb.deinit(a);
            return null;
        }
        return try rb.buf.toOwnedSlice(a);
    }

    if (std.mem.eql(u8, adapter, "deepseek") or std.mem.eql(u8, adapter, "siliconflow") or std.mem.eql(u8, adapter, "moonshot")) {
        const uri = std.Uri.parse(base_url) catch return null;
        const host = switch (uri.host orelse return null) {
            .raw => |s| s,
            .percent_encoded => |s| s,
        };
        const path = if (std.mem.eql(u8, adapter, "deepseek"))
            "/user/balance"
        else if (std.mem.eql(u8, adapter, "siliconflow"))
            "/v1/user/info"
        else
            "/v1/users/me/balance";
        const endpoint = try std.fmt.allocPrint(a, "{s}://{s}{s}", .{ uri.scheme, host, path });
        defer a.free(endpoint);
        const resp = http.fetch(a, .{ .url = endpoint, .headers = hdrs.items, .timeout_ms = 7_000, .cancel = cancel }) catch return null;
        defer resp.deinit(a);
        if (resp.status < 200 or resp.status >= 300) return null;
        const parsed = std.json.parseFromSlice(std.json.Value, a, resp.body, .{}) catch return null;
        defer parsed.deinit();
        if (parsed.value != .object) return null;

        var total_val: ?f64 = null;
        var sym: []const u8 = "¥";
        if (std.mem.eql(u8, adapter, "deepseek")) {
            if (parsed.value.object.get("balance_infos")) |arr| if (arr == .array and arr.array.items.len > 0) {
                const b0 = arr.array.items[0];
                if (b0 == .object) {
                    if (b0.object.get("total_balance")) |tb| total_val = qJsonFloat(tb);
                    if (std.ascii.eqlIgnoreCase(qJsonStr(b0.object, "currency"), "USD")) sym = "$";
                }
            };
        } else if (std.mem.eql(u8, adapter, "siliconflow")) {
            if (std.ascii.endsWithIgnoreCase(host, ".com")) sym = "$";
            if (parsed.value.object.get("data")) |dv| if (dv == .object) {
                if (dv.object.get("totalBalance")) |tb| total_val = qJsonFloat(tb);
                if (total_val == null) if (dv.object.get("balance")) |tb| {
                    total_val = qJsonFloat(tb);
                };
            };
        } else {
            if (std.ascii.endsWithIgnoreCase(host, ".ai")) sym = "$";
            if (parsed.value.object.get("data")) |dv| if (dv == .object) {
                if (dv.object.get("available_balance")) |tb| total_val = qJsonFloat(tb);
            };
        }
        const val = total_val orelse return null;
        const bal_str = try std.fmt.allocPrint(a, "{s}{d:.2}", .{ sym, val });
        defer a.free(bal_str);
        const bal_status = if (val <= 0) "empty" else if (val < 5) "low" else "ok";
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &f, "provider_id", pid);
        try rb.fieldString(a, &f, "provider_name", pname);
        try rb.fieldString(a, &f, "kind", "balance");
        try rb.fieldString(a, &f, "balance", bal_str);
        try rb.fieldString(a, &f, "balance_status", bal_status);
        try rb.fieldInt(a, &f, "updated_at", now_sec);
        try rb.endObject(a);
        return try rb.buf.toOwnedSlice(a);
    }

    return null;
}

/// Fetches live quota/balance telemetry for enabled custom model providers (60s cache unless `force`).
pub fn fetchProviderQuotasJsonAlloc(a: Allocator, data_dir: []const u8, settings_wrapper_json: []const u8, force: bool) ![]u8 {
    return fetchProviderQuotasJsonAllocMode(a, data_dir, settings_wrapper_json, force, false, null);
}

/// Fetches quota/balance telemetry for enabled custom model providers.
/// When `cached_only` is true and a cache entry exists for the current settings,
/// returns the cached snapshot immediately from RAM without network I/O.
pub fn fetchProviderQuotasJsonAllocMode(a: Allocator, data_dir: []const u8, settings_wrapper_json: []const u8, force: bool, cached_only: bool, cancel: ?*const std.atomic.Value(bool)) ![]u8 {
    if (cancel) |flag| if (flag.load(.acquire)) return error.Canceled;
    if (std.mem.eql(u8, data_dir, ":memory:")) {
        return a.dupe(u8, "{\"providers\":{},\"updated_at\":0}");
    }
    const io = std.Io.Threaded.global_single_threaded.io();
    const now_ms = std.Io.Clock.awake.now(io).toMilliseconds();
    const now_sec = std.Io.Clock.real.now(io).toSeconds();
    const cfg_hash = std.hash.Wyhash.hash(0, settings_wrapper_json);

    if (!force) {
        g_quota_cache.mu.lockUncancelable(io);
        defer g_quota_cache.mu.unlock(io);
        if (g_quota_cache.json) |cached| {
            if (g_quota_cache.cfg_hash == cfg_hash and (cached_only or (now_ms - g_quota_cache.cached_at_ms) < 60_000)) {
                return a.dupe(u8, cached);
            }
        }
    }

    const parsed = std.json.parseFromSlice(std.json.Value, a, std.mem.trim(u8, settings_wrapper_json, " \t\r\n"), .{}) catch {
        return a.dupe(u8, "{\"providers\":{},\"updated_at\":0}");
    };
    defer parsed.deinit();
    if (parsed.value != .object) return a.dupe(u8, "{\"providers\":{},\"updated_at\":0}");
    const root_obj = if (parsed.value.object.get("settings")) |sv| (if (sv == .object) sv.object else parsed.value.object) else parsed.value.object;
    const mp_v = root_obj.get("model_providers") orelse return a.dupe(u8, "{\"providers\":{},\"updated_at\":0}");
    if (mp_v != .array or mp_v.array.items.len == 0) return a.dupe(u8, "{\"providers\":{},\"updated_at\":0}");

    var env = (std.process.Environ{
        .block = if (builtin.os.tag == .windows) .global else .{ .slice = std.mem.span(std.c.environ) },
    }).createMap(a) catch return a.dupe(u8, "{\"providers\":{},\"updated_at\":0}");
    defer env.deinit();

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    try rb.fieldKey(a, &f, "providers");
    var fp = true;
    try rb.beginObject(a);
    for (mp_v.array.items) |item| {
        if (cancel) |flag| if (flag.load(.acquire)) return error.Canceled;
        if (item != .object) continue;
        const pid = qJsonStr(item.object, "id");
        if (pid.len == 0) continue;
        if (try fetchProviderQuotaEntryJsonAlloc(a, data_dir, item.object, &env, now_sec, cancel)) |entry_json| {
            defer a.free(entry_json);
            try rb.fieldRaw(a, &fp, pid, entry_json);
        }
    }
    try rb.endObject(a);
    try rb.fieldInt(a, &f, "updated_at", now_sec);
    try rb.endObject(a);

    if (cancel) |flag| if (flag.load(.acquire)) return error.Canceled;
    const out = try rb.buf.toOwnedSlice(a);
    g_quota_cache.mu.lockUncancelable(io);
    if (g_quota_cache.json) |old| std.heap.page_allocator.free(old);
    g_quota_cache.json = std.heap.page_allocator.dupe(u8, out) catch null;
    g_quota_cache.cfg_hash = cfg_hash;
    g_quota_cache.cached_at_ms = now_ms;
    g_quota_cache.mu.unlock(io);
    return out;
}

test "providers catalog @embedFile, Responses<->Chat translation, and authenticated loopback proxy" {
    const a = std.testing.allocator;
    try std.testing.expect(std.mem.indexOf(u8, builtinPresetsJson(), "\"openai\"") != null);

    const chat_req = try translateResponsesToChatRequestAlloc(a, "{\"model\":\"deepseek-chat\",\"instructions\":\"Be brief\",\"input\":\"hello\",\"stream\":true}");
    defer a.free(chat_req);
    try std.testing.expect(std.mem.indexOf(u8, chat_req, "\"messages\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, chat_req, "\"role\":\"system\"") != null);

    var sse: ResponsesSse = .{ .a = a, .source = .chat };
    defer sse.deinit();
    var events: std.ArrayList(u8) = .empty;
    defer events.deinit(a);
    try sse.feedLine("data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}", &events);
    try std.testing.expect(std.mem.indexOf(u8, events.items, "response.output_text.delta") != null);

    const proxy = try ProviderProxy.start(a, "/tmp");
    defer proxy.stop();
    const base = try proxy.baseUrlAlloc(a);
    defer a.free(base);
    const url = try std.fmt.allocPrint(a, "{s}/_kephal/health", .{base});
    defer a.free(url);

    // Reject missing token
    const unauth = try http.fetch(a, .{ .url = url, .timeout_ms = 5000 });
    defer unauth.deinit(a);
    try std.testing.expectEqual(@as(u16, 401), unauth.status);

    // Accept valid proxy token
    const auth = try http.fetch(a, .{ .url = url, .headers = &.{.{ .name = proxy_token_header, .value = &proxy.token }}, .timeout_ms = 5000 });
    defer auth.deinit(a);
    try std.testing.expectEqual(@as(u16, 200), auth.status);
}

test "Codex Chat bridge keeps typed input, assistant history, images and tool results" {
    const t = std.testing;
    const payload =
        \\{"model":"sample","stream":true,"instructions":"Base","input":[
        \\ {"type":"message","role":"developer","content":[{"type":"input_text","text":"Guide"}]},
        \\ {"type":"message","role":"user","content":[{"type":"input_text","text":"问题"},{"type":"input_text","text":"第二行"}]},
        \\ {"type":"reasoning","summary":[]},
        \\ {"type":"message","role":"assistant","content":[{"type":"output_text","text":"答复"}]},
        \\ {"type":"function_call","call_id":"c1","name":"lookup","arguments":"{}"},
        \\ {"type":"function_call_output","call_id":"c1","output":[{"type":"input_text","text":"result"}]},
        \\ {"role":"user","content":[{"type":"input_text","text":"？"},{"type":"input_image","image_url":"data:image/png;base64,AA=="}]}],
        \\ "tools":[{"type":"web_search"},{"type":"function","name":"lookup","parameters":{"type":"object"}}],"tool_choice":{"type":"function","name":"lookup"}}
    ;
    const body = try translateResponsesToChatRequestAlloc(t.allocator, payload);
    defer t.allocator.free(body);
    const parsed = try std.json.parseFromSlice(std.json.Value, t.allocator, body, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    const msgs = obj.get("messages").?.array.items;
    try t.expectEqual(7, msgs.len);
    for ([_][]const u8{ "system", "system", "user", "assistant", "assistant", "tool", "user" }, msgs) |role, msg| {
        try t.expectEqualStrings(role, shared.fields.string(msg.object, "role"));
    }
    for ([_][]const u8{ "Base", "Guide", "问题\n第二行", "答复" }, msgs[0..4]) |text, msg| {
        try t.expectEqualStrings(text, shared.fields.string(msg.object, "content"));
    }
    try t.expectEqualStrings("c1", msgs[4].object.get("tool_calls").?.array.items[0].object.get("id").?.string);
    try t.expectEqualStrings("c1", shared.fields.string(msgs[5].object, "tool_call_id"));
    try t.expectEqualStrings("result", shared.fields.string(msgs[5].object, "content"));
    const parts = msgs[6].object.get("content").?.array.items;
    try t.expectEqualStrings("text", shared.fields.string(parts[0].object, "type"));
    try t.expectEqualStrings("？", shared.fields.string(parts[0].object, "text"));
    try t.expectEqualStrings("data:image/png;base64,AA==", parts[1].object.get("image_url").?.object.get("url").?.string);
    const tools = obj.get("tools").?.array.items;
    try t.expectEqual(1, tools.len);
    try t.expectEqualStrings("lookup", obj.get("tool_choice").?.object.get("function").?.object.get("name").?.string);
    try t.expectEqualStrings("lookup", tools[0].object.get("function").?.object.get("name").?.string);
}

fn bridgeTestEvent(arena: Allocator, bytes: []const u8, event: []const u8, index: usize) !std.json.ObjectMap {
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    var seen: usize = 0;
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "data: ")) continue;
        const obj = (try std.json.parseFromSliceLeaky(std.json.Value, arena, line[6..], .{})).object;
        if (!std.mem.eql(u8, shared.fields.string(obj, "type"), event)) continue;
        if (seen == index) return obj;
        seen += 1;
    }
    return error.MissingBridgeEvent;
}

fn expectBridgeMessageStatus(bytes: []const u8, status: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const item = (try bridgeTestEvent(a, bytes, "response.output_item.done", 0)).get("item").?.object;
    const response = (try bridgeTestEvent(a, bytes, "response.incomplete", 0)).get("response").?.object;
    const final = response.get("output").?.array.items[0].object;
    try std.testing.expectEqualStrings("message", shared.fields.string(item, "type"));
    try std.testing.expectEqualStrings(status, shared.fields.string(item, "status"));
    try std.testing.expectEqualStrings(status, shared.fields.string(final, "status"));
    try std.testing.expectEqualStrings(shared.fields.string(item, "id"), shared.fields.string(final, "id"));
    try std.testing.expect(item.get("phase") == null and final.get("phase") == null);
}

test "Responses tool namespaces round trip across Chat and Messages without splitting ordinary names" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const payload =
        \\{"model":"m","tools":[
        \\ {"type":"function","name":"plain__read"},
        \\ {"type":"namespace","name":"files","tools":[{"type":"function","name":"read","parameters":{"type":"object"}}]},
        \\ {"type":"namespace","name":"very_long_group_name_that_cannot_fit_the_normal_sixty_four_character_limit","tools":[{"type":"function","name":"read"}]}],
        \\ "input":[{"type":"function_call","namespace":"files","name":"read","arguments":"{}","call_id":"r"}],
        \\ "tool_choice":{"type":"function","namespace":"files","name":"read"}}
    ;
    var names = ToolNames.init(t.allocator);
    defer names.deinit();
    const body = try translateResponsesRequest(a, payload, .chat, &names);
    const req = (try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{})).object;
    const funcs = req.get("tools").?.array.items;
    try t.expectEqual(3, funcs.len);
    try t.expect(names.lookup("plain__read") == null);
    const long = funcs[2].object.get("function").?.object.get("name").?.string;
    try t.expect(long.len <= 64);
    try t.expectEqualStrings("read", names.lookup(long).?.name);
    try t.expectEqualStrings("files__read", req.get("tool_choice").?.object.get("function").?.object.get("name").?.string);
    const history = req.get("messages").?.array.items[0].object.get("tool_calls").?.array.items[0];
    try t.expectEqualStrings("files__read", history.object.get("function").?.object.get("name").?.string);
    var sse: ResponsesSse = .{ .a = a, .source = .chat, .names = &names };
    var out: std.ArrayList(u8) = .empty;
    try sse.feedLine(
        \\data: {"choices":[{"delta":{"tool_calls":[{"id":"r","function":{"name":"files__read","arguments":"{}"}}]},"finish_reason":"tool_calls"}]}
    , &out);
    try sse.feedLine("data: [DONE]", &out);
    const anthropic = try translateResponsesToAnthropicRequestAlloc(a, payload);
    try t.expect(std.mem.indexOf(u8, anthropic, "\"name\":\"files__read\"") != null);
    const reply = try fromAnthropicResponse(a,
        \\{"content":[{"type":"tool_use","id":"r","name":"files__read","input":{}}],"stop_reason":"tool_use"}
    , &names);
    const messages = (try std.json.parseFromSliceLeaky(std.json.Value, a, reply, .{})).object;
    for ([_]std.json.ObjectMap{
        (try bridgeTestEvent(a, out.items, "response.output_item.added", 0)).get("item").?.object,
        try bridgeTestEvent(a, out.items, "response.function_call_arguments.done", 0),
        (try bridgeTestEvent(a, out.items, "response.output_item.done", 0)).get("item").?.object,
        messages.get("output").?.array.items[0].object,
    }) |call| {
        try t.expectEqualStrings("files", shared.fields.string(call, "namespace"));
        try t.expectEqualStrings("read", shared.fields.string(call, "name"));
        try t.expectEqual(0, call.get("encrypted_function_args").?.array.items.len);
    }
}

test "Chat requests opt into streaming usage and preserve DeepSeek reasoning with its calls" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try translateResponsesToChatRequestAlloc(a,
        \\{"model":"DeepSeek-v4","stream":true,"prompt_cache_key":"thread","reasoning":{"effort":"high"},"parallel_tool_calls":true,
        \\ "input":[{"type":"reasoning","summary":[{"type":"summary_text","text":"step"}]},
        \\ {"role":"assistant","type":"message","phase":"commentary","content":"checking"},
        \\ {"type":"function_call","call_id":"c","name":"lookup","arguments":"{}"},
        \\ {"type":"function_call_output","call_id":"c","output":"ok"},
        \\ {"type":"reasoning","summary":[{"type":"summary_text","text":"next"}]},
        \\ {"type":"function_call","call_id":"b","name":"lookup","arguments":"{}"}],
        \\ "tools":[{"type":"function","name":"lookup"}]}
    );
    const chat = (try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{})).object;
    try t.expect(chat.get("stream_options").?.object.get("include_usage").?.bool);
    try t.expectEqualStrings("thread", shared.fields.string(chat, "prompt_cache_key"));
    try t.expectEqualStrings("high", shared.fields.string(chat, "reasoning_effort"));
    try t.expect(chat.get("parallel_tool_calls").?.bool);
    const messages = chat.get("messages").?.array.items;
    try t.expectEqual(3, messages.len);
    try t.expectEqualStrings("step", shared.fields.string(messages[0].object, "reasoning_content"));
    try t.expectEqualStrings("checking", shared.fields.string(messages[0].object, "content"));
    try t.expectEqualStrings("c", messages[0].object.get("tool_calls").?.array.items[0].object.get("id").?.string);
    try t.expectEqualStrings("c", shared.fields.string(messages[1].object, "tool_call_id"));
    try t.expectEqualStrings("next", shared.fields.string(messages[2].object, "reasoning_content"));
    const plain = try translateResponsesToChatRequestAlloc(a,
        \\{"model":"other","input":[{"type":"reasoning","summary":[{"text":"step"}]},{"role":"assistant","content":"ok"}]}
    );
    try t.expect(std.mem.indexOf(u8, plain, "stream_options") == null and std.mem.indexOf(u8, plain, "step") == null);
    const from_messages = try translateAnthropicToChatRequestAlloc(a,
        \\{"model":"deepseek","stream":true,"tool_choice":{"type":"tool","name":"read","disable_parallel_tool_use":true},
        \\ "tools":[{"name":"read","input_schema":{"type":"object"}}],"stop_sequences":["END"],
        \\ "messages":[{"role":"assistant","content":[{"type":"thinking","thinking":"step"},{"type":"text","text":"ok"}]}]}
    );
    const claude = (try std.json.parseFromSliceLeaky(std.json.Value, a, from_messages, .{})).object;
    try t.expect(claude.get("stream_options").?.object.get("include_usage").?.bool);
    try t.expectEqualStrings("step", claude.get("messages").?.array.items[0].object.get("reasoning_content").?.string);
    try t.expectEqualStrings("END", claude.get("stop").?.array.items[0].string);
    try t.expect(!claude.get("parallel_tool_calls").?.bool);
    try t.expectEqualStrings("read", claude.get("tool_choice").?.object.get("function").?.object.get("name").?.string);
}

test "Chat cache aliases honor nested details, missing totals and separate prompt accounting" {
    const t = std.testing;
    for ([_][]const u8{
        \\{"usage":{"prompt_tokens":100,"prompt_tokens_details":{"cached_tokens":60,"cache_write_tokens":10},"prompt_cache_hit_tokens":40}}
        ,
        \\{"usage":{"prompt_cache_miss_tokens":40,"prompt_cache_hit_tokens":60,"cache_write_tokens":10}}
        ,
        \\{"usage":{"prompt_tokens":30,"cache_read_input_tokens":60,"cache_creation_input_tokens":10}}
        ,
        \\{"usage":{"input_tokens":100,"input_tokens_details":{"cached_tokens":60,"cache_write_tokens":10}}}
        ,
        \\{"usage":{"prompt_tokens":100,"cache_read_input_tokens":60,"cache_creation_input_tokens":10}}
        ,
    }) |raw| {
        const parsed = try std.json.parseFromSlice(std.json.Value, t.allocator, raw, .{});
        defer parsed.deinit();
        var usage: BridgeUsage = .{};
        usage.observe(parsed.value.object, .chat);
        try t.expectEqual(100, usage.responses().input_tokens);
        try t.expectEqual(30, usage.messages().input_tokens);
        try t.expectEqual(60, usage.messages().cache_read_input_tokens);
        try t.expectEqual(10, usage.messages().cache_creation_input_tokens);
    }
}

test "Chat stream preserves late cache counters, reasoning, tool progress and distinct answer IDs" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var sse: ResponsesSse = .{ .a = t.allocator, .source = .chat };
    defer sse.deinit();
    var messages: ChatToAnthropicSse = .{ .a = t.allocator };
    defer messages.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(t.allocator);
    var claude: std.ArrayList(u8) = .empty;
    defer claude.deinit(t.allocator);
    for ([_][]const u8{
        \\data: {"choices":[{"delta":{"reasoning_content":"step"}}],"usage":{"prompt_tokens":1000}}
        ,
        \\data: {"choices":[{"delta":{"content":"checking"}}],"usage":null}
        ,
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","function":{"name":"run","arguments":"{}"}}]},"finish_reason":"tool_calls"}]}
        ,
        \\data: {"choices":[],"usage":{"prompt_tokens":1000,"prompt_tokens_details":{"cached_tokens":0,"cache_write_tokens":10},"prompt_cache_hit_tokens":700,"completion_tokens":32,"completion_tokens_details":{"reasoning_tokens":11}}}
        ,
        \\data: {"usage":{"prompt_tokens":1000,"prompt_cache_hit_tokens":700,"completion_tokens":32}}
        ,
        "data: [DONE]",
    }) |line| {
        try sse.feedLine(line, &out);
        try messages.feedLine(line, &claude);
    }
    const response = (try bridgeTestEvent(a, out.items, "response.completed", 0)).get("response").?.object;
    const items = response.get("output").?.array.items;
    try t.expectEqual(3, items.len);
    try t.expectEqualStrings("step", items[0].object.get("summary").?.array.items[0].object.get("text").?.string);
    const progress = (try bridgeTestEvent(a, out.items, "response.output_item.done", 1)).get("item").?.object;
    try t.expectEqualStrings("commentary", shared.fields.string(progress, "phase"));
    try t.expectEqualStrings("commentary", shared.fields.string(items[1].object, "phase"));
    try t.expectEqualStrings("a", shared.fields.string(items[2].object, "call_id"));
    const u = response.get("usage").?.object;
    try t.expectEqual(1032, u.get("total_tokens").?.integer);
    try t.expectEqual(700, u.get("input_tokens_details").?.object.get("cached_tokens").?.integer);
    try t.expectEqual(10, u.get("input_tokens_details").?.object.get("cache_write_tokens").?.integer);
    try t.expectEqual(11, u.get("output_tokens_details").?.object.get("reasoning_tokens").?.integer);
    const delta = try bridgeTestEvent(a, claude.items, "message_delta", 0);
    try t.expectEqualStrings("tool_use", delta.get("delta").?.object.get("stop_reason").?.string);
    const usage = delta.get("usage").?.object;
    try t.expectEqual(290, usage.get("input_tokens").?.integer);
    try t.expectEqual(700, usage.get("cache_read_input_tokens").?.integer);
    try t.expectEqual(10, usage.get("cache_creation_input_tokens").?.integer);
    try t.expectEqual(32, usage.get("output_tokens").?.integer);
    const answer = try translateChatResponseToResponsesAlloc(a,
        \\{"choices":[{"message":{"content":"done"},"finish_reason":"stop"}],"usage":{"prompt_tokens":200,"cached_tokens":150,"completion_tokens":3}}
    );
    const end = (try std.json.parseFromSliceLeaky(std.json.Value, a, answer, .{})).object;
    const final = end.get("output").?.array.items[0].object;
    try t.expectEqualStrings("final_answer", shared.fields.string(final, "phase"));
    try t.expect(!std.mem.eql(u8, shared.fields.string(final, "id"), shared.fields.string(progress, "id")));
    try t.expectEqual(150, end.get("usage").?.object.get("input_tokens_details").?.object.get("cached_tokens").?.integer);
}

test "Messages cache creation and read counters survive split usage and buffered responses" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var sse: ResponsesSse = .{ .a = a };
    var out: std.ArrayList(u8) = .empty;
    for ([_][]const u8{
        \\data: {"type":"message_start","message":{"usage":{"input_tokens":15,"cache_read_input_tokens":30,"cache_creation":{"ephemeral_5m_input_tokens":6,"ephemeral_1h_input_tokens":4},"output_tokens":1}}}
        ,
        \\data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":"ok"}}
        ,
        \\data: {"type":"content_block_stop","index":0}
        ,
        \\data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":5}}
        ,
        \\data: {"type":"message_stop"}
        ,
    }) |line| try sse.feedLine(line, &out);
    const streamed = (try bridgeTestEvent(a, out.items, "response.completed", 0)).get("response").?.object;
    const buffered = try translateAnthropicResponseToResponsesAlloc(a,
        \\{"content":[{"type":"text","text":"ok"}],"usage":{"input_tokens":15,"cache_read_input_tokens":30,"cache_creation_input_tokens":10,"output_tokens":5}}
    );
    for ([_]std.json.ObjectMap{ streamed, (try std.json.parseFromSliceLeaky(std.json.Value, a, buffered, .{})).object }) |reply| {
        const usage = reply.get("usage").?.object;
        try t.expectEqual(55, usage.get("input_tokens").?.integer);
        try t.expectEqual(60, usage.get("total_tokens").?.integer);
        try t.expectEqual(30, usage.get("input_tokens_details").?.object.get("cached_tokens").?.integer);
        try t.expectEqual(10, usage.get("input_tokens_details").?.object.get("cache_write_tokens").?.integer);
    }
    const claude = try translateChatResponseToAnthropicAlloc(a,
        \\{"choices":[{"message":{"reasoning_content":"step","content":"ok"},"finish_reason":"length"}],"usage":{"prompt_tokens":55,"num_cached_tokens":"30","cache_write_tokens":10,"completion_tokens":5}}
    );
    const msg = (try std.json.parseFromSliceLeaky(std.json.Value, a, claude, .{})).object;
    try t.expectEqualStrings("max_tokens", shared.fields.string(msg, "stop_reason"));
    try t.expectEqualStrings("thinking", msg.get("content").?.array.items[0].object.get("type").?.string);
    try t.expectEqual(15, msg.get("usage").?.object.get("input_tokens").?.integer);
}

test "Codex Chat bridge opens a message before deltas and persists the complete answer once" {
    const t = std.testing;
    var sse: ResponsesSse = .{ .a = t.allocator, .source = .chat };
    defer sse.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(t.allocator);
    try sse.feedLine(
        \\data: {"id":"chat-1","model":"sample","choices":[{"delta":{"role":"assistant","content":null}}]}
    , &out);
    try sse.feedLine(
        \\data: {"choices":[{"delta":{"content":"你"}}]}
    , &out);
    try t.expect(std.mem.indexOf(u8, out.items, "event: response.output_text.delta") != null);
    try sse.feedLine(
        \\data: {"choices":[{"delta":{"content":"好\n\""},"finish_reason":"stop"}]}
    , &out);
    try sse.feedLine(
        \\data: {"choices":[],"usage":{"prompt_tokens":10,"completion_tokens":3}}
    , &out);
    try sse.feedLine("data: [DONE]\r", &out);
    try sse.finish(&out);
    const order = [_][]const u8{
        "response.created",           "response.output_item.added", "response.content_part.added",
        "response.output_text.delta", "response.output_text.delta", "response.output_text.done",
        "response.content_part.done", "response.output_item.done",  "response.completed",
    };
    var item_id: []const u8 = "";
    defer t.allocator.free(item_id);
    var i: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, out.items, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "data: ")) continue;
        const p = try std.json.parseFromSlice(std.json.Value, t.allocator, line[6..], .{});
        defer p.deinit();
        const o = p.value.object;
        try t.expect(i < order.len);
        try t.expectEqualStrings(order[i], shared.fields.string(o, "type"));
        if (i == 1) {
            const item = o.get("item").?.object;
            try t.expectEqualStrings("assistant", shared.fields.string(item, "role"));
            item_id = try t.allocator.dupe(u8, shared.fields.string(item, "id"));
            try t.expect(item_id.len > 0);
        }
        if (i >= 2 and i <= 6) try t.expectEqualStrings(item_id, shared.fields.string(o, "item_id"));
        if (i == 7 or i == 8) {
            const item = if (i == 7) o.get("item").? else o.get("response").?.object.get("output").?.array.items[0];
            try t.expectEqualStrings("你好\n\"", item.object.get("content").?.array.items[0].object.get("text").?.string);
        }
        if (i == 8) {
            const response = o.get("response").?.object;
            try t.expectEqualStrings("chat-1", shared.fields.string(response, "id"));
            try t.expectEqual(13, response.get("usage").?.object.get("total_tokens").?.integer);
        }
        i += 1;
    }
    try t.expectEqual(order.len, i);
}

test "Codex Chat bridge rejects empty streams and retains explicit incomplete status" {
    const t = std.testing;
    for ([_][]const u8{
        "data: [DONE]",
        "data: {\"choices\":[{\"delta\":{\"content\":\" \"}}]}",
        "data: {\"error\":{\"message\":\"unavailable\"}}",
        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"length\"}]}",
    }, 0..) |line, i| {
        var sse: ResponsesSse = .{ .a = t.allocator, .source = .chat };
        defer sse.deinit();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(t.allocator);
        try sse.feedLine(line, &out);
        try sse.finish(&out);
        try t.expect(sse.done);
        try t.expectEqual(1, std.mem.count(u8, out.items, if (i == 3) "event: response.incomplete" else "event: response.failed"));
        try t.expectEqual(0, std.mem.count(u8, out.items, "event: response.completed"));
    }
}

test "Codex Chat bridge serializes interleaved function calls without a blank message" {
    const t = std.testing;
    var sse: ResponsesSse = .{ .a = t.allocator, .source = .chat };
    defer sse.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(t.allocator);
    try sse.feedLine(
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"first","arguments":"{"}},{"index":1,"id":"c2","function":{"name":"second","arguments":"{\"n\":"}}]}}]}
    , &out);
    try sse.feedLine(
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":1,"function":{"arguments":"3}"}},{"index":0,"function":{"arguments":"}"}}]},"finish_reason":"tool_calls"}]}
    , &out);
    try sse.finish(&out);
    try t.expectEqual(2, std.mem.count(u8, out.items, "event: response.output_item.added"));
    try t.expectEqual(2, std.mem.count(u8, out.items, "event: response.output_item.done"));
    try t.expectEqual(0, std.mem.count(u8, out.items, "response.output_text"));
    try t.expectEqualStrings("{}", sse.blocks.items[0].buf.items);
    try t.expectEqualStrings("{\"n\":3}", sse.blocks.items[1].buf.items);
    try t.expectEqualStrings("c2", sse.blocks.items[1].call_id.items);
    try t.expectEqual(1, std.mem.count(u8, out.items, "event: response.completed"));
}

test "provider proxy handles missing and malformed headers and retains credentials during body growth" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const proxy = try ProviderProxy.start(a, "");
    defer proxy.stop();

    // Send exact request heads, including a request with no fields. The
    // normal outbound client deliberately won't construct invalid headers.
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(proxy.server.?.port) };
    const Case = struct { fields: []const u8, status: []const u8 };
    for ([_]Case{
        .{ .fields = "", .status = "401" },
        .{ .fields = "Authorization:  \t\r\n", .status = "401" },
        .{ .fields = "X-Other: value\r\n", .status = "401" },
        .{ .fields = "MissingColon\r\n", .status = "400" },
        .{ .fields = ": empty-name\r\n", .status = "400" },
        .{ .fields = "X-Foo: a\x00b\r\n", .status = "400" },
        .{ .fields = "Content-Length: -1\r\n", .status = "400" },
        .{ .fields = "Content-Length: 1\r\nContent-Length: 0\r\n", .status = "400" },
        .{ .fields = "Transfer-Encoding: chunked\r\n", .status = "400" },
        .{ .fields = "Content-Length: 33554432\r\n", .status = "413" },
    }) |case| {
        const stream = try addr.connect(io, .{ .mode = .stream });
        defer stream.close(io);
        var buf: [512]u8 = undefined;
        var output = stream.writer(io, &buf);
        try output.interface.print("GET /_kephal/health HTTP/1.1\r\n{s}\r\n", .{case.fields});
        try output.interface.flush();
        var input = stream.reader(io, &buf);
        const line = try input.interface.takeDelimiterExclusive('\n');
        try std.testing.expect(std.mem.startsWith(u8, line, "HTTP/1.1 "));
        try std.testing.expectEqualStrings(case.status, line[9..12]);
    }

    // Reuse the same proxy after all failures. The body spans many reads
    // and exceeds the initial allocation containing the authentication token.
    const body = try a.alloc(u8, 128 * 1024);
    defer a.free(body);
    @memset(body, 'x');
    const base = try proxy.baseUrlAlloc(a);
    defer a.free(base);
    const url = try std.fmt.allocPrint(a, "{s}/_kephal/health", .{base});
    defer a.free(url);
    const reply = try http.fetch(a, .{
        .url = url,
        .method = "POST",
        .headers = &.{.{ .name = proxy_token_header, .value = &proxy.token }},
        .body = body,
        .timeout_ms = 5000,
    });
    defer reply.deinit(a);
    try std.testing.expectEqual(@as(u16, 200), reply.status);
    try std.testing.expectEqualStrings("{\"ok\":true}", reply.body);
}

test "provider proxy streams Responses events before upstream finishes" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    // Fake Chat Completions upstream: sends the first chunk, then holds the
    // rest of the stream until the client got the first translated event.
    const Upstream = struct {
        released: std.atomic.Value(bool) = .init(false),
        timed_out: std.atomic.Value(bool) = .init(false),
        requests: std.atomic.Value(usize) = .init(0),
        fn handle(ctx: *anyopaque, req: http.HttpRequest, cfd: std.Io.net.Socket.Handle) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            _ = self.requests.fetchAdd(1, .monotonic);
            if (std.mem.indexOf(u8, req.body, "\"prompt_cache_key\"") != null) {
                http.LoopbackServer.writeResponse(std.heap.page_allocator, cfd, 422, "application/json", "{\"error\":\"unsupported prompt_cache_key\"}");
                return;
            }
            send(cfd, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n");
            send(cfd, "data: {\"choices\":[{\"delta\":{\"content\":\"first\"}}]}\n\n");
            var waited: u32 = 0;
            while (!self.released.load(.acquire)) : (waited += 1) {
                if (waited >= 500) {
                    self.timed_out.store(true, .release);
                    break;
                }
                std.Io.Threaded.global_single_threaded.io().sleep(.fromMilliseconds(10), .awake) catch {};
            }
            // One SSE line split over two writes.
            send(cfd, "data: {\"choices\":[{\"delta\":{\"con");
            std.Io.Threaded.global_single_threaded.io().sleep(.fromMilliseconds(20), .awake) catch {};
            send(cfd, "tent\":\"second\"},\"finish_reason\":\"stop\"}]}\n\n");
            if (std.mem.indexOf(u8, req.body, "\"include_usage\":true") != null)
                send(cfd, "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":1000,\"prompt_cache_hit_tokens\":700,\"completion_tokens\":32}}\n\n");
            send(cfd, "data: [DONE]\n\n");
        }
        fn send(fd: std.Io.net.Socket.Handle, bytes: []const u8) void {
            var off: usize = 0;
            while (off < bytes.len) {
                const n = std.c.write(fd, bytes[off..].ptr, bytes.len - off);
                if (n <= 0) return;
                off += @intCast(n);
            }
        }
    };
    const Client = struct {
        a: Allocator,
        up: *Upstream,
        got: std.ArrayList(u8) = .empty,
        first_before_release: bool = false,
        fn onChunk(ctx: *anyopaque, chunk: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.got.appendSlice(self.a, chunk) catch return false;
            if (!self.up.released.load(.acquire) and std.mem.indexOf(u8, self.got.items, "\"first\"") != null) {
                self.first_before_release = true;
                self.up.released.store(true, .release);
            }
            return true;
        }
    };

    var up: Upstream = .{};
    const up_srv = try http.LoopbackServer.start(a, &up, Upstream.handle);
    defer up_srv.stop();
    const up_base = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{up_srv.port});
    defer a.free(up_base);

    const proxy = try ProviderProxy.start(a, "/tmp");
    defer proxy.stop();
    try proxy.registerProvider("deep", up_base, "sk-test");
    const base = try proxy.baseUrlAlloc(a);
    defer a.free(base);
    const url = try std.fmt.allocPrint(a, "{s}/_kephal/codex-chat/deep/responses", .{base});
    defer a.free(url);

    var client: Client = .{ .a = a, .up = &up };
    defer client.got.deinit(a);
    const status = try http.fetchStream(a, .{
        .method = "POST",
        .url = url,
        .headers = &.{
            .{ .name = proxy_token_header, .value = &proxy.token },
            .{ .name = "Content-Type", .value = "application/json" },
        },
        .body = "{\"model\":\"m\",\"input\":\"hi\",\"stream\":true,\"prompt_cache_key\":\"thread\"}",
        .timeout_ms = 10_000,
    }, .{ .ctx = &client, .on_chunk = Client.onChunk });
    try std.testing.expectEqual(@as(u16, 200), status);
    // The first event reached the client while upstream still held the rest.
    try std.testing.expect(client.first_before_release);
    try std.testing.expectEqual(2, up.requests.load(.monotonic));
    try std.testing.expect(!up.timed_out.load(.acquire));
    const got = client.got.items;
    const i_added = std.mem.indexOf(u8, got, "event: response.output_item.added") orelse return error.TestExpectedEqual;
    const i_first = std.mem.indexOf(u8, got, "\"delta\":\"first\"") orelse return error.TestExpectedEqual;
    const i_second = std.mem.indexOf(u8, got, "\"delta\":\"second\"") orelse return error.TestExpectedEqual;
    const i_done = std.mem.indexOf(u8, got, "response.completed") orelse return error.TestExpectedEqual;
    const i_saved = std.mem.indexOf(u8, got, "event: response.output_item.done") orelse return error.TestExpectedEqual;
    try std.testing.expect(i_added < i_first and i_first < i_second and i_second < i_saved and i_saved < i_done);
    try std.testing.expect(std.mem.indexOf(u8, got[i_saved..i_done], "firstsecond") != null);
    try std.testing.expect(std.mem.indexOf(u8, got[i_saved..i_done], "\"phase\":\"final_answer\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, got[i_done..], "\"cached_tokens\":700") != null);
    try std.testing.expect(std.mem.indexOf(u8, got[i_done..], "\"total_tokens\":1032") != null);
}

test "Chat compatibility retry is limited to explicitly rejected options" {
    const t = std.testing;
    const body =
        \\{"stream":true,"stream_options":{"include_usage":true},"prompt_cache_key":"thread","messages":[]}
    ;
    for ([_]u16{ 200, 401, 429, 500, 502 }) |status|
        try t.expect(try compatibleChatBody(t.allocator, body, status, "unsupported stream_options") == null);
    try t.expect(try compatibleChatBody(t.allocator, body, 400, "unsupported model") == null);
    try t.expect(try compatibleChatBody(t.allocator, body, 422, "invalid request") == null);
    const reduced = (try compatibleChatBody(t.allocator, body, 400, "unknown parameter: include_usage")).?;
    defer t.allocator.free(reduced);
    try t.expectEqualStrings("{\"stream\":true,\"prompt_cache_key\":\"thread\",\"messages\":[]}", reduced);
}

test "provider proxy serves a second request during a long stream and completes a broken stream" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const sleep = struct {
        fn ms(n: i64) void {
            std.Io.Threaded.global_single_threaded.io().sleep(.fromMilliseconds(n), .awake) catch {};
        }
    }.ms;
    // Fake Chat Completions upstream. "hold" sends one chunk and waits for
    // release; "break" sends one chunk of a chunked body and drops the socket.
    const Upstream = struct {
        hold: std.atomic.Value(bool) = .init(true),
        first_sent: std.atomic.Value(bool) = .init(false),
        released: std.atomic.Value(bool) = .init(false),
        fn handle(ctx: *anyopaque, _: http.HttpRequest, cfd: std.Io.net.Socket.Handle) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.hold.load(.acquire)) {
                send(cfd, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n");
                send(cfd, "data: {\"choices\":[{\"delta\":{\"content\":\"first\"}}]}\n\n");
                self.first_sent.store(true, .release);
                var waited: u32 = 0;
                while (!self.released.load(.acquire) and waited < 1000) : (waited += 1) sleep(10);
                send(cfd, "data: [DONE]\n\n");
            } else {
                send(cfd, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n");
                const ev = "data: {\"choices\":[{\"delta\":{\"content\":\"first\"}}]}\n\n";
                var hdr: [16]u8 = undefined;
                send(cfd, std.fmt.bufPrint(&hdr, "{x}\r\n", .{ev.len}) catch unreachable);
                send(cfd, ev ++ "\r\n");
                // No closing chunk: upstream fails after the first event.
            }
        }
        fn send(fd: std.Io.net.Socket.Handle, bytes: []const u8) void {
            var off: usize = 0;
            while (off < bytes.len) {
                const n = std.c.write(fd, bytes[off..].ptr, bytes.len - off);
                if (n <= 0) return;
                off += @intCast(n);
            }
        }
    };
    const Collect = struct {
        a: Allocator,
        got: std.ArrayList(u8) = .empty,
        status: u16 = 0,
        fn onChunk(ctx: *anyopaque, chunk: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.got.appendSlice(self.a, chunk) catch return false;
            return true;
        }
        fn run(self: *@This(), url: []const u8, token: []const u8) void {
            self.status = http.fetchStream(self.a, .{
                .method = "POST",
                .url = url,
                .headers = &.{
                    .{ .name = proxy_token_header, .value = token },
                    .{ .name = "Content-Type", .value = "application/json" },
                },
                .body = "{\"model\":\"m\",\"input\":\"hi\",\"stream\":true}",
                .timeout_ms = 20_000,
            }, .{ .ctx = self, .on_chunk = onChunk }) catch 0;
        }
    };

    var up: Upstream = .{};
    const up_srv = try http.LoopbackServer.startWith(a, &up, Upstream.handle, .{ .concurrent = true });
    defer up_srv.stop();
    const up_base = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{up_srv.port});
    defer a.free(up_base);

    const proxy = try ProviderProxy.start(a, "/tmp");
    defer proxy.stop();
    try proxy.registerProvider("deep", up_base, "sk-test");
    const base = try proxy.baseUrlAlloc(a);
    defer a.free(base);
    const url = try std.fmt.allocPrint(a, "{s}/_kephal/codex-chat/deep/responses", .{base});
    defer a.free(url);
    const health = try std.fmt.allocPrint(a, "{s}/_kephal/health", .{base});
    defer a.free(health);

    // 1. A long stream holds one proxy connection.
    var long: Collect = .{ .a = a };
    defer long.got.deinit(a);
    const t = try std.Thread.spawn(.{}, Collect.run, .{ &long, url, @as([]const u8, &proxy.token) });
    var i: u32 = 0;
    while (!up.first_sent.load(.acquire) and i < 500) : (i += 1) sleep(10);
    try std.testing.expect(up.first_sent.load(.acquire));
    // 2. A second request gets its answer while the stream is open.
    const resp = http.fetch(a, .{ .url = health, .headers = &.{.{ .name = proxy_token_header, .value = &proxy.token }}, .timeout_ms = 3000 });
    const health_ok = if (resp) |r| blk: {
        defer r.deinit(a);
        break :blk r.status == 200;
    } else |_| false;
    const still_open = !up.released.load(.acquire);
    up.released.store(true, .release);
    t.join();
    try std.testing.expect(health_ok);
    try std.testing.expect(still_open);
    try std.testing.expectEqual(@as(u16, 200), long.status);
    try std.testing.expect(std.mem.indexOf(u8, long.got.items, "response.completed") != null);

    // 3. Upstream drops the connection after the first event: the client still
    // gets the event and then response.completed.
    up.hold.store(false, .release);
    var broken: Collect = .{ .a = a };
    defer broken.got.deinit(a);
    broken.run(url, &proxy.token);
    try std.testing.expectEqual(@as(u16, 200), broken.status);
    const i_first = std.mem.indexOf(u8, broken.got.items, "\"delta\":\"first\"") orelse return error.TestExpectedEqual;
    const i_done = std.mem.indexOf(u8, broken.got.items, "response.completed") orelse return error.TestExpectedEqual;
    try std.testing.expect(i_first < i_done);
}

test "LoopbackServer drops a client that sends no request within the read timeout" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.Io.Threaded.global_single_threaded.io();
    const Noop = struct {
        fn handle(_: *anyopaque, _: http.HttpRequest, _: std.Io.net.Socket.Handle) void {}
    };
    var dummy: u8 = 0;
    const srv = try http.LoopbackServer.startWith(std.testing.allocator, &dummy, Noop.handle, .{ .concurrent = true, .read_timeout_ms = 200 });
    defer srv.stop();
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(srv.port) };
    const idle = try addr.connect(io, .{ .mode = .stream });
    defer idle.close(io);
    var i: u32 = 0;
    while (srv.activeConnections() == 0 and i < 200) : (i += 1) io.sleep(.fromMilliseconds(5), .awake) catch {};
    try std.testing.expectEqual(@as(usize, 1), srv.activeConnections());
    i = 0;
    while (srv.activeConnections() != 0 and i < 400) : (i += 1) io.sleep(.fromMilliseconds(5), .awake) catch {};
    try std.testing.expectEqual(@as(usize, 0), srv.activeConnections());
}

test "Issue #24: codexRouteAlloc routes openai-responses custom providers directly with env_key, headers, and stripped model ID" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("MY_GO_KEY", "sk-env-secret");

    const settings =
        \\{"settings":{"model_providers":[
        \\  {"id":"opencode-go","name":"OpenCode Go","api":"openai-responses","base_url":"https://opencode.ai/inference/go/openai/v1/","api_key":"$MY_GO_KEY","headers":{"X-Custom":"hello"},"enabled":true,"agents":["codex","pi"],"models":[{"id":"gpt-5.4","enabled":true}]},
        \\  {"id":"claude-only","api":"openai-responses","base_url":"https://example.invalid/v1","api_key":"sk-x","enabled":true,"agents":["claude"],"models":[{"id":"only-claude","enabled":true}]}
        \\]}}
    ;

    // 1. Bare model ID matches openai-responses provider and routes directly (not via local chat proxy).
    const route1 = (try codexRouteAlloc(a, ":memory:", settings, "gpt-5.4", "", &env)) orelse return error.ExpectedRoute;
    defer route1.deinit(a);
    const joined = try std.mem.join(a, "\n", route1.args);
    defer a.free(joined);
    try std.testing.expect(std.mem.indexOf(u8, joined, "model_provider=\"kephal-opencode-go\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, "model_providers.kephal-opencode-go.base_url=\"https://opencode.ai/inference/go/openai/v1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, "model_providers.kephal-opencode-go.wire_api=\"responses\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, "model_providers.kephal-opencode-go.env_key=\"KEPHAL_PROVIDER_OPENCODE_GO_API_KEY\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, "model_providers.kephal-opencode-go.http_headers={ \"X-Custom\" = \"hello\" }") != null);
    // Secret must never appear in argv; it is passed via child env_vars.
    try std.testing.expect(std.mem.indexOf(u8, joined, "sk-env-secret") == null);
    try std.testing.expectEqual(@as(usize, 1), route1.env_vars.len);
    try std.testing.expectEqualStrings("KEPHAL_PROVIDER_OPENCODE_GO_API_KEY", route1.env_vars[0].key);
    try std.testing.expectEqualStrings("sk-env-secret", route1.env_vars[0].value);
    try std.testing.expectEqualStrings("gpt-5.4", route1.upstream_model.?);

    // 2. Prefixed provider/model strips the provider prefix for upstream model ID.
    const route2 = (try codexRouteAlloc(a, ":memory:", settings, "opencode-go/gpt-5.4", "", &env)) orelse return error.ExpectedRoute;
    defer route2.deinit(a);
    try std.testing.expectEqualStrings("gpt-5.4", route2.upstream_model.?);

    // 3. Provider scoped to non-codex agent is ignored.
    try std.testing.expect((try codexRouteAlloc(a, ":memory:", settings, "only-claude", "", &env)) == null);
}

test "shutdown cancels an in-flight quota read before the provider replies" {
    const a = std.testing.allocator;
    const Mock = struct {
        stopping: std.atomic.Value(bool) = .init(false),
        released: std.Io.Event = .unset,
        fn handle(ctx: *anyopaque, _: http.HttpRequest, _: std.Io.net.Socket.Handle) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.stopping.store(true, .release);
            self.released.waitTimeout(std.testing.io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }) catch {};
        }
    };
    var mock: Mock = .{};
    const srv = try http.LoopbackServer.start(a, &mock, Mock.handle);
    defer srv.stop();
    defer mock.released.set(std.testing.io);
    const settings = try std.fmt.allocPrint(a,
        \\{{"model_providers":[{{"id":"opencode-go","base_url":"http://127.0.0.1:{d}/inference/go/openai/v1","api_key":"sk-test"}}]}}
    , .{srv.port});
    defer a.free(settings);
    const start = std.Io.Clock.awake.now(std.testing.io);
    try std.testing.expectError(error.Canceled, fetchProviderQuotasJsonAllocMode(a, "test", settings, true, false, &mock.stopping));
    try std.testing.expect(start.durationTo(std.Io.Clock.awake.now(std.testing.io)).toMilliseconds() < 3000);
}

test "Issue #23: OpenCode Go quota strips protocol path suffixes and reports diagnosable HTTP errors" {
    const a = std.testing.allocator;
    for ([_]struct { in: []const u8, want: []const u8 }{
        .{ .in = "https://opencode.ai/inference/go", .want = "https://opencode.ai/inference/go" },
        .{ .in = "https://opencode.ai/inference/go/v1", .want = "https://opencode.ai/inference/go" },
        .{ .in = "https://opencode.ai/inference/go/openai/v1/", .want = "https://opencode.ai/inference/go" },
        .{ .in = "https://opencode.ai/inference/go/anthropic", .want = "https://opencode.ai/inference/go" },
        .{ .in = "https://opencode.ai/inference/go/google/v1beta", .want = "https://opencode.ai/inference/go" },
        .{ .in = "https://opencode.ai/zen/go/openai/v1", .want = "https://opencode.ai/zen/go" },
    }) |tc| {
        const root = (try openCodeGoRootAlloc(a, tc.in)) orelse return error.ExpectedRoot;
        defer a.free(root);
        try std.testing.expectEqualStrings(tc.want, root);
    }

    // Live loopback test: /inference/go/openai/v1 base_url must hit /inference/go/v1/usage (200),
    // and an actual 404 returns a diagnosable error containing "HTTP 404".
    const Mock = struct {
        fail_404: bool = false,
        last_target: [96]u8 = undefined,
        last_len: usize = 0,
        fn handle(ctx: *anyopaque, req: http.HttpRequest, cfd: std.Io.net.Socket.Handle) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const n = @min(req.target.len, self.last_target.len);
            @memcpy(self.last_target[0..n], req.target[0..n]);
            self.last_len = n;
            if (!self.fail_404 and std.mem.eql(u8, req.target, "/inference/go/v1/usage")) {
                http.LoopbackServer.writeResponse(std.heap.page_allocator, cfd, 200, "application/json", "{\"usage\":{\"rolling\":{\"percent\":23.5,\"resetsAt\":1800000000}}}");
            } else {
                http.LoopbackServer.writeResponse(std.heap.page_allocator, cfd, 404, "application/json", "{\"error\":\"not found\"}");
            }
        }
    };
    var mock: Mock = .{};
    const srv = try http.LoopbackServer.start(a, &mock, Mock.handle);
    defer srv.stop();

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const prov_json = try std.fmt.allocPrint(
        a,
        "{{\"id\":\"opencode-go\",\"name\":\"OpenCode Go\",\"api\":\"openai-responses\",\"base_url\":\"http://127.0.0.1:{d}/inference/go/openai/v1\",\"api_key\":\"sk-test\",\"enabled\":true}}",
        .{srv.port},
    );
    defer a.free(prov_json);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, prov_json, .{});
    defer parsed.deinit();

    const ok_entry = (try fetchProviderQuotaEntryJsonAlloc(a, ":memory:", parsed.value.object, &env, 1700000000, null)) orelse return error.ExpectedQuotaEntry;
    defer a.free(ok_entry);
    try std.testing.expectEqualStrings("/inference/go/v1/usage", mock.last_target[0..mock.last_len]);
    try std.testing.expect(std.mem.indexOf(u8, ok_entry, "\"used_percent\":23.50") != null);

    mock.fail_404 = true;
    const err_entry = (try fetchProviderQuotaEntryJsonAlloc(a, ":memory:", parsed.value.object, &env, 1700000000, null)) orelse return error.ExpectedErrorEntry;
    defer a.free(err_entry);
    try std.testing.expect(std.mem.indexOf(u8, err_entry, "HTTP 404") != null);
}

test "provider policy: custom providers serve all agents except agy and sanitize strips agy" {
    const a = std.testing.allocator;
    const raw =
        \\{"model_providers":[
        \\  {"id":"custom-all","api":"openai-completions","base_url":"https://api.example.com/v1","api_key":"sk-1","enabled":true,"agents":["codex","agy","claude","dim","pi","opencode"],"models":[{"id":"m1","enabled":true,"agents":["agy","claude"]}]}
        \\]}
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
    defer parsed.deinit();
    const prov = parsed.value.object.get("model_providers").?.array.items[0].object;

    for (custom_provider_agents) |agent_id| {
        try std.testing.expect(supportsAgent(prov, agent_id));
    }
    // AGY is NEVER permitted on third-party custom providers even if listed in agents.
    try std.testing.expect(!supportsAgent(prov, "agy"));
    try std.testing.expect(!supportsAgent(prov, "antigravity"));

    const sanitized = (try sanitizeModelProvidersSettingsAlloc(a, raw)) orelse return error.ExpectedSanitized;
    defer a.free(sanitized);
    try std.testing.expect(std.mem.indexOf(u8, sanitized, "\"agy\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, sanitized, "\"claude\"") != null);

    // Explicitly AGY-only providers or models must be disabled instead of turning into universal empty allowlists.
    const agy_only_raw =
        \\{"model_providers":[
        \\  {"id":"agy-only","api":"openai-responses","base_url":"https://api.example.com/v1","api_key":"sk-1","enabled":true,"agents":["agy"],"models":[{"id":"m-agy","enabled":true}]},
        \\  {"id":"mixed","api":"openai-responses","base_url":"https://api.example.com/v1","api_key":"sk-2","enabled":true,"agents":["codex","antigravity"],"models":[{"id":"m-agy-only","enabled":true,"agents":["antigravity"]},{"id":"m-ok","enabled":true,"agents":["codex"]}]}
        \\]}
    ;
    const agy_san = (try sanitizeModelProvidersSettingsAlloc(a, agy_only_raw)) orelse return error.ExpectedSanitized;
    defer a.free(agy_san);
    const agy_parsed = try std.json.parseFromSlice(std.json.Value, a, agy_san, .{});
    defer agy_parsed.deinit();
    const list = agy_parsed.value.object.get("model_providers").?.array.items;
    try std.testing.expect(!jsonEnabled(list[0].object));
    try std.testing.expect(jsonEnabled(list[1].object));
    const mixed_models = list[1].object.get("models").?.array.items;
    try std.testing.expect(!jsonEnabled(mixed_models[0].object));
    try std.testing.expect(jsonEnabled(mixed_models[1].object));
}

test "Pi routing mirrors the selected agent directory and clears stale credentials on logout" {
    const t = std.testing;
    const a = t.allocator;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".pi/agent");
    try tmp.dir.createDirPath(io, "selected pi");
    try tmp.dir.writeFile(io, .{ .sub_path = ".pi/agent/auth.json", .data = "default" });
    try tmp.dir.writeFile(io, .{ .sub_path = "selected pi/auth.json", .data = "selected" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const selected = try tmp.dir.realPathFileAlloc(io, "selected pi", a);
    defer a.free(selected);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", root);
    const path = "runtime-profiles/pi/routed/test/auth.json";
    for ([_][]const u8{ "default", "selected", "" }, 0..) |want, step| {
        if (step == 1) try env.put("PI_CODING_AGENT_DIR", selected);
        if (step == 2) try tmp.dir.deleteFile(io, "selected pi/auth.json");
        const dir = try stageIsolatedPiDirAlloc(a, root, &env, "test", "{}");
        defer a.free(dir);
        if (want.len == 0) {
            try t.expectError(error.FileNotFound, tmp.dir.access(io, path, .{}));
        } else {
            const bytes = try tmp.dir.readFileAlloc(io, path, a, .limited(128));
            defer a.free(bytes);
            try t.expectEqualStrings(want, bytes);
        }
    }
    const raw = try tmp.dir.readFileAlloc(io, ".pi/agent/auth.json", a, .limited(128));
    defer a.free(raw);
    try t.expectEqualStrings("default", raw);
}

test "Claude bridge assigns distinct message IDs across successive JSON and SSE responses" {
    const t = std.testing;
    const upstream =
        \\{"id":"same-upstream-id","choices":[{"message":{"content":"hello","tool_calls":[{"id":"call_A","function":{"name":"run","arguments":"{}"}}]}}]}
    ;
    var ids: [4]AnthropicMessageId = undefined;
    for (&ids, 0..) |*id, i| {
        const stream = i >= 2;
        const start = if (stream) ChatToAnthropicSse.initialEvent() else undefined;
        const body = if (stream) blk: {
            const prefix = "event: message_start\ndata: ";
            try t.expect(std.mem.startsWith(u8, &start, prefix));
            try t.expect(std.mem.endsWith(u8, &start, "\n\n"));
            break :blk start[prefix.len .. start.len - 2];
        } else try translateChatResponseToAnthropicAlloc(t.allocator, upstream);
        defer if (!stream) t.allocator.free(body);
        const parsed = try std.json.parseFromSlice(std.json.Value, t.allocator, body, .{});
        defer parsed.deinit();
        const msg = if (stream) parsed.value.object.get("message").?.object else parsed.value.object;
        const mid = msg.get("id").?.string;
        try t.expect(std.mem.startsWith(u8, mid, "msg_"));
        try t.expectEqual(id.len, mid.len);
        for (ids[0..i]) |*prev| try t.expect(!std.mem.eql(u8, mid, prev));
        @memcpy(id, mid);
        try t.expectEqualStrings("assistant", msg.get("role").?.string);
        const content = msg.get("content").?.array.items;
        if (stream) {
            try t.expectEqualStrings("message_start", parsed.value.object.get("type").?.string);
            try t.expectEqual(0, content.len);
            try t.expectEqual(0, msg.get("usage").?.object.get("output_tokens").?.integer);
        } else {
            try t.expectEqualStrings("hello", content[0].object.get("text").?.string);
            try t.expectEqualStrings("call_A", content[1].object.get("id").?.string);
            try t.expectEqualStrings("tool_use", msg.get("stop_reason").?.string);
        }
    }
}

test "provider bridges: Anthropic images, interleaved Chat->Anthropic tools, and Codex<->Anthropic tools" {
    const a = std.testing.allocator;

    // 1. Anthropic -> OpenAI Chat preserves base64 & URL images (including image-only messages).
    const img_req =
        \\{"model":"gpt-5","max_tokens":512,"stream":false,"messages":[
        \\  {"role":"user","content":[{"type":"image","source":{"type":"base64","media_type":"image/png","data":"iVBORw0KGgo="}},{"type":"text","text":"describe"}]},
        \\  {"role":"user","content":[{"type":"image","source":{"type":"url","url":"https://example.com/a.png"}}]}
        \\]}
    ;
    const img_chat = try translateAnthropicToChatRequestAlloc(a, img_req);
    defer a.free(img_chat);
    try std.testing.expect(std.mem.indexOf(u8, img_chat, "\"type\":\"image_url\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, img_chat, "data:image/png;base64,iVBORw0KGgo=") != null);
    try std.testing.expect(std.mem.indexOf(u8, img_chat, "https://example.com/a.png") != null);
    try std.testing.expect(std.mem.indexOf(u8, img_chat, "\"text\":\"describe\"") != null);

    // 2. Interleaved parallel OpenAI tool_calls deltas reassemble cleanly into two intact Anthropic tool_use blocks.
    var c2a: ChatToAnthropicSse = .{ .a = a };
    defer c2a.deinit();
    var c2a_out: std.ArrayList(u8) = .empty;
    defer c2a_out.deinit(a);
    const interleaved_lines = [_][]const u8{
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_a\",\"function\":{\"name\":\"read_file\",\"arguments\":\"{\\\"path\\\":\"}}]}}]}",
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"id\":\"call_b\",\"function\":{\"name\":\"list_dir\",\"arguments\":\"{\\\"dir\\\":\"}}]}}]}",
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"a.zig\\\"}\"}}]}}]}",
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"function\":{\"arguments\":\"\\\"src\\\"}\"}}]}}]}",
        "data: [DONE]",
    };
    for (interleaved_lines) |ln| try c2a.feedLine(ln, &c2a_out);
    try std.testing.expectEqual(@as(usize, 2), c2a.tool_slots.items.len);
    try std.testing.expectEqualStrings("{\"path\":\"a.zig\"}", c2a.tool_slots.items[0].args.items);
    try std.testing.expectEqualStrings("{\"dir\":\"src\"}", c2a.tool_slots.items[1].args.items);
    // Exactly two content_block_start events (no split blocks).
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, c2a_out.items, "event: content_block_start"));
    try std.testing.expect(std.mem.indexOf(u8, c2a_out.items, "\"stop_reason\":\"tool_use\"") != null);

    // 3. OpenAI Responses -> Anthropic request preserves tools, tool_choice, function_call, and function_call_output.
    const resp_req =
        \\{"model":"claude-sonnet-4-6","instructions":"be terse","stream":true,"tool_choice":"auto",
        \\ "tools":[{"type":"function","name":"shell","description":"run cmd","parameters":{"type":"object","properties":{"cmd":{"type":"string"}}}}],
        \\ "input":[
        \\   {"role":"user","content":[{"type":"input_text","text":"list files"}]},
        \\   {"type":"function_call","call_id":"call_42","name":"shell","arguments":"{\"cmd\":\"ls\"}"},
        \\   {"type":"function_call_output","call_id":"call_42","output":"main.zig"}
        \\ ]}
    ;
    const anth_from_resp = try translateResponsesToAnthropicRequestAlloc(a, resp_req);
    defer a.free(anth_from_resp);
    try std.testing.expect(std.mem.indexOf(u8, anth_from_resp, "\"tools\":[{\"name\":\"shell\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, anth_from_resp, "\"tool_choice\":{\"type\":\"auto\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, anth_from_resp, "\"type\":\"tool_use\",\"id\":\"call_42\",\"name\":\"shell\",\"input\":{\"cmd\":\"ls\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, anth_from_resp, "\"type\":\"tool_result\",\"tool_use_id\":\"call_42\",\"content\":\"main.zig\"") != null);

    // 4. Anthropic non-streaming response -> OpenAI Responses JSON translates both text and tool_use.
    const anth_resp =
        \\{"id":"msg_123","type":"message","role":"assistant","model":"claude-sonnet-4-6","content":[
        \\  {"type":"text","text":"Running tool."},
        \\  {"type":"tool_use","id":"toolu_9","name":"shell","input":{"cmd":"pwd"}}
        \\],"usage":{"input_tokens":12,"output_tokens":8}}
    ;
    const resp_out = try translateAnthropicResponseToResponsesAlloc(a, anth_resp);
    defer a.free(resp_out);
    try std.testing.expect(std.mem.indexOf(u8, resp_out, "\"object\":\"response\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp_out, "\"output_text\":\"Running tool.\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp_out, "\"type\":\"function_call\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp_out, "\"call_id\":\"toolu_9\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp_out, "\"total_tokens\":20") != null);

    // 5. Anthropic SSE -> OpenAI Responses SSE relays text deltas and tool_use function_call streams.
    var a2r: ResponsesSse = .{ .a = a };
    defer a2r.deinit();
    var a2r_out: std.ArrayList(u8) = .empty;
    defer a2r_out.deinit(a);
    const anth_sse_lines = [_][]const u8{
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_s1\",\"model\":\"claude-sonnet-4-6\",\"usage\":{\"input_tokens\":10,\"output_tokens\":0}}}",
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}",
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Hi\"}}",
        "data: {\"type\":\"content_block_stop\",\"index\":0}",
        "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_7\",\"name\":\"shell\",\"input\":{}}}",
        "data: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"cmd\\\":\\\"ls\\\"}\"}}",
        "data: {\"type\":\"content_block_stop\",\"index\":1}",
        "data: {\"type\":\"message_delta\",\"usage\":{\"output_tokens\":5}}",
        "data: {\"type\":\"message_stop\"}",
    };
    for (anth_sse_lines) |ln| try a2r.feedLine(ln, &a2r_out);
    try std.testing.expect(std.mem.indexOf(u8, a2r_out.items, "event: response.created") != null);
    try std.testing.expect(std.mem.indexOf(u8, a2r_out.items, "event: response.output_text.delta") != null);
    try std.testing.expect(std.mem.indexOf(u8, a2r_out.items, "event: response.function_call_arguments.delta") != null);
    try std.testing.expect(std.mem.indexOf(u8, a2r_out.items, "event: response.function_call_arguments.done") != null);
    try std.testing.expect(std.mem.indexOf(u8, a2r_out.items, "\"call_id\":\"toolu_7\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, a2r_out.items, "event: response.completed") != null);

    // 6. Truncated Anthropic replies (`stop_reason: "max_tokens"`) emit `incomplete` status and `response.incomplete`.
    const trunc_resp =
        \\{"id":"msg_trunc","type":"message","role":"assistant","stop_reason":"max_tokens","content":[{"type":"text","text":"cut off"}],"usage":{"input_tokens":5,"output_tokens":50}}
    ;
    const trunc_out = try translateAnthropicResponseToResponsesAlloc(a, trunc_resp);
    defer a.free(trunc_out);
    try std.testing.expect(std.mem.indexOf(u8, trunc_out, "\"status\":\"incomplete\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, trunc_out, "\"incomplete_details\":{\"reason\":\"max_output_tokens\"}") != null);

    var a2r_trunc: ResponsesSse = .{ .a = a };
    defer a2r_trunc.deinit();
    var a2r_trunc_out: std.ArrayList(u8) = .empty;
    defer a2r_trunc_out.deinit(a);
    const trunc_sse = [_][]const u8{
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_t1\",\"model\":\"claude-sonnet-4-6\"}}",
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_t\",\"name\":\"shell\",\"input\":{}}}",
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"cmd\\\":\\\"ls\"}}",
        "data: {\"type\":\"content_block_stop\",\"index\":0}",
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"max_tokens\"},\"usage\":{\"output_tokens\":20}}",
        "data: {\"type\":\"message_stop\"}",
    };
    for (trunc_sse) |ln| try a2r_trunc.feedLine(ln, &a2r_trunc_out);
    try std.testing.expect(std.mem.indexOf(u8, a2r_trunc_out.items, "event: response.incomplete") != null);
    try std.testing.expect(std.mem.indexOf(u8, a2r_trunc_out.items, "\"reason\":\"max_output_tokens\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, a2r_trunc_out.items, "event: response.completed") == null);

    // 7. Truncated text block emits `incomplete` on BOTH `output_item.done` and `response.incomplete`,
    //    whereas truncation in a later skipped `thinking` block keeps an earlier finished text item `completed`.
    var a2r_txt_trunc: ResponsesSse = .{ .a = a };
    defer a2r_txt_trunc.deinit();
    var a2r_txt_out: std.ArrayList(u8) = .empty;
    defer a2r_txt_out.deinit(a);
    for ([_][]const u8{
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_t2\"}}",
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}",
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"partial\"}}",
        "data: {\"type\":\"content_block_stop\",\"index\":0}",
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"max_tokens\"}}",
        "data: {\"type\":\"message_stop\"}",
    }) |ln| try a2r_txt_trunc.feedLine(ln, &a2r_txt_out);
    try expectBridgeMessageStatus(a2r_txt_out.items, "incomplete");

    var a2r_think_trunc: ResponsesSse = .{ .a = a };
    defer a2r_think_trunc.deinit();
    var a2r_think_out: std.ArrayList(u8) = .empty;
    defer a2r_think_out.deinit(a);
    for ([_][]const u8{
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_t3\"}}",
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}",
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"done text\"}}",
        "data: {\"type\":\"content_block_stop\",\"index\":0}",
        "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\"}}",
        "data: {\"type\":\"content_block_stop\",\"index\":1}",
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"max_tokens\"}}",
        "data: {\"type\":\"message_stop\"}",
    }) |ln| try a2r_think_trunc.feedLine(ln, &a2r_think_out);
    try expectBridgeMessageStatus(a2r_think_out.items, "completed");
    try std.testing.expect(std.mem.indexOf(u8, a2r_think_out.items, "event: response.incomplete") != null);

    // 8. Usage-only message_delta must NOT prematurely close a pending block before a later stop_reason=max_tokens.
    var a2r_usage_first: ResponsesSse = .{ .a = a };
    defer a2r_usage_first.deinit();
    var a2r_uf_out: std.ArrayList(u8) = .empty;
    defer a2r_uf_out.deinit(a);
    for ([_][]const u8{
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_t4\"}}",
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"cut\"}}",
        "data: {\"type\":\"content_block_stop\",\"index\":0}",
        "data: {\"type\":\"message_delta\",\"usage\":{\"output_tokens\":9}}",
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"max_tokens\"}}",
        "data: {\"type\":\"message_stop\"}",
    }) |ln| try a2r_usage_first.feedLine(ln, &a2r_uf_out);
    try expectBridgeMessageStatus(a2r_uf_out.items, "incomplete");
    try std.testing.expect(std.mem.indexOf(u8, a2r_uf_out.items, "event: response.incomplete") != null);
}

test "provider policy: codexRouteAlloc and claudeRouteAlloc support all protocols and translate tools" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();

    const settings =
        \\{"settings":{"model_providers":[
        \\  {"id":"anth","api":"anthropic-messages","base_url":"https://api.anthropic.com","api_key":"sk-a","enabled":true,"models":[{"id":"claude-sonnet-4-6","enabled":true}]},
        \\  {"id":"gem","api":"google-generative-ai","base_url":"https://generativelanguage.googleapis.com/v1beta","api_key":"sk-g","enabled":true,"models":[{"id":"gemini-2.5-pro","enabled":true}]},
        \\  {"id":"ds","api":"multi","base_url":"https://api.deepseek.com/v1","api_key":"sk-d","enabled":true,"models":[{"id":"deepseek-chat","enabled":true}]}
        \\]}}
    ;
    defer stopSharedProxy();

    // Codex can route Anthropic & Google custom providers through local bridge.
    const c_anth = (try codexRouteAlloc(a, ":memory:", settings, "anth/claude-sonnet-4-6", "", &env)) orelse return error.ExpectedRoute;
    defer c_anth.deinit(a);
    const c_anth_joined = try std.mem.join(a, "\n", c_anth.args);
    defer a.free(c_anth_joined);
    try std.testing.expect(std.mem.indexOf(u8, c_anth_joined, "/_kephal/codex-anthropic/anth") != null);

    const c_gem = (try codexRouteAlloc(a, ":memory:", settings, "gem/gemini-2.5-pro", "", &env)) orelse return error.ExpectedRoute;
    defer c_gem.deinit(a);
    const c_gem_joined = try std.mem.join(a, "\n", c_gem.args);
    defer a.free(c_gem_joined);
    try std.testing.expect(std.mem.indexOf(u8, c_gem_joined, "/_kephal/codex-chat/gem") != null);

    // Claude can route multi-protocol DeepSeek natively via /anthropic and Google via /_kephal/anthropic-openai.
    const cl_ds = (try claudeRouteAlloc(a, ":memory:", settings, "ds/deepseek-chat", "", &env)) orelse return error.ExpectedRoute;
    defer cl_ds.deinit(a);
    try std.testing.expectEqualStrings("https://api.deepseek.com/anthropic", cl_ds.env_vars[0].value);

    const cl_gem = (try claudeRouteAlloc(a, ":memory:", settings, "gem/gemini-2.5-pro", "", &env)) orelse return error.ExpectedRoute;
    defer cl_gem.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, cl_gem.env_vars[0].value, "/_kephal/anthropic-openai/gem") != null);

    // Anthropic -> OpenAI Chat translator preserves tools, tool_use, and tool_result.
    const anth_req =
        \\{"model":"gpt-5","max_tokens":1024,"stream":true,"system":"sys","tools":[{"name":"bash","description":"run","input_schema":{"type":"object"}}],"messages":[
        \\  {"role":"assistant","content":[{"type":"tool_use","id":"call_1","name":"bash","input":{"cmd":"ls"}}]},
        \\  {"role":"user","content":[{"type":"tool_result","tool_use_id":"call_1","content":"ok.txt"},{"type":"text","text":"next"}]}
        \\]}
    ;
    const chat_req = try translateAnthropicToChatRequestAlloc(a, anth_req);
    defer a.free(chat_req);
    try std.testing.expect(std.mem.indexOf(u8, chat_req, "\"tools\":[{\"type\":\"function\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, chat_req, "\"tool_calls\":[{\"id\":\"call_1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, chat_req, "\"role\":\"tool\",\"tool_call_id\":\"call_1\"") != null);
}

test "Codex bridge never selects tokens left over from another login mode" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(root);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("CODEX_HOME", root);
    for ([_][]const u8{
        "{\"auth_mode\":\"apikey\",\"OPENAI_API_KEY\":\"fixture\",\"tokens\":{\"access_token\":\"old\"}}",
        "{\"auth_mode\":\"personalAccessToken\",\"personal_access_token\":\"fixture\",\"tokens\":{\"access_token\":\"old\"}}",
        "{\"other_sessions\":[{\"tokens\":{\"access_token\":\"inactive\"}}]}",
        "{\"tokens\":{\"access_token\":\"  \"}}",
    }) |raw| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = "auth.json", .data = raw });
        const result = readCodexHostOAuthAlloc(a, &env);
        defer if (result) |auth| auth.deinit(a);
        try t.expect(result == null);
    }
    try tmp.dir.writeFile(t.io, .{ .sub_path = "auth.json", .data =
        \\{"auth_mode":"chatgpt","OPENAI_API_KEY":"inactive","tokens":{"access_token":"active","account_id":"team"}}
    });
    const current = readCodexHostOAuthAlloc(a, &env) orelse return error.MissingActiveOAuth;
    defer current.deinit(a);
    try t.expectEqualStrings("active", current.access_token);
    try t.expectEqualStrings("team", current.account_id);
}

test "provider policy: only Codex OAuth can be shared and is enabled by default" {
    try std.testing.expect(isCodexOAuthShareEnabled("{}"));
    try std.testing.expect(isCodexOAuthShareEnabled("{\"bridge_codex_to_pi\":false}"));
    try std.testing.expect(isCodexOAuthShareEnabled("{\"bridge_codex_to_pi\":true}"));
    try std.testing.expect(isCodexOAuthShareEnabled("{\"settings\":{\"bridge_codex_to_pi\":true}}"));

    try std.testing.expectEqualStrings("gpt-5.4", codexOAuthModelId("openai-codex/gpt-5.4").?);
    try std.testing.expectEqualStrings("gpt-5.3-codex", codexOAuthModelId("codex/gpt-5.3-codex").?);
    try std.testing.expectEqualStrings("gpt-5.4", codexOAuthModelId("gpt-5.4").?);
    try std.testing.expect(codexOAuthModelId("claude-sonnet-4-6") == null);
    try std.testing.expect(codexOAuthModelId("gemini-4-neon") == null);
}

test "Issue #59: OpenCode Go routes inject x-opencode-session for Claude, Codex, Pi and forward through loopback bridges" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    defer stopSharedProxy();

    const settings =
        \\{"settings":{"model_providers":[
        \\  {"id":"opencode-go","name":"OpenCode Go","api":"openai-completions","base_url":"https://opencode.ai/zen/go/v1","api_key":"sk-go","enabled":true,"models":[{"id":"subq-savant-1.4-free","enabled":true}]},
        \\  {"id":"opencode-go-resp","name":"OpenCode Go Resp","api":"openai-responses","base_url":"https://opencode.ai/inference/go/openai/v1","api_key":"sk-go","enabled":true,"models":[{"id":"gpt-5.4","enabled":true}]},
        \\  {"id":"opencode-go-custom","name":"OpenCode Go Custom","api":"openai-responses","base_url":"https://opencode.ai/inference/go/openai/v1","api_key":"sk-go","headers":{"X-OpenCode-Session":"ses_user_fixed"},"enabled":true,"models":[{"id":"fixed-model","enabled":true}]},
        \\  {"id":"other","name":"Other","api":"openai-completions","base_url":"https://api.example.invalid/v1","api_key":"sk-other","enabled":true,"models":[{"id":"plain-model","enabled":true}]}
        \\]}}
    ;

    // 1. Claude -> OpenAI bridge under OpenCode Go injects x-opencode-session via ANTHROPIC_CUSTOM_HEADERS and /_ses/ path.
    const cl_go = (try claudeRouteAlloc(a, ":memory:", settings, "opencode-go/subq-savant-1.4-free", "thr-59", &env)) orelse return error.ExpectedRoute;
    defer cl_go.deinit(a);
    var cl_url: []const u8 = "";
    var cl_hdrs: []const u8 = "";
    for (cl_go.env_vars) |ev| {
        if (std.mem.eql(u8, ev.key, "ANTHROPIC_BASE_URL")) cl_url = ev.value;
        if (std.mem.eql(u8, ev.key, "ANTHROPIC_CUSTOM_HEADERS")) cl_hdrs = ev.value;
    }
    try std.testing.expect(std.mem.indexOf(u8, cl_url, "/_kephal/anthropic-openai/opencode-go/_ses/ses_thr-59") != null);
    try std.testing.expect(std.mem.indexOf(u8, cl_hdrs, "x-opencode-session: ses_thr-59") != null);

    // 2. Non-OpenCode-Go provider stays unchanged (no x-opencode-session, no /_ses/).
    const cl_other = (try claudeRouteAlloc(a, ":memory:", settings, "other/plain-model", "thr-59", &env)) orelse return error.ExpectedRoute;
    defer cl_other.deinit(a);
    for (cl_other.env_vars) |ev| {
        try std.testing.expect(std.mem.indexOf(u8, ev.value, "x-opencode-session") == null);
        try std.testing.expect(std.mem.indexOf(u8, ev.value, "/_ses/") == null);
    }

    // 3. Codex direct Responses (API-key-only, no OAuth org) + Codex->Chat bridge both inject x-opencode-session.
    const cx_direct = (try codexRouteAlloc(a, ":memory:", settings, "opencode-go-resp/gpt-5.4", "thr-59", &env)) orelse return error.ExpectedRoute;
    defer cx_direct.deinit(a);
    const cx_direct_joined = try std.mem.join(a, "\n", cx_direct.args);
    defer a.free(cx_direct_joined);
    try std.testing.expect(std.mem.indexOf(u8, cx_direct_joined, "\"x-opencode-session\" = \"ses_thr-59\"") != null);

    const cx_bridge = (try codexRouteAlloc(a, ":memory:", settings, "opencode-go/subq-savant-1.4-free", "run-59", &env)) orelse return error.ExpectedRoute;
    defer cx_bridge.deinit(a);
    const cx_bridge_joined = try std.mem.join(a, "\n", cx_bridge.args);
    defer a.free(cx_bridge_joined);
    try std.testing.expect(std.mem.indexOf(u8, cx_bridge_joined, "/_kephal/codex-chat/opencode-go/_ses/ses_run-59") != null);
    try std.testing.expect(std.mem.indexOf(u8, cx_bridge_joined, "\"x-opencode-session\" = \"ses_run-59\"") != null);

    // 4. Existing user-configured x-opencode-session header is preserved and never overwritten.
    const cx_fixed = (try codexRouteAlloc(a, ":memory:", settings, "opencode-go-custom/fixed-model", "thr-59", &env)) orelse return error.ExpectedRoute;
    defer cx_fixed.deinit(a);
    const cx_fixed_joined = try std.mem.join(a, "\n", cx_fixed.args);
    defer a.free(cx_fixed_joined);
    try std.testing.expect(std.mem.indexOf(u8, cx_fixed_joined, "ses_user_fixed") != null);
    try std.testing.expect(std.mem.indexOf(u8, cx_fixed_joined, "ses_thr-59") == null);

    // 5. Pi route writes x-opencode-session into isolated models.json for OpenCode Go only.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(tmp_dir);
    const pi_go = (try piRouteAlloc(a, tmp_dir, settings, "opencode-go/subq-savant-1.4-free", "thr-59", &env)) orelse return error.ExpectedRoute;
    defer pi_go.deinit(a);
    const pi_models_path = try std.fs.path.join(a, &.{ pi_go.agent_dir, "models.json" });
    defer a.free(pi_models_path);
    const pi_models_raw = try std.Io.Dir.cwd().readFileAlloc(io, pi_models_path, a, .limited(64 * 1024));
    defer a.free(pi_models_raw);
    try std.testing.expect(std.mem.indexOf(u8, pi_models_raw, "\"x-opencode-session\":\"ses_thr-59\"") != null);

    // 6. Live loopback bridge test: both /_kephal/anthropic-openai and /_kephal/codex-chat forward
    // x-opencode-session (via header or /_ses/ path fallback) and x-opencode-org-id to upstream.
    if (builtin.os.tag != .windows) {
        const Upstream = struct {
            last_session: [128]u8 = @splat(0),
            last_session_len: usize = 0,
            last_org: [128]u8 = @splat(0),
            last_org_len: usize = 0,
            fn handle(ctx: *anyopaque, req: http.HttpRequest, cfd: std.Io.net.Socket.Handle) void {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                self.last_session_len = 0;
                self.last_org_len = 0;
                if (req.header("x-opencode-session")) |v| {
                    const n = @min(v.len, self.last_session.len);
                    @memcpy(self.last_session[0..n], v[0..n]);
                    self.last_session_len = n;
                }
                if (req.header("x-opencode-org-id")) |v| {
                    const n = @min(v.len, self.last_org.len);
                    @memcpy(self.last_org[0..n], v[0..n]);
                    self.last_org_len = n;
                }
                http.LoopbackServer.writeResponse(
                    std.heap.page_allocator,
                    cfd,
                    200,
                    "application/json",
                    "{\"id\":\"c1\",\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"ok\"},\"finish_reason\":\"stop\"}]}",
                );
            }
        };
        var up: Upstream = .{};
        const up_srv = try http.LoopbackServer.start(a, &up, Upstream.handle);
        defer up_srv.stop();
        const up_base = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{up_srv.port});
        defer a.free(up_base);

        const proxy = try ProviderProxy.start(a, tmp_dir);
        defer proxy.stop();
        try proxy.registerProviderWithHeaders("opencode-go", up_base, "sk-go", &.{
            .{ .key = "x-opencode-org-id", .value = "org-42" },
        });
        const base = try proxy.baseUrlAlloc(a);
        defer a.free(base);

        // Claude bridge with /_ses/ fallback (no incoming x-opencode-session header).
        const anth_url = try std.fmt.allocPrint(a, "{s}/_kephal/anthropic-openai/opencode-go/_ses/ses_thr-59/v1/messages", .{base});
        defer a.free(anth_url);
        const r1 = try http.fetch(a, .{
            .method = "POST",
            .url = anth_url,
            .headers = &.{
                .{ .name = "x-api-key", .value = &proxy.token },
                .{ .name = "Content-Type", .value = "application/json" },
            },
            .body = "{\"model\":\"subq-savant-1.4-free\",\"max_tokens\":64,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}",
            .timeout_ms = 5000,
        });
        defer r1.deinit(a);
        try std.testing.expectEqual(@as(u16, 200), r1.status);
        try std.testing.expectEqualStrings("ses_thr-59", up.last_session[0..up.last_session_len]);
        try std.testing.expectEqualStrings("org-42", up.last_org[0..up.last_org_len]);

        // Codex-chat bridge with explicit incoming x-opencode-session header overriding path fallback.
        const cx_url = try std.fmt.allocPrint(a, "{s}/_kephal/codex-chat/opencode-go/responses", .{base});
        defer a.free(cx_url);
        const r2 = try http.fetch(a, .{
            .method = "POST",
            .url = cx_url,
            .headers = &.{
                .{ .name = proxy_token_header, .value = &proxy.token },
                .{ .name = "Content-Type", .value = "application/json" },
                .{ .name = "x-opencode-session", .value = "ses_codex-99" },
            },
            .body = "{\"model\":\"subq-savant-1.4-free\",\"input\":\"hi\"}",
            .timeout_ms = 5000,
        });
        defer r2.deinit(a);
        try std.testing.expectEqual(@as(u16, 200), r2.status);
        try std.testing.expectEqualStrings("ses_codex-99", up.last_session[0..up.last_session_len]);
        try std.testing.expectEqualStrings("org-42", up.last_org[0..up.last_org_len]);

        // Verify snapshotProviderAlloc cleans up all partial allocations on any OOM point.
        const OomCheck = struct {
            fn run(alloc: Allocator, p: *ProviderProxy) !void {
                if (try p.snapshotProviderAlloc(alloc, "opencode-go")) |snap| {
                    defer snap.deinit(alloc);
                }
            }
        };
        try std.testing.checkAllAllocationFailures(a, OomCheck.run, .{proxy});
    }
}

test {
    _ = opencode_route;
}

test "shared Codex routes use the configured profile, forward bare IDs and reject switched accounts" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", ar);
    var env = std.process.Environ.Map.init(ar);
    try env.put("CODEX_HOME", try std.fs.path.join(ar, &.{ root, "wrong-profile" }));
    try env.put("HOME", root);
    const settings = try std.json.Stringify.valueAlloc(ar, .{ .settings = .{ .runtimes = .{
        .codex = .{ .env = .{.{ .key = "CODEX_HOME", .value = root }} },
    } } }, .{});
    const selected = "openai-codex/gpt-6.3-astra";
    const selection = codex_oauth.Selection.fromProbe(ar,
        \\{"codex":{"Models":[{"id":"gpt-6.3-astra","efforts":["high","xhigh","max","ultra","persistent"],"context_window":{"default":900000}}]}}
    , selected, "max");
    const upstream = struct {
        fn handle(_: *anyopaque, req: http.HttpRequest, fd: std.Io.net.Socket.Handle) void {
            const ok = std.mem.eql(u8, req.target, "/codex/responses") and
                std.mem.eql(u8, req.header("Authorization") orelse "", "Bearer refreshed") and
                std.mem.eql(u8, req.header("ChatGPT-Account-Id") orelse "", "team-a") and
                std.mem.eql(u8, req.body,
                    \\{"model":"gpt-6.3-astra","input":"hello","stream":true,"store":false}
                );
            if (!ok) return http.LoopbackServer.writeResponse(t.allocator, fd, 400, "application/json", "{}");
            http.LoopbackServer.writeResponse(t.allocator, fd, 200, "text/event-stream", "data: [DONE]\n\n");
        }
    };
    var ctx: u8 = 0;
    const server = try http.LoopbackServer.start(a, &ctx, upstream.handle);
    defer server.stop();
    const proxy = try sharedProxy(root);
    defer stopSharedProxy();
    proxy.codex_upstream = try std.fmt.allocPrint(ar, "http://127.0.0.1:{d}", .{server.port});
    try tmp.dir.writeFile(t.io, .{ .sub_path = "auth.json", .data =
        \\{"tokens":{"access_token":"fixture-secret","account_id":"team-a"}}
    });
    const ep = (try codexOAuthProxyEndpointAlloc(a, root, settings, &env)).?;
    defer ep.deinit(a);
    const pi = (try piRouteWithCodexAlloc(a, root, settings, selected, "", &env, selection)).?;
    defer pi.deinit(a);
    try t.expectEqualStrings(codex_oauth.provider_id, pi.provider_id);
    try t.expectEqualStrings("gpt-6.3-astra", pi.upstream_model);
    const file = try std.fs.path.join(ar, &.{ pi.agent_dir, "models.json" });
    const config = try std.Io.Dir.cwd().readFileAlloc(t.io, file, ar, .limited(8192));
    try t.expect(std.mem.indexOf(u8, config, "\"xhigh\":\"xhigh\"") != null);
    try t.expect(std.mem.indexOf(u8, config, "\"max\":\"max\"") != null);
    var ultra_selection = selection;
    ultra_selection.requested_effort = "ultra";
    const ultra = (try piRouteWithCodexAlloc(a, root, settings, selected, "", &env, ultra_selection)).?;
    defer ultra.deinit(a);
    const ultra_file = try std.fs.path.join(ar, &.{ ultra.agent_dir, "models.json" });
    const ultra_config = try std.Io.Dir.cwd().readFileAlloc(t.io, ultra_file, ar, .limited(8192));
    try t.expect(std.mem.indexOf(u8, ultra_config, "\"max\":\"ultra\"") != null);
    try t.expect(ultra.fingerprint != pi.fingerprint);
    const oc = (try opencode_route.routeWithCodexAlloc(a, root, settings, selected ++ "#high", "", &env, selection)).?;
    defer oc.deinit(a);
    try t.expectEqualStrings("gpt-6.3-astra", oc.model_id);
    try t.expectEqualStrings("high", oc.variant.?);
    try t.expect(std.mem.indexOf(u8, oc.config_content, "\"effort\":[\"high\",\"xhigh\",\"max\",\"ultra\"]") != null);
    for ([_][]const u8{ config, oc.config_content }) |json| {
        try t.expect(std.mem.indexOf(u8, json, ep.base_url) != null);
        try t.expect(std.mem.indexOf(u8, json, "900000") != null);
        try t.expect(std.mem.indexOf(u8, json, "persistent") == null);
        try t.expect(std.mem.indexOf(u8, json, "fixture-secret") == null);
    }

    // Bind a second home on the same proxy before issuing any requests to the
    // first. Both routes must remain usable, including after one signs out.
    try tmp.dir.createDirPath(t.io, "second");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "second/auth.json", .data =
        \\{"tokens":{"access_token":"second-token","account_id":"team-b"}}
    });
    try env.put("CODEX_HOME", try std.fs.path.join(ar, &.{ root, "second" }));
    const second = (try codexOAuthProxyEndpointAlloc(a, root, "{}", &env)).?;
    defer second.deinit(a);
    try t.expect(second.fingerprint != ep.fingerprint);
    try t.expectError(error.CodexOAuthAccountChanged, proxy.readBoundCodexOAuth(0));
    const url = try std.fmt.allocPrint(ar, "{s}/responses", .{ep.base_url});
    const bearer = try std.fmt.allocPrint(ar, "Bearer {s}", .{ep.proxy_token});
    var buf: [128]u8 = undefined;
    const other_member = std.base64.url_safe_no_pad.Encoder.encode(&buf, "{\"email\":\"different@example.invalid\"}");
    const same_team = try std.fmt.allocPrint(ar, "{{\"tokens\":{{\"access_token\":\"refreshed\",\"account_id\":\"team-a\",\"id_token\":\"test.{s}.test\"}}}}", .{other_member});
    const Case = struct { auth: []const u8, status: u16 };
    for ([_]Case{
        .{ .auth = "{\"tokens\":{\"access_token\":\"refreshed\",\"account_id\":\"team-a\"}}", .status = 200 },
        .{ .auth = "{\"tokens\":{\"access_token\":\"other\",\"account_id\":\"team-b\"}}", .status = 409 },
        .{ .auth = same_team, .status = 409 },
        .{ .auth = "{}", .status = 401 },
    }) |case| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = "auth.json", .data = case.auth });
        const result = try http.fetch(a, .{
            .method = "POST",
            .url = url,
            .headers = &.{.{ .name = "Authorization", .value = bearer }},
            .body =
            \\{"model":"kephal-codex-oauth/gpt-6.3-astra","input":"hello"}
            ,
            .timeout_ms = 5000,
        });
        defer result.deinit(a);
        try t.expectEqual(case.status, result.status);
        if (case.status == 200) try t.expectEqualStrings("data: [DONE]\n\n", result.body);
    }
    const active = (try proxy.readBoundCodexOAuth(second.fingerprint)).?;
    defer active.deinit(proxy.allocator);
    try t.expectEqualStrings("team-b", active.account_id);
    try t.expectEqualStrings("second-token", active.access_token);
}
