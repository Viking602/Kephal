//! Session-nested expandable subagent tree for the left sidebar.
//!
//! Collects subagents from three unified sources for every visible parent session:
//!   1. Persisted Kephal child threads (`Thread.ParentThreadID == parent.ID`)
//!   2. Delegated task workers (`Task.SourceThreadID / TargetThreadID == parent.ID`)
//!   3. Native runtime delegations (Codex `spawn_agent` / `subAgentActivity`,
//!      Claude `Agent` / `Task`, AGY `invoke_subagent`, Kephal `delegate_task`)
//!      from the active timeline, `ExtraTimelines`, and a per-session cache so
//!      switching sessions preserves their nested tree nodes.
const std = @import("std");
const b = @import("mod.zig");
const w = b.w;
const rect = b.rect;
const agents = @import("subagent_card.zig");
const tools = @import("tool_classify.zig");
const A = std.mem.Allocator;

pub const Node = struct {
    key: u64 = 0,
    parent_thread_id: []const u8 = "",
    parent_title: []const u8 = "",
    child_thread_id: []const u8 = "",
    native_run_id: []const u8 = "",
    entry_index: ?usize = null,
    runtime: []const u8 = "",
    label: []const u8 = "",
    role: []const u8 = "",
    model: []const u8 = "",
    effort: []const u8 = "",
    prompt: []const u8 = "",
    summary: []const u8 = "",
    started_at: []const u8 = "",
    ended_at: []const u8 = "",
    run_id: []const u8 = "",
    step_count: usize = 0,
    status: agents.Status = .completed,
    read_only: bool = false,
    closed: bool = false,
};

pub const TreeRow = struct {
    node_index: usize = 0,
    parent_key: u64 = 0,
    is_last: bool = false,
};

pub const ParentSummary = struct {
    total: usize = 0,
    running: usize = 0,
    failed: usize = 0,
    expanded: bool = false,
};

pub const FoldAnim = struct {
    tween: b.core.motion.Tween,
    open: bool,
};

const NativeSnapshot = struct {
    arena: std.heap.ArenaAllocator,
    nodes: []Node = &.{},

    fn deinit(self: *NativeSnapshot) void {
        self.arena.deinit();
    }
};

pub const TreeState = struct {
    /// Arena reset on each rebuild; owns strings for `nodes`.
    arena: ?std.heap.ArenaAllocator = null,
    nodes: std.ArrayList(Node) = .empty,
    /// Per-parent summary keyed by `parentKey(thread_id)`.
    summaries: std.AutoHashMapUnmanaged(u64, ParentSummary) = .empty,
    /// Child threads hidden from top-level project rows because they are nested under a visible parent.
    nested_child_threads: std.AutoHashMapUnmanaged(u64, void) = .empty,
    /// Explicit user expand/collapse overrides keyed by `parentKey(thread_id)`.
    user_expanded: std.AutoHashMapUnmanaged(u64, bool) = .empty,
    /// Smooth height fold animations keyed by `parentKey(thread_id)`.
    folds: std.AutoHashMapUnmanaged(u64, FoldAnim) = .empty,
    /// Per-parent cache of native timeline subagents observed while that session was active.
    native_cache: std.AutoHashMapUnmanaged(u64, NativeSnapshot) = .empty,
    native_sync_thread: u64 = 0,
    native_sync_rev: u64 = 0,
    native_sync_runs: usize = 0,
    /// Context menu state for right-clicking a subagent tree node.
    menu_open: bool = false,
    menu_node_key: u64 = 0,
    menu_anchor: b.R = .{},

    pub fn deinit(s: *TreeState, a: A) void {
        if (s.arena) |*ar| ar.deinit();
        s.nodes.deinit(a);
        s.summaries.deinit(a);
        s.nested_child_threads.deinit(a);
        s.user_expanded.deinit(a);
        s.folds.deinit(a);
        var it = s.native_cache.valueIterator();
        while (it.next()) |bucket| bucket.deinit();
        s.native_cache.deinit(a);
        s.* = .{};
    }

    pub fn parentKey(thread_id: []const u8) u64 {
        return b.keyId(b.id("sidebar.row"), thread_id);
    }

    pub fn isNestedChildThread(s: *const TreeState, thread_id: []const u8) bool {
        return s.nested_child_threads.contains(parentKey(thread_id));
    }

    pub fn parentSummary(s: *const TreeState, pkey: u64) ParentSummary {
        return s.summaries.get(pkey) orelse .{};
    }

    pub fn isExpanded(s: *const TreeState, pkey: u64, active_parent: bool, has_running: bool) bool {
        if (s.user_expanded.get(pkey)) |v| return v;
        return active_parent or has_running;
    }

    pub fn toggleParent(s: *TreeState, f: *b.Frame, pkey: u64, currently_expanded: bool) !void {
        const next = !currently_expanded;
        try s.user_expanded.put(f.s.allocator, pkey, next);
        if (s.summaries.getPtr(pkey)) |sum| sum.expanded = next;
        try startFold(f, &s.folds, pkey, next);
        f.s.side.filter_hash = null;
        f.c.requestFrame();
    }

    pub fn findNode(s: *const TreeState, key: u64, child_thread_id: []const u8) ?Node {
        if (key != 0) {
            for (s.nodes.items) |n| if (n.key == key) return n;
        }
        if (child_thread_id.len > 0) {
            for (s.nodes.items) |n| if (b.same(n.child_thread_id, child_thread_id)) return n;
        }
        return null;
    }

    pub fn fingerprint(s: *const TreeState) u64 {
        var h = std.hash.Wyhash.init(0x50ba6e77);
        const ucount = s.user_expanded.count();
        h.update(std.mem.asBytes(&ucount));
        var uit = s.user_expanded.iterator();
        var uxor: u64 = 0;
        while (uit.next()) |kv| {
            const bit: u64 = if (kv.value_ptr.*) 0x9e3779b97f4a7c15 else 0x517cc1b727220a95;
            uxor ^= kv.key_ptr.* ^ bit;
        }
        h.update(std.mem.asBytes(&uxor));
        const fcount = s.folds.count();
        h.update(std.mem.asBytes(&fcount));
        const ncount = s.native_cache.count();
        h.update(std.mem.asBytes(&ncount));
        h.update(std.mem.asBytes(&s.native_sync_rev));
        return h.final();
    }
};

fn startFold(f: *b.Frame, map: *std.AutoHashMapUnmanaged(u64, FoldAnim), key: u64, open: bool) !void {
    const c = f.c;
    const target: f64 = if (open) 1 else 0;
    const cur: f64 = if (map.get(key)) |existing|
        std.math.clamp(existing.tween.value, 0, 1)
    else if (open)
        0
    else
        1;
    const snap = c.paused() or c.instant_transition or c.scheduler.reduce_motion;
    const dur: f64 = if (snap) 0 else if (open) 0.22 else 0.18;
    const ease: b.core.motion.Easing = if (open) .disclosureOpen else .easeInOutCubic;
    var tw = b.core.motion.Tween.init(if (snap) target else cur, target, dur, ease);
    if (!snap and tw.active) {
        tw.retargetProportional(target, dur, 0.06, ease);
    }
    if (!tw.active) {
        _ = map.remove(key);
        return;
    }
    try map.put(f.s.allocator, key, .{ .tween = tw, .open = open });
    c.animate();
}

pub fn stepFolds(c: *b.C, tree: *TreeState) bool {
    if (tree.folds.count() == 0) return false;
    var done_keys: [32]u64 = undefined;
    var done_count: usize = 0;
    var closed_finished = false;
    const snap = c.paused() or c.instant_transition or c.scheduler.reduce_motion;
    var it = tree.folds.iterator();
    while (it.next()) |entry| {
        const anim = entry.value_ptr;
        if (snap) {
            anim.tween.snap();
        } else {
            _ = anim.tween.step(c.dt);
        }
        if (anim.tween.active) {
            if (!c.paused()) c.animate();
        } else if (done_count < done_keys.len) {
            done_keys[done_count] = entry.key_ptr.*;
            done_count += 1;
            if (!anim.open) closed_finished = true;
        }
    }
    for (done_keys[0..done_count]) |k| _ = tree.folds.remove(k);
    return closed_finished;
}

pub fn isDagRole(role: []const u8) bool {
    return std.ascii.eqlIgnoreCase(role, "dag_node") or std.ascii.eqlIgnoreCase(role, "dag-node") or std.ascii.eqlIgnoreCase(role, "dag");
}

pub fn isSubagentRole(role: []const u8) bool {
    return std.ascii.eqlIgnoreCase(role, "subagent") or std.ascii.eqlIgnoreCase(role, "subagent-readonly");
}

fn dupeStr(a: A, s: []const u8) ![]const u8 {
    return if (s.len == 0) "" else try a.dupe(u8, s);
}

fn cloneNode(a: A, src: Node) !Node {
    return .{
        .key = src.key,
        .parent_thread_id = try dupeStr(a, src.parent_thread_id),
        .parent_title = try dupeStr(a, src.parent_title),
        .child_thread_id = try dupeStr(a, src.child_thread_id),
        .native_run_id = try dupeStr(a, src.native_run_id),
        .entry_index = src.entry_index,
        .runtime = try dupeStr(a, src.runtime),
        .label = try dupeStr(a, src.label),
        .role = try dupeStr(a, src.role),
        .model = try dupeStr(a, src.model),
        .effort = try dupeStr(a, src.effort),
        .prompt = try dupeStr(a, src.prompt),
        .summary = try dupeStr(a, src.summary),
        .started_at = try dupeStr(a, src.started_at),
        .ended_at = try dupeStr(a, src.ended_at),
        .run_id = try dupeStr(a, src.run_id),
        .step_count = src.step_count,
        .status = src.status,
        .read_only = src.read_only,
        .closed = src.closed,
    };
}

fn findActiveRun(f: *const b.Frame, thread_id: []const u8) ?b.p.Run {
    if (thread_id.len == 0) return null;
    for (f.store.active_runs) |run| {
        if (b.same(run.ThreadID, thread_id)) return run;
    }
    return null;
}

fn findLatestRun(f: *const b.Frame, thread_id: []const u8) ?b.p.Run {
    if (thread_id.len == 0) return null;
    if (findActiveRun(f, thread_id)) |active| return active;
    for (f.snap.Runs orelse &.{}) |run| {
        if (b.same(run.ThreadID, thread_id)) return run;
    }
    return null;
}

fn statusFromRunState(state: []const u8, live: bool) agents.Status {
    if (b.contains(state, "fail") or b.contains(state, "error") or b.contains(state, "declin")) return .failed;
    if (tools.oneOf(state, &.{ "interrupted", "cancelled", "canceled", "shutdown", "stopped", "aborted" })) return .interrupted;
    if (std.ascii.startsWithIgnoreCase(state, "completed") or tools.oneOf(state, &.{ "done", "complete", "success", "succeeded", "finished" })) return .completed;
    if (tools.oneOf(state, &.{ "queued", "ready", "pending", "blocked", "waiting", "human_wait", "awaiting_human", "needs_reconcile" })) return .waiting;
    if (live) return .running;
    return .completed;
}

fn cleanLabel(raw: []const u8) []const u8 {
    const line = tools.firstLine(raw);
    for ([_][]const u8{ "Subagent: ", "子智能体：", "子代理：" }) |prefix| {
        if (std.ascii.startsWithIgnoreCase(line, prefix)) return tools.firstLine(line[prefix.len..]);
    }
    return line;
}

/// Refreshes the cached native timeline subagent list for the active thread when its timeline updates.
pub fn syncActiveNativeCache(f: *b.Frame, tree: *TreeState) !void {
    const tid = f.store.active_thread;
    if (tid.len == 0 or f.store.timeline_pending) return;
    const pkey = TreeState.parentKey(tid);
    if (tree.native_sync_thread == pkey and tree.native_sync_rev == f.store.dirty_chat and tree.native_sync_runs == f.store.active_runs.len) {
        return;
    }
    tree.native_sync_thread = pkey;
    tree.native_sync_rev = f.store.dirty_chat;
    tree.native_sync_runs = f.store.active_runs.len;

    const temp = f.c.temp();
    var collected: std.ArrayList(Node) = .empty;
    if (f.store.timeline_agent_count > 0) {
        var reports = agents.Reports{};
        try reports.update(temp, temp, f.store.timeline, 0);
        const parent_title = b.fallback(f.thread.Title, f.s.tr("New thread", "新会话"));
        for (f.store.timeline, 0..) |e, ei| {
            if (!e.isSubagentEntry()) continue;
            const live = for (f.store.active_runs) |run| {
                if (b.same(run.ThreadID, tid) and (e.RunID.len == 0 or b.same(e.RunID, run.ID))) break true;
            } else false;
            var data = agents.parseAgent(temp, e, live, false) catch continue;
            reports.resolve(temp, f.store.timeline, e.RunID, live, &data) catch {};
            if (agents.childThread(f, data.thread_id)) |th| {
                data.name = b.fallback(data.name, cleanLabel(th.Title));
                data.runtime = b.fallback(th.Runtime, data.runtime);
                data.model = b.fallback(data.model, th.Model);
                data.effort = b.fallback(data.effort, th.Effort);
                if (findActiveRun(f, th.ID) != null) data.status = .running;
            }
            const key = b.w.childId(b.id("subagent.drawer.item"), b.chat.entryKey(tid, e));
            const label = b.fallback(cleanLabel(data.name), b.fallback(cleanLabel(data.role), tools.preview(data.prompt)));
            const rt = b.fallback(data.runtime, f.thread.Runtime);
            const fallback_name = b.chat.assistantName(b.p.canonicalRuntimeId(rt)) orelse f.s.tr("Subagent", "子代理");
            const is_codex_native = tools.nameIs(e.Title, "subAgentActivity") or tools.nameIs(e.Title, "collab:spawnAgent");
            try collected.append(temp, .{
                .key = key,
                .parent_thread_id = tid,
                .parent_title = parent_title,
                .child_thread_id = data.thread_id,
                .native_run_id = if (is_codex_native and agents.childThread(f, data.thread_id) == null) e.RunID else "",
                .entry_index = ei,
                .runtime = rt,
                .label = b.fallback(label, fallback_name),
                .role = data.role,
                .model = data.model,
                .effort = data.effort,
                .prompt = data.prompt,
                .summary = data.summary,
                .started_at = data.started_at,
                .ended_at = data.ended_at,
                .run_id = data.run_id,
                .step_count = data.step_count,
                .status = data.status,
                .closed = data.closed,
            });
        }
    }

    if (tree.native_cache.fetchRemove(pkey)) |old| {
        var bucket = old.value;
        bucket.deinit();
    }
    if (collected.items.len == 0) return;

    var bucket = NativeSnapshot{ .arena = std.heap.ArenaAllocator.init(f.s.allocator) };
    errdefer bucket.deinit();
    const ba = bucket.arena.allocator();
    const owned = try ba.alloc(Node, collected.items.len);
    for (collected.items, owned) |src, *dst| dst.* = try cloneNode(ba, src);
    bucket.nodes = owned;
    try tree.native_cache.put(f.s.allocator, pkey, bucket);
}

/// Identifies all child threads nested beneath visible non-archived parent sessions so
/// `sidebar.rebuild` can hide them from top-level project rows.
pub fn computeNestedChildThreads(f: *const b.Frame, tree: *TreeState) !void {
    const a = f.s.allocator;
    tree.nested_child_threads.clearRetainingCapacity();
    const threads = f.snap.Threads orelse &.{};
    const projects = f.snap.Projects orelse &.{};
    const temp = f.c.temp();

    var visible_parents: std.AutoHashMapUnmanaged(u64, void) = .empty;
    for (threads) |th| {
        if (th.Archived or isDagRole(th.Role)) continue;
        var proj_archived = false;
        for (projects) |proj| {
            if (b.same(proj.ID, th.ProjectID)) {
                proj_archived = proj.Archived;
                break;
            }
        }
        if (proj_archived) continue;
        try visible_parents.put(temp, TreeState.parentKey(th.ID), {});
    }

    for (threads) |th| {
        if (th.Archived or isDagRole(th.Role)) continue;
        if (th.SubagentClosed == true or (th.ParentThreadID.len > 0 and !b.same(th.ParentThreadID, th.ID) and visible_parents.contains(TreeState.parentKey(th.ParentThreadID)))) {
            try tree.nested_child_threads.put(a, TreeState.parentKey(th.ID), {});
        }
    }
    for (f.snap.Tasks orelse &.{}) |task| {
        if (task.WorkerThreadID.len == 0) continue;
        const parent_id = b.fallback(task.SourceThreadID, task.TargetThreadID);
        if (parent_id.len == 0 or b.same(parent_id, task.WorkerThreadID)) continue;
        if (visible_parents.contains(TreeState.parentKey(parent_id))) {
            try tree.nested_child_threads.put(a, TreeState.parentKey(task.WorkerThreadID), {});
        }
    }
}

/// Resets per-rebuild node storage before iterating parent sessions in `sidebar.rebuild`.
pub fn beginRebuild(tree: *TreeState, a: A) void {
    tree.nodes.clearRetainingCapacity();
    tree.summaries.clearRetainingCapacity();
    if (tree.arena) |*ar| {
        _ = ar.reset(.retain_capacity);
    } else {
        tree.arena = std.heap.ArenaAllocator.init(a);
    }
}

/// Collects all subagent nodes for `parent_thread`, updates `tree.summaries[parent_key]`,
/// and appends `TreeRow` entries to `out` when the parent tree is expanded or animating closed.
pub fn appendParentRows(
    f: *const b.Frame,
    tree: *TreeState,
    parent: b.p.Thread,
    out_alloc: A,
    out: *std.ArrayList(TreeRow),
) !void {
    const temp = f.c.temp();
    const ar = tree.arena.?.allocator();
    const pkey = TreeState.parentKey(parent.ID);
    const parent_title = b.fallback(parent.Title, f.s.tr("New thread", "新会话"));

    var list: std.ArrayList(Node) = .empty;
    // A null index suppresses other representations of the same closed child.
    var seen_children: std.StringHashMapUnmanaged(?usize) = .empty;

    // 1. Native / delegated timeline subagents from per-session cache (or ExtraTimelines).
    if (tree.native_cache.get(pkey)) |bucket| {
        for (bucket.nodes) |cached| {
            var n = cached;
            if (agents.isClosed(f.snap.Threads orelse &.{}, n.child_thread_id, n.closed)) {
                if (n.child_thread_id.len > 0) try seen_children.put(temp, n.child_thread_id, null);
                continue;
            }
            n.closed = false;
            if (!b.same(parent.ID, f.store.active_thread)) n.entry_index = null;
            // Refresh live child-thread metadata & run status against current snapshot.
            if (n.child_thread_id.len > 0) {
                if (findLatestRun(f, n.child_thread_id)) |run| {
                    const live = findActiveRun(f, n.child_thread_id) != null;
                    n.status = statusFromRunState(run.State, live);
                    n.run_id = b.fallback(run.ID, n.run_id);
                    n.started_at = b.fallback(run.StartedAt, b.fallback(run.CreatedAt, n.started_at));
                    if (!live) n.ended_at = b.fallback(run.FinishedAt, n.ended_at);
                }
                try seen_children.put(temp, n.child_thread_id, list.items.len);
            }
            try list.append(temp, n);
        }
    }

    // 2. Persisted Kephal child threads (`Thread.ParentThreadID == parent.ID`).
    for (f.snap.Threads orelse &.{}) |th| {
        if (th.Archived or isDagRole(th.Role)) continue;
        if (th.ParentThreadID.len == 0 or !b.same(th.ParentThreadID, parent.ID) or b.same(th.ID, parent.ID)) continue;
        if (th.SubagentClosed == true) {
            try seen_children.put(temp, th.ID, null);
            continue;
        }
        const active_run = findActiveRun(f, th.ID);
        const latest_run = findLatestRun(f, th.ID);
        const status: agents.Status = if (active_run != null)
            .running
        else if (latest_run) |run|
            statusFromRunState(run.State, false)
        else
            .completed;
        if (seen_children.get(th.ID)) |existing_idx| {
            var existing = &list.items[existing_idx orelse continue];
            existing.status = status;
            if (th.Runtime.len > 0) existing.runtime = th.Runtime;
            if (th.Model.len > 0) existing.model = th.Model;
            if (th.Effort.len > 0) existing.effort = th.Effort;
            if (latest_run) |run| {
                existing.run_id = b.fallback(run.ID, existing.run_id);
                existing.started_at = b.fallback(run.StartedAt, b.fallback(run.CreatedAt, existing.started_at));
                if (active_run == null) existing.ended_at = b.fallback(run.FinishedAt, existing.ended_at);
            }
            existing.read_only = std.ascii.eqlIgnoreCase(th.Role, "subagent-readonly");
            continue;
        }
        const label = b.fallback(cleanLabel(th.Title), b.chat.assistantName(b.p.canonicalRuntimeId(th.Runtime)) orelse f.s.tr("Subagent", "子代理"));
        const node = Node{
            .key = b.keyId(b.id("subagent.thread"), th.ID),
            .parent_thread_id = parent.ID,
            .parent_title = parent_title,
            .child_thread_id = th.ID,
            .runtime = th.Runtime,
            .label = label,
            .role = th.Role,
            .model = th.Model,
            .effort = th.Effort,
            .prompt = if (latest_run) |run| run.Input else "",
            .summary = if (latest_run) |run| run.Detail else "",
            .started_at = if (latest_run) |run| b.fallback(run.StartedAt, run.CreatedAt) else th.LastActiveAt,
            .ended_at = if (active_run == null and latest_run != null) latest_run.?.FinishedAt else "",
            .run_id = if (latest_run) |run| run.ID else "",
            .status = status,
            .read_only = std.ascii.eqlIgnoreCase(th.Role, "subagent-readonly"),
        };
        try seen_children.put(temp, th.ID, list.items.len);
        try list.append(temp, node);
    }

    // 3. Task handoff workers linked to this session (`Task.SourceThreadID / TargetThreadID`).
    for (f.snap.Tasks orelse &.{}) |task| {
        if (!agents.taskInThread(task, parent.ID)) continue;
        if (task.WorkerThreadID.len > 0 and seen_children.contains(task.WorkerThreadID)) continue;
        const worker_th = for (f.snap.Threads orelse &.{}) |th| {
            if (task.WorkerThreadID.len > 0 and b.same(th.ID, task.WorkerThreadID)) break th;
        } else null;
        const active_run = if (task.WorkerThreadID.len > 0) findActiveRun(f, task.WorkerThreadID) else null;
        const latest_run = if (task.WorkerThreadID.len > 0) findLatestRun(f, task.WorkerThreadID) else null;
        const status: agents.Status = if (active_run != null or agents.activeTask(task))
            .running
        else if (latest_run) |run|
            statusFromRunState(run.State, false)
        else
            statusFromRunState(task.State, false);
        const rt = if (worker_th) |th| th.Runtime else parent.Runtime;
        const label = b.fallback(
            if (worker_th) |th| cleanLabel(th.Title) else "",
            b.fallback(cleanLabel(task.Title), b.chat.assistantName(b.p.canonicalRuntimeId(rt)) orelse f.s.tr("Subagent", "子代理")),
        );
        const node = Node{
            .key = b.keyId(b.keyId(b.id("subagent.worker"), parent.ID), b.fallback(task.ID, task.WorkerThreadID)),
            .parent_thread_id = parent.ID,
            .parent_title = parent_title,
            .child_thread_id = task.WorkerThreadID,
            .runtime = rt,
            .label = label,
            .role = task.Title,
            .model = if (worker_th) |th| th.Model else "",
            .effort = if (worker_th) |th| th.Effort else "",
            .prompt = b.fallback(task.Request, task.Contract),
            .summary = task.Detail,
            .started_at = if (latest_run) |run| b.fallback(run.StartedAt, run.CreatedAt) else task.CreatedAt,
            .ended_at = if (active_run == null and latest_run != null) latest_run.?.FinishedAt else "",
            .run_id = b.fallback(task.WorkerRunID, if (latest_run) |run| run.ID else ""),
            .status = status,
        };
        if (task.WorkerThreadID.len > 0) try seen_children.put(temp, task.WorkerThreadID, list.items.len);
        try list.append(temp, node);
    }

    if (list.items.len == 0) return;

    var running_count: usize = 0;
    var failed_count: usize = 0;
    for (list.items) |n| {
        if (n.status == .running or n.status == .waiting) running_count += 1;
        if (n.status == .failed) failed_count += 1;
    }

    const is_active_parent = b.same(parent.ID, f.store.active_thread);
    const expanded = tree.isExpanded(pkey, is_active_parent, running_count > 0);
    const folding = tree.folds.contains(pkey);

    try tree.summaries.put(f.s.allocator, pkey, .{
        .total = list.items.len,
        .running = running_count,
        .failed = failed_count,
        .expanded = expanded,
    });

    // Always store nodes in `tree.nodes` so an open modal stays live even if the tree is collapsed.
    const base_idx = tree.nodes.items.len;
    try tree.nodes.ensureUnusedCapacity(f.s.allocator, list.items.len);
    for (list.items) |n| {
        tree.nodes.appendAssumeCapacity(try cloneNode(ar, n));
    }

    if (!expanded and !folding) return;
    for (0..list.items.len) |i| {
        try out.append(out_alloc, .{
            .node_index = base_idx + i,
            .parent_key = pkey,
            .is_last = (i + 1 == list.items.len),
        });
    }
}

/// Compact expand/collapse tree toggle pill rendered on a parent session row.
/// Returns the pill's left edge X so the parent row can bound its title cleanly.
pub fn paintParentToggle(
    f: *b.Frame,
    tree: *TreeState,
    pkey: u64,
    summary: ParentSummary,
    right_edge: f32,
    row_y: f32,
    row_h: f32,
) !f32 {
    if (summary.total == 0) return right_edge;
    const c = f.c;
    const p = c.palette;
    const count_lbl = try std.fmt.allocPrint(c.temp(), "{d}", .{summary.total});
    const cw = try b.tnumWidth(c, count_lbl, 10.5, .medium);
    const pill_w: f32 = 6 + 10 + 3 + cw + 6;
    const pill_h: f32 = 20;
    const pill = rect(right_edge - pill_w, row_y + (row_h - pill_h) * 0.5, pill_w, pill_h);
    const ctrl_id = b.keyId(pkey, "sub_tree_toggle");
    const hit = try c.control(ctrl_id, pill, true);

    const has_live = summary.running > 0;
    const has_fail = !has_live and summary.failed > 0;
    const tint_col = if (has_live) p.run_accent else if (has_fail) p.fail_accent else p.text_muted;
    const bg = if (hit.hovered or hit.focused)
        b.ui.glass.glassHoverBg(p)
    else if (has_live)
        b.ui.theme.withAlpha(p.run_accent, if (p.dark) 0.16 else 0.11)
    else if (has_fail)
        b.ui.theme.withAlpha(p.fail_accent, if (p.dark) 0.14 else 0.09)
    else
        b.ui.theme.withAlpha(p.text, if (p.dark) 0.07 else 0.05);
    const bd = if (hit.focused and c.focus_visible)
        p.focus
    else if (has_live)
        b.ui.theme.withAlpha(p.run_accent, if (p.dark) 0.38 else 0.28)
    else if (has_fail)
        b.ui.theme.withAlpha(p.fail_accent, if (p.dark) 0.34 else 0.24)
    else
        b.ui.theme.withAlpha(p.border_subtle, if (p.dark) 0.85 else 0.72);
    try c.border(pill, 6.5, bg, bd, 1);

    const fold_p: f32 = if (tree.folds.get(pkey)) |anim|
        @floatCast(std.math.clamp(anim.tween.value, 0, 1))
    else if (summary.expanded)
        1.0
    else
        0.0;
    const ink = if (hit.hovered) p.text else tint_col;
    try b.live_shimmer.paintDownChevron(c, rect(pill.x + 5, pill.y + (pill.h - 10) * 0.5, 10, 10), fold_p, ink);
    try b.composer.drawTnumLabel(c, rect(pill.x + 17, pill.y, cw + 2, pill.h), count_lbl, 10.5, .medium, false, ink);

    if (hit.hovered) {
        const elapsed = c.now - c.hover_since;
        if (elapsed >= 0.45) {
            const tip = if (summary.expanded)
                (if (f.s.language == .en)
                    try std.fmt.allocPrint(c.temp(), "Collapse {d} subagent{s}", .{ summary.total, if (summary.total == 1) "" else "s" })
                else
                    try std.fmt.allocPrint(c.temp(), "收起 {d} 个子代理", .{summary.total}))
            else if (summary.running > 0)
                (if (f.s.language == .en)
                    try std.fmt.allocPrint(c.temp(), "Expand {d} subagents ({d} running)", .{ summary.total, summary.running })
                else
                    try std.fmt.allocPrint(c.temp(), "展开 {d} 个子代理（{d} 个运行中）", .{ summary.total, summary.running }))
            else
                (if (f.s.language == .en)
                    try std.fmt.allocPrint(c.temp(), "Expand {d} subagent{s}", .{ summary.total, if (summary.total == 1) "" else "s" })
                else
                    try std.fmt.allocPrint(c.temp(), "展开 {d} 个子代理", .{summary.total}));
            try w.tooltip(c, pill, tip);
        } else {
            c.scheduleWake(0.45 - elapsed);
        }
    }
    if (hit.clicked) {
        try tree.toggleParent(f, pkey, summary.expanded);
    }
    return pill.x - 6;
}

fn liveElapsed(f: *const b.Frame, started_at: []const u8) ![]const u8 {
    if (started_at.len < 10 or f.s.now_unix <= 0) return "";
    const start_sec = b.sidebar.parseIsoUnix(started_at) orelse return "";
    const secs: u64 = @intCast(@max(@as(i64, 0), f.s.now_unix - start_sec));
    if (secs < 60) return std.fmt.allocPrint(f.c.temp(), "{d}s", .{secs});
    const mins = secs / 60;
    const rem = secs % 60;
    if (mins < 60) return std.fmt.allocPrint(f.c.temp(), "{d}m{d:0>2}s", .{ mins, rem });
    return std.fmt.allocPrint(f.c.temp(), "{d}h{d:0>2}m", .{ mins / 60, mins % 60 });
}

fn statusColor(st: agents.Status, p: b.ui.theme.Palette) w.Color {
    return switch (st) {
        .running => p.run_accent,
        .waiting => p.wait_accent,
        .completed => p.ok_text,
        .failed => p.fail_accent,
        .interrupted => p.text_subtle,
    };
}

fn compactStatusLabel(f: *const b.Frame, st: agents.Status, started_at: []const u8) ![]const u8 {
    return switch (st) {
        .running => blk: {
            const el = try liveElapsed(f, started_at);
            break :blk if (el.len > 0) el else f.s.tr("Live", "运行中");
        },
        .waiting => f.s.tr("Wait", "等待"),
        .completed => f.s.tr("Done", "完成"),
        .failed => f.s.tr("Fail", "失败"),
        .interrupted => f.s.tr("Stop", "已停"),
    };
}

pub fn paintRow(f: *b.Frame, tree: *TreeState, item: TreeRow, r: b.R) !void {
    if (item.node_index >= tree.nodes.items.len) return;
    const c = f.c;
    const p = c.palette;
    const rail = r.w < 60;
    if (rail) return;

    const node = tree.nodes.items[item.node_index];
    const tile = r.inset(.symmetric(6, 0));
    const cy = r.y + r.h * 0.5;

    // Live status check against active_runs so running->completed flips instantaneously.
    const active_run = findActiveRun(f, node.child_thread_id);
    const live_status: agents.Status = if (active_run != null) .running else node.status;
    const is_running = live_status == .running;
    const live_started = if (active_run) |run| b.fallback(run.StartedAt, b.fallback(run.CreatedAt, node.started_at)) else node.started_at;

    // Crisp vertical trunk aligned directly under parent session icon center (`tile.x + 21`)
    // plus horizontal elbow branch into the nested child node.
    const trunk_x = tile.x + 21;
    const line_col = b.ui.theme.withAlpha(p.text_subtle, if (p.dark) 0.28 else 0.24);
    const v_h = if (item.is_last) (cy - r.y + 0.5) else r.h;
    try c.box(rect(trunk_x - 0.5, r.y, 1, @max(0, v_h)), 0, line_col);
    try c.box(rect(trunk_x + 0.5, cy - 0.5, 9, 1), 0, line_col);

    const row_r = rect(tile.x + 31, r.y + 1, @max(0, tile.w - 31), @max(0, r.h - 2));
    if (row_r.w < 24) return;

    const row_id = b.keyId(b.id("side.subagent.row"), std.mem.asBytes(&node.key));
    const hit = try c.control(row_id, row_r, true);

    const inspecting = f.s.subagent_drawer.isInspecting(node.key, node.child_thread_id);
    const selected_thread = node.child_thread_id.len > 0 and b.same(node.child_thread_id, f.store.active_thread);
    if (inspecting or selected_thread) {
        try c.border(
            row_r,
            7.5,
            b.ui.theme.withAlpha(p.accent, if (p.dark) 0.16 else 0.11),
            b.ui.theme.withAlpha(p.accent, if (p.dark) 0.36 else 0.28),
            1,
        );
    } else if (hit.hovered or hit.focused) {
        try c.box(row_r, 7.5, p.sidebar_row_hover);
    }

    const first_ink = c.scene.items.items.len;
    defer if (b.ui.gpu.tracks_drawables and is_running) c.scene.recordSidebarActivity(first_ink);

    // Leading 18×18 brand avatar: live spinning conic arc while running, brand + status dot when idle.
    const avatar_r = rect(row_r.x + 6, cy - 9, 18, 18);
    const rt = b.fallback(node.runtime, f.thread.Runtime);
    const st_col = statusColor(live_status, p);
    if (is_running and f.store.connected) {
        try agents.paintSubagentAvatar(f, avatar_r, rt, !c.paused());
        c.scheduleRefresh(1.0);
    } else {
        try agents.paintBrand(c, rt, b.live_shimmer.centered(avatar_r, 13.5));
        const dot_r = rect(avatar_r.right() - 5.5, avatar_r.bottom() - 5.5, 5.5, 5.5);
        try c.box(dot_r.inset(.all(-1)), 3.75, p.panel_opaque);
        try c.box(dot_r, 2.75, if (is_running) p.marker else st_col);
    }

    // Trailing compact live elapsed timer / status badge (`tnum`).
    const trail = try compactStatusLabel(f, live_status, live_started);
    const trail_w: f32 = if (trail.len > 0) (try b.tnumWidth(c, trail, 10.5, .medium)) + 10 else 6;
    if (trail.len > 0) {
        const trail_col = if (is_running or live_status == .failed or live_status == .waiting)
            st_col
        else
            b.ui.theme.withAlpha(p.text_subtle, 0.80);
        try b.composer.drawTnumLabel(
            c,
            rect(row_r.right() - trail_w, row_r.y, trail_w - 6, row_r.h),
            trail,
            10.5,
            if (is_running) .medium else .regular,
            false,
            trail_col,
        );
    }

    // Subagent title
    const tx = avatar_r.right() + 7;
    const tw = @max(0, row_r.right() - trail_w - tx - 4);
    try c.labelStyled(rect(tx, row_r.y, tw, row_r.h), node.label, .{
        .px = 12,
        .weight = if (inspecting or is_running) .medium else .regular,
        .color = if (inspecting or is_running) p.text else p.text_muted,
        .ellipsis = true,
    });

    if (hit.clicked) {
        agents.openModalForNode(f, node);
        c.requestFrame();
    }
    if (c.contextClick(row_id)) |pt| {
        tree.menu_open = true;
        tree.menu_node_key = node.key;
        tree.menu_anchor = rect(pt.x, pt.y, 1, 1);
        c.requestFrame();
    }
}

pub fn paintContextMenu(f: *b.Frame, tree: *TreeState) !void {
    const menu_id = b.id("side.subagent.menu");
    if (!tree.menu_open and !w.popoverMounted(f.c, menu_id)) return;
    const node = tree.findNode(tree.menu_node_key, "") orelse {
        tree.menu_open = false;
        return;
    };
    const active_run = findActiveRun(f, node.child_thread_id);
    const child_th = for (f.snap.Threads orelse &.{}) |th| {
        if (node.child_thread_id.len > 0 and b.same(th.ID, node.child_thread_id)) break th;
    } else null;

    const Action = enum { inspect, stop, open_thread };
    var items_buf: [3]w.RichMenuItem = undefined;
    var acts_buf: [3]Action = undefined;
    var count: usize = 0;

    items_buf[count] = .{ .label = f.s.tr("View live status & progress", "查看实时状态与进度"), .icon = .activity };
    acts_buf[count] = .inspect;
    count += 1;

    if (active_run != null) {
        items_buf[count] = .{ .label = f.s.tr("Stop subagent", "停止子代理"), .icon = .circle_stop, .danger = true, .separator_before = true };
        acts_buf[count] = .stop;
        count += 1;
    }

    if (child_th != null) {
        items_buf[count] = .{ .label = f.s.tr("Open as full session", "作为完整会话打开"), .icon = .external_link, .separator_before = true };
        acts_buf[count] = .open_thread;
        count += 1;
    }

    const choice = try w.richContextMenu(f.c, menu_id, tree.menu_anchor, items_buf[0..count], &tree.menu_open, .{});
    if (!choice.changed or choice.index >= count) return;
    switch (acts_buf[choice.index]) {
        .inspect => {
            agents.openModalForNode(f, node);
            f.c.requestFrame();
        },
        .stop => if (active_run) |run| {
            try f.emit(.{ .cancel_run = .{ .RunID = run.ID } });
        },
        .open_thread => if (child_th) |th| {
            try f.emit(.{ .select_thread = .{ .project = th.ProjectID, .thread = th.ID } });
        },
    }
}

test "sidebar nests subagent child threads under parent session, toggles expand/collapse, and opens live status modal" {
    const testing = std.testing;
    const a = testing.allocator;
    var store = try b.Store.init(a, "sidebar-subagent-tree");
    defer store.deinit();
    try store.select("p1", "parent-active");
    store.connected = true;

    const snap_json =
        \\{"CutoffSeq":10,"Projects":[{"ID":"p1","Name":"Kephal","Path":"/repo"}],
        \\"Threads":[
        \\  {"ID":"parent-active","ProjectID":"p1","Title":"Active Session","Runtime":"agy","LastActiveAt":"2026-12-26T06:20:00Z"},
        \\  {"ID":"parent-other","ProjectID":"p1","Title":"Other Session","Runtime":"codex","LastActiveAt":"2026-12-26T06:10:00Z"},
        \\  {"ID":"child-1","ProjectID":"p1","ParentThreadID":"parent-active","Role":"subagent","Title":"Subagent: Inspect sidebar","Runtime":"codex","Model":"gpt-5","LastActiveAt":"2026-12-26T06:21:00Z"},
        \\  {"ID":"child-2","ProjectID":"p1","ParentThreadID":"parent-other","Role":"subagent-readonly","Title":"Subagent: Audit shaders","Runtime":"claude","Model":"claude-sonnet-4","LastActiveAt":"2026-12-26T06:11:00Z"}
        \\],
        \\"Runs":[
        \\  {"ID":"r-c1","ThreadID":"child-1","State":"running","StartedAt":"2026-12-26T06:21:00Z","Input":"Inspect sidebar layout"},
        \\  {"ID":"r-c2","ThreadID":"child-2","State":"completed","StartedAt":"2026-12-26T06:11:00Z","FinishedAt":"2026-12-26T06:12:00Z","Input":"Audit shaders"}
        \\],"Timeline":[
        \\  {"ID":"delegate","Seq":1,"Kind":"tool","Title":"kephal / delegate_task","Status":"completed",
        \\   "Text":"{\"title\":\"Inspect sidebar\",\"prompt\":\"Inspect sidebar layout\",\"background\":true}",
        \\   "OutputHead":"{\"structuredContent\":null,\"content\":[{\"type\":\"text\",\"text\":\"{\\\"Subagents\\\":[{\\\"ThreadID\\\":\\\"child-1\\\",\\\"RunID\\\":\\\"r-c1\\\",\\\"State\\\":\\\"running\\\"}]}\"}]}"}
        \\]}
    ;
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, snap_json), "parent-active");

    const tester = try b.ui.tester.Tester.init(a, 1080, 720, true);
    defer tester.deinit();
    tester.ctx.scheduler.reduce_motion = true;

    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    work.now_unix = b.sidebar.parseIsoUnix("2026-12-26T06:21:25Z").?;

    const Harness = struct {
        work: *b.WorkbenchState,
        store: *const b.Store,
        fn draw(c: *b.C, area: b.R) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            _ = try b.paintOnBackdrop(c, self.work, self.store, area);
        }
    };
    var h = Harness{ .work = &work, .store = &store };
    tester.setView(Harness.draw, &h);
    try tester.frame();

    // 1. Both child threads are hidden from top-level project rows and nested under their parents.
    try testing.expect(work.side.subagent_tree.isNestedChildThread("child-1"));
    try testing.expect(work.side.subagent_tree.isNestedChildThread("child-2"));
    const active_pkey = TreeState.parentKey("parent-active");
    const other_pkey = TreeState.parentKey("parent-other");
    try testing.expectEqual(@as(usize, 1), work.side.subagent_tree.parentSummary(active_pkey).total);
    try testing.expectEqual(@as(usize, 1), work.side.subagent_tree.parentSummary(active_pkey).running);
    try testing.expect(work.side.subagent_tree.parentSummary(active_pkey).expanded);
    // The tool and persisted child share one row. Opening the tool must load the child's history.
    const linked = work.side.subagent_tree.findNode(0, "child-1") orelse return error.MissingChild1Node;
    try testing.expectEqual(@as(?usize, 0), linked.entry_index);
    try testing.expectEqualStrings("", linked.summary);
    var frame = b.Frame{ .c = tester.ctx, .s = &work, .store = &store, .snap = store.snapshot.?.value };
    agents.openModalForKey(&frame, b.w.childId(b.id("subagent.drawer.item"), b.chat.entryKey("parent-active", store.timeline[0])));
    try testing.expectEqualStrings("child-1", work.subagent_drawer.wantedChildThread());
    work.subagent_drawer.closeModal();
    // Inactive completed session defaults collapsed with count=1.
    try testing.expectEqual(@as(usize, 1), work.side.subagent_tree.parentSummary(other_pkey).total);
    try testing.expectEqual(@as(usize, 0), work.side.subagent_tree.parentSummary(other_pkey).running);
    try testing.expect(!work.side.subagent_tree.parentSummary(other_pkey).expanded);

    // 2. Clicking the expand/collapse toggle pill on the active session collapses its subagent tree.
    const active_toggle = b.keyId(active_pkey, "sub_tree_toggle");
    const toggle_r = for (tester.ctx.layout.hitRegions()) |hit| {
        if (hit.id == active_toggle) break hit.rect.intersect(hit.clip);
    } else return error.MissingSubagentToggle;
    try tester.click(toggle_r.x + toggle_r.w * 0.5, toggle_r.y + toggle_r.h * 0.5);
    try tester.frame();
    try tester.frame();
    try testing.expect(!work.side.subagent_tree.parentSummary(active_pkey).expanded);

    // 3. Clicking the toggle pill on the inactive session expands its tree, showing `child-2`.
    const other_toggle = b.keyId(other_pkey, "sub_tree_toggle");
    const other_r = for (tester.ctx.layout.hitRegions()) |hit| {
        if (hit.id == other_toggle) break hit.rect.intersect(hit.clip);
    } else return error.MissingOtherToggle;
    try tester.click(other_r.x + other_r.w * 0.5, other_r.y + other_r.h * 0.5);
    try tester.frame();
    try tester.frame();
    try testing.expect(work.side.subagent_tree.parentSummary(other_pkey).expanded);

    // 4. Clicking `child-2` inside the inactive session's tree opens the Live Status Modal
    //    WITHOUT switching `active_thread`, and arms `wantedChildThread()` for live history sync.
    const child2_node = work.side.subagent_tree.findNode(0, "child-2") orelse return error.MissingChild2Node;
    const child2_row_id = b.keyId(b.id("side.subagent.row"), std.mem.asBytes(&child2_node.key));
    const child2_r = for (tester.ctx.layout.hitRegions()) |hit| {
        if (hit.id == child2_row_id) break hit.rect.intersect(hit.clip);
    } else return error.MissingChild2Row;
    try tester.click(child2_r.x + child2_r.w * 0.5, child2_r.y + child2_r.h * 0.5);
    try tester.frame();
    try tester.frame();

    try testing.expect(work.subagent_drawer.modal_open);
    try testing.expectEqualStrings("child-2", work.subagent_drawer.wantedChildThread());
    try testing.expectEqualStrings("parent-active", store.active_thread);

    // 5. Clicking the modal's Close button dismisses the modal cleanly and settles to 0 FPS.
    const close_r = for (tester.ctx.layout.hitRegions()) |hit| {
        if (hit.id == b.id("subagent.modal.close")) break hit.rect.intersect(hit.clip);
    } else return error.MissingModalClose;
    try tester.click(close_r.x + close_r.w * 0.5, close_r.y + close_r.h * 0.5);
    try tester.frame();
    try tester.frame();
    try testing.expect(!work.subagent_drawer.modal_open);
    try testing.expectEqualStrings("", work.subagent_drawer.wantedChildThread());
    try testing.expectEqual(@as(u32, 0), tester.ctx.animationRate());

    // A thread-only update can close children of both the selected parent
    // and an inactive parent whose timeline has never been loaded.
    agents.openModalForNode(&frame, work.side.subagent_tree.findNode(0, "child-2").?);
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a,
        \\{"CutoffSeq":11,"Projects":[{"ID":"p1","Name":"Kephal","Path":"/repo"}],
        \\"Threads":[{"ID":"parent-active","ProjectID":"p1"},{"ID":"parent-other","ProjectID":"p1"},
        \\{"ID":"child-1","ProjectID":"p1","ParentThreadID":"parent-active","Role":"subagent","SubagentClosed":true},
        \\{"ID":"child-2","ProjectID":"p1","ParentThreadID":"parent-other","Role":"subagent-readonly","SubagentClosed":true}],
        \\"TimelineDelta":true,"Timeline":[]}
    ), "parent-active");
    try tester.frame();
    try tester.frame();
    try testing.expect(!work.subagent_drawer.modal_open);
    try testing.expectEqualStrings("", work.subagent_drawer.wantedChildThread());
    try testing.expectEqual(0, work.side.subagent_tree.parentSummary(active_pkey).total);
    try testing.expectEqual(0, work.side.subagent_tree.parentSummary(other_pkey).total);
    try testing.expect(work.side.subagent_tree.isNestedChildThread("child-1"));
    try testing.expect(work.side.subagent_tree.isNestedChildThread("child-2"));
    try testing.expectEqual(0, work.subagent_drawer.stats(&store).count);
}
