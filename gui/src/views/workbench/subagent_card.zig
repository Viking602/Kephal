//! A delegation row consumes the same metadata for streamed and archived entries.
const std = @import("std");
const b = @import("mod.zig");
const t = @import("tool_classify.zig");
const rect = b.rect;
const A = std.mem.Allocator;
const V = std.json.Value;

pub const Status = enum { running, waiting, completed, failed, interrupted };
pub const ChildStep = struct {
    entry: b.p.Entry,
    tool: t.ToolInfo,
};
pub const SubagentData = struct {
    runtime: []const u8,
    role: []const u8,
    model: []const u8,
    effort: []const u8,
    status: Status,
    step_count: usize,
    steps: []const ChildStep,
    prompt: []const u8,
    summary: []const u8,
    started_at: []const u8 = "",
    ended_at: []const u8 = "",
    thread_id: []const u8 = "",
    run_id: []const u8 = "",
};

fn runtimeFrom(e: b.p.Entry, model: []const u8) []const u8 {
    if (b.contains(model, "claude") or b.contains(model, "sonnet") or b.contains(model, "opus") or b.contains(model, "haiku")) return "claude";
    if (b.contains(model, "gpt") or b.contains(model, "codex") or b.contains(e.Title, "collab:") or b.contains(e.Title, "spawn_agent")) return "codex";
    if (b.contains(e.Title, "invoke_subagent")) return "agy";
    if (b.contains(model, "gemini")) return "gemini";
    if (t.oneOf(e.Title, &.{ "agent", "task" })) return "claude";
    if (t.oneOf(e.Title, &.{ "codex", "agy", "dim", "pi", "opencode", "claude", "research" })) return e.Title;
    return "";
}

fn statusOf(status: []const u8, live: bool) Status {
    if (b.contains(status, "fail") or b.contains(status, "error") or b.contains(status, "declin")) return .failed;
    if (t.oneOf(status, &.{ "interrupted", "cancelled", "canceled", "shutdown", "stopped", "aborted" })) return .interrupted;
    if (std.ascii.startsWithIgnoreCase(status, "completed") or t.oneOf(status, &.{ "done", "complete", "success", "succeeded", "finished" })) return .completed;
    if (live) {
        if (t.oneOf(status, &.{ "queued", "ready", "pending", "blocked", "waiting", "human_wait", "awaiting_human", "needs_reconcile" })) return .waiting;
        return .running;
    }
    if (t.oneOf(status, &.{ "running", "in_progress", "pendingInit", "streaming", "active" })) return .interrupted;
    return .completed;
}

fn output(v: V, depth: usize) []const u8 {
    if (depth > 8) return "";
    return switch (v) {
        .string => v.string,
        .object => output(t.field(v, &.{ "summary", "final_summary", "output", "result", "response", "message", "text", "content", "error", "detail" }), depth + 1),
        .array => for (v.array.items) |part| {
            const s = output(part, depth + 1);
            if (s.len > 0) break s;
        } else "",
        else => "",
    };
}

fn childStep(a: A, item: V) !ChildStep {
    const kind = t.string(item, &.{ "kind", "type" });
    const name = t.string(item, &.{ "tool", "name", "title" });
    const thinking = t.oneOf(kind, &.{ "reasoning", "thinking", "thought" }) or t.oneOf(name, &.{ "reasoning", "thinking", "think" });
    const message = t.oneOf(kind, &.{ "assistant", "message", "reply" });
    const target = if (item == .string) item.string else t.string(item, &.{ "target", "text", "description", "content", "summary" });
    const args = t.field(item, &.{ "arguments", "input", "args" });
    const args_raw = if (args == .null) "" else if (args == .string) args.string else try std.json.Stringify.valueAlloc(a, args, .{});
    const code = t.field(item, &.{"exitCode"});
    const entry = b.p.Entry{
        .ID = t.string(item, &.{ "id", "toolCallId", "callId" }),
        .Kind = if (thinking) "reasoning" else if (message) "assistant" else "tool",
        .Title = name,
        .Text = if (thinking or message) b.fallback(target, args_raw) else b.fallback(args_raw, t.string(item, &.{"text"})),
        .OutputHead = output(t.field(item, &.{ "outputHead", "output", "result", "response", "error" }), 0),
        .OutputTail = t.string(item, &.{"outputTail"}),
        .Status = t.string(item, &.{ "status", "state" }),
        .StartedAt = t.string(item, &.{"startedAt"}),
        .EndedAt = t.string(item, &.{ "endedAt", "finishedAt" }),
        .ExitCode = if (code == .integer) code.integer else null,
    };
    var semantic = try t.classifyIn(a, entry);
    semantic.target = b.fallback(semantic.target, t.preview(target));
    return .{ .entry = entry, .tool = semantic };
}

/// Some providers wrap the child state inside the tool's result. The outer
/// completion acknowledges the spawn and need not mean the child is finished.
fn childrenFrom(a: A, value: V, depth: usize) ![]const V {
    if (depth > 5) return &.{};
    const children = t.field(value, &.{"subagents"});
    if (children == .array) return children.array.items;
    switch (value) {
        .string => if (std.mem.startsWith(u8, std.mem.trimStart(u8, value.string, " \r\n\t"), "{"))
            return childrenFrom(a, (try t.payload(a, value.string)).root, depth + 1),
        .array => for (value.array.items) |part| {
            const matches = try childrenFrom(a, part, depth + 1);
            if (matches.len > 0) return matches;
        },
        .object => return childrenFrom(a, t.field(value, &.{ "structuredContent", "result", "content", "text" }), depth + 1),
        else => {},
    }
    return &.{};
}

fn childRecord(a: A, value: V) !V {
    const children = try childrenFrom(a, value, 0);
    if (children.len == 1) return children[0];
    const states = t.field(value, &.{"agentsStates"});
    if (states == .object and states.object.count() == 1) return states.object.values()[0];
    return t.field(value, &.{"subagent"});
}

/// The result borrows the entry and its parsing arena. live describes the enclosing run.
pub fn parseSubagent(a: A, e: b.p.Entry, live: bool) !SubagentData {
    return parseAgent(a, e, live, true);
}

pub fn parseAgent(a: A, e: b.p.Entry, live: bool, include_steps: bool) !SubagentData {
    const doc = try t.payload(a, e.Text);
    const args = doc.args;
    const target = t.field(args, &.{"target"});
    const raw_result = b.fallback(e.OutputTail, b.fallback(doc.trailing, e.OutputHead));
    var child = try childRecord(a, doc.root);
    if (child == .null) child = try childRecord(a, args);
    if (child == .null and raw_result.len > 0) child = try childRecord(a, (try t.payload(a, raw_result)).root);
    const mentions = e.Delegations orelse &.{};
    const mention = if (mentions.len == 1) mentions[0] else b.p.AgentMention{};
    const model = b.fallback(t.string(args, &.{ "modelName", "model" }), b.fallback(t.string(target, &.{"model"}), mention.model));
    const runtime = b.fallback(t.string(args, &.{ "executorAgent", "runtime", "agent_runtime", "executor", "provider", "agent", "runner" }), b.fallback(t.string(target, &.{ "executorAgent", "provider", "driverKind" }), mention.agent));
    const effort = b.fallback(t.string(args, &.{ "effort", "reasoningEffort" }), b.fallback(t.string(t.field(target, &.{"options"}), &.{"effort"}), mention.effort));
    const prompt_fields: []const []const u8 = &.{ "prompt", "task", "brief", "message", "request" };
    const prompt = b.fallback(t.string(args, prompt_fields), b.fallback(t.string(doc.root, prompt_fields), if (doc.root == .null and b.same(e.Kind, "subagent")) e.Text else ""));
    const role = b.fallback(t.string(args, &.{ "role", "title", "nickname", "description", "task_name", "name", "agentRole", "agent_type", "TypeName", "subagent_type" }), t.shortPath(t.string(args, &.{"agentPath"})));
    var steps: std.ArrayList(ChildStep) = .empty;
    const step_fields: []const []const u8 = &.{ "_steps", "childSteps", "recent_steps", "steps" };
    var list = t.field(args, step_fields);
    if (list != .array) list = t.field(doc.root, step_fields);
    if (list != .array) list = t.field(child, step_fields);
    const available = if (list == .array) list.array.items.len else 0;
    if (include_steps and available > 0) {
        try steps.ensureTotalCapacity(a, available);
        for (list.array.items) |item| steps.appendAssumeCapacity(try childStep(a, item));
    }
    var summary = output(child, 0);
    if (summary.len == 0) summary = output(t.field(args, &.{ "final_summary", "summary", "output", "result", "response" }), 0);
    if (summary.len == 0) summary = output(t.field(doc.root, &.{ "result", "output", "error", "contentItems" }), 0);
    if (summary.len == 0 and child == .null) summary = try t.outputText(a, raw_result);
    if (summary.len == 0 and doc.root == .null and !b.same(e.Kind, "subagent")) summary = e.Text;
    const states = t.field(doc.root, &.{"agentsStates"});
    const receivers = t.field(doc.root, &.{"receiverThreadIds"});
    const receiver = if (receivers == .array and receivers.array.items.len == 1 and receivers.array.items[0] == .string)
        receivers.array.items[0].string
    else if (states == .object and states.object.count() == 1)
        states.object.keys()[0]
    else
        "";
    const child_state = t.string(child, &.{ "state", "status" });
    const state = b.fallback(child_state, b.fallback(e.Status, t.string(args, &.{ "status", "state" })));
    const actual_model = b.fallback(t.string(child, &.{"model"}), b.fallback(model, t.string(doc.root, &.{"model"})));
    const named = b.fallback(role, t.string(child, &.{ "role", "title", "nickname", "agentNickname" }));
    const native_spawn = std.ascii.startsWithIgnoreCase(e.Title, "collab:");
    return .{
        .runtime = b.fallback(t.string(child, &.{ "agent", "runtime" }), b.fallback(runtime, runtimeFrom(e, actual_model))),
        .role = b.fallback(named, if (t.nameIs(e.Kind, "subagent") and !t.nameIs(e.Title, "subagent")) e.Title else t.preview(prompt)),
        .model = actual_model,
        .effort = b.fallback(t.string(child, &.{"effort"}), b.fallback(effort, t.string(doc.root, &.{"reasoningEffort"}))),
        .status = if ((e.ExitCode orelse 0) != 0 or statusOf(e.Status, true) == .failed)
            .failed
        else if (live and native_spawn and receiver.len > 0 and child_state.len == 0 and summary.len == 0)
            .running
        else
            statusOf(state, live and (e.EndedAt.len == 0 or child_state.len > 0)),
        .step_count = @max(available, t.number(args, &.{ "_stepCount", "step_count", "childCount" })),
        .steps = steps.items,
        .prompt = prompt,
        .summary = summary,
        .started_at = b.fallback(t.string(child, &.{"startedAt"}), e.StartedAt),
        .ended_at = b.fallback(t.string(child, &.{ "endedAt", "finishedAt" }), if (native_spawn or child_state.len > 0) "" else e.EndedAt),
        .thread_id = b.fallback(t.string(child, &.{"threadId"}), b.fallback(t.string(args, &.{ "childThreadId", "workerThreadId" }), receiver)),
        .run_id = t.string(child, &.{"runId"}),
    };
}

// Index only wait events, once per changed timeline. Keep row numbers, not
// parsed strings that could outlive the snapshot or the frame's scratch arena.
pub const Reports = struct {
    sources: std.AutoHashMapUnmanaged(u64, usize) = .empty,
    signature: u64 = 0,

    fn key(run: []const u8, id: []const u8) u64 {
        return b.keyId(b.keyId(b.id("child.report"), run), id);
    }

    fn records(a: A, row: b.p.Entry) ![]const V {
        const doc = try t.payload(a, row.Text);
        const raw = b.fallback(row.OutputTail, b.fallback(doc.trailing, row.OutputHead));
        return childrenFrom(a, if (raw.len == 0) doc.root else (try t.payload(a, raw)).root, 0);
    }

    pub fn update(self: *Reports, a: A, temp: A, entries: []const b.p.Entry, start: usize) !void {
        if (start == 0) self.sources.clearRetainingCapacity() else {
            var it = self.sources.iterator();
            while (it.next()) |kv| {
                if (kv.value_ptr.* >= start) self.sources.removeByPtr(kv.key_ptr);
            }
        }
        var sig: u64 = 0;
        for (entries[start..], start..) |row, i| {
            if (!b.same(row.Kind, "tool")) continue;
            if (std.ascii.endsWithIgnoreCase(row.Title, "subagent_status") or std.ascii.endsWithIgnoreCase(row.Title, "subagent_wait")) {
                for (try records(temp, row)) |child| {
                    const id = t.string(child, &.{"threadId"});
                    if (id.len > 0) try self.sources.put(a, key(row.RunID, id), i);
                }
                sig = b.keyId(b.keyId(b.keyId(sig, row.Text), row.OutputHead), row.OutputTail);
                continue;
            }
            if (!isAgentWait(row.Title)) continue;
            const states = t.field((try t.payload(temp, row.Text)).root, &.{"agentsStates"});
            if (states != .object) continue;
            sig = b.keyId(sig, row.Text);
            for (states.object.keys(), states.object.values()) |id, state| {
                if (id.len == 0 or t.string(state, &.{"status"}).len == 0) continue;
                try self.sources.put(a, key(row.RunID, id), i);
            }
        }
        self.signature = sig;
    }

    pub fn resolve(self: *const Reports, a: A, entries: []const b.p.Entry, run: []const u8, live: bool, data: *SubagentData) !void {
        if (data.thread_id.len == 0 or data.status == .failed) return;
        const index = self.sources.get(key(run, data.thread_id)) orelse return;
        if (index >= entries.len) return;
        const states = t.field((try t.payload(a, entries[index].Text)).root, &.{"agentsStates"});
        const state = if (states == .object) states.object.get(data.thread_id) orelse return else blk: {
            for (try records(a, entries[index])) |record| {
                if (b.same(t.string(record, &.{"threadId"}), data.thread_id)) break :blk record;
            }
            return;
        };
        data.status = statusOf(t.string(state, &.{ "status", "state" }), live);
        data.summary = b.fallback(output(state, 0), data.summary);
        data.ended_at = b.fallback(t.string(state, &.{ "endedAt", "finishedAt" }), data.ended_at);
    }
};

pub fn conversation(f: *b.Frame, a: A, e: b.p.Entry, live: bool, detailed: bool) !SubagentData {
    var data = try parseAgent(a, e, live, detailed);
    try f.s.timeline.agent_reports.resolve(a, f.store.timeline, e.RunID, live, &data);
    return data;
}

pub fn childThread(f: *b.Frame, id: []const u8) ?b.p.Thread {
    if (id.len == 0 or b.same(id, f.store.active_thread)) return null;
    for (f.snap.Threads orelse &.{}) |th| {
        if (b.same(th.ID, id)) return th;
    }
    return null;
}

fn workerData(f: *b.Frame, task: b.p.Task) SubagentData {
    const worker = childThread(f, task.WorkerThreadID);
    var data = SubagentData{
        .runtime = if (worker) |th| th.Runtime else "",
        .role = b.fallback(task.Title, if (worker) |th| th.Title else f.s.tr("Worker", "子智能体")),
        .model = if (worker) |th| th.Model else "",
        .effort = "",
        .status = if (activeTask(task)) .running else statusOf(task.State, t.oneOf(task.State, &.{ "queued", "ready", "blocked", "waiting", "pending", "human_wait" })),
        .prompt = b.fallback(task.Request, task.Contract),
        .summary = task.Detail,
        .step_count = 0,
        .steps = &.{},
        .thread_id = task.WorkerThreadID,
        .run_id = task.WorkerRunID,
    };
    for (f.snap.Runs orelse &.{}) |run| {
        if (run.ID.len > 0 and b.same(run.ID, data.run_id) and b.same(run.ThreadID, data.thread_id)) {
            data.started_at = run.StartedAt;
            data.ended_at = run.FinishedAt;
            data.prompt = b.fallback(data.prompt, run.Input);
            data.summary = b.fallback(run.Detail, data.summary);
            data.status = statusOf(run.State, run.FinishedAt.len == 0);
            break;
        }
    }
    return data;
}

// A worker can be reused. Only the requested run may contribute a prompt,
// tool traces or a reply. Keep the native entry intact for output/diff views.
pub fn withHistory(f: *b.Frame, input: SubagentData) !SubagentData {
    if (input.run_id.len == 0 or input.thread_id.len == 0 or b.same(input.thread_id, f.store.active_thread)) return input;
    const other = f.snap.ExtraTimelines orelse return input;
    const history = other.map.get(input.thread_id) orelse return input;
    const entries = history.Entries orelse return input;
    const a = f.c.temp();
    var data = input;
    var rows: std.ArrayList(ChildStep) = .empty;
    for (entries) |e| {
        if (!b.same(e.RunID, input.run_id)) continue;
        if (b.same(e.Kind, "user")) {
            data.prompt = b.fallback(e.Text, data.prompt);
        } else if (t.oneOf(e.Kind, &.{ "assistant", "reasoning", "tool", "subagent", "trace" })) {
            try rows.append(a, .{ .entry = e, .tool = try t.classifyIn(a, e) });
        }
    }
    if (rows.getLastOrNull()) |last| {
        if (b.same(last.entry.Kind, "assistant") and last.entry.Text.len != 0) {
            data.summary = last.entry.Text;
            _ = rows.pop();
        }
    }
    if (rows.items.len >= data.steps.len) {
        data.steps = rows.items;
        data.step_count = @max(data.step_count, rows.items.len);
    }
    return data;
}

fn drawerConversation(f: *b.Frame, key: u64, r: b.R, source: b.chat.AgentSource) !?f32 {
    const d = &f.s.subagent_drawer;
    const header = try source.identity(f);
    if (!matchesRunner(d.runner_filter, b.fallback(header.runtime, f.thread.Runtime)) or !matchesStatus(d.status_filter, header.status)) return null;
    var expanded = d.expanded.contains(key);
    const height = try b.chat.agentCard(f, key, r, source, header, &expanded);
    if (expanded != d.expanded.contains(key)) {
        if (expanded) try d.expanded.put(f.s.allocator, key, {}) else _ = d.expanded.remove(key);
    }
    return height;
}

pub const BrandList = struct {
    ids: [3][]const u8 = @splat(""),
    len: usize = 0,

    pub fn add(list: *BrandList, runtime: []const u8, unique: bool) void {
        // canonicalRuntimeId returns stable built-in IDs; parsed event strings belong to the snapshot arena.
        const id = b.p.canonicalRuntimeId(runtime);
        if (unique) for (list.ids[0..list.len]) |other| {
            if (b.same(other, id)) return;
        };
        if (list.len == list.ids.len) return;
        list.ids[list.len] = id;
        list.len += 1;
    }
};

pub fn paintBrand(c: *b.C, runtime: []const u8, area: b.R) !void {
    if (area.intersect(c.layer.clip).isEmpty()) return;
    if (runtime.len == 0) return b.live_shimmer.paintGlyph(c, .bot, area, c.palette.icon_muted);
    const before = c.scene.items.items.len;
    try c.runtimeBrand(runtime, area, null);
    if (c.scene.items.items.len > before) c.scene.items.items[c.scene.items.items.len - 1].i.rect = c.pixels(area);
}

pub fn paintSubagentAvatar(f: *b.Frame, slot: b.R, runtime: []const u8, moving: bool) !void {
    const c = f.c;
    if (slot.intersect(c.layer.clip).isEmpty()) return;
    const center = b.live_shimmer.centered;
    try c.box(center(slot, 14), 7, c.palette.panel_opaque);
    try paintBrand(c, runtime, center(slot, 9.5));
    const ink = c.palette.run_accent;
    try c.border(center(slot, 15.8), 7.9, @splat(0), b.ui.theme.withAlpha(ink, 0.20), 1.4);
    const turn: f32 = if (moving and !c.paused() and !c.instant_transition) blk: {
        if (!c.paused()) c.animateAmbient();
        break :blk @floatCast(@mod(c.workbench_time, 0.9) / 0.9);
    } else 0;
    const cx = slot.x + slot.w / 2;
    const cy = slot.y + slot.h / 2;
    const angle = turn * 2 * std.math.pi;
    // A conic gradient confined to a 1.6 DIP border gives the short arc a
    // continuous angular phase, including at fractional display scales.
    const outer: f32 = 8.7;
    try c.scene.conicBorder(c.pixels(center(slot, outer * 2)), outer * c.scale, 1.6 * c.scale, angle, &.{
        .{ .at = 0, .color = ink },           .{ .at = 0.275, .color = ink },
        .{ .at = 0.275, .color = @splat(0) }, .{ .at = 1, .color = @splat(0) },
    });
    for ([_]f32{ angle, angle + 0.55 * std.math.pi }) |a| {
        try c.box(rect(cx + 7.9 * @sin(a) - 0.8, cy - 7.9 * @cos(a) - 0.8, 1.6, 1.6), 0.8, ink);
    }
}

pub const Identity = struct {
    runtime: []const u8,
    title: []const u8,
    model: []const u8,
    status: Status,
};

pub fn identity(a: A, data: SubagentData) !Identity {
    return .{
        .runtime = data.runtime,
        .title = data.role,
        .model = if (data.model.len > 0 and data.effort.len > 0)
            try std.fmt.allocPrint(a, "{s} · {s}", .{ data.model, data.effort })
        else
            b.fallback(data.model, data.effort),
        .status = data.status,
    };
}

pub const RunnerFilter = enum { all, claude, codex, agy, pi, dim, opencode };
pub const StatusFilter = enum { all, running, completed, failed };

pub const DrawerState = struct {
    open: bool = false,
    runner_filter: RunnerFilter = .all,
    status_filter: StatusFilter = .all,
    expanded: std.AutoHashMapUnmanaged(u64, void) = .empty,
    scroll_y: f32 = 0,
    content_h: f32 = 0,
    slide_serial: ?u64 = null,
    slide: f32 = 0,

    pub fn deinit(self: *DrawerState, a: A) void {
        self.expanded.deinit(a);
        self.* = .{};
    }
};

pub const isSubagentEntry = b.p.Entry.isSubagentEntry;
pub const isPeerMessage = b.p.Entry.isPeerMessage;

pub fn isAgentWait(title: []const u8) bool {
    return t.oneOf(title, &.{ "wait", "wait_agent", "collab:wait", "collab:waitAgent", "subagent_wait" });
}

pub fn activeTask(task: b.p.Task) bool {
    return t.oneOf(task.State, &.{ "implementing", "verifying", "reviewing", "running", "in_progress", "active" });
}

pub fn taskInThread(task: b.p.Task, id: []const u8) bool {
    return id.len != 0 and (b.same(task.SourceThreadID, id) or b.same(task.TargetThreadID, id) or b.same(task.WorkerThreadID, id));
}

pub fn hasRunningChild(f: *const b.Frame, run: b.p.Run, entries: []const b.p.Entry) bool {
    for (entries) |child| {
        if (b.same(child.RunID, run.ID) and child.EndedAt.len == 0 and isSubagentEntry(child) and !isAgentControl(child) and statusOf(child.Status, true) == .running) return true;
    }
    for (f.snap.Tasks orelse &.{}) |task| {
        if (taskInThread(task, run.ThreadID) and activeTask(task)) return true;
    }
    return false;
}

pub const isAgentControl = b.p.Entry.isAgentControl;

pub fn countForThread(f: *const b.Frame) usize {
    var count = f.store.timeline_agent_count;
    const tid = f.store.active_thread;
    if (tid.len > 0) {
        for (f.snap.Tasks orelse &.{}) |task| {
            if (b.same(task.SourceThreadID, tid) or b.same(task.TargetThreadID, tid) or b.same(task.WorkerThreadID, tid)) count += 1;
        }
    }
    return count;
}

fn matchesRunner(filter: RunnerFilter, runtime: []const u8) bool {
    if (filter == .all) return true;
    const canon = b.p.canonicalRuntimeId(runtime);
    return switch (filter) {
        .all => true,
        .claude => b.same(canon, "claude"),
        .codex => b.same(canon, "codex"),
        .agy => b.same(canon, "agy"),
        .pi => b.same(canon, "pi"),
        .dim => b.same(canon, "dim"),
        .opencode => b.same(canon, "opencode"),
    };
}

fn matchesStatus(filter: StatusFilter, status: Status) bool {
    return switch (filter) {
        .all => true,
        .running => status == .running,
        .completed => status == .completed,
        .failed => status == .failed or status == .interrupted,
    };
}

fn taskTone(state: []const u8) b.w.Tone {
    if (b.contains(state, "run") or b.contains(state, "progress") or b.contains(state, "active")) return .run;
    if (b.contains(state, "fail") or b.contains(state, "err") or b.contains(state, "reject")) return .danger;
    if (b.contains(state, "done") or b.contains(state, "complet") or b.contains(state, "approv") or b.contains(state, "pass")) return .success;
    if (b.contains(state, "wait") or b.contains(state, "queue") or b.contains(state, "review")) return .warning;
    return .neutral;
}

fn jumpToEntry(f: *b.Frame, entry_index: usize) void {
    const s = &f.s.timeline;
    const history_offset: usize = @intFromBool(s.history_slot);
    for (s.segments.items, 0..) |seg, si| {
        if (entry_index >= seg.start and entry_index < seg.end) {
            s.list.following_bottom = false;
            s.list.scrollTo(@max(0, s.list.rowOffset(si + history_offset) - 24));
            s.navigator.triggerFlash(seg.key, f.c.workbench_time);
            f.c.requestFrame();
            return;
        }
    }
}

const DrawerLayout = struct {
    panel: b.R,
    conversation: b.R,
    bottom: bool,
};

fn drawerLayout(stage: b.R, island_height: f32, progress: f32) DrawerLayout {
    const available = stage.w - 652 - 10;
    if (available >= 340) {
        const width = @min(412, available);
        return .{
            .panel = rect(stage.right() - width * progress, stage.y, width, stage.h),
            .conversation = rect(stage.x, stage.y, stage.w - (width + 10) * progress, stage.h),
            .bottom = false,
        };
    }
    const height = std.math.clamp(island_height * 0.42, 200, @max(200, @min(380, island_height - 280)));
    return .{
        .panel = rect(stage.x, stage.bottom() - height * progress, stage.w, height),
        .conversation = rect(stage.x, stage.y, stage.w, @max(0, stage.h - height * progress)),
        .bottom = true,
    };
}

fn drawerProgress(f: *b.Frame) !f32 {
    const c = f.c;
    const d = &f.s.subagent_drawer;
    if (d.slide_serial == c.serial) return d.slide;
    if (d.open and c.layout.focus_trap == null) {
        for (c.events.items) |ev| {
            if (ev.input == .key and ev.input.key.code == .escape) {
                d.open = false;
                c.requestFrame();
                break;
            }
        }
    }
    d.slide = try c.tween(b.id("subagent.drawer.slide"), if (d.open) 1.0 else 0.0, if (d.open) 0.220 else 0.175, .softEase);
    d.slide_serial = c.serial;
    return d.slide;
}

pub fn conversationRect(f: *b.Frame, stage: b.R) !b.R {
    return drawerLayout(stage, f.s.stage_rect.h, try drawerProgress(f)).conversation;
}

pub fn paintDrawer(f: *b.Frame, stage: b.R) !void {
    const c = f.c;
    const d = &f.s.subagent_drawer;
    const slide = try drawerProgress(f);
    if (!d.open and slide <= 0.005) return;
    if (stage.isEmpty()) return;
    const layout = drawerLayout(stage, f.s.stage_rect.h, slide);
    const panel = layout.panel;
    const p = c.palette;

    try c.pushOverlay(null, false);
    defer c.popOverlay();
    c.layer.interactive = d.open;

    try c.scene.pushClip(c.pixels(stage), 13 * c.scale);
    defer c.scene.popClip() catch unreachable;

    const panel_first_item = c.scene.items.items.len;
    const panel_first_clip = c.scene.clips.items.len;
    defer {
        const panel_op = std.math.clamp(slide * 1.15, 0.0, 1.0);
        if (panel_op < 0.999) {
            c.scene.applyPoseAndOpacity(panel_first_item, panel_first_clip, 0, 0, 1, 1, 0, 0, panel_op);
        }
    }

    try c.region(b.id("subagent.drawer.bg"), panel, false, .default);
    if (layout.bottom) {
        try c.box(panel, 0, p.panel_opaque);
        try c.box(rect(panel.x, panel.y, panel.w, 1), 0, b.ui.theme.withAlpha(b.ui.glass.liquidGlassBorder(p), 0.75));
    } else try b.ui.glass.paintIslandGlass(c, panel, 14, .right_island);
    try c.scene.pushClip(c.pixels(panel.inset(.all(1))), if (layout.bottom) 0 else 13 * c.scale);
    defer c.scene.popClip() catch unreachable;

    // Header
    const head = rect(panel.x + 12, panel.y + 10, panel.w - 24, 30);
    const total = countForThread(f);
    try c.icon(.users, rect(head.x, head.y + 7, 15, 15), p.accent);
    const title_lbl = try std.fmt.allocPrint(c.temp(), "{s} · {d}", .{ f.s.tr("Subagents & Tasks", "子智能体与任务"), total });
    try c.labelWeight(rect(head.x + 22, head.y, head.w - 54, head.h), title_lbl, 13.5, .semibold, p.text, false);
    if ((try b.w.iconButton(c, b.id("subagent.drawer.close"), rect(head.right() - 26, head.y + 2, 26, 26), .x, .{ .tooltip = f.s.tr("Close", "关闭") })).clicked) {
        d.open = false;
        c.requestFrame();
    }

    // Runner filter strip
    var y = head.bottom() + 8;
    const runner_opts = [_]struct { f: RunnerFilter, en: []const u8, zh: []const u8 }{
        .{ .f = .all, .en = "All", .zh = "全部" },
        .{ .f = .claude, .en = "Claude", .zh = "Claude" },
        .{ .f = .codex, .en = "Codex", .zh = "Codex" },
        .{ .f = .agy, .en = "AGY", .zh = "AGY" },
        .{ .f = .pi, .en = "Pi", .zh = "Pi" },
        .{ .f = .dim, .en = "Dim", .zh = "Dim" },
        .{ .f = .opencode, .en = "OpenCode", .zh = "OpenCode" },
    };
    var fx = panel.x + 12;
    var runner_rects: [runner_opts.len]?b.R = @splat(null);
    var runner_hits: [runner_opts.len]b.w.Interaction = @splat(.{});
    var runner_active_rect: ?b.R = null;
    for (runner_opts, 0..) |opt, i| {
        const lbl = f.s.tr(opt.en, opt.zh);
        const pw = 16 + try b.textWidth(c, lbl, 11, .medium);
        if (fx + pw > panel.right() - 12 and i > 0) {
            fx = panel.x + 12;
            y += 26;
        }
        const pr = rect(fx, y, pw, 22);
        const hit = try c.control(b.w.childId(b.id("subagent.filter.runner"), i), pr, true);
        if (hit.clicked) {
            d.runner_filter = opt.f;
            c.requestFrame();
        }
        runner_rects[i] = pr;
        runner_hits[i] = hit;
        fx += pw + 4;
    }
    for (runner_opts, 0..) |opt, i| {
        const pr = runner_rects[i] orelse continue;
        if (d.runner_filter == opt.f) {
            runner_active_rect = pr;
        } else {
            try c.border(pr, 11, if (runner_hits[i].hovered) p.surface_hover else p.surface, p.border_subtle, 1);
        }
    }
    if (runner_active_rect) |sel| {
        var pill = try c.elasticPillFor(b.id("subagent.filter.runner.pill"), @backingInt(d.runner_filter), rect(sel.x - panel.x, sel.y - panel.y, sel.w, sel.h), true, 0.10, c.focus_visible);
        pill.x += panel.x;
        pill.y += panel.y;
        try b.ui.glass.paintLiquidActivePill(c, pill, 11, 1);
    }
    for (runner_opts, 0..) |opt, i| {
        const pr = runner_rects[i] orelse continue;
        const active = d.runner_filter == opt.f;
        try c.labelWeight(pr, f.s.tr(opt.en, opt.zh), 11, .medium, if (active) p.accent else p.text_muted, true);
    }

    // Status filter strip
    y += 28;
    const status_opts = [_]struct { f: StatusFilter, en: []const u8, zh: []const u8 }{
        .{ .f = .all, .en = "All states", .zh = "全部状态" },
        .{ .f = .running, .en = "Running", .zh = "运行中" },
        .{ .f = .completed, .en = "Done", .zh = "已完成" },
        .{ .f = .failed, .en = "Failed", .zh = "失败" },
    };
    fx = panel.x + 12;
    var status_rects: [status_opts.len]?b.R = @splat(null);
    var status_hits: [status_opts.len]b.w.Interaction = @splat(.{});
    var status_active_rect: ?b.R = null;
    for (status_opts, 0..) |opt, i| {
        const lbl = f.s.tr(opt.en, opt.zh);
        const pw = 16 + try b.textWidth(c, lbl, 11, .medium);
        if (fx + pw > panel.right() - 12 and i > 0) {
            fx = panel.x + 12;
            y += 26;
        }
        const pr = rect(fx, y, pw, 22);
        const hit = try c.control(b.w.childId(b.id("subagent.filter.status"), i), pr, true);
        if (hit.clicked) {
            d.status_filter = opt.f;
            c.requestFrame();
        }
        status_rects[i] = pr;
        status_hits[i] = hit;
        fx += pw + 4;
    }
    for (status_opts, 0..) |opt, i| {
        const pr = status_rects[i] orelse continue;
        if (d.status_filter == opt.f) {
            status_active_rect = pr;
        } else {
            try c.border(pr, 11, if (status_hits[i].hovered) p.surface_hover else p.surface, p.border_subtle, 1);
        }
    }
    if (status_active_rect) |sel| {
        var pill = try c.elasticPillFor(b.id("subagent.filter.status.pill"), @backingInt(d.status_filter), rect(sel.x - panel.x, sel.y - panel.y, sel.w, sel.h), true, 0.10, c.focus_visible);
        pill.x += panel.x;
        pill.y += panel.y;
        try b.ui.glass.paintLiquidActivePill(c, pill, 11, 1);
    }
    for (status_opts, 0..) |opt, i| {
        const pr = status_rects[i] orelse continue;
        const active = d.status_filter == opt.f;
        try c.labelWeight(pr, f.s.tr(opt.en, opt.zh), 11, .medium, if (active) p.accent else p.text_muted, true);
    }

    y += 28;
    try c.box(rect(panel.x + 12, y, panel.w - 24, 1), 0, p.border_subtle);
    y += 8;

    const body = rect(panel.x + 10, y, panel.w - 20, @max(0, panel.bottom() - y - 10));
    if (body.isEmpty()) return;
    const scroll_id = b.id("subagent.drawer.scroll");
    c.layer.wheel = scroll_id;
    var scroll_delta: f32 = 0;
    for (c.events.items) |ev| {
        if (ev.target == scroll_id and ev.input == .scroll) {
            scroll_delta += ev.input.scroll.dy;
        }
    }
    if (d.content_h > 0) {
        d.scroll_y = std.math.clamp(d.scroll_y + scroll_delta, 0, @max(0, d.content_h - body.h));
    } else {
        d.scroll_y = @max(0, d.scroll_y + scroll_delta);
    }
    const painted_scroll = d.scroll_y;
    try c.scene.pushClip(c.pixels(body), 0);
    defer c.scene.popClip() catch unreachable;
    const old_clip = c.layer.clip;
    c.layer.clip = old_clip.intersect(body);
    defer c.layer.clip = old_clip;
    const first_item = c.scene.items.items.len;
    const first_clip = c.scene.clips.items.len;

    var cy = body.y - painted_scroll;
    var rendered: usize = 0;

    // 1. Task / handoff status cards
    const tid = f.store.active_thread;
    for (f.snap.Tasks orelse &.{}, 0..) |task, ti| {
        if (tid.len > 0 and !b.same(task.SourceThreadID, tid) and !b.same(task.TargetThreadID, tid) and !b.same(task.WorkerThreadID, tid)) continue;
        if (task.WorkerThreadID.len != 0 and !b.same(task.WorkerThreadID, tid)) {
            const data = workerData(f, task);
            const key = b.keyId(b.keyId(b.id("subagent.worker"), tid), b.fallback(task.ID, task.WorkerThreadID));
            cy += 8 + (try drawerConversation(f, key, rect(body.x + 2, cy, body.w - 4, 0), .{ .parsed = data }) orelse continue);
            rendered += 1;
            continue;
        }
        const card_r = rect(body.x + 2, cy, body.w - 4, 60);
        if (!card_r.intersect(body).isEmpty()) {
            try b.w.sectionCard(c, card_r, .{ .radius = 10 });
            const st_lbl = b.fallback(task.State, f.s.tr("Queued", "排队中"));
            const bw = @min(96, 16 + try b.textWidth(c, st_lbl, 10.5, .medium));
            try b.w.badge(c, rect(card_r.right() - bw - 8, card_r.y + 8, bw, 19), st_lbl, taskTone(task.State));
            try c.icon(.list_todo, rect(card_r.x + 9, card_r.y + 10, 14, 14), p.accent);
            try c.labelWeight(rect(card_r.x + 28, card_r.y + 6, @max(0, card_r.w - bw - 42), 22), b.fallback(task.Title, task.ID), 12.5, .medium, p.text, false);
            const sub = if (task.Attempt > 0)
                try std.fmt.allocPrint(c.temp(), "#{d} · {s}", .{ task.Attempt, b.fallback(task.Detail, task.Contract) })
            else
                b.fallback(task.Detail, b.fallback(task.Contract, task.Request));
            try c.label(rect(card_r.x + 28, card_r.y + 30, card_r.w - 38, 22), sub, 11.5, p.text_muted, false);
        }
        cy += 68;
        rendered += 1;
        _ = ti;
    }

    // 2. Subagent cards & peer message bubbles from timeline
    for (f.store.timeline, 0..) |e, ei| {
        if (isPeerMessage(e)) {
            const doc = try t.payload(c.temp(), e.Text);
            const recipient = b.fallback(t.string(doc.args, &.{ "Recipient", "recipient", "to", "target" }), e.Title);
            const msg = b.fallback(t.string(doc.args, &.{ "Message", "message", "text", "content", "body" }), b.fallback(doc.trailing, e.Text));
            const bubble_h: f32 = 58;
            const br = rect(body.x + 2, cy, body.w - 4, bubble_h);
            if (!br.intersect(body).isEmpty()) {
                try c.border(br, 10, b.ui.theme.withAlpha(p.info, 0.08), b.ui.theme.withAlpha(p.info, 0.28), 1);
                try c.icon(.message_square, rect(br.x + 9, br.y + 9, 13, 13), p.info);
                const head_lbl = try std.fmt.allocPrint(c.temp(), "{s} → {s}", .{ f.s.tr("Peer", "协作消息"), recipient });
                try c.labelWeight(rect(br.x + 26, br.y + 5, br.w - 86, 20), head_lbl, 11.5, .medium, p.info, false);
                const jump_r = rect(br.right() - 56, br.y + 5, 48, 20);
                if ((try b.w.button(c, b.keyId(b.id("subagent.peer.jump"), std.mem.asBytes(&ei)), jump_r, .{ .label = f.s.tr("Jump", "定位"), .variant = .ghost })).clicked) {
                    jumpToEntry(f, ei);
                }
                try c.label(rect(br.x + 10, br.y + 28, br.w - 20, 24), t.firstLine(msg), 12, p.text, false);
            }
            cy += bubble_h + 8;
            rendered += 1;
            continue;
        }
        if (!isSubagentEntry(e) or isAgentControl(e)) continue;
        const live_entry = b.chat.activeEntry(f, e, ei);
        const key = b.w.childId(b.id("subagent.drawer.item"), b.chat.entryKey(tid, e));
        const card_h = try drawerConversation(f, key, rect(body.x + 2, cy, body.w - 4, 0), .{ .row = .{ .entry = e, .active = live_entry } }) orelse continue;
        // Jump-to-timeline strip right under the card
        const jump_bar = rect(body.x + 2, cy + card_h + 2, body.w - 4, 22);
        const jlbl = f.s.tr("Jump to timeline", "定位到时间线");
        const jw = 24 + try b.textWidth(c, jlbl, 11, .medium);
        const jr = rect(jump_bar.right() - jw, jump_bar.y, jw, 20);
        const jhit = try c.control(b.keyId(key, "jump"), jr, true);
        if (jhit.hovered or jhit.focused) try c.box(jr, 6, p.surface_hover);
        try c.icon(.locate_fixed, rect(jr.x + 4, jr.y + 4, 12, 12), p.accent);
        try c.labelWeight(rect(jr.x + 19, jr.y, jw - 21, 20), jlbl, 11, .medium, p.accent, false);
        if (jhit.clicked) jumpToEntry(f, ei);

        cy += card_h + 30;
        rendered += 1;
    }

    if (rendered == 0) {
        try c.label(rect(body.x + 12, body.y + 24, body.w - 24, 28), f.s.tr("No matching subagents or tasks", "暂无匹配的子智能体或任务"), 12.5, p.text_subtle, true);
    }
    const content_h = cy + painted_scroll - body.y;
    d.content_h = content_h;
    const max_scroll = @max(0, content_h - body.h);
    if (d.scroll_y > max_scroll) {
        const dy = (painted_scroll - max_scroll) * c.scale;
        if (@abs(dy) > 0.01) c.scene.applyPoseAndOpacity(first_item, first_clip, 0, dy, 1, 1, 0, 0, 1);
        d.scroll_y = max_scroll;
        c.requestFrame();
    }
}

test "subagent drawer reserves the conversation and slides by its own size" {
    const stage = rect(20, 40, 1001, 760);
    const slide = drawerLayout(stage, 800, 0.5);
    try std.testing.expect(slide.bottom);
    try std.testing.expectEqual(@as(f32, 336), slide.panel.h);
    try std.testing.expectEqual(stage.w, slide.panel.w);
    try std.testing.expectEqual(stage.bottom() - 168, slide.panel.y);
    try std.testing.expectEqual(slide.panel.y, slide.conversation.bottom());
    const dock = drawerLayout(rect(0, 0, 1002, 600), 600, 1);
    try std.testing.expect(!dock.bottom);
    try std.testing.expectEqual(@as(f32, 652), dock.conversation.w);
    try std.testing.expectEqual(@as(f32, 340), dock.panel.w);
}

test "subagent runner filter and runtime name include OpenCode" {
    try std.testing.expect(matchesRunner(.opencode, "opencode"));
    try std.testing.expect(matchesRunner(.opencode, "oc"));
    try std.testing.expect(!matchesRunner(.opencode, "codex"));
    try std.testing.expectEqualStrings("opencode", runtimeFrom(.{ .Title = "opencode" }, ""));
}
