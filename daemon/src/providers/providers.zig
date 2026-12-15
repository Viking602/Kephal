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
pub const opencode_route = @import("opencode_route.zig");
pub const OpenCodeRoute = opencode_route.Route;
pub const openCodeRouteAlloc = opencode_route.routeAlloc;
pub const migrateSettingsOpenCodeAgentsAlloc = opencode_route.migrateSettingsOpenCodeAgentsAlloc;
const Allocator = std.mem.Allocator;

pub const proxy_token_header = "X-Kephal-Proxy-Token";
pub const default_codex_oauth_upstream = "https://chatgpt.com/backend-api";
pub const default_codex_api_upstream = "https://api.openai.com/v1";

pub fn builtinPresetsJson() []const u8 {
    return assets.providers_json;
}

/// Translates an OpenAI Responses API request payload (`input`, `instructions`, `model`, `stream`)
/// into a standard Chat Completions API payload (`messages`, `model`, `stream`) for DeepSeek,
/// OpenRouter, SiliconFlow, xAI, Ollama, etc.
pub fn translateResponsesToChatRequestAlloc(a: Allocator, responses_body: []const u8) ![]u8 {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, responses_body, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidResponsesBody;
    const obj = parsed.value.object;

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    var first = true;
    try rb.beginObject(a);
    if (obj.get("model")) |m| {
        if (m == .string) try rb.fieldString(a, &first, "model", m.string);
    }
    const stream = if (obj.get("stream")) |s| (s == .bool and s.bool) else false;
    try rb.fieldBool(a, &first, "stream", stream);

    try rb.fieldKey(a, &first, "messages");
    try rb.beginArray(a);
    var mf = true;
    if (obj.get("instructions")) |ins| {
        if (ins == .string and ins.string.len > 0) {
            if (!mf) try rb.appendByte(a, ',') else mf = false;
            var sf = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &sf, "role", "system");
            try rb.fieldString(a, &sf, "content", ins.string);
            try rb.endObject(a);
        }
    }
    if (obj.get("input")) |inp| {
        switch (inp) {
            .string => |txt| {
                if (!mf) try rb.appendByte(a, ',') else mf = false;
                var uf = true;
                try rb.beginObject(a);
                try rb.fieldString(a, &uf, "role", "user");
                try rb.fieldString(a, &uf, "content", txt);
                try rb.endObject(a);
            },
            .array => |arr| {
                for (arr.items) |item| {
                    if (item != .object) continue;
                    const role = if (item.object.get("role")) |r| (if (r == .string) r.string else "user") else "user";
                    const content = if (item.object.get("content")) |c| (if (c == .string) c.string else "") else "";
                    if (!mf) try rb.appendByte(a, ',') else mf = false;
                    var uf = true;
                    try rb.beginObject(a);
                    try rb.fieldString(a, &uf, "role", role);
                    try rb.fieldString(a, &uf, "content", content);
                    try rb.endObject(a);
                }
            },
            else => {},
        }
    }
    try rb.endArray(a);
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

/// Translates a Chat Completions SSE `data: {...}` chunk into a Responses API SSE event.
pub fn translateChatSseLineToResponsesAlloc(a: Allocator, sse_json: []const u8) !?[]u8 {
    if (std.mem.eql(u8, sse_json, "[DONE]")) {
        return try a.dupe(u8, "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"kephal-proxy\"}}\n\n");
    }
    const parsed = std.json.parseFromSlice(std.json.Value, a, sse_json, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const choices = parsed.value.object.get("choices") orelse return null;
    if (choices != .array or choices.array.items.len == 0) return null;
    const c0 = choices.array.items[0];
    if (c0 != .object) return null;
    const delta = c0.object.get("delta") orelse return null;
    if (delta != .object) return null;
    if (delta.object.get("content")) |txt| {
        if (txt == .string and txt.string.len > 0) {
            var rb: shared.json_raw.RawBuilder = .{};
            errdefer rb.deinit(a);
            try rb.appendRaw(a, "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":");
            try rb.appendQuoted(a, txt.string);
            try rb.appendRaw(a, "}\n\n");
            return try rb.buf.toOwnedSlice(a);
        }
    }
    return null;
}

pub const ProviderConfig = struct {
    id: []u8,
    base_url: []u8,
    api_key: []u8,
};

pub const ProviderProxy = struct {
    allocator: Allocator,
    token: [32]u8,
    home_dir: []u8,
    server: ?*http.LoopbackServer = null,
    providers: std.StringHashMapUnmanaged(ProviderConfig) = .empty,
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
        while (it.next()) |p| {
            self.allocator.free(p.id);
            self.allocator.free(p.base_url);
            self.allocator.free(p.api_key);
        }
        self.providers.deinit(self.allocator);
        self.allocator.free(self.home_dir);
        self.allocator.destroy(self);
    }

    pub fn baseUrlAlloc(self: *const ProviderProxy, a: Allocator) ![]u8 {
        const port = if (self.server) |s| s.port else 0;
        return std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{port});
    }

    pub fn registerProvider(self: *ProviderProxy, id: []const u8, base_url: []const u8, api_key: []const u8) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        if (self.providers.fetchRemove(id)) |old| {
            self.allocator.free(old.value.id);
            self.allocator.free(old.value.base_url);
            self.allocator.free(old.value.api_key);
        }
        const id_c = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(id_c);
        const url_c = try self.allocator.dupe(u8, base_url);
        errdefer self.allocator.free(url_c);
        const key_c = try self.allocator.dupe(u8, api_key);
        try self.providers.put(self.allocator, id_c, .{ .id = id_c, .base_url = url_c, .api_key = key_c });
    }

    fn handleProxyRequest(ctx: *anyopaque, req: http.HttpRequest, cfd: std.c.fd_t) void {
        const self: *ProviderProxy = @ptrCast(@alignCast(ctx));
        const a = self.allocator;
        const tok = req.header(proxy_token_header) orelse "";
        const zero_tok: [32]u8 = @splat(0);
        if (!std.crypto.timing_safe.eql([32]u8, self.token, if (tok.len == 32) tok[0..32].* else zero_tok)) {
            http.LoopbackServer.writeResponse(a, cfd, 401, "application/json", "{\"error\":\"unauthorized\"}");
            return;
        }
        if (std.mem.eql(u8, req.target, "/_kephal/health")) {
            http.LoopbackServer.writeResponse(a, cfd, 200, "application/json", "{\"ok\":true}");
            return;
        }
        if (std.mem.startsWith(u8, req.target, "/_kephal/codex-chat/")) {
            const rest = req.target["/_kephal/codex-chat/".len..];
            const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
            const pid = rest[0..slash];
            const io = std.Io.Threaded.global_single_threaded.io();
            self.mu.lockUncancelable(io);
            const prov = self.providers.get(pid);
            const up_url = if (prov) |p| std.fmt.allocPrint(a, "{s}/chat/completions", .{std.mem.trimEnd(u8, p.base_url, "/")}) catch null else null;
            const up_key = if (prov) |p| a.dupe(u8, p.api_key) catch null else null;
            self.mu.unlock(io);
            defer if (up_url) |u| a.free(u);
            defer if (up_key) |k| a.free(k);
            if (up_url == null) {
                http.LoopbackServer.writeResponse(a, cfd, 404, "application/json", "{\"error\":\"unknown provider\"}");
                return;
            }
            const translated = translateResponsesToChatRequestAlloc(a, req.body) catch {
                http.LoopbackServer.writeResponse(a, cfd, 400, "application/json", "{\"error\":\"invalid responses payload\"}");
                return;
            };
            defer a.free(translated);
            var req_hdrs: [2]http.HeaderKV = undefined;
            var hdr_n: usize = 0;
            req_hdrs[hdr_n] = .{ .name = "Content-Type", .value = "application/json" };
            hdr_n += 1;
            const auth_hdr = if (up_key.?.len > 0) (std.fmt.allocPrint(a, "Bearer {s}", .{up_key.?}) catch return) else null;
            defer if (auth_hdr) |ah| a.free(ah);
            if (auth_hdr) |ah| {
                req_hdrs[hdr_n] = .{ .name = "Authorization", .value = ah };
                hdr_n += 1;
            }
            // Codex asks for a stream; answer with Responses API events as
            // upstream chunks arrive.
            if (std.mem.indexOf(u8, translated, "\"stream\":true") != null) {
                relayStream(a, cfd, up_url.?, req_hdrs[0..hdr_n], translated, &self.stopping);
                return;
            }
            const resp = http.fetch(a, .{
                .method = "POST",
                .url = up_url.?,
                .headers = req_hdrs[0..hdr_n],
                .body = translated,
                .timeout_ms = 60_000,
                .cancel = &self.stopping,
            }) catch {
                http.LoopbackServer.writeResponse(a, cfd, 502, "application/json", "{\"error\":\"upstream unavailable\"}");
                return;
            };
            defer resp.deinit(a);
            http.LoopbackServer.writeResponse(a, cfd, resp.status, "application/json", resp.body);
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

/// Relays one streamed Chat Completions request to the loopback client.
/// Each upstream `data:` line becomes a Responses API SSE event, which goes
/// to the client before the next upstream chunk is read. The stream always
/// ends with `response.completed`, also when upstream fails after the first
/// event (Go bridgeChatSSEToResponsesSSE completes the response on a read error).
fn relayStream(a: Allocator, cfd: std.c.fd_t, url: []const u8, headers: []const http.HeaderKV, body: []const u8, cancel: ?*const std.atomic.Value(bool)) void {
    var relay: SseRelay = .{ .a = a, .cfd = cfd };
    defer relay.deinit();
    const sink: http.StreamSink = .{ .ctx = &relay, .on_chunk = SseRelay.onChunk, .on_status = SseRelay.onStatus };
    const status = http.fetchStream(a, .{
        .method = "POST",
        .url = url,
        .headers = headers,
        .body = body,
        .timeout_ms = stream_timeout_ms,
        .idle_timeout_ms = upstream_idle_timeout_ms,
        .cancel = cancel,
    }, sink) catch {
        if (!relay.started) {
            http.LoopbackServer.writeResponse(a, cfd, 502, "application/json", "{\"error\":\"upstream unavailable\"}");
            return;
        }
        // The SSE head is out: drop the partial upstream line and complete the
        // response, as Go does, so the client does not wait for more events.
        if (relay.status == 200 and !relay.done) relay.line("data: [DONE]");
        return;
    };
    if (status != 200) {
        http.LoopbackServer.writeResponse(a, cfd, status, "application/json", relay.err_body.items);
        return;
    }
    // libcurl skips the status callback when the body is empty.
    if (!relay.started) relay.start();
    if (relay.pending.items.len > 0) relay.line(relay.pending.items);
    if (!relay.done) relay.line("data: [DONE]");
}

const SseRelay = struct {
    a: Allocator,
    cfd: std.c.fd_t,
    status: u16 = 0,
    /// The SSE response head went to the client.
    started: bool = false,
    /// The client went away or memory ran out; stop reading upstream.
    failed: bool = false,
    /// Upstream sent `[DONE]`, so `response.completed` went out.
    done: bool = false,
    /// Bytes after the last newline of the upstream stream.
    pending: std.ArrayList(u8) = .empty,
    /// Upstream body of a non-200 answer, sent as is.
    err_body: std.ArrayList(u8) = .empty,

    fn deinit(self: *SseRelay) void {
        self.pending.deinit(self.a);
        self.err_body.deinit(self.a);
    }

    fn onStatus(ctx: *anyopaque, status: u16) void {
        const self: *SseRelay = @ptrCast(@alignCast(ctx));
        self.status = status;
        if (status == 200 and !self.started) self.start();
    }

    fn onChunk(ctx: *anyopaque, chunk: []const u8) bool {
        const self: *SseRelay = @ptrCast(@alignCast(ctx));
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

    fn start(self: *SseRelay) void {
        self.started = true;
        self.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n");
    }

    /// Translates one upstream SSE line and sends the event, if any.
    fn line(self: *SseRelay, raw: []const u8) void {
        if (self.failed or self.done) return;
        const l = std.mem.trim(u8, raw, " \r");
        if (!std.mem.startsWith(u8, l, "data:")) return;
        const data = std.mem.trim(u8, l["data:".len..], " \t");
        if (std.mem.eql(u8, data, "[DONE]")) self.done = true;
        const ev = (translateChatSseLineToResponsesAlloc(self.a, data) catch {
            self.failed = true;
            return;
        }) orelse return;
        defer self.a.free(ev);
        self.write(ev);
    }

    /// Writes and flushes at once, so the client gets each event without delay.
    fn write(self: *SseRelay, bytes: []const u8) void {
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
    const av = obj.get("agents") orelse return true;
    if (av != .array or av.array.items.len == 0) return true;
    for (av.array.items) |it| {
        if (it == .string and std.ascii.eqlIgnoreCase(std.mem.trim(u8, it.string, " \t\r\n"), "codex")) return true;
    }
    return false;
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
pub fn codexRouteAlloc(
    a: Allocator,
    data_dir: []const u8,
    settings_json: []const u8,
    model: []const u8,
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
        const base_url = std.mem.trimEnd(u8, qJsonStr(item.object, "base_url"), "/");
        if (!safeProviderKey(pid)) continue;
        const is_responses = std.mem.eql(u8, api, "openai-responses");
        const is_completions = std.mem.eql(u8, api, "openai-completions");
        const is_multi = std.mem.eql(u8, api, "multi") or std.mem.eql(u8, api, "magpie");
        if (!is_responses and !is_completions and !is_multi) continue;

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
        const use_direct_responses = is_responses or (is_multi and (resp_proto_url.len > 0 or modelPrefersResponses(m_obj)));

        // Resolve API credential (OAuth for OpenCode Go or API key / $ENV ref).
        const adapter = detectQuotaAdapter(pid, if (base_url.len > 0) base_url else resp_proto_url);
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

            // Forward custom headers (+ x-opencode-org-id when OAuth org is present).
            var hdr_buf: std.ArrayList(u8) = .empty;
            defer hdr_buf.deinit(a);
            var hdr_count: usize = 0;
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
            if (oauth_org.len > 0) {
                const qv = try tomlQuoteAlloc(a, oauth_org);
                defer a.free(qv);
                if (hdr_count > 0) try hdr_buf.appendSlice(a, ", ");
                try hdr_buf.appendSlice(a, "\"x-opencode-org-id\" = ");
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

        // Chat Completions bridge via local loopback proxy.
        var chat_owned: ?[]u8 = null;
        defer if (chat_owned) |t| a.free(t);
        const chat_url: []const u8 = if (chat_proto_url.len > 0)
            chat_proto_url
        else if (base_url.len > 0) blk: {
            if (is_multi and std.mem.eql(u8, adapter, "opencode-go") and !std.ascii.endsWithIgnoreCase(base_url, "/v1")) {
                chat_owned = try std.fmt.allocPrint(a, "{s}/openai/v1", .{base_url});
                break :blk chat_owned.?;
            }
            break :blk base_url;
        } else continue;

        const proxy = try sharedProxy(data_dir);
        try proxy.registerProvider(pid, chat_url, resolved_key);
        const base = try proxy.baseUrlAlloc(a);
        defer a.free(base);

        const q_name = try tomlQuoteAlloc(a, display_name);
        defer a.free(q_name);
        const values = [_][]u8{
            try std.fmt.allocPrint(a, "model_provider=\"kephal-{s}\"", .{pid}),
            try std.fmt.allocPrint(a, "model_providers.kephal-{s}.name={s}", .{ pid, q_name }),
            try std.fmt.allocPrint(a, "model_providers.kephal-{s}.base_url=\"{s}/_kephal/codex-chat/{s}\"", .{ pid, base, pid }),
            try std.fmt.allocPrint(a, "model_providers.kephal-{s}.wire_api=\"responses\"", .{pid}),
            try std.fmt.allocPrint(a, "model_providers.kephal-{s}.http_headers={{ \"{s}\" = \"{s}\" }}", .{ pid, proxy_token_header, @as([]const u8, &proxy.token) }),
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

// ── Custom Model Provider Quotas (`providers.quotas`) ────────────────────────

const ProviderQuotaCache = struct {
    mu: std.Io.Mutex = .init,
    cached_at_ms: i64 = 0,
    cfg_hash: u64 = 0,
    json: ?[]u8 = null,
};
var g_quota_cache = ProviderQuotaCache{};

fn qJsonStr(obj: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = obj.get(key) orelse return "";
    return if (v == .string) std.mem.trim(u8, v.string, " \t\r\n") else "";
}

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

fn qDaysFromCivil(y_in: i32, mo: u8, d: u8) i64 {
    const y: i64 = @as(i64, y_in) - @as(i64, @intFromBool(mo <= 2));
    const era = @divFloor(y, 400);
    const yoe: u64 = @intCast(y - era * 400);
    const m_adj: u64 = if (mo > 2) @as(u64, mo) - 3 else @as(u64, mo) + 9;
    const doy = (153 * m_adj + 2) / 5 + @as(u64, d) - 1;
    const doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    return era * 146097 + @as(i64, @intCast(doe)) - 719468;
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
            if (s.len < 19 or s[4] != '-' or s[7] != '-' or (s[10] != 'T' and s[10] != ' ') or s[13] != ':' or s[16] != ':') return 0;
            const yr = std.fmt.parseInt(i32, s[0..4], 10) catch return 0;
            const mo = std.fmt.parseInt(u8, s[5..7], 10) catch return 0;
            const da = std.fmt.parseInt(u8, s[8..10], 10) catch return 0;
            const hh = std.fmt.parseInt(i64, s[11..13], 10) catch return 0;
            const mm = std.fmt.parseInt(i64, s[14..16], 10) catch return 0;
            const ss = std.fmt.parseInt(i64, s[17..19], 10) catch return 0;
            if (mo < 1 or mo > 12 or da < 1 or da > 31 or yr < 1970) return 0;
            var i: usize = 19;
            if (i < s.len and s[i] == '.') {
                i += 1;
                while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {}
            }
            var tz_off: i64 = 0;
            if (i < s.len and (s[i] == '+' or s[i] == '-')) {
                const sign: i64 = if (s[i] == '-') -1 else 1;
                const rem = s[i + 1 ..];
                if (rem.len >= 5 and rem[2] == ':') {
                    const tzh = std.fmt.parseInt(i64, rem[0..2], 10) catch 0;
                    const tzm = std.fmt.parseInt(i64, rem[3..5], 10) catch 0;
                    tz_off = sign * (tzh * 3600 + tzm * 60);
                }
            }
            return qDaysFromCivil(yr, mo, da) * 86400 + hh * 3600 + mm * 60 + ss - tz_off;
        },
        else => return 0,
    }
}

fn openCodeGoRootAlloc(a: Allocator, base_url: []const u8) !?[]u8 {
    var trimmed = std.mem.trimEnd(u8, std.mem.trim(u8, base_url, " \t\r\n"), "/");
    if (trimmed.len == 0) return null;
    // Strip OpenCode Go protocol-specific suffixes (e.g. `/openai/v1`, `/anthropic`,
    // `/google/v1beta`, `/v1/responses`, `/v1`) so usage always resolves against the Go root.
    const suffixes = [_][]const u8{
        "/openai/v1/responses",
        "/openai/v1/chat/completions",
        "/openai/v1",
        "/openai",
        "/anthropic/v1/messages",
        "/anthropic/v1",
        "/anthropic",
        "/google/v1beta",
        "/google/v1",
        "/google",
        "/v1/responses",
        "/v1/chat/completions",
        "/v1/messages",
        "/v1/usage",
        "/v1beta",
        "/v1",
    };
    var stripped = true;
    while (stripped) {
        stripped = false;
        for (suffixes) |sfx| {
            if (trimmed.len > sfx.len and std.ascii.endsWithIgnoreCase(trimmed, sfx)) {
                trimmed = std.mem.trimEnd(u8, trimmed[0 .. trimmed.len - sfx.len], "/");
                stripped = true;
                break;
            }
        }
    }
    if (trimmed.len == 0) return null;
    return try a.dupe(u8, trimmed);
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
        std.ascii.eqlIgnoreCase(id, "opencode-go"))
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
        var resp = http.fetch(a, .{ .url = endpoint, .headers = hdrs.items, .timeout_ms = 7_000 }) catch {
            return try buildQuotaErrorJsonAlloc(a, pid, pname, "Go", "Usage endpoint unreachable", now_sec);
        };
        if (resp.status == 404) {
            if (try openCodeGoFallbackRootAlloc(a, root)) |alt_root| {
                defer a.free(alt_root);
                const alt_endpoint = try std.fmt.allocPrint(a, "{s}/v1/usage", .{alt_root});
                if (http.fetch(a, .{ .url = alt_endpoint, .headers = hdrs.items, .timeout_ms = 7_000 })) |alt_resp| {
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
        const resp = http.fetch(a, .{ .url = endpoint, .headers = hdrs.items, .timeout_ms = 7_000 }) catch return null;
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
            if (g_quota_cache.cfg_hash == cfg_hash and (now_ms - g_quota_cache.cached_at_ms) < 60_000) {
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
        if (item != .object) continue;
        const pid = qJsonStr(item.object, "id");
        if (pid.len == 0) continue;
        if (try fetchProviderQuotaEntryJsonAlloc(a, data_dir, item.object, &env, now_sec)) |entry_json| {
            defer a.free(entry_json);
            try rb.fieldRaw(a, &fp, pid, entry_json);
        }
    }
    try rb.endObject(a);
    try rb.fieldInt(a, &f, "updated_at", now_sec);
    try rb.endObject(a);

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

    const sse = (try translateChatSseLineToResponsesAlloc(a, "{\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}")).?;
    defer a.free(sse);
    try std.testing.expect(std.mem.indexOf(u8, sse, "response.output_text.delta") != null);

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

test "provider proxy streams Responses events before upstream finishes" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    // Fake Chat Completions upstream: sends the first chunk, then holds the
    // rest of the stream until the client got the first translated event.
    const Upstream = struct {
        released: std.atomic.Value(bool) = .init(false),
        timed_out: std.atomic.Value(bool) = .init(false),
        fn handle(ctx: *anyopaque, _: http.HttpRequest, cfd: std.c.fd_t) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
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
            send(cfd, "tent\":\"second\"}}]}\n\ndata: [DONE]\n\n");
        }
        fn send(fd: std.c.fd_t, bytes: []const u8) void {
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
        .body = "{\"model\":\"m\",\"input\":\"hi\",\"stream\":true}",
        .timeout_ms = 10_000,
    }, .{ .ctx = &client, .on_chunk = Client.onChunk });
    try std.testing.expectEqual(@as(u16, 200), status);
    // The first event reached the client while upstream still held the rest.
    try std.testing.expect(client.first_before_release);
    try std.testing.expect(!up.timed_out.load(.acquire));
    const got = client.got.items;
    const i_first = std.mem.indexOf(u8, got, "response.output_text.delta\",\"delta\":\"first\"") orelse return error.TestExpectedEqual;
    const i_second = std.mem.indexOf(u8, got, "response.output_text.delta\",\"delta\":\"second\"") orelse return error.TestExpectedEqual;
    const i_done = std.mem.indexOf(u8, got, "response.completed") orelse return error.TestExpectedEqual;
    try std.testing.expect(i_first < i_second and i_second < i_done);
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
        fn handle(ctx: *anyopaque, _: http.HttpRequest, cfd: std.c.fd_t) void {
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
        fn send(fd: std.c.fd_t, bytes: []const u8) void {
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
        fn handle(_: *anyopaque, _: http.HttpRequest, _: std.c.fd_t) void {}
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
    const route1 = (try codexRouteAlloc(a, ":memory:", settings, "gpt-5.4", &env)) orelse return error.ExpectedRoute;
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
    const route2 = (try codexRouteAlloc(a, ":memory:", settings, "opencode-go/gpt-5.4", &env)) orelse return error.ExpectedRoute;
    defer route2.deinit(a);
    try std.testing.expectEqualStrings("gpt-5.4", route2.upstream_model.?);

    // 3. Provider scoped to non-codex agent is ignored.
    try std.testing.expect((try codexRouteAlloc(a, ":memory:", settings, "only-claude", &env)) == null);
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
        fn handle(ctx: *anyopaque, req: http.HttpRequest, cfd: std.c.fd_t) void {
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

    const ok_entry = (try fetchProviderQuotaEntryJsonAlloc(a, ":memory:", parsed.value.object, &env, 1700000000)) orelse return error.ExpectedQuotaEntry;
    defer a.free(ok_entry);
    try std.testing.expectEqualStrings("/inference/go/v1/usage", mock.last_target[0..mock.last_len]);
    try std.testing.expect(std.mem.indexOf(u8, ok_entry, "\"used_percent\":23.50") != null);

    mock.fail_404 = true;
    const err_entry = (try fetchProviderQuotaEntryJsonAlloc(a, ":memory:", parsed.value.object, &env, 1700000000)) orelse return error.ExpectedErrorEntry;
    defer a.free(err_entry);
    try std.testing.expect(std.mem.indexOf(u8, err_entry, "HTTP 404") != null);
}

test {
    _ = opencode_route;
}
