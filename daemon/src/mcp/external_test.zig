//! Unit tests of the "kephal mcp --external" server (mcp/external.zig). The
//! tests send JSON-RPC lines to Server.handleLine. A mock daemon answers
//! the dag.* methods over the local IPC.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
const ext = @import("external.zig");
const res = @import("../cli/dag_result.zig");

const ta = std.testing.allocator;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

const run_completed =
    \\{"run":{"id":"r1","state":"completed","workflow_id":"w1","workflow_name":"W","created_at":1700000000,"ended_at":1700000005,"updated_at":1700000005},"nodes":[{"node_id":"a","state":"done","attempts":1}],"attempts":[]}
;
const run_running =
    \\{"run":{"id":"r1","state":"running","workflow_id":"w1","created_at":1700000000,"snapshot_json":"{\"nodes\":[{\"id\":\"a\",\"title\":\"Build\"},{\"id\":\"b\"}]}"},"nodes":[{"node_id":"a","state":"done","attempts":1},{"node_id":"b","state":"running","attempts":1}],"attempts":[]}
;

/// A daemon that answers each dag.* method with a canned reply. It serves
/// one connection after the other until stop() and keeps the params of
/// the last dag.run.start.
const MockDaemon = struct {
    dir: []const u8,
    ln: shared.transport.Listener = undefined,
    thread: std.Thread = undefined,
    stopping: std.atomic.Value(bool) = .init(false),
    mu: std.Io.Mutex = .init,
    start_params: std.ArrayList(u8) = .empty,
    starts: usize = 0,
    /// When set, dag.run.start of kind "flow" fails with NotFound.
    flow_not_found: bool = false,
    /// The reply of dag.trust.list.
    trust_list: []const u8 = "{\"packages\":[]}",
    /// The reply of dag.run.get and dag.run.wait.
    run_reply: []const u8 = run_completed,

    fn start(m: *MockDaemon) !void {
        m.ln = try shared.transport.Listener.bind(ta, m.dir);
        m.thread = try std.Thread.spawn(.{}, serve, .{m});
    }

    fn stop(m: *MockDaemon) void {
        m.stopping.store(true, .release);
        // Unblock accept with one empty connection.
        if (shared.transport.V2Client.connect(ta, m.dir)) |c| {
            var cl = c;
            cl.close();
        } else |_| {}
        m.thread.join();
        m.ln.close();
        m.start_params.deinit(ta);
    }

    fn lastStart(m: *MockDaemon) []const u8 {
        return m.start_params.items;
    }

    fn serve(m: *MockDaemon) void {
        while (!m.stopping.load(.acquire)) {
            var conn = m.ln.accept() catch return;
            defer conn.close(ta);
            const sniff = conn.sniffPrefix() catch continue;
            if (sniff.version != .v2) continue;
            var prefix: ?[4]u8 = sniff.first4;
            while (true) {
                const f = conn.readV2FrameWithPrefix(ta, prefix) catch break;
                prefix = null;
                const req = shared.frame.V2Request.decode(f.body) catch break;
                m.answer(&conn, f.header.stream_id, req) catch break;
            }
        }
    }

    fn answer(m: *MockDaemon, conn: *shared.transport.Conn, sid: u32, req: shared.frame.V2Request) !void {
        const eql = std.mem.eql;
        var body: []const u8 = "{}";
        var failed: ?[]const u8 = null;
        if (eql(u8, req.method, "dag.catalog")) {
            body = "{\"workflows\":[{\"id\":\"w1\",\"name\":\"Deploy app\"}],\"nodes\":[{\"id\":\"lint\",\"name\":\"Lint\",\"description\":\"Run the linter\\nsecond line\",\"builtin\":true}]}";
        } else if (eql(u8, req.method, "dag.trust.list")) {
            body = m.trust_list;
        } else if (eql(u8, req.method, "dag.run.start")) {
            m.mu.lockUncancelable(io());
            defer m.mu.unlock(io());
            m.starts += 1;
            m.start_params.clearRetainingCapacity();
            try m.start_params.appendSlice(ta, req.params);
            if (m.flow_not_found and std.mem.indexOf(u8, req.params, "\"kind\":\"flow\"") != null) failed = "NotFound";
            body = run_running;
        } else if (eql(u8, req.method, "dag.run.get") or eql(u8, req.method, "dag.run.wait")) {
            body = m.run_reply;
        } else if (eql(u8, req.method, "dag.run.resolve")) {
            body = run_running;
        } else if (eql(u8, req.method, "dag.run.cancel")) {
            body = "{\"run\":{\"id\":\"r1\",\"state\":\"cancelled\",\"created_at\":1700000000}}";
        } else {
            failed = "MethodNotFound";
        }
        if (failed) |code| {
            const err_body = try (shared.frame.V2Error{ .code = code, .message = code }).encodeAlloc(ta);
            defer ta.free(err_body);
            return conn.writeV2Frame(ta, .{ .kind = .res_err, .codec = .json, .stream_id = sid, .body_len = @intCast(err_body.len) }, err_body);
        }
        try conn.writeV2Frame(ta, .{ .kind = .res_ok, .codec = .json, .stream_id = sid, .body_len = @intCast(body.len) }, body);
    }
};

/// A server with a mock daemon on a private data dir.
const Fixture = struct {
    daemon: MockDaemon,
    server: ext.Server,

    fn init(f: *Fixture, dir: []const u8, opts: ext.Options) !void {
        f.daemon = .{ .dir = dir };
        try f.daemon.start();
        var o = opts;
        o.data_dir = dir;
        f.server = ext.Server.init(ta, o);
    }

    fn deinit(f: *Fixture) void {
        f.server.deinit();
        f.daemon.stop();
    }

    /// Sends one line and returns the reply (caller frees).
    fn send(f: *Fixture, line: []const u8) ![]u8 {
        return (try f.server.handleLine(line)) orelse error.NoReply;
    }
};

fn expectHas(hay: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, hay, needle) == null) {
        std.debug.print("expected to find\n  {s}\nin\n  {s}\n", .{ needle, hay });
        return error.TestExpectedSubstring;
    }
}

fn testDir(comptime name: []const u8) []const u8 {
    return @import("../test_tmp.zig").path(name);
}

test "external mcp: initialize, ping, unknown method, notification, parse error" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init(testDir("mcp-ext-init"), .{ .data_dir = "" });
    defer f.deinit();

    const init_resp = try f.send(
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","clientInfo":{"name":"claude-code","version":"2"},"capabilities":{}}}
    );
    defer ta.free(init_resp);
    try expectHas(init_resp, "\"protocolVersion\":\"2025-03-26\"");
    try expectHas(init_resp, "\"name\":\"kephal-dag\"");
    try expectHas(init_resp, "\"io.modelcontextprotocol/tasks\":{}");
    try expectHas(init_resp, "Kephal headless DAG workflow orchestration tools:");
    try std.testing.expectEqualStrings("claude-code", f.server.client_name);
    try std.testing.expect(!f.server.client_tasks);

    // An unknown protocol version gets the latest one.
    const v_resp = try f.send(
        \\{"jsonrpc":"2.0","id":"x","method":"initialize","params":{"protocolVersion":"1999-01-01"}}
    );
    defer ta.free(v_resp);
    try expectHas(v_resp, "\"id\":\"x\"");
    try expectHas(v_resp, "\"protocolVersion\":\"" ++ ext.latest_protocol ++ "\"");

    const ping = try f.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}");
    defer ta.free(ping);
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{}}", ping);

    const unknown = try f.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"resources/list\"}");
    defer ta.free(unknown);
    try expectHas(unknown, "\"code\":-32601");

    try std.testing.expectEqual(@as(?[]u8, null), try f.server.handleLine("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}"));
    try std.testing.expectEqual(@as(?[]u8, null), try f.server.handleLine("   "));

    const bad = try f.send("{not json");
    defer ta.free(bad);
    try expectHas(bad, "\"code\":-32700");
}

test "external mcp: tools/list has the six Go tools with their schemas" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init(testDir("mcp-ext-list"), .{ .data_dir = "" });
    defer f.deinit();

    const list = try f.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}");
    defer ta.free(list);
    var last: usize = 0;
    // Sorted by name, like the Go SDK.
    for ([_][]const u8{ "flow_cancel", "flow_list", "flow_resolve", "flow_run", "flow_status", "flow_wait" }) |name| {
        const needle = try std.fmt.allocPrint(ta, "\"name\":\"{s}\"", .{name});
        defer ta.free(needle);
        const at = std.mem.indexOf(u8, list, needle) orelse return error.ToolMissing;
        try std.testing.expect(at >= last);
        last = at;
    }
    try expectHas(list, "\"required\":[\"id\",\"goal\"]");
    try expectHas(list, "\"props\":{\"type\":\"object\",\"additionalProperties\":{\"type\":\"string\"}");
    try expectHas(list, "\"wait_timeout_sec\":{\"type\":\"integer\"");
    try expectHas(list, "\"required\":[\"run_id\",\"port\"]");
    try expectHas(list, "\"annotations\":{\"readOnlyHint\":true}");
    try expectHas(list, "Start a DAG workflow or single node plugin and immediately return status=\\\"started\\\" with run_id.");
}

test "external mcp: flow_run starts the run as caller mcp and returns the started text" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init(testDir("mcp-ext-run"), .{ .data_dir = "", .cwd = "/tmp", .caller_pane_id = " p7 ", .caller_thread_id = "t9" });
    defer f.deinit();

    const r = try f.send(
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"flow_run","arguments":{"id":"w1","goal":"ship it","props":{"env":"prod"}},"_meta":{"io.modelcontextprotocol/clientInfo":{"name":"Codex CLI"}}}}
    );
    defer ta.free(r);
    try expectHas(r, "\"text\":\"status: started\\nrun_id: r1\\n\"");
    const p = f.daemon.lastStart();
    try expectHas(p, "\"kind\":\"flow\"");
    try expectHas(p, "\"target\":\"w1\"");
    try expectHas(p, "\"goal\":\"ship it\"");
    try expectHas(p, "\"props\":{\"env\":\"prod\"}");
    try expectHas(p, "\"cwd\":\"/tmp\"");
    try expectHas(p, "\"caller_kind\":\"mcp\"");
    try expectHas(p, "\"caller_pane_id\":\"p7\"");
    try expectHas(p, "\"caller_thread_id\":\"t9\"");
    try expectHas(p, "\"lead_agent\":\"codex\"");
}

test "external mcp: a node id runs as a node after the flow start says not found" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init(testDir("mcp-ext-node"), .{ .data_dir = "", .cwd = "/tmp" });
    defer f.deinit();
    f.daemon.flow_not_found = true;

    // "lint" is a catalog node: the catalog picks kind node at once.
    const r = try f.send(
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"flow_run","arguments":{"id":"lint","goal":"g"}}}
    );
    defer ta.free(r);
    try expectHas(r, "status: started");
    try expectHas(f.daemon.lastStart(), "\"kind\":\"node\"");
    try std.testing.expectEqual(@as(usize, 1), f.daemon.starts);

    // An unknown id starts as a flow, then once more as a node.
    const r2 = try f.send(
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"flow_run","arguments":{"id":"other","goal":"g"}}}
    );
    defer ta.free(r2);
    try expectHas(r2, "status: started");
    try std.testing.expectEqual(@as(usize, 3), f.daemon.starts);
    try expectHas(f.daemon.lastStart(), "\"kind\":\"node\"");
}

test "external mcp: argument errors" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init(testDir("mcp-ext-args"), .{ .data_dir = "" });
    defer f.deinit();

    // Schema check: a missing required property is a JSON-RPC error.
    const missing = try f.send(
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"flow_run","arguments":{"goal":"g"}}}
    );
    defer ta.free(missing);
    try expectHas(missing, "\"code\":-32602");
    try expectHas(missing, "missing property");

    // A blank id passes the schema and fails in the handler: a tool error.
    const blank = try f.send(
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"flow_run","arguments":{"id":" ","goal":"g"}}}
    );
    defer ta.free(blank);
    try expectHas(blank, "\"text\":\"id is required\"");
    try expectHas(blank, "\"isError\":true");

    const extra = try f.send(
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"flow_status","arguments":{"run_id":"r1","bogus":1}}}
    );
    defer ta.free(extra);
    try expectHas(extra, "unexpected additional property");

    const unknown = try f.send(
        \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"nope","arguments":{}}}
    );
    defer ta.free(unknown);
    try expectHas(unknown, "\"code\":-32602");
    try expectHas(unknown, "unknown tool");
}

test "external mcp: flow_list, flow_status, flow_wait, flow_resolve and flow_cancel" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init(testDir("mcp-ext-tools"), .{ .data_dir = "", .cwd = "/tmp" });
    defer f.deinit();

    const list = try f.send(
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"flow_list","arguments":{}}}
    );
    defer ta.free(list);
    try expectHas(list, "Flows:\\n- w1 (catalog): Deploy app\\nNodes:\\n- lint (builtin): Run the linter\\n");

    const status = try f.send(
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"flow_status","arguments":{"run_id":"r1"}}}
    );
    defer ta.free(status);
    try expectHas(status, "status: completed\\nrun_id: r1\\n");

    const wait = try f.send(
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"flow_wait","arguments":{"run_id":"r1","wait_timeout_sec":5},"_meta":{"progressToken":"tok"}}}
    );
    defer ta.free(wait);
    try expectHas(wait, "status: completed");
    try std.testing.expect(std.mem.indexOf(u8, wait, "isError") == null);

    const resolve = try f.send(
        \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"flow_resolve","arguments":{"run_id":"r1","port":"yes"}}}
    );
    defer ta.free(resolve);
    try expectHas(resolve, "status: started\\nrun_id: r1\\n");

    const cancel = try f.send(
        \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"flow_cancel","arguments":{"run_id":"r1","reason":"stop"}}}
    );
    defer ta.free(cancel);
    try expectHas(cancel, "status: cancelled\\nrun_id: r1\\n");
}

test "external mcp: flow_wait sends progress and returns the state at the deadline" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init(testDir("mcp-ext-wait"), .{ .data_dir = "", .progress_interval_ms = 50 });
    defer f.deinit();
    f.daemon.run_reply = run_running;

    var out: std.Io.Writer.Allocating = .init(ta);
    defer out.deinit();
    var sink: ext.Sink = .{ .w = &out.writer };
    f.server.sink = &sink;

    const wait = try f.send(
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"flow_wait","arguments":{"run_id":"r1","wait_timeout_sec":1},"_meta":{"progressToken":7}}}
    );
    defer ta.free(wait);
    try expectHas(wait, "status: running");
    try expectHas(out.written(), "\"method\":\"notifications/progress\",\"params\":{\"progressToken\":7");
    try expectHas(out.written(), "\"progress\":50,\"total\":100");
    try expectHas(out.written(), "b b \u{b7} 50%");
}

test "external mcp: tasks extension returns task handles and tasks/get reads the run" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init(testDir("mcp-ext-tasks"), .{ .data_dir = "" });
    defer f.deinit();

    const init_resp = try f.send(
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{"extensions":{"io.modelcontextprotocol/tasks":{}}}}}
    );
    defer ta.free(init_resp);
    try std.testing.expect(f.server.client_tasks);

    const run = try f.send(
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"flow_run","arguments":{"id":"w1","goal":"g"}}}
    );
    defer ta.free(run);
    try expectHas(run, "\"resultType\":\"task\",\"taskId\":\"r1:1\",\"status\":\"working\"");
    try expectHas(run, "\"createdAt\":\"2023-11-14T22:13:20Z\"");
    try expectHas(run, "\"pollIntervalMs\":5000");

    const get = try f.send(
        \\{"jsonrpc":"2.0","id":3,"method":"tasks/get","params":{"taskId":"r1:1"}}
    );
    defer ta.free(get);
    try expectHas(get, "\"resultType\":\"complete\",\"taskId\":\"r1:1\",\"status\":\"completed\"");
    try expectHas(get, "status: completed");

    const bad = try f.send(
        \\{"jsonrpc":"2.0","id":4,"method":"tasks/get","params":{"taskId":"r1"}}
    );
    defer ta.free(bad);
    try expectHas(bad, "invalid taskId");

    const upd = try f.send(
        \\{"jsonrpc":"2.0","id":5,"method":"tasks/update","params":{"taskId":"r1:1","inputResponses":{"a":1}}}
    );
    defer ta.free(upd);
    try expectHas(upd, "task is not waiting for input_required elicitation");

    const cancel = try f.send(
        \\{"jsonrpc":"2.0","id":6,"method":"tasks/cancel","params":{"taskId":"r1:2"}}
    );
    defer ta.free(cancel);
    try expectHas(cancel, "\"taskId\":\"r1:2\",\"status\":\"cancelled\"");

    // Per-call _meta without the extension wins over initialize.
    const plain = try f.send(
        \\{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"flow_run","arguments":{"id":"w1","goal":"g"},"_meta":{"io.modelcontextprotocol/clientCapabilities":{"extensions":{}}}}}
    );
    defer ta.free(plain);
    try expectHas(plain, "status: started");
}

test "external mcp: dynamic tools for trusted packages with mcp_tool: true" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io(), ".", ta);
    defer ta.free(root);
    try tmp.dir.createDirPath(io(), ".kephal/flows/deploy");
    try tmp.dir.writeFile(io(), .{ .sub_path = ".kephal/flows/deploy/flow.json", .data =
        \\{"id":"deploy","name":"Deploy","properties":[{"name":"env","type":"string","default":"dev","label":"Target env"},{"name":"count","type":"number","default":"3"},{"name":"goal","type":"string"}]}
    });
    try tmp.dir.writeFile(io(), .{ .sub_path = ".kephal/flows/deploy/FLOW.md", .data = "---\nmcp_tool: \"true\"\n---\n# Deploy\n\nShip the app\nto prod.\n\nMore text.\n" });
    try tmp.dir.createDirPath(io(), ".kephal/flows/quiet");
    try tmp.dir.writeFile(io(), .{ .sub_path = ".kephal/flows/quiet/flow.json", .data = "{\"id\":\"quiet\"}" });

    const trust = try std.fmt.allocPrint(ta, "{{\"packages\":[{{\"path\":\"{s}/.kephal/flows/deploy/flow.json\",\"kind\":\"flow\",\"id\":\"deploy\",\"state\":\"trusted\"}},{{\"path\":\"{s}/.kephal/flows/quiet/flow.json\",\"kind\":\"flow\",\"id\":\"quiet\",\"state\":\"trusted\"}},{{\"path\":\"{s}/x/flow.json\",\"kind\":\"flow\",\"id\":\"x\",\"state\":\"untrusted\"}}]}}", .{ root, root, root });
    defer ta.free(trust);

    var f: Fixture = undefined;
    try f.init(testDir("mcp-ext-dyn"), .{ .data_dir = "", .cwd = root });
    defer f.deinit();
    f.daemon.trust_list = trust;
    f.server.loadDynamicTools();
    try std.testing.expectEqual(@as(usize, 1), f.server.dynamic.items.len);

    const list = try f.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}");
    defer ta.free(list);
    try expectHas(list, "\"name\":\"flow_deploy\",\"description\":\"Ship the app to prod.\"");
    try expectHas(list, "\"count\":{\"default\":3,\"description\":\"count\",\"type\":\"number\"}");
    try expectHas(list, "\"env\":{\"default\":\"dev\",\"description\":\"Target env\",\"type\":\"string\"}");
    try expectHas(list, "\"required\":[\"goal\"],\"type\":\"object\"");
    try std.testing.expect(std.mem.indexOf(u8, list, "flow_quiet") == null);

    const call = try f.send(
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"flow_deploy","arguments":{"goal":"go","env":"prod","count":2,"other":"x","props":{"extra":"y"}}}}
    );
    defer ta.free(call);
    try expectHas(call, "status: started\\nrun_id: r1\\n");
    const p = f.daemon.lastStart();
    try expectHas(p, "\"kind\":\"flow\"");
    try expectHas(p, "/.kephal/flows/deploy/flow.json\"");
    try expectHas(p, "\"env\":\"prod\"");
    try expectHas(p, "\"count\":\"2\"");
    try expectHas(p, "\"extra\":\"y\"");
    try std.testing.expect(std.mem.indexOf(u8, p, "\"other\"") == null);

    const bad = try f.send(
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"flow_deploy","arguments":[1]}}
    );
    defer ta.free(bad);
    try expectHas(bad, "invalid tool arguments");
    try expectHas(bad, "\"isError\":true");
}

test "external mcp: helpers follow Go" {
    try std.testing.expectEqualStrings("claude", ext.callerAgentOf("Claude Code"));
    try std.testing.expectEqualStrings("codex", ext.callerAgentOf("codex-mcp-client"));
    try std.testing.expectEqualStrings("agy", ext.callerAgentOf("Antigravity"));
    try std.testing.expectEqualStrings("agy", ext.callerAgentOf("agy"));
    try std.testing.expectEqualStrings("pi", ext.callerAgentOf("pi-coding-agent"));
    try std.testing.expectEqualStrings("dim", ext.callerAgentOf("DIM"));
    try std.testing.expectEqualStrings("Cursor", ext.callerAgentOf(" Cursor "));
    try std.testing.expectEqualStrings("", ext.callerAgentOf(""));

    const t = try ext.splitTaskId(" run:a:3 ");
    try std.testing.expectEqualStrings("run:a", t.run_id);
    try std.testing.expectEqual(@as(i64, 3), t.seq);
    try std.testing.expectError(error.NoSeparator, ext.splitTaskId("r1"));
    try std.testing.expectError(error.NoSeparator, ext.splitTaskId("r1:"));
    try std.testing.expectError(error.BadSeq, ext.splitTaskId("r1:0"));
    try std.testing.expectError(error.BadSeq, ext.splitTaskId("r1:x"));

    try std.testing.expect(ext.validDynamicName("flow_a-B9"));
    try std.testing.expect(!ext.validDynamicName("flow a"));
    try std.testing.expect(!ext.validDynamicName("xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"));

    var arena = std.heap.ArenaAllocator.init(ta);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("abc", try ext.truncateRunes(a, " abc ", 5));
    try std.testing.expectEqualStrings("ab...", try ext.truncateRunes(a, "abcdef", 5));
    try std.testing.expectEqualStrings("\u{e9}\u{e9}...", try ext.truncateRunes(a, "\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}", 5));
    try std.testing.expectEqualStrings("abc", try ext.truncateRunes(a, "abcdef", 3));

    const c = try ext.parseContract(a, "---\r\nname: x\r\nmcp_tool: 'TRUE'\r\n---\r\n\x60\x60\x60\ncode\n\x60\x60\x60\n# Title\nFirst line\nsecond\n\nNext");
    try std.testing.expect(c.mcp_tool);
    try std.testing.expectEqualStrings("First line second", c.summary);
    const plain = try ext.parseContract(a, "Just text.\n");
    try std.testing.expect(!plain.mcp_tool);
    try std.testing.expectEqualStrings("Just text.", plain.summary);

    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try ext.writeTimestamp(&w, 1700000000, 0);
    try std.testing.expectEqualStrings("\"2023-11-14T22:13:20Z\"", w.buffered());

    const snap = try res.parseSnapshot(a, run_running);
    const p = try ext.summarizeProgress(a, snap);
    try std.testing.expectEqual(@as(i64, 50), p.pct);
    try std.testing.expectEqualStrings("b b \u{b7} 50%", p.msg);
}
