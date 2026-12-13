//! Live MCP probe (`extensions.probe_mcp`) and hook dry run (`extensions.test_hook`).
//! Port of Go internal/extensions/mcp_probe.go and hooks.go TestHookWithManager.
const std = @import("std");
const builtin = @import("builtin");
const ext = @import("ext.zig");
const http = @import("../net/http.zig");
const proc = @import("proc.zig");
const workspace = @import("../workspace/workspace.zig");
const Allocator = std.mem.Allocator;

const protocol_version = "2025-03-26";
const max_tool_names = 40;

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

/// At most `max` bytes, cut on a UTF-8 boundary.
fn safeText(s: []const u8, max: usize) []const u8 {
    const t = trim(s);
    if (t.len <= max) return t;
    var end = max;
    while (end > 0 and (t[end] & 0xC0) == 0x80) end -= 1;
    return t[0..end];
}

// ── MCP probe ───────────────────────────────────────────────────────────────

pub const ProbeResult = struct {
    ok: bool = false,
    server_name: []const u8 = "",
    server_version: []const u8 = "",
    tools_count: usize = 0,
    tools: []const []const u8 = &.{},
    latency_ms: i64 = 0,
    @"error": []const u8 = "",
};

fn nowMs() i64 {
    return std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io()).toMilliseconds();
}

/// The result of one JSON-RPC request: `result` or an error text.
const RpcReply = union(enum) { result: std.json.Value, failure: []const u8 };

fn replyFromLine(a: Allocator, line: []const u8, id: i64) ?RpcReply {
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, line, .{}) catch return null;
    if (v != .object) return null;
    const got = v.object.get("id") orelse return null;
    if (got != .integer or got.integer != id) return null;
    if (v.object.get("result")) |r| return .{ .result = r };
    if (v.object.get("error")) |e| {
        if (e == .object) if (e.object.get("message")) |m| if (m == .string) return .{ .failure = m.string };
        return .{ .failure = std.json.Stringify.valueAlloc(a, e, .{}) catch "MCP error" };
    }
    return null;
}

fn applyInit(a: Allocator, res: *ProbeResult, init: std.json.Value) !void {
    if (init != .object) return;
    const info = init.object.get("serverInfo") orelse return;
    if (info != .object) return;
    if (info.object.get("name")) |n| if (n == .string) {
        res.server_name = try a.dupe(u8, trim(n.string));
    };
    if (info.object.get("version")) |n| if (n == .string) {
        res.server_version = try a.dupe(u8, trim(n.string));
    };
}

fn applyTools(a: Allocator, res: *ProbeResult, list: std.json.Value) !void {
    var names: std.ArrayList([]const u8) = .empty;
    if (list == .object) if (list.object.get("tools")) |tools| if (tools == .array) {
        for (tools.array.items) |t| {
            if (t != .object) continue;
            const n = t.object.get("name") orelse continue;
            if (n == .string and trim(n.string).len > 0) try names.append(a, try a.dupe(u8, trim(n.string)));
        }
    };
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    res.tools_count = names.items.len;
    res.tools = names.items[0..@min(names.items.len, max_tool_names)];
}

/// Reads newline-delimited JSON-RPC from a child stdout with a deadline.
const LineReader = struct {
    io: std.Io,
    file: std.Io.File,
    deadline_ms: i64,
    buf: std.ArrayList(u8) = .empty,

    fn await(self: *LineReader, a: Allocator, id: i64) !RpcReply {
        while (true) {
            const line = try self.nextLine(a);
            if (replyFromLine(a, line, id)) |r| return r;
        }
    }

    fn nextLine(self: *LineReader, a: Allocator) ![]const u8 {
        while (true) {
            if (std.mem.indexOfScalar(u8, self.buf.items, '\n')) |nl| {
                const line = try a.dupe(u8, trim(self.buf.items[0..nl]));
                const rest = self.buf.items.len - (nl + 1);
                std.mem.copyForwards(u8, self.buf.items[0..rest], self.buf.items[nl + 1 ..]);
                self.buf.shrinkRetainingCapacity(rest);
                return line;
            }
            const now = nowMs();
            if (now >= self.deadline_ms) return error.Timeout;
            if (builtin.os.tag != .windows) {
                var fds = [_]std.posix.pollfd{.{ .fd = self.file.handle, .events = std.posix.POLL.IN, .revents = 0 }};
                const n = try std.posix.poll(&fds, @intCast(@min(self.deadline_ms - now, 1000)));
                if (n == 0) continue;
            }
            var chunk: [4096]u8 = undefined;
            const got = self.file.readStreaming(self.io, &.{&chunk}) catch return error.ServerClosed;
            if (got == 0) return error.ServerClosed;
            try self.buf.appendSlice(a, chunk[0..got]);
        }
    }
};

const init_request = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"" ++ protocol_version ++
        "\",\"capabilities\":{},\"clientInfo\":{\"name\":\"kephal-probe\",\"version\":\"0.1.0\"}}}";
const initialized_note = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}";
const tools_request = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\",\"params\":{}}";

fn probeStdio(a: Allocator, cfg: ext.MCPServerConfig, timeout_ms: i64, res: *ProbeResult) !void {
    const cmd = trim(cfg.command);
    if (cmd.len == 0) {
        res.@"error" = "Stdio MCP command is required";
        return;
    }
    var threaded = std.Io.Threaded.init(a, .{ .environ = workspace.processEnviron() });
    defer threaded.deinit();
    const io = threaded.io();
    var env_map = try workspace.processEnviron().createMap(a);
    defer env_map.deinit();
    for (cfg.env) |kv| try env_map.put(kv.key, kv.val);

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(a, cmd);
    try argv.appendSlice(a, cfg.args);
    const cwd = trim(cfg.cwd);
    var child = std.process.spawn(io, .{
        .argv = argv.items,
        .cwd = if (cwd.len > 0) .{ .path = cwd } else .inherit,
        .environ_map = &env_map,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .create_no_window = true,
    }) catch |err| {
        res.@"error" = try std.fmt.allocPrint(a, "Cannot start {s}: {s}", .{ cmd, @errorName(err) });
        return;
    };
    defer child.kill(io);
    const stdin = child.stdin.?;
    var reader: LineReader = .{ .io = io, .file = child.stdout.?, .deadline_ms = nowMs() + timeout_ms };
    defer reader.buf.deinit(a);

    stdin.writeStreamingAll(io, init_request ++ "\n") catch {
        res.@"error" = "MCP server closed stdin";
        return;
    };
    const init = reader.await(a, 1) catch |err| {
        res.@"error" = try std.fmt.allocPrint(a, "MCP initialize failed: {s}", .{@errorName(err)});
        return;
    };
    switch (init) {
        .failure => |msg| {
            res.@"error" = try std.fmt.allocPrint(a, "MCP initialize failed: {s}", .{safeText(msg, 320)});
            return;
        },
        .result => |r| try applyInit(a, res, r),
    }
    res.ok = true;
    stdin.writeStreamingAll(io, initialized_note ++ "\n" ++ tools_request ++ "\n") catch {};
    const list = reader.await(a, 2) catch |err| {
        res.@"error" = try std.fmt.allocPrint(a, "Connected, but tools/list failed: {s}", .{@errorName(err)});
        return;
    };
    switch (list) {
        .failure => |msg| res.@"error" = try std.fmt.allocPrint(a, "Connected, but tools/list failed: {s}", .{safeText(msg, 240)}),
        .result => |r| try applyTools(a, res, r),
    }
}

fn headerValue(raw: []const u8, name: []const u8) []const u8 {
    var it = std.mem.splitSequence(u8, raw, "\r\n");
    while (it.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(trim(line[0..colon]), name)) return trim(line[colon + 1 ..]);
    }
    return "";
}

/// Finds the reply to `id` in a JSON body or a text/event-stream body.
fn replyFromBody(a: Allocator, body: []const u8, id: i64) ?RpcReply {
    if (replyFromLine(a, trim(body), id)) |r| return r;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |line_raw| {
        const line = trim(line_raw);
        if (!std.mem.startsWith(u8, line, "data:")) continue;
        if (replyFromLine(a, trim(line[5..]), id)) |r| return r;
    }
    return null;
}

const HttpSession = struct {
    a: Allocator,
    url: []const u8,
    headers: std.ArrayList(http.HeaderKV) = .empty,
    timeout_ms: u32,
    session_id: []const u8 = "",

    fn post(self: *HttpSession, body: []const u8, id: ?i64) !RpcReply {
        var hs: std.ArrayList(http.HeaderKV) = .empty;
        try hs.appendSlice(self.a, self.headers.items);
        try hs.append(self.a, .{ .name = "Content-Type", .value = "application/json" });
        try hs.append(self.a, .{ .name = "Accept", .value = "application/json, text/event-stream" });
        try hs.append(self.a, .{ .name = "MCP-Protocol-Version", .value = protocol_version });
        if (self.session_id.len > 0) try hs.append(self.a, .{ .name = "Mcp-Session-Id", .value = self.session_id });
        const resp = try http.fetch(self.a, .{
            .method = "POST",
            .url = self.url,
            .headers = hs.items,
            .body = body,
            .timeout_ms = self.timeout_ms,
            .max_body_bytes = 4 << 20,
        });
        const sid = headerValue(resp.headers, "Mcp-Session-Id");
        if (sid.len > 0) self.session_id = sid;
        if (resp.status < 200 or resp.status >= 300) {
            return .{ .failure = try std.fmt.allocPrint(self.a, "HTTP {d}: {s}", .{ resp.status, safeText(resp.body, 200) }) };
        }
        const want = id orelse return .{ .result = .null };
        return replyFromBody(self.a, resp.body, want) orelse .{ .failure = "no JSON-RPC reply in HTTP response" };
    }
};

fn probeHttp(a: Allocator, cfg: ext.MCPServerConfig, timeout_ms: i64, res: *ProbeResult) !void {
    const url = trim(cfg.url);
    if (url.len == 0) {
        res.@"error" = "HTTP MCP URL is required";
        return;
    }
    var s: HttpSession = .{ .a = a, .url = url, .timeout_ms = @intCast(timeout_ms) };
    var has_auth = false;
    for (cfg.headers) |kv| {
        if (trim(kv.key).len == 0) continue;
        if (std.ascii.eqlIgnoreCase(trim(kv.key), "Authorization")) has_auth = true;
        try s.headers.append(a, .{ .name = trim(kv.key), .value = kv.val });
    }
    const env_key = trim(cfg.bearer_token_env);
    if (!has_auth and env_key.len > 0) {
        var env_map = try workspace.processEnviron().createMap(a);
        defer env_map.deinit();
        if (env_map.get(env_key)) |v| {
            const token = trim(v);
            if (token.len > 0) try s.headers.append(a, .{ .name = "Authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{token}) });
        }
    }

    const init = s.post(init_request, 1) catch |err| {
        res.@"error" = try std.fmt.allocPrint(a, "MCP initialize failed: {s}", .{@errorName(err)});
        return;
    };
    switch (init) {
        .failure => |msg| {
            res.@"error" = try std.fmt.allocPrint(a, "MCP initialize failed: {s}", .{safeText(msg, 320)});
            return;
        },
        .result => |r| try applyInit(a, res, r),
    }
    res.ok = true;
    _ = s.post(initialized_note, null) catch {};
    const list = s.post(tools_request, 2) catch |err| {
        res.@"error" = try std.fmt.allocPrint(a, "Connected, but tools/list failed: {s}", .{@errorName(err)});
        return;
    };
    switch (list) {
        .failure => |msg| res.@"error" = try std.fmt.allocPrint(a, "Connected, but tools/list failed: {s}", .{safeText(msg, 240)}),
        .result => |r| try applyTools(a, res, r),
    }
}

/// Runs initialize and tools/list against one MCP server config without an agent CLI.
/// Memory comes from `a`.
pub fn probeMcp(a: Allocator, cfg: ext.MCPServerConfig) !ProbeResult {
    var timeout_ms: i64 = 12_000;
    if (cfg.startup_timeout_sec > 0 and cfg.startup_timeout_sec <= 30) timeout_ms = cfg.startup_timeout_sec * 1000;
    var res: ProbeResult = .{};
    const start = nowMs();
    if (std.mem.eql(u8, cfg.transport, "http")) {
        try probeHttp(a, cfg, timeout_ms, &res);
    } else {
        try probeStdio(a, cfg, timeout_ms, &res);
    }
    res.latency_ms = nowMs() - start;
    return res;
}

/// Params: an MCP server config object (the GUI sends the config itself), or `{"config":{…}}`.
pub fn probeMcpJsonAlloc(out: Allocator, a: Allocator, params_json: []const u8) ![]u8 {
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, params_json, .{}) catch return error.InvalidParams;
    if (v != .object) return error.InvalidParams;
    var o = v.object;
    if (o.get("config")) |c| if (c == .object) {
        o = c.object;
    };
    const cfg = try ext.parseMcpConfigFromObj(a, o, "kephal");
    return std.json.Stringify.valueAlloc(out, try probeMcp(a, cfg), .{});
}

// ── Hook dry run ────────────────────────────────────────────────────────────

pub const HookTestResult = struct {
    ok: bool = false,
    blocked: bool = false,
    exit_code: i32 = 0,
    stdout: []const u8 = "",
    stderr: []const u8 = "",
    latency_ms: i64 = 0,
    @"error": []const u8 = "",
};

pub const HookSpec = struct {
    id: []const u8 = "",
    event: []const u8 = "",
    command: []const u8 = "",
    cwd: []const u8 = "",
    timeout_sec: i64 = 0,
};

/// Runs one shell hook against a synthetic `run_command` payload, the way
/// `kephal hook-shim --runtime codex` runs it: exit 0 allows, exit 2 blocks.
pub fn testHook(a: Allocator, hk: HookSpec, worktree: []const u8) !HookTestResult {
    const command = trim(hk.command);
    if (command.len == 0) return .{ .@"error" = "Hook command is required" };
    var timeout_sec = hk.timeout_sec;
    if (timeout_sec <= 0 or timeout_sec > 15) timeout_sec = 10;
    const event = ext.normalizeHookEvent(hk.event);
    const cwd = if (trim(hk.cwd).len > 0) trim(hk.cwd) else trim(worktree);

    const payload = try std.json.Stringify.valueAlloc(a, .{
        .hook_event_name = event,
        .hookEventName = event,
        .tool_name = "Bash",
        .toolCall = .{ .name = "run_command", .args = .{ .CommandLine = "echo kephal-hook-test" } },
        .cwd = cwd,
        .dry_run = true,
    }, .{});
    const argv: []const []const u8 = if (builtin.os.tag == .windows) &.{ "cmd", "/c", command } else &.{ "/bin/sh", "-c", command };
    const run_cwd = if (cwd.len > 0 and ext.isDirPath(std.Io.Threaded.global_single_threaded.io(), cwd)) cwd else "";

    const start = nowMs();
    const out = proc.run(a, .{
        .argv = argv,
        .cwd = run_cwd,
        .env = &.{
            .{ .key = "KEPHAL_RUNTIME", .val = "codex" },
            .{ .key = "KEPHAL_HOOK_EVENT", .val = event },
            .{ .key = "KEPHAL_HOOK_ID", .val = hk.id },
            .{ .key = "KEPHAL_TOOL_NAME", .val = "Bash" },
            .{ .key = "KEPHAL_CWD", .val = cwd },
            .{ .key = "KEPHAL_PAYLOAD_JSON", .val = payload },
        },
        .stdin = payload,
        .timeout_ms = timeout_sec * 1000,
        .max_output = 64 << 10,
    }) catch |err| return .{
        .exit_code = 1,
        .stderr = try std.fmt.allocPrint(a, "cannot start hook: {s}", .{@errorName(err)}),
        .latency_ms = nowMs() - start,
    };
    var res: HookTestResult = .{
        .ok = out.exit_code == 0 and !out.timed_out,
        .blocked = out.exit_code == 2,
        .exit_code = out.exit_code,
        .stdout = safeText(out.stdout, 600),
        .stderr = safeText(out.stderr, 600),
        .latency_ms = nowMs() - start,
    };
    if (out.timed_out) res.@"error" = try std.fmt.allocPrint(a, "Hook timed out after {d}s", .{timeout_sec});
    return res;
}

/// Params: `{"config":{…hook config…},"worktree":"…"}`.
pub fn testHookJsonAlloc(out: Allocator, a: Allocator, params_json: []const u8) ![]u8 {
    const P = struct { config: HookSpec = .{}, worktree: []const u8 = "", project_path: []const u8 = "" };
    const p = std.json.parseFromSliceLeaky(P, a, params_json, .{ .ignore_unknown_fields = true }) catch return error.InvalidParams;
    const wt = if (trim(p.worktree).len > 0) p.worktree else p.project_path;
    return std.json.Stringify.valueAlloc(out, try testHook(a, p.config, wt), .{});
}
