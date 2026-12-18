//! Actor-owned handoff to the same single-writer queue as interactive runs.
//! Every public entry point requires actor_mu. No worker may start inside the transaction.
const std = @import("std");
const shared = @import("shared");
const Daemon = @import("../core/actor.zig").Daemon;
const sqlite = @import("../c_libs.zig").sqlite;
const store = @import("store.zig");
const executor = @import("../runtime/executor.zig");
const title = @import("../runtime/title.zig");
const Str = []const u8;
const Allocator = std.mem.Allocator;

pub const Request = struct {
    bot_id: Str,
    message_id: Str,
    step: i64,
    scope_project_id: Str,
    project_id: Str,
    thread_id: Str,
    agent: Str,
    task: Str,
};

fn eq(left: Str, right: Str) bool {
    return std.mem.eql(u8, left, right);
}

fn string(object: std.json.ObjectMap, name: Str) Str {
    const v = object.get(name) orelse return "";
    return if (v == .string) v.string else "";
}

fn query(d: *Daemon, statement: Str, binds: []const Str) !*sqlite.Stmt {
    var ptr: ?*sqlite.Stmt = null;
    if (sqlite.sqlite3_prepare_v2(d.store.db, statement.ptr, @intCast(statement.len), &ptr, null) != sqlite.OK) return error.SqlitePrepareFailed;
    errdefer _ = sqlite.sqlite3_finalize(ptr.?);
    for (binds, 1..) |b, i| try sqlite.bindText(ptr.?, @intCast(i), b);
    return ptr.?;
}

fn row(stmt: *sqlite.Stmt) !bool {
    return switch (sqlite.sqlite3_step(stmt)) {
        sqlite.ROW => true,
        sqlite.DONE => false,
        else => error.SqliteStepFailed,
    };
}

fn replay(d: *Daemon, ar: Allocator, req: Request) !?Str {
    const st = try query(d,
        \\SELECT run_id, project_id, requested_thread_id, agent, task
        \\FROM bot_dispatches WHERE bot_id=? AND message_id=? AND step=?
    , &.{ req.bot_id, req.message_id });
    defer _ = sqlite.sqlite3_finalize(st);
    if (sqlite.sqlite3_bind_int64(st, 3, req.step) != sqlite.OK) return error.SqliteBindFailed;
    if (!try row(st)) return null;
    for ([_]Str{ req.project_id, req.thread_id, req.agent, req.task }, 1..) |value, i| {
        if (!eq(sqlite.columnSlice(st, @intCast(i)), value)) return error.CommandConflict;
    }
    return try ar.dupe(u8, sqlite.columnSlice(st, 0));
}

fn currentVersion(d: *Daemon, req: Request) !i64 {
    const st = try query(d,
        \\SELECT json_extract(b.data, '$.version')
        \\FROM bots b JOIN projects p ON p.id=?
        \\JOIN bot_messages m ON m.bot_id=b.id AND m.id=? AND m.role='user'
        \\AND m.conversation_id=coalesce(json_extract(b.data, '$.conversation_id'), '')
        \\WHERE b.id=? AND coalesce(json_extract(b.data, '$.project_id'), '')=?
        \\AND NOT coalesce(json_extract(b.data, '$.invalidated'), 0)
        \\AND NOT coalesce(json_extract(CAST(p.data AS TEXT), '$.Archived'), 0)
    , &.{ req.project_id, req.message_id, req.bot_id, req.scope_project_id });
    defer _ = sqlite.sqlite3_finalize(st);
    if (!try row(st)) return error.Forbidden;
    return sqlite.sqlite3_column_int64(st, 0);
}

// A human turn on this thread serializes through the existing queue. Other
// threads can run concurrently only when their working directories differ.
fn worktreeBusy(d: *Daemon, thread_id: Str, worktree: Str) !bool {
    const st = try query(d,
        \\SELECT 1 FROM threads t JOIN runs r ON r.thread_id=t.id
        \\WHERE t.worktree=? AND t.id<>? AND r.state IN ('running','dispatching','cancelling','needs_reconcile')
        \\LIMIT 1
    , &.{ worktree, thread_id });
    defer _ = sqlite.sqlite3_finalize(st);
    return row(st);
}

// Session markers in the prompt expand into real history in the executor.
fn referencesInProject(d: *Daemon, project_id: Str, task: Str) !bool {
    var it: shared.session_reference.Iterator = .{ .rest = task };
    while (it.next()) |ref| {
        const st = try query(d, "SELECT 1 FROM threads WHERE id=? AND project_id=?", &.{ ref, project_id });
        defer _ = sqlite.sqlite3_finalize(st);
        if (!try row(st)) return false;
    }
    return true;
}

/// Check both the indexed ownership columns and the JSON fields read by the worker.
/// ProviderID may legitimately change when an earlier queued turn creates its session.
pub fn validLocked(d: *Daemon, bot_id: Str, thread_id: Str, run_id: Str) !bool {
    const st = try query(d,
        \\SELECT j.project_id, j.task, j.worktree FROM bot_dispatches j
        \\JOIN bots b ON b.id=j.bot_id
        \\JOIN projects p ON p.id=j.project_id
        \\JOIN threads t ON t.id=j.thread_id AND t.project_id=p.id
        \\JOIN runs r ON r.id=j.run_id AND r.thread_id=t.id
        \\WHERE j.bot_id=? AND j.thread_id=? AND j.run_id=? AND r.state='queued'
        \\AND j.bot_version=json_extract(b.data, '$.version')
        \\AND NOT coalesce(json_extract(b.data, '$.invalidated'), 0)
        \\AND coalesce(json_extract(b.data, '$.project_id'), '') IN ('',p.id)
        \\AND NOT coalesce(json_extract(CAST(p.data AS TEXT), '$.Archived'), 0)
        \\AND json_extract(CAST(t.data AS TEXT), '$.ProjectID')=p.id
        \\AND json_extract(CAST(t.data AS TEXT), '$.ID')=t.id
        \\AND NOT coalesce(json_extract(CAST(t.data AS TEXT), '$.Archived'), 0)
        \\AND t.storage_tier<>'archived'
        \\AND coalesce(json_extract(CAST(t.data AS TEXT), '$.StorageTier'), '')<>'archived'
        \\AND coalesce(json_extract(CAST(t.data AS TEXT), '$.Role'), '')=''
        \\AND coalesce(json_extract(CAST(t.data AS TEXT), '$.TaskID'), '')=''
        \\AND json_extract(CAST(t.data AS TEXT), '$.Runtime')=j.agent
        \\AND coalesce(json_extract(CAST(t.data AS TEXT), '$.Model'), '')=j.model
        \\AND coalesce(json_extract(CAST(t.data AS TEXT), '$.PermissionMode'), '')=j.permission_mode
        \\AND json_extract(CAST(t.data AS TEXT), '$.Worktree')=j.worktree
        \\AND t.worktree=j.worktree AND j.worktree<>''
        \\AND json_extract(CAST(r.data AS TEXT), '$.Input')=j.task
    , &.{ bot_id, thread_id, run_id });
    defer _ = sqlite.sqlite3_finalize(st);
    if (!try row(st)) return false;
    if (try worktreeBusy(d, thread_id, sqlite.columnSlice(st, 2))) return false;
    return referencesInProject(d, sqlite.columnSlice(st, 0), sqlite.columnSlice(st, 1));
}

pub fn submitLocked(d: *Daemon, ar: Allocator, req: Request) anyerror!Str {
    if (d.draining.load(.acquire) or d.stopping.load(.acquire)) return error.DaemonRestarting;
    if (req.bot_id.len == 0 or req.message_id.len == 0 or req.step < 0 or req.project_id.len == 0 or
        !title.isKnownRuntime(req.agent) or std.mem.trim(u8, req.task, " \t\r\n").len == 0) return error.InvalidParams;
    if (eq(req.project_id, "__dag_headless__") or
        (req.scope_project_id.len != 0 and !eq(req.scope_project_id, req.project_id))) return error.Forbidden;
    const version = try currentVersion(d, req);
    if (try replay(d, ar, req)) |id| return id;
    if (!try referencesInProject(d, req.project_id, req.task)) return error.Forbidden;

    const io = std.Io.Threaded.global_single_threaded.io();
    const run_id = try store.id(ar);
    const now = try executor.formatIsoNowAlloc(ar);

    try sqlite.exec(d.store.db, "BEGIN IMMEDIATE");
    errdefer sqlite.exec(d.store.db, "ROLLBACK") catch {};
    var created_seq: ?i64 = null;
    const raw = if (req.thread_id.len == 0) blk: {
        const params = try std.json.Stringify.valueAlloc(ar, .{
            .ProjectID = req.project_id,
            .Runtime = req.agent,
            .PermissionMode = "approval-required",
            .Title = try title.deriveSessionTitleAlloc(ar, req.task, "Bot"),
        }, .{});
        const result = try d.handleCoreLocked("thread.create", run_id, params, false);
        errdefer result.deinit(d.allocator);
        created_seq = try d.store.maxEventSeq();
        break :blk result.body;
    } else (try d.store.getThreadJsonAlloc(req.thread_id)) orelse return error.NotFound;
    defer d.allocator.free(raw);
    var thread = try std.json.parseFromSliceLeaky(std.json.Value, ar, raw, .{});
    if (thread != .object) return error.InvalidState;
    const tid = string(thread.object, "ID");
    if (tid.len == 0 or (req.thread_id.len > 0 and !eq(tid, req.thread_id)) or
        !eq(string(thread.object, "ProjectID"), req.project_id)) return error.Forbidden;
    if (!eq(string(thread.object, "Runtime"), req.agent)) return error.Conflict;
    if (try worktreeBusy(d, tid, string(thread.object, "Worktree"))) return error.WorktreeBusy;
    if (created_seq == null) {
        try thread.object.put(ar, "LastActiveAt", .{ .string = now });
        try d.store.updateThreadJson(tid, try std.json.Stringify.valueAlloc(ar, thread, .{}));
    }
    const queued = try d.queueRunLocked(tid, thread.object, run_id, req.task, &.{}, now, req.bot_id);
    defer d.allocator.free(queued.raw);
    try store.exec(&d.store,
        \\INSERT INTO bot_dispatches(bot_id,message_id,step,project_id,thread_id,run_id,agent,task,
        \\  requested_thread_id,bot_version,worktree,model,permission_mode)
        \\VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)
    , &.{
        req.bot_id,                                    req.message_id,                    try std.fmt.allocPrint(ar, "{d}", .{req.step}),
        req.project_id,                                tid,                               run_id,
        req.agent,                                     req.task,                          req.thread_id,
        try std.fmt.allocPrint(ar, "{d}", .{version}), string(thread.object, "Worktree"), string(thread.object, "Model"),
        string(thread.object, "PermissionMode"),
    });
    if (!try validLocked(d, req.bot_id, tid, run_id)) return error.Forbidden;
    try sqlite.exec(d.store.db, "COMMIT");

    d.event_cv.broadcast(io);
    if (created_seq) |seq| d.broadcastDelta(seq, .{ .threads = true }, tid, .thread_upsert, raw);
    d.broadcastDelta(queued.seq, .{ .threads = true, .runs = true }, tid, .run_upsert, queued.raw);
    d.drainThreadQueueLocked(tid);
    return run_id;
}

pub fn failLocked(d: *Daemon, thread_id: Str, run_id: Str, parsed: *std.json.Parsed(std.json.Value), detail: Str) !void {
    const ar = parsed.arena.allocator();
    try parsed.value.object.put(ar, "State", .{ .string = "failed" });
    try parsed.value.object.put(ar, "Detail", .{ .string = detail });
    try parsed.value.object.put(ar, "Error", .{ .string = detail });
    try parsed.value.object.put(ar, "FinishedAt", .{ .string = try executor.formatIsoNowAlloc(ar) });
    const raw = try std.json.Stringify.valueAlloc(ar, parsed.value, .{});
    try d.store.updateRunJson(run_id, "failed", raw);
    const seq = try d.store.emitEvent("RunFinished", "bot", thread_id, run_id, 0, null);
    d.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
    d.broadcastDelta(seq, .{ .runs = true }, thread_id, .run_upsert, raw);
}

pub fn cancelLocked(d: *Daemon, bot_id: Str, run_id: Str) anyerror!void {
    {
        const st = try query(d,
            \\SELECT 1 FROM bot_dispatches j
            \\JOIN bots b ON b.id=j.bot_id
            \\JOIN bot_messages m ON m.bot_id=b.id AND m.id=j.message_id
            \\AND m.conversation_id=coalesce(json_extract(b.data, '$.conversation_id'), '')
            \\JOIN threads t ON t.id=j.thread_id AND t.project_id=j.project_id
            \\JOIN runs r ON r.id=j.run_id AND r.thread_id=t.id
            \\WHERE j.bot_id=? AND j.run_id=? AND NOT coalesce(json_extract(b.data, '$.invalidated'), 0)
            \\AND coalesce(json_extract(b.data, '$.project_id'), '') IN ('',j.project_id)
        , &.{ bot_id, run_id });
        defer _ = sqlite.sqlite3_finalize(st);
        if (!try row(st)) return error.NotFound;
    }
    const args = try std.json.Stringify.valueAlloc(d.allocator, .{ .RunID = run_id }, .{});
    defer d.allocator.free(args);
    const result = try d.handleCoreLocked("run.cancel", "", args, false);
    result.deinit(d.allocator);
}

const Fixture = struct {
    const t = std.testing;
    const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };
    const projects = [_]Str{ "p", "q" };

    fn setup(ar: Allocator, scope: Str) !*Daemon {
        const d = try Daemon.init(t.allocator, ":memory:", "v", "build", "exe");
        errdefer d.deinit();
        try d.store.upsertProject("p", "/p", "{\"ID\":\"p\",\"Path\":\"/p\"}");
        try d.store.upsertProject("q", "/q", "{\"ID\":\"q\",\"Path\":\"/q\"}");
        const bot: shared.protocol.Bot = .{ .id = "bot", .project_id = scope, .version = 1, .conversation_id = "v1" };
        try store.set(ar, &d.store, bot);
        try store.send(&d.store, bot, "m", "client", "do work", "fp");
        return d;
    }

    fn request(scope: Str) Request {
        return .{ .bot_id = "bot", .message_id = "m", .step = 0, .scope_project_id = scope, .project_id = "p", .thread_id = "", .agent = "codex", .task = "do work" };
    }

    fn run(d: *Daemon, ar: Allocator, id: Str) !shared.protocol.Run {
        const raw = (try d.store.getRunJsonAlloc(id)) orelse return error.NotFound;
        defer d.allocator.free(raw);
        return std.json.parseFromSliceLeaky(shared.protocol.Run, ar, raw, opts);
    }

    fn thread(d: *Daemon, ar: Allocator, id: Str) !shared.protocol.Thread {
        const raw = (try d.store.getThreadJsonAlloc(id)) orelse return error.NotFound;
        defer d.allocator.free(raw);
        return std.json.parseFromSliceLeaky(shared.protocol.Thread, ar, raw, opts);
    }

    fn call(d: *Daemon, ar: Allocator, method: Str, args: anytype) !Str {
        const params = try std.json.Stringify.valueAlloc(ar, args, .{});
        const res = try d.handleCoreLocked(method, "", params, false);
        defer res.deinit(d.allocator);
        return ar.dupe(u8, res.body);
    }
};

test "Bot manual dispatch shows the matching run in chat and subsequent model context" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const d = try Fixture.setup(ar, "p");
    defer d.deinit();
    try store.exec(&d.store, "UPDATE bot_messages SET fingerprint='manual/test' WHERE id='m'", &.{});
    const id = try submitLocked(d, ar, Fixture.request("p"));
    const bot = try store.load(ar, &d.store, "bot");
    var state: shared.protocol.BotState = .{};
    try t.expect((try store.summaries(ar, &d.store))[0].running);
    try store.messages(ar, &d.store, bot, "", null, &state);
    try t.expectEqual(3, state.messages.len);
    try t.expectEqualStrings("assistant", state.messages[2].role);
    try t.expect(state.messages[2].created_at.len > 0);
    try t.expectEqualStrings("codex", state.messages[2].tool);
    try t.expectEqualStrings((try Fixture.run(d, ar, id)).State, state.messages[2].status);
    const previous = try store.history(ar, &d.store, bot, "next");
    try t.expectEqual(2, previous.len);
    try t.expectEqualStrings(state.messages[2].id, previous[1].id);
    try cancelLocked(d, bot.id, id);
    try store.exec(&d.store, "UPDATE runs SET summary_json=json_set(summary_json,'$.FinishedAt','2026-12-05T08:17:12Z') WHERE id=?", &.{id});
    try store.messages(ar, &d.store, bot, "", null, &state);
    try t.expectEqualStrings("2026-12-05T08:17:12Z", state.messages[2].created_at);
    try store.exec(&d.store, "UPDATE bot_dispatches SET result='reported' WHERE run_id=?", &.{id});
    try t.expectEqualStrings("reported", (try store.summaries(ar, &d.store))[0].preview);
}

test "Bot dispatch: six runtimes, two simultaneous projects, idempotent submit and scoped cancel" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const d = try Fixture.setup(ar, "");
    defer d.deinit();

    var previous: Str = "";
    for (title.known_runtimes, 0..) |agent, i| {
        var req = Fixture.request("");
        req.agent = agent;
        req.project_id = Fixture.projects[i % 2];
        req.step = @intCast(i);
        const id = try submitLocked(d, ar, req);
        const r = try Fixture.run(d, ar, id);
        const thread = try Fixture.thread(d, ar, r.ThreadID);
        try t.expectEqualStrings("running", r.State);
        try t.expectEqualStrings(agent, r.Runtime);
        try t.expectEqualStrings(req.project_id, thread.ProjectID);
        try t.expectEqualStrings("approval-required", thread.PermissionMode);
        try t.expectEqualStrings(id, try submitLocked(d, ar, req));
        req.task = "changed";
        try t.expectError(error.CommandConflict, submitLocked(d, ar, req));
        req.step += 1;
        try t.expectError(error.WorktreeBusy, submitLocked(d, ar, req));
        try t.expectError(error.NotFound, cancelLocked(d, "wrong", id));
        if (previous.len > 0) {
            try t.expectEqualStrings("running", (try Fixture.run(d, ar, previous)).State);
            try cancelLocked(d, req.bot_id, previous);
            try cancelLocked(d, req.bot_id, previous);
            try t.expectEqualStrings("cancelled", (try Fixture.run(d, ar, previous)).State);
        }
        previous = id;
    }
    try cancelLocked(d, "bot", previous);
    try t.expectEqual(title.known_runtimes.len, (try store.threads(ar, &d.store, .{})).len);
}

test "Bot dispatch: preserve draft, cancel only queued run, reject edits and stale agent, advance human queue" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const d = try Fixture.setup(ar, "p");
    defer d.deinit();
    var req = Fixture.request("p");
    const first = try submitLocked(d, ar, req);
    req.thread_id = (try Fixture.run(d, ar, first)).ThreadID;
    try t.expect(d.isBotRunLocked(req.thread_id));
    _ = try Fixture.call(d, ar, "draft.save", .{ .ThreadID = req.thread_id, .Text = "human draft" });
    req.step = 1;
    const queued = try submitLocked(d, ar, req);
    try t.expectEqualStrings("queued", (try Fixture.run(d, ar, queued)).State);
    try t.expectEqualStrings("human draft", (try Fixture.thread(d, ar, req.thread_id)).Draft);
    try t.expectError(error.Conflict, Fixture.call(d, ar, "run.edit", .{ .RunID = queued, .Text = "edited" }));
    try t.expectError(error.Conflict, Fixture.call(d, ar, "run.promote", .{ .RunID = queued, .Mode = "steer" }));
    try cancelLocked(d, req.bot_id, queued);
    try t.expectEqualStrings("cancelled", (try Fixture.run(d, ar, queued)).State);
    try t.expectEqualStrings("running", (try Fixture.run(d, ar, first)).State);
    req.step = 2;
    const stale = try submitLocked(d, ar, req);
    _ = try Fixture.call(d, ar, "thread.config", .{ .ThreadID = req.thread_id, .Runtime = "claude" });
    req.step = 3;
    try t.expectError(error.Conflict, submitLocked(d, ar, req));
    const raw = try Fixture.call(d, ar, "run.send", .{ .ThreadID = req.thread_id, .Text = "human follow up" });
    const human = try std.json.parseFromSliceLeaky(shared.protocol.Run, ar, raw, Fixture.opts);
    try t.expectError(error.NotFound, cancelLocked(d, req.bot_id, human.ID));
    try cancelLocked(d, req.bot_id, first);
    const failed = try Fixture.run(d, ar, stale);
    try t.expectEqualStrings("failed", failed.State);
    try t.expectEqualStrings("BotDispatchConflict", failed.Error);
    try t.expectEqualStrings("running", (try Fixture.run(d, ar, human.ID)).State);
    try t.expect(!d.isBotRunLocked(req.thread_id));
}

test "Bot dispatch: enforce project, message, session marker and thread ownership, invalidate on delete" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const d = try Fixture.setup(ar, "p");
    defer d.deinit();
    var req = Fixture.request("p");
    req.project_id = "q";
    try t.expectError(error.Forbidden, submitLocked(d, ar, req));
    req.scope_project_id = "";
    try t.expectError(error.Forbidden, submitLocked(d, ar, req));
    req = Fixture.request("p");
    req.message_id = "bad";
    try t.expectError(error.Forbidden, submitLocked(d, ar, req));
    req.message_id = "m";
    const foreign = try Fixture.call(d, ar, "thread.create", .{ .ProjectID = "q", .Runtime = "codex" });
    req.thread_id = (try std.json.parseFromSliceLeaky(shared.protocol.Thread, ar, foreign, Fixture.opts)).ID;
    try t.expectError(error.Forbidden, submitLocked(d, ar, req));
    req.task = try shared.session_reference.format(ar, req.thread_id, "foreign", true);
    req.thread_id = "";
    try t.expectError(error.Forbidden, submitLocked(d, ar, req));
    req.task = "do work";
    const target = try Fixture.call(d, ar, "thread.create", .{ .ProjectID = "p", .Runtime = "codex" });
    req.thread_id = (try std.json.parseFromSliceLeaky(shared.protocol.Thread, ar, target, Fixture.opts)).ID;
    for ([_]Str{ "Role", "TaskID", "Archived" }) |field| {
        var obj = try std.json.parseFromSliceLeaky(std.json.Value, ar, target, .{});
        try obj.object.put(ar, field, if (eq(field, "Archived")) .{ .bool = true } else .{ .string = "dag-node" });
        try d.store.updateThreadJson(req.thread_id, try std.json.Stringify.valueAlloc(ar, obj, .{}));
        try t.expectError(error.Forbidden, submitLocked(d, ar, req));
    }
    try d.store.deleteProject("p");
    try d.store.upsertProject("p", "/p", "{\"ID\":\"p\",\"Path\":\"/p\"}");
    const bot = try store.load(ar, &d.store, "bot");
    try t.expect(bot.invalidated);
    try t.expectEqual(2, bot.version);
    req.thread_id = "";
    try t.expectError(error.Forbidden, submitLocked(d, ar, req));
}

test "Bot dispatch: receipt failure rolls back thread, run and events, then retry starts once" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const d = try Fixture.setup(ar, "");
    defer d.deinit();
    const req = Fixture.request("");
    const original_seq = try d.store.maxEventSeq();
    try sqlite.exec(d.store.db, "CREATE TRIGGER fail_dispatch BEFORE INSERT ON bot_dispatches BEGIN SELECT RAISE(FAIL, 'fixture'); END;");
    try t.expectError(error.SqliteStepFailed, submitLocked(d, ar, req));
    try t.expectEqual(original_seq, try d.store.maxEventSeq());
    try t.expectEqual(0, (try store.query(i64, ar, &d.store, "SELECT count(*) FROM runs", &.{}))[0]);
    try t.expectEqual(0, (try store.query(i64, ar, &d.store, "SELECT count(*) FROM threads", &.{}))[0]);
    try t.expectEqual(0, d.thread_leases.count());
    try sqlite.exec(d.store.db, "DROP TRIGGER fail_dispatch");
    const id = try submitLocked(d, ar, req);
    try t.expectEqualStrings("running", (try Fixture.run(d, ar, id)).State);
    try t.expectEqual(1, d.thread_leases.count());
}

test "Bot dispatch: failed worker start releases lease and config changes invalidate pending work" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const d = try Fixture.setup(ar, "p");
    defer d.deinit();
    var req = Fixture.request("p");
    try sqlite.exec(d.store.db,
        \\CREATE TRIGGER fail_start BEFORE UPDATE OF state ON runs
        \\WHEN NEW.state='running' BEGIN SELECT RAISE(FAIL, 'fixture'); END;
    );
    const failed = try Fixture.run(d, ar, try submitLocked(d, ar, req));
    try t.expectEqualStrings("failed", failed.State);
    try t.expectEqualStrings("SqliteStepFailed", failed.Error);
    try t.expectEqual(0, d.thread_leases.count());
    try sqlite.exec(d.store.db, "DROP TRIGGER fail_start");
    req.thread_id = failed.ThreadID;
    req.step = 1;
    const first = try submitLocked(d, ar, req);
    req.step = 2;
    const stale = try submitLocked(d, ar, req);
    var bot = try store.load(ar, &d.store, req.bot_id);
    bot.version += 1;
    try store.set(ar, &d.store, bot);
    try cancelLocked(d, req.bot_id, first);
    try t.expectEqualStrings("BotDispatchConflict", (try Fixture.run(d, ar, stale)).Error);
    try t.expectEqual(0, d.thread_leases.count());
    try d.store.deleteThread(req.thread_id);
    try t.expectEqualStrings(stale, try submitLocked(d, ar, req));
    try t.expectError(error.NotFound, cancelLocked(d, req.bot_id, stale));
    req.step += 1;
    try t.expectError(error.NotFound, submitLocked(d, ar, req));
}

test "Bot dispatch: nested MCP delegation cannot inherit a human's saved permissions" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const d = try Fixture.setup(ar, "p");
    defer d.deinit();
    const subs = try @import("../core/router.zig").Subsystems.init(t.allocator, "test", ":memory:", "", &d.store);
    defer subs.deinit();
    subs.attach(d);
    var req = Fixture.request("p");
    const target = try Fixture.call(d, ar, "thread.create", .{ .ProjectID = "p", .Runtime = "codex", .PermissionMode = "full-access" });
    req.thread_id = (try std.json.parseFromSliceLeaky(shared.protocol.Thread, ar, target, Fixture.opts)).ID;
    const run_id = try submitLocked(d, ar, req);
    const args = try std.json.Stringify.valueAlloc(ar, .{
        .ThreadID = req.thread_id,
        .id = "child",
        .prompt = "child prompt",
        .agent = "pi",
        .background = true,
    }, .{});
    for ([_]Str{ "tool.subagent_start", "tool.subagent_followup", "tool.subagent_cancel" }) |method| {
        try t.expectError(error.Forbidden, d.dispatchRpc(method, "", args, false));
    }
    try t.expectEqualStrings("full-access", (try Fixture.thread(d, ar, req.thread_id)).PermissionMode);
    try t.expectEqual(1, d.thread_leases.count());
    try cancelLocked(d, req.bot_id, run_id);
    const result = try d.dispatchRpc("tool.subagent_start", "", args, false);
    defer result.deinit(t.allocator);
    try t.expectEqual(1, d.thread_leases.count());
}
