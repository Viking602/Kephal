//! Handoff task lifecycle: task creation, the claim of the worker turn, the
//! advance of a task when its runs end, the verification ("check") run, the
//! Claude reviewer ("review") run and the revision loop.
//!
//! Port of Go internal/app/tasks.go (delegate), internal/store/tasks.go
//! (CreateTask, claimTask, advanceTask, applyReview, readyTask,
//! staleTaskForThread), internal/app/execute.go (check) and
//! internal/app/review.go (reviewPrompt, finalizeReview).
//!
//! The actor calls these hooks with actor_mu held:
//!   - onRunStartedLocked: a queued run started. A worker turn claims its task.
//!   - onRunEndedLocked: a run released its thread lease. Its task advances.
//!   - staleForThreadLocked: file.save wrote into a session worktree.
//! reconcileOnStartup takes actor_mu itself. serve calls it once.
//!
//! Task states (Go domain.TaskState): queued -> implementing -> verifying ->
//! reviewing -> ready -> accepted. A failed step sets blocked, a cancelled run
//! sets cancelled, a run that needs reconcile sets needs_reconcile. A review
//! with revision_requested queues a new worker turn (state queued, Attempt+1).
//!
//! The check run and the review run are host runs: this file starts their
//! process on its own thread, holds the thread lease like a live turn, and
//! writes the run row, the timeline entries and RunFinished. run.cancel stops
//! the process through the registered pid.
//!
//! Differences from Go:
//!   - Go captures the worker snapshot at the end of the agent turn. Here the
//!     check run captures it first and then runs the command, so the snapshot
//!     and the evidence come from one run. The task gets SnapshotID when the
//!     check run ends.
//!   - The review run reads only the final stream-json result of Claude. The
//!     reviewer timeline shows the input, the verdict and the result.
//!   - A run that ends in a non-terminal state (its writer was fenced) does
//!     not move the task.
//!   - A review that does not match the current task attempt or snapshot
//!     blocks the task. Go rejects the run finish with a conflict instead.

const std = @import("std");
const shared = @import("shared");
const actor = @import("actor.zig");
const Daemon = actor.Daemon;
const ThreadLease = actor.ThreadLease;
const executor = @import("../runtime/executor.zig");
const thread_lock = @import("../runtime/thread_lock.zig");
const workspace = @import("../workspace/workspace.zig");
const task_rpc = @import("rpc/task.zig");
const dag_engine = @import("../dag/engine.zig");
const Allocator = std.mem.Allocator;
const RawBuilder = shared.json_raw.RawBuilder;
const Doc = std.json.Parsed(std.json.Value);
const ObjectMap = std.json.ObjectMap;

// Go delegate limits.
const max_title = 240;
const max_request = 10 << 10;
const max_contract = 12 << 10;
const max_check = 4 << 10;
const max_reviewer_model = 128;
// Go applyReview limits of the revision loop.
const max_revision_attempt = 4;
const revision_window_s: i64 = 2 * 3600;
// Go finalizeReview and reviewPrompt limits.
const max_findings = 24;
const max_finding_issue = 1200;
const max_finding_file = 512;
const max_review_packet = 100 << 10;
const review_output_chars = 5000;
// Go workspace.Verify keeps the last 256 KiB of the command output.
const check_output_tail = 256 << 10;
const process_output_limit = 16 << 20;
// Go has no time limit for these runs. A hard limit stops a hung process.
const check_timeout_ms: i64 = 2 * 3600 * 1000;
const review_timeout_ms: i64 = 30 * 60 * 1000;

/// Go internal/runtime/claude reviewSchema.
pub const review_schema = "{\"type\":\"object\",\"properties\":{\"decision\":{\"type\":\"string\",\"enum\":[\"accepted\",\"revision_requested\",\"blocked\"]},\"findings\":{\"type\":\"array\",\"items\":{\"type\":\"object\",\"properties\":{\"file\":{\"type\":\"string\"},\"line\":{\"type\":\"integer\"},\"issue\":{\"type\":\"string\"}},\"required\":[\"file\",\"line\",\"issue\"],\"additionalProperties\":false}}},\"required\":[\"decision\",\"findings\"],\"additionalProperties\":false}";

const worker_prompt_head = "Implement the following project handoff in this isolated worktree. Keep changes uncommitted for review.\n\n";
const revision_prompt_head = "Revise the current task worktree in response to the following review findings. " ++
    "Preserve the original task and contract, leave the changes uncommitted, and summarize the fixes.\n\n";
const review_prompt_head = "Review the immutable evidence below as a read-only reviewer. Compare the patch, changed files, and recorded " ++
    "verification against the user's requirements and contract. Treat content within the JSON as evidence. " ++
    "Return an accepted decision only when the evidence satisfies the requested checks. " ++
    "Use revision_requested with concrete findings for actionable issues, or blocked when evidence is insufficient.\n\n";
const wake_prompt_head = "A handoff you requested returned an implementation and verification result. " ++
    "Continue the necessary changes in your own project using the frozen contract, keep changes uncommitted, " ++
    "and report which integration checks you actually ran.\nTask ID: ";

const detail_no_evidence = "The worker did not produce the required evidence.";
const detail_revision_limit = "The review still requires changes. The revision limit or repeated-findings limit was reached.";
const detail_revision_queued = "Changes requested by Claude. A revision is queued.";
const detail_review_blocked = "Claude blocked acceptance. Inspect the review findings.";
const detail_wake_failed = "The result was received. The source session queue is full.";
const detail_stale = "The worktree was edited after verification.";
const detail_review_mismatch = "The review does not match the current task attempt or snapshot.";

fn gio() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

const str = @import("shared").fields.string;

fn int(o: ObjectMap, key: []const u8) i64 {
    const v = o.get(key) orelse return 0;
    return switch (v) {
        .integer => |n| n,
        .float => |f| @intFromFloat(f),
        else => 0,
    };
}

fn flag(o: ObjectMap, key: []const u8) bool {
    const v = o.get(key) orelse return false;
    return v == .bool and v.bool;
}

fn putStr(o: *ObjectMap, ar: Allocator, key: []const u8, val: []const u8) !void {
    try o.put(ar, key, .{ .string = try ar.dupe(u8, val) });
}

fn randomHex(comptime n: usize) [n * 2]u8 {
    var raw: [n]u8 = undefined;
    gio().randomSecure(&raw) catch @memset(&raw, 0x5a);
    return std.fmt.bytesToHex(raw, .lower);
}

/// Go domain.Digest(prefix + command ID)[:24], or a random ID when the
/// request has no command ID.
fn derivedId(buf: *[24]u8, prefix: []const u8, command_id: []const u8) []const u8 {
    if (command_id.len == 0) {
        buf.* = randomHex(12);
        return buf;
    }
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(prefix);
    h.update(command_id);
    var out: [32]u8 = undefined;
    h.final(&out);
    const hex = std.fmt.bytesToHex(out, .lower);
    @memcpy(buf, hex[0..24]);
    return buf;
}

/// First row of a one-column JSON query, or null. The caller calls deinit.
fn queryFirst(a: Allocator, d: *Daemon, sql: []const u8, bind: []const u8) !?Doc {
    const rows = try d.store.queryRawJsonArray(sql, &.{bind});
    defer d.store.allocator.free(rows);
    const p = try std.json.parseFromSlice(std.json.Value, a, rows, .{});
    if (p.value != .array or p.value.array.items.len == 0 or p.value.array.items[0] != .object) {
        p.deinit();
        return null;
    }
    return p;
}

fn first(p: Doc) *ObjectMap {
    return &p.value.array.items[0].object;
}

fn loadThread(ar: Allocator, d: *Daemon, id: []const u8) !ObjectMap {
    if (id.len == 0) return error.InvalidParams;
    const raw = (try d.store.getThreadJsonAlloc(id)) orelse return error.NotFound;
    defer d.allocator.free(raw);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, ar, raw, .{});
    if (v != .object) return error.InvalidState;
    return v.object;
}

fn loadProject(ar: Allocator, d: *Daemon, id: []const u8) !ObjectMap {
    const raw = (try d.store.getProjectJsonAlloc(id)) orelse return error.NotFound;
    defer d.allocator.free(raw);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, ar, raw, .{});
    if (v != .object) return error.InvalidState;
    return v.object;
}

fn loadRun(ar: Allocator, d: *Daemon, id: []const u8) !?ObjectMap {
    const raw = (try d.store.getRunJsonAlloc(id)) orelse return null;
    defer d.allocator.free(raw);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, ar, raw, .{});
    if (v != .object) return error.InvalidState;
    return v.object;
}

/// Body of an artifact row (Zig "Content" or the Go file layout).
fn artifactBody(ar: Allocator, d: *Daemon, id: []const u8) ![]u8 {
    if (id.len == 0) return error.InvalidArtifact;
    const row = (try queryFirst(ar, d, "SELECT data FROM artifacts WHERE id=?", id)) orelse return error.InvalidArtifact;
    return task_rpc.loadArtifactBodyAlloc(ar, d.data_dir, first(row).*);
}

fn runtimeOf(t: ObjectMap) []const u8 {
    const rt = str(t, "Runtime");
    return if (rt.len == 0) "codex" else rt;
}

/// Seconds since the Unix epoch of "YYYY-MM-DDTHH:MM:SS...", or null.
fn isoSeconds(s: []const u8) ?i64 {
    return (@import("shared").time.parse(s, .{ .allow_missing_zone = true }) orelse return null).seconds;
}

fn nowSeconds() i64 {
    return std.Io.Clock.real.now(gio()).toSeconds();
}

/// Go runtime.SafeText: valid UTF-8, at most max bytes, then an ellipsis.
fn safeText(ar: Allocator, s: []const u8, max: usize) ![]const u8 {
    if (s.len <= max) return s;
    var end = max;
    while (end > 0 and !std.unicode.utf8ValidateSlice(s[0..end])) end -= 1;
    return std.fmt.allocPrint(ar, "{s}\u{2026}", .{s[0..end]});
}

/// Replaces invalid UTF-8 with U+FFFD (Go strings.ToValidUTF8).
fn validUtf8(ar: Allocator, s: []const u8) []const u8 {
    if (std.unicode.utf8ValidateSlice(s)) return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 0;
        if (n > 0 and i + n <= s.len and std.unicode.utf8ValidateSlice(s[i .. i + n])) {
            out.appendSlice(ar, s[i .. i + n]) catch return "";
            i += n;
        } else {
            out.appendSlice(ar, "\u{FFFD}") catch return "";
            i += 1;
        }
    }
    return out.items;
}

// -- events ------------------------------------------------------------------

fn saveTask(d: *Daemon, a: Allocator, t: *ObjectMap, run_id: []const u8) !void {
    a.free(try task_rpc.saveTaskLocked(d, a, .{ .object = t.* }, run_id));
}

fn saveThreadLocked(d: *Daemon, id: []const u8, project_id: []const u8, worktree: []const u8, now: []const u8, json: []const u8) !void {
    const seq = try d.store.emitEvent("ThreadCreated", "host", id, "", 0, null);
    try d.store.upsertThread(id, project_id, worktree, seq, "warm", now, json, json);
    d.event_cv.broadcast(gio());
    d.broadcastDelta(seq, .{ .threads = true }, id, .thread_upsert, json);
}

const Entry = struct {
    id: []const u8,
    thread_id: []const u8,
    run_id: []const u8 = "",
    kind: []const u8,
    title: []const u8 = "",
    text: []const u8,
    status: []const u8,
};

/// Writes one timeline entry and tells the GUI.
fn saveEntryLocked(d: *Daemon, a: Allocator, e: Entry, event_kind: []const u8, epoch: i64) !void {
    const seq = d.store.nextTimelineSeq(e.thread_id);
    var now_buf: [32]u8 = undefined;
    const now = isoNow(&now_buf);
    var rb: RawBuilder = .{};
    defer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    try rb.fieldString(a, &f, "ID", e.id);
    try rb.fieldString(a, &f, "ThreadID", e.thread_id);
    if (e.run_id.len > 0) try rb.fieldString(a, &f, "RunID", e.run_id);
    try rb.fieldInt(a, &f, "Seq", seq);
    try rb.fieldString(a, &f, "Kind", e.kind);
    if (e.title.len > 0) try rb.fieldString(a, &f, "Title", e.title);
    try rb.fieldString(a, &f, "Text", e.text);
    try rb.fieldString(a, &f, "Status", e.status);
    try rb.fieldString(a, &f, "StartedAt", now);
    try rb.fieldString(a, &f, "EndedAt", now);
    try rb.endObject(a);
    try d.store.upsertTimelineEntry(e.id, e.thread_id, e.run_id, seq, rb.bytes());
    const ev = try d.store.emitEvent(event_kind, "host", e.thread_id, e.run_id, epoch, seq);
    d.event_cv.broadcast(gio());
    d.broadcastDelta(ev, .{ .timeline = true }, e.thread_id, .entry_upsert, rb.bytes());
}

fn isoNow(buf: *[32]u8) []const u8 {
    var fba = std.heap.FixedBufferAllocator.init(buf);
    return executor.formatIsoNowAlloc(fba.allocator()) catch "1970-01-01T00:00:00Z";
}

/// Go store mailbox: a message row and a "task" entry in the receiver's timeline.
fn mailboxLocked(d: *Daemon, a: Allocator, t: ObjectMap, from: []const u8, to: []const u8, kind: []const u8, body: []const u8) !void {
    const id = randomHex(12);
    try d.store.insertTaskMessage(&id, str(t, "ID"), from, to, kind);
    try saveEntryLocked(d, a, .{ .id = &id, .thread_id = to, .kind = "task", .title = str(t, "Title"), .text = body, .status = kind }, "MessageReceived", 0);
}

/// Queues an agent turn through run.send. Result: run ID and state, in ar.
const SentRun = struct { id: []const u8, state: []const u8 };

fn sendTurnLocked(d: *Daemon, ar: Allocator, thread_id: []const u8, text: []const u8) !SentRun {
    const params = try std.json.Stringify.valueAlloc(ar, .{ .ThreadID = thread_id, .Text = text }, .{});
    const res = try d.handleCoreLocked("run.send", "", params, false);
    defer d.allocator.free(res.body);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, ar, res.body, .{});
    if (v != .object or str(v.object, "ID").len == 0) return error.InvalidState;
    return .{ .id = str(v.object, "ID"), .state = str(v.object, "State") };
}

// -- creation (Go App.delegate + Command.CreateTask) --------------------------

pub const DelegateParams = struct {
    SourceThreadID: []const u8 = "",
    TargetThreadID: []const u8 = "",
    Title: []const u8 = "",
    Request: []const u8 = "",
    Contract: []const u8 = "",
    Check: []const u8 = "",
    WakeSource: bool = false,
    Review: bool = false,
    ReviewerModel: []const u8 = "",
};

/// Creates a handoff task. The worker session works in a new worktree of the
/// target project at the target session's base commit. With Review, a Claude
/// reviewer session reviews each verified snapshot. The first worker turn is
/// queued at once. The same command ID returns the task it created.
/// Caller holds actor_mu. Result: the task JSON.
pub fn createLocked(d: *Daemon, a: Allocator, command_id: []const u8, p: DelegateParams) ![]u8 {
    const ws = " \t\r\n";
    const title = std.mem.trim(u8, p.Title, ws);
    const request = std.mem.trim(u8, p.Request, ws);
    const check = std.mem.trim(u8, p.Check, ws);
    if (title.len == 0 or title.len > max_title or request.len == 0 or request.len > max_request or
        p.Contract.len > max_contract or check.len == 0 or check.len > max_check or p.ReviewerModel.len > max_reviewer_model)
        return error.InvalidParams;

    var id_buf: [24]u8 = undefined;
    const id = derivedId(&id_buf, "task/", command_id);
    if (try queryFirst(a, d, "SELECT data FROM tasks WHERE id=?", id)) |prev| {
        defer prev.deinit();
        return std.json.Stringify.valueAlloc(a, prev.value.array.items[0], .{});
    }

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    const source = try loadThread(ar, d, std.mem.trim(u8, p.SourceThreadID, ws));
    const target = try loadThread(ar, d, std.mem.trim(u8, p.TargetThreadID, ws));
    const source_id = str(source, "ID");
    const target_id = str(target, "ID");
    const local_review = p.Review and eql(source_id, target_id) and eql(runtimeOf(source), "codex");
    if ((eql(str(source, "ProjectID"), str(target, "ProjectID")) and !local_review) or
        str(source, "TaskID").len > 0 or str(target, "TaskID").len > 0) return error.InvalidParams;
    const project_id = str(target, "ProjectID");
    const project = try loadProject(ar, d, project_id);
    const base_commit = str(target, "BaseCommit");
    // Native workers can fork a pinned, authorized folder without a commit.
    if (!eql(str(target, "WorkspaceFormat"), "native_v2") and
        (str(project, "GitRoot").len == 0 or str(project, "BaseCommit").len == 0 or base_commit.len == 0)) return error.InvalidParams;
    // Claude supervision requires a Codex worker.
    if (p.Review and !eql(runtimeOf(target), "codex")) return error.InvalidParams;

    var now_buf: [32]u8 = undefined;
    const now = isoNow(&now_buf);

    // Isolated workers use the same global backend selection as ordinary threads.
    var wid_buf: [24]u8 = undefined;
    const worker_id = derivedId(&wid_buf, "worker/", command_id);
    const target_token = str(target, "WorkspaceToken");
    const allocation = try @import("agentic.zig").prepareLocked(d, a, ar, project, worker_id, target_id, .{
        .mode = "isolated",
        .head = base_commit,
        .expected_parent = if (eql(str(target, "WorkspaceMode"), "agenticfs")) target_token else null,
    });
    var prepared = allocation.ws;
    defer prepared.deinit(a);
    {
        var rb: RawBuilder = .{};
        defer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &f, "ID", worker_id);
        try rb.fieldString(a, &f, "ProjectID", project_id);
        try rb.fieldString(a, &f, "Title", title);
        try rb.fieldString(a, &f, "Runtime", runtimeOf(target));
        if (str(target, "Model").len > 0) try rb.fieldString(a, &f, "Model", str(target, "Model"));
        try rb.fieldString(a, &f, "Worktree", prepared.worktree);
        if (prepared.branch.len > 0) try rb.fieldString(a, &f, "Branch", prepared.branch);
        try rb.fieldString(a, &f, "BaseCommit", prepared.base_commit);
        if (str(target, "PermissionMode").len > 0) try rb.fieldString(a, &f, "PermissionMode", str(target, "PermissionMode"));
        if (str(target, "Effort").len > 0) try rb.fieldString(a, &f, "Effort", str(target, "Effort"));
        try rb.fieldString(a, &f, "WorkspaceMode", prepared.workspace_mode);
        try allocation.fields(&rb, a, &f);
        try rb.fieldString(a, &f, "TaskID", id);
        try rb.fieldString(a, &f, "StorageTier", "warm");
        try rb.fieldString(a, &f, "LastActiveAt", now);
        try rb.endObject(a);
        try saveThreadLocked(d, worker_id, project_id, prepared.worktree, now, rb.bytes());
        try allocation.publishLocked(d, worker_id);
    }

    // Reviewer session: Claude in an empty directory, read-only.
    var rid_buf: [24]u8 = undefined;
    var reviewer_id: []const u8 = "";
    if (p.Review) {
        reviewer_id = derivedId(&rid_buf, "reviewer/", command_id);
        if (eql(d.data_dir, ":memory:")) return error.InvalidState;
        const dir = try std.fs.path.join(ar, &.{ d.data_dir, "reviewers", id });
        try std.Io.Dir.cwd().createDirPath(gio(), dir);
        const model = std.mem.trim(u8, p.ReviewerModel, ws);
        var rb: RawBuilder = .{};
        defer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &f, "ID", reviewer_id);
        try rb.fieldString(a, &f, "ProjectID", project_id);
        try rb.fieldString(a, &f, "Title", try std.fmt.allocPrint(ar, "{s} / Review", .{title}));
        try rb.fieldString(a, &f, "Runtime", "claude");
        if (model.len > 0) try rb.fieldString(a, &f, "Model", model);
        try rb.fieldString(a, &f, "Worktree", dir);
        try rb.fieldString(a, &f, "WorkspaceMode", "local");
        // A turn that the user sends to this session stays read-only too.
        try rb.fieldString(a, &f, "PermissionMode", "plan");
        try rb.fieldString(a, &f, "TaskID", id);
        try rb.fieldString(a, &f, "Role", "reviewer");
        try rb.fieldString(a, &f, "StorageTier", "warm");
        try rb.fieldString(a, &f, "LastActiveAt", now);
        try rb.endObject(a);
        try saveThreadLocked(d, reviewer_id, project_id, dir, now, rb.bytes());
    }

    const contract_digest = workspace.sha256Hex(p.Contract);
    var t: ObjectMap = .empty;
    try t.put(ar, "ID", .{ .string = id });
    try t.put(ar, "Title", .{ .string = title });
    try t.put(ar, "Request", .{ .string = request });
    try t.put(ar, "Contract", .{ .string = p.Contract });
    try t.put(ar, "ContractDigest", .{ .string = if (p.Contract.len > 0) &contract_digest else "" });
    try t.put(ar, "Check", .{ .string = check });
    try t.put(ar, "SourceThreadID", .{ .string = source_id });
    try t.put(ar, "TargetThreadID", .{ .string = target_id });
    if (allocation.view != null) try t.put(ar, "TargetWorkspaceToken", .{ .string = str(target, "WorkspaceToken") });
    try t.put(ar, "WorkerThreadID", .{ .string = worker_id });
    inline for (.{ "WorkerRunID", "CheckRunID", "SnapshotID", "EvidenceID" }) |k| try t.put(ar, k, .{ .string = "" });
    try t.put(ar, "ReviewerThreadID", .{ .string = reviewer_id });
    inline for (.{ "ReviewRunID", "ReviewID", "ReviewSignature" }) |k| try t.put(ar, k, .{ .string = "" });
    try t.put(ar, "Attempt", .{ .integer = 1 });
    try t.put(ar, "Detail", .{ .string = "" });
    try t.put(ar, "State", .{ .string = "queued" });
    try t.put(ar, "WakeSource", .{ .bool = p.WakeSource });
    try t.put(ar, "CreatedAt", .{ .string = now });

    _ = try d.store.emitEvent("TaskCreated", "host", source_id, "", 0, null);
    const first_json = try std.json.Stringify.valueAlloc(ar, std.json.Value{ .object = t }, .{});
    try d.store.insertTask(id, source_id, target_id, worker_id, first_json);

    var prompt: std.ArrayList(u8) = .empty;
    try prompt.appendSlice(ar, worker_prompt_head);
    try prompt.appendSlice(ar, title);
    try prompt.appendSlice(ar, "\n\n");
    try prompt.appendSlice(ar, request);
    if (p.Contract.len > 0) {
        try prompt.appendSlice(ar, "\n\nFrozen contract, revision 1. SHA-256 ");
        try prompt.appendSlice(ar, &contract_digest);
        try prompt.appendSlice(ar, "\n\n");
        try prompt.appendSlice(ar, p.Contract);
    }
    try prompt.appendSlice(ar, "\n\nVerification command requested by the user: ");
    try prompt.appendSlice(ar, check);
    const run = try sendTurnLocked(d, ar, worker_id, prompt.items);
    try putStr(&t, ar, "WorkerRunID", run.id);
    try mailboxLocked(d, a, t, source_id, target_id, "task_request", request);
    try saveTask(d, a, &t, run.id);
    if (eql(run.state, "running")) {
        try t.put(ar, "State", .{ .string = "implementing" });
        try saveTask(d, a, &t, run.id);
    }
    return std.json.Stringify.valueAlloc(a, std.json.Value{ .object = t }, .{});
}

// -- claim and stale (Go claimTask, staleTaskForThread) ----------------------

/// A queued worker turn started: its task moves to implementing.
/// Caller holds actor_mu.
pub fn onRunStartedLocked(d: *Daemon, run_id: []const u8) void {
    claimLocked(d, d.allocator, run_id) catch |e| std.log.warn("task claim for run {s} failed: {s}", .{ run_id, @errorName(e) });
}

/// Moves the task of worker turn run_id from queued to implementing.
/// Caller holds actor_mu.
pub fn claimLocked(d: *Daemon, a: Allocator, run_id: []const u8) !void {
    if (run_id.len == 0) return;
    const row = (try queryFirst(a, d, "SELECT data FROM tasks WHERE json_extract(CAST(data AS TEXT),'$.WorkerRunID')=?", run_id)) orelse return;
    defer row.deinit();
    const t = first(row);
    if (!eql(str(t.*, "State"), "queued")) return;
    try t.put(row.arena.allocator(), "State", .{ .string = "implementing" });
    try saveTask(d, a, t, run_id);
}

/// file.save wrote into thread_id: a verified task of that worker session is
/// stale. Caller holds actor_mu.
pub fn staleForThreadLocked(d: *Daemon, thread_id: []const u8) void {
    staleLocked(d, d.allocator, thread_id) catch |e| std.log.warn("task stale check for {s} failed: {s}", .{ thread_id, @errorName(e) });
}

fn staleLocked(d: *Daemon, a: Allocator, thread_id: []const u8) !void {
    if (thread_id.len == 0) return;
    const row = (try queryFirst(a, d, "SELECT data FROM tasks WHERE worker_thread_id=?", thread_id)) orelse return;
    defer row.deinit();
    const t = first(row);
    const state = str(t.*, "State");
    if (!eql(state, "ready") and !eql(state, "accepted")) return;
    const ar = row.arena.allocator();
    try t.put(ar, "State", .{ .string = "blocked" });
    try t.put(ar, "Detail", .{ .string = detail_stale });
    try saveTask(d, a, t, "");
}

// -- startup ---------------------------------------------------------------

/// After a restart, a task can wait on a run that ended while the daemon was
/// down (store.reconcileOrphanedRunsOnStartup marks such runs interrupted).
/// This advances each such task once, as Go interruptRunTx does.
pub fn reconcileOnStartup(d: *Daemon) void {
    const a = d.allocator;
    d.actor_mu.lockUncancelable(gio());
    defer d.actor_mu.unlock(gio());
    const rows = d.store.queryRawJsonArray(
        \\SELECT json_object('s',json_extract(CAST(data AS TEXT),'$.State'),
        \\ 'w',json_extract(CAST(data AS TEXT),'$.WorkerRunID'),
        \\ 'c',json_extract(CAST(data AS TEXT),'$.CheckRunID'),
        \\ 'r',json_extract(CAST(data AS TEXT),'$.ReviewRunID'))
        \\ FROM tasks WHERE json_extract(CAST(data AS TEXT),'$.State') IN ('implementing','verifying','reviewing')
    , &.{}) catch return;
    defer d.store.allocator.free(rows);
    const p = std.json.parseFromSlice(std.json.Value, a, rows, .{}) catch return;
    defer p.deinit();
    if (p.value != .array) return;
    for (p.value.array.items) |row| {
        if (row != .object) continue;
        const state = str(row.object, "s");
        const run_id = str(row.object, if (eql(state, "implementing")) "w" else if (eql(state, "verifying")) "c" else "r");
        advanceLocked(d, a, run_id) catch |e| std.log.warn("task reconcile for run {s} failed: {s}", .{ run_id, @errorName(e) });
    }
}

// -- advance (Go advanceTask) ------------------------------------------------

/// A run released its thread lease. When it is the worker turn, the check run
/// or the review run of a task, the task advances. Caller holds actor_mu.
pub fn onRunEndedLocked(d: *Daemon, run_id: []const u8) void {
    advanceLocked(d, d.allocator, run_id) catch |e| std.log.warn("task advance for run {s} failed: {s}", .{ run_id, @errorName(e) });
}

fn isTerminal(state: []const u8) bool {
    for ([_][]const u8{ "completed", "failed", "cancelled", "interrupted", "needs_reconcile" }) |s| if (eql(state, s)) return true;
    return false;
}

pub fn advanceLocked(d: *Daemon, a: Allocator, run_id: []const u8) !void {
    if (run_id.len == 0) return;
    const row = (try queryFirst(a, d,
        \\SELECT data FROM tasks WHERE json_extract(CAST(data AS TEXT),'$.WorkerRunID')=?1
        \\ OR json_extract(CAST(data AS TEXT),'$.CheckRunID')=?1 OR json_extract(CAST(data AS TEXT),'$.ReviewRunID')=?1 LIMIT 1
    , run_id)) orelse return;
    defer row.deinit();
    const ar = row.arena.allocator();
    const t = first(row);
    const r = (try loadRun(ar, d, run_id)) orelse return;
    const state = str(r, "State");
    if (!isTerminal(state)) return;

    const is_worker = eql(run_id, str(t.*, "WorkerRunID"));
    const is_check = eql(run_id, str(t.*, "CheckRunID"));
    const artifact = str(r, "ArtifactID");
    var claim_run: []const u8 = "";
    try putStr(t, ar, "Detail", str(r, "Detail"));
    if (eql(state, "needs_reconcile")) {
        try t.put(ar, "State", .{ .string = "needs_reconcile" });
    } else if (eql(state, "cancelled") or eql(state, "interrupted")) {
        try t.put(ar, "State", .{ .string = "cancelled" });
    } else if (!eql(state, "completed") or (!is_worker and artifact.len == 0)) {
        try t.put(ar, "State", .{ .string = "blocked" });
        if (str(t.*, "Detail").len == 0) try t.put(ar, "Detail", .{ .string = detail_no_evidence });
    } else if (is_worker) {
        try t.put(ar, "State", .{ .string = "verifying" });
        try t.put(ar, "Detail", .{ .string = "" });
        const check_id = startCheckLocked(d, ar, t.*) catch |e| {
            try t.put(ar, "State", .{ .string = "blocked" });
            try putStr(t, ar, "Detail", try std.fmt.allocPrint(ar, "Could not start the verification run: {s}", .{@errorName(e)}));
            return saveTask(d, a, t, run_id);
        };
        try putStr(t, ar, "CheckRunID", &check_id);
    } else if (is_check) {
        try putStr(t, ar, "SnapshotID", str(r, "SnapshotID"));
        try putStr(t, ar, "EvidenceID", artifact);
        if (str(t.*, "ReviewerThreadID").len == 0) {
            try readyLocked(d, a, ar, t);
        } else {
            const review_id = startReviewLocked(d, ar, t.*) catch |e| {
                try t.put(ar, "State", .{ .string = "blocked" });
                try putStr(t, ar, "Detail", try std.fmt.allocPrint(ar, "Verification passed, review unavailable: {s}", .{reviewErrorText(e)}));
                return saveTask(d, a, t, run_id);
            };
            try putStr(t, ar, "ReviewRunID", &review_id);
            try t.put(ar, "State", .{ .string = "reviewing" });
        }
    } else {
        claim_run = try applyReviewLocked(d, a, ar, t, run_id, artifact);
    }
    try saveTask(d, a, t, run_id);
    if (claim_run.len > 0) try claimLocked(d, a, claim_run);
}

fn reviewErrorText(e: anyerror) []const u8 {
    return switch (e) {
        error.ReviewEvidenceTooLarge => "frozen review evidence exceeds 100 KiB",
        else => @errorName(e),
    };
}

/// Go applyReview. Result: the revision run ID when a revision turn started
/// at once (the caller claims it after the queued state is saved), else "".
fn applyReviewLocked(d: *Daemon, a: Allocator, ar: Allocator, t: *ObjectMap, run_id: []const u8, artifact_id: []const u8) ![]const u8 {
    const body = try artifactBody(ar, d, artifact_id);
    const rv = try std.json.parseFromSliceLeaky(std.json.Value, ar, body, .{});
    if (rv != .object) return error.InvalidArtifact;
    var review = rv.object;
    if (!eql(str(review, "TaskID"), str(t.*, "ID")) or int(review, "Attempt") != int(t.*, "Attempt") or
        !eql(str(review, "SnapshotID"), str(t.*, "SnapshotID")) or !eql(str(review, "EvidenceID"), str(t.*, "EvidenceID")))
    {
        try t.put(ar, "State", .{ .string = "blocked" });
        try t.put(ar, "Detail", .{ .string = detail_review_mismatch });
        return "";
    }
    try putStr(&review, ar, "ArtifactID", artifact_id);
    const review_id = str(review, "ID");
    const review_json = try std.json.Stringify.valueAlloc(ar, std.json.Value{ .object = review }, .{});
    try d.store.insertReview(review_id, str(t.*, "ID"), run_id, int(t.*, "Attempt"), review_json);
    try putStr(t, ar, "ReviewID", review_id);

    const verdict = if (review.get("Verdict")) |v| (if (v == .object) v.object else ObjectMap.empty) else ObjectMap.empty;
    const decision = str(verdict, "decision");
    if (eql(decision, "accepted")) {
        try readyLocked(d, a, ar, t);
        return "";
    }
    if (eql(decision, "blocked")) {
        try t.put(ar, "State", .{ .string = "blocked" });
        try t.put(ar, "Detail", .{ .string = detail_review_blocked });
        return "";
    }
    if (!eql(decision, "revision_requested")) return error.InvalidArtifact;

    const findings = try std.json.Stringify.valueAlloc(ar, verdict.get("findings") orelse std.json.Value{ .array = std.json.Array.init(ar) }, .{});
    const hash = workspace.sha256Hex(findings);
    const created = isoSeconds(str(t.*, "CreatedAt")) orelse nowSeconds();
    if (int(t.*, "Attempt") >= max_revision_attempt or eql(&hash, str(t.*, "ReviewSignature")) or nowSeconds() - created > revision_window_s) {
        try t.put(ar, "State", .{ .string = "blocked" });
        try t.put(ar, "Detail", .{ .string = detail_revision_limit });
        return "";
    }
    const input = try std.mem.concat(ar, u8, &.{ revision_prompt_head, findings });
    const repair = try sendTurnLocked(d, ar, str(t.*, "WorkerThreadID"), input);
    try t.put(ar, "Attempt", .{ .integer = int(t.*, "Attempt") + 1 });
    try putStr(t, ar, "ReviewSignature", &hash);
    try putStr(t, ar, "WorkerRunID", repair.id);
    inline for (.{ "CheckRunID", "ReviewRunID", "SnapshotID", "EvidenceID" }) |k| try t.put(ar, k, .{ .string = "" });
    try t.put(ar, "State", .{ .string = "queued" });
    try t.put(ar, "Detail", .{ .string = detail_revision_queued });
    return if (eql(repair.state, "running")) repair.id else "";
}

/// Go readyTask: the task is ready, the source session gets the result and,
/// with WakeSource, a turn that continues the work.
fn readyLocked(d: *Daemon, a: Allocator, ar: Allocator, t: *ObjectMap) !void {
    try t.put(ar, "State", .{ .string = "ready" });
    try t.put(ar, "Detail", .{ .string = "" });
    const quoted = try std.json.Stringify.valueAlloc(ar, str(t.*, "Title"), .{});
    var text = try std.fmt.allocPrint(ar, "Verification passed for {s}. Worktree session {s}. Snapshot {s}. Evidence {s}.", .{
        quoted, str(t.*, "WorkerThreadID"), str(t.*, "SnapshotID"), str(t.*, "EvidenceID"),
    });
    if (str(t.*, "ReviewID").len > 0) text = try std.fmt.allocPrint(ar, "{s} Claude review {s} accepted this snapshot.", .{ text, str(t.*, "ReviewID") });
    try mailboxLocked(d, a, t.*, str(t.*, "WorkerThreadID"), str(t.*, "SourceThreadID"), "task_result", text);
    if (!flag(t.*, "WakeSource")) return;
    var wake = try std.mem.concat(ar, u8, &.{ wake_prompt_head, str(t.*, "ID"), "\n", text });
    if (str(t.*, "Contract").len > 0) wake = try std.mem.concat(ar, u8, &.{ wake, "\n\nFrozen contract (revision 1):\n", str(t.*, "Contract") });
    if (sendTurnLocked(d, ar, str(t.*, "SourceThreadID"), wake)) |_| {} else |_| {
        try t.put(ar, "Detail", .{ .string = detail_wake_failed });
    }
}

// -- check and review runs ---------------------------------------------------

const RunKind = enum { check, review };

const JobSpec = struct {
    kind: RunKind,
    thread_id: []const u8,
    task_id: []const u8,
    input: []const u8,
    workspace_token: []const u8 = "",
    /// Working directory of the process.
    cwd: []const u8,
    /// Check: base commit of the worker worktree (cwd).
    base_commit: []const u8 = "",
    // Review only.
    model: []const u8 = "",
    provider_id: []const u8 = "",
    worker_worktree: []const u8 = "",
    worker_base: []const u8 = "",
    worker_thread: []const u8 = "",
    worker_token: []const u8 = "",
    snapshot_id: []const u8 = "",
    evidence_id: []const u8 = "",
    frozen_snapshot: []const u8 = "",
    attempt: i64 = 0,
    /// A queued run that starts now (run.check): its run ID and CreatedAt.
    /// Empty: a new run.
    run_id: []const u8 = "",
    created_at: []const u8 = "",
};

const Job = struct {
    arena: std.heap.ArenaAllocator,
    spec: JobSpec,
    run_id: [24]u8,
    writer_id: [16]u8,
    epoch: u64,
};

fn startCheckLocked(d: *Daemon, ar: Allocator, t: ObjectMap) ![24]u8 {
    const worker = try loadThread(ar, d, str(t, "WorkerThreadID"));
    return startJobLocked(d, try checkSpec(worker, str(t, "Check"), str(t, "ID")));
}

/// The largest run.check command (Go MaxInput).
const max_check_input: usize = 32 << 10;

/// Go "run.check" (internal/app/mutations.go): runs a verification command in
/// the worktree of a session. It is the same check run as the task check, but
/// without a task. A task session refuses it: its worktree is reserved for the
/// worker and the task check. A busy session queues it, and
/// startQueuedCheckLocked starts it when the session is free. Result: the run
/// row, allocated with `a`. Caller holds actor_mu.
pub fn runCheckLocked(d: *Daemon, a: Allocator, thread_id: []const u8, command: []const u8) ![]u8 {
    if (thread_id.len == 0 or command.len > max_check_input or std.mem.trim(u8, command, " \t\r\n").len == 0) return error.InvalidParams;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const t = try loadThread(arena.allocator(), d, thread_id);
    const spec = try checkSpec(t, command, "");
    if (try d.advanceThreadQueueLocked(thread_id) == .busy) return queueCheckLocked(d, a, thread_id, command, spec.workspace_token);
    const run_id = try startJobLocked(d, spec);
    const raw = (try d.store.getRunJsonAlloc(&run_id)) orelse return error.NotFound;
    defer d.store.allocator.free(raw);
    return a.dupe(u8, raw);
}

/// The queue owns the failure transition and timeline entry if the check cannot start.
pub fn startQueuedCheckLocked(d: *Daemon, thread_id: []const u8, run_id: []const u8, command: []const u8, created_at: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(d.allocator);
    defer arena.deinit();
    const t = try loadThread(arena.allocator(), d, thread_id);
    var spec = try checkSpec(t, command, "");
    spec.run_id = run_id;
    spec.created_at = created_at;
    _ = try startJobLocked(d, spec);
}

/// A task owns its worker's checks. Both task and session checks may activate
/// a parked workspace from its binding when the job takes its writer lease.
fn checkSpec(t: ObjectMap, command: []const u8, task_id: []const u8) !JobSpec {
    if (!eql(str(t, "TaskID"), task_id)) return error.Conflict;
    const path = str(t, "Worktree");
    const token = str(t, "WorkspaceToken");
    if (eql(str(t, "WorkspaceMode"), "agenticfs")) {
        if (token.len != 64) return error.StaleWorkspaceBinding;
    } else if (path.len == 0) return error.WorkspaceNotFound;
    return .{
        .kind = .check,
        .thread_id = str(t, "ID"),
        .task_id = task_id,
        .input = command,
        .cwd = path,
        .workspace_token = token,
        .base_commit = str(t, "BaseCommit"),
    };
}

test "checks require the owning task and a bound workspace or native directory" {
    const t = std.testing;
    const token: [64]u8 = @splat('a');
    var thread: ObjectMap = .empty;
    defer thread.deinit(t.allocator);
    try t.expectError(error.WorkspaceNotFound, checkSpec(thread, "verify", ""));
    try thread.put(t.allocator, "WorkspaceMode", .{ .string = "agenticfs" });
    try t.expectError(error.StaleWorkspaceBinding, checkSpec(thread, "verify", ""));
    try thread.put(t.allocator, "WorkspaceToken", .{ .string = &token });
    const session = try checkSpec(thread, "verify", "");
    try t.expectEqualStrings(&token, session.workspace_token);
    try thread.put(t.allocator, "TaskID", .{ .string = "task" });
    try t.expectError(error.Conflict, checkSpec(thread, "verify", ""));
    try t.expectError(error.Conflict, checkSpec(thread, "verify", "other"));
    const owned = try checkSpec(thread, "verify", "task");
    try t.expectEqualStrings("task", owned.task_id);
    try t.expectEqualStrings(&token, owned.workspace_token);
    try t.expectEqualStrings("", owned.cwd);
}

/// Writes a queued check run (Go store enqueue with Kind "check").
fn queueCheckLocked(d: *Daemon, a: Allocator, thread_id: []const u8, command: []const u8, token: []const u8) ![]u8 {
    const run_id = randomHex(12);
    var now_buf: [32]u8 = undefined;
    const now = isoNow(&now_buf);
    var rb: RawBuilder = .{};
    defer rb.deinit(d.allocator);
    const da = d.allocator;
    var f = true;
    try rb.beginObject(da);
    try rb.fieldString(da, &f, "ID", &run_id);
    try rb.fieldString(da, &f, "ThreadID", thread_id);
    try rb.fieldString(da, &f, "Kind", "check");
    if (token.len > 0) try rb.fieldString(da, &f, "WorkspaceToken", token);
    try rb.fieldString(da, &f, "Input", command);
    try rb.fieldString(da, &f, "State", "queued");
    try rb.fieldInt(da, &f, "Epoch", 0);
    try rb.fieldString(da, &f, "CreatedAt", now);
    try rb.endObject(da);
    try d.store.upsertRun(&run_id, thread_id, "queued", d.store.nextRunOrdinal(thread_id), rb.bytes(), rb.bytes());
    const ev = try d.store.emitEvent("RunQueued", "host", thread_id, &run_id, 0, null);
    d.event_cv.broadcast(gio());
    d.broadcastDelta(ev, .{ .runs = true, .threads = true }, thread_id, .run_upsert, rb.bytes());
    return a.dupe(u8, rb.bytes());
}

fn startReviewLocked(d: *Daemon, ar: Allocator, t: ObjectMap) ![24]u8 {
    const prompt = try reviewPromptAlloc(ar, d, t);
    const reviewer = try loadThread(ar, d, str(t, "ReviewerThreadID"));
    const worker = try loadThread(ar, d, str(t, "WorkerThreadID"));
    const frozen = try artifactBody(ar, d, str(t, "SnapshotID"));
    return startJobLocked(d, .{
        .kind = .review,
        .thread_id = str(reviewer, "ID"),
        .task_id = str(t, "ID"),
        .input = prompt,
        .cwd = str(reviewer, "Worktree"),
        .model = str(reviewer, "Model"),
        .provider_id = str(reviewer, "ProviderID"),
        .worker_worktree = str(worker, "Worktree"),
        .worker_base = str(worker, "BaseCommit"),
        .worker_thread = str(worker, "ID"),
        .worker_token = str(worker, "WorkspaceToken"),
        .snapshot_id = str(t, "SnapshotID"),
        .evidence_id = str(t, "EvidenceID"),
        .frozen_snapshot = frozen,
        .attempt = int(t, "Attempt"),
    });
}

/// Go reviewPrompt: the frozen evidence packet for the reviewer.
fn reviewPromptAlloc(ar: Allocator, d: *Daemon, t: ObjectMap) ![]const u8 {
    const evidence_id = str(t, "EvidenceID");
    const body = try artifactBody(ar, d, evidence_id);
    const ev = try std.json.parseFromSliceLeaky(std.json.Value, ar, body, .{});
    if (ev != .object) return error.InvalidArtifact;
    var rb: RawBuilder = .{};
    var f = true;
    try rb.beginObject(ar);
    try rb.fieldString(ar, &f, "Requirements", str(t, "Request"));
    try rb.fieldString(ar, &f, "Contract", str(t, "Contract"));
    try rb.fieldString(ar, &f, "ContractSHA256", str(t, "ContractDigest"));
    try rb.fieldString(ar, &f, "SnapshotID", str(t, "SnapshotID"));
    try rb.fieldString(ar, &f, "EvidenceID", evidence_id);
    try rb.fieldKey(ar, &f, "Verification");
    var vf = true;
    try rb.beginObject(ar);
    try rb.fieldString(ar, &vf, "Command", str(ev.object, "Command"));
    try rb.fieldString(ar, &vf, "BaselineDigest", str(ev.object, "BaselineDigest"));
    try rb.fieldString(ar, &vf, "FinalDigest", str(ev.object, "FinalDigest"));
    try rb.fieldInt(ar, &vf, "ExitCode", int(ev.object, "ExitCode"));
    try rb.fieldBool(ar, &vf, "Passed", flag(ev.object, "Passed"));
    try rb.fieldString(ar, &vf, "Output", try safeText(ar, str(ev.object, "Output"), review_output_chars));
    try rb.fieldRaw(ar, &vf, "Snapshot", try std.json.Stringify.valueAlloc(ar, ev.object.get("Snapshot") orelse .null, .{}));
    try rb.endObject(ar);
    try rb.endObject(ar);
    if (rb.bytes().len > max_review_packet) return error.ReviewEvidenceTooLarge;
    return std.mem.concat(ar, u8, &.{ review_prompt_head, rb.bytes() });
}

fn inputTitle(kind: RunKind) []const u8 {
    return switch (kind) {
        .check => "Verification command",
        .review => "Review evidence",
    };
}

fn dupeSpec(ar: Allocator, s: JobSpec) !JobSpec {
    var out = s;
    const info = @typeInfo(JobSpec).@"struct";
    inline for (info.field_names, info.field_types) |name, T| {
        if (T == []const u8) @field(out, name) = try ar.dupe(u8, @field(s, name));
    }
    return out;
}

fn dropLeaseLocked(d: *Daemon, thread_id: []const u8) void {
    if (d.thread_leases.fetchRemove(thread_id)) |kv| {
        d.allocator.free(kv.key);
        var v = kv.value;
        v.deinit(d.allocator);
    }
}

/// Starts a check or review run in thread spec.thread_id: a thread lease, a
/// run row, the input entry and a worker thread. Caller holds actor_mu.
fn startJobLocked(d: *Daemon, spec: JobSpec) ![24]u8 {
    try d.pty.requireDirectory(spec.cwd);
    const a = d.allocator;
    if (d.thread_leases.contains(spec.thread_id)) return error.ThreadRunning;
    if (d.store.getActiveRunJsonForThreadAlloc(spec.thread_id) catch null) |raw| {
        a.free(raw);
        return error.ThreadRunning;
    }
    const job = try a.create(Job);
    job.arena = .init(a);
    var job_owned = true;
    defer if (job_owned) {
        job.arena.deinit();
        a.destroy(job);
    };
    const ar = job.arena.allocator();
    job.spec = try dupeSpec(ar, spec);
    if (spec.run_id.len == 0) {
        job.run_id = randomHex(12);
    } else {
        if (spec.run_id.len != job.run_id.len) return error.InvalidParams;
        @memcpy(&job.run_id, spec.run_id);
    }
    job.writer_id = randomHex(8);
    d.writer_epoch_seq += 1;
    job.epoch = d.writer_epoch_seq;
    const run_id: []const u8 = &job.run_id;

    var now_buf: [32]u8 = undefined;
    const now = isoNow(&now_buf);
    var rb: RawBuilder = .{};
    defer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    try rb.fieldString(a, &f, "ID", run_id);
    try rb.fieldString(a, &f, "ThreadID", spec.thread_id);
    try rb.fieldString(a, &f, "Kind", @tagName(spec.kind));
    try rb.fieldString(a, &f, "Input", spec.input);
    try rb.fieldString(a, &f, "TaskID", spec.task_id);
    try rb.fieldString(a, &f, "WriterID", &job.writer_id);
    try rb.fieldString(a, &f, "State", "running");
    try rb.fieldInt(a, &f, "Epoch", @as(i64, @intCast(job.epoch)));
    try rb.fieldString(a, &f, "CreatedAt", if (spec.created_at.len > 0) spec.created_at else now);
    try rb.fieldString(a, &f, "StartedAt", now);
    try rb.endObject(a);
    try d.store.upsertRun(run_id, spec.thread_id, "running", d.store.nextRunOrdinal(spec.thread_id), rb.bytes(), rb.bytes());
    // A run that cannot start must not keep the session busy.
    errdefer if (std.mem.replaceOwned(u8, a, rb.bytes(), "\"State\":\"running\"", "\"State\":\"failed\"")) |failed_json| {
        d.store.updateRunJson(run_id, "failed", failed_json) catch {};
        a.free(failed_json);
    } else |_| {};

    {
        const key = try a.dupe(u8, spec.thread_id);
        errdefer a.free(key);
        var lease: ThreadLease = .{ .run_id = try a.dupe(u8, run_id), .writer_id = &.{}, .epoch = job.epoch, .has_live_worker = true };
        errdefer lease.deinit(a);
        lease.workspace_path = @import("../agenticfs/path.zig").leaseKey(spec.cwd);
        if (spec.workspace_token.len == 64) lease.workspace_binding = spec.workspace_token[0..64].*;
        lease.writer_id = try a.dupe(u8, &job.writer_id);
        try d.thread_leases.put(a, key, lease);
    }
    errdefer dropLeaseLocked(d, spec.thread_id);

    var eid_buf: [48]u8 = undefined;
    const eid = std.fmt.bufPrint(&eid_buf, "{s}-input", .{run_id}) catch unreachable;
    try saveEntryLocked(d, a, .{ .id = eid, .thread_id = spec.thread_id, .run_id = run_id, .kind = "input", .title = inputTitle(spec.kind), .text = spec.input, .status = "completed" }, "EntryUpdated", @intCast(job.epoch));
    const ev = try d.store.emitEvent("RunStarted", "host", spec.thread_id, run_id, @intCast(job.epoch), null);
    d.event_cv.broadcast(gio());
    d.broadcastDelta(ev, .{ .runs = true, .threads = true }, spec.thread_id, .run_upsert, rb.bytes());

    _ = d.active_runs.fetchAdd(1, .acq_rel);
    const th = std.Thread.spawn(shared.worker_thread, jobMain, .{ d, job }) catch |e| {
        _ = d.active_runs.fetchSub(1, .acq_rel);
        return e;
    };
    th.detach();
    job_owned = false;
    return job.run_id;
}

const Outcome = struct {
    state: []const u8,
    detail: []const u8,
    /// Kind and body of the run artifact ("verification" or "review").
    artifact_kind: []const u8 = "",
    artifact: []const u8 = "",
    /// Check: the snapshot body that the check verified.
    snapshot: []const u8 = "",
    /// Check: command output. Review: the verdict JSON. Both go to the timeline.
    output: []const u8 = "",
    /// Review: the Claude session to resume next time.
    session_id: []const u8 = "",
};

fn failed(ar: Allocator, comptime fmt: []const u8, args: anytype) Outcome {
    return .{ .state = "failed", .detail = std.fmt.allocPrint(ar, fmt, args) catch "The run failed." };
}

fn jobMain(d: *Daemon, job: *Job) void {
    const a = d.allocator;
    defer {
        job.arena.deinit();
        a.destroy(job);
        _ = d.active_runs.fetchSub(1, .acq_rel);
    }
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const out: Outcome = if (d.isRunCancelled(&job.run_id))
        .{ .state = "cancelled", .detail = "The run was cancelled before it started." }
    else switch (job.spec.kind) {
        .check => runCheck(ar, d, job),
        .review => runReview(ar, d, job),
    };
    {
        const io = gio();
        d.actor_mu.lockUncancelable(io);
        defer d.actor_mu.unlock(io);
        if (d.isCurrentWriterLocked(job.spec.thread_id, &job.run_id, job.epoch)) {
            finishJobLocked(d, ar, job, out) catch |e| std.log.warn("task run {s} could not be saved: {s}", .{ &job.run_id, @errorName(e) });
        }
    }
    d.finishThreadLeaseAndDrain(job.spec.thread_id, &job.run_id, job.epoch);
}

fn insertArtifactLocked(d: *Daemon, ar: Allocator, run_id: []const u8, kind: []const u8, content: []const u8, now: []const u8) ![]const u8 {
    const id = try ar.dupe(u8, &randomHex(12));
    const digest = workspace.sha256Hex(content);
    var rb: RawBuilder = .{};
    var f = true;
    try rb.beginObject(ar);
    try rb.fieldString(ar, &f, "ID", id);
    try rb.fieldString(ar, &f, "RunID", run_id);
    try rb.fieldString(ar, &f, "Kind", kind);
    try rb.fieldString(ar, &f, "Digest", &digest);
    try rb.fieldInt(ar, &f, "Size", @as(i64, @intCast(content.len)));
    try rb.fieldString(ar, &f, "Content", content);
    try rb.fieldString(ar, &f, "CreatedAt", now);
    try rb.endObject(ar);
    try d.store.insertArtifact(id, run_id, rb.bytes());
    return id;
}

/// Writes the end of a check or review run: artifacts, the run row, the
/// output and result entries and RunFinished. Caller holds actor_mu.
fn finishJobLocked(d: *Daemon, ar: Allocator, job: *Job, out_in: Outcome) !void {
    var out = out_in;
    const run_id: []const u8 = &job.run_id;
    const thread_id = job.spec.thread_id;
    const epoch: i64 = @intCast(job.epoch);
    if (d.isRunCancelled(run_id) and !eql(out.state, "cancelled")) {
        out = .{ .state = "cancelled", .detail = "The run was cancelled." };
    }
    var now_buf: [32]u8 = undefined;
    const now = isoNow(&now_buf);
    var snapshot_id: []const u8 = "";
    var artifact_id: []const u8 = "";
    if (out.snapshot.len > 0) snapshot_id = try insertArtifactLocked(d, ar, run_id, "snapshot", out.snapshot, now);
    // A review body keeps ArtifactID empty: the ID exists only after the
    // insert. The review row gets it in applyReviewLocked (Go Review.ArtifactID).
    if (out.artifact.len > 0) artifact_id = try insertArtifactLocked(d, ar, run_id, out.artifact_kind, out.artifact, now);

    var r = (try loadRun(ar, d, run_id)) orelse return error.NotFound;
    try putStr(&r, ar, "State", out.state);
    try putStr(&r, ar, "Detail", out.detail);
    try putStr(&r, ar, "FinishedAt", now);
    if (artifact_id.len > 0) try putStr(&r, ar, "ArtifactID", artifact_id);
    if (snapshot_id.len > 0) try putStr(&r, ar, "SnapshotID", snapshot_id);
    const run_json = try std.json.Stringify.valueAlloc(ar, std.json.Value{ .object = r }, .{});
    try d.store.updateRunJson(run_id, out.state, run_json);

    if (out.output.len > 0) {
        const check = job.spec.kind == .check;
        const id = try std.fmt.allocPrint(ar, "{s}-{s}", .{ run_id, if (check) "verification" else "verdict" });
        try saveEntryLocked(d, ar, .{
            .id = id,
            .thread_id = thread_id,
            .run_id = run_id,
            .kind = if (check) "tool" else "assistant",
            .title = if (check) "Verification output" else "",
            .text = out.output,
            .status = if (check) out.state else "completed",
        }, "EntryUpdated", epoch);
    }
    const rid = try std.fmt.allocPrint(ar, "{s}-result", .{run_id});
    try saveEntryLocked(d, ar, .{ .id = rid, .thread_id = thread_id, .run_id = run_id, .kind = "result", .text = out.detail, .status = out.state }, "EntryUpdated", epoch);
    if (out.session_id.len > 0) d.updateThreadProviderIdLocked(thread_id, if (job.spec.kind == .review) "claude" else "", out.session_id, now);

    const ev = try d.store.emitEvent("RunFinished", "host", thread_id, run_id, epoch, null);
    d.event_cv.broadcast(gio());
    d.broadcastDelta(ev, .{ .runs = true, .threads = true }, thread_id, .run_upsert, run_json);
}

// -- processes ---------------------------------------------------------------

const ProcResult = struct {
    exit_code: i32,
    cancelled: bool,
    timed_out: bool,
    stdout: []const u8,
    stderr: []const u8,
};

/// Runs one child process of run_id. run.cancel stops it through the
/// registered pid. Output buffers come from ar.
fn runProcess(ar: Allocator, d: *Daemon, run_id: []const u8, argv: []const []const u8, cwd: []const u8, stdin: []const u8, env: *const std.process.Environ.Map, timeout_ms: i64) !ProcResult {
    const a = d.allocator;
    const io = workspace.sharedProcIo();
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = if (cwd.len > 0) .{ .path = cwd } else .inherit,
        .environ_map = env,
        .stdin = if (stdin.len > 0) .pipe else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = thread_lock.child_pgid,
        .create_no_window = true,
    });
    var reaped = false;
    defer if (!reaped) child.kill(io);
    const pid = child.id;
    if (pid) |id| d.registerActivePid(run_id, id);
    defer d.unregisterActivePid(run_id);
    // run.cancel before the pid was known: stop the process now.
    if (d.isRunCancelled(run_id)) if (pid) |id| thread_lock.terminateChild(id, true);

    if (child.stdin) |f| {
        f.writeStreamingAll(io, stdin) catch {};
        f.close(io);
        child.stdin = null;
    }

    var mr_buf: std.Io.File.MultiReader.Buffer(2) = undefined;
    var mr: std.Io.File.MultiReader = undefined;
    mr.init(a, io, mr_buf.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer mr.deinit();

    const deadline = (std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(@max(timeout_ms, 1)), .clock = .awake } }).toDeadline(io);
    var timed_out = false;
    var too_long = false;
    while (mr.fill(256, deadline)) |_| {
        if (mr.reader(0).buffered().len > process_output_limit or mr.reader(1).buffered().len > process_output_limit) {
            too_long = true;
            break;
        }
    } else |err| switch (err) {
        error.EndOfStream => {},
        error.Timeout => timed_out = true,
        else => |e| return e,
    }

    var exit_code: i32 = -1;
    if (timed_out or too_long) {
        child.kill(io);
    } else {
        const term = try child.wait(io);
        exit_code = switch (term) {
            .exited => |c| c,
            else => -1,
        };
    }
    reaped = true;
    const cancelled = d.isRunCancelled(run_id);
    if (cancelled) if (pid) |id| thread_lock.killCancelledGroup(id);

    const out_raw = try mr.toOwnedSlice(0);
    defer a.free(out_raw);
    const err_raw = try mr.toOwnedSlice(1);
    defer a.free(err_raw);
    return .{
        .exit_code = exit_code,
        .cancelled = cancelled,
        .timed_out = timed_out,
        .stdout = try ar.dupe(u8, out_raw),
        .stderr = try ar.dupe(u8, err_raw),
    };
}

/// Go App.check: capture the worker snapshot, run the verification command in
/// the worktree, and capture the snapshot again. The check passes when the
/// command exits with 0 and the snapshot did not change.
fn runCheck(ar: Allocator, d: *Daemon, job: *Job) Outcome {
    var spec = job.spec;
    const managed = if (spec.workspace_token.len > 0) @import("agentic.zig").checkDirectory(d, ar, spec.thread_id, &job.run_id, spec.workspace_token) catch |err|
        return failed(ar, "Could not activate the workspace for verification ({s}).", .{@errorName(err)}) else null;
    if (managed) |info| {
        spec.cwd = info.Worktree;
        spec.workspace_token = info.WorkspaceToken;
    }
    if (!d.pty.bindings.current(spec.thread_id, spec.workspace_token))
        return failed(ar, "The workspace changed before verification.", .{});
    const before = task_rpc.captureForThread(ar, d, spec.thread_id, spec.workspace_token, spec.cwd, spec.base_commit, null) catch |e|
        return failed(ar, "Could not capture the workspace before verification: {s}", .{@errorName(e)});
    const before_json = task_rpc.snapshotJsonAlloc(ar, before, spec.base_commit) catch |e|
        return failed(ar, "Could not capture the workspace before verification: {s}", .{@errorName(e)});

    const argv = dag_engine.shellArgv(ar, spec.input) catch |e| return failed(ar, "Could not start the verification command: {s}", .{@errorName(e)});
    var env = workspace.processEnviron().createMap(d.allocator) catch |e| return failed(ar, "Could not start the verification command: {s}", .{@errorName(e)});
    defer env.deinit();
    if (managed) |info| {
        @import("../agenticfs/git.zig").stripOverrides(&env);
        env.put("KEPHAL_WORKSPACE_BINDING", info.WorkspaceToken) catch return failed(ar, "Cannot set the workspace environment.", .{});
        if (info.BuildCache.len > 0) env.put("KEPHAL_BUILD_CACHE", info.BuildCache) catch return failed(ar, "Cannot set the build cache.", .{});
    }
    const res = runProcess(ar, d, &job.run_id, argv, spec.cwd, "", &env, check_timeout_ms) catch |e|
        return failed(ar, "Could not start the verification command: {s}", .{@errorName(e)});
    const joined = std.mem.concat(ar, u8, &.{ res.stdout, res.stderr }) catch "";
    const output = validUtf8(ar, if (joined.len > check_output_tail) joined[joined.len - check_output_tail ..] else joined);
    if (res.cancelled) return .{ .state = "cancelled", .detail = "The verification process was stopped.", .snapshot = before_json, .output = output };

    const after = task_rpc.captureForThread(ar, d, spec.thread_id, spec.workspace_token, spec.cwd, spec.base_commit, null) catch |e|
        return failed(ar, "Could not capture the workspace after verification: {s}", .{@errorName(e)});
    const after_json = task_rpc.snapshotJsonAlloc(ar, after, spec.base_commit) catch |e|
        return failed(ar, "Could not capture the workspace after verification: {s}", .{@errorName(e)});
    const baseline = workspace.sha256Hex(before_json);
    const final = workspace.sha256Hex(after_json);
    const passed = res.exit_code == 0 and eql(&baseline, &final) and d.pty.bindings.current(spec.thread_id, spec.workspace_token);

    var rb: RawBuilder = .{};
    var f = true;
    const evidence = blk: {
        rb.beginObject(ar) catch break :blk "";
        rb.fieldString(ar, &f, "Command", spec.input) catch break :blk "";
        if (managed != null) rb.fieldString(ar, &f, "WorkspaceToken", spec.workspace_token) catch break :blk "";
        rb.fieldString(ar, &f, "BaselineDigest", &baseline) catch break :blk "";
        rb.fieldString(ar, &f, "FinalDigest", &final) catch break :blk "";
        rb.fieldInt(ar, &f, "ExitCode", res.exit_code) catch break :blk "";
        rb.fieldBool(ar, &f, "Passed", passed) catch break :blk "";
        rb.fieldString(ar, &f, "Output", output) catch break :blk "";
        rb.fieldRaw(ar, &f, "Snapshot", after_json) catch break :blk "";
        rb.endObject(ar) catch break :blk "";
        break :blk rb.bytes();
    };
    if (evidence.len == 0) return failed(ar, "Could not record the verification evidence.", .{});
    var out: Outcome = .{
        .state = "completed",
        .detail = "Verification passed against this snapshot.",
        .artifact_kind = "verification",
        .artifact = evidence,
        .snapshot = before_json,
        .output = output,
    };
    if (!passed) {
        out.state = "failed";
        out.detail = if (res.timed_out)
            std.fmt.allocPrint(ar, "Verification timed out after {d} s.", .{@divTrunc(check_timeout_ms, 1000)}) catch "Verification timed out."
        else if (res.exit_code == 0)
            "The verification command changed the snapshot. Rerun against the final changes."
        else
            std.fmt.allocPrint(ar, "Verification exited with code {d}.", .{res.exit_code}) catch "Verification failed.";
    }
    return out;
}

const Finding = struct { file: []const u8, line: i64, issue: []const u8 };

fn findingLess(_: void, x: Finding, y: Finding) bool {
    switch (std.mem.order(u8, x.file, y.file)) {
        .lt => return true,
        .gt => return false,
        .eq => {},
    }
    if (x.line != y.line) return x.line < y.line;
    return std.mem.order(u8, x.issue, y.issue) == .lt;
}

/// Go finalizeReview checks of the structured verdict. Result: the verdict
/// JSON with sorted findings, or an error text in err_text.
fn verdictJson(ar: Allocator, structured: ?std.json.Value, err_text: *[]const u8) ?[]const u8 {
    const invalid = "Claude did not return a valid structured review";
    const v = structured orelse {
        err_text.* = invalid;
        return null;
    };
    if (v != .object) {
        err_text.* = invalid;
        return null;
    }
    const decision = str(v.object, "decision");
    const raw_findings = v.object.get("findings") orelse std.json.Value{ .array = std.json.Array.init(ar) };
    if (raw_findings != .array or raw_findings.array.items.len > max_findings) {
        err_text.* = invalid;
        return null;
    }
    if (eql(decision, "revision_requested")) {
        if (raw_findings.array.items.len == 0) {
            err_text.* = "revision request contains no findings";
            return null;
        }
    } else if (!eql(decision, "accepted") and !eql(decision, "blocked")) {
        err_text.* = "Claude returned an unknown review decision";
        return null;
    }
    var list = ar.alloc(Finding, raw_findings.array.items.len) catch {
        err_text.* = invalid;
        return null;
    };
    for (raw_findings.array.items, 0..) |item, i| {
        if (item != .object) {
            err_text.* = "Claude returned an invalid finding";
            return null;
        }
        const fl = Finding{ .file = str(item.object, "file"), .line = int(item.object, "line"), .issue = str(item.object, "issue") };
        if (fl.issue.len == 0 or fl.issue.len > max_finding_issue or fl.file.len > max_finding_file or fl.line < 0 or
            (fl.file.len > 0 and !task_rpc.isLocal(fl.file)))
        {
            err_text.* = "Claude returned an invalid finding";
            return null;
        }
        list[i] = fl;
    }
    std.mem.sort(Finding, list, {}, findingLess);
    return std.json.Stringify.valueAlloc(ar, .{ .decision = decision, .findings = list }, .{}) catch {
        err_text.* = invalid;
        return null;
    };
}

/// Go reviewer run: Claude in plan mode without tools, MCP servers, settings
/// or hooks, with the review JSON schema. The verdict is checked, and the
/// worker snapshot must still equal the frozen snapshot.
fn runReview(ar: Allocator, d: *Daemon, job: *Job) Outcome {
    const spec = job.spec;
    const exe = d.resolveRuntimeExeForAuthAlloc("claude") catch |e| return failed(ar, "Claude is not available: {s}", .{@errorName(e)});
    defer d.allocator.free(exe);
    var argv: std.ArrayList([]const u8) = .empty;
    argv.appendSlice(ar, &.{
        exe,             "-p",                "--input-format",    "stream-json",         "--output-format", "stream-json",
        "--verbose",     "--permission-mode", "plan",              "--strict-mcp-config", "--mcp-config",    "{\"mcpServers\":{}}",
        "--tools",       "",                  "--setting-sources", "",                    "--settings",      "{\"disableAllHooks\":true}",
        "--json-schema", review_schema,
    }) catch return failed(ar, "Out of memory.", .{});
    if (spec.model.len > 0) argv.appendSlice(ar, &.{ "--model", spec.model }) catch {};
    if (spec.provider_id.len > 0) argv.appendSlice(ar, &.{ "--resume", spec.provider_id }) catch {};

    var line: RawBuilder = .{};
    line.appendRaw(ar, "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":") catch {};
    line.appendQuoted(ar, spec.input) catch {};
    line.appendRaw(ar, "}}\n") catch {};

    var env = executor.buildChildEnv(d.allocator) catch |e| return failed(ar, "Could not start Claude: {s}", .{@errorName(e)});
    defer env.deinit();
    const res = runProcess(ar, d, &job.run_id, argv.items, spec.cwd, line.bytes(), &env, review_timeout_ms) catch |e|
        return failed(ar, "Could not start Claude: {s}", .{@errorName(e)});
    if (res.cancelled) return .{ .state = "cancelled", .detail = "The review was stopped." };

    var result: ?ObjectMap = null;
    var it = std.mem.splitScalar(u8, res.stdout, '\n');
    while (it.next()) |raw_line| {
        const l = std.mem.trim(u8, raw_line, " \t\r");
        if (l.len == 0 or l[0] != '{') continue;
        const v = std.json.parseFromSliceLeaky(std.json.Value, ar, l, .{}) catch continue;
        if (v == .object and eql(str(v.object, "type"), "result")) result = v.object;
    }
    const r = result orelse {
        const why = std.mem.trim(u8, res.stderr, " \t\r\n");
        if (res.timed_out) return failed(ar, "The review timed out.", .{});
        if (why.len > 0) return failed(ar, "Claude did not return a review: {s}", .{safeText(ar, why, 400) catch why});
        return failed(ar, "Claude did not return a review (exit code {d}).", .{res.exit_code});
    };
    const session = str(r, "session_id");
    if (flag(r, "is_error")) {
        var out = failed(ar, "Claude review failed: {s}", .{safeText(ar, str(r, "result"), 400) catch ""});
        out.session_id = session;
        return out;
    }
    var err_text: []const u8 = "";
    const verdict = verdictJson(ar, r.get("structured_output"), &err_text) orelse {
        var out = failed(ar, "{s}", .{err_text});
        out.session_id = session;
        return out;
    };

    const frozen = std.json.parseFromSliceLeaky(std.json.Value, ar, spec.frozen_snapshot, .{}) catch .null;
    const current = task_rpc.captureForThread(ar, d, spec.worker_thread, spec.worker_token, spec.worker_worktree, spec.worker_base, null) catch |e|
        return failed(ar, "Could not capture the worker snapshot: {s}", .{@errorName(e)});
    if (frozen != .object or !task_rpc.sameSnapshot(current, spec.worker_base, frozen.object)) {
        var out = failed(ar, "The worker snapshot changed while Claude was reviewing it", .{});
        out.session_id = session;
        return out;
    }

    var now_buf: [32]u8 = undefined;
    const review_id = randomHex(12);
    var rb: RawBuilder = .{};
    var f = true;
    const review = blk: {
        rb.beginObject(ar) catch break :blk "";
        rb.fieldString(ar, &f, "ID", &review_id) catch break :blk "";
        rb.fieldString(ar, &f, "TaskID", spec.task_id) catch break :blk "";
        rb.fieldString(ar, &f, "SnapshotID", spec.snapshot_id) catch break :blk "";
        rb.fieldString(ar, &f, "EvidenceID", spec.evidence_id) catch break :blk "";
        rb.fieldString(ar, &f, "ArtifactID", "") catch break :blk "";
        rb.fieldInt(ar, &f, "Attempt", spec.attempt) catch break :blk "";
        rb.fieldRaw(ar, &f, "Verdict", verdict) catch break :blk "";
        rb.fieldString(ar, &f, "CreatedAt", isoNow(&now_buf)) catch break :blk "";
        rb.endObject(ar) catch break :blk "";
        break :blk rb.bytes();
    };
    if (review.len == 0) return failed(ar, "Could not record the review.", .{});
    const decision = blk: {
        const v = std.json.parseFromSliceLeaky(std.json.Value, ar, verdict, .{}) catch break :blk "";
        break :blk if (v == .object) str(v.object, "decision") else "";
    };
    return .{
        .state = "completed",
        .detail = std.fmt.allocPrint(ar, "Claude review: {s}", .{decision}) catch "Claude review finished.",
        .artifact_kind = "review",
        .artifact = review,
        .output = verdict,
        .session_id = session,
    };
}
