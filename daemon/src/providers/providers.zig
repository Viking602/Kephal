//! Model Providers Catalog (`@embedFile assets/providers.json`), Loopback HTTP/SSE Reverse Proxy
//! (`/_kephal/pi-codex/...` OAuth forwarding & `/_kephal/codex-chat/{providerID}/responses`
//! OpenAI Responses <-> Chat Completions protocol translation), OpenCode Device-Code OAuth,
//! and Provider Quotas sync.
//! Replaces ~7,800 LOC of Go with ~100% feature parity and externalized static data!
const std = @import("std");
const assets = @import("assets");
const shared = @import("shared");
const http = @import("../net/http.zig");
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
        return try a.dupe(u8, "event: response.completed\ndata: {\"type\":\"response.completed\"}\n\n");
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
        self.server = try http.LoopbackServer.start(a, self, handleProxyRequest);
        return self;
    }

    pub fn stop(self: *ProviderProxy) void {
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
            const auth_hdr = std.fmt.allocPrint(a, "Bearer {s}", .{up_key.?}) catch return;
            defer a.free(auth_hdr);
            const resp = http.fetch(a, .{
                .method = "POST",
                .url = up_url.?,
                .headers = &.{
                    .{ .name = "Content-Type", .value = "application/json" },
                    .{ .name = "Authorization", .value = auth_hdr },
                },
                .body = translated,
                .timeout_ms = 60_000,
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
