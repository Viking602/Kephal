//! providers.* through the real dispatch path, against a loopback fake upstream.
const std = @import("std");
const actor = @import("../actor.zig");
const Daemon = actor.Daemon;
const Subsystems = @import("../router.zig").Subsystems;
const http = @import("../../net/http.zig");
const Allocator = std.mem.Allocator;

const Fake = struct {
    last_auth: [128]u8 = undefined,
    last_auth_len: usize = 0,
    mu: std.Io.Mutex = .init,

    fn remember(self: *Fake, req: http.HttpRequest) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const v = req.header("Authorization") orelse req.header("x-api-key") orelse "";
        const n = @min(v.len, self.last_auth.len);
        @memcpy(self.last_auth[0..n], v[0..n]);
        self.last_auth_len = n;
    }

    fn handle(ctx: *anyopaque, req: http.HttpRequest, fd: std.c.fd_t) void {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        const a = std.heap.c_allocator;
        const json = "application/json";
        self.remember(req);
        const t = req.target;
        if (std.mem.eql(u8, t, "/openai/v1/models")) {
            if (!std.mem.eql(u8, req.header("Authorization") orelse "", "Bearer sk-test"))
                return http.LoopbackServer.writeResponse(a, fd, 401, json, "{\"error\":\"bad key\"}");
            return http.LoopbackServer.writeResponse(a, fd, 200, json,
                \\{"object":"list","data":[{"id":"gpt-5.4","owned_by":"openai"},{"id":"text-embedding-3-small"},{"id":"deepseek-chat"}]}
            );
        }
        // Anthropic gateway that accepts only a Bearer key, with two pages.
        if (std.mem.startsWith(u8, t, "/claude/v1/models")) {
            if (req.header("x-api-key") != null) return http.LoopbackServer.writeResponse(a, fd, 401, json, "{}");
            if (std.mem.indexOf(u8, t, "after_id=claude-a") != null)
                return http.LoopbackServer.writeResponse(a, fd, 200, json, "{\"data\":[{\"id\":\"claude-b\"}],\"has_more\":false}");
            return http.LoopbackServer.writeResponse(a, fd, 200, json, "{\"data\":[{\"id\":\"claude-a\"}],\"has_more\":true,\"last_id\":\"claude-a\"}");
        }
        if (std.mem.eql(u8, t, "/api/hello")) return http.LoopbackServer.writeResponse(a, fd, 200, json, "{\"name\":\"magpie\",\"version\":\"1.2.3\"}");
        if (std.mem.eql(u8, t, "/v1/models")) return http.LoopbackServer.writeResponse(a, fd, 200, json,
            \\{"object":"list","data":[{"id":"zz-model","object":"model"},{"id":"group/coding","object":"model","magpie_label":"Coding routing group"}]}
        );
        if (std.mem.startsWith(u8, t, "/v1/magpie/quotas")) return http.LoopbackServer.writeResponse(a, fd, 200, json, "{\"data\":[{},{}]}");
        http.LoopbackServer.writeResponse(a, fd, 404, json, "{}");
    }
};

const Env = struct {
    d: *Daemon,
    subs: *Subsystems,
    fake: *Fake,
    srv: *http.LoopbackServer,

    fn create(a: Allocator) !Env {
        const d = try Daemon.init(a, ":memory:", "0.2.0-zig", "release:1:1", "/tmp/kephal-zig");
        errdefer d.deinit();
        const subs = try Subsystems.init(a, "0.2.0-zig", ":memory:", "", &d.store);
        errdefer subs.deinit();
        subs.attach(d);
        const fake = try a.create(Fake);
        fake.* = .{};
        errdefer a.destroy(fake);
        const srv = try http.LoopbackServer.start(std.heap.c_allocator, fake, Fake.handle);
        return .{ .d = d, .subs = subs, .fake = fake, .srv = srv };
    }

    fn deinit(e: *Env, a: Allocator) void {
        e.srv.stop();
        a.destroy(e.fake);
        e.subs.deinit();
        e.d.deinit();
    }

    fn call(e: *Env, a: Allocator, method: []const u8, comptime fmt: []const u8, args: anytype) ![]u8 {
        const params = try std.fmt.allocPrint(a, fmt, args);
        defer a.free(params);
        const res = try e.d.dispatchRpc(method, "", params, false);
        return res.body;
    }
};

test "providers.fetch_models and test_connection read a real /models catalog" {
    const a = std.testing.allocator;
    var e = try Env.create(a);
    defer e.deinit(a);
    const port = e.srv.port;

    const body = try e.call(a, "providers.fetch_models", "{{\"api\":\"openai-completions\",\"base_url\":\"http://127.0.0.1:{d}/openai/v1/\",\"api_key\":\"sk-test\"}}", .{port});
    defer a.free(body);
    const R = struct { models: ?[]const struct { id: []const u8 = "", reasoning: bool = false, context_window: i64 = 0 } = null, @"error": []const u8 = "" };
    const r = try std.json.parseFromSlice(R, a, body, .{ .ignore_unknown_fields = true });
    defer r.deinit();
    try std.testing.expectEqualStrings("", r.value.@"error");
    // The embedding model is filtered out; the list is sorted by ID.
    try std.testing.expectEqual(@as(usize, 2), r.value.models.?.len);
    try std.testing.expectEqualStrings("deepseek-chat", r.value.models.?[0].id);
    try std.testing.expectEqualStrings("gpt-5.4", r.value.models.?[1].id);
    try std.testing.expect(r.value.models.?[1].reasoning);
    try std.testing.expectEqual(@as(i64, 400_000), r.value.models.?[1].context_window);

    const bad = try e.call(a, "providers.fetch_models", "{{\"api\":\"openai-completions\",\"base_url\":\"http://127.0.0.1:{d}/openai/v1\",\"api_key\":\"wrong\"}}", .{port});
    defer a.free(bad);
    try std.testing.expect(std.mem.indexOf(u8, bad, "HTTP 401: {\\\"error\\\":\\\"bad key\\\"}") != null);

    const invalid = try e.call(a, "providers.fetch_models", "{{\"api\":\"openai-completions\",\"base_url\":\"ftp://x\"}}", .{});
    defer a.free(invalid);
    try std.testing.expect(std.mem.indexOf(u8, invalid, "valid http:// or https:// URL") != null);

    // Anthropic: x-api-key is refused, the Bearer retry wins, and both pages are read.
    const anth = try e.call(a, "providers.test_connection", "{{\"api\":\"anthropic-messages\",\"base_url\":\"http://127.0.0.1:{d}/claude/v1\",\"api_key\":\"k\"}}", .{port});
    defer a.free(anth);
    const T = struct { ok: bool = false, model_count: i64 = 0, sample_model: []const u8 = "", latency_ms: i64 = 0, @"error": []const u8 = "" };
    const t = try std.json.parseFromSlice(T, a, anth, .{ .ignore_unknown_fields = true });
    defer t.deinit();
    try std.testing.expect(t.value.ok);
    try std.testing.expectEqual(@as(i64, 2), t.value.model_count);
    try std.testing.expectEqualStrings("claude-a", t.value.sample_model);
    try std.testing.expect(t.value.latency_ms >= 1);
}

test "providers.detect_magpie and the magpie connection test probe a gateway" {
    const a = std.testing.allocator;
    var e = try Env.create(a);
    defer e.deinit(a);
    const port = e.srv.port;

    const body = try e.call(a, "providers.detect_magpie", "{{\"base_url\":\"127.0.0.1:{d}/v1\"}}", .{port});
    defer a.free(body);
    const M = struct { found: bool = false, running: bool = false, version: []const u8 = "", base_url: []const u8 = "", model_count: i64 = 0, group_count: i64 = 0, quota_count: i64 = 0, @"error": []const u8 = "" };
    const m = try std.json.parseFromSlice(M, a, body, .{ .ignore_unknown_fields = true });
    defer m.deinit();
    try std.testing.expectEqualStrings("", m.value.@"error");
    try std.testing.expect(m.value.found and m.value.running);
    try std.testing.expectEqualStrings("1.2.3", m.value.version);
    try std.testing.expectEqual(@as(i64, 2), m.value.model_count);
    try std.testing.expectEqual(@as(i64, 1), m.value.group_count);
    try std.testing.expectEqual(@as(i64, 2), m.value.quota_count);
    // A blank key becomes the per-client loopback token.
    try std.testing.expectEqualStrings("Bearer magpie-kephal", e.fake.last_auth[0..e.fake.last_auth_len]);

    const t = try e.call(a, "providers.test_connection", "{{\"api\":\"magpie\",\"base_url\":\"http://127.0.0.1:{d}\"}}", .{port});
    defer a.free(t);
    try std.testing.expect(std.mem.indexOf(u8, t, "\"ok\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, t, "\"sample_model\":\"group/coding\"") != null);
}

test "providers.oauth status and cancel answer from the OAuth manager" {
    const a = std.testing.allocator;
    var e = try Env.create(a);
    defer e.deinit(a);
    const st = try e.call(a, "providers.oauth.status", "{{\"provider_id\":\"OpenCode Go\"}}", .{});
    defer a.free(st);
    try std.testing.expect(std.mem.indexOf(u8, st, "\"opencode-go\":{\"provider_id\":\"opencode-go\",\"connected\":false") != null);
    const c = try e.call(a, "providers.oauth.cancel", "{{\"provider_id\":\"opencode-go\"}}", .{});
    defer a.free(c);
    try std.testing.expect(std.mem.indexOf(u8, c, "\"connected\":false") != null);
    // A start against a console that has no device endpoint ends as a failed job.
    const s = try e.call(a, "providers.oauth.start", "{{\"provider_id\":\"opencode-go\",\"base_url\":\"http://127.0.0.1:{d}/zen/go\"}}", .{e.srv.port});
    defer a.free(s);
    try std.testing.expect(std.mem.indexOf(u8, s, "\"state\":\"failed\"") != null);
    const after = try e.call(a, "providers.oauth.status", "{{}}", .{});
    defer a.free(after);
    try std.testing.expect(std.mem.indexOf(u8, after, "sign-in request failed (HTTP 404)") != null);
}
