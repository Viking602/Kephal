//! Conformance and loopback integration tests for the pure-Zig Dubias (`lmfpd`) engine.
//! Runs built-in loopback tests always, and runs the full upstream Dubias conformance suite
//! (`parse.json`, `requests.json`, `streams.json`, `analyze.json`) when
//! `KEPHAL_DUBIAS_CONFORMANCE_DIR` and `KEPHAL_DUBIAS_DATA_DIR` are provided.
const std = @import("std");
const http = @import("../../net/http.zig");
const fp = @import("mod.zig");
const Allocator = std.mem.Allocator;

const t = std.testing;

fn envPath(name: [:0]const u8) ?[]const u8 {
    const p = std.c.getenv(name) orelse return null;
    const s = std.mem.span(p);
    return if (s.len > 0) s else null;
}

fn compareJson(file: []const u8, case_name: []const u8, expected: std.json.Value, actual: std.json.Value, path: []const u8) !void {
    switch (expected) {
        .null => if (actual != .null) {
            std.debug.print("FAIL {s}:{s} at {s}: expected null\n", .{ file, case_name, path });
            return error.ConformanceMismatch;
        },
        .bool => |eb| if (actual != .bool or actual.bool != eb) {
            std.debug.print("FAIL {s}:{s} at {s}: expected bool {any}\n", .{ file, case_name, path, eb });
            return error.ConformanceMismatch;
        },
        .string => |es| if (actual != .string or !std.mem.eql(u8, actual.string, es)) {
            std.debug.print("FAIL {s}:{s} at {s}: expected \"{s}\" got \"{s}\"\n", .{ file, case_name, path, es, if (actual == .string) actual.string else "<non-string>" });
            return error.ConformanceMismatch;
        },
        .integer, .float, .number_string => {
            const ev = asF64(expected) orelse return error.ConformanceMismatch;
            const av = asF64(actual) orelse {
                std.debug.print("FAIL {s}:{s} at {s}: expected number {d}, got non-number\n", .{ file, case_name, path, ev });
                return error.ConformanceMismatch;
            };
            const tol = 1e-9 * @max(@as(f64, 1.0), @max(@abs(ev), @abs(av)));
            if (@abs(ev - av) > tol or std.math.isNan(av)) {
                std.debug.print("FAIL {s}:{s} at {s}: expected {d:.12} got {d:.12} (diff {e})\n", .{ file, case_name, path, ev, av, @abs(ev - av) });
                return error.ConformanceMismatch;
            }
        },
        .array => |ea| {
            if (actual != .array or actual.array.items.len != ea.items.len) {
                std.debug.print("FAIL {s}:{s} at {s}: array len expected {d} got {d}\n", .{ file, case_name, path, ea.items.len, if (actual == .array) actual.array.items.len else 999999 });
                return error.ConformanceMismatch;
            }
            for (ea.items, actual.array.items, 0..) |ei, ai, idx| {
                var pbuf: [256]u8 = undefined;
                const sub = std.fmt.bufPrint(&pbuf, "{s}[{d}]", .{ path, idx }) catch path;
                try compareJson(file, case_name, ei, ai, sub);
            }
        },
        .object => |eo| {
            if (actual != .object) {
                std.debug.print("FAIL {s}:{s} at {s}: expected object\n", .{ file, case_name, path });
                return error.ConformanceMismatch;
            }
            const ao = actual.object;
            if (eo.count() != ao.count()) {
                std.debug.print("FAIL {s}:{s} at {s}: object keys expected {d} got {d}\n", .{ file, case_name, path, eo.count(), ao.count() });
                return error.ConformanceMismatch;
            }
            var it = eo.iterator();
            while (it.next()) |kv| {
                const av = ao.get(kv.key_ptr.*) orelse {
                    std.debug.print("FAIL {s}:{s} at {s}: missing key {s}\n", .{ file, case_name, path, kv.key_ptr.* });
                    return error.ConformanceMismatch;
                };
                var pbuf: [256]u8 = undefined;
                const sub = std.fmt.bufPrint(&pbuf, "{s}.{s}", .{ path, kv.key_ptr.* }) catch path;
                try compareJson(file, case_name, kv.value_ptr.*, av, sub);
            }
        },
    }
}

fn asF64(v: std.json.Value) ?f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

fn toJsonValue(ar: Allocator, value: anytype) !std.json.Value {
    const raw = try std.json.Stringify.valueAlloc(ar, value, .{});
    return std.json.parseFromSliceLeaky(std.json.Value, ar, raw, .{ .allocate = .alloc_always });
}

test "fingerprint Codex OAuth uses native Responses input without changing generic requests" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const prompt = "1, 2, 3\n继续";
    for ([_]bool{ true, false }) |codex| {
        const opts = (try fp.request.validateOptions(ar, .{
            .base_url = "https://example.invalid/backend-api/codex/responses",
            .api_key = "test-only",
            .api = "responses",
            .model = "demo",
            .codex_oauth = codex,
            .no_stream = true,
        })).ok;
        const req = (try fp.request.buildRequestAlloc(ar, opts, prompt)).ok;
        try t.expectEqualStrings(opts.base_url, req.url);
        const body = (try std.json.parseFromSliceLeaky(std.json.Value, ar, req.body_json, .{})).object;
        try t.expectEqual(codex, body.get("stream").?.bool);
        try t.expect(!body.get("store").?.bool);
        const msg = body.get("input").?.array.items[0].object;
        try t.expectEqualStrings("user", msg.get("role").?.string);
        if (codex) {
            try t.expect(body.get("instructions").?.string.len > 0);
            const part = msg.get("content").?.array.items[0].object;
            try t.expectEqualStrings("input_text", part.get("type").?.string);
            try t.expectEqualStrings(prompt, part.get("text").?.string);
        } else {
            try t.expect(!body.contains("instructions"));
            try t.expectEqualStrings(prompt, msg.get("content").?.string);
        }
    }
}

test "fingerprint Responses follows the actual payload through a proxy and rejects login pages" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const Handler = struct {
        const numbers = "1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31,32,33,34,35,36,37,38,39,40,41,42,43,44,45,46,47,48,49,50,51,52,53,54,55,56,57,58,59,60,61,62,63,64,65,66,67,68,69,70,71,72,73,74,75,76,77,78,79,80";
        const body = "{\"model\":\"upstream\",\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"" ++ numbers ++ "\"}]}]}";
        const stream = "\xef\xbb\xbf: keep-alive\r\n\r\nevent: response.output_text.delta\r\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"" ++ numbers ++ "\"}\r\n\r\n" ++
            "data: {\"type\":\"response.completed\",\"response\":{\"model\":\"upstream\",\"status\":\"completed\"}}";

        fn handle(_: *anyopaque, req: http.HttpRequest, fd: std.Io.net.Socket.Handle) void {
            const reply = http.LoopbackServer.writeResponse;
            if (std.mem.eql(u8, req.target, "/codex/responses")) return reply(t.allocator, fd, 200, "application/json", stream);
            if (std.mem.eql(u8, req.target, "/json/responses")) return reply(t.allocator, fd, 200, "text/event-stream", "\xef\xbb\xbf" ++ body);
            if (std.mem.eql(u8, req.target, "/empty/responses")) return reply(t.allocator, fd, 200, "text/plain", "");
            if (std.mem.eql(u8, req.target, "/login/responses")) return reply(t.allocator, fd, 200, "text/html", "<html>private-login</html>");
            if (std.mem.eql(u8, req.target, "/bad/responses")) return reply(t.allocator, fd, 200, "text/plain", "data: {broken}\n\n");
            return reply(t.allocator, fd, 400, "application/json", "{\"detail\":\"Missing instructions for sk-private\"}");
        }
    };
    var dummy: u8 = 0;
    var srv = try http.LoopbackServer.start(t.allocator, &dummy, Handler.handle);
    defer srv.stop();

    for ([_][]const u8{ "codex", "json", "empty", "login", "bad", "detail" }, 0..) |path, i| {
        const base = try std.fmt.allocPrint(ar, "http://127.0.0.1:{d}/{s}", .{ srv.port, path });
        const opts = (try fp.request.validateOptions(ar, .{ .base_url = base, .api_key = "sk-private", .model = "test", .api = "responses" })).ok;
        const sample = try fp.sample.requestSampleAlloc(ar, opts, .{ .id = "r", .expected_count = 80, .prompt = "go" }, null, null);
        if (i < 2) {
            try t.expectEqualStrings("complete", sample.state);
            try t.expectEqual(80, sample.count);
            try t.expectEqualStrings("upstream", sample.response_model.?);
            try t.expect(sample.first_byte_ms != null);
        } else {
            try t.expectEqualStrings("failed", sample.state);
            const expected = [_][]const u8{ "empty response", "HTML", "invalid JSON", "HTTP 400: Missing instructions for [REDACTED]" };
            try t.expect(std.mem.indexOf(u8, sample.@"error".?, expected[i - 2]) != null);
            try t.expect(std.mem.indexOf(u8, sample.@"error".?, "private") == null);
        }
    }
}

test "fingerprint: loopback SSE truncation, JSON completion, refusal, and HTTP error" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    const Handler = struct {
        fn handle(_: *anyopaque, req: http.HttpRequest, cfd: std.Io.net.Socket.Handle) void {
            if (std.mem.startsWith(u8, req.target, "/trunc/")) {
                const body =
                    "data: {\"id\":\"chat-1\",\"model\":\"real-gpt\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"1, 2, 3, 4, 5, 6, 7, 8, 9, 10, \"}}]}\n\n" ++
                    "data: {\"id\":\"chat-1\",\"model\":\"real-gpt\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"11, 12, 13, 14, 15, 16, 17, 18, 19, 20, \"}}]}\n\n" ++
                    "data: {\"id\":\"chat-1\",\"model\":\"real-gpt\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36, 37, 38, 39, 40, \"}}]}\n\n" ++
                    "data: {\"id\":\"chat-1\",\"model\":\"real-gpt\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"41, 42, 43, 44, 45, 46, 47, 48, 49, 50, 51, 52, 53, 54, 55, 56, 57, 58, 59, 60, \"}}]}\n\n" ++
                    "data: {\"id\":\"chat-1\",\"model\":\"real-gpt\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"61, 62, 63, 64, 65, 66, 67, 68, 69, 70, 71, 72, 73, 74, 75, 76, 77, 78, 79, 80, 81, 82\"}}]}\n\n" ++
                    "data: {\"id\":\"chat-1\",\"model\":\"real-gpt\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
                    "data: [DONE]\n\n";
                http.LoopbackServer.writeResponse(t.allocator, cfd, 200, "text/event-stream", body);
                return;
            }
            if (std.mem.startsWith(u8, req.target, "/refusal/")) {
                http.LoopbackServer.writeResponse(t.allocator, cfd, 200, "text/event-stream", "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"refusal\"}}\n\n");
                return;
            }
            if (std.mem.startsWith(u8, req.target, "/err401/")) {
                http.LoopbackServer.writeResponse(t.allocator, cfd, 401, "application/json", "{\"error\":{\"message\":\"Bad api key sk-secret\"}}");
                return;
            }
            http.LoopbackServer.writeResponse(t.allocator, cfd, 404, "text/plain", "not found");
        }
    };

    var dummy: u8 = 0;
    var srv = try http.LoopbackServer.start(t.allocator, &dummy, Handler.handle);
    defer srv.stop();

    {
        const base = try std.fmt.allocPrint(ar, "http://127.0.0.1:{d}/trunc", .{srv.port});
        const o = (try fp.request.validateOptions(ar, .{
            .base_url = base,
            .api_key = "sk-secret",
            .model = "test-model",
            .api = "chat_completions",
        })).ok;
        const s = try fp.sample.requestSampleAlloc(ar, o, .{ .id = "c1", .expected_count = 80, .prompt = "go" }, null, null);
        try t.expectEqualStrings("truncated", s.state);
        try t.expectEqual(@as(usize, 80), s.count);
        try t.expectEqualStrings("real-gpt", s.response_model.?);
    }
    {
        const base = try std.fmt.allocPrint(ar, "http://127.0.0.1:{d}/refusal", .{srv.port});
        const o = (try fp.request.validateOptions(ar, .{
            .base_url = base,
            .api_key = "sk-secret",
            .model = "test-model",
            .api = "messages",
        })).ok;
        const s = try fp.sample.requestSampleAlloc(ar, o, .{ .id = "c2", .expected_count = 80, .prompt = "go" }, null, null);
        try t.expectEqualStrings("failed", s.state);
        try t.expectEqualStrings("The model refused the request.", s.@"error".?);
    }
    {
        const base = try std.fmt.allocPrint(ar, "http://127.0.0.1:{d}/err401", .{srv.port});
        const o = (try fp.request.validateOptions(ar, .{
            .base_url = base,
            .api_key = "sk-secret",
            .model = "test-model",
            .api = "responses",
        })).ok;
        const s = try fp.sample.requestSampleAlloc(ar, o, .{ .id = "c3", .expected_count = 80, .prompt = "go" }, null, null);
        try t.expectEqualStrings("failed", s.state);
        try t.expectEqualStrings("HTTP 401: Bad api key [REDACTED]", s.@"error".?);
    }
}

test "fingerprint: upstream Dubias conformance suite (env-gated)" {
    const conf_dir = envPath("KEPHAL_DUBIAS_CONFORMANCE_DIR") orelse return;
    const data_dir = envPath("KEPHAL_DUBIAS_DATA_DIR") orelse return;

    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const io = std.Io.Threaded.global_single_threaded.io();

    // 1. templates.json byte equality
    {
        const ref_tpl = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(ar, &.{ conf_dir, "templates.json" }), ar, .limited(1 << 20));
        try t.expectEqualSlices(u8, ref_tpl, fp.challenge.templates_json);
    }

    // 2. parse.json
    {
        const raw = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(ar, &.{ conf_dir, "parse.json" }), ar, .limited(1 << 20));
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, ar, raw, .{ .allocate = .alloc_always });
        for (parsed.array.items, 0..) |item, i| {
            const text = item.object.get("text").?.string;
            const nums = try fp.features.parseNumbersAlloc(ar, text);
            const actual = try toJsonValue(ar, nums);
            var nbuf: [16]u8 = undefined;
            try compareJson("parse.json", std.fmt.bufPrint(&nbuf, "{d}", .{i}) catch "i", item.object.get("numbers").?, actual, "$");
        }
    }

    // 3. requests.json
    {
        const raw = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(ar, &.{ conf_dir, "requests.json" }), ar, .limited(4 << 20));
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, ar, raw, .{ .allocate = .alloc_always });
        for (parsed.array.items) |item| {
            const name = item.object.get("name").?.string;
            const cfg_o = item.object.get("config").?.object;
            const prompt = item.object.get("prompt").?.string;
            const expected = item.object.get("expected").?;

            var timeout_ms: i64 = 0;
            if (cfg_o.get("timeout")) |tv| {
                if (tv != .null) {
                    const sec = asF64(tv).?;
                    if (sec == 0.0) {
                        timeout_ms = -1;
                    } else {
                        timeout_ms = @intFromFloat(@round(sec * 1000.0));
                    }
                }
            }
            const cfg = fp.types.DetectConfig{
                .base_url = if (cfg_o.get("base_url")) |v| (if (v == .string) v.string else "") else "",
                .api_key = if (cfg_o.get("api_key")) |v| (if (v == .string) v.string else "") else "",
                .model = if (cfg_o.get("model")) |v| (if (v == .string) v.string else "") else "",
                .api = if (cfg_o.get("api")) |v| (if (v == .string) v.string else "") else "",
                .no_stream = if (cfg_o.get("stream")) |v| (if (v == .bool) !v.bool else false) else false,
                .effort = if (cfg_o.get("effort")) |v| (if (v == .string) v.string else "") else "",
                .service_tier = if (cfg_o.get("service_tier")) |v| (if (v == .string) v.string else "") else "",
                .timeout_ms = timeout_ms,
            };

            const actual: std.json.Value = switch (try fp.request.validateOptions(ar, cfg)) {
                .err => |emsg| try toJsonValue(ar, .{ .@"error" = emsg }),
                .ok => |opts| switch (try fp.request.buildRequestAlloc(ar, opts, prompt)) {
                    .err => |emsg| try toJsonValue(ar, .{ .@"error" = emsg }),
                    .ok => |built| blk: {
                        var hdr_obj = std.json.ObjectMap.empty;
                        for (built.headers) |h| try hdr_obj.put(ar, h.name, .{ .string = h.value });
                        const body_val = try std.json.parseFromSliceLeaky(std.json.Value, ar, built.body_json, .{ .allocate = .alloc_always });
                        var out_obj = std.json.ObjectMap.empty;
                        try out_obj.put(ar, "url", .{ .string = built.url });
                        try out_obj.put(ar, "headers", .{ .object = hdr_obj });
                        try out_obj.put(ar, "body", body_val);
                        break :blk std.json.Value{ .object = out_obj };
                    },
                },
            };
            try compareJson("requests.json", name, expected, actual, "$");
        }
    }

    // 4. streams.json
    {
        const raw = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(ar, &.{ conf_dir, "streams.json" }), ar, .limited(4 << 20));
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, ar, raw, .{ .allocate = .alloc_always });
        const cases = parsed.object.get("cases").?.array.items;

        const StreamSrv = struct {
            cases: []const std.json.Value,
            fn handle(ctx_ptr: *anyopaque, req: http.HttpRequest, cfd: std.Io.net.Socket.Handle) void {
                const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
                for (self.cases) |cv| {
                    const name = cv.object.get("name").?.string;
                    var pbuf: [256]u8 = undefined;
                    const prefix = std.fmt.bufPrint(&pbuf, "/{s}/", .{name}) catch continue;
                    if (std.mem.eql(u8, req.method, "POST") and std.mem.startsWith(u8, req.target, prefix)) {
                        const r = cv.object.get("response").?.object;
                        http.LoopbackServer.writeResponse(
                            t.allocator,
                            cfd,
                            @intCast(r.get("status").?.integer),
                            r.get("content_type").?.string,
                            r.get("body").?.string,
                        );
                        return;
                    }
                }
                http.LoopbackServer.writeResponse(t.allocator, cfd, 404, "text/plain", "not found");
            }
        };

        var st_ctx = StreamSrv{ .cases = cases };
        var srv = try http.LoopbackServer.start(t.allocator, &st_ctx, StreamSrv.handle);
        defer srv.stop();

        for (cases) |cv| {
            const co = cv.object;
            const name = co.get("name").?.string;
            const api = co.get("api").?.string;
            const stream = co.get("stream").?.bool;
            const strict = co.get("strict").?.bool;
            const exp_cnt: usize = @intCast(co.get("expected_count").?.integer);
            const expected = co.get("expected").?;

            const base = try std.fmt.allocPrint(ar, "http://127.0.0.1:{d}/{s}", .{ srv.port, name });
            const o = (try fp.request.validateOptions(ar, .{
                .base_url = base,
                .api_key = "test-key",
                .model = "test-model",
                .api = api,
                .no_stream = !stream,
                .strict = strict,
                .timeout_ms = 10_000,
            })).ok;
            var s = try fp.sample.requestSampleAlloc(ar, o, .{ .id = "conformance", .prompt = "conformance", .expected_count = exp_cnt }, null, null);
            if (s.first_byte_ms != null) s.first_byte_ms = 0;
            var actual = try toJsonValue(ar, s);
            _ = actual.object.orderedRemove("expected_count");
            try compareJson("streams.json", name, expected, actual, "$");
        }
    }

    // 5. analyze.json (full 90-model shared_detector.bin + shortlist reranking!)
    {
        const raw = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(ar, &.{ conf_dir, "analyze.json" }), ar, .limited(8 << 20));
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, ar, raw, .{ .allocate = .alloc_always });
        const det = try fp.data.loadFromDir(t.allocator, data_dir);
        defer det.deinit();

        const expected_built = parsed.object.get("data").?.object.get("built_at").?.string;
        try t.expectEqualStrings(expected_built, det.builtAt());

        for (parsed.object.get("cases").?.array.items) |cv| {
            const co = cv.object;
            const name = co.get("name").?.string;
            const strict = co.get("strict").?.bool;
            const outs_v = co.get("outputs").?.array.items;
            const outs = try ar.alloc(fp.types.Output, outs_v.len);
            for (outs_v, 0..) |ov, i| {
                const oo = ov.object;
                const ec_i = oo.get("expected_count").?.integer;
                outs[i] = .{
                    .text = oo.get("text").?.string,
                    .expected_count = if (ec_i > 0) @intCast(ec_i) else 0,
                };
            }
            const actual: std.json.Value = if (fp.analyzeAlloc(ar, det, outs, strict)) |an|
                try toJsonValue(ar, an)
            else |err|
                try toJsonValue(ar, .{ .@"error" = switch (err) {
                    error.InvalidOutputs => "Each input round must contain one to three outputs with text and a positive integer expected_count.",
                    else => "Scoring failed. Check that the reference bank and detector files are valid.",
                } });
            try compareJson("analyze.json", name, co.get("expected").?, actual, "$");
        }
    }
}
