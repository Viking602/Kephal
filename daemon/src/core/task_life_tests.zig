//! Tests of the handoff task lifecycle (task_life.zig) through the real
//! dispatch path: task.delegate creates the task, a fake turn runner plays the
//! worker, a shell command verifies the worktree, and a fake claude script
//! reviews it.

const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
const actor = @import("actor.zig");
const Daemon = actor.Daemon;
const Subsystems = @import("router.zig").Subsystems;
const executor = @import("../runtime/executor.zig");
const workspace = @import("../workspace/workspace.zig");
const Allocator = std.mem.Allocator;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn sleepMs(ms: i64) void {
    io().sleep(.fromMilliseconds(ms), .awake) catch {};
}

fn run(a: Allocator, cwd: []const u8, argv: []const []const u8) !void {
    const out = try workspace.runCommand(a, cwd, argv);
    defer out.deinit(a);
    if (out.exit_code != 0) {
        std.debug.print("{s}\n{s}\n", .{ out.stdout, out.stderr });
        return error.CommandFailed;
    }
}

fn writeFile(dir: []const u8, name: []const u8, data: []const u8) !void {
    var buf: [1024]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, name });
    try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = path, .data = data });
}

fn readFileAlloc(a: Allocator, dir: []const u8, name: []const u8) ![]u8 {
    const path = try std.fs.path.join(a, &.{ dir, name });
    defer a.free(path);
    return std.Io.Dir.cwd().readFileAlloc(io(), path, a, .limited(1 << 20));
}

/// Reviewer stand-in: one stream-json result per call. The first N calls
/// (file "revisions") request a revision, later calls accept.
const fake_claude =
    \\#!/bin/sh
    \\dir=$(dirname "$0")
    \\printf '%s\n' "$@" > "$dir/claude-args"
    \\cat > "$dir/claude-stdin"
    \\if [ -f "$dir/hold" ]; then while [ ! -f "$dir/go" ]; do sleep 0.05; done; fi
    \\n=$(cat "$dir/reviews" 2>/dev/null || echo 0); n=$((n+1)); echo "$n" > "$dir/reviews"
    \\want=$(cat "$dir/revisions" 2>/dev/null || echo 0)
    \\if [ "$n" -le "$want" ]; then
    \\  echo '{"type":"result","subtype":"success","session_id":"review-session","structured_output":{"decision":"revision_requested","findings":[{"file":"fixture.txt","line":1,"issue":"Round '"$n"' needs another pass"}]}}'
    \\else
    \\  echo '{"type":"result","subtype":"success","session_id":"review-session","structured_output":{"decision":"accepted","findings":[]}}'
    \\fi
    \\
;

/// Fake turn runner. A worker turn (cwd in data/worktrees) waits for the gate,
/// writes the fixture, and completes. Other turns complete at once.
const Runner = struct {
    gate: std.atomic.Value(bool) = .init(true),
    worker_turns: std.atomic.Value(u32) = .init(0),

    fn runFixture(self: *Runner, d: *Daemon, spec: *executor.LiveTurnSpec) !void {
        // The hook replaces the executor. Follow its actual checkout path
        // before touching files, including for a parked AgenticFS worker.
        try @import("agentic.zig").prepareTurn(d, spec);
        const raw = blk: {
            d.actor_mu.lockUncancelable(io());
            defer d.actor_mu.unlock(io());
            break :blk try d.store.getThreadJsonAlloc(spec.thread_id) orelse return error.NotFound;
        };
        defer d.store.allocator.free(raw);
        const thread = try std.json.parseFromSlice(std.json.Value, d.allocator, raw, .{});
        defer thread.deinit();
        if (field(thread, "TaskID").len == 0) return;
        try std.testing.expect(spec.cwd.len > 0 and !std.mem.eql(u8, spec.cwd, spec.project_path));
        var waited: u32 = 0;
        while (!self.gate.load(.acquire) and waited < 4000) : (waited += 1) sleepMs(5);
        const n = self.worker_turns.fetchAdd(1, .acq_rel) + 1;
        try writeFile(spec.cwd, "fixture.txt", "integration ready\n");
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "round-{d}.txt", .{n});
        try writeFile(spec.cwd, name, "done\n");
    }

    fn turn(ctx: ?*anyopaque, d: *Daemon, spec: *executor.LiveTurnSpec) void {
        const self: *Runner = @ptrCast(@alignCast(ctx.?));
        defer {
            spec.deinit(d.allocator);
            d.allocator.destroy(spec);
            _ = d.active_runs.fetchSub(1, .acq_rel);
        }
        const state: []const u8 = if (self.runFixture(d, spec)) |_| "completed" else |err| blk: {
            std.debug.print("task fixture failed: {s}\n", .{@errorName(err)});
            break :blk "failed";
        };
        {
            d.actor_mu.lockUncancelable(io());
            defer d.actor_mu.unlock(io());
            if (d.store.getRunJsonAlloc(spec.run_id) catch null) |raw| {
                defer d.allocator.free(raw);
                if (std.json.parseFromSlice(std.json.Value, d.allocator, raw, .{})) |p| {
                    defer p.deinit();
                    var v = p.value;
                    v.object.put(p.arena.allocator(), "State", .{ .string = state }) catch {};
                    if (std.json.Stringify.valueAlloc(d.allocator, v, .{})) |json| {
                        defer d.allocator.free(json);
                        d.store.updateRunJson(spec.run_id, state, json) catch {};
                        _ = d.store.emitEvent("RunFinished", "test", spec.thread_id, spec.run_id, @intCast(spec.epoch), null) catch {};
                    } else |_| {}
                } else |_| {}
            }
        }
        d.finishThreadLeaseAndDrain(spec.thread_id, spec.run_id, spec.epoch);
    }
};

const Env = struct {
    a: Allocator,
    root: [:0]u8,
    front: []u8,
    back: []u8,
    d: *Daemon,
    subs: *Subsystems,
    runner: Runner = .{},
    source: []u8 = &.{},
    target: []u8 = &.{},

    fn createRoot(a: Allocator) ![:0]u8 {
        // Native workspaces reject Git ancestors. The build cache lives in
        // the source checkout on CI, so keep the daemon data outside it.
        const cwd = std.Io.Dir.cwd();
        const prefix = @import("../test_tmp.zig").path("task-life");
        var nonce: [12]u8 = undefined;
        try io().randomSecure(&nonce);
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const scratch = try std.fmt.bufPrint(&buf, "{s}-{s}", .{ prefix, std.fmt.bytesToHex(nonce, .lower) });
        try cwd.createDir(io(), scratch, @import("../agenticfs/path.zig").private_dir);
        errdefer cwd.deleteTree(io(), scratch) catch {};
        return cwd.realPathFileAlloc(io(), scratch, a);
    }

    fn create(a: Allocator) !*Env {
        const cwd = std.Io.Dir.cwd();
        const root = try createRoot(a);
        errdefer a.free(root);
        errdefer cwd.deleteTree(io(), root) catch {};
        const data = try std.fs.path.join(a, &.{ root, "data" });
        defer a.free(data);
        try cwd.createDirPath(io(), data);
        const front = try makeRepo(a, root, "front end");
        errdefer a.free(front);
        const back = try makeRepo(a, root, "back end");
        errdefer a.free(back);

        const claude = try std.fs.path.join(a, &.{ root, "claude" });
        defer a.free(claude);
        try cwd.writeFile(io(), .{ .sub_path = claude, .data = fake_claude });
        try run(a, root, &.{ "chmod", "755", claude });

        const d = try Daemon.init(a, data, "0.2.0-zig", "release:1:1", "/tmp/kephal-zig");
        errdefer d.deinit();
        const subs = try Subsystems.init(a, "0.2.0-zig", data, "", &d.store);
        errdefer subs.deinit();
        subs.attach(d);
        const settings = try std.json.Stringify.valueAlloc(a, .{
            .settings = .{ .runtimes = .{ .claude = .{ .executable = claude } } },
            .data_dir = data,
        }, .{});
        a.free(d.settings_json);
        d.settings_json = settings;

        const env = try a.create(Env);
        errdefer a.destroy(env);
        env.* = .{ .a = a, .root = root, .front = front, .back = back, .d = d, .subs = subs };
        d.turn_runner_hook = Runner.turn;
        d.turn_runner_hook_ctx = &env.runner;
        env.source = try env.session(front, "Front");
        errdefer a.free(env.source);
        env.target = try env.session(back, "Back");
        return env;
    }

    fn makeRepo(a: Allocator, root: []const u8, name: []const u8) ![]u8 {
        const dir = try std.fs.path.join(a, &.{ root, name });
        errdefer a.free(dir);
        try std.Io.Dir.cwd().createDirPath(io(), dir);
        try writeFile(dir, "fixture.txt", "baseline\n");
        try run(a, dir, &.{ "git", "init", "-q" });
        try run(a, dir, &.{ "git", "add", "fixture.txt" });
        try run(a, dir, &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "baseline" });
        return dir;
    }

    /// Opens the project at path and creates a Codex session in it.
    fn session(env: *Env, path: []const u8, name: []const u8) ![]u8 {
        const a = env.a;
        const pp = try env.call("project.open", "", .{ .Path = path, .Name = name });
        defer pp.deinit();
        const tp = try env.call("thread.create", "", .{ .ProjectID = pp.value.object.get("ID").?.string, .Title = name, .Runtime = "codex" });
        defer tp.deinit();
        return a.dupe(u8, tp.value.object.get("ID").?.string);
    }

    fn destroy(env: *Env) void {
        const a = env.a;
        env.runner.gate.store(true, .release);
        var n: usize = 0;
        while (env.d.active_runs.load(.acquire) > 0 and n < 4000) : (n += 1) sleepMs(5);
        env.subs.deinit();
        env.d.deinit();
        std.Io.Dir.cwd().deleteTree(io(), env.root) catch {};
        a.free(env.source);
        a.free(env.target);
        a.free(env.front);
        a.free(env.back);
        a.free(env.root);
        a.destroy(env);
    }

    fn call(env: *Env, method: []const u8, command_id: []const u8, params: anytype) !std.json.Parsed(std.json.Value) {
        const body = try std.json.Stringify.valueAlloc(env.a, params, .{});
        defer env.a.free(body);
        const res = try env.d.dispatchRpc(method, command_id, body, false);
        defer res.deinit(env.a);
        return std.json.parseFromSlice(std.json.Value, env.a, res.body, .{});
    }

    /// Rows of one JSON column, read under actor_mu.
    fn query(env: *Env, sql: []const u8, bind: []const u8) !std.json.Parsed(std.json.Value) {
        env.d.actor_mu.lockUncancelable(io());
        defer env.d.actor_mu.unlock(io());
        const rows = try env.d.store.queryRawJsonArray(sql, &.{bind});
        defer env.d.store.allocator.free(rows);
        return std.json.parseFromSlice(std.json.Value, env.a, rows, .{});
    }

    fn task(env: *Env, id: []const u8) !std.json.Parsed(std.json.Value) {
        const p = try env.query("SELECT data FROM tasks WHERE id=?", id);
        if (p.value.array.items.len != 1) {
            p.deinit();
            return error.NotFound;
        }
        return p;
    }

    /// Waits until the task reaches state want. A blocked or cancelled task
    /// fails at once, unless want is "blocked".
    fn waitState(env: *Env, id: []const u8, want: []const u8) !void {
        var n: usize = 0;
        while (n < 3000) : (n += 1) {
            const p = try env.task(id);
            defer p.deinit();
            const t = p.value.array.items[0].object;
            const state = t.get("State").?.string;
            if (std.mem.eql(u8, state, want)) return;
            if ((std.mem.eql(u8, state, "blocked") or std.mem.eql(u8, state, "cancelled")) and !std.mem.eql(u8, want, "blocked")) {
                std.debug.print("task {s}: {s} ({s})\n", .{ id, state, t.get("Detail").?.string });
                return error.TaskBlocked;
            }
            sleepMs(10);
        }
        return error.Timeout;
    }

    fn timelineCount(env: *Env, thread_id: []const u8, needle: []const u8) !usize {
        const p = try env.query("SELECT data FROM timeline WHERE thread_id=?", thread_id);
        defer p.deinit();
        var n: usize = 0;
        for (p.value.array.items) |e| {
            const text = if (e.object.get("Text")) |t| t.string else "";
            const status = if (e.object.get("Status")) |s| s.string else "";
            if (std.mem.eql(u8, status, needle) or std.mem.indexOf(u8, text, needle) != null) n += 1;
        }
        return n;
    }
};

fn field(p: std.json.Parsed(std.json.Value), key: []const u8) []const u8 {
    const o = if (p.value == .array) p.value.array.items[0].object else p.value.object;
    const v = o.get(key) orelse return "";
    return if (v == .string) v.string else "";
}

fn intField(p: std.json.Parsed(std.json.Value), key: []const u8) i64 {
    const o = if (p.value == .array) p.value.array.items[0].object else p.value.object;
    return o.get(key).?.integer;
}

const check_cmd = "grep -qx 'integration ready' fixture.txt";

test "task fixture roots remain independent when an earlier fixture is still present" {
    const t = std.testing;
    const cwd = std.Io.Dir.cwd();
    const first = try Env.createRoot(t.allocator);
    defer t.allocator.free(first);
    defer cwd.deleteTree(io(), first) catch {};
    const second = try Env.createRoot(t.allocator);
    defer t.allocator.free(second);
    defer cwd.deleteTree(io(), second) catch {};
    try t.expect(!std.mem.eql(u8, first, second));
    try cwd.access(io(), first, .{});
    try cwd.access(io(), second, .{});
}

test "handoff task runs queued -> implementing -> verifying -> ready -> accepted" {
    try verifyHandoff(true);
}

test "a handoff still verifies a Git worktree when AgenticFS is disabled" {
    try verifyHandoff(false);
}

fn verifyHandoff(managed: bool) !void {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const env = try Env.create(a);
    defer env.destroy();
    if (!managed) {
        const off = try env.call("agenticfs.configure", "disable", .{ .enabled = false });
        off.deinit();
    }
    env.runner.gate.store(false, .release);

    const request = .{ .SourceThreadID = env.source, .TargetThreadID = env.target, .Title = "Integration", .Request = "Complete the fixture", .Contract = "fixed contract", .Check = check_cmd, .WakeSource = true };
    const created = try env.call("task.delegate", "delegate-fixture", request);
    defer created.deinit();
    const id = field(created, "ID");
    try std.testing.expectEqual(@as(usize, 24), id.len);
    try std.testing.expect(field(created, "WorkerRunID").len > 0);
    try std.testing.expectEqual(@as(usize, 64), field(created, "ContractDigest").len);

    // The worker turn started at once: the task claimed it.
    {
        const t = try env.task(id);
        defer t.deinit();
        try std.testing.expectEqualStrings("implementing", field(t, "State"));
    }
    // The same command ID returns the same task.
    const again = try env.call("task.delegate", "delegate-fixture", request);
    defer again.deinit();
    try std.testing.expectEqualStrings(id, field(again, "ID"));
    try std.testing.expectEqualStrings(field(created, "WorkerThreadID"), field(again, "WorkerThreadID"));

    env.runner.gate.store(true, .release);
    try env.waitState(id, "ready");
    const ready = try env.task(id);
    defer ready.deinit();
    try std.testing.expect(field(ready, "SnapshotID").len > 0);
    try std.testing.expect(field(ready, "EvidenceID").len > 0);
    try std.testing.expect(field(ready, "CheckRunID").len > 0);
    try std.testing.expectEqualStrings("", field(ready, "ReviewID"));

    // The check run is a "check" run in the worker session with the evidence.
    const check = try env.query("SELECT data FROM runs WHERE id=?", field(ready, "CheckRunID"));
    defer check.deinit();
    try std.testing.expectEqualStrings("check", field(check, "Kind"));
    try std.testing.expectEqualStrings("completed", field(check, "State"));
    const ev = try env.query("SELECT data FROM artifacts WHERE id=?", field(ready, "EvidenceID"));
    defer ev.deinit();
    try std.testing.expectEqualStrings("verification", field(ev, "Kind"));
    try std.testing.expect(std.mem.indexOf(u8, field(ev, "Content"), "\"Passed\":true") != null);
    const evidence = try std.json.parseFromSlice(std.json.Value, a, field(ev, "Content"), .{});
    defer evidence.deinit();
    try std.testing.expectEqual(@as(usize, if (managed) 64 else 0), field(evidence, "WorkspaceToken").len);

    // Mailbox: the request reached the target, the result reached the source,
    // and the source got one wake turn.
    try std.testing.expectEqual(@as(usize, 1), try env.timelineCount(env.target, "task_request"));
    try std.testing.expectEqual(@as(usize, 1), try env.timelineCount(env.source, "task_result"));
    try std.testing.expectEqual(@as(usize, 1), try env.timelineCount(env.source, "A handoff you requested"));

    // The handoff did not touch the original target project.
    const original = try readFileAlloc(a, env.back, "fixture.txt");
    defer a.free(original);
    try std.testing.expectEqualStrings("baseline\n", original);

    const accepted = try env.call("task.accept", "", .{ .ID = id });
    defer accepted.deinit();
    try std.testing.expectEqualStrings("accepted", field(accepted, "State"));
}

test "a failing verification command blocks the task" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const env = try Env.create(a);
    defer env.destroy();
    const created = try env.call("task.delegate", "delegate-fail", .{ .SourceThreadID = env.source, .TargetThreadID = env.target, .Title = "Fail", .Request = "Do it", .Check = "echo nope; exit 3" });
    defer created.deinit();
    const id = field(created, "ID");
    try env.waitState(id, "blocked");
    const t = try env.task(id);
    defer t.deinit();
    try std.testing.expectEqualStrings("Verification exited with code 3.", field(t, "Detail"));
    try std.testing.expectEqualStrings("", field(t, "EvidenceID"));
    try std.testing.expectError(error.Conflict, env.call("task.accept", "", .{ .ID = id }));
}

test "task.delegate rejects incomplete or same-project requests" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const env = try Env.create(a);
    defer env.destroy();
    try std.testing.expectError(error.InvalidParams, env.call("task.delegate", "", .{ .SourceThreadID = env.source, .TargetThreadID = env.target, .Title = "No check", .Request = "x" }));
    try std.testing.expectError(error.InvalidParams, env.call("task.delegate", "", .{ .SourceThreadID = env.source, .TargetThreadID = env.source, .Title = "Same", .Request = "x", .Check = "true" }));
    try std.testing.expectError(error.NotFound, env.call("task.delegate", "", .{ .SourceThreadID = env.source, .TargetThreadID = "missing", .Title = "Gone", .Request = "x", .Check = "true" }));
}

test "Claude review requests a revision, the worker revises, and the task becomes ready" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const env = try Env.create(a);
    defer env.destroy();
    try writeFile(env.root, "revisions", "1\n");
    try writeFile(env.root, "hold", "1\n");

    const created = try env.call("task.delegate", "delegate-review", .{ .SourceThreadID = env.source, .TargetThreadID = env.target, .Title = "Reviewed", .Request = "Complete the fixture", .Contract = "fixed contract", .Check = check_cmd, .Review = true, .ReviewerModel = "opus" });
    defer created.deinit();
    const id = field(created, "ID");
    const worker = field(created, "WorkerThreadID");
    try std.testing.expect(field(created, "ReviewerThreadID").len > 0);

    // While Claude reviews, the user sends a turn to the worker session. The
    // revision that the review requests then waits in the queue.
    try env.waitState(id, "reviewing");
    env.runner.gate.store(false, .release);
    const current = try env.query("SELECT data FROM threads WHERE id=?", worker);
    defer current.deinit();
    const busy = try env.call("run.send", "", .{ .ThreadID = worker, .WorkspaceToken = field(current, "WorkspaceToken"), .Text = "Unrelated question" });
    defer busy.deinit();
    try writeFile(env.root, "go", "1\n");
    try env.waitState(id, "queued");
    {
        const t = try env.task(id);
        defer t.deinit();
        try std.testing.expectEqual(@as(i64, 2), intField(t, "Attempt"));
        try std.testing.expectEqualStrings("Changes requested by Claude. A revision is queued.", field(t, "Detail"));
        try std.testing.expectEqualStrings("", field(t, "EvidenceID"));
    }
    // The busy turn ends, the queued revision starts and claims the task.
    env.runner.gate.store(true, .release);
    try env.waitState(id, "ready");
    {
        const t = try env.task(id);
        defer t.deinit();
        try std.testing.expectEqual(@as(i64, 2), intField(t, "Attempt"));
        try std.testing.expectEqual(@as(usize, 64), field(t, "ReviewSignature").len);
        const rev = try env.call("review.get", "", .{ .ID = field(t, "ReviewID") });
        defer rev.deinit();
        try std.testing.expectEqual(false, rev.value.object.get("Stale").?.bool);
        try std.testing.expectEqualStrings("accepted", rev.value.object.get("Verdict").?.object.get("decision").?.string);
    }
    try std.testing.expectEqual(@as(u32, 3), env.runner.worker_turns.load(.acquire));
    {
        const reviews = try env.query("SELECT json_object('n',COUNT(*)) FROM reviews WHERE task_id=?", id);
        defer reviews.deinit();
        try std.testing.expectEqual(@as(i64, 2), intField(reviews, "n"));
    }

    // The reviewer ran read-only with the review schema and got the evidence.
    const args = try readFileAlloc(a, env.root, "claude-args");
    defer a.free(args);
    for ([_][]const u8{ "--json-schema", "--tools", "--strict-mcp-config", "plan", "opus", "review-session" }) |want| {
        try std.testing.expect(std.mem.indexOf(u8, args, want) != null);
    }
    const stdin = try readFileAlloc(a, env.root, "claude-stdin");
    defer a.free(stdin);
    try std.testing.expect(std.mem.indexOf(u8, stdin, "fixed contract") != null);
    try std.testing.expect(std.mem.indexOf(u8, stdin, "Verification") != null);

    // A user revision of a ready task starts at once and is claimed.
    const again = try env.call("task.delegate", "", .{ .ID = id, .Action = "request_revision" });
    defer again.deinit();
    try std.testing.expectEqualStrings("implementing", field(again, "State"));
    try std.testing.expectEqual(@as(i64, 3), intField(again, "Attempt"));
    try env.waitState(id, "ready");

    const accepted = try env.call("task.accept", "", .{ .ID = id });
    defer accepted.deinit();
    try std.testing.expectEqualStrings("accepted", field(accepted, "State"));
}

test "startup reconcile cancels a task whose worker turn was interrupted" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const env = try Env.create(a);
    defer env.destroy();
    {
        env.d.actor_mu.lockUncancelable(io());
        defer env.d.actor_mu.unlock(io());
        const run_json = try std.fmt.allocPrint(a, "{{\"ID\":\"run-x\",\"ThreadID\":\"{s}\",\"Kind\":\"agent\",\"State\":\"interrupted\",\"Detail\":\"Interrupted by previous daemon shutdown\"}}", .{env.target});
        defer a.free(run_json);
        try env.d.store.upsertRun("run-x", env.target, "interrupted", 1, run_json, run_json);
        const task_json = try std.fmt.allocPrint(a, "{{\"ID\":\"task-x\",\"State\":\"implementing\",\"WorkerRunID\":\"run-x\",\"WorkerThreadID\":\"{s}\",\"Attempt\":1}}", .{env.target});
        defer a.free(task_json);
        try env.d.store.insertTask("task-x", env.source, env.target, env.target, task_json);
    }
    @import("task_life.zig").reconcileOnStartup(env.d);
    const t = try env.task("task-x");
    defer t.deinit();
    try std.testing.expectEqualStrings("cancelled", field(t, "State"));
    try std.testing.expectEqualStrings("Interrupted by previous daemon shutdown", field(t, "Detail"));
}

/// Waits until run id reaches state want.
fn waitRun(env: *Env, id: []const u8, want: []const u8) !void {
    var n: usize = 0;
    while (n < 3000) : (n += 1) {
        const p = try env.query("SELECT data FROM runs WHERE id=?", id);
        defer p.deinit();
        if (p.value.array.items.len == 1) {
            const state = p.value.array.items[0].object.get("State").?.string;
            if (std.mem.eql(u8, state, want)) return;
            if (std.mem.eql(u8, state, "failed") or std.mem.eql(u8, state, "completed")) {
                std.debug.print("run {s}: {s}\n", .{ id, state });
                return error.WrongState;
            }
        }
        sleepMs(10);
    }
    return error.Timeout;
}

test "run.check verifies a session worktree and queues behind a busy session" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const env = try Env.create(a);
    defer env.destroy();

    // Go rejects an empty command.
    try std.testing.expectError(error.InvalidParams, env.call("run.check", "", .{ .ThreadID = env.source, .Text = "  " }));

    // The first check runs at once. The second check waits in the queue.
    const first = try env.call("run.check", "", .{ .ThreadID = env.source, .Text = "sleep 0.3; grep -qx baseline fixture.txt" });
    defer first.deinit();
    try std.testing.expectEqualStrings("check", field(first, "Kind"));
    try std.testing.expectEqualStrings("running", field(first, "State"));
    const second = try env.call("run.check", "", .{ .ThreadID = env.source, .Text = "exit 4" });
    defer second.deinit();
    try std.testing.expectEqualStrings("queued", field(second, "State"));

    try waitRun(env, field(first, "ID"), "completed");
    try waitRun(env, field(second, "ID"), "failed");

    const done = try env.query("SELECT data FROM runs WHERE id=?", field(first, "ID"));
    defer done.deinit();
    try std.testing.expectEqualStrings("Verification passed against this snapshot.", field(done, "Detail"));
    const art = try env.query("SELECT data FROM artifacts WHERE id=?", field(done, "ArtifactID"));
    defer art.deinit();
    try std.testing.expectEqualStrings("verification", field(art, "Kind"));
    try std.testing.expect(std.mem.indexOf(u8, field(art, "Content"), "\"Passed\":true") != null);

    const failed = try env.query("SELECT data FROM runs WHERE id=?", field(second, "ID"));
    defer failed.deinit();
    try std.testing.expectEqualStrings("Verification exited with code 4.", field(failed, "Detail"));
}

test "run.check refuses the worker session of a task" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const env = try Env.create(a);
    defer env.destroy();
    const created = try env.call("task.delegate", "delegate-check", .{ .SourceThreadID = env.source, .TargetThreadID = env.target, .Title = "Check", .Request = "Do it", .Check = "true" });
    defer created.deinit();
    const id = field(created, "ID");
    try env.waitState(id, "ready");
    const worker = field(created, "WorkerThreadID");
    const current = try env.query("SELECT data FROM threads WHERE id=?", worker);
    defer current.deinit();
    try std.testing.expectError(error.StaleWorkspaceBinding, env.call("run.check", "", .{ .ThreadID = worker, .Text = "true" }));
    try std.testing.expectError(error.Conflict, env.call("run.check", "", .{ .ThreadID = worker, .WorkspaceToken = field(current, "WorkspaceToken"), .Text = "true" }));
}
