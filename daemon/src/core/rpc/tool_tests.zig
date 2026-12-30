//! Bridge-level tests of the tool.*, computer.call_tool and browser.* agent tools.
//! Each test sends real MCP tools/call lines through `Bridge.handleJsonRpcLine`
//! to a real Daemon (with Subsystems) over the v2 socket, and checks what an
//! agent can observe. A turn runner hook stands in for the child CLI.
const std = @import("std");
const shared = @import("shared");
const actor = @import("../actor.zig");
const Daemon = actor.Daemon;
const Subsystems = @import("../router.zig").Subsystems;
const mcp_bridge = @import("../../mcp/bridge.zig");
const Bridge = mcp_bridge.Bridge;
const executor = @import("../../runtime/executor.zig");
const sqlite = @import("../../c_libs.zig").sqlite;
const test_tmp = @import("../../test_tmp.zig");
const Allocator = std.mem.Allocator;

const token = "0123456789012345678901234567890123456789";

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// Fake child CLI. A run stays "running" until `release` is set or the run is
/// cancelled. A completed run writes one assistant entry: "child says: <prompt>".
const Runner = struct {
    release: std.atomic.Value(bool) = .init(false),
    started: std.atomic.Value(usize) = .init(0),
    finished: std.atomic.Value(usize) = .init(0),

    fn run(ctx: ?*anyopaque, daemon: *Daemon, spec: *executor.LiveTurnSpec) void {
        const self: *Runner = @ptrCast(@alignCast(ctx.?));
        _ = self.started.fetchAdd(1, .acq_rel);
        defer _ = self.finished.fetchAdd(1, .acq_rel);
        defer {
            spec.deinit(daemon.allocator);
            daemon.allocator.destroy(spec);
            _ = daemon.active_runs.fetchSub(1, .acq_rel);
        }
        while (!self.release.load(.acquire) and !daemon.isRunCancelled(spec.run_id)) {
            io().sleep(.fromMilliseconds(5), .awake) catch {};
        }
        const cancelled = daemon.isRunCancelled(spec.run_id);
        const a = daemon.allocator;
        {
            daemon.actor_mu.lockUncancelable(io());
            defer daemon.actor_mu.unlock(io());
            if (daemon.isCurrentWriterLocked(spec.thread_id, spec.run_id, spec.epoch)) {
                if (!cancelled) {
                    const seq = daemon.store.nextTimelineSeq(spec.thread_id);
                    const eid = std.fmt.allocPrint(a, "{s}-out", .{spec.run_id}) catch return;
                    defer a.free(eid);
                    const text = std.fmt.allocPrint(a, "child says: {s}", .{spec.prompt}) catch return;
                    defer a.free(text);
                    const entry = std.json.Stringify.valueAlloc(a, .{ .ID = eid, .ThreadID = spec.thread_id, .RunID = spec.run_id, .Seq = seq, .Kind = "assistant", .Text = text, .Status = "completed" }, .{}) catch return;
                    defer a.free(entry);
                    daemon.store.upsertTimelineEntry(eid, spec.thread_id, spec.run_id, seq, entry) catch {};
                }
                const state = if (cancelled) "cancelled" else "completed";
                const body = std.fmt.allocPrint(a, "{{\"ID\":\"{s}\",\"ThreadID\":\"{s}\",\"Kind\":\"agent\",\"State\":\"{s}\",\"Epoch\":{d}}}", .{ spec.run_id, spec.thread_id, state, spec.epoch }) catch return;
                defer a.free(body);
                daemon.store.updateRunJson(spec.run_id, state, body) catch {};
            }
        }
        daemon.finishThreadLeaseAndDrain(spec.thread_id, spec.run_id, spec.epoch);
    }

    /// Waits until every started run has ended (the daemon must outlive its workers).
    fn settle(self: *Runner) void {
        self.release.store(true, .release);
        var n: usize = 0;
        while (n < 2000) : (n += 1) {
            if (self.finished.load(.acquire) == self.started.load(.acquire)) return;
            io().sleep(.fromMilliseconds(5), .awake) catch {};
        }
    }
};

/// A daemon that serves v2 frames on `dir`, the same way `Daemon.serve` does.
const Env = struct {
    a: Allocator,
    dir: []const u8,
    d: *Daemon,
    subs: *Subsystems,
    runner: Runner = .{},
    ln: shared.transport.Listener,
    stop: std.atomic.Value(bool) = .init(false),
    acceptor: ?std.Thread = null,
    conns: [8]?std.Thread = @splat(null),
    project_id: []u8 = &.{},

    fn create(a: Allocator, dir: []const u8) !*Env {
        const env = try a.create(Env);
        errdefer a.destroy(env);
        const d = try Daemon.init(a, ":memory:", "0.2.0-zig", "release:1:1", "/tmp/kephal-zig");
        errdefer d.deinit();
        const subs = try Subsystems.init(a, "0.2.0-zig", ":memory:", "", &d.store);
        errdefer subs.deinit();
        subs.attach(d);
        env.* = .{ .a = a, .dir = dir, .d = d, .subs = subs, .ln = try shared.transport.Listener.bind(a, dir) };
        d.turn_runner_hook = Runner.run;
        d.turn_runner_hook_ctx = &env.runner;
        env.acceptor = try std.Thread.spawn(.{}, acceptLoop, .{env});
        env.project_id = try env.openProject("/tmp/kephal-b1-tools", "B1");
        return env;
    }

    fn destroy(env: *Env) void {
        const a = env.a;
        env.runner.settle();
        env.stop.store(true, .release);
        if (shared.transport.Conn.dial(a, env.dir)) |c| {
            var conn = c;
            conn.close(a);
        } else |_| {}
        if (env.acceptor) |t| t.join();
        for (env.conns) |t| if (t) |th| th.join();
        env.ln.close();
        a.free(env.project_id);
        env.subs.deinit();
        env.d.deinit();
        a.destroy(env);
    }

    fn acceptLoop(env: *Env) void {
        var i: usize = 0;
        while (!env.stop.load(.acquire)) {
            var conn = env.ln.accept() catch return;
            if (env.stop.load(.acquire) or i == env.conns.len) {
                conn.close(env.a);
                if (env.stop.load(.acquire)) return;
                continue;
            }
            env.conns[i] = std.Thread.spawn(.{}, serveConn, .{ env, conn }) catch {
                conn.close(env.a);
                continue;
            };
            i += 1;
        }
    }

    fn serveConn(env: *Env, conn_in: shared.transport.Conn) void {
        const a = env.a;
        var conn = conn_in;
        defer conn.close(a);
        const sniff = conn.sniffPrefix() catch return;
        if (sniff.version != .v2) return;
        var prefix: ?[4]u8 = sniff.first4;
        while (true) {
            const msg = conn.readV2FrameWithPrefix(a, prefix) catch return;
            prefix = null;
            switch (msg.header.kind) {
                .ping => conn.writeV2Frame(a, .{ .kind = .pong, .codec = .raw_bytes, .stream_id = msg.header.stream_id, .body_len = 0 }, "") catch return,
                .req => {
                    const req = shared.frame.V2Request.decode(msg.body) catch return;
                    if (env.d.dispatchRpc(req.method, req.command_id, req.params, true)) |res| {
                        defer res.deinit(a);
                        conn.writeV2Frame(a, .{ .kind = .res_ok, .codec = res.codec, .stream_id = msg.header.stream_id, .body_len = @intCast(res.body.len) }, res.body) catch return;
                    } else |err| {
                        const body = (shared.frame.V2Error{ .code = "operation_failed", .message = @errorName(err) }).encodeAlloc(a) catch return;
                        defer a.free(body);
                        conn.writeV2Frame(a, .{ .kind = .res_err, .codec = .raw_bytes, .stream_id = msg.header.stream_id, .body_len = @intCast(body.len) }, body) catch return;
                    }
                },
                else => {},
            }
        }
    }

    fn rpc(env: *Env, method: []const u8, params: []const u8) ![]u8 {
        const res = try env.d.dispatchRpc(method, "", params, false);
        defer res.deinit(env.a);
        return env.a.dupe(u8, res.body);
    }

    fn idOf(env: *Env, body: []const u8) ![]u8 {
        const parsed = try std.json.parseFromSlice(std.json.Value, env.a, body, .{});
        defer parsed.deinit();
        const v = parsed.value.object.get("ID") orelse return error.NoId;
        return env.a.dupe(u8, v.string);
    }

    fn openProject(env: *Env, path: []const u8, name: []const u8) ![]u8 {
        const params = try std.fmt.allocPrint(env.a, "{{\"Path\":\"{s}\",\"Name\":\"{s}\"}}", .{ path, name });
        defer env.a.free(params);
        const body = try env.rpc("project.open", params);
        defer env.a.free(body);
        return env.idOf(body);
    }

    fn createThread(env: *Env, project_id: []const u8, title: []const u8) ![]u8 {
        const params = try std.fmt.allocPrint(env.a, "{{\"ProjectID\":\"{s}\",\"Title\":\"{s}\",\"Runtime\":\"codex\"}}", .{ project_id, title });
        defer env.a.free(params);
        const body = try env.rpc("thread.create", params);
        defer env.a.free(body);
        return env.idOf(body);
    }

    /// Starts a run on the thread; the fake runner keeps it running.
    fn startRun(env: *Env, thread_id: []const u8) ![]u8 {
        const params = try std.fmt.allocPrint(env.a, "{{\"ThreadID\":\"{s}\",\"Text\":\"parent turn\"}}", .{thread_id});
        defer env.a.free(params);
        const body = try env.rpc("run.send", params);
        defer env.a.free(body);
        return env.idOf(body);
    }

    fn bridge(env: *Env, mode: mcp_bridge.Mode, thread_id: []const u8) Bridge {
        return .{ .allocator = env.a, .mode = mode, .data_dir = env.dir, .token = token, .thread_id = thread_id };
    }
};

/// What tools/call returned to the agent: the text content and the isError flag.
const ToolReply = struct {
    text: []u8,
    is_error: bool,

    fn deinit(self: ToolReply, a: Allocator) void {
        a.free(self.text);
    }

    fn has(self: ToolReply, needle: []const u8) bool {
        return std.mem.indexOf(u8, self.text, needle) != null;
    }
};

fn callTool(b: *Bridge, name: []const u8, args_json: []const u8) !ToolReply {
    const a = b.allocator;
    const line = try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{{\"name\":\"{s}\",\"arguments\":{s}}}}}", .{ name, args_json });
    defer a.free(line);
    const resp = (try b.handleJsonRpcLine(line)) orelse return error.NoReply;
    defer a.free(resp);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, resp, .{});
    defer parsed.deinit();
    const result = parsed.value.object.get("result") orelse return error.NoResult;
    const content = result.object.get("content").?.array.items[0].object.get("text").?.string;
    const is_error = if (result.object.get("isError")) |v| v.bool else false;
    return .{ .text = try a.dupe(u8, content), .is_error = is_error };
}

/// One field of a JSON object reply (strings only).
fn field(a: Allocator, json: []const u8, key: []const u8) ![]u8 {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, json, .{});
    defer parsed.deinit();
    const v = parsed.value.object.get(key) orelse return error.NoField;
    return a.dupe(u8, v.string);
}

fn waitUntil(cond: anytype, ctx: anytype) bool {
    var n: usize = 0;
    while (n < 2000) : (n += 1) {
        if (cond(ctx)) return true;
        io().sleep(.fromMilliseconds(5), .awake) catch {};
    }
    return false;
}

fn releaseLater(r: *Runner) void {
    io().sleep(.fromMilliseconds(150), .awake) catch {};
    r.release.store(true, .release);
}

test "skill_catalog rechecks switches in an active session and ignores supplied runtime and paths" {
    const t = std.testing;
    const a = t.allocator;
    const rc = @import("runtime_commands.zig");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, ".agents/skills/demo");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".agents/skills/demo/SKILL.md", .data = "---\nname: sample\ndescription: allowed-metadata\n---\nnever-send-body" });
    try tmp.dir.createDirPath(t.io, ".agents/skills/__public");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".agents/skills/__public/SKILL.md", .data = "---\nname: public-name\n---\nnever-send-body" });
    try tmp.dir.createDirPath(t.io, ".agents/skills/hidden");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".agents/skills/hidden/SKILL.md", .data = "---\nname: __hidden\n---\nnever-send-body" });
    const home = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(home);
    rc.home_override = home;
    defer rc.home_override = null;
    const env = try Env.create(a, test_tmp.path("skill-catalog"));
    defer env.destroy();
    const parent = try env.createThread(env.project_id, "Skills");
    defer a.free(parent);
    const run = try env.startRun(parent);
    defer a.free(run);
    var b = env.bridge(.workspace, parent);
    defer b.deinit();
    const before = try callTool(&b, "skill_catalog", "{}");
    defer before.deinit(a);
    try t.expect(!before.is_error and before.has("shared:demo") and before.has("allowed-metadata") and !before.has("never-send-body"));
    try t.expect(before.has("shared:__public") and before.has("public-name"));
    try t.expect(!before.has("hidden"));
    {
        env.d.actor_mu.lockUncancelable(io());
        defer env.d.actor_mu.unlock(io());
        if (env.d.extensions_settings_json) |s| a.free(s);
        env.d.extensions_settings_json = try a.dupe(u8,
            \\{"shared_skill_overrides":{"shared:demo":{"runtimes":["opencode"]}}}
        );
    }
    const after = try callTool(&b, "skill_catalog",
        \\{"key":"shared:demo","Runtime":"opencode","ThreadID":"another","Worktree":"untrusted"}
    );
    defer after.deinit(a);
    try t.expect(!after.is_error and after.has("\"skills\":[]") and !after.has("demo"));
    {
        env.d.actor_mu.lockUncancelable(io());
        defer env.d.actor_mu.unlock(io());
        a.free(env.d.extensions_settings_json.?);
        env.d.extensions_settings_json = null;
    }
    const again = try callTool(&b, "skill_catalog", "{\"key\":\"shared:demo\"}");
    defer again.deinit(a);
    try t.expect(!again.is_error and again.has("allowed-metadata"));
}

// -- tool.thread_list --------------------------------------------------------

test "bridge thread_list shows the caller and its project siblings with claimed files" {
    const a = std.testing.allocator;
    const env = try Env.create(a, test_tmp.path("b1-thread-list"));
    defer env.destroy();
    const parent = try env.createThread(env.project_id, "Parent");
    defer a.free(parent);
    const sib = try env.createThread(env.project_id, "Sibling");
    defer a.free(sib);
    const other_proj = try env.openProject("/tmp/kephal-b1-other", "Other");
    defer a.free(other_proj);
    const outsider = try env.createThread(other_proj, "Outsider");
    defer a.free(outsider);

    const claim = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\",\"Paths\":[\"src/a.zig\"]}}", .{sib});
    defer a.free(claim);
    a.free(try env.rpc("tool.session_claim_files", claim));

    var b = env.bridge(.workspace, parent);
    defer b.deinit();
    const r = try callTool(&b, "thread_list", "{}");
    defer r.deinit(a);
    try std.testing.expect(!r.is_error);
    try std.testing.expect(r.has(sib));
    try std.testing.expect(r.has("\"IsSelf\":true"));
    try std.testing.expect(r.has("src/a.zig"));
    try std.testing.expect(!r.has(outsider));
}

// -- tool.task_status --------------------------------------------------------

test "bridge task_status returns a handoff task to its participants only" {
    const a = std.testing.allocator;
    const env = try Env.create(a, test_tmp.path("b1-task-status"));
    defer env.destroy();
    const src = try env.createThread(env.project_id, "Source");
    defer a.free(src);
    const dst = try env.createThread(env.project_id, "Target");
    defer a.free(dst);
    const worker = try env.createThread(env.project_id, "Worker");
    defer a.free(worker);
    const other = try env.createThread(env.project_id, "Other");
    defer a.free(other);

    const sql = try std.fmt.allocPrintSentinel(a, "INSERT INTO tasks(id,source_thread_id,target_thread_id,worker_thread_id,ordinal,data) VALUES('task-1','{s}','{s}','{s}',1,'{{\"ID\":\"task-1\",\"State\":\"open\",\"Contract\":\"ship it\"}}')", .{ src, dst, worker }, 0);
    defer a.free(sql);
    try std.testing.expectEqual(@as(c_int, 0), sqlite.sqlite3_exec(env.d.store.db, sql.ptr, null, null, null));

    var b = env.bridge(.workspace, dst);
    defer b.deinit();
    const r = try callTool(&b, "task_status", "{\"task_id\":\"task-1\"}");
    defer r.deinit(a);
    try std.testing.expect(!r.is_error);
    try std.testing.expect(r.has("ship it"));

    var ob = env.bridge(.workspace, other);
    defer ob.deinit();
    const denied = try callTool(&ob, "task_status", "{\"task_id\":\"task-1\"}");
    defer denied.deinit(a);
    try std.testing.expect(denied.is_error);
}

// -- tool.artifact_publish / tool.artifact_read -------------------------------

test "bridge artifact_publish stores numbered revisions that read back" {
    const a = std.testing.allocator;
    const env = try Env.create(a, test_tmp.path("b1-artifact-publish"));
    defer env.destroy();
    const t = try env.createThread(env.project_id, "Writer");
    defer a.free(t);
    a.free(try env.startRun(t));

    var b = env.bridge(.workspace, t);
    defer b.deinit();
    const r1 = try callTool(&b, "artifact_publish", "{\"name\":\"plan\",\"content\":\"step one\",\"kind\":\"markdown\"}");
    defer r1.deinit(a);
    try std.testing.expect(!r1.is_error);
    try std.testing.expect(r1.has("\"Revision\":1"));
    const r2 = try callTool(&b, "artifact_publish", "{\"name\":\"plan\",\"content\":\"step two\"}");
    defer r2.deinit(a);
    try std.testing.expect(r2.has("\"Revision\":2"));

    const latest = try callTool(&b, "artifact_read", "{\"name\":\"plan\"}");
    defer latest.deinit(a);
    try std.testing.expect(!latest.is_error);
    try std.testing.expect(latest.has("step two"));
    const id = try field(a, r1.text, "ArtifactID");
    defer a.free(id);
    const args = try std.fmt.allocPrint(a, "{{\"id\":\"{s}\"}}", .{id});
    defer a.free(args);
    const by_id = try callTool(&b, "artifact_read", args);
    defer by_id.deinit(a);
    try std.testing.expect(by_id.has("step one"));
}

test "bridge artifact_read lets a sibling read by owner and keeps other projects out" {
    const a = std.testing.allocator;
    const env = try Env.create(a, test_tmp.path("b1-artifact-read"));
    defer env.destroy();
    const owner = try env.createThread(env.project_id, "Owner");
    defer a.free(owner);
    const sib = try env.createThread(env.project_id, "Sibling");
    defer a.free(sib);
    const other_proj = try env.openProject("/tmp/kephal-b1-other2", "Other");
    defer a.free(other_proj);
    const outsider = try env.createThread(other_proj, "Outsider");
    defer a.free(outsider);
    a.free(try env.startRun(owner));

    var ob = env.bridge(.workspace, owner);
    defer ob.deinit();
    const pubr = try callTool(&ob, "artifact_publish", "{\"name\":\"notes\",\"content\":\"shared facts\"}");
    defer pubr.deinit(a);
    try std.testing.expect(!pubr.is_error);

    const args = try std.fmt.allocPrint(a, "{{\"owner\":\"{s}\",\"name\":\"notes\",\"revision\":1}}", .{owner});
    defer a.free(args);
    var sb = env.bridge(.workspace, sib);
    defer sb.deinit();
    const r = try callTool(&sb, "artifact_read", args);
    defer r.deinit(a);
    try std.testing.expect(!r.is_error);
    try std.testing.expect(r.has("shared facts"));

    var xb = env.bridge(.workspace, outsider);
    defer xb.deinit();
    const denied = try callTool(&xb, "artifact_read", args);
    defer denied.deinit(a);
    try std.testing.expect(denied.is_error);
}

// -- tool.ask_user -----------------------------------------------------------

const AskCall = struct {
    b: *Bridge,
    tool: []const u8 = "ask_user",
    args: []const u8,
    reply: ?ToolReply = null,
    fn run(self: *AskCall) void {
        self.reply = callTool(self.b, self.tool, self.args) catch null;
    }
};

fn pendingAskIdAlloc(env: *Env) !?[]u8 {
    return pendingCardIdAlloc(env, "item/tool/requestUserInput");
}

fn pendingCardIdAlloc(env: *Env, method: []const u8) !?[]u8 {
    env.d.actor_mu.lockUncancelable(io());
    defer env.d.actor_mu.unlock(io());
    const rows = try env.d.store.cachedApprovals();
    const parsed = try std.json.parseFromSlice(std.json.Value, env.a, rows, .{});
    defer parsed.deinit();
    for (parsed.value.array.items) |row| {
        const m = row.object.get("Method") orelse continue;
        if (!std.mem.eql(u8, m.string, method)) continue;
        return try env.a.dupe(u8, row.object.get("ID").?.string);
    }
    return null;
}

test "bridge ask_user blocks until the GUI answers and returns the answers" {
    const a = std.testing.allocator;
    const env = try Env.create(a, test_tmp.path("b1-ask-answer"));
    defer env.destroy();
    const t = try env.createThread(env.project_id, "Asker");
    defer a.free(t);
    a.free(try env.startRun(t));

    var b = env.bridge(.workspace, t);
    defer b.deinit();
    var call: AskCall = .{ .b = &b, .args = "{\"questions\":[{\"id\":\"q1\",\"question\":\"Pick one\",\"options\":[{\"label\":\"A\"},{\"label\":\"B\"}]}],\"timeout_seconds\":30}" };
    const th = try std.Thread.spawn(.{}, AskCall.run, .{&call});

    var ask_id: ?[]u8 = null;
    var n: usize = 0;
    while (ask_id == null and n < 2000) : (n += 1) {
        ask_id = try pendingAskIdAlloc(env);
        if (ask_id == null) io().sleep(.fromMilliseconds(5), .awake) catch {};
    }
    const id = ask_id orelse {
        th.join();
        return error.QuestionNeverShown;
    };
    defer a.free(id);
    try std.testing.expect(call.reply == null); // still waiting for the person

    const decide = try std.fmt.allocPrint(a, "{{\"ID\":\"{s}\",\"Decision\":\"answer:{{\\\"q1\\\":[\\\"B\\\"]}}\"}}", .{id});
    defer a.free(decide);
    a.free(try env.rpc("approval.decide", decide));
    th.join();

    const r = call.reply orelse return error.NoReply;
    defer r.deinit(a);
    try std.testing.expect(!r.is_error);
    try std.testing.expect(r.has("\"Status\":\"answered\""));
    try std.testing.expect(r.has("\"q1\":[\"B\"]"));
    const still = try pendingAskIdAlloc(env);
    try std.testing.expect(still == null);
}

test "bridge ask_user normalizes string options, default ids, allow_custom and returns Summary and Details" {
    const a = std.testing.allocator;
    const env = try Env.create(a, test_tmp.path("b1-ask-normalize"));
    defer env.destroy();
    const t = try env.createThread(env.project_id, "Asker");
    defer a.free(t);
    a.free(try env.startRun(t));

    var b = env.bridge(.workspace, t);
    defer b.deinit();
    var call: AskCall = .{
        .b = &b,
        .args = "{\"questions\":[{\"question\":\"Which runtime?\",\"options\":[\"Codex\",\"AGY\"],\"multi_select\":true}],\"timeout_seconds\":30}",
    };
    const th = try std.Thread.spawn(.{}, AskCall.run, .{&call});
    var ask_id: ?[]u8 = null;
    var n: usize = 0;
    while (ask_id == null and n < 2000) : (n += 1) {
        ask_id = try pendingAskIdAlloc(env);
        if (ask_id == null) io().sleep(.fromMilliseconds(5), .awake) catch {};
    }
    const id = ask_id orelse {
        th.join();
        return error.QuestionNeverShown;
    };
    defer a.free(id);

    // Verify stored approval summary was normalized with default id, option objects, isOther=true, multiSelect=true.
    {
        env.d.actor_mu.lockUncancelable(io());
        defer env.d.actor_mu.unlock(io());
        const rows = try env.d.store.queryRawJsonArray("SELECT data FROM approvals WHERE id=?", &.{id});
        defer a.free(rows);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, rows, .{});
        defer parsed.deinit();
        const summary_str = parsed.value.array.items[0].object.get("Summary").?.string;
        try std.testing.expect(std.mem.indexOf(u8, summary_str, "\"id\":\"q1\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, summary_str, "\"label\":\"Codex\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, summary_str, "\"label\":\"AGY\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, summary_str, "\"isOther\":true") != null);
        try std.testing.expect(std.mem.indexOf(u8, summary_str, "\"multiSelect\":true") != null);
    }

    const decide = try std.fmt.allocPrint(a, "{{\"ID\":\"{s}\",\"Decision\":\"answer:{{\\\"q1\\\":[\\\"Codex\\\",\\\"AGY\\\"]}}\"}}", .{id});
    defer a.free(decide);
    a.free(try env.rpc("approval.decide", decide));
    th.join();
    const r = call.reply orelse return error.NoReply;
    defer r.deinit(a);
    try std.testing.expect(!r.is_error);
    try std.testing.expect(r.has("\"Status\":\"answered\""));
    try std.testing.expect(r.has("\"q1\":[\"Codex\",\"AGY\"]"));
    try std.testing.expect(r.has("\"Summary\":"));
    try std.testing.expect(r.has("\"Details\":"));
}

test "daemon shutdown cancels pending user input without waiting for its deadline" {
    const a = std.testing.allocator;
    const env = try Env.create(a, test_tmp.path("b1-ask-shutdown"));
    defer env.destroy();
    const t = try env.createThread(env.project_id, "Asker");
    defer a.free(t);
    a.free(try env.startRun(t));
    var b = env.bridge(.workspace, t);
    defer b.deinit();
    var call: AskCall = .{ .b = &b, .args = "{\"questions\":[{\"question\":\"Continue?\"}],\"timeout_seconds\":10}" };
    {
        const th = try std.Thread.spawn(.{}, AskCall.run, .{&call});
        defer th.join();
        defer env.d.stopping.store(true, .release);
        try std.testing.expect(waitUntil(struct {
            fn pending(e: *Env) bool {
                const id = (pendingAskIdAlloc(e) catch null) orelse return false;
                e.a.free(id);
                return true;
            }
        }.pending, env));
    }
    const r = call.reply orelse return error.NoReply;
    defer r.deinit(a);
    try std.testing.expect(r.has("\"Status\":\"cancelled\""));
    try std.testing.expect(try pendingAskIdAlloc(env) == null);
}

test "bridge ask_user expires when nobody answers before the timeout" {
    const a = std.testing.allocator;
    const env = try Env.create(a, test_tmp.path("b1-ask-timeout"));
    defer env.destroy();
    const t = try env.createThread(env.project_id, "Asker");
    defer a.free(t);
    a.free(try env.startRun(t));

    var b = env.bridge(.workspace, t);
    defer b.deinit();
    const r = try callTool(&b, "ask_user", "{\"questions\":[{\"id\":\"q1\",\"question\":\"Anyone?\"}],\"timeout_seconds\":1}");
    defer r.deinit(a);
    try std.testing.expect(!r.is_error);
    try std.testing.expect(r.has("\"Status\":\"expired\""));
    try std.testing.expect(r.has("\"TimedOut\":true"));
    const still = try pendingAskIdAlloc(env);
    try std.testing.expect(still == null);
}

/// A tools/call line on the bridge that records the raw reply line (null
/// when the bridge sends no reply).
const RawCall = struct {
    b: *Bridge,
    line: []const u8,
    reply: ?[]u8 = null,
    failed: bool = false,

    fn run(self: *RawCall) void {
        self.reply = self.b.handleJsonRpcLine(self.line) catch blk: {
            self.failed = true;
            break :blk null;
        };
    }
};

test "bridge ask_user ends without a reply when the MCP client cancels the request (Go tool.ask_user_cancel)" {
    const a = std.testing.allocator;
    const env = try Env.create(a, test_tmp.path("b1-ask-cancel"));
    defer env.destroy();
    const t = try env.createThread(env.project_id, "Asker");
    defer a.free(t);
    a.free(try env.startRun(t));

    var b = env.bridge(.workspace, t);
    defer b.deinit();
    // An agent cannot set AskID: the bridge replaces it.
    var call: RawCall = .{ .b = &b, .line = "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"ask_user\",\"arguments\":{\"AskID\":\"00000000000000000000000000000000\",\"questions\":[{\"id\":\"q1\",\"question\":\"Pick\"}],\"timeout_seconds\":30}}}" };
    const th = try std.Thread.spawn(.{}, RawCall.run, .{&call});
    var ask_id: ?[]u8 = null;
    var n: usize = 0;
    while (ask_id == null and n < 2000) : (n += 1) {
        ask_id = try pendingAskIdAlloc(env);
        if (ask_id == null) io().sleep(.fromMilliseconds(5), .awake) catch {};
    }
    const id = ask_id orelse {
        b.cancelRequest(null);
        th.join();
        return error.QuestionNeverShown;
    };
    defer a.free(id);
    try std.testing.expect(!std.mem.eql(u8, id, "00000000000000000000000000000000"));

    // A cancel for another request and a cancel of a foreign session change nothing.
    try std.testing.expectEqual(@as(?[]u8, null), try b.handleJsonRpcLine("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":8}}"));
    const other = try env.createThread(env.project_id, "Other");
    defer a.free(other);
    const foreign = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\",\"ID\":\"{s}\"}}", .{ other, id });
    defer a.free(foreign);
    a.free(try env.rpc("tool.ask_user_cancel", foreign));
    io().sleep(.fromMilliseconds(100), .awake) catch {};
    const still = try pendingAskIdAlloc(env);
    try std.testing.expect(still != null);
    if (still) |s| a.free(s);
    try std.testing.expectEqual(@as(?[]u8, null), call.reply);

    // The cancel of this request ends the wait; MCP gets no reply.
    try std.testing.expect(b.handleCancelLine("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":7,\"reason\":\"user interrupt\"}}"));
    th.join();
    try std.testing.expect(!call.failed);
    try std.testing.expectEqual(@as(?[]u8, null), call.reply);
    const gone = try pendingAskIdAlloc(env);
    try std.testing.expectEqual(@as(?[]u8, null), gone);

    // The approval row ends as cancelled, so the GUI card closes.
    env.d.actor_mu.lockUncancelable(io());
    defer env.d.actor_mu.unlock(io());
    const rows = try env.d.store.queryRawJsonArray("SELECT json_object('s',state) FROM approvals WHERE id=?", &.{id});
    defer a.free(rows);
    try std.testing.expect(std.mem.indexOf(u8, rows, "\"s\":\"cancelled\"") != null);
}

test "the bridge ignores a notifications/cancelled line when no ask_user call waits" {
    const a = std.testing.allocator;
    var b: Bridge = .{ .allocator = a, .mode = .workspace, .data_dir = "/nonexistent", .token = token, .thread_id = "t" };
    defer b.deinit();
    try std.testing.expect(b.handleCancelLine("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":1}}"));
    try std.testing.expect(!b.handleCancelLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"ask_user\",\"arguments\":{\"text\":\"notifications/cancelled\"}}}"));
    try std.testing.expectEqual(@as(?[]u8, null), try b.handleJsonRpcLine("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\"}"));
}

// -- tool.subagent_* ---------------------------------------------------------

fn childThreadExists(env: *Env, reply: ToolReply) !bool {
    const child = try field(env.a, reply.text, "ThreadID");
    defer env.a.free(child);
    env.d.actor_mu.lockUncancelable(io());
    defer env.d.actor_mu.unlock(io());
    const row = try env.d.store.getThreadJsonAlloc(child);
    defer if (row) |r| env.a.free(r);
    return row != null;
}

/// The first subagent record of a Subagents list reply.
fn firstSubagentId(a: Allocator, json: []const u8) ![]u8 {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, json, .{});
    defer parsed.deinit();
    const subs = parsed.value.object.get("Subagents").?.array.items;
    return a.dupe(u8, subs[0].object.get("ID").?.string);
}

test "bridge delegate_task starts a child session and waits for its output" {
    const a = std.testing.allocator;
    const env = try Env.create(a, test_tmp.path("b1-subagent-start"));
    defer env.destroy();
    const parent = try env.createThread(env.project_id, "Parent");
    defer a.free(parent);

    var b = env.bridge(.workspace, parent);
    defer b.deinit();
    const rel = try std.Thread.spawn(.{}, releaseLater, .{&env.runner});
    const r = try callTool(&b, "delegate_task", "{\"agent\":\"codex\",\"prompt\":\"count files\",\"timeout_seconds\":30}");
    defer r.deinit(a);
    rel.join();
    try std.testing.expect(!r.is_error);
    try std.testing.expect(r.has("\"Done\":true"));
    try std.testing.expect(r.has("child says: count files"));
    const id = try firstSubagentId(a, r.text);
    defer a.free(id);
    const status_args = try std.fmt.allocPrint(a, "{{\"id\":\"{s}\"}}", .{id});
    defer a.free(status_args);
    const st = try callTool(&b, "subagent_status", status_args);
    defer st.deinit(a);
    try std.testing.expect(try childThreadExists(env, st));
}

test "bridge subagent_wait times out on a running child, then returns once it ends" {
    const a = std.testing.allocator;
    const env = try Env.create(a, test_tmp.path("b1-subagent-wait"));
    defer env.destroy();
    const parent = try env.createThread(env.project_id, "Parent");
    defer a.free(parent);

    var b = env.bridge(.workspace, parent);
    defer b.deinit();
    const s = try callTool(&b, "delegate_task", "{\"agent\":\"codex\",\"prompt\":\"slow job\",\"background\":true}");
    defer s.deinit(a);
    try std.testing.expect(!s.is_error);
    try std.testing.expect(s.has("\"Done\":false"));

    const timed = try callTool(&b, "subagent_wait", "{\"timeout_seconds\":1}");
    defer timed.deinit(a);
    try std.testing.expect(!timed.is_error);
    try std.testing.expect(timed.has("\"Done\":false"));
    try std.testing.expect(timed.has("\"TimedOut\":true"));

    const rel = try std.Thread.spawn(.{}, releaseLater, .{&env.runner});
    const done = try callTool(&b, "subagent_wait", "{\"timeout_seconds\":30}");
    defer done.deinit(a);
    rel.join();
    try std.testing.expect(done.has("\"Done\":true"));
    try std.testing.expect(done.has("\"TimedOut\":false"));
    try std.testing.expect(done.has("child says: slow job"));
}

test "bridge subagent_status reports running, then completed with output" {
    const a = std.testing.allocator;
    const env = try Env.create(a, test_tmp.path("b1-subagent-status"));
    defer env.destroy();
    const parent = try env.createThread(env.project_id, "Parent");
    defer a.free(parent);

    var b = env.bridge(.workspace, parent);
    defer b.deinit();
    const s = try callTool(&b, "delegate_task", "{\"agent\":\"codex\",\"prompt\":\"audit\",\"background\":true}");
    defer s.deinit(a);
    const id = try firstSubagentId(a, s.text);
    defer a.free(id);
    const args = try std.fmt.allocPrint(a, "{{\"id\":\"{s}\"}}", .{id});
    defer a.free(args);

    const running = try callTool(&b, "subagent_status", args);
    defer running.deinit(a);
    try std.testing.expect(!running.is_error);
    try std.testing.expect(running.has("\"State\":\"running\""));

    env.runner.release.store(true, .release);
    const w = try callTool(&b, "subagent_wait", "{\"timeout_seconds\":30}");
    defer w.deinit(a);
    const done = try callTool(&b, "subagent_status", args);
    defer done.deinit(a);
    try std.testing.expect(done.has("\"State\":\"completed\""));
    try std.testing.expect(done.has("child says: audit"));

    var other = env.bridge(.workspace, "no-such-thread");
    defer other.deinit();
    const denied = try callTool(&other, "subagent_status", args);
    defer denied.deinit(a);
    try std.testing.expect(denied.is_error);
}

fn expectChildClosed(env: *Env, tid: []const u8, expected: bool) !void {
    const a = std.testing.allocator;
    env.d.actor_mu.lockUncancelable(io());
    defer env.d.actor_mu.unlock(io());
    const raw = (try env.d.store.getThreadJsonAlloc(tid)).?;
    defer a.free(raw);
    const child = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
    defer child.deinit();
    try std.testing.expectEqual(expected, child.value.object.get("SubagentClosed").?.bool);
}

test "bridge subagent_followup sends a new prompt to the same child session" {
    const a = std.testing.allocator;
    const env = try Env.create(a, test_tmp.path("b1-subagent-followup"));
    defer env.destroy();
    const parent = try env.createThread(env.project_id, "Parent");
    defer a.free(parent);
    env.runner.release.store(true, .release);

    var b = env.bridge(.workspace, parent);
    defer b.deinit();
    const s = try callTool(&b, "delegate_task", "{\"agent\":\"codex\",\"prompt\":\"first\",\"timeout_seconds\":30}");
    defer s.deinit(a);
    try std.testing.expect(s.has("child says: first"));
    const id = try firstSubagentId(a, s.text);
    defer a.free(id);
    const p1 = try std.json.parseFromSlice(std.json.Value, a, s.text, .{});
    defer p1.deinit();
    const c1 = p1.value.object.get("Subagents").?.array.items[0].object.get("ThreadID").?.string;
    try expectChildClosed(env, c1, true);

    env.runner.release.store(false, .release);
    const args = try std.fmt.allocPrint(a, "{{\"id\":\"{s}\",\"prompt\":\"second\"}}", .{id});
    defer a.free(args);
    const f = try callTool(&b, "subagent_followup", args);
    defer f.deinit(a);
    try std.testing.expect(!f.is_error);
    try expectChildClosed(env, c1, false);
    env.runner.release.store(true, .release);

    const w = try callTool(&b, "subagent_wait", "{\"timeout_seconds\":30}");
    defer w.deinit(a);
    try std.testing.expect(w.has("\"Done\":true"));
    try std.testing.expect(w.has("child says: second"));
    try std.testing.expect(!w.has("child says: first"));

    // Same child thread before and after the follow-up.
    const p2 = try std.json.parseFromSlice(std.json.Value, a, w.text, .{});
    defer p2.deinit();
    const c2 = p2.value.object.get("Subagents").?.array.items[0].object.get("ThreadID").?.string;
    try std.testing.expectEqualStrings(c1, c2);
    try expectChildClosed(env, c2, true);
}

test "bridge subagent_cancel stops a running child" {
    const a = std.testing.allocator;
    const env = try Env.create(a, test_tmp.path("b1-subagent-cancel"));
    defer env.destroy();
    const parent = try env.createThread(env.project_id, "Parent");
    defer a.free(parent);

    var b = env.bridge(.workspace, parent);
    defer b.deinit();
    const s = try callTool(&b, "delegate_task", "{\"agent\":\"codex\",\"prompt\":\"forever\",\"background\":true}");
    defer s.deinit(a);
    const id = try firstSubagentId(a, s.text);
    defer a.free(id);
    const args = try std.fmt.allocPrint(a, "{{\"id\":\"{s}\"}}", .{id});
    defer a.free(args);

    const c = try callTool(&b, "subagent_cancel", args);
    defer c.deinit(a);
    try std.testing.expect(!c.is_error);
    const w = try callTool(&b, "subagent_wait", "{\"timeout_seconds\":10}");
    defer w.deinit(a);
    try std.testing.expect(w.has("\"Done\":true"));
    try std.testing.expect(w.has("\"State\":\"cancelled\""));
    try std.testing.expect(!w.has("child says"));
}

// -- browser.list_tools / browser.call_tool -----------------------------------

test "bridge browser list_tools returns the agent browser tools with filter" {
    const a = std.testing.allocator;
    const env = try Env.create(a, test_tmp.path("b1-browser-list"));
    defer env.destroy();
    var b = env.bridge(.browser, "t-browser");
    defer b.deinit();
    const all = try callTool(&b, "list_tools", "{}");
    defer all.deinit(a);
    try std.testing.expect(!all.is_error);
    try std.testing.expect(all.has("\"browser_open\""));
    try std.testing.expect(all.has("\"workflow\""));
    try std.testing.expect(!all.has("\"inputSchema\""));
    const one = try callTool(&b, "list_tools", "{\"names\":[\"browser_snapshot\"]}");
    defer one.deinit(a);
    try std.testing.expect(one.has("\"browser_snapshot\""));
    try std.testing.expect(one.has("\"inputSchema\""));
    try std.testing.expect(one.has("\"offset\"") and one.has("\"role\""));
    try std.testing.expect(!one.has("\"browser_open\""));
    const actions = try callTool(&b, "list_tools", "{\"names\":[\"browser_click\",\"browser_type\"]}");
    defer actions.deinit(a);
    try std.testing.expect(actions.has("\"expect\"") and actions.has("\"timeout_ms\""));
}

test "bridge browser call_tool opens, lists and closes a tab of the calling session" {
    const a = std.testing.allocator;
    const env = try Env.create(a, test_tmp.path("b1-browser-call"));
    defer env.destroy();
    var b = env.bridge(.browser, "t-browser");
    defer b.deinit();

    const opened = try callTool(&b, "call_tool", "{\"name\":\"browser_open\",\"args\":{\"url\":\"https://example.com/b1\"}}");
    defer opened.deinit(a);
    try std.testing.expect(!opened.is_error);
    try std.testing.expect(opened.has("\"ok\":true"));
    try std.testing.expect(opened.has("\"tab_id\":1"));

    const st = try callTool(&b, "call_tool", "{\"name\":\"browser_status\",\"args\":{}}");
    defer st.deinit(a);
    try std.testing.expect(st.has("https://example.com/b1"));

    var other = env.bridge(.browser, "t-other");
    defer other.deinit();
    const hidden = try callTool(&other, "call_tool", "{\"name\":\"browser_status\",\"args\":{}}");
    defer hidden.deinit(a);
    try std.testing.expect(hidden.has("\"tabs\":[]") and !hidden.has("https://example.com/b1"));
    const stale = try callTool(&b, "call_tool", "{\"name\":\"browser_click\",\"args\":{\"tab_id\":1,\"ref\":\"e123\"}}");
    defer stale.deinit(a);
    try std.testing.expect(stale.is_error and stale.has("REF_NOT_FOUND"));
    const foreign = try callTool(&other, "call_tool", "{\"name\":\"browser_close\",\"ThreadID\":\"t-browser\",\"Token\":\"override\",\"args\":{\"tab_id\":1}}");
    defer foreign.deinit(a);
    try std.testing.expect(foreign.is_error);
    try std.testing.expect(foreign.has("TAB_NOT_FOUND"));

    const closed = try callTool(&b, "call_tool", "{\"name\":\"browser_close\",\"args\":{\"tab_id\":1}}");
    defer closed.deinit(a);
    try std.testing.expect(closed.has("\"ok\":true"));
    const st2 = try callTool(&b, "call_tool", "{\"name\":\"browser_status\",\"args\":{}}");
    defer st2.deinit(a);
    try std.testing.expect(!st2.has("https://example.com/b1"));

    const unknown = try callTool(&b, "call_tool", "{\"name\":\"browser_teleport\",\"args\":{}}");
    defer unknown.deinit(a);
    try std.testing.expect(unknown.has("UNKNOWN_TOOL"));
}

// -- computer.call_tool ------------------------------------------------------

const fake_driver =
    \\#!/bin/sh
    \\[ "$1" = "mcp" ] || exit 2
    \\while IFS= read -r line; do
    \\  case "$line" in
    \\    *'"id":1'*) echo '{"jsonrpc":"2.0","id":1,"result":{"capabilities":{}}}' ;;
    \\    *'"tools/call"'*) echo '{"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"text","text":"apps: Finder"}]}}' ;;
    \\  esac
    \\done
    \\
;

fn setSettings(env: *Env, json: []const u8) !void {
    env.d.actor_mu.lockUncancelable(io());
    defer env.d.actor_mu.unlock(io());
    const next = try env.a.dupe(u8, json);
    env.a.free(env.d.settings_json);
    env.d.settings_json = next;
}

test "bridge computer call_tool runs one tool on the driver" {
    // The fake driver is a /bin/sh script. Windows cannot run it as a driver process.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const env = try Env.create(a, test_tmp.path("b1-computer-call"));
    defer env.destroy();
    var b = env.bridge(.computer, "t-cua");
    defer b.deinit();

    const off = try callTool(&b, "call_tool", "{\"name\":\"list_apps\",\"args\":{}}");
    defer off.deinit(a);
    try std.testing.expect(off.has("DISABLED"));

    const drv = test_tmp.path("b1-fake-cua-driver");
    {
        var f = try std.Io.Dir.cwd().createFile(io(), drv, .{});
        defer f.close(io());
        try f.writeStreamingAll(io(), fake_driver);
        try f.setPermissions(io(), .executable_file);
    }
    defer std.Io.Dir.cwd().deleteFile(io(), drv) catch {};
    const drv_settings = try std.fmt.allocPrint(a, "{{\"settings\":{{\"computer_use\":{{\"enabled\":true,\"driver_path\":\"{s}\"}}}}}}", .{drv});
    defer a.free(drv_settings);
    try setSettings(env, drv_settings);

    const r = try callTool(&b, "call_tool", "{\"name\":\"list_apps\",\"args\":{}}");
    defer r.deinit(a);
    try std.testing.expect(!r.is_error);
    try std.testing.expect(r.has("\"ok\":true"));
    try std.testing.expect(r.has("apps: Finder"));

    if (@import("builtin").os.tag == .macos) {
        const legacy = try callTool(&b, "call_tool", "{\"name\":\"click\",\"args\":{\"pid\":10,\"window_id\":101}}");
        defer legacy.deinit(a);
        try std.testing.expect(legacy.is_error and legacy.has("BACKGROUND_UNAVAILABLE"));
        const no_run = try callTool(&b, "call_tool", "{\"name\":\"bring_to_front\",\"args\":{\"pid\":10}}");
        defer no_run.deinit(a);
        try std.testing.expect(no_run.is_error and no_run.has("FOREGROUND_NOT_APPROVED"));
    }

    const unknown = try callTool(&b, "call_tool", "{\"name\":\"fly_drone\",\"args\":{}}");
    defer unknown.deinit(a);
    try std.testing.expect(unknown.has("UNKNOWN_TOOL"));
    try std.testing.expect(unknown.is_error);
}

const stateful_strict_driver =
    \\#!/bin/sh
    \\[ "$1" = "mcp" ] || exit 2
    \\calls=0
    \\while IFS= read -r line; do
    \\  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
    \\  case "$line" in
    \\    *'"method":"initialize"'*)
    \\      echo "{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{\"capabilities\":{\"tools\":{}}}}"
    \\      ;;
    \\    *'"method":"tools/list"'*)
    \\      echo "{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{\"tools\":[{\"name\":\"list_windows\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"on_screen_only\":{\"type\":\"boolean\"}},\"additionalProperties\":false}},{\"name\":\"click\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"pid\":{\"type\":\"integer\"},\"window_id\":{\"type\":\"integer\"},\"element_token\":{\"type\":\"string\"},\"delivery_mode\":{\"type\":\"string\"}},\"additionalProperties\":false}},{\"name\":\"get_window_state\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"pid\":{\"type\":\"integer\"},\"window_id\":{\"type\":\"integer\"},\"include_screenshot\":{\"type\":\"boolean\"},\"max_elements\":{\"type\":\"integer\"},\"max_depth\":{\"type\":\"integer\"},\"tree_format\":{\"type\":\"string\"}},\"additionalProperties\":false}}]}}"
    \\      ;;
    \\    *'"name":"list_windows"'*)
    \\      calls=$((calls + 1))
    \\      case "$line" in
    \\        *session_goal*|*process_name*|*query*|*workspace_root*)
    \\          echo "{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{\"isError\":true,\"content\":[{\"type\":\"text\",\"text\":\"unexpected host-only arg\"}]}}"
    \\          ;;
    \\        *)
    \\          echo "{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"{\\\"calls\\\":$calls,\\\"windows\\\":[{\\\"pid\\\":10,\\\"window_id\\\":101,\\\"app_name\\\":\\\"Kephal\\\",\\\"title\\\":\\\"Kephal Workbench\\\"},{\\\"pid\\\":20,\\\"window_id\\\":202,\\\"app_name\\\":\\\"Notes\\\",\\\"title\\\":\\\"Scratchpad\\\"}]}\"}]}}"
    \\          ;;
    \\      esac
    \\      ;;
    \\    *'"name":"click"'*)
    \\      calls=$((calls + 1))
    \\      case "$line" in
    \\        *observe*|*element_index*)
    \\          echo "{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{\"isError\":true,\"content\":[{\"type\":\"text\",\"text\":\"unexpected facade arg\"}]}}"
    \\          ;;
    \\        *'"delivery_mode":"foreground"'*)
    \\          echo "{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"foreground call=$calls\"}]}}"
    \\          ;;
    \\        *'"element_token":"strict"'*'"delivery_mode":"background"'*)
    \\          echo "{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"background call=$calls\"}]}}"
    \\          ;;
    \\        *'"element_token":"snap1:3"'*)
    \\          echo "{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"clicked call=$calls\"}]}}"
    \\          ;;
    \\        *)
    \\          echo "{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{\"isError\":true,\"content\":[{\"type\":\"text\",\"text\":\"missing synthesized token\"}]}}"
    \\          ;;
    \\      esac
    \\      ;;
    \\    *'"name":"verify_state"'*)
    \\      echo "{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{\"isError\":true,\"content\":[{\"type\":\"text\",\"text\":\"state unavailable\"}]}}"
    \\      ;;
    \\    *'"name":"get_window_state"'*)
    \\      calls=$((calls + 1))
    \\      echo "{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"obs-snapshot call=$calls\"}]}}"
    \\      ;;
    \\  esac
    \\done
    \\
;

test "bridge computer facade adapts args, filters windows host-side, blocks lock hotkeys, and attaches observe readback" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const env = try Env.create(a, test_tmp.path("b1-computer-facade"));
    defer env.destroy();
    var b = env.bridge(.computer, "t-cua-facade");
    defer b.deinit();

    const drv = test_tmp.path("b1-strict-cua-driver");
    {
        var f = try std.Io.Dir.cwd().createFile(io(), drv, .{});
        defer f.close(io());
        try f.writeStreamingAll(io(), stateful_strict_driver);
        try f.setPermissions(io(), .executable_file);
    }
    defer std.Io.Dir.cwd().deleteFile(io(), drv) catch {};
    const drv_settings = try std.fmt.allocPrint(a, "{{\"settings\":{{\"computer_use\":{{\"enabled\":true,\"driver_path\":\"{s}\"}}}}}}", .{drv});
    defer a.free(drv_settings);
    try setSettings(env, drv_settings);

    // 1. Hotkey blocklist blocks session lock shortcuts before calling driver.
    const lock = try callTool(&b, "call_tool", "{\"name\":\"hotkey\",\"args\":{\"pid\":10,\"keys\":[\"Command\",\"Control\",\"Q\"]}}");
    defer lock.deinit(a);
    try std.testing.expect(lock.is_error);
    try std.testing.expect(lock.has("HOTKEY_BLOCKED"));

    // 2. list_windows strips session_goal + app/query before driver and filters host-side.
    const lw = try callTool(&b, "call_tool", "{\"name\":\"list_windows\",\"args\":{\"session_goal\":\"Verify UI\",\"app\":\"Kephal\",\"query\":\"Workbench\"}}");
    defer lw.deinit(a);
    try std.testing.expect(!lw.is_error);
    try std.testing.expect(lw.has("Kephal Workbench"));
    try std.testing.expect(!lw.has("Scratchpad"));
    try std.testing.expect(lw.has("\\\"calls\\\":1"));

    // 3. click adapts element_index+snapshot_id -> element_token, drops observe,
    //    reuses the SAME live driver process (call=2), and auto-observes get_window_state (call=3).
    const ck = try callTool(&b, "call_tool", "{\"name\":\"click\",\"args\":{\"pid\":10,\"window_id\":101,\"snapshot_id\":\"snap1\",\"element_index\":3,\"delivery_mode\":\"background\",\"observe\":{}}}");
    defer ck.deinit(a);
    try std.testing.expect(!ck.is_error);
    try std.testing.expect(ck.has("clicked call=2"));
    try std.testing.expect(ck.has("\"observation\":"));
    try std.testing.expect(ck.has("obs-snapshot call=3"));

    const refused = try callTool(&b, "call_tool", "{\"name\":\"click\",\"args\":{\"pid\":10,\"window_id\":101,\"observe\":{}}}");
    defer refused.deinit(a);
    try std.testing.expect(refused.is_error);
    try std.testing.expect(refused.has("missing synthesized token"));
    try std.testing.expect(!refused.has("observation"));

    const unverified = try callTool(&b, "call_tool", "{\"name\":\"click\",\"args\":{\"pid\":10,\"window_id\":101,\"element_token\":\"snap1:3\",\"postcondition\":[{\"kind\":\"window_exists\"}]}}");
    defer unverified.deinit(a);
    try std.testing.expect(unverified.is_error);
    try std.testing.expect(unverified.has("READBACK_FAILED"));
    try std.testing.expect(unverified.has("clicked call=5"));
    try std.testing.expect(unverified.has("state unavailable"));

    // 4. list_tools returns compact index + workflow guidance.
    const lt = try callTool(&b, "list_tools", "{}");
    defer lt.deinit(a);
    try std.testing.expect(!lt.is_error);
    try std.testing.expect(lt.has("\"workflow\":"));
    try std.testing.expect(lt.has("\"enabled\":true"));
}

test "macOS foreground approval is per action and cancelled or rejected requests never reach the driver" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const a = std.testing.allocator;
    const env = try Env.create(a, test_tmp.path("b1-cua-approval"));
    defer env.destroy();
    const thread = try env.createThread(env.project_id, "Desktop");
    defer a.free(thread);
    a.free(try env.startRun(thread));
    var b = env.bridge(.computer, thread);
    defer b.deinit();
    const drv = test_tmp.path("b1-cua-approval-driver");
    {
        var f = try std.Io.Dir.cwd().createFile(io(), drv, .{});
        defer f.close(io());
        try f.writeStreamingAll(io(), stateful_strict_driver);
        try f.setPermissions(io(), .executable_file);
    }
    defer std.Io.Dir.cwd().deleteFile(io(), drv) catch {};
    const settings = try std.json.Stringify.valueAlloc(a, .{ .computer_use = .{ .enabled = true, .driver_path = drv } }, .{});
    defer a.free(settings);
    try setSettings(env, settings);

    const click =
        \\{"name":"click","args":{"pid":10,"window_id":101,"element_token":"strict"}}
    ;
    const mac = @import("../../cua/macos_input.zig");
    mac.test_active_pid = 10;
    defer mac.test_active_pid = null;
    const blocked = try callTool(&b, "call_tool", click);
    defer blocked.deinit(a);
    try std.testing.expect(blocked.is_error and blocked.has("USER_INPUT_ACTIVE"));
    mac.test_active_pid = 11;
    const bg = try callTool(&b, "call_tool", click);
    defer bg.deinit(a);
    try std.testing.expect(bg.has("background call=1"));
    mac.test_active_pid = null;

    for ([_][]const u8{ "acceptForSession", "accept", "decline", "cancel" }) |choice| {
        var call: AskCall = .{
            .b = &b,
            .tool = "call_tool",
            .args =
            \\{"name":"click","args":{"pid":10,"window_id":101,"delivery_mode":"foreground","x":20,"y":10,"approved":true}}
            ,
        };
        const th = try std.Thread.spawn(.{}, AskCall.run, .{&call});
        var pending: ?[]u8 = null;
        for (0..600) |_| {
            pending = try pendingCardIdAlloc(env, "computer.foreground");
            if (pending != null) break;
            io().sleep(.fromMilliseconds(5), .awake) catch {};
        }
        const id = pending orelse {
            b.cancelRequest(null);
            th.join();
            if (call.reply) |r| r.deinit(a);
            return error.ForegroundCardNeverShown;
        };
        defer a.free(id);
        if (std.mem.eql(u8, choice, "cancel")) {
            b.cancelRequest(null);
            th.join();
            try std.testing.expect(call.reply == null);
        } else {
            const decision = try std.json.Stringify.valueAlloc(a, .{ .ID = id, .Decision = choice }, .{});
            defer a.free(decision);
            a.free(try env.rpc("approval.decide", decision));
            th.join();
            const reply = call.reply orelse return error.NoReply;
            defer reply.deinit(a);
            if (std.mem.eql(u8, choice, "accept")) {
                try std.testing.expect(!reply.is_error and reply.has("foreground call=2"));
            } else try std.testing.expect(reply.is_error and reply.has("FOREGROUND_NOT_APPROVED"));
        }
    }
    const again = try callTool(&b, "call_tool", click);
    defer again.deinit(a);
    try std.testing.expect(again.has("background call=3"));
}

// -- seams with the restart guard and thread delete ----------------------------

fn activeRunsZero(env: *Env) bool {
    return env.d.active_runs.load(.acquire) == 0;
}

test "seam: a running subagent blocks prepare_restart; a draining daemon refuses subagent and ask_user tools" {
    const a = std.testing.allocator;
    const env = try Env.create(a, test_tmp.path("m1-drain"));
    defer env.destroy();
    const parent = try env.createThread(env.project_id, "Parent");
    defer a.free(parent);
    var b = env.bridge(.workspace, parent);
    defer b.deinit();
    const s = try callTool(&b, "delegate_task", "{\"agent\":\"codex\",\"prompt\":\"long job\",\"background\":true}");
    defer s.deinit(a);
    try std.testing.expect(!s.is_error);
    const id = try firstSubagentId(a, s.text);
    defer a.free(id);
    // The child run is live work.
    try std.testing.expectError(error.DaemonBusy, env.d.dispatchRpc("daemon.prepare_restart", "", "", false));
    env.runner.release.store(true, .release);
    const w = try callTool(&b, "subagent_wait", "{\"timeout_seconds\":30}");
    defer w.deinit(a);
    try std.testing.expect(w.has("\"Done\":true"));
    try std.testing.expect(waitUntil(activeRunsZero, env));
    const ok = try env.d.dispatchRpc("daemon.prepare_restart", "", "", false);
    ok.deinit(env.d.allocator);
    try std.testing.expect(env.d.draining.load(.acquire));

    const start_args = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\",\"agent\":\"codex\",\"prompt\":\"more\"}}", .{parent});
    defer a.free(start_args);
    try std.testing.expectError(error.DaemonRestarting, env.d.dispatchRpc("tool.subagent_start", "", start_args, false));
    const ask_args = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\",\"questions\":[]}}", .{parent});
    defer a.free(ask_args);
    try std.testing.expectError(error.DaemonRestarting, env.d.dispatchRpc("tool.ask_user", "", ask_args, false));
    // The agent sees the refusal as a tool error, not a hang.
    const r = try callTool(&b, "delegate_task", "{\"agent\":\"codex\",\"prompt\":\"more\"}");
    defer r.deinit(a);
    try std.testing.expect(r.is_error);
    // A blocking handler that passed the entry check before the drain started
    // starts its child run through handleCoreLocked; that path refuses too.
    const send_args = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\",\"Text\":\"late\"}}", .{parent});
    defer a.free(send_args);
    {
        env.d.actor_mu.lockUncancelable(io());
        defer env.d.actor_mu.unlock(io());
        try std.testing.expectError(error.DaemonRestarting, env.d.handleCoreLocked("run.send", "", send_args, false));
    }
    // Reads still work.
    const st_args = try std.fmt.allocPrint(a, "{{\"id\":\"{s}\"}}", .{id});
    defer a.free(st_args);
    const st = try callTool(&b, "subagent_status", st_args);
    defer st.deinit(a);
    try std.testing.expect(!st.is_error);
}

test "seam: thread.delete refuses a thread with a pending ask_user question" {
    const a = std.testing.allocator;
    const env = try Env.create(a, test_tmp.path("m1-ask-delete"));
    defer env.destroy();
    const t = try env.createThread(env.project_id, "Asker");
    defer a.free(t);
    a.free(try env.startRun(t));
    var b = env.bridge(.workspace, t);
    defer b.deinit();
    var call: AskCall = .{ .b = &b, .args = "{\"questions\":[{\"id\":\"q1\",\"question\":\"Keep?\",\"options\":[{\"label\":\"A\"}]}],\"timeout_seconds\":30}" };
    const th = try std.Thread.spawn(.{}, AskCall.run, .{&call});
    var ask_id: ?[]u8 = null;
    var n: usize = 0;
    while (ask_id == null and n < 2000) : (n += 1) {
        ask_id = try pendingAskIdAlloc(env);
        if (ask_id == null) io().sleep(.fromMilliseconds(5), .awake) catch {};
    }
    const id = ask_id orelse {
        th.join();
        return error.QuestionNeverShown;
    };
    defer a.free(id);
    const del_args = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\"}}", .{t});
    defer a.free(del_args);
    try std.testing.expectError(error.ThreadRunning, env.d.dispatchRpc("thread.delete", "", del_args, false));
    // The question is still open after the refusal.
    const still = try pendingAskIdAlloc(env);
    try std.testing.expect(still != null);
    if (still) |x| a.free(x);
    const decide = try std.fmt.allocPrint(a, "{{\"ID\":\"{s}\",\"Decision\":\"decline\"}}", .{id});
    defer a.free(decide);
    a.free(try env.rpc("approval.decide", decide));
    th.join();
    const r = call.reply orelse return error.NoReply;
    r.deinit(a);
    env.runner.settle();
    try std.testing.expect(waitUntil(activeRunsZero, env));
    // With the run over, the delete goes through and takes the approval row with it.
    const ok = try env.d.dispatchRpc("thread.delete", "", del_args, false);
    ok.deinit(env.d.allocator);
    const gone = try pendingAskIdAlloc(env);
    try std.testing.expect(gone == null);
}

test "seam: thread.delete of a subagent parent keeps the child; a deleted child reads as missing" {
    const a = std.testing.allocator;
    const env = try Env.create(a, test_tmp.path("m1-sub-delete"));
    defer env.destroy();
    const parent = try env.createThread(env.project_id, "Parent");
    defer a.free(parent);
    var b = env.bridge(.workspace, parent);
    defer b.deinit();
    env.runner.release.store(true, .release);
    const s = try callTool(&b, "delegate_task", "{\"agent\":\"codex\",\"prompt\":\"short job\",\"timeout_seconds\":30}");
    defer s.deinit(a);
    try std.testing.expect(s.has("\"Done\":true"));
    const id = try firstSubagentId(a, s.text);
    defer a.free(id);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, s.text, .{});
    defer parsed.deinit();
    const child = parsed.value.object.get("Subagents").?.array.items[0].object.get("ThreadID").?.string;
    try std.testing.expect(waitUntil(activeRunsZero, env));

    const del_parent = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\"}}", .{parent});
    defer a.free(del_parent);
    const r1 = try env.d.dispatchRpc("thread.delete", "", del_parent, false);
    r1.deinit(env.d.allocator);
    {
        env.d.actor_mu.lockUncancelable(io());
        defer env.d.actor_mu.unlock(io());
        const row = try env.d.store.getThreadJsonAlloc(child);
        try std.testing.expect(row != null);
        if (row) |x| a.free(x);
    }
    const del_child = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\"}}", .{child});
    defer a.free(del_child);
    const r2 = try env.d.dispatchRpc("thread.delete", "", del_child, false);
    r2.deinit(env.d.allocator);
    const st_args = try std.fmt.allocPrint(a, "{{\"id\":\"{s}\"}}", .{id});
    defer a.free(st_args);
    const st = try callTool(&b, "subagent_status", st_args);
    defer st.deinit(a);
    try std.testing.expect(!st.is_error);
    try std.testing.expect(st.has("\"State\":\"missing\""));
    // A missing child has ended, so subagent_wait returns at once.
    const w_args = try std.fmt.allocPrint(a, "{{\"ids\":[\"{s}\"],\"timeout_seconds\":30}}", .{id});
    defer a.free(w_args);
    const w = try callTool(&b, "subagent_wait", w_args);
    defer w.deinit(a);
    try std.testing.expect(w.has("\"Done\":true"));
    try std.testing.expect(w.has("\"TimedOut\":false"));
}

// -- tool.thread_history_search / tool.thread_history_read -------------------

test "bridge thread_history_search and thread_history_read retrieve omitted history with pagination" {
    const a = std.testing.allocator;
    const env = try Env.create(a, test_tmp.path("b1-thread-history"));
    defer env.destroy();
    const tid = try env.createThread(env.project_id, "HistThread");
    defer a.free(tid);

    {
        env.d.actor_mu.lockUncancelable(io());
        defer env.d.actor_mu.unlock(io());
        try env.d.store.upsertTimelineEntry("h1", tid, "r1", 1, "{\"ID\":\"h1\",\"RunID\":\"r1\",\"Runtime\":\"codex\",\"Seq\":1,\"Kind\":\"input\",\"Text\":\"Design rate limiter in token_bucket.zig with burst 64\"}");
        try env.d.store.upsertTimelineEntry("h2", tid, "r1", 2, "{\"ID\":\"h2\",\"RunID\":\"r1\",\"Runtime\":\"codex\",\"Seq\":2,\"Kind\":\"thinking\",\"Text\":\"secret thinking token_bucket.zig should not appear\"}");
        try env.d.store.upsertTimelineEntry("h3", tid, "r1", 3, "{\"ID\":\"h3\",\"RunID\":\"r1\",\"Runtime\":\"codex\",\"Seq\":3,\"Kind\":\"tool\",\"Title\":\"bash zig build test\",\"Status\":\"failed\",\"OutputTail\":\"FAIL token_bucket_test: expected 64 got 32\"}");
        try env.d.store.upsertTimelineEntry("h4", tid, "r1", 4, "{\"ID\":\"h4\",\"RunID\":\"r1\",\"Runtime\":\"codex\",\"Seq\":4,\"Kind\":\"assistant\",\"Text\":\"Patched burst ceiling to 64 and verified tests pass.\"}");
    }

    var b = env.bridge(.workspace, tid);
    defer b.deinit();

    // 1. Search by keyword finds seq 1 and seq 3, excludes thinking (seq 2).
    const sr = try callTool(&b, "thread_history_search", "{\"query\":\"token_bucket\"}");
    defer sr.deinit(a);
    try std.testing.expect(!sr.is_error);
    try std.testing.expect(sr.has("\"seq\":1"));
    try std.testing.expect(sr.has("\"seq\":3"));
    try std.testing.expect(!sr.has("secret thinking"));

    // 2. Read specific seqs [3, 4] returns full tool OutputTail and assistant reply.
    const rd = try callTool(&b, "thread_history_read", "{\"seqs\":[3,4]}");
    defer rd.deinit(a);
    try std.testing.expect(!rd.is_error);
    try std.testing.expect(rd.has("expected 64 got 32"));
    try std.testing.expect(rd.has("Patched burst ceiling to 64"));

    // 3. Paging with small max_chars_per_item returns next_offset for continuation.
    const long_text = try a.alloc(u8, 600);
    defer a.free(long_text);
    @memset(long_text, 'A');
    @memcpy(long_text[588..600], "TAIL_END_999");
    const h5 = try std.fmt.allocPrint(a, "{{\"ID\":\"h5\",\"RunID\":\"r2\",\"Runtime\":\"pi\",\"Seq\":5,\"Kind\":\"assistant\",\"Text\":\"{s}\"}}", .{long_text});
    defer a.free(h5);
    {
        env.d.actor_mu.lockUncancelable(io());
        defer env.d.actor_mu.unlock(io());
        try env.d.store.upsertTimelineEntry("h5", tid, "r2", 5, h5);
    }
    const p1 = try callTool(&b, "thread_history_read", "{\"seqs\":[5],\"max_chars_per_item\":256,\"offset\":0}");
    defer p1.deinit(a);
    try std.testing.expect(!p1.is_error);
    try std.testing.expect(p1.has("\"next_offset\":256"));
    try std.testing.expect(!p1.has("TAIL_END_999"));

    const p2 = try callTool(&b, "thread_history_read", "{\"seqs\":[5],\"max_chars_per_item\":400,\"offset\":256}");
    defer p2.deinit(a);
    try std.testing.expect(!p2.is_error);
    try std.testing.expect(p2.has("TAIL_END_999"));
}

test "bridge thread_history_search and thread_history_read paginate across >1000-entry threads" {
    const a = std.testing.allocator;
    const env = try Env.create(a, test_tmp.path("b1-thread-history-long"));
    defer env.destroy();
    const tid = try env.createThread(env.project_id, "LongHistThread");
    defer a.free(tid);

    {
        env.d.actor_mu.lockUncancelable(io());
        defer env.d.actor_mu.unlock(io());
        // Insert 1,150 rows directly inside one transaction so search/read must cross page boundaries.
        try @import("../../c_libs.zig").sqlite.exec(env.d.store.db, "BEGIN IMMEDIATE");
        errdefer @import("../../c_libs.zig").sqlite.exec(env.d.store.db, "ROLLBACK") catch {};
        var s: i64 = 1;
        while (s <= 1150) : (s += 1) {
            var id_buf: [24]u8 = undefined;
            const id = std.fmt.bufPrint(&id_buf, "e{d}", .{s}) catch unreachable;
            const body = if (s == 3)
                "{\"ID\":\"e3\",\"Seq\":3,\"Kind\":\"input\",\"Text\":\"NEEDLE_LONG_HISTORY earliest seq 3\"}"
            else if (s == 600)
                "{\"ID\":\"e600\",\"Seq\":600,\"Kind\":\"assistant\",\"Text\":\"MIDDLE_MARKER seq 600\"}"
            else if (s == 1140)
                "{\"ID\":\"e1140\",\"Seq\":1140,\"Kind\":\"assistant\",\"Text\":\"NEEDLE_LONG_HISTORY latest seq 1140\"}"
            else
                try std.fmt.allocPrint(a, "{{\"ID\":\"{s}\",\"Seq\":{d},\"Kind\":\"assistant\",\"Text\":\"filler row\"}}", .{ id, s });
            defer if (s != 3 and s != 600 and s != 1140) a.free(body);
            try env.d.store.upsertTimelineEntry(id, tid, "r1", s, body);
        }
        try @import("../../c_libs.zig").sqlite.exec(env.d.store.db, "COMMIT");
    }

    var b = env.bridge(.workspace, tid);
    defer b.deinit();

    // Search must page past the 1,000-entry first page and find both seq 3 and seq 1140.
    const sr = try callTool(&b, "thread_history_search", "{\"query\":\"NEEDLE_LONG_HISTORY\"}");
    defer sr.deinit(a);
    try std.testing.expect(!sr.is_error);
    try std.testing.expect(sr.has("\"total_matches\":2"));
    try std.testing.expect(sr.has("\"seq\":3"));
    try std.testing.expect(sr.has("\"seq\":1140"));

    // Read widely spaced seqs [3, 600, 1140] (span > 500) must return all three without dropping seq 3.
    const rd = try callTool(&b, "thread_history_read", "{\"seqs\":[3,600,1140]}");
    defer rd.deinit(a);
    try std.testing.expect(!rd.is_error);
    try std.testing.expect(rd.has("earliest seq 3"));
    try std.testing.expect(rd.has("MIDDLE_MARKER seq 600"));
    try std.testing.expect(rd.has("latest seq 1140"));
}

test "bridge delegate_task sets ParentThreadID/Role and subagent_close releases completed claims" {
    const a = std.testing.allocator;
    const env = try Env.create(a, test_tmp.path("b1-subagent-close"));
    defer env.destroy();
    const parent = try env.createThread(env.project_id, "Parent");
    defer a.free(parent);

    var b = env.bridge(.workspace, parent);
    defer b.deinit();

    // Start a read-only background subagent so we can verify its thread metadata & active claim.
    const started = try callTool(&b, "delegate_task", "{\"agent\":\"codex\",\"prompt\":\"check tree\",\"read_only\":true,\"background\":true}");
    defer started.deinit(a);
    try std.testing.expect(!started.is_error);
    const parsed_start = try std.json.parseFromSlice(std.json.Value, a, started.text, .{});
    defer parsed_start.deinit();
    const first_sub = parsed_start.value.object.get("Subagents").?.array.items[0].object;
    const sub_id = first_sub.get("ID").?.string;
    const child_tid = first_sub.get("ThreadID").?.string;

    // Persisted child thread must carry ParentThreadID and Role = "subagent-readonly".
    const child_raw = blk: {
        env.d.actor_mu.lockUncancelable(io());
        defer env.d.actor_mu.unlock(io());
        break :blk (try env.d.store.getThreadJsonAlloc(child_tid)).?;
    };
    defer a.free(child_raw);
    const child_obj = try std.json.parseFromSlice(std.json.Value, a, child_raw, .{});
    defer child_obj.deinit();
    try std.testing.expectEqualStrings(parent, child_obj.value.object.get("ParentThreadID").?.string);
    try std.testing.expectEqualStrings("subagent-readonly", child_obj.value.object.get("Role").?.string);

    // Simulate the child holding a file claim while running.
    var child_bridge = env.bridge(.workspace, child_tid);
    defer child_bridge.deinit();
    const claim = try callTool(&child_bridge, "session_claim_files", "{\"paths\":[\"gui/src/views/workbench/sidebar.zig\"],\"note\":\"inspect\"}");
    defer claim.deinit(a);
    try std.testing.expect(claim.has("\"ok\":true"));

    // Finish the child run and wait; completion proactively marks Closed=true and frees claims.
    env.runner.release.store(true, .release);
    const waited = try callTool(&b, "subagent_wait", "{\"timeout_seconds\":30}");
    defer waited.deinit(a);
    try std.testing.expect(waited.has("\"Done\":true"));
    try std.testing.expect(waited.has("\"Closed\":true"));
    try expectChildClosed(env, child_tid, true);

    // Parent can now claim the same file immediately without conflict.
    const reclaim = try callTool(&b, "session_claim_files", "{\"paths\":[\"gui/src/views/workbench/sidebar.zig\"],\"note\":\"parent edit\"}");
    defer reclaim.deinit(a);
    try std.testing.expect(reclaim.has("\"ok\":true"));

    // Explicit subagent_close on a running background subagent stops and closes it cleanly.
    env.runner.release.store(false, .release);
    const bg2 = try callTool(&b, "delegate_task", "{\"agent\":\"codex\",\"prompt\":\"second worker\",\"background\":true}");
    defer bg2.deinit(a);
    try std.testing.expect(!bg2.is_error);
    const id2 = try firstSubagentId(a, bg2.text);
    defer a.free(id2);
    const close_args = try std.fmt.allocPrint(a, "{{\"ids\":[\"{s}\",\"{s}\"]}}", .{ sub_id, id2 });
    defer a.free(close_args);
    const closed = try callTool(&b, "subagent_close", close_args);
    defer closed.deinit(a);
    try std.testing.expect(!closed.is_error);
    try std.testing.expect(closed.has("\"ok\":true"));
    try std.testing.expect(closed.has(id2));
    const second = try std.json.parseFromSlice(std.json.Value, a, bg2.text, .{});
    defer second.deinit();
    try expectChildClosed(env, second.value.object.get("Subagents").?.array.items[0].object.get("ThreadID").?.string, true);
}
