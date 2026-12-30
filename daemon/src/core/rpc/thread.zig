//! thread.* RPC methods that live outside the Core Actor if-chain.
//! thread.fork creates a branch session from a history message (GitHub issue 17).
const std = @import("std");
const shared = @import("shared");
const rpc = @import("registry.zig");
const agentic = @import("../agentic.zig");
const fork = @import("../../store/fork.zig");
const executor = @import("../../runtime/executor.zig");
const workspace = @import("../../workspace/workspace.zig");
const sqlite = @import("../../c_libs.zig").sqlite;

pub const methods = [_]rpc.Method{
    .{ .method = "thread.fork", .handle = threadFork },
};

/// Parent fields that the branch does not inherit. The runtime session fields go so that
/// the branch never resumes or writes the session (or Codex rollout) of the parent.
const dropped_fields = [_][]const u8{
    "ProviderID",     "RuntimeSessions", "RuntimeSessionSeqs", "RuntimeSessionTokens", "PendingHandoffFrom",
    "HandoffSummary", "ContextWindow",   "ContextWindowSeq",   "Draft",                "DraftDelegations",
    "InstanceID",     "Epoch",           "TaskID",             "Role",                 "ArchivedAt",
    "ArchiveMode",    "ArchiveBytes",    "NativeEvicted",
};

/// Use Latest to copy the complete persisted timeline, including rows the GUI hasn't
/// loaded. Otherwise EntryID selects a history message and Before excludes it on edit.
/// Result: the new Thread. The parent thread and its timeline do not change.
fn threadFork(ctx: *const rpc.Ctx) anyerror![]u8 {
    const P = struct { ThreadID: []const u8 = "", WorkspaceToken: []const u8 = "", EntryID: []const u8 = "", Latest: bool = false, Before: bool = false, Title: []const u8 = "" };
    const p = try ctx.parse(P);
    defer p.deinit();
    if (p.value.ThreadID.len == 0 or p.value.Title.len > 240) return error.InvalidParams;
    if (p.value.Latest) {
        if (p.value.Before or p.value.EntryID.len > 0) return error.InvalidParams;
    } else if (p.value.EntryID.len == 0) return error.InvalidParams;

    const a = ctx.a;
    const d = ctx.daemon;
    const store = &d.store;

    const parent_raw = (try store.getThreadJsonAlloc(p.value.ThreadID)) orelse return error.NotFound;
    defer a.free(parent_raw);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, parent_raw, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidState;
    const arena = parsed.arena.allocator();
    var obj = &parsed.value.object;
    const project_id = try arena.dupe(u8, str(obj.*, "ProjectID"));
    var worktree: []const u8 = try arena.dupe(u8, str(obj.*, "Worktree"));
    if (project_id.len == 0) return error.InvalidState;

    var tid_buf: [24]u8 = undefined;
    if (ctx.command_id.len > 0) {
        const seed = try std.fmt.allocPrint(a, "fork/{s}", .{ctx.command_id});
        defer a.free(seed);
        const dig = workspace.sha256Hex(seed);
        @memcpy(&tid_buf, dig[0..24]);
    } else {
        var rnd: [12]u8 = undefined;
        std.Io.Threaded.global_single_threaded.io().randomSecure(&rnd) catch @memset(&rnd, 0x46);
        tid_buf = std.fmt.bytesToHex(rnd, .lower);
    }
    const tid = tid_buf[0..];
    if (try store.getThreadJsonAlloc(tid)) |existing| {
        a.free(existing);
        return error.InvalidState;
    }

    // A history fork has its own runtime and PTY identity. A managed source
    // gets a new immutable root before the timeline transaction starts.
    const token = str(obj.*, "WorkspaceToken");
    if (!std.mem.eql(u8, token, p.value.WorkspaceToken) or !d.pty.bindings.current(p.value.ThreadID, token))
        return error.StaleWorkspaceBinding;
    var branch: ?agentic.Allocation = null;
    defer if (branch) |created| created.ws.deinit(a);
    if (std.mem.eql(u8, str(obj.*, "WorkspaceMode"), "agenticfs")) {
        const project = try store.getProjectJsonAlloc(project_id) orelse return error.NotFound;
        defer a.free(project);
        const pr = try std.json.parseFromSliceLeaky(std.json.Value, arena, project, .{});
        branch = try agentic.prepareLocked(d, a, arena, pr.object, tid, p.value.ThreadID, .{ .mode = "isolated", .expected_parent = token });
        if (!d.pty.bindings.current(p.value.ThreadID, token)) return error.StaleWorkspaceBinding;
        if (try store.getThreadJsonAlloc(tid)) |existing| {
            a.free(existing);
            return error.InvalidState;
        }
        try agentic.writeProjection(arena, obj, branch.?.view.?);
        worktree = branch.?.view.?.Worktree;
    } else if (token.len != 0) {
        for ([_][]const u8{ "WorkspaceID", "WorkspaceName", "WorkspaceToken", "WorkspaceState", "WorkspaceRoot", "WorkspaceRevision", "WorkspaceInode", "TerminalID", "LeaseEpoch", "BindingSeq", "BuildCache" }) |key|
            _ = obj.swapRemove(key);
    }

    const iso_now = executor.formatIsoNowAlloc(a) catch try a.dupe(u8, "");
    defer a.free(iso_now);

    for (dropped_fields) |k| _ = obj.swapRemove(k);
    try obj.put(arena, "ID", .{ .string = tid });
    if (p.value.Title.len > 0) try obj.put(arena, "Title", .{ .string = p.value.Title });
    try obj.put(arena, "Archived", .{ .bool = false });
    try obj.put(arena, "StorageTier", .{ .string = "warm" });
    try obj.put(arena, "LastActiveAt", .{ .string = iso_now });
    try obj.put(arena, "ForkedFrom", .{ .string = p.value.ThreadID });

    // One transaction: the thread row comes first (timeline rows reference it),
    // then the copied rows, then the row again with the ForkSeq that the copy found.
    try sqlite.exec(store.db, "BEGIN IMMEDIATE");
    errdefer sqlite.exec(store.db, "ROLLBACK") catch {};
    const seq = try store.emitEvent("ThreadCreated", "host", tid, "", 0, null);
    {
        const first = try std.json.Stringify.valueAlloc(a, parsed.value, .{});
        defer a.free(first);
        try store.upsertThread(tid, project_id, worktree, seq, "warm", iso_now, first, first);
    }
    const cut: fork.Cut = if (p.value.Latest) .latest else if (p.value.Before) .before else .through;
    const copied = try fork.copyTimeline(store, arena, p.value.ThreadID, tid, p.value.EntryID, cut);
    try obj.put(arena, "ForkEntryID", .{ .string = copied.entry_id });
    try obj.put(arena, "ForkSeq", .{ .integer = copied.fork_seq });
    const t_json = try std.json.Stringify.valueAlloc(a, parsed.value, .{});
    errdefer a.free(t_json);
    try store.upsertThread(tid, project_id, worktree, seq, "warm", iso_now, t_json, t_json);
    try sqlite.exec(store.db, "COMMIT");

    if (branch) |created| try created.publishLocked(d, tid);
    d.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
    d.broadcastDelta(seq, .{ .threads = true }, tid, .thread_upsert, t_json);
    return t_json;
}

const str = @import("shared").fields.string;

test {
    _ = @import("thread_tests.zig");
}
