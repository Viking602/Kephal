//! DAG engine tests through the real dispatch entry (Daemon.dispatchRpc ->
//! Subsystems.route -> core/rpc/dag.zig), with real shell processes and a
//! real SQLite store on disk.
const std = @import("std");
const builtin = @import("builtin");
const actor = @import("../core/actor.zig");
const router = @import("../core/router.zig");
const engine = @import("engine.zig");
const dagstore = @import("../store/dag.zig");

const a = std.testing.allocator;

/// Gate notices of the test engine (no desktop popups in tests).
var gate_notices: usize = 0;
var last_gate_buf: [64]u8 = undefined;
var last_gate_len: usize = 0;

fn recordGate(_: *engine.Engine, gate: engine.GateNotice) void {
    gate_notices += 1;
    last_gate_len = @min(gate.run_id.len, last_gate_buf.len);
    @memcpy(last_gate_buf[0..last_gate_len], gate.run_id[0..last_gate_len]);
}

/// One shell step in the shell of the platform: POSIX sh, or PowerShell on
/// Windows (engine.zig shellArgv). Both strings are JSON string content.
fn sh(comptime posix: []const u8, comptime ps: []const u8) []const u8 {
    return if (builtin.os.tag == .windows) ps else posix;
}

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

const Env = struct {
    d: *actor.Daemon,
    subs: *router.Subsystems,

    fn open(dir: []const u8) !Env {
        const d = try actor.Daemon.init(a, dir, "test", "release:1:2", "/tmp/kephal-zig");
        errdefer d.deinit();
        const subs = try router.Subsystems.init(a, "test", dir, "", &d.store);
        subs.dag.notify_fn = recordGate;
        subs.attach(d);
        return .{ .d = d, .subs = subs };
    }

    fn close(e: Env) void {
        e.subs.deinit();
        e.d.deinit();
    }

    fn call(e: Env, method: []const u8, params: []const u8) ![]u8 {
        const res = try e.d.dispatchRpc(method, "", params, false);
        defer res.deinit(e.d.allocator);
        return a.dupe(u8, res.body);
    }

    fn callf(e: Env, method: []const u8, comptime fmt: []const u8, args: anytype) ![]u8 {
        const params = try std.fmt.allocPrint(a, fmt, args);
        defer a.free(params);
        return e.call(method, params);
    }

    fn saveWorkflow(e: Env, json: []const u8) !void {
        a.free(try e.call("dag.workflow.save", json));
    }

    fn start(e: Env, wf: []const u8) !Snap {
        return Snap.parse(try e.callf("dag.run.start", "{{\"target\":\"{s}\",\"kind\":\"flow\"}}", .{wf}));
    }

    fn wait(e: Env, run_id: []const u8, secs: i64) !Snap {
        return Snap.parse(try e.callf("dag.run.wait", "{{\"run_id\":\"{s}\",\"timeout_seconds\":{d}}}", .{ run_id, secs }));
    }

    fn get(e: Env, run_id: []const u8) !Snap {
        return Snap.parse(try e.callf("dag.run.get", "{{\"run_id\":\"{s}\"}}", .{run_id}));
    }
};

/// The fields the GUI reads from DAGRunSnapshot (gui/src/app/protocol.zig:1967).
const Snap = struct {
    raw: []u8,
    parsed: std.json.Parsed(Shape),

    const Shape = struct {
        run: struct {
            id: []const u8 = "",
            state: []const u8 = "",
            summary: []const u8 = "",
            run_dir: []const u8 = "",
            @"error": []const u8 = "",
            created_at: i64 = 0,
            ended_at: ?i64 = null,
        } = .{},
        nodes: ?[]const struct {
            node_id: []const u8 = "",
            state: []const u8 = "",
            attempts: i64 = 0,
            last_summary: []const u8 = "",
            last_ports_json: []const u8 = "",
        } = null,
        attempts: ?[]const struct { node_id: []const u8 = "", state: []const u8 = "", attempt: i64 = 0, thread_id: []const u8 = "", run_id: []const u8 = "" } = null,
    };

    fn parse(raw: []u8) !Snap {
        errdefer a.free(raw);
        return .{ .raw = raw, .parsed = try std.json.parseFromSlice(Shape, a, raw, .{ .ignore_unknown_fields = true }) };
    }
    fn deinit(s: Snap) void {
        s.parsed.deinit();
        a.free(s.raw);
    }
    fn run(s: Snap) @TypeOf(s.parsed.value.run) {
        return s.parsed.value.run;
    }
    fn node(s: Snap, id: []const u8) @typeInfo(@TypeOf(s.parsed.value.nodes.?)).pointer.child {
        for (s.parsed.value.nodes.?) |n| if (std.mem.eql(u8, n.node_id, id)) return n;
        @panic("node not in snapshot");
    }
};

fn tmpRoot(tmp: *std.testing.TmpDir) ![:0]u8 {
    return tmp.dir.realPathFileAlloc(io(), ".", a);
}

fn waitForFile(path: []const u8) !void {
    var i: usize = 0;
    while (i < 200) : (i += 1) {
        if (std.Io.Dir.cwd().access(io(), path, .{})) |_| return else |_| {}
        io().sleep(.fromMilliseconds(25), .awake) catch {};
    }
    return error.Timeout;
}

test "dag: 3-node shell workflow with dependencies runs to completion" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(&tmp);
    defer a.free(root);
    const e = try Env.open(root);
    defer e.close();
    try e.saveWorkflow("{\"id\":\"chain\",\"name\":\"Chain\",\"nodes\":[" ++
        "{\"id\":\"a\",\"kind\":\"shell\",\"prompt\":\"" ++ comptime sh("echo one > f.txt", "Set-Content -Path f.txt -Value one") ++ "\",\"outputs\":[\"next\"]}," ++
        "{\"id\":\"b\",\"kind\":\"shell\",\"prompt\":\"" ++ sh("cat f.txt >/dev/null && echo two >> f.txt", "Get-Content f.txt | Out-Null; Add-Content -Path f.txt -Value two") ++ "\",\"outputs\":[\"next\"]}," ++
        "{\"id\":\"c\",\"kind\":\"shell\",\"prompt\":\"cat f.txt\",\"outputs\":[\"next\"]}]," ++
        "\"edges\":[{\"from\":\"a\",\"fromPort\":\"next\",\"to\":\"b\"},{\"from\":\"b\",\"fromPort\":\"next\",\"to\":\"c\"}]}");
    const s0 = try e.start("chain");
    defer s0.deinit();
    const s = try e.wait(s0.run().id, 30);
    defer s.deinit();
    try std.testing.expectEqualStrings("completed", s.run().state);
    for ([_][]const u8{ "a", "b", "c" }) |id| try std.testing.expectEqualStrings("done", s.node(id).state);
    try std.testing.expectEqualStrings("one\ntwo", s.node("c").last_summary);
    try std.testing.expectEqualStrings("[\"next\"]", s.node("c").last_ports_json);
    try std.testing.expect(s.run().ended_at != null);
    // The list and the studio see the run and the workflow.
    const list = try e.call("dag.run.list", "{\"limit\":5}");
    defer a.free(list);
    try std.testing.expect(std.mem.indexOf(u8, list, s0.run().id) != null);
    const studio = try e.call("dag.studio.get", "{\"template_id\":\"chain\"}");
    defer a.free(studio);
    try std.testing.expect(std.mem.indexOf(u8, studio, "\"workflows\":[{\"id\":\"chain\",\"name\":\"Chain\",\"builtin\":false}]") != null);
}

test "dag: CLI-facing daemon behavior: human wait, node log, isolation, trust, props, cancel reason" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(&tmp);
    defer a.free(root);
    const e = try Env.open(root);
    defer e.close();

    // Run props override node prop_values; shell nodes see them and the depth.
    try e.saveWorkflow("{\"id\":\"props\",\"nodes\":[{\"id\":\"a\",\"kind\":\"shell\",\"prompt\":\"" ++
        comptime sh("echo \\\"$KEPHAL_NODE_PROPS_JSON depth=$KEPHAL_DAG_DEPTH\\\"", "Write-Output \\\"$env:KEPHAL_NODE_PROPS_JSON depth=$env:KEPHAL_DAG_DEPTH\\\"") ++
            "\",\"prop_values\":{\"k\":\"node\",\"n\":\"1\"},\"outputs\":[\"next\"]}]}");
    const s0 = try Snap.parse(try e.callf("dag.run.start", "{{\"target\":\"props\",\"props\":{{\"k\":\"run\"}},\"depth\":2}}", .{}));
    defer s0.deinit();
    const s1 = try e.wait(s0.run().id, 30);
    defer s1.deinit();
    try std.testing.expectEqualStrings("completed", s1.run().state);
    const log = try e.callf("dag.run.log", "{{\"run_id\":\"{s}\"}}", .{s0.run().id});
    defer a.free(log);
    try std.testing.expect(std.mem.indexOf(u8, log, "\\\"k\\\":\\\"run\\\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, log, "\\\"n\\\":\\\"1\\\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, log, "depth=2") != null);
    try std.testing.expect(std.mem.indexOf(u8, log, "\"exec\":\"shell\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, log, "\"done\":true") != null);
    try std.testing.expectError(error.NestingTooDeep, e.callf("dag.run.start", "{{\"target\":\"props\",\"depth\":5}}", .{}));

    // --require-isolation (Go dagIsolation): only a node that declares deny or
    // container isolation that no backend enforces refuses the run.
    try e.saveWorkflow(
        \\{"id":"boxed","nodes":[{"id":"x","kind":"shell","prompt":"echo x","outputs":["next"],"sandbox_cfg":{"mode":"container"}}]}
    );
    try std.testing.expectError(error.IsolationUnavailable, e.callf("dag.run.start", "{{\"target\":\"boxed\",\"require_isolation\":true}}", .{}));
    {
        const ok = try Snap.parse(try e.callf("dag.run.start", "{{\"target\":\"props\",\"require_isolation\":true}}", .{}));
        defer ok.deinit();
        const done = try e.wait(ok.run().id, 30);
        defer done.deinit();
        try std.testing.expectEqualStrings("completed", done.run().state);
    }

    // A run that stores human_timeout_sec=1 at start: a wait without the param
    // honors it and ends at the gate; a wait that runs out reports timed_out.
    try e.saveWorkflow(
        \\{"id":"gate1","nodes":[{"id":"g","kind":"human_gate","outputs":["approved","rejected"]}]}
    );
    const h0 = try Snap.parse(try e.callf("dag.run.start", "{{\"target\":\"gate1\",\"human_timeout_sec\":1}}", .{}));
    defer h0.deinit();
    const ht0 = std.Io.Clock.awake.now(io()).toMilliseconds();
    const h1 = try e.callf("dag.run.wait", "{{\"run_id\":\"{s}\",\"timeout_seconds\":20}}", .{h0.run().id});
    defer a.free(h1);
    try std.testing.expect(std.mem.indexOf(u8, h1, "\"state\":\"waiting_human\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, h1, "timed_out") == null);
    try std.testing.expect(std.Io.Clock.awake.now(io()).toMilliseconds() - ht0 < 5000);
    // Default storage is 300 s: a 1 s wait at the gate runs out and says so.
    const d0 = try e.start("gate1");
    defer d0.deinit();
    const d1 = try e.callf("dag.run.wait", "{{\"run_id\":\"{s}\",\"timeout_seconds\":1}}", .{d0.run().id});
    defer a.free(d1);
    try std.testing.expect(std.mem.indexOf(u8, d1, "\"timed_out\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, d1, "\"human_timeout_sec\":300") != null);
    a.free(try e.callf("dag.run.cancel", "{{\"run_id\":\"{s}\"}}", .{h0.run().id}));
    a.free(try e.callf("dag.run.cancel", "{{\"run_id\":\"{s}\"}}", .{d0.run().id}));

    // A human gate: the wait goes on until the gate waited human_timeout_sec.
    try e.saveWorkflow(
        \\{"id":"gate","nodes":[{"id":"g","kind":"human_gate","outputs":["approved","rejected"]}]}
    );
    const notices_before = gate_notices;
    const g0 = try e.start("gate");
    defer g0.deinit();
    // The gate notified once (docs section 7, scheme A).
    try std.testing.expectEqual(notices_before + 1, gate_notices);
    try std.testing.expectEqualStrings(g0.run().id, last_gate_buf[0..last_gate_len]);
    const t0 = std.Io.Clock.awake.now(io()).toMilliseconds();
    const g1 = try Snap.parse(try e.callf("dag.run.wait", "{{\"run_id\":\"{s}\",\"timeout_seconds\":20,\"human_timeout_sec\":1}}", .{g0.run().id}));
    defer g1.deinit();
    try std.testing.expectEqualStrings("waiting_human", g1.run().state);
    // It ended for the human timeout (1 s), not for the 20 s wait timeout.
    try std.testing.expect(std.Io.Clock.awake.now(io()).toMilliseconds() - t0 < 5000);
    const g2 = try Snap.parse(try e.callf("dag.run.resolve", "{{\"run_id\":\"{s}\",\"node_id\":\"g\",\"port\":\"approved\",\"note\":\"looks good\"}}", .{g0.run().id}));
    defer g2.deinit();
    try std.testing.expectEqualStrings("resolved: approved: looks good", g2.node("g").last_summary);

    // Cancel keeps the reason as the run error.
    try e.saveWorkflow(
        \\{"id":"slow","nodes":[{"id":"s","kind":"shell","prompt":"sleep 30","outputs":["next"]}]}
    );
    const c0 = try e.start("slow");
    defer c0.deinit();
    const c1 = try Snap.parse(try e.callf("dag.run.cancel", "{{\"run_id\":\"{s}\",\"reason\":\"stop now\"}}", .{c0.run().id}));
    defer c1.deinit();
    try std.testing.expectEqualStrings("cancelled", c1.run().state);
    try std.testing.expectEqualStrings("stop now", c1.run().@"error");

    // A project package runs only after a person trusts it, and only unchanged.
    try tmp.dir.createDirPath(io(), "proj/.kephal/flows");
    const pkg = "{\"id\":\"p\",\"nodes\":[{\"id\":\"a\",\"kind\":\"shell\",\"prompt\":\"" ++ comptime sh("true", "exit 0") ++ "\",\"outputs\":[\"next\"]}]}";
    try tmp.dir.writeFile(io(), .{ .sub_path = "proj/.kephal/flows/p.json", .data = pkg });
    const cwd = try std.fs.path.join(a, &.{ root, "proj" });
    defer a.free(cwd);
    try std.testing.expectError(error.UntrustedProjectPackage, e.callf("dag.run.start", "{{\"target\":\"p\",\"cwd\":{f}}}", .{std.json.fmt(cwd, .{})}));
    const listed = try e.callf("dag.trust.list", "{{\"cwd\":{f}}}", .{std.json.fmt(cwd, .{})});
    defer a.free(listed);
    try std.testing.expect(std.mem.indexOf(u8, listed, "\"state\":\"untrusted\"") != null);
    const set = try e.callf("dag.trust.set", "{{\"path\":\"p\",\"cwd\":{f}}}", .{std.json.fmt(cwd, .{})});
    defer a.free(set);
    const p0 = try Snap.parse(try e.callf("dag.run.start", "{{\"target\":\"p\",\"cwd\":{f}}}", .{std.json.fmt(cwd, .{})}));
    defer p0.deinit();
    const p1 = try e.wait(p0.run().id, 30);
    defer p1.deinit();
    try std.testing.expectEqualStrings("completed", p1.run().state);
    try tmp.dir.writeFile(io(), .{ .sub_path = "proj/.kephal/flows/p.json", .data = "{\"id\":\"p\",\"nodes\":[]}" });
    try std.testing.expectError(error.PackageChangedAfterTrust, e.callf("dag.run.start", "{{\"target\":\"p\",\"cwd\":{f}}}", .{std.json.fmt(cwd, .{})}));
}

test "dag: a failing node stops its dependents" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(&tmp);
    defer a.free(root);
    const e = try Env.open(root);
    defer e.close();
    try e.saveWorkflow(
        \\{"id":"bad","nodes":[{"id":"a","kind":"shell","prompt":"echo broken; exit 3","outputs":["next"]},
        \\ {"id":"b","kind":"shell","prompt":"
    ++ comptime sh("touch ran-b", "New-Item -ItemType File ran-b | Out-Null") ++
        \\","outputs":["next"]}],"edges":[{"from":"a","to":"b"}]}
    );
    const s0 = try e.start("bad");
    defer s0.deinit();
    const s = try e.wait(s0.run().id, 30);
    defer s.deinit();
    try std.testing.expectEqualStrings("failed", s.run().state);
    try std.testing.expectEqualStrings("failed", s.node("a").state);
    try std.testing.expectEqualStrings("pending", s.node("b").state);
    try std.testing.expectEqual(@as(i64, 0), s.node("b").attempts);
    try std.testing.expect(std.mem.indexOf(u8, s.run().@"error", "exited with code 3") != null);
    const marker = try std.fs.path.join(a, &.{ s.run().run_dir, "ran-b" });
    defer a.free(marker);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io(), marker, .{}));
}

fn pidGone(pid: i32) bool {
    if (std.c.kill(pid, @fromBackingInt(@intCast(0))) != 0) return true;
    // A zombie waits for init to reap it; it runs no code any more.
    var buf: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "/proc/{d}/stat", .{pid}) catch return false;
    var sbuf: [512]u8 = undefined;
    const stat = std.Io.Dir.cwd().readFile(io(), path, &sbuf) catch return true;
    const close = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return false;
    return close + 2 < stat.len and stat[close + 2] == 'Z';
}

test "dag: cancel kills the whole process tree of a shell node" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(&tmp);
    defer a.free(root);
    const e = try Env.open(root);
    defer e.close();
    try e.saveWorkflow(
        \\{"id":"long","nodes":[{"id":"a","kind":"shell","prompt":"sleep 300 & echo $! > gc.pid; wait","outputs":["next"]}],"edges":[]}
    );
    const s0 = try e.start("long");
    defer s0.deinit();
    const pid_path = try std.fs.path.join(a, &.{ s0.run().run_dir, "gc.pid" });
    defer a.free(pid_path);
    try waitForFile(pid_path);
    io().sleep(.fromMilliseconds(50), .awake) catch {};
    var pbuf: [32]u8 = undefined;
    const pid_txt = try std.Io.Dir.cwd().readFile(io(), pid_path, &pbuf);
    const pid = try std.fmt.parseInt(i32, std.mem.trim(u8, pid_txt, " \r\n"), 10);
    try std.testing.expect(!pidGone(pid));
    const c = try e.callf("dag.run.cancel", "{{\"run_id\":\"{s}\"}}", .{s0.run().id});
    a.free(c);
    var gone = false;
    var i: usize = 0;
    while (i < 100 and !gone) : (i += 1) {
        gone = pidGone(pid);
        if (!gone) io().sleep(.fromMilliseconds(30), .awake) catch {};
    }
    try std.testing.expect(gone);
    const s = try e.get(s0.run().id);
    defer s.deinit();
    try std.testing.expectEqualStrings("cancelled", s.run().state);
    try std.testing.expectEqualStrings("cancelled", s.node("a").state);
}

test "dag: a human gate blocks until dag.run.resolve" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(&tmp);
    defer a.free(root);
    const e = try Env.open(root);
    defer e.close();
    try e.saveWorkflow(
        \\{"id":"gate","nodes":[{"id":"g","kind":"human_gate","runner":"human","outputs":["approved","rejected"]},
        \\ {"id":"ship","kind":"shell","prompt":"echo shipped","outputs":["next"]},
        \\ {"id":"fix","kind":"shell","prompt":"echo fixing","outputs":["next"]}],
        \\ "edges":[{"from":"g","fromPort":"approved","to":"ship"},{"from":"g","fromPort":"rejected","to":"fix"}]}
    );
    const s0 = try e.start("gate");
    defer s0.deinit();
    const s1 = try e.wait(s0.run().id, 5);
    defer s1.deinit();
    try std.testing.expectEqualStrings("waiting_human", s1.run().state);
    try std.testing.expectEqualStrings("waiting_human", s1.node("g").state);
    try std.testing.expectEqualStrings("pending", s1.node("ship").state);
    try std.testing.expectError(error.InvalidParams, e.callf("dag.run.resolve", "{{\"run_id\":\"{s}\",\"node_id\":\"g\",\"port\":\"maybe\"}}", .{s0.run().id}));
    a.free(try e.callf("dag.run.resolve", "{{\"run_id\":\"{s}\",\"node_id\":\"g\",\"port\":\"approved\"}}", .{s0.run().id}));
    const s2 = try e.wait(s0.run().id, 30);
    defer s2.deinit();
    try std.testing.expectEqualStrings("completed", s2.run().state);
    try std.testing.expectEqualStrings("done", s2.node("ship").state);
    try std.testing.expectEqualStrings("skipped", s2.node("fix").state);
    try std.testing.expectEqualStrings("shipped", s2.node("ship").last_summary);
}

test "dag: a daemon restart parks the run as interrupted and resume finishes it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(&tmp);
    defer a.free(root);
    var run_id_buf: [64]u8 = undefined;
    var run_id: []const u8 = "";
    {
        const e = try Env.open(root);
        defer e.close();
        try e.saveWorkflow(
            \\{"id":"slow","nodes":[
            \\ {"id":"a","kind":"shell","prompt":"
        ++ comptime sh("if [ -f second ]; then echo resumed; else touch second; sleep 300; fi", "if (Test-Path second) { echo resumed } else { New-Item -ItemType File second | Out-Null; Start-Sleep 300 }") ++
            \\","outputs":["next"]},
            \\ {"id":"b","kind":"shell","prompt":"echo after","outputs":["next"]}],"edges":[{"from":"a","to":"b"}]}
        );
        const s0 = try e.start("slow");
        defer s0.deinit();
        @memcpy(run_id_buf[0..s0.run().id.len], s0.run().id);
        run_id = run_id_buf[0..s0.run().id.len];
        const marker = try std.fs.path.join(a, &.{ s0.run().run_dir, "second" });
        defer a.free(marker);
        try waitForFile(marker);
    }
    const e = try Env.open(root);
    defer e.close();
    const s1 = try e.get(run_id);
    defer s1.deinit();
    try std.testing.expectEqualStrings("interrupted", s1.run().state);
    try std.testing.expectEqualStrings("interrupted", s1.node("a").state);
    a.free(try e.callf("dag.run.resume", "{{\"run_id\":\"{s}\"}}", .{run_id}));
    const s2 = try e.wait(run_id, 30);
    defer s2.deinit();
    try std.testing.expectEqualStrings("completed", s2.run().state);
    try std.testing.expectEqualStrings("resumed", s2.node("a").last_summary);
    try std.testing.expectEqual(@as(i64, 2), s2.node("a").attempts);
    try std.testing.expectEqualStrings("done", s2.node("b").state);
}

test "dag: startup recovery parks runs left running by a crashed daemon" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(&tmp);
    defer a.free(root);
    const e = try Env.open(root);
    defer e.close();
    const st = &e.d.store;
    try dagstore.insertRun(st, .{ .id = "r1", .kind = "flow", .workflow_id = "w", .workflow_name = "w", .project_id = "", .cwd = "/tmp", .goal = "", .props_json = "{}", .snapshot_json = "{\"id\":\"w\",\"nodes\":[{\"id\":\"a\"}]}", .state = "running", .run_dir = "", .caller_kind = "cli", .caller_pane_id = "", .human_timeout_sec = 300, .now = 1 });
    try dagstore.upsertNode(st, "r1", .{ .node_id = "a", .state = "running", .attempts = 1, .iterations = 1, .last_ports_json = "[]", .last_summary = "", .last_run_id = "", .last_output_rel = "", .blocked_since = null }, 1);
    try dagstore.interruptOrphans(st, 2);
    const s = try e.get("r1");
    defer s.deinit();
    try std.testing.expectEqualStrings("interrupted", s.run().state);
    try std.testing.expectEqualStrings("interrupted", s.node("a").state);
}

var hook_calls: std.atomic.Value(u32) = .init(0);

/// Stands in for the runtime CLI inside the real executor path: the engine
/// still creates the thread and sends the run through dispatchRpc. The first
/// turn fails the way a logged-out CLI fails; the next one answers.
fn fakeTurn(_: ?*anyopaque, d: *actor.Daemon, spec: *@import("../runtime/executor.zig").LiveTurnSpec) void {
    defer {
        spec.deinit(d.allocator);
        d.allocator.destroy(spec);
        _ = d.active_runs.fetchSub(1, .acq_rel);
    }
    const first = hook_calls.fetchAdd(1, .seq_cst) == 0;
    {
        d.actor_mu.lockUncancelable(io());
        defer d.actor_mu.unlock(io());
        if (!first) {
            const entry = std.fmt.allocPrint(a, "{{\"ID\":\"{s}-a\",\"RunID\":\"{s}\",\"Seq\":1,\"Kind\":\"assistant\",\"Text\":\"agent finished the task\"}}", .{ spec.run_id, spec.run_id }) catch return;
            defer a.free(entry);
            const eid = std.fmt.allocPrint(a, "{s}-a", .{spec.run_id}) catch return;
            defer a.free(eid);
            d.store.upsertTimelineEntry(eid, spec.thread_id, spec.run_id, 1, entry) catch {};
        }
        const state = if (first) "failed" else "completed";
        const detail = if (first) "codex: 401 Unauthorized, please log in again" else "";
        const body = std.fmt.allocPrint(a, "{{\"ID\":\"{s}\",\"ThreadID\":\"{s}\",\"Kind\":\"agent\",\"State\":\"{s}\",\"Detail\":\"{s}\",\"Epoch\":{d}}}", .{ spec.run_id, spec.thread_id, state, detail, spec.epoch }) catch return;
        defer a.free(body);
        d.store.updateRunJson(spec.run_id, state, body) catch {};
    }
    d.finishThreadLeaseAndDrain(spec.thread_id, spec.run_id, spec.epoch);
}

/// Replace the daemon settings (the "sandbox" object is what shell nodes read).
fn setSettings(e: Env, json: []const u8) !void {
    e.d.actor_mu.lockUncancelable(io());
    defer e.d.actor_mu.unlock(io());
    const copy = try e.d.allocator.dupe(u8, json);
    e.d.allocator.free(e.d.settings_json);
    e.d.settings_json = copy;
}

test "dag: shell nodes run inside the selected sandbox backend and fail closed" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(&tmp);
    defer a.free(root);
    const e = try Env.open(root);
    defer e.close();
    // A project of its own: projectRoot stops at its .git.
    try tmp.dir.createDirPath(io(), "proj/.git");
    const proj = try std.fs.path.join(a, &.{ root, "proj" });
    defer a.free(proj);

    // Landlock runs the "sandbox-landlock" helper of the Kephal binary (the
    // daemon self_exe). The project is read-only, so the write fails; the node
    // never runs on the host. A kernel without Landlock fails the node too.
    {
        e.d.actor_mu.lockUncancelable(io());
        defer e.d.actor_mu.unlock(io());
        const kz = try std.Io.Dir.cwd().realPathFileAlloc(io(), @import("test_options").kephal_exe, a);
        defer a.free(kz);
        const kexe = try a.dupe(u8, kz);
        a.free(e.d.self_exe);
        e.d.self_exe = kexe;
    }
    try setSettings(e, "{\"sandbox\":{\"backend\":\"landlock\"}}");
    try e.saveWorkflow(
        \\{"id":"touch","nodes":[{"id":"w","kind":"shell","prompt":"touch made.txt && echo sb=$KEPHAL_SANDBOX","outputs":["next"]}]}
    );
    const l0 = try Snap.parse(try e.callf("dag.run.start", "{{\"target\":\"touch\",\"cwd\":\"{s}\"}}", .{proj}));
    defer l0.deinit();
    const l1 = try e.wait(l0.run().id, 30);
    defer l1.deinit();
    try std.testing.expectEqualStrings("failed", l1.run().state);
    tmp.dir.access(io(), "proj/made.txt", .{}) catch |err| try std.testing.expectEqual(error.FileNotFound, err);
    if (@import("../sandbox/landlock.zig").abiVersion() > 0) {
        // sandbox_cfg "." rw: the node writes the project inside the Landlock ruleset.
        try e.saveWorkflow(
            \\{"id":"ll_rw","nodes":[{"id":"w","kind":"shell","prompt":"touch made.txt && echo sb=$KEPHAL_SANDBOX","outputs":["next"],"sandbox_cfg":{"mode":"host","mounts":[{"path":".","access":"rw"}]}}]}
        );
        const m0 = try Snap.parse(try e.callf("dag.run.start", "{{\"target\":\"ll_rw\",\"cwd\":\"{s}\"}}", .{proj}));
        defer m0.deinit();
        const m1 = try e.wait(m0.run().id, 30);
        defer m1.deinit();
        try std.testing.expectEqualStrings("completed", m1.run().state);
        try std.testing.expectEqualStrings("sb=landlock", m1.node("w").last_summary);
        try tmp.dir.access(io(), "proj/made.txt", .{});
        try tmp.dir.deleteFile(io(), "proj/made.txt");
    }

    // Bubblewrap, when this host can run it.
    const bwrap_ok = blk: {
        const res = @import("../workspace/workspace.zig").runCommand(a, "", &.{ "bwrap", "--ro-bind", "/", "/", "--dev", "/dev", "--proc", "/proc", "true" }) catch break :blk false;
        defer {
            a.free(res.stdout);
            a.free(res.stderr);
        }
        break :blk res.exit_code == 0;
    };
    if (!bwrap_ok) return error.SkipZigTest;
    try setSettings(e, "{\"sandbox\":{\"backend\":\"bwrap\"}}");
    // No sandbox_cfg: the project is read-only, so the write fails.
    const r0 = try Snap.parse(try e.callf("dag.run.start", "{{\"target\":\"touch\",\"cwd\":\"{s}\"}}", .{proj}));
    defer r0.deinit();
    const r1 = try e.wait(r0.run().id, 30);
    defer r1.deinit();
    try std.testing.expectEqualStrings("failed", r1.run().state);
    tmp.dir.access(io(), "proj/made.txt", .{}) catch |err| try std.testing.expectEqual(error.FileNotFound, err);
    // sandbox_cfg "." rw: the node writes the project and sees KEPHAL_SANDBOX.
    try e.saveWorkflow(
        \\{"id":"touch_rw","nodes":[{"id":"w","kind":"shell","prompt":"touch made.txt && echo sb=$KEPHAL_SANDBOX","outputs":["next"],"sandbox_cfg":{"mode":"host","mounts":[{"path":".","access":"rw"}]}}]}
    );
    const w0 = try Snap.parse(try e.callf("dag.run.start", "{{\"target\":\"touch_rw\",\"cwd\":\"{s}\"}}", .{proj}));
    defer w0.deinit();
    const w1 = try e.wait(w0.run().id, 30);
    defer w1.deinit();
    try std.testing.expectEqualStrings("completed", w1.run().state);
    try std.testing.expectEqualStrings("sb=bwrap", w1.node("w").last_summary);
    try tmp.dir.access(io(), "proj/made.txt", .{});
}

/// 1: the slow turn answers and completes. The turn also ends when run.cancel
/// marks its run "cancelling" (then it records "cancelled").
var slow_release: std.atomic.Value(u8) = .init(0);
var slow_cancelled: std.atomic.Value(bool) = .init(false);

/// An agent turn that runs until the test releases it or the run is cancelled.
fn slowTurn(_: ?*anyopaque, d: *actor.Daemon, spec: *@import("../runtime/executor.zig").LiveTurnSpec) void {
    defer {
        spec.deinit(d.allocator);
        d.allocator.destroy(spec);
        _ = d.active_runs.fetchSub(1, .acq_rel);
    }
    var state: []const u8 = "completed";
    while (true) {
        if (slow_release.load(.acquire) == 1) break;
        const cancelling = blk: {
            d.actor_mu.lockUncancelable(io());
            defer d.actor_mu.unlock(io());
            const raw = (d.store.getRunJsonAlloc(spec.run_id) catch null) orelse break :blk false;
            defer d.store.allocator.free(raw);
            break :blk std.mem.indexOf(u8, raw, "\"State\":\"cancelling\"") != null;
        };
        if (cancelling) {
            state = "cancelled";
            slow_cancelled.store(true, .release);
            break;
        }
        io().sleep(.fromMilliseconds(20), .awake) catch {};
    }
    {
        d.actor_mu.lockUncancelable(io());
        defer d.actor_mu.unlock(io());
        if (std.mem.eql(u8, state, "completed")) {
            const entry = std.fmt.allocPrint(a, "{{\"ID\":\"{s}-a\",\"RunID\":\"{s}\",\"Seq\":1,\"Kind\":\"assistant\",\"Text\":\"slow work done\"}}", .{ spec.run_id, spec.run_id }) catch return;
            defer a.free(entry);
            const eid = std.fmt.allocPrint(a, "{s}-a", .{spec.run_id}) catch return;
            defer a.free(eid);
            d.store.upsertTimelineEntry(eid, spec.thread_id, spec.run_id, 1, entry) catch {};
        }
        const body = std.fmt.allocPrint(a, "{{\"ID\":\"{s}\",\"ThreadID\":\"{s}\",\"Kind\":\"agent\",\"State\":\"{s}\",\"Detail\":\"\",\"Epoch\":{d}}}", .{ spec.run_id, spec.thread_id, state, spec.epoch }) catch return;
        defer a.free(body);
        d.store.updateRunJson(spec.run_id, state, body) catch {};
    }
    d.finishThreadLeaseAndDrain(spec.thread_id, spec.run_id, spec.epoch);
}

fn waitRaw(e: Env, run_id: []const u8, secs: i64) ![]u8 {
    return e.callf("dag.run.wait", "{{\"run_id\":\"{s}\",\"timeout_seconds\":{d}}}", .{ run_id, secs });
}

fn has(s: []const u8, part: []const u8) bool {
    return std.mem.indexOf(u8, s, part) != null;
}

test "dag: an agent node past its soft timeout asks the waiting caller to confirm" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(&tmp);
    defer a.free(root);
    const e = try Env.open(root);
    defer e.close();
    slow_release.store(0, .release);
    slow_cancelled.store(false, .release);
    e.d.turn_runner_hook = slowTurn;
    // A 1 s soft timeout from the workflow; the node has no hard timeout.
    try e.saveWorkflow(
        \\{"id":"slow","agent_soft_timeout_sec":1,"nodes":[{"id":"a","kind":"agent","runner":"codex","prompt":"work","outputs":["next"]}]}
    );
    const s0 = try e.start("slow");
    defer s0.deinit();
    const id = s0.run().id;

    // 1. The soft timeout fires: the wait returns at once with the attention,
    // long before its 20 s timeout, and the turn still runs.
    const t0 = std.Io.Clock.awake.now(io()).toMilliseconds();
    const w1 = try waitRaw(e, id, 20);
    defer a.free(w1);
    try std.testing.expect(std.Io.Clock.awake.now(io()).toMilliseconds() - t0 < 10_000);
    try std.testing.expect(std.mem.startsWith(u8, w1, "{\"attention\":{\"kind\":\"possible_timeout\",\"node_id\":\"a\",\"attempt\":1,"));
    try std.testing.expect(has(w1, "\"soft_timeout_sec\":1"));
    try std.testing.expect(has(w1, "flow_confirm_timeout"));
    try std.testing.expect(has(w1, "\"state\":\"running\""));
    try std.testing.expect(!has(w1, "timed_out"));
    // A second waiter sees the same attention from the store.
    const g1 = try e.callf("dag.run.get", "{{\"run_id\":\"{s}\"}}", .{id});
    defer a.free(g1);
    try std.testing.expect(std.mem.startsWith(u8, g1, "{\"attention\":"));
    // The run list row carries the attention too, with its node and elapsed time.
    const l1 = try e.call("dag.run.list", "{\"limit\":5}");
    defer a.free(l1);
    try std.testing.expect(has(l1, "\"node_id\":\"a\""));
    try std.testing.expect(has(l1, "\"kind\":\"possible_timeout\""));
    try std.testing.expect(has(l1, "\"elapsed_sec\":"));

    // Other actions are refused.
    try std.testing.expectError(error.InvalidParams, e.callf("dag.node.confirm_timeout", "{{\"run_id\":\"{s}\",\"node_id\":\"a\",\"action\":\"later\"}}", .{id}));
    try std.testing.expectError(error.NotFound, e.callf("dag.node.confirm_timeout", "{{\"run_id\":\"{s}\",\"node_id\":\"zz\",\"action\":\"continue\"}}", .{id}));

    // 2. continue clears it and starts a new window: the next wait returns only
    // after the window (about 1 s) with a new attention.
    const c1 = try e.callf("dag.node.confirm_timeout", "{{\"run_id\":\"{s}\",\"node_id\":\"a\",\"action\":\"continue\",\"Token\":\"t\"}}", .{id});
    defer a.free(c1);
    try std.testing.expect(!has(c1, "\"attention\":{"));
    try std.testing.expectError(error.InvalidState, e.callf("dag.node.confirm_timeout", "{{\"run_id\":\"{s}\",\"node_id\":\"a\",\"action\":\"continue\"}}", .{id}));
    const t1 = std.Io.Clock.awake.now(io()).toMilliseconds();
    const w2 = try waitRaw(e, id, 20);
    defer a.free(w2);
    try std.testing.expect(std.Io.Clock.awake.now(io()).toMilliseconds() - t1 >= 600);
    try std.testing.expect(std.mem.startsWith(u8, w2, "{\"attention\":{\"kind\":\"possible_timeout\""));

    // 3. cancel stops the turn; the node ends cancelled, not failed.
    const c2 = try e.callf("dag.node.confirm_timeout", "{{\"run_id\":\"{s}\",\"node_id\":\"a\",\"action\":\"cancel\"}}", .{id});
    a.free(c2);
    const s3 = try e.wait(id, 30);
    defer s3.deinit();
    try std.testing.expectEqualStrings("cancelled", s3.run().state);
    try std.testing.expectEqualStrings("cancelled", s3.node("a").state);
    try std.testing.expect(has(s3.run().@"error", "cancelled after possible timeout"));
    try std.testing.expect(slow_cancelled.load(.acquire));
    const g3 = try e.callf("dag.run.get", "{{\"run_id\":\"{s}\"}}", .{id});
    defer a.free(g3);
    const l3 = try e.call("dag.run.list", "{\"limit\":5}");
    defer a.free(l3);
    try std.testing.expect(!has(l3, "possible_timeout"));
    // No question is pending; the node keeps a record of the answer.
    try std.testing.expect(!std.mem.startsWith(u8, g3, "{\"attention\""));
    try std.testing.expect(!has(g3, "possible_timeout"));
    try std.testing.expect(has(g3, "\"attention\":{\"kind\":\"timeout_cancelled\"}"));
}

test "dag: confirm cancel ends the node cancelled; dependents stop, an independent branch completes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(&tmp);
    defer a.free(root);
    const e = try Env.open(root);
    defer e.close();
    slow_release.store(0, .release);
    slow_cancelled.store(false, .release);
    e.d.turn_runner_hook = slowTurn;
    // a (agent, 1 s soft timeout) -> b (shell); c (shell) is independent.
    try e.saveWorkflow(
        \\{"id":"cut","agent_soft_timeout_sec":1,"nodes":[{"id":"a","kind":"agent","runner":"codex","prompt":"work","outputs":["next"]},
        \\ {"id":"b","kind":"shell","prompt":"
    ++ comptime sh("touch ran-b", "New-Item -ItemType File ran-b | Out-Null") ++
        \\","outputs":["next"]},
        \\ {"id":"c","kind":"shell","prompt":"
    ++ sh("touch ran-c", "New-Item -ItemType File ran-c | Out-Null") ++
        \\","outputs":["next"]}],"edges":[{"from":"a","to":"b"}]}
    );
    const s0 = try e.start("cut");
    defer s0.deinit();
    const id = s0.run().id;
    const w1 = try waitRaw(e, id, 20);
    defer a.free(w1);
    try std.testing.expect(std.mem.startsWith(u8, w1, "{\"attention\":{\"kind\":\"possible_timeout\",\"node_id\":\"a\""));
    const c1 = try e.callf("dag.node.confirm_timeout", "{{\"run_id\":\"{s}\",\"node_id\":\"a\",\"action\":\"cancel\"}}", .{id});
    a.free(c1);
    const s = try e.wait(id, 30);
    defer s.deinit();
    try std.testing.expectEqualStrings("cancelled", s.run().state);
    try std.testing.expect(has(s.run().@"error", "node a: cancelled after possible timeout"));
    try std.testing.expectEqualStrings("cancelled", s.node("a").state);
    try std.testing.expectEqualStrings("cancelled", s.node("b").state);
    try std.testing.expectEqual(@as(i64, 0), s.node("b").attempts);
    try std.testing.expectEqualStrings("done", s.node("c").state);
    try std.testing.expect(slow_cancelled.load(.acquire));
    const ran_b = try std.fs.path.join(a, &.{ s.run().run_dir, "ran-b" });
    defer a.free(ran_b);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io(), ran_b, .{}));
    const ran_c = try std.fs.path.join(a, &.{ s.run().run_dir, "ran-c" });
    defer a.free(ran_c);
    try std.Io.Dir.cwd().access(io(), ran_c, .{});
    // A cancelled run is final: resume refuses it.
    try std.testing.expectError(error.InvalidState, e.callf("dag.run.resume", "{{\"run_id\":\"{s}\"}}", .{id}));
}

test "dag: confirm cancel with a failed node elsewhere ends the run failed; resume does not retry the cancelled node" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(&tmp);
    defer a.free(root);
    const e = try Env.open(root);
    defer e.close();
    slow_release.store(0, .release);
    slow_cancelled.store(false, .release);
    e.d.turn_runner_hook = slowTurn;
    // a (agent, 1 s soft timeout); c (shell) fails after a short sleep.
    try e.saveWorkflow(
        \\{"id":"mix","agent_soft_timeout_sec":1,"nodes":[{"id":"a","kind":"agent","runner":"codex","prompt":"work","outputs":["next"]},
        \\ {"id":"c","kind":"shell","prompt":"
    ++ comptime sh("sleep 3; exit 3", "Start-Sleep 3; exit 3") ++
        \\","outputs":["next"]}]}
    );
    const s0 = try e.start("mix");
    defer s0.deinit();
    const id = s0.run().id;
    const w1 = try waitRaw(e, id, 20);
    defer a.free(w1);
    try std.testing.expect(std.mem.startsWith(u8, w1, "{\"attention\":{\"kind\":\"possible_timeout\",\"node_id\":\"a\""));
    const c1 = try e.callf("dag.node.confirm_timeout", "{{\"run_id\":\"{s}\",\"node_id\":\"a\",\"action\":\"cancel\"}}", .{id});
    a.free(c1);
    const s = try e.wait(id, 30);
    defer s.deinit();
    try std.testing.expectEqualStrings("failed", s.run().state);
    try std.testing.expectEqualStrings("cancelled", s.node("a").state);
    try std.testing.expectEqualStrings("failed", s.node("c").state);
    try std.testing.expectEqual(@as(i64, 1), s.node("a").attempts);
    // The resume retries the failed node only. The cancelled node takes no
    // retry and no new attempt.
    slow_cancelled.store(false, .release);
    const r1 = try e.callf("dag.run.resume", "{{\"run_id\":\"{s}\"}}", .{id});
    a.free(r1);
    const s2 = try e.wait(id, 30);
    defer s2.deinit();
    try std.testing.expectEqualStrings("failed", s2.run().state);
    try std.testing.expectEqualStrings("cancelled", s2.node("a").state);
    try std.testing.expectEqual(@as(i64, 1), s2.node("a").attempts);
    try std.testing.expectEqual(@as(i64, 2), s2.node("c").attempts);
    try std.testing.expect(!slow_cancelled.load(.acquire));
}

test "dag: a node cancelled after a possible timeout stays cancelled across a restart and resume" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(&tmp);
    defer a.free(root);
    var run_id_buf: [64]u8 = undefined;
    var run_id: []const u8 = "";
    {
        const e = try Env.open(root);
        defer e.close();
        slow_release.store(0, .release);
        slow_cancelled.store(false, .release);
        e.d.turn_runner_hook = slowTurn;
        // c sleeps on the first attempt, so the run is still running at the restart.
        try e.saveWorkflow(
            \\{"id":"keep","agent_soft_timeout_sec":1,"nodes":[{"id":"a","kind":"agent","runner":"codex","prompt":"work","outputs":["next"]},
            \\ {"id":"c","kind":"shell","prompt":"
        ++ comptime sh("if [ -f second ]; then echo resumed; else touch second; sleep 300; fi", "if (Test-Path second) { echo resumed } else { New-Item -ItemType File second | Out-Null; Start-Sleep 300 }") ++
            \\","outputs":["next"]}]}
        );
        const s0 = try e.start("keep");
        defer s0.deinit();
        @memcpy(run_id_buf[0..s0.run().id.len], s0.run().id);
        run_id = run_id_buf[0..s0.run().id.len];
        const w1 = try waitRaw(e, run_id, 20);
        defer a.free(w1);
        try std.testing.expect(std.mem.startsWith(u8, w1, "{\"attention\":{\"kind\":\"possible_timeout\",\"node_id\":\"a\""));
        a.free(try e.callf("dag.node.confirm_timeout", "{{\"run_id\":\"{s}\",\"node_id\":\"a\",\"action\":\"cancel\"}}", .{run_id}));
        var polls: usize = 0;
        while (polls < 300) : (polls += 1) {
            const s = try e.get(run_id);
            defer s.deinit();
            if (std.mem.eql(u8, s.node("a").state, "cancelled")) break;
            io().sleep(.fromMilliseconds(100), .awake) catch {};
        }
        const s1 = try e.get(run_id);
        defer s1.deinit();
        try std.testing.expectEqualStrings("cancelled", s1.node("a").state);
        try std.testing.expectEqualStrings("running", s1.run().state);
    }
    const e = try Env.open(root);
    defer e.close();
    const s1 = try e.get(run_id);
    defer s1.deinit();
    try std.testing.expectEqualStrings("interrupted", s1.run().state);
    try std.testing.expectEqualStrings("cancelled", s1.node("a").state);
    a.free(try e.callf("dag.run.resume", "{{\"run_id\":\"{s}\"}}", .{run_id}));
    const s2 = try e.wait(run_id, 30);
    defer s2.deinit();
    try std.testing.expectEqualStrings("cancelled", s2.run().state);
    try std.testing.expectEqualStrings("cancelled", s2.node("a").state);
    try std.testing.expectEqual(@as(i64, 1), s2.node("a").attempts);
    try std.testing.expectEqualStrings("done", s2.node("c").state);
    try std.testing.expectEqualStrings("resumed", s2.node("c").last_summary);
}

test "dag: a hard timeout_sec still stops an agent turn; the soft one can be off" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(&tmp);
    defer a.free(root);
    const e = try Env.open(root);
    defer e.close();
    slow_release.store(0, .release);
    slow_cancelled.store(false, .release);
    e.d.turn_runner_hook = slowTurn;
    // Soft 1 s, hard 2 s: the attention comes first, nobody answers, the hard limit wins.
    try e.saveWorkflow(
        \\{"id":"hard","nodes":[{"id":"a","kind":"agent","runner":"codex","prompt":"work","outputs":["next"],"timeout_sec":2,"agent_soft_timeout_sec":1}]}
    );
    const s0 = try e.start("hard");
    defer s0.deinit();
    // dag.run.wait returns early at the attention; poll until the run ends.
    var s1 = try e.get(s0.run().id);
    var polls: usize = 0;
    while (std.mem.eql(u8, s1.run().state, "running") and polls < 300) : (polls += 1) {
        s1.deinit();
        io().sleep(.fromMilliseconds(100), .awake) catch {};
        s1 = try e.get(s0.run().id);
    }
    defer s1.deinit();
    try std.testing.expectEqualStrings("failed", s1.run().state);
    try std.testing.expect(has(s1.run().@"error", "timed out after 2s"));
    try std.testing.expect(slow_cancelled.load(.acquire));

    // A negative soft timeout turns it off: the wait runs out without attention.
    slow_cancelled.store(false, .release);
    try e.saveWorkflow(
        \\{"id":"off","agent_soft_timeout_sec":-1,"nodes":[{"id":"a","kind":"agent","runner":"codex","prompt":"work","outputs":["next"]}]}
    );
    const o0 = try e.start("off");
    defer o0.deinit();
    const ow = try waitRaw(e, o0.run().id, 2);
    defer a.free(ow);
    try std.testing.expect(!has(ow, "\"attention\":{"));
    try std.testing.expect(has(ow, "\"timed_out\":true"));
    slow_release.store(1, .release);
    const o1 = try e.wait(o0.run().id, 30);
    defer o1.deinit();
    try std.testing.expectEqualStrings("completed", o1.run().state);
}

var report_reply: [512]u8 = undefined;
var report_reply_len: usize = 0;
var context_reply: [512]u8 = undefined;
var context_reply_len: usize = 0;

/// An agent turn that reports its port with the MCP tool dag_node_result (the
/// bridge argument shape) and then answers without a JSON port line.
fn reportingTurn(_: ?*anyopaque, d: *actor.Daemon, spec: *@import("../runtime/executor.zig").LiveTurnSpec) void {
    defer {
        spec.deinit(d.allocator);
        d.allocator.destroy(spec);
        _ = d.active_runs.fetchSub(1, .acq_rel);
    }
    // The MCP bridge asks for the node context before it lists its tools.
    const cp = std.fmt.allocPrint(a, "{{\"Token\":\"t\",\"ThreadID\":\"{s}\"}}", .{spec.thread_id}) catch return;
    defer a.free(cp);
    if (d.dispatchRpc("tool.dag_node_context", "", cp, false)) |res| {
        defer res.deinit(d.allocator);
        context_reply_len = @min(res.body.len, context_reply.len);
        @memcpy(context_reply[0..context_reply_len], res.body[0..context_reply_len]);
    } else |_| {}
    // An undeclared port is refused; the valid report after it is kept.
    const bad = std.fmt.allocPrint(a, "{{\"Token\":\"t\",\"ThreadID\":\"{s}\",\"ports\":[\"nope\"],\"summary\":\"x\"}}", .{spec.thread_id}) catch return;
    defer a.free(bad);
    if (d.dispatchRpc("tool.dag_node_result", "", bad, false)) |res| {
        defer res.deinit(d.allocator);
        report_reply_len = @min(res.body.len, report_reply.len);
        @memcpy(report_reply[0..report_reply_len], res.body[0..report_reply_len]);
    } else |_| {}
    const good = std.fmt.allocPrint(a, "{{\"Token\":\"t\",\"ThreadID\":\"{s}\",\"ports\":[\"fail\"],\"summary\":\"tests are red\"}}", .{spec.thread_id}) catch return;
    defer a.free(good);
    if (d.dispatchRpc("tool.dag_node_result", "", good, false)) |res| res.deinit(d.allocator) else |_| {}
    {
        d.actor_mu.lockUncancelable(io());
        defer d.actor_mu.unlock(io());
        const body = std.fmt.allocPrint(a, "{{\"ID\":\"{s}\",\"ThreadID\":\"{s}\",\"Kind\":\"agent\",\"State\":\"completed\",\"Detail\":\"\",\"Epoch\":{d}}}", .{ spec.run_id, spec.thread_id, spec.epoch }) catch return;
        defer a.free(body);
        d.store.updateRunJson(spec.run_id, "completed", body) catch {};
    }
    d.finishThreadLeaseAndDrain(spec.thread_id, spec.run_id, spec.epoch);
}

test "dag: an agent node reports its port with dag_node_result" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(&tmp);
    defer a.free(root);
    const e = try Env.open(root);
    defer e.close();
    report_reply_len = 0;
    context_reply_len = 0;
    e.d.turn_runner_hook = reportingTurn;
    try e.saveWorkflow(
        \\{"id":"reported","nodes":[{"id":"check","kind":"agent","runner":"codex","prompt":"check it","outputs":["pass","fail"],"prop_values":{"allow_ask_user":" TRUE "}}],"edges":[]}
    );
    const s0 = try e.start("reported");
    defer s0.deinit();
    const s1 = try e.wait(s0.run().id, 30);
    defer s1.deinit();
    try std.testing.expectEqualStrings("completed", s1.run().state);
    try std.testing.expectEqualStrings("[\"fail\"]", s1.node("check").last_ports_json);
    try std.testing.expectEqualStrings("tests are red", s1.node("check").last_summary);
    const reply = report_reply[0..report_reply_len];
    try std.testing.expect(std.mem.indexOf(u8, reply, "\"ok\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, reply, "invalid output port") != null);
    // The node context names the attempt, its ports and the node permissions.
    const ctx_reply = context_reply[0..context_reply_len];
    try std.testing.expect(std.mem.indexOf(u8, ctx_reply, "\"bound\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, ctx_reply, "\"node_id\":\"check\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ctx_reply, "\"outputs\":[\"pass\",\"fail\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, ctx_reply, "\"allow_subagents\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, ctx_reply, "\"allow_ask_user\":true") != null);
    // Outside a DAG node attempt the tool is refused.
    const out = try e.call("tool.dag_node_result", "{\"ThreadID\":\"th\",\"ports\":[\"pass\"]}");
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "not bound") != null);
    const unbound = try e.call("tool.dag_node_context", "{\"ThreadID\":\"th\"}");
    defer a.free(unbound);
    try std.testing.expectEqualStrings("{\"bound\":false}", unbound);
}

test "dag: an agent node that loses its login parks the run; resume continues" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(&tmp);
    defer a.free(root);
    const e = try Env.open(root);
    defer e.close();
    hook_calls.store(0, .seq_cst);
    e.d.turn_runner_hook = fakeTurn;
    try e.saveWorkflow(
        \\{"id":"agentic","nodes":[{"id":"plan","kind":"agent","runner":"codex","prompt":"plan it","outputs":["next"]},
        \\ {"id":"after","kind":"shell","prompt":"echo after","outputs":["next"]}],"edges":[{"from":"plan","to":"after"}]}
    );
    const s0 = try e.start("agentic");
    defer s0.deinit();
    const s1 = try e.wait(s0.run().id, 30);
    defer s1.deinit();
    try std.testing.expectEqualStrings("interrupted", s1.run().state);
    try std.testing.expectEqualStrings("interrupted", s1.node("plan").state);
    try std.testing.expect(std.mem.indexOf(u8, s1.run().@"error", "401") != null);
    // The node ran as a real thread of the headless DAG project, hidden from the sidebar.
    const att = s1.parsed.value.attempts.?[0];
    try std.testing.expect(att.thread_id.len > 0 and att.run_id.len > 0);
    {
        e.d.actor_mu.lockUncancelable(io());
        defer e.d.actor_mu.unlock(io());
        const t = (try e.d.store.getThreadJsonAlloc(att.thread_id)).?;
        defer e.d.store.allocator.free(t);
        try std.testing.expect(std.mem.indexOf(u8, t, "\"Role\":\"dag-node\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, t, engine.headless_project) != null);
    }
    a.free(try e.callf("dag.run.resume", "{{\"run_id\":\"{s}\"}}", .{s0.run().id}));
    const s2 = try e.wait(s0.run().id, 30);
    defer s2.deinit();
    try std.testing.expectEqualStrings("completed", s2.run().state);
    try std.testing.expectEqualStrings("agent finished the task", s2.node("plan").last_summary);
    try std.testing.expectEqualStrings("done", s2.node("after").state);
    try std.testing.expectEqual(@as(u32, 2), hook_calls.load(.seq_cst));
}

test "dag: node launch and open_terminal open terminal blocks" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(&tmp);
    defer a.free(root);
    const e = try Env.open(root);
    defer e.close();
    try e.saveWorkflow(
        \\{"id":"one","nodes":[{"id":"a","kind":"shell","prompt":"
    ++ comptime sh("true", "exit 0") ++
        \\","outputs":["next"]}],"edges":[]}
    );
    const s0 = try e.start("one");
    defer s0.deinit();
    const B = struct { block_id: []const u8 = "" };
    for ([_][]const u8{
        "{\"title\":\"T\",\"kind\":\"shell\",\"runner\":\"shell\",\"desc\":\"echo hi\"}",
        try std.fmt.allocPrint(std.testing.allocator, "{{\"run_id\":\"{s}\",\"node_id\":\"a\",\"mode\":\"attach\"}}", .{s0.run().id}),
    }, 0..) |params, k| {
        defer if (k == 1) a.free(params);
        const body = try e.call(if (k == 0) "dag.node.launch" else "dag.node.open_terminal", params);
        defer a.free(body);
        const b = try std.json.parseFromSlice(B, a, body, .{ .ignore_unknown_fields = true });
        defer b.deinit();
        try std.testing.expect(std.mem.startsWith(u8, b.value.block_id, "vpty-"));
        a.free(try e.callf("cli.close", "{{\"block_id\":\"{s}\"}}", .{b.value.block_id}));
    }
    for ([_][]const u8{
        "{\"kind\":\"human_gate\"}",
        "{\"kind\":\"jev\"}",
        "{\"kind\":\"jev\",\"runner\":\"agent\"}",
        "{\"kind\":\"jev\",\"runner\":\"claude\"}",
        "{\"kind\":\"judge\",\"runner\":\"systemone\"}",
        "{\"kind\":\"agent\",\"runner\":\"openjev-9b\"}",
    }) |params| try std.testing.expectError(error.InvalidParams, e.call("dag.node.launch", params));
}

test "dag: MCP flow tools reach the engine with the bridge argument shapes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(&tmp);
    defer a.free(root);
    const e = try Env.open(root);
    defer e.close();
    try e.saveWorkflow(
        \\{"id":"review","name":"Review","nodes":[{"id":"g","kind":"human_gate","outputs":["approved","rejected"]},
        \\ {"id":"ship","kind":"shell","prompt":"echo shipped","outputs":["next"]}],
        \\ "edges":[{"from":"g","fromPort":"approved","to":"ship"}]}
    );
    // flow_list -> dag.catalog
    const cat = try e.call("dag.catalog", "{\"Token\":\"t\",\"ThreadID\":\"th\"}");
    defer a.free(cat);
    try std.testing.expect(std.mem.indexOf(u8, cat, "{\"id\":\"review\",\"name\":\"Review\",\"builtin\":false}") != null);
    // flow_run -> dag.run.start {workflow_id, goal}
    const s0 = try Snap.parse(try e.call("dag.run.start", "{\"workflow_id\":\"review\",\"goal\":\"ship it\",\"Token\":\"t\",\"ThreadID\":\"th\"}"));
    defer s0.deinit();
    // flow_wait -> dag.run.wait returns at the gate
    const s1 = try Snap.parse(try e.callf("dag.run.wait", "{{\"run_id\":\"{s}\",\"timeout_seconds\":1,\"Token\":\"t\"}}", .{s0.run().id}));
    defer s1.deinit();
    try std.testing.expectEqualStrings("waiting_human", s1.run().state);
    // flow_resolve -> dag.run.resolve {decision}
    a.free(try e.callf("dag.run.resolve", "{{\"run_id\":\"{s}\",\"node_id\":\"g\",\"decision\":\"approve\",\"Token\":\"t\"}}", .{s0.run().id}));
    // flow_status -> dag.run.get
    const s2 = try e.wait(s0.run().id, 30);
    defer s2.deinit();
    try std.testing.expectEqualStrings("completed", s2.run().state);
    try std.testing.expectEqualStrings("[\"approved\"]", s2.node("g").last_ports_json);
    // flow_cancel on a finished run is rejected, not silently accepted
    try std.testing.expectError(error.InvalidState, e.callf("dag.run.cancel", "{{\"run_id\":\"{s}\"}}", .{s0.run().id}));
}

// -- seams with the restart guard and thread delete ----------------------------

test "seam: a live DAG run blocks prepare_restart; a draining daemon refuses dag.run.start and dag.run.resume" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(&tmp);
    defer a.free(root);
    const e = try Env.open(root);
    defer e.close();
    try e.saveWorkflow(
        \\{"id":"gate","nodes":[{"id":"g","kind":"human_gate","outputs":["approved","rejected"]}],"edges":[]}
    );
    const s0 = try e.start("gate");
    defer s0.deinit();
    const s1 = try e.wait(s0.run().id, 10);
    defer s1.deinit();
    try std.testing.expectEqualStrings("waiting_human", s1.run().state);
    // A run that waits for a person is live work.
    try std.testing.expectError(error.DaemonBusy, e.call("daemon.prepare_restart", ""));
    try std.testing.expect(!e.d.draining.load(.acquire));
    a.free(try e.callf("dag.run.cancel", "{{\"run_id\":\"{s}\"}}", .{s0.run().id}));
    try std.testing.expectEqual(@as(i64, 0), e.d.active_dag_runs.load(.acquire));
    a.free(try e.call("daemon.prepare_restart", ""));
    try std.testing.expect(e.d.draining.load(.acquire));
    try std.testing.expectError(error.DaemonRestarting, e.call("dag.run.start", "{\"target\":\"gate\",\"kind\":\"flow\"}"));
    try std.testing.expectError(error.DaemonRestarting, e.callf("dag.run.resume", "{{\"run_id\":\"{s}\"}}", .{s0.run().id}));
    // Reads still work while draining.
    const s2 = try e.get(s0.run().id);
    defer s2.deinit();
    try std.testing.expectEqualStrings("cancelled", s2.run().state);
}

/// Runtime stand-in whose turn always completes.
fn okTurn(_: ?*anyopaque, d: *actor.Daemon, spec: *@import("../runtime/executor.zig").LiveTurnSpec) void {
    defer {
        spec.deinit(d.allocator);
        d.allocator.destroy(spec);
        _ = d.active_runs.fetchSub(1, .acq_rel);
    }
    {
        d.actor_mu.lockUncancelable(io());
        defer d.actor_mu.unlock(io());
        const entry = std.fmt.allocPrint(a, "{{\"ID\":\"{s}-a\",\"RunID\":\"{s}\",\"Seq\":1,\"Kind\":\"assistant\",\"Text\":\"node done\"}}", .{ spec.run_id, spec.run_id }) catch return;
        defer a.free(entry);
        const eid = std.fmt.allocPrint(a, "{s}-a", .{spec.run_id}) catch return;
        defer a.free(eid);
        d.store.upsertTimelineEntry(eid, spec.thread_id, spec.run_id, 1, entry) catch {};
        const body = std.fmt.allocPrint(a, "{{\"ID\":\"{s}\",\"ThreadID\":\"{s}\",\"Kind\":\"agent\",\"State\":\"completed\",\"Epoch\":{d}}}", .{ spec.run_id, spec.thread_id, spec.epoch }) catch return;
        defer a.free(body);
        d.store.updateRunJson(spec.run_id, "completed", body) catch {};
    }
    // finishThreadLeaseAndDrain takes actor_mu itself.
    d.finishThreadLeaseAndDrain(spec.thread_id, spec.run_id, spec.epoch);
}

test "seam: thread.delete of a finished DAG node thread keeps the DAG history and clears its link" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(&tmp);
    defer a.free(root);
    const e = try Env.open(root);
    defer e.close();
    e.d.turn_runner_hook = okTurn;
    try e.saveWorkflow(
        \\{"id":"one","nodes":[{"id":"plan","kind":"agent","runner":"codex","prompt":"plan it","outputs":["next"]}],"edges":[]}
    );
    const s0 = try e.start("one");
    defer s0.deinit();
    const s1 = try e.wait(s0.run().id, 30);
    defer s1.deinit();
    try std.testing.expectEqualStrings("completed", s1.run().state);
    const att = s1.parsed.value.attempts.?[0];
    try std.testing.expect(att.thread_id.len > 0 and att.run_id.len > 0);
    const del = try e.callf("thread.delete", "{{\"ThreadID\":\"{s}\"}}", .{att.thread_id});
    a.free(del);
    {
        e.d.actor_mu.lockUncancelable(io());
        defer e.d.actor_mu.unlock(io());
        try std.testing.expect((try e.d.store.getThreadJsonAlloc(att.thread_id)) == null);
    }
    const s2 = try e.get(s0.run().id);
    defer s2.deinit();
    try std.testing.expectEqualStrings("completed", s2.run().state);
    try std.testing.expectEqualStrings("node done", s2.node("plan").last_summary);
    const att2 = s2.parsed.value.attempts.?[0];
    try std.testing.expectEqualStrings("", att2.thread_id);
    try std.testing.expectEqualStrings("", att2.run_id);
}

test "DAG Jev judge node requires configured provider + opt-in toggle and routes via /v1/systemone" {
    const http = @import("../net/http.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(&tmp);
    defer a.free(root);
    const e = try Env.open(root);
    defer e.close();

    const JevMock = struct {
        calls: std.atomic.Value(usize) = .init(0),
        hold: std.atomic.Value(bool) = .init(false),
        fn handle(ctx: *anyopaque, req: http.HttpRequest, fd: std.Io.net.Socket.Handle) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            _ = self.calls.fetchAdd(1, .acq_rel);
            while (self.hold.load(.acquire)) io().sleep(.fromMilliseconds(10), .awake) catch {};
            const auth = req.header("Authorization") orelse "";
            if (!std.mem.eql(u8, auth, "Bearer jv_dag_key")) {
                return http.LoopbackServer.writeResponse(std.heap.c_allocator, fd, 401, "application/json", "{\"error\":\"bad key\"}");
            }
            http.LoopbackServer.writeResponse(std.heap.c_allocator, fd, 200, "application/json",
                \\{"model":"jev-1.16.0","answers":{"route":{"type":"choice","choice":"accepted","probabilities":{"accepted":0.95,"retry":0.05},"confidence":0.95}},"usage":{"input_tokens":64,"output_tokens":0}}
            );
        }
    };
    var mock = JevMock{};
    const srv = try http.LoopbackServer.start(std.heap.c_allocator, &mock, JevMock.handle);
    defer srv.stop();

    try e.saveWorkflow(
        \\{"id":"jev-flow","nodes":[
        \\  {"id":"j1","kind":"jev","model":"typesafe-jev/jev-1.16.0","prompt":"Should this PR be accepted?","outputs":["accepted","retry"]},
        \\  {"id":"ok_node","kind":"shell","runner":"shell","prompt":"echo accepted","outputs":["done"]}
        \\],"edges":[{"from":"j1","fromPort":"accepted","to":"ok_node","label":"All checks pass"}]}
    );

    // 1. Provider configured & enabled, but dag_judge_enabled is FALSE -> fails cleanly without calling Jev.
    const cfg_off = try std.fmt.allocPrint(a,
        \\{{"jev":{{"dag_judge_enabled":false}},"model_providers":[{{"id":"typesafe-jev","api":"jev","base_url":"http://127.0.0.1:{d}","api_key":"jv_dag_key","enabled":true,"models":[{{"id":"jev-1.16.0","enabled":true}}]}}]}}
    , .{srv.port});
    defer a.free(cfg_off);
    a.free(try e.call("settings.save", cfg_off));
    const r0 = try e.start("jev-flow");
    defer r0.deinit();
    const s0 = try e.wait(r0.run().id, 15);
    defer s0.deinit();
    try std.testing.expectEqualStrings("failed", s0.run().state);
    try std.testing.expectEqual(@as(usize, 0), mock.calls.load(.acquire));

    // 2. Opt-in dag_judge_enabled = TRUE -> calls /v1/systemone and routes cleanly to `accepted` -> `ok_node`.
    a.free(try e.call("settings.patch", "{\"jev\":{\"dag_judge_enabled\":true}}"));
    const r1 = try e.start("jev-flow");
    defer r1.deinit();
    const s1 = try e.wait(r1.run().id, 15);
    defer s1.deinit();
    try std.testing.expectEqualStrings("completed", s1.run().state);
    try std.testing.expectEqual(@as(usize, 1), mock.calls.load(.acquire));

    // Cancellation must release the worker even while the server withholds its response.
    mock.hold.store(true, .release);
    defer mock.hold.store(false, .release);
    const pending = try e.start("jev-flow");
    defer pending.deinit();
    for (0..500) |_| {
        if (mock.calls.load(.acquire) == 2) break;
        io().sleep(.fromMilliseconds(10), .awake) catch {};
    } else return error.JevRequestNotStarted;
    a.free(try e.callf("dag.run.cancel", "{{\"run_id\":\"{s}\"}}", .{pending.run().id}));
    for (0..300) |_| {
        if (e.subs.dag.workers.load(.acquire) == 0) break;
        io().sleep(.fromMilliseconds(10), .awake) catch {};
    } else return error.JevWorkerNotCancelled;
}

/// Set the runtime probe map of the daemon. The executor resolves the
/// runtime executable from it (resolveRuntimeExeAlloc).
fn setProbe(e: Env, json: []const u8) !void {
    e.d.actor_mu.lockUncancelable(io());
    defer e.d.actor_mu.unlock(io());
    const copy = try e.d.allocator.dupe(u8, json);
    e.d.allocator.free(e.d.probe_json);
    e.d.probe_json = copy;
}

/// The data of `dag.run.log` for one node.
fn nodeLog(e: Env, run_id: []const u8, node_id: []const u8) ![]u8 {
    const raw = try e.callf("dag.run.log", "{{\"run_id\":\"{s}\",\"node_id\":\"{s}\"}}", .{ run_id, node_id });
    defer a.free(raw);
    const L = struct { data: []const u8 = "" };
    const p = try std.json.parseFromSlice(L, a, raw, .{ .ignore_unknown_fields = true });
    defer p.deinit();
    return a.dupe(u8, p.value.data);
}

test "dag: a claude agent node runs in the run cwd, and a failed start names the cause in the node log" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(&tmp);
    defer a.free(root);
    const e = try Env.open(root);
    defer e.close();
    try setSettings(e, "{\"sandbox\":{\"backend\":\"none\"}}");
    // A data dir that the Go daemon wrote: the headless project path is the
    // placeholder "__dag_headless__", not a directory.
    {
        e.d.actor_mu.lockUncancelable(io());
        defer e.d.actor_mu.unlock(io());
        try e.d.store.upsertProject(engine.headless_project, engine.headless_project, "{\"ID\":\"__dag_headless__\",\"Name\":\"DAG Headless\",\"Path\":\"__dag_headless__\",\"Archived\":true}");
    }
    try tmp.dir.createDirPath(io(), "work");
    try tmp.dir.createDirPath(io(), "bin");
    const work = try std.fs.path.join(a, &.{ root, "work" });
    defer a.free(work);
    try e.saveWorkflow(
        \\{"id":"ask","nodes":[{"id":"ask","kind":"agent","runner":"claude","sandbox":"host","prompt":"say OK","outputs":["done"]}],"edges":[]}
    );

    // 1. A fake claude records its working directory, reads the prompt and
    // exits without an answer. The turn runs in the run cwd.
    const cwd_file = try std.fs.path.join(a, &.{ root, "turn_cwd" });
    defer a.free(cwd_file);
    const fake = try std.fs.path.join(a, &.{ root, "bin", "claude" });
    defer a.free(fake);
    const script = try std.fmt.allocPrint(a, "#!/bin/sh\npwd -P > '{s}'\nread -r line\nexit 3\n", .{cwd_file});
    defer a.free(script);
    try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = fake, .data = script, .flags = .{ .permissions = .executable_file } });
    const probe = try std.fmt.allocPrint(a, "{{\"claude\":{{\"Path\":\"{s}\",\"Available\":true}}}}", .{fake});
    defer a.free(probe);
    try setProbe(e, probe);
    {
        const s0 = try Snap.parse(try e.callf("dag.run.start", "{{\"target\":\"ask\",\"cwd\":\"{s}\"}}", .{work}));
        defer s0.deinit();
        const s1 = try e.wait(s0.run().id, 30);
        defer s1.deinit();
        try std.testing.expectEqualStrings("failed", s1.run().state);
        const got = try tmp.dir.readFileAlloc(io(), "turn_cwd", a, .limited(4096));
        defer a.free(got);
        try std.testing.expectEqualStrings(work, std.mem.trim(u8, got, " \r\n"));
    }

    // 2. The executable exists, but its interpreter does not. The run error
    // and the node log name the interpreter, not a missing executable.
    const broken = try std.fs.path.join(a, &.{ root, "bin", "claude-broken" });
    defer a.free(broken);
    try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = broken, .data = "#!/nonexistent/kephal-sh\n", .flags = .{ .permissions = .executable_file } });
    const probe2 = try std.fmt.allocPrint(a, "{{\"claude\":{{\"Path\":\"{s}\",\"Available\":true}}}}", .{broken});
    defer a.free(probe2);
    try setProbe(e, probe2);
    {
        const s0 = try Snap.parse(try e.callf("dag.run.start", "{{\"target\":\"ask\",\"cwd\":\"{s}\"}}", .{work}));
        defer s0.deinit();
        const s1 = try e.wait(s0.run().id, 30);
        defer s1.deinit();
        try std.testing.expectEqualStrings("failed", s1.run().state);
        try std.testing.expect(std.mem.indexOf(u8, s1.run().@"error", "interpreter") != null);
        const log = try nodeLog(e, s0.run().id, "ask");
        defer a.free(log);
        try std.testing.expect(std.mem.indexOf(u8, log, "interpreter") != null);
        try std.testing.expect(std.mem.indexOf(u8, log, broken) != null);
    }

    // These two IDs normalize to the same shell directory. A failed agent
    // must not replace the previous shell output.
    try e.saveWorkflow(
        \\{"id":"logs","nodes":[{"id":"a_b","kind":"shell","prompt":"echo shell-output","outputs":["next"]},
        \\ {"id":"a/b","kind":"agent","runner":"claude","sandbox":"host","prompt":"say OK","outputs":["done"]}],
        \\ "edges":[{"from":"a_b","fromPort":"next","to":"a/b"}]}
    );
    {
        const s0 = try e.start("logs");
        defer s0.deinit();
        const s1 = try e.wait(s0.run().id, 30);
        defer s1.deinit();
        const shell = try nodeLog(e, s0.run().id, "a_b");
        defer a.free(shell);
        const agent = try nodeLog(e, s0.run().id, "a/b");
        defer a.free(agent);
        try std.testing.expectEqualStrings("shell-output", std.mem.trim(u8, shell, " \r\n"));
        try std.testing.expect(std.mem.indexOf(u8, agent, "interpreter") != null);
    }

    // 3. The run cwd does not exist. The error names the directory.
    const gone = try std.fs.path.join(a, &.{ root, "gone" });
    defer a.free(gone);
    try setProbe(e, probe);
    {
        const s0 = try Snap.parse(try e.callf("dag.run.start", "{{\"target\":\"ask\",\"cwd\":\"{s}\"}}", .{gone}));
        defer s0.deinit();
        const s1 = try e.wait(s0.run().id, 30);
        defer s1.deinit();
        try std.testing.expectEqualStrings("failed", s1.run().state);
        const log = try nodeLog(e, s0.run().id, "ask");
        defer a.free(log);
        try std.testing.expect(std.mem.indexOf(u8, log, "working directory") != null);
        try std.testing.expect(std.mem.indexOf(u8, log, gone) != null);
    }

    // An isolated project normally creates an AgenticFS checkout. A DAG
    // already selected its directory and shares it across all node kinds.
    try tmp.dir.createDirPath(io(), "project");
    try tmp.dir.writeFile(io(), .{ .sub_path = "project/file", .data = "project" });
    const project = try std.fs.path.join(a, &.{ root, "project" });
    defer a.free(project);
    {
        const json = try std.json.Stringify.valueAlloc(a, .{ .ID = "isolated", .Path = project, .WorkspaceMode = "isolated" }, .{});
        defer a.free(json);
        e.d.actor_mu.lockUncancelable(io());
        defer e.d.actor_mu.unlock(io());
        try e.d.store.upsertProject("isolated", project, json);
    }
    a.free(try e.call("agenticfs.configure", "{\"enabled\":true}"));
    try tmp.dir.deleteFile(io(), "turn_cwd");
    const start = try Snap.parse(try e.callf("dag.run.start", "{{\"target\":\"ask\",\"project_id\":\"isolated\",\"cwd\":\"{s}\"}}", .{work}));
    defer start.deinit();
    const done = try e.wait(start.run().id, 30);
    defer done.deinit();
    const actual = try tmp.dir.readFileAlloc(io(), "turn_cwd", a, .limited(4096));
    defer a.free(actual);
    try std.testing.expectEqualStrings(work, std.mem.trim(u8, actual, " \r\n"));
    const thread_id = done.parsed.value.attempts.?[0].thread_id;
    e.d.actor_mu.lockUncancelable(io());
    defer e.d.actor_mu.unlock(io());
    const dir = (try e.d.store.resolveWorkspaceDirAlloc("isolated", thread_id)).?;
    defer e.d.store.allocator.free(dir);
    try std.testing.expectEqualStrings(work, dir);
}
