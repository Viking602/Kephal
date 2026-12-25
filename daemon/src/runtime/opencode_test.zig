//! End-to-end test of the OpenCode runtime through the real daemon RPC entry.
//! The fixture exposes the OpenCode 2 serve API on an ephemeral loopback port.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
const actor = @import("../core/actor.zig");
const router = @import("../core/router.zig");
const discover = @import("discover.zig");
const Daemon = actor.Daemon;

// Turn PROMPT_ONE: reasoning, text, tool call, permission request, tool result, text.
// Turn PROMPT_TWO: one text segment. Turn PROMPT_HANG: starts a grandchild that holds no
// pipe of the fake and writes its pid to grandchild.pid, then gives no answer, so only
// cancel ends it.
const fake_opencode = @embedFile("mock_opencode2.py");

// Run real CLI discovery before attaching any workers. Keep overrides in the
// probe's own map so the shared process launcher never borrows a mutated environ.
fn probeFixture(d: *Daemon, exe: []const u8, legacy_data: ?[]const u8) !void {
    const a = d.allocator;
    var env = try discover.Env.initProcess(a);
    defer env.deinit();
    env.probe_network = false;
    try env.map.put("KEPHAL_OPENCODE", exe);
    if (legacy_data) |path| {
        try env.map.put("XDG_DATA_HOME", path);
        // Exercise the serve path's profile setup with a signed-in legacy home.
        // The child must see the new profile without importing the old auth file.
        var child = try env.map.clone(a);
        defer child.deinit();
        try @import("opencode.zig").applyProfileEnv(a, std.testing.io, d.data_dir, &child);
        const data = try std.fs.path.join(a, &.{ d.data_dir, "runtime-profiles", "opencode", "data" });
        defer a.free(data);
        try std.testing.expectEqualStrings(data, child.get("XDG_DATA_HOME") orelse return error.ProfileEnvMissing);
        const auth = try std.fs.path.join(a, &.{ data, "opencode", "auth.json" });
        defer a.free(auth);
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.testing.io, auth, .{}));
    }
    const catalog = try discover.probeAllWithEnvJsonAlloc(a, &env, d.data_dir, d.probe_json, d.settings_json, "opencode", 20_000);
    errdefer a.free(catalog);

    // Subsequent probes read the daemon settings. Verify the override before the
    // initial catalog is installed, so the cached path cannot mask a missing one.
    const params = try std.json.Stringify.valueAlloc(a, .{ .id = "opencode", .config = .{ .executable = exe } }, .{});
    defer a.free(params);
    a.free(try rpc(a, d, "runtimes.save", params));
    const resolved = try d.resolveRuntimeExeForAuthAlloc("opencode");
    defer a.free(resolved);
    try std.testing.expectEqualStrings(exe, resolved);
    a.free(d.probe_json);
    d.probe_json = catalog;
}

fn rpc(a: std.mem.Allocator, d: *Daemon, method: []const u8, params: []const u8) ![]u8 {
    const res = try d.dispatchRpc(method, "", params, false);
    defer res.deinit(a);
    return a.dupe(u8, res.body);
}

fn sleepMs(ms: i64) void {
    std.Io.sleep(std.Io.Threaded.global_single_threaded.io(), .fromMilliseconds(ms), .awake) catch {};
}

fn runJsonAlloc(a: std.mem.Allocator, d: *Daemon, run_id: []const u8) ![]u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    d.actor_mu.lockUncancelable(io);
    defer d.actor_mu.unlock(io);
    return (try d.store.getRunJsonAlloc(run_id)) orelse a.dupe(u8, "");
}

fn waitRunState(a: std.mem.Allocator, d: *Daemon, run_id: []const u8, state: []const u8) !void {
    const want = try std.fmt.allocPrint(a, "\"State\":\"{s}\"", .{state});
    defer a.free(want);
    var i: usize = 0;
    while (i < 400) : (i += 1) {
        const j = try runJsonAlloc(a, d, run_id);
        defer a.free(j);
        if (std.mem.indexOf(u8, j, want) != null) return;
        sleepMs(50);
    }
    const j = try runJsonAlloc(a, d, run_id);
    defer a.free(j);
    std.debug.print("run {s} did not reach {s}: {s}\n", .{ run_id, state, j });
    return error.TestTimeout;
}

fn readLogAlloc(a: std.mem.Allocator, dir: []const u8, name: []const u8) ![]u8 {
    const p = try std.fs.path.join(a, &.{ dir, name });
    defer a.free(p);
    const io = std.Io.Threaded.global_single_threaded.io();
    return std.Io.Dir.cwd().readFileAlloc(io, p, a, .limited(1 << 20)) catch a.dupe(u8, "");
}

fn expectLiveRun(a: std.mem.Allocator, d: *Daemon, run_id: []const u8) !void {
    if (d.active_runs.load(.acquire) != 0) return;
    const run = try runJsonAlloc(a, d, run_id);
    defer a.free(run);
    std.debug.print("OpenCode fixture ended before it was ready: {s}\n", .{run});
    return error.OpenCodeRunEndedBeforeReady;
}

fn waitForPrompt(a: std.mem.Allocator, d: *Daemon, run_id: []const u8, dir: []const u8, prompt: []const u8) !void {
    // Cold CLI startup and loopback setup precede the prompt and control registration.
    const io = std.Io.Threaded.global_single_threaded.io();
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 45_000;
    while (std.Io.Clock.awake.now(io).toMilliseconds() < deadline) {
        try expectLiveRun(a, d, run_id);
        const t = try readLogAlloc(a, dir, "requests.jsonl");
        defer a.free(t);
        if (std.mem.indexOf(u8, t, prompt) != null) return;
        sleepMs(50);
    }
    return error.OpenCodePromptTimeout;
}

fn countOf(hay: []const u8, needle: []const u8) usize {
    return std.mem.count(u8, hay, needle);
}

/// The pending approval of `run_id`, or null.
fn pendingApprovalIdAlloc(a: std.mem.Allocator, d: *Daemon, run_id: []const u8) !?[]u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    const raw = blk: {
        d.actor_mu.lockUncancelable(io);
        defer d.actor_mu.unlock(io);
        break :blk try a.dupe(u8, try d.store.cachedApprovals());
    };
    defer a.free(raw);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
    defer parsed.deinit();
    if (parsed.value != .array) return null;
    for (parsed.value.array.items) |item| {
        if (item != .object) continue;
        const rid = item.object.get("RunID") orelse continue;
        const id = item.object.get("ID") orelse continue;
        if (rid == .string and id == .string and std.mem.eql(u8, rid.string, run_id)) return try a.dupe(u8, id.string);
    }
    return null;
}

test "OpenCode runtime: probe, streamed turn with approval, profile env, MCP servers, resume, cancel" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const data_dir = try std.fs.path.join(a, &.{ root, "data" });
    defer a.free(data_dir);
    const proj_dir = try std.fs.path.join(a, &.{ root, "proj" });
    defer a.free(proj_dir);
    const log_dir = try std.fs.path.join(a, &.{ root, "log" });
    defer a.free(log_dir);
    const real_data = try std.fs.path.join(a, &.{ root, "real-data" });
    defer a.free(real_data);
    for ([_][]const u8{ data_dir, proj_dir, log_dir }) |p| try std.Io.Dir.cwd().createDirPath(io, p);
    // A signed-in user: the real data home holds opencode/auth.json.
    try tmp.dir.createDirPath(io, "real-data/opencode");
    try tmp.dir.writeFile(io, .{ .sub_path = "real-data/opencode/auth.json", .data = "{}" });

    try tmp.dir.writeFile(io, .{ .sub_path = "opencode", .data = fake_opencode });
    const exe = try std.fs.path.joinZ(a, &.{ root, "opencode" });
    defer a.free(exe);
    _ = std.c.chmod(exe.ptr, 0o755);

    const self_exe = "/opt/kephal/kephal";
    const d = try Daemon.init(a, data_dir, "0.2.0-zig", "release:1:1", self_exe);
    defer d.deinit();
    try probeFixture(d, exe, real_data);
    const subs = try router.Subsystems.init(a, "0.2.0-zig", data_dir, self_exe, &d.store);
    defer subs.deinit();
    subs.attach(d);
    // Runs on worker threads use the daemon. Let them end before the daemon is freed,
    // also when a step fails, so the failure shows instead of a crash.
    defer {
        var i: usize = 0;
        while (i < 400 and (d.active_runs.load(.acquire) != 0 or d.active_dag_runs.load(.acquire) != 0)) : (i += 1) sleepMs(50);
        if (i == 400) std.debug.print("runs still active: {d} {d}\n", .{ d.active_runs.load(.acquire), d.active_dag_runs.load(.acquire) });
    }

    // 1. The probe RPC returns the CLI discovered through the isolated KEPHAL_OPENCODE.
    {
        const body = try rpc(a, d, "probe", "{\"Runtime\":\"opencode\",\"CachedOnly\":true}");
        defer a.free(body);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
        defer parsed.deinit();
        const info = parsed.value.object.get("opencode") orelse return error.OpenCodeMissingFromProbe;
        try std.testing.expect(info.object.get("Available").?.bool);
        try std.testing.expectEqualStrings("OpenCode 2", info.object.get("Name").?.string);
        try std.testing.expect(std.mem.indexOf(u8, info.object.get("Version").?.string, "2.5.1") != null);
        try std.testing.expectEqualStrings(exe, info.object.get("Path").?.string);
        // The model list comes from `opencode models`.
        const models = info.object.get("Models").?.array.items;
        try std.testing.expectEqual(@as(usize, 2), models.len);
        try std.testing.expectEqualStrings("fake/model-b", models[1].object.get("id").?.string);
    }

    const proj_p = try std.fmt.allocPrint(a, "{{\"Path\":\"{s}\",\"Name\":\"OC\"}}", .{proj_dir});
    defer a.free(proj_p);
    const proj_body = try rpc(a, d, "project.open", proj_p);
    defer a.free(proj_body);
    const pp = try shared.protocol.parse(shared.protocol.Project, a, proj_body);
    defer pp.deinit();
    const tc_p = try std.fmt.allocPrint(a, "{{\"ProjectID\":\"{s}\",\"Title\":\"OC\",\"Runtime\":\"opencode\",\"Model\":\"fake/model-b\",\"Effort\":\"high\",\"PermissionMode\":\"approval-required\"}}", .{pp.value.ID});
    defer a.free(tc_p);
    const t_body = try rpc(a, d, "thread.create", tc_p);
    defer a.free(t_body);
    const pt = try shared.protocol.parse(shared.protocol.Thread, a, t_body);
    defer pt.deinit();
    const tid = pt.value.ID;

    // 2. Turn one streams reasoning, text, a tool call, and a permission request.
    const s1_p = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\",\"Text\":\"PROMPT_ONE\"}}", .{tid});
    defer a.free(s1_p);
    const r1_body = try rpc(a, d, "run.send", s1_p);
    defer a.free(r1_body);
    const r1 = try shared.protocol.parse(shared.protocol.Run, a, r1_body);
    defer r1.deinit();

    const approval_id = blk: {
        var i: usize = 0;
        while (i < 400) : (i += 1) {
            if (try pendingApprovalIdAlloc(a, d, r1.value.ID)) |id| break :blk id;
            sleepMs(50);
        }
        const j = try runJsonAlloc(a, d, r1.value.ID);
        defer a.free(j);
        const sl = try readLogAlloc(a, log_dir, "requests.jsonl");
        defer a.free(sl);
        const tl = blk2: {
            d.actor_mu.lockUncancelable(io);
            defer d.actor_mu.unlock(io);
            break :blk2 try d.store.queryThreadTimelineRaw(tid, 0, 200);
        };
        defer a.free(tl);
        std.debug.print("no pending approval; run: {s}\nstdin:\n{s}\ntimeline: {s}\n", .{ j, sl, tl });
        return error.TestTimeout;
    };
    defer a.free(approval_id);
    {
        // A cancellation polling interval must not resolve a human approval.
        sleepMs(320);
        const still_pending = try pendingApprovalIdAlloc(a, d, r1.value.ID) orelse return error.ApprovalResolvedEarly;
        defer a.free(still_pending);
        try std.testing.expectEqualStrings(approval_id, still_pending);
        const dec_p = try std.fmt.allocPrint(a, "{{\"ID\":\"{s}\",\"Decision\":\"accept\"}}", .{approval_id});
        defer a.free(dec_p);
        const body = try rpc(a, d, "approval.decide", dec_p);
        defer a.free(body);
        try std.testing.expect(std.mem.indexOf(u8, body, "\"Resolved\":true") != null);
    }
    try waitRunState(a, d, r1.value.ID, "completed");
    try std.testing.expect((try pendingApprovalIdAlloc(a, d, r1.value.ID)) == null);

    // Timeline order for turn one, by Seq.
    {
        const tl = blk: {
            d.actor_mu.lockUncancelable(io);
            defer d.actor_mu.unlock(io);
            break :blk try d.store.queryThreadTimelineRaw(tid, 0, 200);
        };
        defer a.free(tl);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, tl, .{});
        defer parsed.deinit();
        const Row = struct { seq: i64, kind: []const u8, text: []const u8, status: []const u8 };
        var rows: std.ArrayList(Row) = .empty;
        defer rows.deinit(a);
        for (parsed.value.array.items) |e| {
            const o = e.object;
            const run = o.get("RunID") orelse continue;
            if (!std.mem.eql(u8, run.string, r1.value.ID)) continue;
            const kind = o.get("Kind").?.string;
            if (std.mem.eql(u8, kind, "input")) continue;
            try rows.append(a, .{
                .seq = o.get("Seq").?.integer,
                .kind = kind,
                .text = if (o.get("Text")) |v| v.string else "",
                .status = if (o.get("Status")) |v| v.string else "",
            });
        }
        std.mem.sort(Row, rows.items, {}, struct {
            fn lt(_: void, x: Row, y: Row) bool {
                return x.seq < y.seq;
            }
        }.lt);
        const want = [_][2][]const u8{
            .{ "reasoning", "thinking hard" },
            .{ "assistant", "before tool" },
            .{ "tool", "" },
            .{ "approval", "" },
            .{ "assistant", "after tool allowed" },
        };
        if (rows.items.len != want.len) {
            for (rows.items) |r| std.debug.print("row {d} {s} {s} {s}\n", .{ r.seq, r.kind, r.status, r.text });
            return error.UnexpectedTimeline;
        }
        for (want, rows.items) |w, r| {
            try std.testing.expectEqualStrings(w[0], r.kind);
            if (w[1].len > 0) try std.testing.expectEqualStrings(w[1], r.text);
        }
        try std.testing.expectEqualStrings("completed", rows.items[2].status);
        try std.testing.expectEqualStrings("approved", rows.items[3].status);
    }

    // 3. The child environment keeps OpenCode inside the Kephal profile directory.
    {
        const env_txt = try readLogAlloc(a, log_dir, "env.txt");
        defer a.free(env_txt);
        const profile = try std.fs.path.join(a, &.{ data_dir, "runtime-profiles", "opencode" });
        defer a.free(profile);
        for ([_][2][]const u8{ .{ "XDG_CONFIG_HOME", "config" }, .{ "XDG_DATA_HOME", "data" }, .{ "XDG_CACHE_HOME", "cache" } }) |v| {
            const line = try std.fmt.allocPrint(a, "{s}={s}/{s}\n", .{ v[0], profile, v[1] });
            defer a.free(line);
            if (std.mem.indexOf(u8, env_txt, line) == null) {
                std.debug.print("env.txt:\n{s}\nmissing: {s}", .{ env_txt, line });
                return error.ProfileEnvMissing;
            }
        }
        // V2 must not link the old auth file.
        const link = try std.fs.path.join(a, &.{ profile, "data", "opencode", "auth.json" });
        defer a.free(link);
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, link, .{}));
    }

    // 4. Validate the native routes, bridge environment and permission response.
    const log = try readLogAlloc(a, log_dir, "requests.jsonl");
    defer a.free(log);
    try std.testing.expectEqual(@as(usize, 3), countOf(log, "/api/experimental/mcp/"));
    for ([_][]const u8{ "kephal", "kephal_browser", "kephal_computer", self_exe, tid, "KEPHAL_WORKSPACE_TOKEN", "\"decision\":\"once\"" }) |value| {
        try std.testing.expect(std.mem.indexOf(u8, log, value) != null);
    }
    const model_at = std.mem.indexOf(u8, log, "/api/session/ses_fake1/model") orelse return error.ModelMissing;
    const prompt_at = std.mem.indexOf(u8, log, "/api/session/ses_fake1/prompt") orelse return error.PromptMissing;
    try std.testing.expect(model_at < prompt_at);

    // 5. Turn two resumes the bound session and does not open a new one.
    try tmp.dir.writeFile(io, .{ .sub_path = "shot.png", .data = "\x89PNG\r\n\x1a\nfake" });
    const png = try std.fs.path.join(a, &.{ root, "shot.png" });
    defer a.free(png);
    const s2_p = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\",\"Text\":\"PROMPT_TWO\",\"Attachments\":[{{\"name\":\"shot.png\",\"path\":\"{s}\",\"sizeBytes\":12}}]}}", .{ tid, png });
    defer a.free(s2_p);
    const r2_body = try rpc(a, d, "run.send", s2_p);
    defer a.free(r2_body);
    const r2 = try shared.protocol.parse(shared.protocol.Run, a, r2_body);
    defer r2.deinit();
    try waitRunState(a, d, r2.value.ID, "completed");
    {
        const log2 = try readLogAlloc(a, log_dir, "requests.jsonl");
        defer a.free(log2);
        try std.testing.expectEqual(@as(usize, 1), countOf(log2, "\"POST\",\"/api/session\""));
        try std.testing.expectEqual(@as(usize, 1), countOf(log2, "\"GET\",\"/api/session/ses_fake1\""));
        try std.testing.expectEqual(@as(usize, 2), countOf(log2, "/api/session/ses_fake1/prompt"));
        try std.testing.expect(std.mem.indexOf(u8, log2, "shot.png") != null);
        const tl = blk: {
            d.actor_mu.lockUncancelable(io);
            defer d.actor_mu.unlock(io);
            break :blk try d.store.queryThreadTimelineRaw(tid, 0, 200);
        };
        defer a.free(tl);
        try std.testing.expect(std.mem.indexOf(u8, tl, "second answer") != null);
        // History that session/resume replays does not enter the timeline twice.
        try std.testing.expect(std.mem.indexOf(u8, tl, "REPLAYED_HISTORY") == null);
    }

    // 6. run.cancel ends a turn that the child never answers, and the child process ends.
    const s3_p = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\",\"Text\":\"PROMPT_HANG\"}}", .{tid});
    defer a.free(s3_p);
    const r3_body = try rpc(a, d, "run.send", s3_p);
    defer a.free(r3_body);
    const r3 = try shared.protocol.parse(shared.protocol.Run, a, r3_body);
    defer r3.deinit();
    try waitForPrompt(a, d, r3.value.ID, log_dir, "PROMPT_HANG");
    const pid_txt = try readLogAlloc(a, log_dir, "pid");
    defer a.free(pid_txt);
    const proc_path = try std.fmt.allocPrint(a, "/proc/{s}", .{std.mem.trim(u8, pid_txt, " \n")});
    defer a.free(proc_path);
    _ = try std.Io.Dir.cwd().statFile(io, proc_path, .{});
    const grandchild = try waitGrandchildPid(a, log_dir);
    try std.testing.expect(pidAlive(a, grandchild));
    // A running OpenCode turn is active work, so the restart guard refuses to drain.
    try std.testing.expectError(error.DaemonBusy, d.dispatchRpc("daemon.prepare_restart", "", "", false));
    try std.testing.expect(!d.draining.load(.acquire));
    {
        const can_p = try std.fmt.allocPrint(a, "{{\"RunID\":\"{s}\"}}", .{r3.value.ID});
        defer a.free(can_p);
        const body = try rpc(a, d, "run.cancel", can_p);
        a.free(body);
    }
    try waitRunState(a, d, r3.value.ID, "cancelled");
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, proc_path, .{}));
    // The child leads its own process group, so the cancel also ends the grandchild.
    try std.testing.expect(waitPidGone(a, grandchild));

    // 7. approval.decide serves ask_user questions and runtime approvals. An id that
    // neither holds is an error, also the id of the turn-one approval, which is decided.
    try std.testing.expectError(error.NotFound, d.dispatchRpc("approval.decide", "", "{\"ID\":\"no-such-approval\",\"Decision\":\"accept\"}", false));
    {
        const stale = try std.fmt.allocPrint(a, "{{\"ID\":\"{s}\",\"Decision\":\"accept\"}}", .{approval_id});
        defer a.free(stale);
        try std.testing.expectError(error.NotFound, d.dispatchRpc("approval.decide", "", stale, false));
    }

    // 8. A subagent with agent "opencode" runs its child turn through the OpenCode driver.
    {
        const sub_p = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\",\"agent\":\"opencode\",\"prompt\":\"PROMPT_TWO\",\"timeout_seconds\":30}}", .{tid});
        defer a.free(sub_p);
        const body = try rpc(a, d, "tool.subagent_start", sub_p);
        defer a.free(body);
        if (std.mem.indexOf(u8, body, "\"Done\":true") == null or std.mem.indexOf(u8, body, "second answer") == null) {
            std.debug.print("tool.subagent_start: {s}\n", .{body});
            return error.SubagentNotDone;
        }
    }

    // 9. A DAG agent node with runner "opencode" runs through the same driver.
    {
        const saved = try rpc(a, d, "dag.workflow.save",
            \\{"id":"oc","nodes":[{"id":"plan","kind":"agent","runner":"opencode","prompt":"PROMPT_TWO","outputs":["next"]}],"edges":[]}
        );
        a.free(saved);
        const started = try rpc(a, d, "dag.run.start", "{\"target\":\"oc\",\"kind\":\"flow\"}");
        defer a.free(started);
        const sp = try std.json.parseFromSlice(std.json.Value, a, started, .{});
        defer sp.deinit();
        const dag_run = sp.value.object.get("run").?.object.get("id").?.string;
        const wait_p = try std.fmt.allocPrint(a, "{{\"run_id\":\"{s}\",\"timeout_seconds\":30}}", .{dag_run});
        defer a.free(wait_p);
        const snap = try rpc(a, d, "dag.run.wait", wait_p);
        defer a.free(snap);
        const wp = try std.json.parseFromSlice(std.json.Value, a, snap, .{});
        defer wp.deinit();
        const state = wp.value.object.get("run").?.object.get("state").?.string;
        if (!std.mem.eql(u8, state, "completed") or std.mem.indexOf(u8, snap, "second answer") == null) {
            std.debug.print("dag.run.wait: {s}\n", .{snap});
            return error.DagNodeNotDone;
        }
    }

    // 10. thread.delete of the OpenCode thread also deletes its approval rows.
    {
        const sql = "SELECT data FROM approvals WHERE run_id=?";
        const before = blk: {
            d.actor_mu.lockUncancelable(io);
            defer d.actor_mu.unlock(io);
            break :blk try d.store.queryRawJsonArray(sql, &.{r1.value.ID});
        };
        defer a.free(before);
        try std.testing.expect(std.mem.indexOf(u8, before, approval_id) != null);
        const del_p = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\"}}", .{tid});
        defer a.free(del_p);
        a.free(try rpc(a, d, "thread.delete", del_p));
        const after = blk: {
            d.actor_mu.lockUncancelable(io);
            defer d.actor_mu.unlock(io);
            break :blk try d.store.queryRawJsonArray(sql, &.{r1.value.ID});
        };
        defer a.free(after);
        try std.testing.expectEqualStrings("[]", after);
    }

    // 11. A draining daemon refuses a new OpenCode turn.
    {
        const tc2 = try std.fmt.allocPrint(a, "{{\"ProjectID\":\"{s}\",\"Title\":\"OC2\",\"Runtime\":\"opencode\"}}", .{pp.value.ID});
        defer a.free(tc2);
        const t2_body = try rpc(a, d, "thread.create", tc2);
        defer a.free(t2_body);
        const t2 = try shared.protocol.parse(shared.protocol.Thread, a, t2_body);
        defer t2.deinit();
        a.free(try rpc(a, d, "daemon.prepare_restart", ""));
        try std.testing.expect(d.draining.load(.acquire));
        const s4_p = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\",\"Text\":\"PROMPT_TWO\"}}", .{t2.value.ID});
        defer a.free(s4_p);
        try std.testing.expectError(error.DaemonRestarting, d.dispatchRpc("run.send", "", s4_p, false));
    }
}

/// Pid of the grandchild that the fake starts on PROMPT_HANG.
fn waitGrandchildPid(a: std.mem.Allocator, dir: []const u8) !std.posix.pid_t {
    var i: usize = 0;
    while (i < 400) : (i += 1) {
        const t = try readLogAlloc(a, dir, "grandchild.pid");
        defer a.free(t);
        const s = std.mem.trim(u8, t, " \n");
        if (s.len > 0) return std.fmt.parseInt(std.posix.pid_t, s, 10);
        sleepMs(50);
    }
    return error.TestTimeout;
}

/// True while pid names a process that is not a zombie. /proc files report size 0,
/// so the stat line is read with one plain read call.
fn pidAlive(a: std.mem.Allocator, pid: std.posix.pid_t) bool {
    _ = a;
    var path_buf: [32]u8 = undefined;
    const len = (std.fmt.bufPrint(path_buf[0 .. path_buf.len - 1], "/proc/{d}/stat", .{pid}) catch return false).len;
    path_buf[len] = 0;
    const path = path_buf[0..len :0];
    const fd = std.c.open(path, .{});
    if (fd < 0) return false;
    defer _ = std.c.close(fd);
    var buf: [512]u8 = undefined;
    const n = std.c.read(fd, &buf, buf.len);
    if (n <= 0) return false;
    const stat = buf[0..@intCast(n)];
    const close = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return false;
    return close + 2 < stat.len and stat[close + 2] != 'Z';
}

fn waitPidGone(a: std.mem.Allocator, pid: std.posix.pid_t) bool {
    var i: usize = 0;
    while (i < 100) : (i += 1) {
        if (!pidAlive(a, pid)) return true;
        sleepMs(20);
    }
    return false;
}

test "OpenCode title generation runs a read-only turn and refuses tool permissions" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const data_dir = try std.fs.path.join(a, &.{ root, "data" });
    defer a.free(data_dir);
    const proj_dir = try std.fs.path.join(a, &.{ root, "proj" });
    defer a.free(proj_dir);
    const log_dir = try std.fs.path.join(a, &.{ root, "log" });
    defer a.free(log_dir);
    for ([_][]const u8{ data_dir, proj_dir, log_dir }) |p| try std.Io.Dir.cwd().createDirPath(io, p);
    try tmp.dir.writeFile(io, .{ .sub_path = "opencode", .data = fake_opencode });
    const exe = try std.fs.path.joinZ(a, &.{ root, "opencode" });
    defer a.free(exe);
    _ = std.c.chmod(exe.ptr, 0o755);

    const self_exe = "/opt/kephal/kephal";
    const d = try Daemon.init(a, data_dir, "0.2.0-zig", "release:1:1", self_exe);
    defer d.deinit();
    try probeFixture(d, exe, null);
    const subs = try router.Subsystems.init(a, "0.2.0-zig", data_dir, self_exe, &d.store);
    defer subs.deinit();
    subs.attach(d);

    const proj_p = try std.fmt.allocPrint(a, "{{\"Path\":\"{s}\",\"Name\":\"OC\"}}", .{proj_dir});
    defer a.free(proj_p);
    const proj_body = try rpc(a, d, "project.open", proj_p);
    defer a.free(proj_body);
    const pp = try shared.protocol.parse(shared.protocol.Project, a, proj_body);
    defer pp.deinit();
    const tc_p = try std.fmt.allocPrint(a, "{{\"ProjectID\":\"{s}\",\"Title\":\"Old title\",\"Runtime\":\"opencode\",\"Model\":\"fake/model-b\"}}", .{pp.value.ID});
    defer a.free(tc_p);
    const t_body = try rpc(a, d, "thread.create", tc_p);
    defer a.free(t_body);
    const pt = try shared.protocol.parse(shared.protocol.Thread, a, t_body);
    defer pt.deinit();

    // PROMPT_ONE makes the fake ask for a tool permission in the middle of the text.
    const gt_p = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\",\"Prompt\":\"PROMPT_ONE\",\"Force\":true}}", .{pt.value.ID});
    defer a.free(gt_p);
    const g_body = try rpc(a, d, "thread.generate_title", gt_p);
    defer a.free(g_body);
    const g = try shared.protocol.parse(shared.protocol.Thread, a, g_body);
    defer g.deinit();
    try std.testing.expectEqualStrings("before toolafter tool refused", g.value.Title);

    const log = try readLogAlloc(a, log_dir, "requests.jsonl");
    defer a.free(log);
    try std.testing.expect(std.mem.indexOf(u8, log, "\"POST\",\"/api/session\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, log, "/api/session/ses_fake1/model") != null);
    try std.testing.expect(std.mem.indexOf(u8, log, "/permission/perm-1/reply\",{\"decision\":\"reject\"}") != null);
    // The title turn does not register Kephal MCP bridges.
    try std.testing.expectEqual(@as(usize, 0), countOf(log, "/api/experimental/mcp/"));
    // The server profile lives in the daemon data dir.
    const env_txt = try readLogAlloc(a, log_dir, "env.txt");
    defer a.free(env_txt);
    try std.testing.expect(std.mem.indexOf(u8, env_txt, "runtime-profiles/opencode") != null);

    // The fake server process is stopped when the turn ends.
    const pid_txt = try readLogAlloc(a, log_dir, "pid");
    defer a.free(pid_txt);
    const pid = try std.fmt.parseInt(std.c.pid_t, std.mem.trim(u8, pid_txt, " \n"), 10);
    const probe_sig: std.c.SIG = @fromBackingInt(@intCast(0));
    var i: usize = 0;
    while (i < 100 and std.c.kill(pid, probe_sig) == 0) : (i += 1) sleepMs(50);
    try std.testing.expect(std.c.kill(pid, probe_sig) != 0);
}

test "OpenCode live turn injects OPENCODE_CONFIG_CONTENT and selects shared custom model pool provider" {
    try runOpenCodeFixture(.pool);
}

test "OpenCode live steering accepts drafts and queued promotions on the original session" {
    try runOpenCodeFixture(.steer);
}

fn runOpenCodeFixture(scenario: enum { pool, steer }) !void {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const data_dir = try std.fs.path.join(a, &.{ root, "data" });
    defer a.free(data_dir);
    const proj_dir = try std.fs.path.join(a, &.{ root, "proj" });
    defer a.free(proj_dir);
    const log_dir = try std.fs.path.join(a, &.{ root, "log" });
    defer a.free(log_dir);
    try std.Io.Dir.cwd().createDirPath(io, data_dir);
    try std.Io.Dir.cwd().createDirPath(io, proj_dir);
    try std.Io.Dir.cwd().createDirPath(io, log_dir);

    // Pre-seed settings.json with a legacy full-agent OpenCode Go provider to test BOTH
    // the one-time settings migration adding "opencode" AND live OPENCODE_CONFIG_CONTENT routing.
    const settings_path = try std.fs.path.join(a, &.{ data_dir, "settings.json" });
    defer a.free(settings_path);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = settings_path,
        .data =
        \\{"model_providers":[{"id":"opencode-go","name":"OpenCode Go","api":"multi","base_url":"https://opencode.ai/inference/go","api_key":"sk-test-go","enabled":true,"agents":["codex","claude","pi","dim"],"models":[{"id":"subq-savant-1.4-free","name":"SubQ Savant 1.4 Free","enabled":true,"native_endpoints":["/v1/chat/completions"]}]}]}
        ,
    });

    const exe = try std.fs.path.joinZ(a, &.{ root, "opencode2" });
    defer a.free(exe);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = exe, .data = fake_opencode });
    _ = std.c.chmod(exe.ptr, 0o755);

    const d = try Daemon.init(a, data_dir, "0.2.0", "release:1:1", "/opt/kephal/kephal");
    defer d.deinit();
    try probeFixture(d, exe, null);
    const subs = try router.Subsystems.init(a, "0.2.0", data_dir, "/opt/kephal/kephal", &d.store);
    defer subs.deinit();
    subs.attach(d);
    defer {
        var i: usize = 0;
        while (i < 400 and (d.active_runs.load(.acquire) != 0 or d.active_dag_runs.load(.acquire) != 0)) : (i += 1) sleepMs(50);
    }

    // 1. Settings load migrated the legacy full-pool provider to include "opencode".
    const snap = try d.snapshotSettingsJsonAlloc();
    defer d.allocator.free(snap);
    try std.testing.expect(std.mem.indexOf(u8, snap, "\"opencode\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, snap, "\"provider_agents_opencode_migrated\":true") != null);

    // 2. Sending a turn with the shared model pool entry injects OPENCODE_CONFIG_CONTENT and selects kephal-opencode-go.
    const proj_p = try std.fmt.allocPrint(a, "{{\"Path\":\"{s}\",\"Name\":\"OCPool\"}}", .{proj_dir});
    defer a.free(proj_p);
    const proj_body = try rpc(a, d, "project.open", proj_p);
    defer a.free(proj_body);
    const pp = try shared.protocol.parse(shared.protocol.Project, a, proj_body);
    defer pp.deinit();

    const tc_p = try std.fmt.allocPrint(a, "{{\"ProjectID\":\"{s}\",\"Title\":\"Pool\",\"Runtime\":\"opencode\",\"Model\":\"opencode-go/subq-savant-1.4-free\",\"Effort\":\"high\"}}", .{pp.value.ID});
    defer a.free(tc_p);
    const t_body = try rpc(a, d, "thread.create", tc_p);
    defer a.free(t_body);
    const pt = try shared.protocol.parse(shared.protocol.Thread, a, t_body);
    defer pt.deinit();

    const send_p = try std.json.Stringify.valueAlloc(a, .{ .ThreadID = pt.value.ID, .Text = if (scenario == .steer) "PROMPT_STEER" else "hello from pool" }, .{});
    defer a.free(send_p);
    const run_body = try rpc(a, d, "run.send", send_p);
    defer a.free(run_body);
    const run_rec = try shared.protocol.parse(shared.protocol.Run, a, run_body);
    defer run_rec.deinit();
    if (scenario == .steer) return exerciseSteering(a, d, log_dir, pt.value.ID, run_rec.value.ID);
    try waitRunState(a, d, run_rec.value.ID, "completed");

    const cfg_txt = try readLogAlloc(a, log_dir, "config_content.json");
    defer a.free(cfg_txt);
    try std.testing.expect(std.mem.indexOf(u8, cfg_txt, "\"kephal-opencode-go\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, cfg_txt, "\"package\":\"@opencode/ai/providers/openai-compatible\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, cfg_txt, "\"baseURL\":\"https://opencode.ai/inference/go/openai/v1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, cfg_txt, "\"apiKey\":\"sk-test-go\"") != null);

    const req_log = try readLogAlloc(a, log_dir, "requests.jsonl");
    defer a.free(req_log);
    try std.testing.expect(std.mem.indexOf(u8, req_log, "\"providerID\":\"kephal-opencode-go\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, req_log, "\"id\":\"subq-savant-1.4-free\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, req_log, "\"variant\":\"high\"") != null);
}

fn exerciseSteering(a: std.mem.Allocator, d: *Daemon, log_dir: []const u8, tid: []const u8, active_id: []const u8) !void {
    errdefer d.cancelActiveRun(active_id);
    try waitForPrompt(a, d, active_id, log_dir, "PROMPT_STEER");
    for (0..400) |_| {
        if (d.canSteerRun(active_id)) break;
        try expectLiveRun(a, d, active_id);
        sleepMs(25);
    } else return error.SteerControlMissing;

    // A client bypassing the composer must not send only the text and lose the rest.
    const unsupported = try std.json.Stringify.valueAlloc(a, .{
        .ThreadID = tid,
        .RunID = active_id,
        .Text = "with skill",
        .Skills = &.{.{ .name = "review" }},
    }, .{});
    defer a.free(unsupported);
    try std.testing.expectError(error.Conflict, d.dispatchRpc("run.steer", "", unsupported, false));

    // A transient loopback close/EOF on a steer POST must transparently retry with the same idempotent ID.
    const drop_once = try std.json.Stringify.valueAlloc(a, .{ .ThreadID = tid, .RunID = active_id, .Text = "drop once" }, .{});
    defer a.free(drop_once);
    const recovered = try rpc(a, d, "run.steer", drop_once);
    defer a.free(recovered);
    const recovered_run = try shared.protocol.parse(shared.protocol.Run, a, recovered);
    defer recovered_run.deinit();
    try std.testing.expectEqualStrings(active_id, recovered_run.value.ID);

    const direct = try std.json.Stringify.valueAlloc(a, .{ .ThreadID = tid, .RunID = active_id, .Text = "direct guidance" }, .{});
    defer a.free(direct);
    const response = try rpc(a, d, "run.steer", direct);
    defer a.free(response);
    const same = try shared.protocol.parse(shared.protocol.Run, a, response);
    defer same.deinit();
    try std.testing.expectEqualStrings(active_id, same.value.ID);

    const send = try std.json.Stringify.valueAlloc(a, .{ .ThreadID = tid, .Text = "queued guidance" }, .{});
    defer a.free(send);
    const queued = try rpc(a, d, "run.send", send);
    defer a.free(queued);
    const item = try shared.protocol.parse(shared.protocol.Run, a, queued);
    defer item.deinit();
    try std.testing.expectEqualStrings("queued", item.value.State);

    const stale = try std.json.Stringify.valueAlloc(a, .{ .RunID = item.value.ID, .Mode = "steer", .ActiveRunID = "stale" }, .{});
    defer a.free(stale);
    try std.testing.expectError(error.Conflict, d.dispatchRpc("run.promote", "", stale, false));
    const promote = try std.json.Stringify.valueAlloc(a, .{ .RunID = item.value.ID, .Mode = "steer", .ActiveRunID = active_id }, .{});
    defer a.free(promote);
    // A 409 must leave the original run queued. A manual retry uses the same inbox ID.
    try std.testing.expectError(error.Conflict, d.dispatchRpc("run.promote", "", promote, false));
    try waitRunState(a, d, item.value.ID, "queued");
    const accepted = try rpc(a, d, "run.promote", promote);
    defer a.free(accepted);
    try std.testing.expect(std.mem.indexOf(u8, accepted, "\"Mode\":\"steer\"") != null);
    try waitRunState(a, d, item.value.ID, "cancelled");
    try waitRunState(a, d, active_id, "completed");
    try std.testing.expect(!d.canSteerRun(active_id));
    try std.testing.expectError(error.Conflict, d.dispatchRpc("run.steer", "", direct, false));

    const log = try readLogAlloc(a, log_dir, "requests.jsonl");
    defer a.free(log);
    const dropped = try readLogAlloc(a, log_dir, "dropped");
    defer a.free(dropped);
    try std.testing.expect(dropped.len > 0);
    try std.testing.expectEqual(2, countOf(log, dropped));
    const rejected = try readLogAlloc(a, log_dir, "rejected");
    defer a.free(rejected);
    try std.testing.expect(rejected.len > 0);
    try std.testing.expectEqual(2, countOf(log, rejected));
    try std.testing.expectEqual(1, countOf(log, "\"POST\",\"/api/session\""));
    try std.testing.expectEqual(6, countOf(log, "\"POST\",\"/api/session/ses_fake1/prompt\""));
    const timeline = blk: {
        const io = std.Io.Threaded.global_single_threaded.io();
        d.actor_mu.lockUncancelable(io);
        defer d.actor_mu.unlock(io);
        break :blk try d.store.queryThreadTimelineRaw(tid, 0, 200);
    };
    defer a.free(timeline);
    try std.testing.expectEqual(3, countOf(timeline, "\"Kind\":\"steer\""));
    try std.testing.expectEqual(1, countOf(timeline, "followed drop once"));
    try std.testing.expectEqual(1, countOf(timeline, "followed direct guidance"));
    try std.testing.expectEqual(1, countOf(timeline, "followed queued guidance"));
}
