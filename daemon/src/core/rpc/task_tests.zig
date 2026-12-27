//! Tests of task.accept, task.delegate (request_revision) and review.get
//! through the real dispatch path, with a git worktree in a temporary dir.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
const actor = @import("../actor.zig");
const Daemon = actor.Daemon;
const Subsystems = @import("../router.zig").Subsystems;
const executor = @import("../../runtime/executor.zig");
const workspace = @import("../../workspace/workspace.zig");
const c_libs = @import("../../c_libs.zig");
const task = @import("task.zig");
const Allocator = std.mem.Allocator;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// Turn hook: a run completes at once and writes no output.
fn finishAtOnce(_: ?*anyopaque, daemon: *Daemon, spec: *executor.LiveTurnSpec) void {
    defer {
        spec.deinit(daemon.allocator);
        daemon.allocator.destroy(spec);
        _ = daemon.active_runs.fetchSub(1, .acq_rel);
    }
    daemon.finishThreadLeaseAndDrain(spec.thread_id, spec.run_id, spec.epoch);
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

const Env = struct {
    tmp: std.testing.TmpDir,
    repo: []u8,
    base: []u8,
    d: *Daemon,
    subs: *Subsystems,
    worker: []u8,
    source: []u8,

    fn create(a: Allocator) !*Env {
        const env = try a.create(Env);
        errdefer a.destroy(env);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io(), ".", a);
        defer a.free(root);
        const repo = try std.fs.path.join(a, &.{ root, "repo" });
        errdefer a.free(repo);
        try std.Io.Dir.cwd().createDirPath(io(), repo);
        try run(a, repo, &.{ "git", "init", "-q" });
        try writeFile(repo, "a.txt", "one\n");
        try run(a, repo, &.{ "git", "add", "a.txt" });
        try run(a, repo, &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "init" });
        const base = try workspace.gitHead(a, repo);
        errdefer a.free(base);

        const d = try Daemon.init(a, ":memory:", "0.2.0-zig", "release:1:1", "/tmp/kephal-zig");
        errdefer d.deinit();
        const subs = try Subsystems.init(a, "0.2.0-zig", ":memory:", "", &d.store);
        errdefer subs.deinit();
        subs.attach(d);
        d.turn_runner_hook = finishAtOnce;

        const open_params = try std.json.Stringify.valueAlloc(a, .{ .Path = repo, .Name = "Repo" }, .{});
        defer a.free(open_params);
        const p_res = try d.dispatchRpc("project.open", "", open_params, false);
        defer p_res.deinit(a);
        const pp = try std.json.parseFromSlice(std.json.Value, a, p_res.body, .{});
        defer pp.deinit();
        const pid = pp.value.object.get("ID").?.string;

        var ids: [2][]u8 = undefined;
        for (&ids, 0..) |*slot, i| {
            const tc = try std.json.Stringify.valueAlloc(a, .{ .ProjectID = pid, .Title = if (i == 0) "Worker" else "Source", .Runtime = "codex" }, .{});
            defer a.free(tc);
            const t_res = try d.dispatchRpc("thread.create", "", tc, false);
            defer t_res.deinit(a);
            const pt = try std.json.parseFromSlice(std.json.Value, a, t_res.body, .{});
            defer pt.deinit();
            slot.* = try a.dupe(u8, pt.value.object.get("ID").?.string);
        }
        env.* = .{ .tmp = tmp, .repo = repo, .base = base, .d = d, .subs = subs, .worker = ids[0], .source = ids[1] };

        // The worker session works in the repo, on top of the base commit.
        const raw = (try d.store.getThreadJsonAlloc(env.worker)).?;
        defer d.store.allocator.free(raw);
        var th = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
        defer th.deinit();
        try th.value.object.put(th.arena.allocator(), "Worktree", .{ .string = repo });
        try th.value.object.put(th.arena.allocator(), "BaseCommit", .{ .string = base });
        const updated = try std.json.Stringify.valueAlloc(a, th.value, .{});
        defer a.free(updated);
        try d.store.updateThreadJson(env.worker, updated);
        return env;
    }

    fn destroy(env: *Env, a: Allocator) void {
        var n: usize = 0;
        while (env.d.active_runs.load(.acquire) > 0 and n < 2000) : (n += 1) io().sleep(.fromMilliseconds(5), .awake) catch {};
        env.subs.deinit();
        env.d.deinit();
        a.free(env.repo);
        a.free(env.base);
        a.free(env.worker);
        a.free(env.source);
        env.tmp.cleanup();
        a.destroy(env);
    }

    fn exec(env: *Env, a: Allocator, sql: []const u8) !void {
        const z = try a.dupeSentinel(u8, sql, 0);
        defer a.free(z);
        try c_libs.sqlite.exec(env.d.store.db, z);
    }

    /// A ready task whose evidence matches the worktree now, with an accepted review.
    fn seedReadyTask(env: *Env, a: Allocator) !void {
        try writeFile(env.repo, "a.txt", "two\n");
        try writeFile(env.repo, "new.txt", "new\n");
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const snap = try task.captureSnapshot(arena.allocator(), env.repo, env.base);
        const snap_json = try task.snapshotJsonAlloc(a, snap, env.base);
        defer a.free(snap_json);
        const evidence = try std.fmt.allocPrint(a, "{{\"Command\":\"true\",\"FinalDigest\":\"f1\",\"Passed\":true,\"ExitCode\":0,\"Snapshot\":{s}}}", .{snap_json});
        defer a.free(evidence);
        const art = try std.json.Stringify.valueAlloc(a, .{ .ID = "ev-1", .RunID = "run-check", .Kind = "verification", .Content = evidence }, .{});
        defer a.free(art);

        try env.d.store.upsertRun("run-check", env.worker, "completed", 1, "{}", "{}");
        try env.d.store.upsertRun("run-review", env.source, "completed", 2, "{}", "{}");
        try env.d.store.insertArtifact("ev-1", "run-check", art);
        const task_json = try std.json.Stringify.valueAlloc(a, .{
            .ID = "task-1",
            .Title = "Fix",
            .Request = "Fix it",
            .Contract = "c",
            .SourceThreadID = env.source,
            .TargetThreadID = env.source,
            .WorkerThreadID = env.worker,
            .ReviewerThreadID = env.source,
            .SnapshotID = "snap-1",
            .EvidenceID = "ev-1",
            .ReviewID = "rev-1",
            .Attempt = 1,
            .State = "ready",
            .Detail = "",
        }, .{});
        defer a.free(task_json);
        const sql = try std.fmt.allocPrint(a, "INSERT INTO tasks(id,source_thread_id,target_thread_id,worker_thread_id,ordinal,data) VALUES('task-1','{s}','{s}','{s}',1,'{s}')", .{ env.source, env.source, env.worker, task_json });
        defer a.free(sql);
        try env.exec(a, sql);
        try env.exec(a, "INSERT INTO reviews(id,task_id,run_id,attempt,data) VALUES('rev-1','task-1','run-review',1,'{\"ID\":\"rev-1\",\"TaskID\":\"task-1\",\"SnapshotID\":\"snap-1\",\"EvidenceID\":\"ev-1\",\"Attempt\":1,\"Verdict\":{\"decision\":\"accepted\",\"findings\":[{\"file\":\"a.txt\",\"line\":1,\"issue\":\"nit\"}]}}')");
    }

    fn call(env: *Env, a: Allocator, method: []const u8, params: []const u8) !std.json.Parsed(std.json.Value) {
        const res = try env.d.dispatchRpc(method, "", params, false);
        defer res.deinit(a);
        return std.json.parseFromSlice(std.json.Value, a, res.body, .{});
    }
};

fn str(v: std.json.Value, key: []const u8) []const u8 {
    return v.object.get(key).?.string;
}

test "task.accept accepts a task whose verified snapshot is unchanged" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const env = try Env.create(a);
    defer env.destroy(a);
    try env.seedReadyTask(a);

    const rev = try env.call(a, "review.get", "{\"ID\":\"rev-1\"}");
    defer rev.deinit();
    try std.testing.expectEqual(false, rev.value.object.get("Stale").?.bool);

    const got = try env.call(a, "task.accept", "{\"ID\":\"task-1\"}");
    defer got.deinit();
    try std.testing.expectEqualStrings("accepted", str(got.value, "State"));

    // An accepted task cannot be accepted again.
    try std.testing.expectError(error.Conflict, env.d.dispatchRpc("task.accept", "", "{\"ID\":\"task-1\"}", false));
}

test "task.accept blocks the task when the worktree changed after verification" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const env = try Env.create(a);
    defer env.destroy(a);
    try env.seedReadyTask(a);
    try writeFile(env.repo, "a.txt", "three\n");

    const got = try env.call(a, "task.accept", "{\"ID\":\"task-1\"}");
    defer got.deinit();
    try std.testing.expectEqualStrings("blocked", str(got.value, "State"));
    try std.testing.expect(std.mem.indexOf(u8, str(got.value, "Detail"), "stale") != null);

    // The accepted review no longer covers a blocked task.
    const rev = try env.call(a, "review.get", "{\"ID\":\"rev-1\"}");
    defer rev.deinit();
    try std.testing.expectEqual(true, rev.value.object.get("Stale").?.bool);
}

test "task.accept refuses a task without an accepted review of the current snapshot" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const env = try Env.create(a);
    defer env.destroy(a);
    try env.seedReadyTask(a);
    try env.exec(a, "UPDATE reviews SET data=json_set(data,'$.SnapshotID','snap-0') WHERE id='rev-1'");
    try std.testing.expectError(error.NoAcceptedReview, env.d.dispatchRpc("task.accept", "", "{\"ID\":\"task-1\"}", false));
    try std.testing.expectError(error.NotFound, env.d.dispatchRpc("task.accept", "", "{\"ID\":\"missing\"}", false));
}

test "task.delegate request_revision starts a revision turn in the worker session" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const env = try Env.create(a);
    defer env.destroy(a);
    try env.seedReadyTask(a);
    try std.testing.expectError(error.InvalidParams, env.d.dispatchRpc("task.delegate", "", "{\"ID\":\"task-1\"}", false));

    const got = try env.call(a, "task.delegate", "{\"ID\":\"task-1\",\"Action\":\"request_revision\"}");
    defer got.deinit();
    // The worker session is idle, so the turn starts at once and the task claims it.
    try std.testing.expectEqualStrings("implementing", str(got.value, "State"));
    try std.testing.expectEqual(@as(i64, 2), got.value.object.get("Attempt").?.integer);
    try std.testing.expectEqualStrings("", str(got.value, "EvidenceID"));
    const run_id = str(got.value, "WorkerRunID");
    try std.testing.expect(run_id.len > 0);

    // The new run belongs to the worker session.
    const raw = (try env.d.store.getRunJsonAlloc(run_id)).?;
    defer env.d.store.allocator.free(raw);
    try std.testing.expect(std.mem.indexOf(u8, raw, env.worker) != null);

    // A task in implementation is not revisable again.
    try std.testing.expectError(error.Conflict, env.d.dispatchRpc("task.delegate", "", "{\"ID\":\"task-1\",\"Action\":\"request_revision\"}", false));
}

test "task artifact loader reads the Go zstd layout and checks the digest" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io(), ".", a);
    defer a.free(dir);
    const body = "{\"Passed\":true}";
    const hex = workspace.sha256Hex(body);
    const compressed = try c_libs.zstd.compressAlloc(a, body, 3);
    defer a.free(compressed);
    const arts = try std.fs.path.join(a, &.{ dir, "artifacts" });
    defer a.free(arts);
    try std.Io.Dir.cwd().createDirPath(io(), arts);
    const name = try std.fmt.allocPrint(a, "{s}.json.zst", .{&hex});
    defer a.free(name);
    try writeFile(arts, name, compressed);

    const meta = try std.fmt.allocPrint(a, "{{\"Kind\":\"verification\",\"Digest\":\"{s}\",\"Size\":{d}}}", .{ &hex, body.len });
    defer a.free(meta);
    var m = try std.json.parseFromSlice(std.json.Value, a, meta, .{});
    defer m.deinit();
    const got = try task.loadArtifactBodyAlloc(a, dir, m.value.object);
    defer a.free(got);
    try std.testing.expectEqualStrings(body, got);

    try m.value.object.put(m.arena.allocator(), "Size", .{ .integer = 3 });
    try std.testing.expectError(error.ArtifactDigestMismatch, task.loadArtifactBodyAlloc(a, dir, m.value.object));
}

test "task snapshot visibility follows the Go rules" {
    try std.testing.expect(task.visible("src/main.zig"));
    try std.testing.expect(task.visible(".env.example"));
    try std.testing.expect(!task.visible(".env.local"));
    try std.testing.expect(!task.visible("web/node_modules/x.js"));
    try std.testing.expect(!task.visible("certs/server.PEM"));
    try std.testing.expect(!task.visible(""));
}
