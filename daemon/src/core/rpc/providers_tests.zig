//! providers.* through the real dispatch path, against a loopback fake upstream.
const std = @import("std");
const actor = @import("../actor.zig");
const Daemon = actor.Daemon;
const Subsystems = @import("../router.zig").Subsystems;
const http = @import("../../net/http.zig");
const Allocator = std.mem.Allocator;

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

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

    fn handle(ctx: *anyopaque, req: http.HttpRequest, fd: std.Io.net.Socket.Handle) void {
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
        // Magpie gateways under a path prefix. Each prefix has one behavior.
        if (std.mem.eql(u8, t, "/rich/v1/models")) return http.LoopbackServer.writeResponse(a, fd, 200, json, rich_catalog);
        if (std.mem.eql(u8, t, "/old/v1/models")) return http.LoopbackServer.writeResponse(a, fd, 200, json,
            \\{"object":"list","data":[{"id":"old-model","object":"model"}]}
        );
        if (std.mem.eql(u8, t, "/e401/api/hello")) return http.LoopbackServer.writeResponse(a, fd, 200, json, "{\"name\":\"magpie\",\"version\":\"2.0.0\"}");
        if (std.mem.eql(u8, t, "/e401/v1/models")) return http.LoopbackServer.writeResponse(a, fd, 401, json, "{\"error\":\"invalid key\"}");
        if (std.mem.eql(u8, t, "/e500/v1/models")) return http.LoopbackServer.writeResponse(a, fd, 500, "text/plain", e500_body);
        if (std.mem.eql(u8, t, "/badjson/v1/models")) return http.LoopbackServer.writeResponse(a, fd, 200, json, "{not json");
        // Jev (TypeSafe cloud style: /v1/models returns decision models with Bearer auth).
        if (std.mem.eql(u8, t, "/jev-cloud/v1/models")) {
            if (!std.mem.eql(u8, req.header("Authorization") orelse "", "Bearer jv_live_ok"))
                return http.LoopbackServer.writeResponse(a, fd, 401, json, "{\"error\":\"unauthorized\"}");
            return http.LoopbackServer.writeResponse(a, fd, 200, json,
                \\{"data":[{"id":"jev-1.16.0","name":"Jev 1.16","type":"decision","limit":{"context":262144}},{"id":"jev-latest","name":"Jev Latest","type":"decision","limit":{"context":64000}}]}
            );
        }
        // Local OpenJev / MuDe style: no /v1/models (404), exposes /health + /v1/systemone.
        if (std.mem.eql(u8, t, "/jev-local/health")) {
            return http.LoopbackServer.writeResponse(a, fd, 200, json,
                \\{"ready":true,"model":"mude-1.0","max_input_tokens":32768}
            );
        }
        // Minimal System One relay: only POST /v1/systemone exists.
        if (std.mem.eql(u8, t, "/jev-only/v1/systemone")) {
            return http.LoopbackServer.writeResponse(a, fd, 200, json,
                \\{"model":"jev-1.16.0","answers":{"reachable":{"type":"noul","noul":0.99}},"usage":{"input_tokens":12,"output_tokens":0}}
            );
        }
        http.LoopbackServer.writeResponse(a, fd, 404, json, "{}");
    }
};

const e500_body = "upstream down " ++ @as([300]u8, @splat('x'));

/// A Magpie /v1/models page with every capability field the catalog reads, plus
/// non-chat models that fetch_models must drop.
const rich_catalog =
    \\{"object":"list","data":[
    \\ {"id":"gpt-5.4","object":"model","owned_by":"openai","magpie_label":"GPT 5.4","display_name":"ignored",
    \\  "context_window":400000,"max_output_tokens":128000,"reasoning":true,"reasoning_levels":["HIGH","low"],
    \\  "modalities":{"input":["text","image"]},"supported_parameters":["tools","temperature"],"native_endpoints":["/v1/responses"]},
    \\ {"id":"auto/coding","object":"model","owned_by":"group","display_name":"Coding","context_length":200000,"max_tokens":64000,
    \\  "reasoning":false,"supports_function_calling":false,"modalities":{"input":["text"]}},
    \\ {"id":"text-embedding-3-large","object":"model","owned_by":"openai"},
    \\ {"id":"bge-rerank-v2","object":"model"},
    \\ {"id":"flux-pro","object":"model","kind":"image"},
    \\ {"id":"gpt-image-2","object":"model","type":"image"}
    \\]}
;

/// The reply shapes that the GUI parses (gui/src/app/protocol.zig). The tests parse
/// without ignore_unknown_fields, so a field the GUI does not know fails the test.
const Gui = struct {
    const ServiceTierOption = struct { tier: []const u8 = "", name: []const u8 = "", description: []const u8 = "" };
    const CustomModelEntry = struct {
        id: []const u8 = "",
        name: []const u8 = "",
        enabled: bool = false,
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
        agents: ?[]const []const u8 = null,
    };
    const FetchResult = struct {
        models: ?[]const CustomModelEntry = null,
        magpie_version: []const u8 = "",
        group_count: i64 = 0,
        @"error": []const u8 = "",
    };
    const TestResult = struct {
        ok: bool = false,
        latency_ms: i64 = 0,
        model_count: i64 = 0,
        group_count: i64 = 0,
        version: []const u8 = "",
        sample_model: []const u8 = "",
        @"error": []const u8 = "",
    };
    /// gui/src/desktop/data.zig reads found, base_url, version and error; the
    /// other fields are the rest of the detect_magpie reply.
    const DetectResult = struct {
        found: bool = false,
        installed: bool = false,
        running: bool = false,
        base_url: []const u8 = "",
        source: []const u8 = "",
        version: []const u8 = "",
        latency_ms: i64 = 0,
        model_count: i64 = 0,
        group_count: i64 = 0,
        quota_count: i64 = 0,
        models: ?[]const CustomModelEntry = null,
        @"error": []const u8 = "",
        synced: bool = false,
    };

    fn parse(comptime T: type, a: Allocator, body: []const u8) !std.json.Parsed(T) {
        return std.json.parseFromSlice(T, a, body, .{ .allocate = .alloc_always });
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

test "providers.fetch_models maps the Magpie catalog fields and drops non-chat models" {
    const a = std.testing.allocator;
    var e = try Env.create(a);
    defer e.deinit(a);

    // A trailing /v1beta is accepted; the configured key goes to the gateway.
    const body = try e.call(a, "providers.fetch_models", "{{\"api\":\"magpie\",\"base_url\":\"http://127.0.0.1:{d}/rich/v1beta\",\"api_key\":\"sk-user\"}}", .{e.srv.port});
    defer a.free(body);
    try std.testing.expectEqualStrings("Bearer sk-user", e.fake.last_auth[0..e.fake.last_auth_len]);
    const r = try Gui.parse(Gui.FetchResult, a, body);
    defer r.deinit();
    try std.testing.expectEqualStrings("", r.value.@"error");
    try std.testing.expectEqual(@as(i64, 1), r.value.group_count);
    const models = r.value.models.?;
    try std.testing.expectEqual(@as(usize, 2), models.len);

    // Routing groups come first.
    const grp = models[0];
    try std.testing.expectEqualStrings("auto/coding", grp.id);
    try std.testing.expectEqualStrings("Coding", grp.name);
    try std.testing.expect(grp.enabled and grp.is_group);
    try std.testing.expectEqualStrings("group", grp.owned_by);
    try std.testing.expectEqual(@as(i64, 200_000), grp.context_window);
    try std.testing.expectEqual(@as(i64, 64_000), grp.max_tokens);
    try std.testing.expect(!grp.reasoning and !grp.input_images);
    try std.testing.expectEqual(@as(?bool, false), grp.tool_calling);

    const m = models[1];
    try std.testing.expectEqualStrings("gpt-5.4", m.id);
    try std.testing.expectEqualStrings("GPT 5.4", m.name);
    try std.testing.expect(m.enabled and !m.is_group and m.reasoning and m.input_images);
    try std.testing.expectEqualStrings("openai", m.owned_by);
    try std.testing.expectEqual(@as(i64, 400_000), m.context_window);
    try std.testing.expectEqual(@as(i64, 128_000), m.max_tokens);
    try std.testing.expectEqual(@as(usize, 2), m.efforts.?.len);
    try std.testing.expectEqualStrings("low", m.efforts.?[0]);
    try std.testing.expectEqualStrings("high", m.efforts.?[1]);
    try std.testing.expectEqual(@as(?bool, true), m.tool_calling);
    try std.testing.expectEqual(@as(usize, 1), m.native_endpoints.?.len);
    try std.testing.expectEqualStrings("/v1/responses", m.native_endpoints.?[0]);
}

test "Magpie probe without /api/hello falls back to /v1/models" {
    const a = std.testing.allocator;
    var e = try Env.create(a);
    defer e.deinit(a);
    const port = e.srv.port;

    const body = try e.call(a, "providers.detect_magpie", "{{\"base_url\":\"http://127.0.0.1:{d}/old/v1/\"}}", .{port});
    defer a.free(body);
    const d = try Gui.parse(Gui.DetectResult, a, body);
    defer d.deinit();
    try std.testing.expectEqualStrings("", d.value.@"error");
    try std.testing.expect(d.value.found);
    try std.testing.expectEqualStrings("", d.value.version);
    try std.testing.expectEqual(@as(i64, 1), d.value.model_count);
    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/old", .{port});
    defer a.free(url);
    try std.testing.expectEqualStrings(url, d.value.base_url);

    const t = try e.call(a, "providers.test_connection", "{{\"api\":\"magpie\",\"base_url\":\"http://127.0.0.1:{d}/old\"}}", .{port});
    defer a.free(t);
    const tr = try Gui.parse(Gui.TestResult, a, t);
    defer tr.deinit();
    try std.testing.expect(tr.value.ok);
    try std.testing.expectEqual(@as(i64, 1), tr.value.model_count);
    try std.testing.expectEqualStrings("old-model", tr.value.sample_model);
}

test "Magpie errors reach every providers method with the HTTP status" {
    const a = std.testing.allocator;
    var e = try Env.create(a);
    defer e.deinit(a);

    // A port with no listener: connection refused.
    const gone = try http.LoopbackServer.start(std.heap.c_allocator, e.fake, Fake.handle);
    const dead_port = gone.port;
    gone.stop();

    const Case = struct { base: []const u8, port: u16, err_prefix: []const u8 };
    const cases = [_]Case{
        .{ .base = "/e401", .port = e.srv.port, .err_prefix = "HTTP 401: {\"error\":\"invalid key\"}" },
        .{ .base = "/e500", .port = e.srv.port, .err_prefix = "HTTP 500: upstream down xxx" },
        .{ .base = "", .port = dead_port, .err_prefix = "request failed: " },
    };
    for (cases) |c| {
        const f = try e.call(a, "providers.fetch_models", "{{\"api\":\"magpie\",\"base_url\":\"http://127.0.0.1:{d}{s}/v1\"}}", .{ c.port, c.base });
        defer a.free(f);
        const fr = try Gui.parse(Gui.FetchResult, a, f);
        defer fr.deinit();
        try std.testing.expectStringStartsWith(fr.value.@"error", c.err_prefix);
        try std.testing.expectEqual(@as(usize, 0), if (fr.value.models) |ms| ms.len else 0);

        const t = try e.call(a, "providers.test_connection", "{{\"api\":\"magpie\",\"base_url\":\"http://127.0.0.1:{d}{s}\"}}", .{ c.port, c.base });
        defer a.free(t);
        const tr = try Gui.parse(Gui.TestResult, a, t);
        defer tr.deinit();
        try std.testing.expect(!tr.value.ok);
        try std.testing.expectStringStartsWith(tr.value.@"error", c.err_prefix);

        const d = try e.call(a, "providers.detect_magpie", "{{\"base_url\":\"http://127.0.0.1:{d}{s}\"}}", .{ c.port, c.base });
        defer a.free(d);
        const dr = try Gui.parse(Gui.DetectResult, a, d);
        defer dr.deinit();
        try std.testing.expect(!dr.value.found and !dr.value.running);
        try std.testing.expectStringStartsWith(dr.value.@"error", c.err_prefix);
    }

    // A long error body is cut to an excerpt.
    const long = try e.call(a, "providers.fetch_models", "{{\"api\":\"magpie\",\"base_url\":\"http://127.0.0.1:{d}/e500\"}}", .{e.srv.port});
    defer a.free(long);
    const lr = try Gui.parse(Gui.FetchResult, a, long);
    defer lr.deinit();
    try std.testing.expect(lr.value.@"error".len < 260);
    try std.testing.expectStringEndsWith(lr.value.@"error", "…");

    // A 2xx reply that is not JSON is an error, not an empty catalog.
    const bad = try e.call(a, "providers.fetch_models", "{{\"api\":\"magpie\",\"base_url\":\"http://127.0.0.1:{d}/badjson\"}}", .{e.srv.port});
    defer a.free(bad);
    const br = try Gui.parse(Gui.FetchResult, a, bad);
    defer br.deinit();
    try std.testing.expect(br.value.@"error".len > 0);
    const bt = try e.call(a, "providers.test_connection", "{{\"api\":\"magpie\",\"base_url\":\"http://127.0.0.1:{d}/badjson\"}}", .{e.srv.port});
    defer a.free(bt);
    try std.testing.expect(std.mem.indexOf(u8, bt, "\"ok\":false") != null);
    const bd = try e.call(a, "providers.detect_magpie", "{{\"base_url\":\"http://127.0.0.1:{d}/badjson\"}}", .{e.srv.port});
    defer a.free(bd);
    try std.testing.expect(std.mem.indexOf(u8, bd, "\"found\":false") != null);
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

test "providers.detect_magpie syncs the local gateway models into settings" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const d = try Daemon.init(a, dir, "0.2.0-zig", "release:1:1", "/tmp/kephal-zig");
    defer d.deinit();
    const subs = try Subsystems.init(a, "0.2.0-zig", dir, "", &d.store);
    defer subs.deinit();
    subs.attach(d);
    var fake: Fake = .{};
    const srv = try http.LoopbackServer.start(std.heap.c_allocator, &fake, Fake.handle);
    defer srv.stop();

    const addr = try std.fmt.allocPrintSentinel(a, "127.0.0.1:{d}", .{srv.port}, 0);
    defer a.free(addr);
    _ = setenv("MAGPIE_ADDR", addr.ptr, 1);
    defer _ = unsetenv("MAGPIE_ADDR");

    // Off (explicit opt-out): detection reports the gateway but adds no provider.
    const opt_out = try d.dispatchRpc("settings.save", "", "{\"auto_sync_local_magpie\":false}", false);
    opt_out.deinit(a);
    const off = try d.dispatchRpc("providers.detect_magpie", "", "", false);
    defer off.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, off.body, "\"found\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, off.body, "\"synced\":false") != null);

    const save = try d.dispatchRpc("settings.save", "", "{\"auto_sync_local_magpie\":true}", false);
    save.deinit(a);
    const on = try d.dispatchRpc("providers.detect_magpie", "", "{}", false);
    defer on.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, on.body, "\"synced\":true") != null);
    {
        d.actor_mu.lockUncancelable(io);
        defer d.actor_mu.unlock(io);
        try std.testing.expect(std.mem.indexOf(u8, d.settings_json, "Magpie (Local Gateway)") != null);
        try std.testing.expect(std.mem.indexOf(u8, d.settings_json, "group/coding") != null);
    }
    const index = try tmp.dir.readFileAlloc(io, "settings.json", a, .limited(1 << 20));
    defer a.free(index);
    try std.testing.expect(std.mem.indexOf(u8, index, "\"providers\":[\"magpie\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, index, "zz-model") == null);
    const disk = try tmp.dir.readFileAlloc(io, "config/providers/magpie.json", a, .limited(1 << 20));
    defer a.free(disk);
    try std.testing.expect(std.mem.indexOf(u8, disk, "\"id\":\"magpie\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, disk, "\"api\":\"multi\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, disk, "zz-model") != null);

    // Same models again: nothing to write.
    const again = try d.dispatchRpc("providers.detect_magpie", "", "", false);
    defer again.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, again.body, "\"synced\":false") != null);
}

test "Magpie auto-sync runs at daemon start and on forced runtime probes" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const prov = @import("providers.zig");
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const d = try Daemon.init(a, dir, "0.2.0-zig", "release:1:1", "/tmp/kephal-zig");
    defer d.deinit();
    const subs = try Subsystems.init(a, "0.2.0-zig", dir, "", &d.store);
    defer subs.deinit();
    subs.attach(d);
    var fake: Fake = .{};
    const srv = try http.LoopbackServer.start(std.heap.c_allocator, &fake, Fake.handle);
    defer srv.stop();
    const addr = try std.fmt.allocPrintSentinel(a, "127.0.0.1:{d}", .{srv.port}, 0);
    defer a.free(addr);
    _ = setenv("MAGPIE_ADDR", addr.ptr, 1);
    defer _ = unsetenv("MAGPIE_ADDR");

    // Off in tests by default: daemon start does nothing.
    try std.testing.expect(prov.startStartupSync(d) == null);
    prov.auto_sync_enabled = true;
    defer prov.auto_sync_enabled = false;

    const T = struct {
        fn hasMagpie(dd: *Daemon) bool {
            const tio = std.Io.Threaded.global_single_threaded.io();
            dd.actor_mu.lockUncancelable(tio);
            defer dd.actor_mu.unlock(tio);
            return std.mem.indexOf(u8, dd.settings_json, "Magpie (Local Gateway)") != null;
        }
        fn clear(dd: *Daemon, al: Allocator) !void {
            const r = try dd.dispatchRpc("settings.save", "", "{\"model_providers\":[]}", false);
            r.deinit(al);
        }
    };

    // 1. Daemon start: one background sync adds the gateway provider.
    const th = prov.startStartupSync(d) orelse return error.TestUnexpectedResult;
    th.join();
    try std.testing.expect(T.hasMagpie(d));

    // 2. A non-forced sync inside the cooldown does nothing.
    try T.clear(d, a);
    try std.testing.expect(!T.hasMagpie(d));
    try std.testing.expect(!prov.syncLocalMagpie(d, false));
    try std.testing.expect(!T.hasMagpie(d));

    // 3. A forced probe of a runtime that cannot use Magpie does not sync.
    try std.testing.expect(!prov.syncOnForcedProbe(d, "agy"));
    try std.testing.expect(!T.hasMagpie(d));

    // 4. A forced probe of opencode DOES sync Magpie now that opencode joins the shared model pool.
    try std.testing.expect(prov.syncOnForcedProbe(d, "opencode"));
    try std.testing.expect(T.hasMagpie(d));
    try T.clear(d, a);
    try std.testing.expect(!T.hasMagpie(d));

    // 5. A forced probe through the RPC syncs again, also inside the cooldown.
    const r = try d.dispatchRpc("probe", "", "{\"Runtime\":\"dim\",\"Force\":true}", false);
    r.deinit(a);
    try std.testing.expect(T.hasMagpie(d));
}

test "providers.fetch_models and test_connection support Jev cloud /v1/models, local /health, and /v1/systemone fallback" {
    const a = std.testing.allocator;
    var e = try Env.create(a);
    defer e.deinit(a);
    const port = e.srv.port;

    // 1. TypeSafe Jev cloud (/v1/models preserves type="decision" models, strips /v1/systemone suffix).
    const cloud = try e.call(a, "providers.fetch_models", "{{\"api\":\"jev\",\"base_url\":\"http://127.0.0.1:{d}/jev-cloud/v1/systemone\",\"api_key\":\"jv_live_ok\"}}", .{port});
    defer a.free(cloud);
    const cr = try Gui.parse(Gui.FetchResult, a, cloud);
    defer cr.deinit();
    try std.testing.expectEqualStrings("", cr.value.@"error");
    try std.testing.expectEqual(@as(usize, 2), cr.value.models.?.len);
    try std.testing.expectEqualStrings("jev-1.16.0", cr.value.models.?[0].id);
    try std.testing.expectEqual(@as(i64, 262_144), cr.value.models.?[0].context_window);

    // 2. Local OpenJev / MuDe fallback to /health when /v1/models returns 404.
    const local = try e.call(a, "providers.fetch_models", "{{\"api\":\"jev\",\"base_url\":\"http://127.0.0.1:{d}/jev-local\"}}", .{port});
    defer a.free(local);
    const lr = try Gui.parse(Gui.FetchResult, a, local);
    defer lr.deinit();
    try std.testing.expectEqualStrings("", lr.value.@"error");
    try std.testing.expectEqual(@as(usize, 1), lr.value.models.?.len);
    try std.testing.expectEqualStrings("mude-1.0", lr.value.models.?[0].id);
    try std.testing.expectEqual(@as(i64, 32_768), lr.value.models.?[0].context_window);

    // 3. Minimal System One relay without /v1/models or /health passes test_connection via POST /v1/systemone.
    const probe = try e.call(a, "providers.test_connection", "{{\"api\":\"jev\",\"base_url\":\"http://127.0.0.1:{d}/jev-only\",\"test_model\":\"jev-1.16.0\"}}", .{port});
    defer a.free(probe);
    const pr = try Gui.parse(Gui.TestResult, a, probe);
    defer pr.deinit();
    try std.testing.expect(pr.value.ok);
    try std.testing.expectEqualStrings("jev-1.16.0", pr.value.sample_model);
}

test "providers.fingerprint.start, status, and cancel manage job lifecycle and saved provider resolution" {
    const a = std.testing.allocator;
    var e = try Env.create(a);
    defer e.deinit(a);

    // Status with empty/unknown job returns idle snapshot.
    const idle_raw = try e.call(a, "providers.fingerprint.status", "{{\"job_id\":\"missing\"}}", .{});
    defer a.free(idle_raw);
    try std.testing.expect(std.mem.indexOf(u8, idle_raw, "\"phase\":\"idle\"") != null);

    // Save a provider into daemon settings and start a job referencing only provider_id + model
    // with a non-existent data_dir_override so no network call is attempted in unit tests.
    const save_params = try std.fmt.allocPrint(a, "{{\"model_providers\":[{{\"id\":\"demo-fp\",\"api\":\"openai-completions\",\"base_url\":\"http://127.0.0.1:{d}/openai/v1\",\"api_key\":\"sk-test\",\"enabled\":true,\"models\":[{{\"id\":\"gpt-5.4\",\"enabled\":true}}]}}]}}", .{e.srv.port});
    defer a.free(save_params);
    const saved = try e.d.dispatchRpc("settings.save", "", save_params, false);
    saved.deinit(a);

    const start_raw = try e.call(a, "providers.fingerprint.start", "{{\"provider_id\":\"demo-fp\",\"model\":\"gpt-5.4\",\"count\":1,\"data_dir_override\":\"/nonexistent/kephal-fp-test\"}}", .{});
    defer a.free(start_raw);
    const StartSnap = struct { job_id: []const u8 = "", phase: []const u8 = "", api: []const u8 = "", provider_id: []const u8 = "", model: []const u8 = "" };
    const snap = try std.json.parseFromSlice(StartSnap, a, start_raw, .{ .ignore_unknown_fields = true });
    defer snap.deinit();
    try std.testing.expect(std.mem.startsWith(u8, snap.value.job_id, "fp_"));
    try std.testing.expectEqualStrings("chat_completions", snap.value.api);
    try std.testing.expectEqualStrings("demo-fp", snap.value.provider_id);
    try std.testing.expectEqualStrings("gpt-5.4", snap.value.model);

    // Poll until background worker settles (fast fail on missing local data dir).
    const io = std.Io.Threaded.global_single_threaded.io();
    var settled = false;
    for (0..40) |_| {
        const st_raw = try e.call(a, "providers.fingerprint.status", "{{\"job_id\":\"{s}\"}}", .{snap.value.job_id});
        defer a.free(st_raw);
        if (std.mem.indexOf(u8, st_raw, "\"phase\":\"failed\"") != null) {
            settled = true;
            break;
        }
        std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
    }
    try std.testing.expect(settled);

    const cancel_raw = try e.call(a, "providers.fingerprint.cancel", "{{\"job_id\":\"{s}\"}}", .{snap.value.job_id});
    defer a.free(cancel_raw);
    try std.testing.expect(std.mem.indexOf(u8, cancel_raw, snap.value.job_id) != null);
}
