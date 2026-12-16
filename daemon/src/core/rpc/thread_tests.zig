//! Tests of thread.fork (GitHub issue 17) through the real dispatch path.
const std = @import("std");
const shared = @import("shared");
const actor = @import("../actor.zig");
const Daemon = actor.Daemon;
const Subsystems = @import("../router.zig").Subsystems;
const executor = @import("../../runtime/executor.zig");
const Allocator = std.mem.Allocator;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

const Env = struct {
    d: *Daemon,
    subs: *Subsystems,
    project_id: []u8,
    thread_id: []u8,

    fn create(a: Allocator) !Env {
        const d = try Daemon.init(a, ":memory:", "0.2.0-zig", "release:1:1", "/tmp/kephal-zig");
        errdefer d.deinit();
        const subs = try Subsystems.init(a, "0.2.0-zig", ":memory:", "", &d.store);
        errdefer subs.deinit();
        subs.attach(d);
        const p_res = try d.dispatchRpc("project.open", "", "{\"Path\":\"/tmp/kephal-fork\",\"Name\":\"Fork\"}", false);
        defer p_res.deinit(a);
        const pp = try shared.protocol.parse(shared.protocol.Project, a, p_res.body);
        defer pp.deinit();
        const project_id = try a.dupe(u8, pp.value.ID);
        errdefer a.free(project_id);
        const tc = try std.fmt.allocPrint(a, "{{\"ProjectID\":\"{s}\",\"Title\":\"Parent\",\"Runtime\":\"codex\"}}", .{project_id});
        defer a.free(tc);
        const t_res = try d.dispatchRpc("thread.create", "", tc, false);
        defer t_res.deinit(a);
        const pt = try shared.protocol.parse(shared.protocol.Thread, a, t_res.body);
        defer pt.deinit();
        const thread_id = try a.dupe(u8, pt.value.ID);
        // The parent already talks to a native runtime session.
        d.updateThreadProviderIdLocked(thread_id, "codex", "parent-sid", "");
        // e1 user, e2 reply, e3 user, e4 reply still running.
        const rows = [_]struct { id: []const u8, run: []const u8, kind: []const u8, text: []const u8, status: []const u8 }{
            .{ .id = "e1", .run = "run-1", .kind = "input", .text = "Explain the OAuth bug", .status = "completed" },
            .{ .id = "e2", .run = "run-1", .kind = "assistant", .text = "Found stale auth_url", .status = "completed" },
            .{ .id = "e3", .run = "run-2", .kind = "input", .text = "Now fix it", .status = "completed" },
            .{ .id = "e4", .run = "run-2", .kind = "assistant", .text = "Fixing", .status = "running" },
        };
        for (rows, 1..) |r, seq| {
            const json = try std.json.Stringify.valueAlloc(a, .{ .ID = r.id, .ThreadID = thread_id, .RunID = r.run, .Seq = seq, .Kind = r.kind, .Text = r.text, .Status = r.status }, .{});
            defer a.free(json);
            try d.store.upsertTimelineEntry(r.id, thread_id, r.run, @intCast(seq), json);
        }
        return .{ .d = d, .subs = subs, .project_id = project_id, .thread_id = thread_id };
    }

    fn destroy(env: *Env, a: Allocator) void {
        a.free(env.project_id);
        a.free(env.thread_id);
        env.subs.deinit();
        env.d.deinit();
    }

    fn fork(env: *Env, a: Allocator, thread_id: []const u8, entry_id: []const u8, before: bool) !std.json.Parsed(shared.protocol.Thread) {
        const params = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\",\"EntryID\":\"{s}\",\"Before\":{}}}", .{ thread_id, entry_id, before });
        defer a.free(params);
        const res = try env.d.dispatchRpc("thread.fork", "", params, false);
        defer res.deinit(a);
        return shared.protocol.parse(shared.protocol.Thread, a, res.body);
    }

    fn latest(env: *Env, a: Allocator, id: []const u8) !std.json.Parsed(shared.protocol.Thread) {
        const params = try std.json.Stringify.valueAlloc(a, .{ .ThreadID = id, .Latest = true, .Title = "Parent (branch)" }, .{});
        defer a.free(params);
        const res = try env.d.dispatchRpc("thread.fork", "", params, false);
        defer res.deinit(a);
        return shared.protocol.parse(shared.protocol.Thread, a, res.body);
    }

    fn timeline(env: *Env, a: Allocator, thread_id: []const u8) !std.json.Parsed([]const shared.protocol.Entry) {
        const raw = try env.d.store.queryThreadTimelineRaw(thread_id, 0, 100);
        defer a.free(raw);
        return std.json.parseFromSlice([]const shared.protocol.Entry, a, raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    }
};

test "thread.fork copies the history through the selected message and leaves the parent unchanged" {
    const a = std.testing.allocator;
    var env = try Env.create(a);
    defer env.destroy(a);

    const br = try env.fork(a, env.thread_id, "e2", false);
    defer br.deinit();
    const t = br.value;
    try std.testing.expect(!std.mem.eql(u8, t.ID, env.thread_id));
    try std.testing.expectEqualStrings(env.thread_id, t.ForkedFrom);
    try std.testing.expectEqualStrings("e2", t.ForkEntryID);
    try std.testing.expectEqual(@as(i64, 2), t.ForkSeq);
    try std.testing.expectEqualStrings(env.project_id, t.ProjectID);
    try std.testing.expectEqualStrings("Parent", t.Title);
    try std.testing.expectEqualStrings("codex", t.Runtime);
    // The branch never inherits the native session of the parent (issue 13).
    try std.testing.expectEqualStrings("", t.ProviderID);
    try std.testing.expect(t.RuntimeSessions == null);

    // The branch is an independent session of the project.
    const threads = try env.d.store.cachedThreads();
    try std.testing.expect(std.mem.indexOf(u8, threads, t.ID) != null);

    const bt = try env.timeline(a, t.ID);
    defer bt.deinit();
    try std.testing.expectEqual(@as(usize, 2), bt.value.len);
    try std.testing.expectEqualStrings("Explain the OAuth bug", bt.value[0].Text);
    try std.testing.expectEqualStrings("Found stale auth_url", bt.value[1].Text);
    for (bt.value, 1..) |e, seq| {
        try std.testing.expectEqual(@as(i64, @intCast(seq)), e.Seq);
        try std.testing.expectEqualStrings(t.ID, e.ThreadID);
        try std.testing.expect(std.mem.startsWith(u8, e.ID, t.ID));
        try std.testing.expect(std.mem.startsWith(u8, e.RunID, t.ID));
    }

    // Parent rows, ids and session are unchanged.
    const pt = try env.timeline(a, env.thread_id);
    defer pt.deinit();
    try std.testing.expectEqual(@as(usize, 4), pt.value.len);
    const ids = [_][]const u8{ "e1", "e2", "e3", "e4" };
    for (pt.value, ids) |e, id| {
        try std.testing.expectEqualStrings(id, e.ID);
        try std.testing.expectEqualStrings(env.thread_id, e.ThreadID);
    }
    const parent_raw = (try env.d.store.getThreadJsonAlloc(env.thread_id)).?;
    defer a.free(parent_raw);
    const parent = try shared.protocol.parse(shared.protocol.Thread, a, parent_raw);
    defer parent.deinit();
    try std.testing.expectEqualStrings("parent-sid", parent.value.ProviderID);
    try std.testing.expectEqualStrings("", parent.value.ForkedFrom);

    // A branch of the branch gets ids of its own, so no primary key collides.
    const br2 = try env.fork(a, t.ID, bt.value[1].ID, false);
    defer br2.deinit();
    const bt2 = try env.timeline(a, br2.value.ID);
    defer bt2.deinit();
    try std.testing.expectEqual(@as(usize, 2), bt2.value.len);
    try std.testing.expect(!std.mem.eql(u8, bt2.value[0].ID, bt.value[0].ID));
    try std.testing.expectEqualStrings(t.ID, br2.value.ForkedFrom);
}

test "thread.fork Before stops at a user message; a running step becomes interrupted; bad input is refused" {
    const a = std.testing.allocator;
    var env = try Env.create(a);
    defer env.destroy(a);

    const edit = try env.fork(a, env.thread_id, "e3", true);
    defer edit.deinit();
    const et = try env.timeline(a, edit.value.ID);
    defer et.deinit();
    try std.testing.expectEqual(@as(usize, 2), et.value.len);
    try std.testing.expectEqualStrings("Found stale auth_url", et.value[1].Text);

    const full = try env.fork(a, env.thread_id, "e4", false);
    defer full.deinit();
    const ft = try env.timeline(a, full.value.ID);
    defer ft.deinit();
    try std.testing.expectEqual(@as(usize, 4), ft.value.len);
    try std.testing.expectEqualStrings("interrupted", ft.value[3].Status);

    // Edit and resend only starts at a user message.
    try std.testing.expectError(error.InvalidParams, env.fork(a, env.thread_id, "e2", true));
    try std.testing.expectError(error.NotFound, env.fork(a, env.thread_id, "missing", false));
    try std.testing.expectError(error.NotFound, env.fork(a, "no-thread", "e1", false));
    try std.testing.expectError(error.InvalidParams, env.fork(a, env.thread_id, "", false));
}

/// Fake runtime: records the session plan of each turn and the prompt it would send.
const Recorder = struct {
    mu: std.Io.Mutex = .init,
    finished: std.atomic.Value(usize) = .init(0),
    n: usize = 0,
    threads: [4][24]u8 = undefined,
    providers: [4][16]u8 = undefined,
    provider_lens: [4]usize = @splat(0),
    plans: [4]executor.ContextPlan = undefined,
    prompts: [4]?[]u8 = @splat(null),

    fn run(ctx: ?*anyopaque, daemon: *Daemon, spec: *executor.LiveTurnSpec) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx.?));
        const a = daemon.allocator;
        defer _ = self.finished.fetchAdd(1, .acq_rel);
        defer {
            spec.deinit(a);
            a.destroy(spec);
            _ = daemon.active_runs.fetchSub(1, .acq_rel);
        }
        const plan = executor.contextPlan(spec.runtime, spec.provider_id, spec.branch);
        const prompt = executor.buildTurnPromptAlloc(a, daemon, spec) catch null;
        {
            self.mu.lockUncancelable(io());
            defer self.mu.unlock(io());
            const i = self.n;
            self.n += 1;
            if (i < 4) {
                @memcpy(self.threads[i][0..], spec.thread_id[0..24]);
                const pl = @min(spec.provider_id.len, 16);
                @memcpy(self.providers[i][0..pl], spec.provider_id[0..pl]);
                self.provider_lens[i] = pl;
                self.plans[i] = plan;
                self.prompts[i] = prompt;
            } else if (prompt) |pr| a.free(pr);
        }
        {
            daemon.actor_mu.lockUncancelable(io());
            defer daemon.actor_mu.unlock(io());
            if (daemon.isCurrentWriterLocked(spec.thread_id, spec.run_id, spec.epoch)) {
                const body = std.fmt.allocPrint(a, "{{\"ID\":\"{s}\",\"ThreadID\":\"{s}\",\"Kind\":\"agent\",\"State\":\"completed\",\"Epoch\":{d}}}", .{ spec.run_id, spec.thread_id, spec.epoch }) catch return;
                defer a.free(body);
                daemon.store.updateRunJson(spec.run_id, "completed", body) catch {};
            }
        }
        daemon.finishThreadLeaseAndDrain(spec.thread_id, spec.run_id, spec.epoch);
    }

    fn wait(self: *Recorder, count: usize) !void {
        var i: usize = 0;
        while (i < 2000) : (i += 1) {
            if (self.finished.load(.acquire) >= count) return;
            io().sleep(.fromMilliseconds(5), .awake) catch {};
        }
        return error.Timeout;
    }

    fn deinit(self: *Recorder, a: Allocator) void {
        for (self.prompts) |p| if (p) |pr| a.free(pr);
    }
};

test "latest session branch continues the entire conversation without reusing the parent's provider" {
    const a = std.testing.allocator;
    var env = try Env.create(a);
    defer env.destroy(a);
    var rec: Recorder = .{};
    defer rec.deinit(a);
    env.d.turn_runner_hook = Recorder.run;
    env.d.turn_runner_hook_ctx = &rec;

    const branch = try env.latest(a, env.thread_id);
    defer branch.deinit();
    try std.testing.expectEqualStrings("Parent (branch)", branch.value.Title);
    try std.testing.expectEqualStrings(env.thread_id, branch.value.ForkedFrom);
    try std.testing.expectEqualStrings("e4", branch.value.ForkEntryID);
    try std.testing.expectEqual(4, branch.value.ForkSeq);
    const params = try std.json.Stringify.valueAlloc(a, .{ .ThreadID = branch.value.ID, .Text = "Continue here" }, .{});
    defer a.free(params);
    const sent = try env.d.dispatchRpc("run.send", "", params, false);
    defer sent.deinit(a);
    try rec.wait(1);
    try std.testing.expectEqual(0, rec.provider_lens[0]);
    const prompt = rec.prompts[0] orelse return error.MissingHistory;
    for ([_][]const u8{ "Explain the OAuth bug", "Found stale auth_url", "Now fix it", "Fixing", "Continue here" }) |text| {
        try std.testing.expectEqual(1, std.mem.count(u8, prompt, text));
    }
    const original = try env.timeline(a, env.thread_id);
    defer original.deinit();
    try std.testing.expectEqual(4, original.value.len);
    try std.testing.expectEqualStrings("running", original.value[3].Status);
    const copied = try env.timeline(a, branch.value.ID);
    defer copied.deinit();
    try std.testing.expectEqual(5, copied.value.len);
    try std.testing.expectEqualStrings("interrupted", copied.value[3].Status);
    try std.testing.expectEqualStrings("Continue here", copied.value[4].Text);
}

test "latest fork handles an empty thread and copies history across page boundaries" {
    const a = std.testing.allocator;
    var env = try Env.create(a);
    defer env.destroy(a);
    const empty = try env.fork(a, env.thread_id, "e1", true);
    defer empty.deinit();
    const blank = try env.latest(a, empty.value.ID);
    defer blank.deinit();
    try std.testing.expectEqual(0, blank.value.ForkSeq);
    try std.testing.expectEqualStrings("", blank.value.ForkEntryID);
    for (5..1004) |i| {
        var buf: [32]u8 = undefined;
        const id = try std.fmt.bufPrint(&buf, "e{d}", .{i});
        const entry = try std.json.Stringify.valueAlloc(a, .{ .ID = id, .ThreadID = env.thread_id, .Seq = i, .Kind = "assistant", .Text = "more" }, .{});
        defer a.free(entry);
        try env.d.store.upsertTimelineEntry(id, env.thread_id, "", @intCast(i), entry);
    }
    const branch = try env.latest(a, env.thread_id);
    defer branch.deinit();
    try std.testing.expectEqualStrings("e1003", branch.value.ForkEntryID);
    try std.testing.expectEqual(1003, branch.value.ForkSeq);
    const page = try env.d.store.queryThreadTimelinePageAlloc(branch.value.ID, 0, 5, 10);
    defer a.free(page.entries_json);
    const first = try shared.protocol.parse([]const shared.protocol.Entry, a, page.entries_json);
    defer first.deinit();
    try std.testing.expectEqual(4, first.value.len);
    try std.testing.expectEqualStrings("Explain the OAuth bug", first.value[0].Text);
}

test "a titled reference gives a resumed runtime the other conversation once and never embeds it in the timeline" {
    const a = std.testing.allocator;
    var env = try Env.create(a);
    defer env.destroy(a);
    var rec: Recorder = .{};
    defer rec.deinit(a);
    env.d.turn_runner_hook = Recorder.run;
    env.d.turn_runner_hook_ctx = &rec;
    const source = try env.latest(a, env.thread_id);
    defer source.deinit();
    const sid = source.value.ID;
    for ([_][]const u8{ "reasoning", "tool", "steer", "assistant" }, 5..) |kind, seq| {
        const body: []const u8 = if (seq == 8) "分支专属回复" else "PRIVATE";
        const row = try std.json.Stringify.valueAlloc(a, .{ .ID = kind, .ThreadID = sid, .Seq = seq, .Kind = kind, .Text = body, .Status = if (seq == 7) @as([]const u8, "declined") else "completed" }, .{});
        defer a.free(row);
        try env.d.store.upsertTimelineEntry(kind, sid, "", @intCast(seq), row);
    }
    const tag = try shared.session_reference.format(a, sid, source.value.Title, true);
    defer a.free(tag);
    const msg = try std.mem.concat(a, u8, &.{ "根据 ", tag, " 继续 ", tag });
    defer a.free(msg);
    const params = try std.json.Stringify.valueAlloc(a, .{ .ThreadID = env.thread_id, .Text = msg }, .{});
    defer a.free(params);
    const sent = try env.d.dispatchRpc("run.send", "", params, false);
    defer sent.deinit(a);
    try rec.wait(1);
    try std.testing.expectEqual(executor.ContextPlan.resume_session, rec.plans[0]);
    const prompt = rec.prompts[0] orelse return error.MissingReference;
    try std.testing.expectEqual(1, std.mem.count(u8, prompt, "分支专属回复"));
    try std.testing.expectEqual(1, std.mem.count(u8, prompt, "Explain the OAuth bug"));
    try std.testing.expect(std.mem.indexOf(u8, prompt, "PRIVATE") == null);
    try std.testing.expect(std.mem.endsWith(u8, prompt, msg));
    const visible = try env.timeline(a, env.thread_id);
    defer visible.deinit();
    try std.testing.expectEqualStrings(msg, visible.value[4].Text);
    const context = @import("../../runtime/session_context.zig");
    try std.testing.expect(try context.expandLocked(a, &env.d.store, sid, tag, 0) == null);
    try std.testing.expect(try context.expandLocked(a, &env.d.store, env.thread_id, sid, 0) == null);
    try std.testing.expect(try context.expandLocked(a, &env.d.store, env.thread_id, msg, msg.len) == null);
}

test "edit and resend runs on a new runtime session with the earlier conversation; the parent keeps its session" {
    const a = std.testing.allocator;
    var env = try Env.create(a);
    defer env.destroy(a);
    var rec: Recorder = .{};
    defer rec.deinit(a);
    env.d.turn_runner_hook = Recorder.run;
    env.d.turn_runner_hook_ctx = &rec;

    // Edit and resend at e3: fork before e3, then send the edited text on the branch.
    const br = try env.fork(a, env.thread_id, "e3", true);
    defer br.deinit();
    const send = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\",\"Text\":\"Fix it with a refresh token\"}}", .{br.value.ID});
    defer a.free(send);
    const r1 = try env.d.dispatchRpc("run.send", "", send, false);
    defer r1.deinit(a);
    try rec.wait(1);

    // A later turn on the parent still resumes the parent session.
    const psend = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\",\"Text\":\"parent follow-up\"}}", .{env.thread_id});
    defer a.free(psend);
    const r2 = try env.d.dispatchRpc("run.send", "", psend, false);
    defer r2.deinit(a);
    try rec.wait(2);

    try std.testing.expectEqualStrings(br.value.ID, &rec.threads[0]);
    try std.testing.expectEqualStrings("", rec.providers[0][0..rec.provider_lens[0]]);
    try std.testing.expectEqual(executor.ContextPlan.prompt_handoff, rec.plans[0]);
    const handoff = rec.prompts[0] orelse return error.MissingHandoff;
    try std.testing.expect(std.mem.indexOf(u8, handoff, "Explain the OAuth bug") != null);
    try std.testing.expect(std.mem.indexOf(u8, handoff, "Found stale auth_url") != null);
    try std.testing.expect(std.mem.indexOf(u8, handoff, "Fix it with a refresh token") != null);
    // The replaced message is not part of the branch.
    try std.testing.expect(std.mem.indexOf(u8, handoff, "Now fix it") == null);

    try std.testing.expectEqualStrings(env.thread_id, &rec.threads[1]);
    try std.testing.expectEqualStrings("parent-sid", rec.providers[1][0..rec.provider_lens[1]]);
    try std.testing.expectEqual(executor.ContextPlan.resume_session, rec.plans[1]);

    // The edit changed only the branch.
    const pt = try env.timeline(a, env.thread_id);
    defer pt.deinit();
    try std.testing.expectEqual(@as(usize, 5), pt.value.len);
    try std.testing.expectEqualStrings("Now fix it", pt.value[2].Text);
    try std.testing.expectEqualStrings("parent follow-up", pt.value[4].Text);
    const bt = try env.timeline(a, br.value.ID);
    defer bt.deinit();
    try std.testing.expectEqual(@as(usize, 3), bt.value.len);
    try std.testing.expectEqualStrings("Fix it with a refresh token", bt.value[2].Text);
}

test "contextPlan: each runtime resumes only its own bound session" {
    const P = executor.ContextPlan;
    for ([_][]const u8{ "claude", "codex", "pi", "opencode", "agy" }) |rt| {
        try std.testing.expectEqual(P.resume_session, executor.contextPlan(rt, "sid", true));
        try std.testing.expectEqual(P.resume_session, executor.contextPlan(rt, "sid", false));
    }
    for ([_][]const u8{ "claude", "codex", "pi", "opencode" }) |rt| {
        try std.testing.expectEqual(P.prompt_handoff, executor.contextPlan(rt, "", true));
        try std.testing.expectEqual(P.fresh, executor.contextPlan(rt, "", false));
    }
    try std.testing.expectEqual(P.runner_handoff, executor.contextPlan("agy", "", true));
    try std.testing.expectEqual(P.runner_handoff, executor.contextPlan("AGY", "", false));
}
