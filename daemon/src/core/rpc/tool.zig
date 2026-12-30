//! tool.* RPC methods behind the workspace MCP bridge (mcp/bridge.zig): session
//! list, handoff task status, published artifacts, ask_user questions and
//! subagents. The bridge adds Token and ThreadID (the calling session) to the
//! tool arguments. Claims and sibling messages stay in router.zig.
//!
//! tool.ask_user, tool.subagent_start, tool.subagent_wait, tool.thread_history_search
//! and tool.thread_history_read are registered with `.blocking = true`, so they run
//! without `actor_mu` and lock it only for short store accesses (see registry.zig).
const std = @import("std");
const shared = @import("shared");
const rpc = @import("registry.zig");
const Daemon = @import("../actor.zig").Daemon;
const Subsystems = @import("../router.zig").Subsystems;
const Store = @import("../../store/db.zig").Store;
const workspace = @import("../../workspace/workspace.zig");
const executor = @import("../../runtime/executor.zig");
const subagent = @import("../../subagent/subagent.zig");
const Allocator = std.mem.Allocator;
const RawBuilder = shared.json_raw.RawBuilder;

pub const methods = [_]rpc.Method{
    .{ .method = "tool.thread_list", .handle = threadList },
    .{ .method = "tool.thread_history_search", .handle = threadHistorySearch, .blocking = true },
    .{ .method = "tool.thread_history_read", .handle = threadHistoryRead, .blocking = true },
    .{ .method = "tool.task_status", .handle = taskStatus },
    .{ .method = "tool.artifact_publish", .handle = artifactPublish },
    .{ .method = "tool.artifact_read", .handle = artifactRead },
    .{ .method = "tool.ask_user", .handle = askUser, .blocking = true },
    .{ .method = "tool.ask_user_cancel", .handle = askUserCancel },
    .{ .method = "tool.subagent_start", .handle = subagentStart, .blocking = true },
    .{ .method = "tool.subagent_wait", .handle = subagentWait, .blocking = true },
    .{ .method = "tool.subagent_status", .handle = subagentStatus },
    .{ .method = "tool.subagent_followup", .handle = subagentFollowup },
    .{ .method = "tool.subagent_cancel", .handle = subagentCancel },
    .{ .method = "tool.subagent_close", .handle = subagentClose },
    .{ .method = "tool.dag_node_result", .handle = dagNodeResult },
    .{ .method = "tool.dag_node_context", .handle = dagNodeContext },
};

/// MCP bridge (Go toolRPC "tool.dag_node_context"): whether the calling thread runs a
/// DAG node attempt. The bridge uses it to show dag_node_result and to hide ask_user
/// and the subagent tools unless the node allows them.
fn dagNodeContext(ctx: *const rpc.Ctx) ![]u8 {
    const P = struct { ThreadID: []const u8 = "" };
    const p = try ctx.parse(P);
    defer p.deinit();
    try requireThread(p.value.ThreadID);
    return ctx.subs.dag.nodeToolContextJsonAlloc(ctx.a, p.value.ThreadID);
}

/// MCP tool dag_node_result (Go toolRPC "tool.dag_node_result"): the agent of a
/// DAG node reports its selected output port(s), a summary and artifact paths.
/// The engine binds the report to the node attempt that runs in the calling thread.
fn dagNodeResult(ctx: *const rpc.Ctx) ![]u8 {
    const P = struct {
        ThreadID: []const u8 = "",
        Ports: ?[]const []const u8 = null,
        ports: ?[]const []const u8 = null,
        Text: []const u8 = "",
        summary: []const u8 = "",
        Artifacts: ?[]const []const u8 = null,
        artifacts: ?[]const []const u8 = null,
    };
    const p = try ctx.parse(P);
    defer p.deinit();
    try requireThread(p.value.ThreadID);
    const v = p.value;
    return ctx.subs.dag.reportNodeResult(
        ctx.a,
        v.ThreadID,
        v.Ports orelse v.ports orelse &.{},
        if (v.Text.len > 0) v.Text else v.summary,
        v.Artifacts orelse v.artifacts orelse &.{},
    );
}

/// Upper limit of a blocking wait. The bridge gives these tools a longer IPC
/// timeout than this (mcp/bridge.zig), so the daemon answers first.
pub const max_wait_seconds: i64 = 600;
/// Default wait of subagent_wait and of a foreground subagent_start.
const default_subagent_wait_seconds: i64 = 300;
/// Largest artifact body that publish accepts and read returns.
const max_artifact_bytes: usize = 112 << 10;
/// Largest subagent output that status returns (the tail is kept).
const max_output_bytes: usize = 16 << 10;
const ask_method = "item/tool/requestUserInput";

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn store(ctx: *const rpc.Ctx) *Store {
    return &ctx.daemon.store;
}

const getStr = @import("shared").fields.string;

fn getInt(obj: std.json.ObjectMap, key: []const u8) i64 {
    const v = obj.get(key) orelse return 0;
    return if (v == .integer) v.integer else 0;
}

fn randomHex(comptime n: usize) [n * 2]u8 {
    var rnd: [n]u8 = undefined;
    io().randomSecure(&rnd) catch @memset(&rnd, 0x5a);
    return std.fmt.bytesToHex(rnd, .lower);
}

/// Cut `s` to at most `max` bytes without splitting a UTF-8 sequence.
fn truncUtf8(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var end = max;
    while (end > 0 and (s[end] & 0xC0) == 0x80) end -= 1;
    return s[0..end];
}

/// Keep the last `max` bytes of `s` without splitting a UTF-8 sequence.
fn tailUtf8(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var start = s.len - max;
    while (start < s.len and (s[start] & 0xC0) == 0x80) start += 1;
    return s[start..];
}

fn isActiveRunState(state: []const u8) bool {
    for ([_][]const u8{ "queued", "running", "dispatching", "cancelling" }) |s| {
        if (std.mem.eql(u8, state, s)) return true;
    }
    return false;
}

/// A store row parsed as a JSON object. Caller calls deinit.
fn loadObject(a: Allocator, raw: ?[]u8) !?std.json.Parsed(std.json.Value) {
    const bytes = raw orelse return null;
    defer a.free(bytes);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
    if (parsed.value != .object) {
        parsed.deinit();
        return error.InvalidState;
    }
    return parsed;
}

/// The first row of a `queryRawJsonArray` result. Caller calls deinit.
fn firstRow(a: Allocator, rows_json: []u8) !?std.json.Parsed(std.json.Value) {
    defer a.free(rows_json);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, rows_json, .{});
    if (parsed.value != .array or parsed.value.array.items.len == 0 or parsed.value.array.items[0] != .object) {
        parsed.deinit();
        return null;
    }
    return parsed;
}

fn threadProjectAlloc(a: Allocator, st: *Store, thread_id: []const u8) ![]u8 {
    const t = (try loadObject(a, try st.getThreadJsonAlloc(thread_id))) orelse return error.NotFound;
    defer t.deinit();
    return a.dupe(u8, getStr(t.value.object, "ProjectID"));
}

/// True when `other` is the caller or a session of the same project.
fn isSibling(a: Allocator, st: *Store, caller: []const u8, other: []const u8) !bool {
    if (std.mem.eql(u8, caller, other)) return true;
    const p1 = try threadProjectAlloc(a, st, caller);
    defer a.free(p1);
    const p2 = threadProjectAlloc(a, st, other) catch |err| switch (err) {
        error.NotFound => return false,
        else => return err,
    };
    defer a.free(p2);
    return p1.len > 0 and std.mem.eql(u8, p1, p2);
}

fn requireThread(thread_id: []const u8) !void {
    if (std.mem.trim(u8, thread_id, " \t\r\n").len == 0) return error.InvalidParams;
}

// ── tool.thread_list ─────────────────────────────────────────────────────────

/// This session and the other sessions of its project, with their run state and
/// the paths that each one claimed.
fn threadList(ctx: *const rpc.Ctx) ![]u8 {
    const a = ctx.a;
    const P = struct { ThreadID: []const u8 = "" };
    const p = try ctx.parse(P);
    defer p.deinit();
    try requireThread(p.value.ThreadID);
    const st = store(ctx);

    const project_id = try threadProjectAlloc(a, st, p.value.ThreadID);
    defer a.free(project_id);
    const rows = if (project_id.len > 0)
        try st.queryRawJsonArray(
            \\SELECT data FROM threads WHERE project_id=?
            \\AND COALESCE(json_extract(CAST(data AS TEXT),'$.Role'),'') NOT IN ('dag-node','dag-node-readonly')
            \\ORDER BY COALESCE(julianday(NULLIF(json_extract(CAST(data AS TEXT),'$.LastActiveAt'),'')), julianday(NULLIF(last_active_at,'')), 0) DESC, ordinal DESC
        , &.{project_id})
    else
        try st.queryRawJsonArray("SELECT data FROM threads WHERE id=?", &.{p.value.ThreadID});
    defer a.free(rows);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, rows, .{});
    defer parsed.deinit();

    var rb: RawBuilder = .{};
    errdefer rb.deinit(a);
    try rb.beginArray(a);
    var first_item = true;
    if (parsed.value == .array) for (parsed.value.array.items) |t| {
        if (t != .object) continue;
        const o = t.object;
        const id = getStr(o, "ID");
        if (id.len == 0) continue;
        const is_self = std.mem.eql(u8, id, p.value.ThreadID);
        if (!is_self) if (o.get("Archived")) |v| if (v == .bool and v.bool) continue;

        if (!first_item) try rb.appendByte(a, ',');
        first_item = false;
        var f = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &f, "ID", id);
        try rb.fieldString(a, &f, "Title", getStr(o, "Title"));
        try rb.fieldString(a, &f, "Runtime", getStr(o, "Runtime"));
        try rb.fieldString(a, &f, "ProjectID", getStr(o, "ProjectID"));
        try rb.fieldString(a, &f, "Worktree", getStr(o, "Worktree"));
        try rb.fieldBool(a, &f, "IsSelf", is_self);

        const active = try loadObject(a, try st.getActiveRunJsonForThreadAlloc(id));
        defer if (active) |r| r.deinit();
        try rb.fieldBool(a, &f, "Active", active != null);
        try rb.fieldString(a, &f, "State", if (active) |r| getStr(r.value.object, "State") else "idle");
        if (active) |r| {
            const input = std.mem.trim(u8, getStr(r.value.object, "Input"), " \t\r\n");
            try rb.fieldString(a, &f, "RecentSummary", truncUtf8(input, 120));
        }

        try rb.fieldKey(a, &f, "ClaimedFiles");
        try rb.beginArray(a);
        var first_claim = true;
        for (ctx.subs.collab.claims.items) |c| {
            if (!std.mem.eql(u8, c.owner_thread, id)) continue;
            if (!first_claim) try rb.appendByte(a, ',');
            first_claim = false;
            try rb.appendQuoted(a, c.path);
        }
        try rb.endArray(a);
        try rb.endObject(a);
    };
    try rb.endArray(a);
    return rb.buf.toOwnedSlice(a);
}

// ── tool.task_status ─────────────────────────────────────────────────────────

/// A handoff task record. Only a participant (source, target or worker) can read it.
fn taskStatus(ctx: *const rpc.Ctx) ![]u8 {
    const P = struct { ThreadID: []const u8 = "", task_id: []const u8 = "" };
    const p = try ctx.parse(P);
    defer p.deinit();
    try requireThread(p.value.ThreadID);
    if (p.value.task_id.len == 0) return error.InvalidParams;
    const tid = p.value.ThreadID;
    const rows = try store(ctx).queryRawJsonArray(
        "SELECT data FROM tasks WHERE id=? AND (source_thread_id=? OR target_thread_id=? OR worker_thread_id=?)",
        &.{ p.value.task_id, tid, tid, tid },
    );
    const row = (try firstRow(ctx.a, rows)) orelse return error.NotFound;
    defer row.deinit();
    return std.json.Stringify.valueAlloc(ctx.a, row.value.array.items[0], .{});
}

// ── tool.artifact_publish / tool.artifact_read ───────────────────────────────

/// The run that owns a new artifact: the active run of the thread, else its latest run.
fn artifactRunIdAlloc(a: Allocator, st: *Store, thread_id: []const u8) ![]u8 {
    if (try loadObject(a, try st.getActiveRunJsonForThreadAlloc(thread_id))) |r| {
        defer r.deinit();
        return a.dupe(u8, getStr(r.value.object, "ID"));
    }
    const rows = try st.queryRawJsonArray("SELECT json_object('ID',id) FROM runs WHERE thread_id=? ORDER BY ordinal DESC LIMIT 1", &.{thread_id});
    const row = (try firstRow(a, rows)) orelse return error.InvalidState;
    defer row.deinit();
    return a.dupe(u8, getStr(row.value.array.items[0].object, "ID"));
}

/// Store `content` as the next revision of `name` in the calling thread.
fn artifactPublish(ctx: *const rpc.Ctx) ![]u8 {
    const a = ctx.a;
    const P = struct { ThreadID: []const u8 = "", name: []const u8 = "", content: []const u8 = "", kind: []const u8 = "" };
    const p = try ctx.parse(P);
    defer p.deinit();
    try requireThread(p.value.ThreadID);
    const name = std.mem.trim(u8, p.value.name, " \t\r\n");
    if (name.len == 0 or name.len > 120) return error.InvalidParams;
    if (p.value.content.len > max_artifact_bytes) return error.InvalidParams;
    const st = store(ctx);
    if (try st.getThreadJsonAlloc(p.value.ThreadID)) |t| a.free(t) else return error.NotFound;

    const run_id = try artifactRunIdAlloc(a, st, p.value.ThreadID);
    defer a.free(run_id);
    const revision = try st.nextArtifactRevision(p.value.ThreadID, name);
    const artifact_id = randomHex(12);
    const now = try executor.formatIsoNowAlloc(a);
    defer a.free(now);

    var art: RawBuilder = .{};
    defer art.deinit(a);
    var f = true;
    try art.beginObject(a);
    try art.fieldString(a, &f, "ID", &artifact_id);
    try art.fieldString(a, &f, "RunID", run_id);
    try art.fieldString(a, &f, "ThreadID", p.value.ThreadID);
    try art.fieldString(a, &f, "Kind", "published");
    try art.fieldString(a, &f, "Format", p.value.kind);
    try art.fieldString(a, &f, "Name", name);
    try art.fieldInt(a, &f, "Revision", revision);
    try art.fieldInt(a, &f, "Size", @as(i64, @intCast(p.value.content.len)));
    try art.fieldString(a, &f, "CreatedAt", now);
    try art.fieldString(a, &f, "Content", p.value.content);
    try art.endObject(a);
    try st.insertArtifact(&artifact_id, run_id, art.bytes());

    var reply: RawBuilder = .{};
    errdefer reply.deinit(a);
    f = true;
    try reply.beginObject(a);
    try reply.fieldString(a, &f, "ArtifactID", &artifact_id);
    try reply.fieldString(a, &f, "ThreadID", p.value.ThreadID);
    try reply.fieldString(a, &f, "Name", name);
    try reply.fieldInt(a, &f, "Revision", revision);
    try reply.fieldInt(a, &f, "Size", @as(i64, @intCast(p.value.content.len)));
    try reply.fieldString(a, &f, "CreatedAt", now);
    try reply.endObject(a);
    try st.insertPublishedArtifact(p.value.ThreadID, name, revision, &artifact_id, reply.bytes());
    _ = st.emitEvent("ArtifactPublished", "tool", p.value.ThreadID, run_id, 0, null) catch {};
    ctx.daemon.event_cv.broadcast(io());
    return reply.buf.toOwnedSlice(a);
}

/// Read an artifact by ID, or by owner thread, name and revision (0 or absent: latest).
/// The owner must be the caller or a session of the same project.
fn artifactRead(ctx: *const rpc.Ctx) ![]u8 {
    const a = ctx.a;
    const P = struct { ThreadID: []const u8 = "", id: []const u8 = "", owner: []const u8 = "", name: []const u8 = "", revision: i64 = 0 };
    const p = try ctx.parse(P);
    defer p.deinit();
    try requireThread(p.value.ThreadID);
    const st = store(ctx);

    var artifact_id_buf: ?[]u8 = null;
    defer if (artifact_id_buf) |b| a.free(b);
    const artifact_id: []const u8 = if (p.value.id.len > 0) p.value.id else blk: {
        const name = std.mem.trim(u8, p.value.name, " \t\r\n");
        if (name.len == 0) return error.InvalidParams;
        const owner = if (p.value.owner.len > 0) p.value.owner else p.value.ThreadID;
        var rev_buf: [24]u8 = undefined;
        const rows = if (p.value.revision > 0)
            try st.queryRawJsonArray("SELECT data FROM published_artifacts WHERE thread_id=? AND name=? AND revision=?", &.{ owner, name, try std.fmt.bufPrint(&rev_buf, "{d}", .{p.value.revision}) })
        else
            try st.queryRawJsonArray("SELECT data FROM published_artifacts WHERE thread_id=? AND name=? ORDER BY revision DESC LIMIT 1", &.{ owner, name });
        const row = (try firstRow(a, rows)) orelse return error.NotFound;
        defer row.deinit();
        artifact_id_buf = try a.dupe(u8, getStr(row.value.array.items[0].object, "ArtifactID"));
        break :blk artifact_id_buf.?;
    };

    const rows = try st.queryRawJsonArray("SELECT data FROM artifacts WHERE id=?", &.{artifact_id});
    const row = (try firstRow(a, rows)) orelse return error.NotFound;
    defer row.deinit();
    const art = row.value.array.items[0];
    if (!std.mem.eql(u8, getStr(art.object, "Kind"), "published")) return error.NotFound;
    if (!try isSibling(a, st, p.value.ThreadID, getStr(art.object, "ThreadID"))) return error.NotFound;
    return std.json.Stringify.valueAlloc(a, art, .{});
}

// ── tool.ask_user ────────────────────────────────────────────────────────────

/// Format a Unix time as the ISO 8601 UTC text that the GUI parses (ExpiresAt).
fn isoFromUnix(buf: *[32]u8, unix_secs: i64) []const u8 {
    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(@max(unix_secs, 0)) };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        yd.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
    }) catch "";
}

fn clampWait(requested: ?i64, default: i64) i64 {
    const s = requested orelse default;
    return std.math.clamp(s, 1, max_wait_seconds);
}

const AskRow = struct {
    id: []const u8,
    thread_id: []const u8,
    run_id: []const u8,
    epoch: i64,
    method: []const u8,
    summary: []const u8,
    expires_at: []const u8,
};

/// The approval row that the GUI shows as a question card (protocol.Approval).
fn askApprovalJsonAlloc(a: Allocator, row: AskRow, state: []const u8, decision: []const u8) ![]u8 {
    var rb: RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    const digest = workspace.sha256Hex(row.summary);
    try rb.beginObject(a);
    try rb.fieldString(a, &f, "ID", row.id);
    try rb.fieldString(a, &f, "ThreadID", row.thread_id);
    try rb.fieldString(a, &f, "RunID", row.run_id);
    try rb.fieldString(a, &f, "InstanceID", "");
    try rb.fieldString(a, &f, "ItemID", row.id[0..@min(row.id.len, 8)]);
    try rb.fieldString(a, &f, "Method", row.method);
    try rb.fieldString(a, &f, "Summary", row.summary);
    try rb.fieldString(a, &f, "Digest", &digest);
    try rb.fieldString(a, &f, "State", state);
    try rb.fieldString(a, &f, "Decision", decision);
    try rb.fieldInt(a, &f, "Epoch", row.epoch);
    try rb.fieldString(a, &f, "ExpiresAt", row.expires_at);
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

/// Write the approval row and push it to GUI subscribers. Caller holds actor_mu.
fn saveAskLocked(d: *Daemon, a: Allocator, row: AskRow, state: []const u8, decision: []const u8) !void {
    const json = try askApprovalJsonAlloc(a, row, state, decision);
    defer a.free(json);
    try d.store.upsertApproval(row.id, row.run_id, if (std.mem.eql(u8, state, "pending")) "pending" else state, json);
    const kind = if (std.mem.eql(u8, state, "pending")) "ApprovalRequested" else "ApprovalResolved";
    const seq = try d.store.emitEvent(kind, "tool", row.thread_id, row.run_id, row.epoch, null);
    d.event_cv.broadcast(io());
    d.broadcastDelta(seq, .{ .approvals = true }, row.thread_id, .approval_upsert, json);
}

const ask_questions = @import("../../runtime/ask_questions.zig");

const CardResult = struct {
    id: [32]u8,
    epoch: i64,
    decision: ?[]u8,
    status: []const u8,
};

/// Both cards belong to one live run. The bridge supplies an ID so a cancelled
/// MCP request can wake the waiter without holding the actor lock.
fn waitForCard(ctx: *const rpc.Ctx, thread: []const u8, ask_id: []const u8, method: []const u8, summary: []const u8, wait_s: i64) !CardResult {
    const a = ctx.a;
    const d = ctx.daemon;
    const question = std.mem.eql(u8, method, ask_method);
    try requireThread(thread);
    var id = randomHex(16);
    if (isAskId(ask_id)) @memcpy(&id, ask_id);
    var run_id_buf: [64]u8 = undefined;
    var expires_buf: [32]u8 = undefined;
    const row: AskRow = blk: {
        d.actor_mu.lockUncancelable(io());
        defer d.actor_mu.unlock(io());
        // The approval row references the calling run, so a question needs one.
        const run = (try loadObject(a, try d.store.getActiveRunJsonForThreadAlloc(thread))) orelse return error.InvalidState;
        defer run.deinit();
        if (!question and !std.mem.eql(u8, getStr(run.value.object, "State"), "running")) return error.InvalidState;
        const rid = getStr(run.value.object, "ID");
        if (rid.len == 0 or rid.len > run_id_buf.len) return error.InvalidState;
        @memcpy(run_id_buf[0..rid.len], rid);
        const now_s = std.Io.Clock.real.now(io()).toSeconds();
        const r: AskRow = .{
            .id = &id,
            .thread_id = thread,
            .method = method,
            .run_id = run_id_buf[0..rid.len],
            .epoch = getInt(run.value.object, "Epoch"),
            .summary = summary,
            .expires_at = isoFromUnix(&expires_buf, now_s + wait_s),
        };
        try ctx.subs.collab.asks.open(d.allocator, &id);
        errdefer _ = ctx.subs.collab.asks.remove(d.allocator, &id);
        try saveAskLocked(d, a, r, "pending", "");
        break :blk r;
    };

    // Wait in slices; between slices check that the calling run still runs.
    const deadline = std.Io.Clock.awake.now(io()).toMilliseconds() + wait_s * 1000;
    var status: []const u8 = "expired";
    var decision: ?[]u8 = null;
    errdefer if (decision) |dec| d.allocator.free(dec);
    while (true) {
        const now = std.Io.Clock.awake.now(io()).toMilliseconds();
        if (d.stopping.load(.acquire)) {
            status = "cancelled";
            break;
        }
        if (now >= deadline) break;
        decision = ctx.subs.collab.asks.take(d.allocator, &id, @min(deadline - now, 500));
        if (decision != null) break;
        const run_active = blk: {
            d.actor_mu.lockUncancelable(io());
            defer d.actor_mu.unlock(io());
            const run = (try loadObject(a, try d.store.getRunJsonAlloc(row.run_id))) orelse break :blk false;
            defer run.deinit();
            break :blk isActiveRunState(getStr(run.value.object, "State"));
        };
        if (!run_active or d.stopping.load(.acquire)) {
            status = "cancelled";
            break;
        }
    }
    // A decision can arrive between the last slice and the removal.
    if (decision == null and !ctx.subs.collab.asks.remove(d.allocator, &id)) {
        decision = ctx.subs.collab.asks.take(d.allocator, &id, 0);
    }

    if (decision) |dec| {
        const accepted = if (question) std.mem.startsWith(u8, dec, "answer:") else std.mem.eql(u8, dec, "accept") or std.mem.eql(u8, dec, "allow_once");
        if (accepted) {
            status = "answered";
        } else if (std.mem.eql(u8, dec, ask_cancel_decision)) {
            status = "cancelled";
        } else {
            status = "declined";
        }
    }
    {
        d.actor_mu.lockUncancelable(io());
        defer d.actor_mu.unlock(io());
        if (!question and (row.epoch <= 0 or !d.isCurrentWriterLocked(thread, row.run_id, @intCast(row.epoch)) or
            d.stopping.load(.acquire) or d.isRunCancelled(row.run_id) or std.Io.Clock.awake.now(io()).toMilliseconds() >= deadline)) status = "cancelled";
        const row_state = if (std.mem.eql(u8, status, "answered") or std.mem.eql(u8, status, "declined")) "resolved" else status;
        try saveAskLocked(d, a, row, row_state, decision orelse "");
    }
    return .{ .id = id, .epoch = row.epoch, .status = status, .decision = decision };
}

pub fn confirmForeground(ctx: *const rpc.Ctx, thread: []const u8, ask_id: []const u8, summary: []const u8) !?u64 {
    if (thread.len == 0) return null;
    const timeout_s = @import("../../cua/macos_input.zig").approval_timeout_s;
    const result = waitForCard(ctx, thread, ask_id, "computer.foreground", summary, timeout_s) catch |err| switch (err) {
        error.InvalidState => return null,
        else => return err,
    };
    defer if (result.decision) |dec| ctx.daemon.allocator.free(dec);
    return if (std.mem.eql(u8, result.status, "answered")) @intCast(result.epoch) else null;
}

fn askUser(ctx: *const rpc.Ctx) ![]u8 {
    const a = ctx.a;
    const P = struct { ThreadID: []const u8 = "", AskID: []const u8 = "", questions: ?std.json.Value = null, timeout_seconds: ?i64 = null };
    const p = try ctx.parse(P);
    defer p.deinit();
    const norm = try ask_questions.normalize(a, p.value.questions, .rpc);
    defer a.free(norm.json);
    const result = try waitForCard(ctx, p.value.ThreadID, p.value.AskID, ask_method, norm.json, clampWait(p.value.timeout_seconds, max_wait_seconds));
    defer if (result.decision) |dec| ctx.daemon.allocator.free(dec);
    const status = result.status;
    const id = result.id;
    const answers = if (std.mem.eql(u8, status, "answered")) result.decision.?["answer:".len..] else "{}";

    var rb: RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    try rb.fieldString(a, &f, "Status", status);
    try rb.fieldString(a, &f, "ApprovalID", &id);
    try rb.fieldBool(a, &f, "Declined", !std.mem.eql(u8, status, "answered"));
    try rb.fieldBool(a, &f, "TimedOut", std.mem.eql(u8, status, "expired"));
    // Answers come from the GUI as a JSON object; anything else is passed as text.
    const parsed_answers = std.json.parseFromSlice(std.json.Value, a, answers, .{}) catch null;
    defer if (parsed_answers) |pa| pa.deinit();
    const answers_ok = parsed_answers != null and parsed_answers.?.value == .object;
    if (answers_ok) try rb.fieldRaw(a, &f, "Answers", answers) else try rb.fieldString(a, &f, "Answers", answers);

    if (std.mem.eql(u8, status, "answered") and answers_ok) {
        var summary_buf: std.ArrayList(u8) = .empty;
        defer summary_buf.deinit(a);
        try rb.fieldKey(a, &f, "Details");
        try rb.beginArray(a);
        var first_d = true;
        const amap = parsed_answers.?.value.object;
        for (norm.questions()) |nq| {
            if (!first_d) try rb.appendByte(a, ',') else first_d = false;
            var df = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &df, "ID", nq.id);
            if (nq.header.len > 0) try rb.fieldString(a, &df, "Header", nq.header);
            try rb.fieldString(a, &df, "Question", nq.question);
            var joined: std.ArrayList(u8) = .empty;
            defer joined.deinit(a);
            try rb.fieldKey(a, &df, "Selected");
            try rb.beginArray(a);
            var first_sel = true;
            if (amap.get(nq.id)) |av| {
                if (av == .array) {
                    for (av.array.items) |sv| {
                        if (sv != .string) continue;
                        if (!first_sel) {
                            try rb.appendByte(a, ',');
                            try joined.appendSlice(a, ", ");
                        } else first_sel = false;
                        try rb.appendQuoted(a, sv.string);
                        try joined.appendSlice(a, sv.string);
                    }
                } else if (av == .string) {
                    try rb.appendQuoted(a, av.string);
                    try joined.appendSlice(a, av.string);
                }
            }
            try rb.endArray(a);
            try rb.fieldString(a, &df, "Answer", joined.items);
            try rb.endObject(a);
            if (joined.items.len > 0) {
                if (summary_buf.items.len > 0) try summary_buf.append(a, '\n');
                if (nq.header.len > 0) {
                    try summary_buf.appendSlice(a, nq.header);
                    try summary_buf.appendSlice(a, " — ");
                }
                try summary_buf.appendSlice(a, nq.question);
                try summary_buf.appendSlice(a, ": ");
                try summary_buf.appendSlice(a, joined.items);
            }
        }
        try rb.endArray(a);
        if (summary_buf.items.len > 0) try rb.fieldString(a, &f, "Summary", summary_buf.items);
    } else if (std.mem.eql(u8, status, "cancelled")) {
        try rb.fieldString(a, &f, "Summary", "The question was cancelled before the user replied.");
    } else if (std.mem.eql(u8, status, "expired")) {
        try rb.fieldString(a, &f, "Summary", "The question timed out waiting for user input.");
    } else {
        try rb.fieldString(a, &f, "Summary", "User skipped answering the question(s).");
    }
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

/// The AskHub decision that tool.ask_user_cancel stores. The waiting
/// tool.ask_user call then ends with Status "cancelled".
const ask_cancel_decision = "cancel";

/// True for an ask ID in the tool.ask_user format: 32 lowercase hex digits.
fn isAskId(s: []const u8) bool {
    if (s.len != 32) return false;
    for (s) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

/// Cancel a waiting ask_user question of the calling session (Go
/// toolAskUserCancel). The MCP bridge calls it when the MCP client sends
/// notifications/cancelled for the tools/call that waits. Params: ThreadID,
/// ID (the AskID of tool.ask_user). The waiting call ends with Status
/// "cancelled". An unknown, answered or foreign question is not an error:
/// the reply is {"ok":true}, as in Go.
fn askUserCancel(ctx: *const rpc.Ctx) ![]u8 {
    const a = ctx.a;
    const P = struct { ThreadID: []const u8 = "", ID: []const u8 = "" };
    const p = try ctx.parse(P);
    defer p.deinit();
    try requireThread(p.value.ThreadID);
    const id = std.mem.trim(u8, p.value.ID, " \t\r\n");
    if (isAskId(id)) {
        // Only a pending question of the calling session (Go: entry.runID == r.ID).
        const row = try firstRow(a, try store(ctx).queryRawJsonArray(
            \\SELECT data FROM approvals WHERE id=? AND state='pending'
            \\AND json_extract(CAST(data AS TEXT),'$.ThreadID')=?
        , &.{ id, p.value.ThreadID }));
        if (row) |r| {
            r.deinit();
            _ = try ctx.subs.collab.asks.resolve(ctx.daemon.allocator, id, ask_cancel_decision);
        }
    }
    return a.dupe(u8, "{\"ok\":true}");
}

/// Called by approval.decide (router.zig, actor_mu held). Returns the reply when
/// `id` is a waiting ask_user question, or null for runtime approvals.
pub fn decideAsk(subs: *Subsystems, a: Allocator, id: []const u8, decision: []const u8) !?[]u8 {
    const hit_collab = try subs.collab.asks.resolve(subs.allocator, id, decision);
    const hit_rt = if (!hit_collab) try @import("../../runtime/warm_pool.zig").runtime_asks.resolve(std.heap.page_allocator, id, decision) else false;
    if (!hit_collab and !hit_rt) return null;
    var rb: RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    try rb.fieldString(a, &f, "ID", id);
    try rb.fieldString(a, &f, "Decision", decision);
    try rb.fieldBool(a, &f, "Resolved", true);
    try rb.endObject(a);
    return try rb.buf.toOwnedSlice(a);
}

// ── subagents ────────────────────────────────────────────────────────────────

/// Run an RPC of the core actor from a handler that holds actor_mu. Returns the body.
fn coreCallLocked(d: *Daemon, a: Allocator, method: []const u8, params: []const u8) ![]u8 {
    const res = try d.handleCoreLocked(method, "", params, false);
    defer d.allocator.free(res.body);
    if (res.body.len == 0) return error.InvalidState;
    return a.dupe(u8, res.body);
}

/// Text that the child run wrote: its assistant timeline entries in order, tail kept.
fn runOutputAlloc(a: Allocator, st: *Store, run_id: []const u8) ![]u8 {
    // Storage maintenance can move the rows of a settled run to chunks or an archive.
    const rows = try @import("../../store/maintenance.zig").runEntriesJsonAlloc(a, st, run_id);
    defer a.free(rows);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, rows, .{});
    defer parsed.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    if (parsed.value == .array) for (parsed.value.array.items) |e| {
        if (e != .object or !std.mem.eql(u8, getStr(e.object, "Kind"), "assistant")) continue;
        const text = std.mem.trim(u8, getStr(e.object, "Text"), " \t\r\n");
        if (text.len == 0) continue;
        if (out.items.len > 0) try out.appendSlice(a, "\n\n");
        try out.appendSlice(a, text);
    };
    return a.dupe(u8, tailUtf8(out.items, max_output_bytes));
}

/// Keep visibility on the child itself so a snapshot can restore the directory
/// even when the parent's delegation is outside the loaded history range.
fn setSubagentClosedLocked(ctx: *const rpc.Ctx, rec: *const subagent.SubagentRecord, closed: bool) !void {
    const d = ctx.daemon;
    const a = ctx.a;
    var thread = (try loadObject(a, try d.store.getThreadJsonAlloc(rec.child_thread))) orelse return;
    defer thread.deinit();
    const obj = &thread.value.object;
    if (!std.mem.eql(u8, getStr(obj.*, "ParentThreadID"), rec.parent_thread)) return;
    if (obj.get("SubagentClosed")) |old| {
        if (old == .bool and old.bool == closed) return;
    }
    try obj.put(thread.arena.allocator(), "SubagentClosed", .{ .bool = closed });
    const updated = try std.json.Stringify.valueAlloc(a, thread.value, .{});
    defer a.free(updated);
    try d.store.updateThreadJson(rec.child_thread, updated);
    const seq = try d.store.emitEvent("ThreadConfigChanged", "tool", rec.child_thread, "", 0, null);
    d.event_cv.broadcast(io());
    d.broadcastDelta(seq, .{ .threads = true }, rec.child_thread, .thread_upsert, updated);
}

/// Release the runtime slot and hide the child without deleting its history.
/// Caller holds actor_mu.
fn closeSubagentResourcesLocked(ctx: *const rpc.Ctx, rec: *subagent.SubagentRecord) !void {
    ctx.subs.collab.closeSubagent(rec);
    @import("../../runtime/warm_pool.zig").evictThread(rec.child_thread, "");
    @import("../../cua/driver_mcp.zig").closeSession(rec.child_thread);
    _ = ctx.daemon.pty.closeSession(rec.child_thread);
    try setSubagentClosedLocked(ctx, rec, true);
}

/// Status of one subagent, read from its child run. Caller holds actor_mu.
/// Sets `done` when the child run is no longer active and proactively closes
/// finished subagent runtime resources so slots never accumulate.
fn subagentJsonLocked(ctx: *const rpc.Ctx, rec: *subagent.SubagentRecord, rb: *RawBuilder, done: *bool) !void {
    const a = ctx.a;
    const st = store(ctx);
    const run = try loadObject(a, try st.getRunJsonAlloc(rec.run_id));
    defer if (run) |r| r.deinit();
    const state = if (run) |r| getStr(r.value.object, "State") else "missing";
    done.* = !isActiveRunState(state);
    if (done.* and !rec.closed) {
        try closeSubagentResourcesLocked(ctx, rec);
    }
    var f = true;
    try rb.beginObject(a);
    try rb.fieldString(a, &f, "ID", rec.id);
    try rb.fieldString(a, &f, "ThreadID", rec.child_thread);
    try rb.fieldString(a, &f, "RunID", rec.run_id);
    try rb.fieldString(a, &f, "Agent", rec.agent);
    try rb.fieldString(a, &f, "Model", rec.model);
    try rb.fieldString(a, &f, "Effort", rec.effort);
    try rb.fieldBool(a, &f, "ReadOnly", rec.read_only);
    try rb.fieldBool(a, &f, "Closed", rec.closed);
    try rb.fieldString(a, &f, "State", state);
    if (run) |r| {
        const detail = getStr(r.value.object, "Detail");
        if (detail.len > 0) try rb.fieldString(a, &f, "Detail", detail);
    }
    const output = try runOutputAlloc(a, st, rec.run_id);
    defer a.free(output);
    try rb.fieldString(a, &f, "Output", output);
    try rb.endObject(a);
}

/// Status of the subagents `ids` of `parent` (all of them when `ids` is empty).
/// Caller holds actor_mu. Returns {"Subagents":[...],"Done":bool}.
fn subagentsJsonLocked(ctx: *const rpc.Ctx, parent: []const u8, ids: []const []const u8, done_all: *bool) ![]u8 {
    const a = ctx.a;
    const hub = &ctx.subs.collab;
    var rb: RawBuilder = .{};
    errdefer rb.deinit(a);
    try rb.appendRaw(a, "{\"Subagents\":[");
    var first = true;
    done_all.* = true;
    if (ids.len > 0) {
        for (ids) |id| {
            const rec = hub.findSubagent(parent, id) orelse return error.NotFound;
            if (!first) try rb.appendByte(a, ',');
            first = false;
            var done = false;
            try subagentJsonLocked(ctx, rec, &rb, &done);
            if (!done) done_all.* = false;
        }
    } else for (hub.subagents.items) |*rec| {
        if (!std.mem.eql(u8, rec.parent_thread, parent)) continue;
        if (!first) try rb.appendByte(a, ',');
        first = false;
        var done = false;
        try subagentJsonLocked(ctx, rec, &rb, &done);
        if (!done) done_all.* = false;
    }
    try rb.appendRaw(a, if (done_all.*) "],\"Done\":true}" else "],\"Done\":false}");
    return rb.buf.toOwnedSlice(a);
}

/// Wait until every listed subagent run has ended or `wait_s` passes.
/// Runs without actor_mu. Returns {"Subagents":[...],"Done":bool,"TimedOut":bool}.
fn waitSubagents(ctx: *const rpc.Ctx, parent: []const u8, ids: []const []const u8, wait_s: i64) ![]u8 {
    const a = ctx.a;
    const d = ctx.daemon;
    const deadline = std.Io.Clock.awake.now(io()).toMilliseconds() + wait_s * 1000;
    while (true) {
        if (d.stopping.load(.acquire)) return error.Canceled;
        var done = false;
        const body = blk: {
            d.actor_mu.lockUncancelable(io());
            defer d.actor_mu.unlock(io());
            break :blk try subagentsJsonLocked(ctx, parent, ids, &done);
        };
        const timed_out = std.Io.Clock.awake.now(io()).toMilliseconds() >= deadline;
        if (done or timed_out) {
            defer a.free(body);
            // body ends with "}": add TimedOut before it.
            return std.fmt.allocPrint(a, "{s},\"TimedOut\":{s}}}", .{ body[0 .. body.len - 1], if (done) "false" else "true" });
        }
        a.free(body);
        std.Io.sleep(io(), .fromMilliseconds(100), .awake) catch {};
    }
}

/// Start a child session of the caller's project with `prompt` as its first message.
/// With background false (the default) it then waits like subagent_wait.
fn subagentStart(ctx: *const rpc.Ctx) ![]u8 {
    const a = ctx.a;
    const d = ctx.daemon;
    const P = struct {
        ThreadID: []const u8 = "",
        WorkspaceToken: []const u8 = "",
        agent: []const u8 = "",
        model: []const u8 = "",
        effort: []const u8 = "",
        title: []const u8 = "",
        prompt: []const u8 = "",
        read_only: bool = false,
        background: bool = false,
        timeout_seconds: ?i64 = null,
    };
    const p = try ctx.parse(P);
    defer p.deinit();
    try requireThread(p.value.ThreadID);
    const prompt = std.mem.trim(u8, p.value.prompt, " \t\r\n");
    const agent = std.mem.trim(u8, p.value.agent, " \t\r\n");
    if (prompt.len == 0 or agent.len == 0) return error.InvalidParams;

    var id_buf: [16]u8 = undefined;
    const id: []const u8 = blk: {
        d.actor_mu.lockUncancelable(io());
        defer d.actor_mu.unlock(io());
        // A Bot's turn may be stricter than this thread's saved permission mode.
        // Only the Bot dispatcher can authorize another worker for that turn.
        if (d.isBotRunLocked(p.value.ThreadID)) return error.Forbidden;
        const parent = (try loadObject(a, try d.store.getThreadJsonAlloc(p.value.ThreadID))) orelse return error.NotFound;
        defer parent.deinit();
        const po = parent.value.object;
        const token = getStr(po, "WorkspaceToken");
        if (!std.mem.eql(u8, token, p.value.WorkspaceToken) or !d.pty.bindings.current(p.value.ThreadID, token))
            return error.StaleWorkspaceBinding;

        const title = if (std.mem.trim(u8, p.value.title, " \t\r\n").len > 0)
            try a.dupe(u8, std.mem.trim(u8, p.value.title, " \t\r\n"))
        else
            try std.fmt.allocPrint(a, "Subagent: {s}", .{truncUtf8(prompt, 60)});
        defer a.free(title);

        var tp: RawBuilder = .{};
        defer tp.deinit(a);
        var f = true;
        try tp.beginObject(a);
        try tp.fieldString(a, &f, "ProjectID", getStr(po, "ProjectID"));
        try tp.fieldString(a, &f, "ParentThreadID", p.value.ThreadID);
        if (std.mem.eql(u8, getStr(po, "WorkspaceMode"), "agenticfs")) {
            try tp.fieldString(a, &f, "WorkspaceMode", "isolated");
            try tp.fieldString(a, &f, "ParentWorkspaceToken", token);
        }
        try tp.fieldString(a, &f, "Role", if (p.value.read_only) "subagent-readonly" else "subagent");
        try tp.fieldString(a, &f, "Title", title);
        try tp.fieldString(a, &f, "Runtime", agent);
        try tp.fieldString(a, &f, "Model", p.value.model);
        try tp.fieldString(a, &f, "Effort", p.value.effort);
        // The child never gets more permission than its parent.
        try tp.fieldString(a, &f, "PermissionMode", getStr(po, "PermissionMode"));
        try tp.endObject(a);
        const child_json = try coreCallLocked(d, a, "thread.create", tp.bytes());
        defer a.free(child_json);
        const child = (try loadObject(a, try a.dupe(u8, child_json))) orelse return error.InvalidState;
        defer child.deinit();
        const child_id = getStr(child.value.object, "ID");

        const text = if (p.value.read_only)
            try std.fmt.allocPrint(a, "Read-only task: inspect and report. Do not change files and do not run commands that change state.\n\n{s}", .{prompt})
        else
            try a.dupe(u8, prompt);
        defer a.free(text);
        const run_id = try sendToThreadLocked(d, a, child_id, text);
        defer a.free(run_id);

        const rec_id = try ctx.subs.collab.spawnSubagent(p.value.ThreadID, child_id, run_id, agent, p.value.model, p.value.effort, p.value.read_only);
        @memcpy(id_buf[0..rec_id.len], rec_id);
        break :blk id_buf[0..rec_id.len];
    };

    const ids = [_][]const u8{id};
    if (p.value.background) {
        d.actor_mu.lockUncancelable(io());
        defer d.actor_mu.unlock(io());
        var done = false;
        return subagentsJsonLocked(ctx, p.value.ThreadID, &ids, &done);
    }
    return waitSubagents(ctx, p.value.ThreadID, &ids, clampWait(p.value.timeout_seconds, default_subagent_wait_seconds));
}

/// Send a message to a thread (run.send). Returns the new run ID. Caller holds actor_mu.
fn sendToThreadLocked(d: *Daemon, a: Allocator, thread_id: []const u8, text: []const u8) ![]u8 {
    var sp: RawBuilder = .{};
    defer sp.deinit(a);
    var f = true;
    try sp.beginObject(a);
    try sp.fieldString(a, &f, "ThreadID", thread_id);
    const child = (try loadObject(a, try d.store.getThreadJsonAlloc(thread_id))) orelse return error.NotFound;
    defer child.deinit();
    const token = getStr(child.value.object, "WorkspaceToken");
    if (token.len > 0) try sp.fieldString(a, &f, "WorkspaceToken", token);
    try sp.fieldString(a, &f, "Text", text);
    try sp.endObject(a);
    const run_json = try coreCallLocked(d, a, "run.send", sp.bytes());
    const run = (try loadObject(a, run_json)) orelse return error.InvalidState;
    defer run.deinit();
    return a.dupe(u8, getStr(run.value.object, "ID"));
}

/// Wait for subagents of the caller (all of them when ids is empty).
fn subagentWait(ctx: *const rpc.Ctx) ![]u8 {
    const P = struct { ThreadID: []const u8 = "", ids: []const []const u8 = &.{}, timeout_seconds: ?i64 = null };
    const p = try ctx.parse(P);
    defer p.deinit();
    try requireThread(p.value.ThreadID);
    return waitSubagents(ctx, p.value.ThreadID, p.value.ids, clampWait(p.value.timeout_seconds, default_subagent_wait_seconds));
}

/// One subagent when id is set, else all subagents of the caller.
fn subagentStatus(ctx: *const rpc.Ctx) ![]u8 {
    const P = struct { ThreadID: []const u8 = "", id: []const u8 = "" };
    const p = try ctx.parse(P);
    defer p.deinit();
    try requireThread(p.value.ThreadID);
    var done = false;
    if (p.value.id.len == 0) return subagentsJsonLocked(ctx, p.value.ThreadID, &.{}, &done);
    const rec = ctx.subs.collab.findSubagent(p.value.ThreadID, p.value.id) orelse return error.NotFound;
    var rb: RawBuilder = .{};
    errdefer rb.deinit(ctx.a);
    try subagentJsonLocked(ctx, rec, &rb, &done);
    return rb.buf.toOwnedSlice(ctx.a);
}

/// Send another prompt to the child session. It queues when the child still runs.
fn subagentFollowup(ctx: *const rpc.Ctx) ![]u8 {
    const a = ctx.a;
    const P = struct { ThreadID: []const u8 = "", WorkspaceToken: []const u8 = "", id: []const u8 = "", prompt: []const u8 = "" };
    const p = try ctx.parse(P);
    defer p.deinit();
    try requireThread(p.value.ThreadID);
    if (ctx.daemon.isBotRunLocked(p.value.ThreadID)) return error.Forbidden;
    if (!ctx.daemon.pty.bindings.current(p.value.ThreadID, p.value.WorkspaceToken)) return error.StaleWorkspaceBinding;
    const prompt = std.mem.trim(u8, p.value.prompt, " \t\r\n");
    if (prompt.len == 0) return error.InvalidParams;
    const rec = ctx.subs.collab.findSubagent(p.value.ThreadID, p.value.id) orelse return error.NotFound;
    const run_id = try sendToThreadLocked(ctx.daemon, a, rec.child_thread, prompt);
    defer a.free(run_id);
    try ctx.subs.collab.setSubagentRun(rec, run_id);
    try setSubagentClosedLocked(ctx, rec, false);
    var rb: RawBuilder = .{};
    errdefer rb.deinit(a);
    var done = false;
    try subagentJsonLocked(ctx, rec, &rb, &done);
    return rb.buf.toOwnedSlice(a);
}

/// Cancel the current run of the child session (run.cancel) and release its runtime slot.
fn subagentCancel(ctx: *const rpc.Ctx) ![]u8 {
    const a = ctx.a;
    const P = struct { ThreadID: []const u8 = "", id: []const u8 = "" };
    const p = try ctx.parse(P);
    defer p.deinit();
    try requireThread(p.value.ThreadID);
    if (ctx.daemon.isBotRunLocked(p.value.ThreadID)) return error.Forbidden;
    const rec = ctx.subs.collab.findSubagent(p.value.ThreadID, p.value.id) orelse return error.NotFound;
    const params = try std.fmt.allocPrint(a, "{{\"RunID\":\"{s}\"}}", .{rec.run_id});
    defer a.free(params);
    const res = try coreCallLocked(ctx.daemon, a, "run.cancel", params);
    a.free(res);
    try closeSubagentResourcesLocked(ctx, rec);
    var rb: RawBuilder = .{};
    errdefer rb.deinit(a);
    var done = false;
    try subagentJsonLocked(ctx, rec, &rb, &done);
    return rb.buf.toOwnedSlice(a);
}

/// Explicitly close one or more subagents (or all completed subagents when id/ids are omitted),
/// releasing their warm runtime processes, file claims, and driver handles so finished subagents
/// never exhaust concurrent runtime limits.
fn subagentClose(ctx: *const rpc.Ctx) ![]u8 {
    const a = ctx.a;
    const P = struct { ThreadID: []const u8 = "", id: []const u8 = "", ids: []const []const u8 = &.{} };
    const p = try ctx.parse(P);
    defer p.deinit();
    try requireThread(p.value.ThreadID);
    if (ctx.daemon.isBotRunLocked(p.value.ThreadID)) return error.Forbidden;

    const hub = &ctx.subs.collab;
    var closed_ids: std.ArrayList([]const u8) = .empty;
    defer closed_ids.deinit(a);

    const closeOne = struct {
        fn run(c: *const rpc.Ctx, alloc: Allocator, rec: *subagent.SubagentRecord, cancel_if_active: bool) !bool {
            const run_obj = try loadObject(alloc, try store(c).getRunJsonAlloc(rec.run_id));
            defer if (run_obj) |r| r.deinit();
            const state = if (run_obj) |r| getStr(r.value.object, "State") else "missing";
            const active = isActiveRunState(state);
            if (active) {
                if (!cancel_if_active) return false;
                const params = try std.fmt.allocPrint(alloc, "{{\"RunID\":\"{s}\"}}", .{rec.run_id});
                defer alloc.free(params);
                if (coreCallLocked(c.daemon, alloc, "run.cancel", params)) |res| alloc.free(res) else |_| {}
            }
            try closeSubagentResourcesLocked(c, rec);
            return true;
        }
    }.run;

    if (p.value.id.len > 0) {
        const rec = hub.findSubagent(p.value.ThreadID, p.value.id) orelse return error.NotFound;
        if (try closeOne(ctx, a, rec, true)) try closed_ids.append(a, rec.id);
    } else if (p.value.ids.len > 0) {
        for (p.value.ids) |id| {
            const rec = hub.findSubagent(p.value.ThreadID, id) orelse return error.NotFound;
            if (try closeOne(ctx, a, rec, true)) try closed_ids.append(a, rec.id);
        }
    } else {
        for (hub.subagents.items) |*rec| {
            if (!std.mem.eql(u8, rec.parent_thread, p.value.ThreadID)) continue;
            if (rec.closed) continue;
            if (try closeOne(ctx, a, rec, false)) try closed_ids.append(a, rec.id);
        }
    }

    var rb: RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    try rb.fieldBool(a, &f, "ok", true);
    try rb.fieldKey(a, &f, "Closed");
    try rb.beginArray(a);
    for (closed_ids.items, 0..) |cid, idx| {
        if (idx > 0) try rb.appendByte(a, ',');
        try rb.appendQuoted(a, cid);
    }
    try rb.endArray(a);
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

// ── tool.thread_history_search / tool.thread_history_read ────────────────────

const HistoryTimelineRow = struct {
    ID: []const u8 = "",
    RunID: []const u8 = "",
    Runtime: []const u8 = "",
    Seq: i64 = 0,
    Kind: []const u8 = "",
    Title: []const u8 = "",
    Text: []const u8 = "",
    OutputHead: []const u8 = "",
    OutputTail: []const u8 = "",
    Status: []const u8 = "",
};

fn entryBodyForHistoryAlloc(a: Allocator, row: HistoryTimelineRow) ![]u8 {
    const text_t = std.mem.trim(u8, row.Text, " \t\r\n");
    const head_t = std.mem.trim(u8, row.OutputHead, " \t\r\n");
    const tail_t = std.mem.trim(u8, row.OutputTail, " \t\r\n");
    if (std.mem.eql(u8, row.Kind, "tool")) {
        if (head_t.len > 0 and tail_t.len > 0 and !std.mem.eql(u8, head_t, tail_t)) {
            return std.fmt.allocPrint(a, "{s}\n…\n{s}", .{ head_t, tail_t });
        }
        if (tail_t.len > 0) return a.dupe(u8, tail_t);
        if (head_t.len > 0) return a.dupe(u8, head_t);
    }
    if (text_t.len > 0) return a.dupe(u8, text_t);
    if (tail_t.len > 0) return a.dupe(u8, tail_t);
    if (head_t.len > 0) return a.dupe(u8, head_t);
    return a.dupe(u8, "");
}

fn sliceUtf8Window(s: []const u8, offset: usize, max_bytes: usize) struct { slice: []const u8, next_offset: ?usize } {
    if (offset >= s.len) return .{ .slice = "", .next_offset = null };
    var start = offset;
    while (start < s.len and (s[start] & 0xC0) == 0x80) : (start += 1) {}
    if (start >= s.len) return .{ .slice = "", .next_offset = null };
    const raw_end = @min(s.len, start + max_bytes);
    var end = raw_end;
    if (end < s.len) {
        while (end > start and (s[end] & 0xC0) == 0x80) : (end -= 1) {}
        if (end == start) {
            const seq_len = std.unicode.utf8ByteSequenceLength(s[start]) catch 1;
            end = @min(s.len, start + seq_len);
        }
    }
    return .{
        .slice = s[start..end],
        .next_offset = if (end < s.len) end else null,
    };
}

fn matchKindFilter(kind: []const u8, kinds: ?[]const []const u8) bool {
    const list = kinds orelse return true;
    if (list.len == 0) return true;
    for (list) |k| {
        if (std.ascii.eqlIgnoreCase(k, kind)) return true;
        if (std.ascii.eqlIgnoreCase(k, "input") and std.ascii.eqlIgnoreCase(kind, "user")) return true;
    }
    return false;
}

fn queryTimelinePageLocked(
    ctx: *const rpc.Ctx,
    thread_id: []const u8,
    after_seq: i64,
    before_seq: i64,
    limit: i64,
) !Store.TimelinePage {
    const d = ctx.daemon;
    d.actor_mu.lockUncancelable(io());
    defer d.actor_mu.unlock(io());
    return d.store.queryThreadTimelinePageAlloc(thread_id, after_seq, before_seq, limit);
}

/// On-demand keyword search across the calling thread's full persisted timeline (hot + warm + `.karc`).
/// Blocking: acquires `actor_mu` only per page read and keeps at most `limit` top-ranked hits in memory.
fn threadHistorySearch(ctx: *const rpc.Ctx) ![]u8 {
    const a = ctx.a;
    const P = struct {
        ThreadID: []const u8 = "",
        query: []const u8 = "",
        kinds: ?[]const []const u8 = null,
        limit: i64 = 8,
    };
    const p = try ctx.parse(P);
    defer p.deinit();
    try requireThread(p.value.ThreadID);
    const query = std.mem.trim(u8, p.value.query, " \t\r\n");
    if (query.len == 0) return error.InvalidParams;
    const limit: usize = @intCast(std.math.clamp(p.value.limit, 1, 20));

    var q_tokens: std.ArrayList([]const u8) = .empty;
    defer q_tokens.deinit(a);
    var tok_it = std.mem.tokenizeAny(u8, query, " \t\r\n");
    while (tok_it.next()) |t| {
        if (t.len > 0 and q_tokens.items.len < 8) try q_tokens.append(a, t);
    }
    if (q_tokens.items.len == 0) return error.InvalidParams;

    const Hit = struct {
        seq: i64,
        kind: []u8,
        runtime: []u8,
        title: []u8,
        status: []u8,
        score: usize,
        snippet: []u8,

        fn deinit(self: @This(), alloc: Allocator) void {
            if (self.kind.len > 0) alloc.free(self.kind);
            if (self.runtime.len > 0) alloc.free(self.runtime);
            if (self.title.len > 0) alloc.free(self.title);
            if (self.status.len > 0) alloc.free(self.status);
            if (self.snippet.len > 0) alloc.free(self.snippet);
        }
    };
    var hits: std.ArrayList(Hit) = .empty;
    defer {
        for (hits.items) |h| h.deinit(a);
        hits.deinit(a);
    }
    var total_matches: usize = 0;

    var before_seq: i64 = 0;
    var pages: usize = 0;
    const max_pages: usize = 200;
    while (pages < max_pages) : (pages += 1) {
        const page = try queryTimelinePageLocked(ctx, p.value.ThreadID, 0, before_seq, 1000);
        defer ctx.daemon.store.allocator.free(page.entries_json);
        const parsed = try std.json.parseFromSlice([]const HistoryTimelineRow, a, page.entries_json, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();

        var min_page_seq: i64 = std.math.maxInt(i64);
        var prev_seq_in_page: ?i64 = null;
        for (parsed.value) |row| {
            if (before_seq > 0 and row.Seq >= before_seq) continue;
            if (row.Seq < min_page_seq) min_page_seq = row.Seq;
            if (std.mem.eql(u8, row.Kind, "thinking") or std.mem.eql(u8, row.Kind, "reasoning")) continue;
            if (std.mem.startsWith(u8, row.ID, "usage-carry-")) continue;
            if (!matchKindFilter(row.Kind, p.value.kinds)) continue;
            if (prev_seq_in_page != null and prev_seq_in_page.? == row.Seq) continue;
            prev_seq_in_page = row.Seq;

            const body = try entryBodyForHistoryAlloc(a, row);
            defer a.free(body);

            var score: usize = 0;
            var first_pos: ?usize = null;
            if (std.ascii.findIgnoreCase(body, query)) |pos| {
                score += 4;
                first_pos = pos;
            } else if (std.ascii.findIgnoreCase(row.Title, query) != null) {
                score += 4;
            }
            for (q_tokens.items) |qt| {
                if (std.ascii.findIgnoreCase(body, qt)) |pos| {
                    score += 1;
                    if (first_pos == null) first_pos = pos;
                } else if (std.ascii.findIgnoreCase(row.Title, qt) != null) {
                    score += 1;
                }
            }
            if (score == 0) continue;

            total_matches += 1;
            var replace_idx: ?usize = null;
            if (hits.items.len >= limit) {
                var worst_idx: usize = 0;
                for (hits.items[1..], 1..) |cand, ci| {
                    const cur = hits.items[worst_idx];
                    if (cand.score < cur.score or (cand.score == cur.score and cand.seq < cur.seq)) {
                        worst_idx = ci;
                    }
                }
                const worst = hits.items[worst_idx];
                if (score < worst.score or (score == worst.score and row.Seq <= worst.seq)) continue;
                replace_idx = worst_idx;
            }

            const center = first_pos orelse 0;
            const win_start = if (center > 96) center - 96 else 0;
            const win = sliceUtf8Window(body, win_start, 320);
            const snippet = if (win_start > 0 and win.next_offset != null)
                try std.fmt.allocPrint(a, "…{s}…", .{win.slice})
            else if (win_start > 0)
                try std.fmt.allocPrint(a, "…{s}", .{win.slice})
            else if (win.next_offset != null)
                try std.fmt.allocPrint(a, "{s}…", .{win.slice})
            else
                try a.dupe(u8, win.slice);
            errdefer a.free(snippet);
            const kind_dup = try a.dupe(u8, row.Kind);
            errdefer if (kind_dup.len > 0) a.free(kind_dup);
            const rt_dup = try a.dupe(u8, row.Runtime);
            errdefer if (rt_dup.len > 0) a.free(rt_dup);
            const title_dup = try a.dupe(u8, truncUtf8(row.Title, 120));
            errdefer if (title_dup.len > 0) a.free(title_dup);
            const status_dup = try a.dupe(u8, row.Status);
            errdefer if (status_dup.len > 0) a.free(status_dup);
            const hit: Hit = .{
                .seq = row.Seq,
                .kind = kind_dup,
                .runtime = rt_dup,
                .title = title_dup,
                .status = status_dup,
                .score = score,
                .snippet = snippet,
            };
            if (replace_idx) |ri| {
                hits.items[ri].deinit(a);
                hits.items[ri] = hit;
            } else {
                try hits.append(a, hit);
            }
        }

        if (!page.has_older or min_page_seq == std.math.maxInt(i64) or min_page_seq <= 1) break;
        if (before_seq > 0 and min_page_seq >= before_seq) break;
        before_seq = min_page_seq;
    }

    // Highest score first, tie-break by newest seq.
    std.mem.sort(Hit, hits.items, {}, struct {
        fn lessThan(_: void, lhs: Hit, rhs: Hit) bool {
            if (lhs.score != rhs.score) return lhs.score > rhs.score;
            return lhs.seq > rhs.seq;
        }
    }.lessThan);

    var rb: RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    try rb.fieldString(a, &f, "thread_id", p.value.ThreadID);
    try rb.fieldString(a, &f, "query", query);
    try rb.fieldInt(a, &f, "total_matches", @as(i64, @intCast(total_matches)));
    try rb.fieldKey(a, &f, "matches");
    try rb.beginArray(a);
    for (hits.items, 0..) |h, idx| {
        if (idx > 0) try rb.appendByte(a, ',');
        var mf = true;
        try rb.beginObject(a);
        try rb.fieldInt(a, &mf, "seq", h.seq);
        try rb.fieldString(a, &mf, "kind", h.kind);
        if (h.runtime.len > 0) try rb.fieldString(a, &mf, "runtime", h.runtime);
        if (h.title.len > 0) try rb.fieldString(a, &mf, "title", h.title);
        if (h.status.len > 0) try rb.fieldString(a, &mf, "status", h.status);
        try rb.fieldString(a, &mf, "snippet", h.snippet);
        try rb.endObject(a);
    }
    try rb.endArray(a);
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

/// On-demand paginated reader for specific seqs or seq ranges of the calling thread.
/// Blocking: acquires `actor_mu` only per page read and keeps at most 20 items in memory.
fn threadHistoryRead(ctx: *const rpc.Ctx) ![]u8 {
    const a = ctx.a;
    const P = struct {
        ThreadID: []const u8 = "",
        seqs: ?[]const i64 = null,
        seq_start: i64 = 0,
        seq_end: i64 = 0,
        max_chars_per_item: i64 = 3000,
        offset: i64 = 0,
    };
    const p = try ctx.parse(P);
    defer p.deinit();
    try requireThread(p.value.ThreadID);

    const max_chars: usize = @intCast(std.math.clamp(p.value.max_chars_per_item, 256, 8000));
    const offset: usize = if (p.value.offset > 0) @intCast(p.value.offset) else 0;

    const ReadItem = struct {
        seq: i64,
        kind: []u8,
        runtime: []u8,
        title: []u8,
        status: []u8,
        text: []u8,
        total_bytes: i64,
        next_offset: ?i64,

        fn deinit(self: @This(), alloc: Allocator) void {
            if (self.kind.len > 0) alloc.free(self.kind);
            if (self.runtime.len > 0) alloc.free(self.runtime);
            if (self.title.len > 0) alloc.free(self.title);
            if (self.status.len > 0) alloc.free(self.status);
            if (self.text.len > 0) alloc.free(self.text);
        }
    };
    var collected: std.ArrayList(ReadItem) = .empty;
    defer {
        for (collected.items) |it| it.deinit(a);
        collected.deinit(a);
    }

    const pushBounded = struct {
        fn push(alloc: Allocator, list: *std.ArrayList(ReadItem), max_cap: usize, row: HistoryTimelineRow, off: usize, max_c: usize) !void {
            for (list.items) |it| if (it.seq == row.Seq) return;
            var replace_idx: ?usize = null;
            if (list.items.len >= max_cap) {
                var max_idx: usize = 0;
                for (list.items[1..], 1..) |cand, ci| {
                    if (cand.seq > list.items[max_idx].seq) max_idx = ci;
                }
                if (row.Seq >= list.items[max_idx].seq) return;
                replace_idx = max_idx;
            }
            const body = try entryBodyForHistoryAlloc(alloc, row);
            defer alloc.free(body);
            const win = sliceUtf8Window(body, off, max_c);
            const kind_dup = try alloc.dupe(u8, row.Kind);
            errdefer if (kind_dup.len > 0) alloc.free(kind_dup);
            const rt_dup = try alloc.dupe(u8, row.Runtime);
            errdefer if (rt_dup.len > 0) alloc.free(rt_dup);
            const title_dup = try alloc.dupe(u8, truncUtf8(row.Title, 160));
            errdefer if (title_dup.len > 0) alloc.free(title_dup);
            const status_dup = try alloc.dupe(u8, row.Status);
            errdefer if (status_dup.len > 0) alloc.free(status_dup);
            const text_dup = try alloc.dupe(u8, win.slice);
            errdefer if (text_dup.len > 0) alloc.free(text_dup);
            const item: ReadItem = .{
                .seq = row.Seq,
                .kind = kind_dup,
                .runtime = rt_dup,
                .title = title_dup,
                .status = status_dup,
                .text = text_dup,
                .total_bytes = @as(i64, @intCast(body.len)),
                .next_offset = if (win.next_offset) |no| @as(i64, @intCast(no)) else null,
            };
            if (replace_idx) |ri| {
                list.items[ri].deinit(alloc);
                list.items[ri] = item;
            } else {
                try list.append(alloc, item);
            }
        }
    }.push;

    const max_items: usize = 20;
    const max_pages: usize = 200;

    if (p.value.seqs) |seq_list| {
        if (seq_list.len > 0) {
            var wanted: std.AutoHashMapUnmanaged(i64, void) = .empty;
            defer wanted.deinit(a);
            var min_s: i64 = std.math.maxInt(i64);
            var max_s: i64 = 0;
            for (seq_list) |s| {
                if (s <= 0) continue;
                try wanted.put(a, s, {});
                if (s < min_s) min_s = s;
                if (s > max_s) max_s = s;
            }
            if (wanted.count() > 0) {
                var before_seq: i64 = max_s + 1;
                var pages: usize = 0;
                while (pages < max_pages) : (pages += 1) {
                    if (wanted.count() <= max_items and collected.items.len >= wanted.count()) break;
                    const page = try queryTimelinePageLocked(ctx, p.value.ThreadID, 0, before_seq, 500);
                    defer ctx.daemon.store.allocator.free(page.entries_json);
                    const parsed = try std.json.parseFromSlice([]const HistoryTimelineRow, a, page.entries_json, .{ .ignore_unknown_fields = true });
                    defer parsed.deinit();

                    var min_page_seq: i64 = std.math.maxInt(i64);
                    for (parsed.value) |row| {
                        if (row.Seq >= before_seq) continue;
                        if (row.Seq < min_page_seq) min_page_seq = row.Seq;
                        if (row.Seq < min_s) continue;
                        if (std.mem.eql(u8, row.Kind, "thinking") or std.mem.eql(u8, row.Kind, "reasoning")) continue;
                        if (std.mem.startsWith(u8, row.ID, "usage-carry-")) continue;
                        if (!wanted.contains(row.Seq)) continue;
                        try pushBounded(a, &collected, max_items, row, offset, max_chars);
                    }
                    if (!page.has_older or min_page_seq == std.math.maxInt(i64) or min_page_seq <= min_s or min_page_seq >= before_seq) break;
                    before_seq = min_page_seq;
                }
            }
        }
    } else if (p.value.seq_start > 0 or p.value.seq_end > 0) {
        const has_valid_range = !(p.value.seq_start > 0 and p.value.seq_end > 0 and p.value.seq_end < p.value.seq_start);
        if (has_valid_range) {
            if (p.value.seq_start > 1 and p.value.seq_end == 0) {
                var after_seq: i64 = p.value.seq_start - 1;
                var pages: usize = 0;
                while (pages < max_pages and collected.items.len < max_items) : (pages += 1) {
                    const page = try queryTimelinePageLocked(ctx, p.value.ThreadID, after_seq, 0, 100);
                    defer ctx.daemon.store.allocator.free(page.entries_json);
                    const parsed = try std.json.parseFromSlice([]const HistoryTimelineRow, a, page.entries_json, .{ .ignore_unknown_fields = true });
                    defer parsed.deinit();
                    if (parsed.value.len == 0) break;
                    var max_page_seq: i64 = after_seq;
                    for (parsed.value) |row| {
                        if (row.Seq > max_page_seq) max_page_seq = row.Seq;
                        if (row.Seq < p.value.seq_start) continue;
                        if (std.mem.eql(u8, row.Kind, "thinking") or std.mem.eql(u8, row.Kind, "reasoning")) continue;
                        if (std.mem.startsWith(u8, row.ID, "usage-carry-")) continue;
                        try pushBounded(a, &collected, max_items, row, offset, max_chars);
                        if (collected.items.len >= max_items) break;
                    }
                    if (parsed.value.len < 100 or max_page_seq <= after_seq) break;
                    after_seq = max_page_seq;
                }
            } else {
                var before_seq: i64 = if (p.value.seq_end > 0) p.value.seq_end + 1 else 0;
                var pages: usize = 0;
                while (pages < max_pages) : (pages += 1) {
                    const page = try queryTimelinePageLocked(ctx, p.value.ThreadID, 0, before_seq, 500);
                    defer ctx.daemon.store.allocator.free(page.entries_json);
                    const parsed = try std.json.parseFromSlice([]const HistoryTimelineRow, a, page.entries_json, .{ .ignore_unknown_fields = true });
                    defer parsed.deinit();

                    var min_page_seq: i64 = std.math.maxInt(i64);
                    for (parsed.value) |row| {
                        if (before_seq > 0 and row.Seq >= before_seq) continue;
                        if (row.Seq < min_page_seq) min_page_seq = row.Seq;
                        if (p.value.seq_start > 0 and row.Seq < p.value.seq_start) continue;
                        if (p.value.seq_end > 0 and row.Seq > p.value.seq_end) continue;
                        if (std.mem.eql(u8, row.Kind, "thinking") or std.mem.eql(u8, row.Kind, "reasoning")) continue;
                        if (std.mem.startsWith(u8, row.ID, "usage-carry-")) continue;
                        try pushBounded(a, &collected, max_items, row, offset, max_chars);
                    }
                    if (p.value.seq_start == 0 and collected.items.len >= max_items) break;
                    if (!page.has_older or min_page_seq == std.math.maxInt(i64)) break;
                    if (p.value.seq_start > 0 and min_page_seq <= p.value.seq_start) break;
                    if (before_seq > 0 and min_page_seq >= before_seq) break;
                    before_seq = min_page_seq;
                }
            }
        }
    } else {
        var before_seq: i64 = 0;
        var pages: usize = 0;
        while (pages < max_pages and collected.items.len < 10) : (pages += 1) {
            const page = try queryTimelinePageLocked(ctx, p.value.ThreadID, 0, before_seq, 100);
            defer ctx.daemon.store.allocator.free(page.entries_json);
            const parsed = try std.json.parseFromSlice([]const HistoryTimelineRow, a, page.entries_json, .{ .ignore_unknown_fields = true });
            defer parsed.deinit();
            var min_page_seq: i64 = std.math.maxInt(i64);
            var i: usize = parsed.value.len;
            while (i > 0) {
                i -= 1;
                const row = parsed.value[i];
                if (before_seq > 0 and row.Seq >= before_seq) continue;
                if (row.Seq < min_page_seq) min_page_seq = row.Seq;
                if (std.mem.eql(u8, row.Kind, "thinking") or std.mem.eql(u8, row.Kind, "reasoning")) continue;
                if (std.mem.startsWith(u8, row.ID, "usage-carry-")) continue;
                try pushBounded(a, &collected, 10, row, offset, max_chars);
                if (collected.items.len >= 10) break;
            }
            if (!page.has_older or min_page_seq == std.math.maxInt(i64) or (before_seq > 0 and min_page_seq >= before_seq)) break;
            before_seq = min_page_seq;
        }
    }

    std.mem.sort(ReadItem, collected.items, {}, struct {
        fn lessThan(_: void, lhs: ReadItem, rhs: ReadItem) bool {
            return lhs.seq < rhs.seq;
        }
    }.lessThan);

    var rb: RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    try rb.fieldString(a, &f, "thread_id", p.value.ThreadID);
    try rb.fieldKey(a, &f, "items");
    try rb.beginArray(a);
    for (collected.items, 0..) |item, idx| {
        if (idx > 0) try rb.appendByte(a, ',');
        var item_f = true;
        try rb.beginObject(a);
        try rb.fieldInt(a, &item_f, "seq", item.seq);
        try rb.fieldString(a, &item_f, "kind", item.kind);
        if (item.runtime.len > 0) try rb.fieldString(a, &item_f, "runtime", item.runtime);
        if (item.title.len > 0) try rb.fieldString(a, &item_f, "title", item.title);
        if (item.status.len > 0) try rb.fieldString(a, &item_f, "status", item.status);
        try rb.fieldString(a, &item_f, "text", item.text);
        try rb.fieldInt(a, &item_f, "total_bytes", item.total_bytes);
        if (item.next_offset) |no| {
            try rb.fieldInt(a, &item_f, "next_offset", no);
        }
        try rb.endObject(a);
    }
    try rb.endArray(a);
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

test {
    _ = @import("tool_tests.zig");
}
