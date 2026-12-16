//! Subagent data parsing and ChatGPT-style right-hand Side Chat panel.
//! Renders the selected subagent using the exact same main-chat conversation
//! primitives (user bubbles, turn headers, thinking/reasoning blocks, live tool
//! rows with inline diff/read/shell inspection, Markdown prose, and follow-up
//! messaging for live child threads).
const std = @import("std");
const b = @import("mod.zig");
const t = @import("tool_classify.zig");
const rect = b.rect;
const A = std.mem.Allocator;
const V = std.json.Value;
const Editor = b.core.editor_core.EditorCore;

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
    if (e.Runtime.len > 0) return b.p.canonicalRuntimeId(e.Runtime);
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
    const raw_root = if (raw_result.len > 0) (try t.payload(a, raw_result)).root else V.null;
    var child = try childRecord(a, doc.root);
    if (child == .null) child = try childRecord(a, args);
    if (child == .null and raw_root != .null) child = try childRecord(a, raw_root);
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
        .thread_id = b.fallback(
            t.string(child, &.{ "threadId", "childThreadId", "workerThreadId" }),
            b.fallback(
                t.string(args, &.{ "childThreadId", "workerThreadId", "threadId" }),
                b.fallback(
                    t.string(doc.root, &.{ "childThreadId", "workerThreadId", "threadId" }),
                    b.fallback(t.string(raw_root, &.{ "childThreadId", "workerThreadId", "threadId" }), receiver),
                ),
            ),
        ),
        .run_id = b.fallback(t.string(child, &.{"runId"}), t.string(raw_root, &.{"runId"})),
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

pub fn childThread(f: *const b.Frame, id: []const u8) ?b.p.Thread {
    if (id.len == 0 or b.same(id, f.store.active_thread)) return null;
    for (f.snap.Threads orelse &.{}) |th| {
        if (b.same(th.ID, id)) return th;
    }
    return null;
}

fn activeChildRun(f: *const b.Frame, thread_id: []const u8) ?b.p.Run {
    if (thread_id.len == 0) return null;
    for (f.store.active_runs) |run| {
        if (b.same(run.ThreadID, thread_id)) return run;
    }
    return null;
}

fn workerData(f: *const b.Frame, task: b.p.Task) SubagentData {
    const worker = childThread(f, task.WorkerThreadID);
    var data = SubagentData{
        .runtime = if (worker) |th| th.Runtime else "",
        .role = b.fallback(task.Title, if (worker) |th| th.Title else f.s.tr("Subagent", "子智能体")),
        .model = if (worker) |th| th.Model else "",
        .effort = if (worker) |th| th.Effort else "",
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

pub const BrandList = struct {
    ids: [3][]const u8 = @splat(""),
    len: usize = 0,

    pub fn add(list: *BrandList, runtime: []const u8, unique: bool) void {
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

pub const DrawerState = struct {
    open: bool = false,
    selected_key: u64 = 0,
    preferred_run_hash: u64 = 0,
    width: f32 = 432,
    scroll_y: f32 = 0,
    content_h: f32 = 0,
    following_bottom: bool = true,
    last_selected_key: u64 = 0,
    last_content_h: f32 = 0,
    tab_scroll_x: f32 = 0,
    slide_serial: ?u64 = null,
    slide: f32 = 0,
    followup_input: Editor,
    /// Live child-thread timeline loaded by Desktop (`history` RPC) when viewing a real child thread.
    child_thread_id: []const u8 = "",
    child_entries: []const b.p.Entry = &.{},
    /// Owned copy of the child thread ID currently desired by the open Side Chat panel (observed by Desktop).
    wanted_child_thread_buf: [160]u8 = undefined,
    wanted_child_thread_len: usize = 0,

    pub fn wantedChildThread(self: *const DrawerState) []const u8 {
        return self.wanted_child_thread_buf[0..self.wanted_child_thread_len];
    }

    pub fn setWantedChildThread(self: *DrawerState, id: []const u8) void {
        const n = @min(id.len, self.wanted_child_thread_buf.len);
        if (n > 0) @memcpy(self.wanted_child_thread_buf[0..n], id[0..n]);
        self.wanted_child_thread_len = n;
    }

    pub fn init(a: A) !DrawerState {
        return .{
            .followup_input = try Editor.init(a, .{ .multiline = true }),
        };
    }

    pub fn deinit(self: *DrawerState, a: A) void {
        _ = a;
        self.followup_input.deinit();
        self.open = false;
        self.selected_key = 0;
        self.child_thread_id = "";
        self.child_entries = &.{};
        self.wanted_child_thread_len = 0;
    }

    pub fn resetForThreadSwitch(self: *DrawerState) void {
        self.open = false;
        self.selected_key = 0;
        self.preferred_run_hash = 0;
        self.scroll_y = 0;
        self.content_h = 0;
        self.last_content_h = 0;
        self.last_selected_key = 0;
        self.following_bottom = true;
        self.tab_scroll_x = 0;
        self.child_thread_id = "";
        self.child_entries = &.{};
        self.wanted_child_thread_len = 0;
        self.followup_input.setText("") catch {};
    }
};

pub fn focusItem(f: *b.Frame, key: u64) void {
    const d = &f.s.subagent_drawer;
    d.open = true;
    d.selected_key = key;
    d.preferred_run_hash = 0;
    d.following_bottom = true;
}

pub fn toggleForRun(f: *b.Frame, run_id: []const u8) void {
    const d = &f.s.subagent_drawer;
    const rh = if (run_id.len > 0) b.keyId(b.id("side.run"), run_id) else 0;
    if (d.open and (rh == 0 or d.preferred_run_hash == rh or countForThread(f) <= 1)) {
        d.open = false;
        return;
    }
    d.open = true;
    d.preferred_run_hash = rh;
    d.selected_key = 0;
    d.following_bottom = true;
}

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

pub const Stats = struct {
    count: usize = 0,
    running: bool = false,
};

pub fn statsForStore(store: *const b.Store) Stats {
    const snap: b.p.Snapshot = if (store.snapshot) |sn| sn.value else .{};
    const tid = store.active_thread;
    var count = store.timeline_agent_count;
    var running = false;
    for (store.timeline) |e| {
        if (e.EndedAt.len == 0 and isSubagentEntry(e) and !isAgentControl(e) and statusOf(e.Status, true) == .running) {
            running = true;
            break;
        }
    }
    if (tid.len > 0) {
        for (snap.Tasks orelse &.{}) |task| {
            if (!taskInThread(task, tid)) continue;
            if (task.WorkerThreadID.len > 0 and b.same(task.WorkerThreadID, tid)) continue;
            count += 1;
            if (activeTask(task)) running = true;
        }
    }
    return .{ .count = count, .running = running };
}

pub fn countForThread(f: *const b.Frame) usize {
    return statsForStore(f.store).count;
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

const SideItem = struct {
    key: u64,
    data: SubagentData,
    entry_index: ?usize = null,
    parent_run_id: []const u8 = "",
    is_peer: bool = false,
};

fn collectItems(f: *b.Frame, a: A) ![]const SideItem {
    var list: std.ArrayList(SideItem) = .empty;
    var seen_threads: std.StringHashMapUnmanaged(void) = .empty;
    const tid = f.store.active_thread;

    // 1. Subagent & peer entries from the active timeline (in chronological order).
    for (f.store.timeline, 0..) |e, ei| {
        if (isPeerMessage(e)) {
            const doc = try t.payload(a, e.Text);
            const recipient = b.fallback(t.string(doc.args, &.{ "Recipient", "recipient", "to", "target" }), e.Title);
            const msg = b.fallback(t.string(doc.args, &.{ "Message", "message", "text", "content", "body" }), b.fallback(doc.trailing, e.Text));
            const key = b.w.childId(b.id("subagent.drawer.peer"), b.chat.entryKey(tid, e));
            try list.append(a, .{
                .key = key,
                .data = .{
                    .runtime = b.fallback(b.p.canonicalRuntimeId(e.Runtime), f.thread.Runtime),
                    .role = if (recipient.len > 0) recipient else f.s.tr("Peer message", "协作消息"),
                    .model = "",
                    .effort = "",
                    .status = .completed,
                    .step_count = 0,
                    .steps = &.{},
                    .prompt = "",
                    .summary = msg,
                    .started_at = e.StartedAt,
                    .ended_at = e.EndedAt,
                },
                .entry_index = ei,
                .parent_run_id = e.RunID,
                .is_peer = true,
            });
            continue;
        }
        if (!isSubagentEntry(e) or isAgentControl(e)) continue;
        const live_entry = b.chat.activeEntry(f, e, ei);
        var data = try conversation(f, a, e, live_entry, true);
        if (data.thread_id.len > 0) {
            if (activeChildRun(f, data.thread_id) != null) data.status = .running;
            try seen_threads.put(a, data.thread_id, {});
        }
        const key = b.w.childId(b.id("subagent.drawer.item"), b.chat.entryKey(tid, e));
        try list.append(a, .{
            .key = key,
            .data = data,
            .entry_index = ei,
            .parent_run_id = e.RunID,
        });
    }

    // 2. Task workers linked to this thread (deduplicated against timeline subagents).
    for (f.snap.Tasks orelse &.{}) |task| {
        if (tid.len > 0 and !taskInThread(task, tid)) continue;
        if (task.WorkerThreadID.len > 0 and (b.same(task.WorkerThreadID, tid) or seen_threads.contains(task.WorkerThreadID))) continue;
        var data = workerData(f, task);
        if (data.thread_id.len > 0 and activeChildRun(f, data.thread_id) != null) data.status = .running;
        const key = b.keyId(b.keyId(b.id("subagent.worker"), tid), b.fallback(task.ID, task.WorkerThreadID));
        try list.append(a, .{
            .key = key,
            .data = data,
        });
    }

    return list.items;
}

fn selectActiveIndex(items: []const SideItem, d: *DrawerState) ?usize {
    if (items.len == 0) return null;
    if (d.selected_key != 0) {
        for (items, 0..) |it, i| {
            if (it.key == d.selected_key) return i;
        }
    }
    // Prefer running subagent of the requested turn, then latest of that turn.
    if (d.preferred_run_hash != 0) {
        var last_in_run: ?usize = null;
        for (items, 0..) |it, i| {
            if (it.parent_run_id.len > 0 and b.keyId(b.id("side.run"), it.parent_run_id) == d.preferred_run_hash) {
                if (it.data.status == .running) {
                    d.selected_key = it.key;
                    return i;
                }
                last_in_run = i;
            }
        }
        if (last_in_run) |idx| {
            d.selected_key = items[idx].key;
            return idx;
        }
    }
    // Otherwise pick the latest running subagent, or the most recent subagent.
    var i: usize = items.len;
    while (i > 0) {
        i -= 1;
        if (items[i].data.status == .running) {
            d.selected_key = items[i].key;
            return i;
        }
    }
    d.selected_key = items[items.len - 1].key;
    return items.len - 1;
}

/// Converts a SubagentData record (or live child-thread timeline) into a clean
/// chronological `[]const b.p.Entry` slice for `chat.paintSideConversation`.
fn resolveSideEntries(f: *const b.Frame, a: A, item: SideItem) ![]const b.p.Entry {
    const d = &f.s.subagent_drawer;
    // 1. Live child-thread timeline loaded directly from daemon (`history` RPC).
    if (item.data.thread_id.len > 0 and !b.same(item.data.thread_id, f.store.active_thread)) {
        if (b.same(d.child_thread_id, item.data.thread_id) and d.child_entries.len > 0) {
            return d.child_entries;
        }
        if (f.snap.ExtraTimelines) |others| {
            if (others.map.get(item.data.thread_id)) |hist| {
                if (hist.Entries) |ents| if (ents.len > 0) return ents;
            }
        }
    }

    // 2. Normalize inline native subagent (prompt + steps + final summary).
    var out: std.ArrayList(b.p.Entry) = .empty;
    if (item.data.prompt.len > 0) {
        try out.append(a, .{
            .ID = "prompt",
            .Kind = "user",
            .Text = item.data.prompt,
            .StartedAt = item.data.started_at,
        });
    }
    for (item.data.steps) |step| {
        try out.append(a, step.entry);
    }
    if (item.data.summary.len > 0) {
        const dup_last = if (out.getLastOrNull()) |last|
            b.same(last.Kind, "assistant") and b.same(last.Text, item.data.summary)
        else
            false;
        if (!dup_last) {
            try out.append(a, .{
                .ID = "reply",
                .Kind = "assistant",
                .Text = item.data.summary,
                .Status = switch (item.data.status) {
                    .running => "running",
                    .failed => "failed",
                    .interrupted => "interrupted",
                    else => "completed",
                },
                .StartedAt = item.data.started_at,
                .EndedAt = item.data.ended_at,
            });
        }
    }
    return out.items;
}

const DrawerLayout = struct {
    panel: b.R,
    conversation: b.R,
    bottom: bool,
};

fn drawerLayout(stage: b.R, island_height: f32, preferred_w: f32, progress: f32) DrawerLayout {
    const min_conv: f32 = 440;
    const available = stage.w - min_conv - 10;
    if (available >= 340) {
        const width = std.math.clamp(preferred_w, 340, @min(620, available));
        return .{
            .panel = rect(stage.right() - width * progress, stage.y, width, stage.h),
            .conversation = rect(stage.x, stage.y, stage.w - (width + 10) * progress, stage.h),
            .bottom = false,
        };
    }
    const height = std.math.clamp(island_height * 0.44, 220, @max(220, @min(420, island_height - 260)));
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
    if (d.open and c.layout.focus_trap == null and c.layout.focused != b.id("subagent.side.input")) {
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
    return drawerLayout(stage, f.s.stage_rect.h, f.s.subagent_drawer.width, try drawerProgress(f)).conversation;
}

fn statusMeta(f: *const b.Frame, st: Status) struct { label: []const u8, color: b.w.Color } {
    const p = f.c.palette;
    return switch (st) {
        .running => .{ .label = f.s.tr("Running", "运行中"), .color = p.run_accent },
        .waiting => .{ .label = f.s.tr("Waiting", "等待中"), .color = p.wait_accent },
        .completed => .{ .label = f.s.tr("Completed", "已完成"), .color = p.ok_text },
        .failed => .{ .label = f.s.tr("Failed", "失败"), .color = p.fail_accent },
        .interrupted => .{ .label = f.s.tr("Interrupted", "已中断"), .color = p.text_subtle },
    };
}

fn paintFollowupComposer(f: *b.Frame, box: b.R, child: b.p.Thread, active_run: ?b.p.Run) !void {
    const c = f.c;
    const d = &f.s.subagent_drawer;
    const p = c.palette;
    const input_id = b.id("subagent.side.input");
    const focused = c.layout.focused == input_id;

    // Enter (without Shift) sends; Shift+Enter inserts a newline; Escape unfocuses.
    const routed = c.events.items;
    defer c.events.items = routed;
    var send_now = false;
    var needs_filter = false;
    for (routed) |ev| {
        if (ev.target == input_id and ev.input == .key) {
            const k = ev.input.key;
            if (k.code == .enter and !k.mods.shift and !k.mods.alt and !k.mods.ctrl and !k.mods.super) {
                send_now = true;
                needs_filter = true;
            } else if (k.code == .escape) {
                c.layout.focused = null;
                needs_filter = true;
            }
        }
    }
    if (needs_filter) {
        var filtered: std.ArrayList(@TypeOf(routed[0])) = .empty;
        for (routed) |ev| {
            if (ev.target == input_id and ev.input == .key) {
                const k = ev.input.key;
                if ((k.code == .enter and !k.mods.shift and !k.mods.alt and !k.mods.ctrl and !k.mods.super) or k.code == .escape) continue;
            }
            try filtered.append(c.temp(), ev);
        }
        c.events.items = filtered.items;
    }

    const bg = if (p.dark) b.ui.theme.withAlpha(p.surface, 0.82) else b.ui.theme.withAlpha(b.ui.theme.hex(0xffffff), 0.88);
    const bd = if (focused) b.ui.theme.withAlpha(p.accent, 0.72) else b.ui.glass.glassCardBorder(p);
    try c.border(box, 14, bg, bd, if (focused) 1.25 else 1);

    const btn_size: f32 = 28;
    const btn_r = rect(box.right() - btn_size - 7, box.bottom() - btn_size - 7, btn_size, btn_size);
    const text_r = rect(box.x + 12, box.y + 8, @max(40, btn_r.x - box.x - 18), @max(22, box.h - 16));

    _ = try b.w.textArea(c, input_id, text_r, &d.followup_input, .{
        .borderless = true,
        .placeholder = f.s.tr("Message subagent…", "向子智能体继续提问…"),
        .font = .{ .px = 13 },
        .auto_grow_lines = 4,
    });

    const trimmed = std.mem.trim(u8, d.followup_input.text(), " \t\r\n");
    const can_send = trimmed.len > 0;
    const btn_id = b.id("subagent.side.send");
    const btn_hit = try c.control(btn_id, btn_r, active_run != null or can_send);
    if (active_run) |run| {
        const stop_bg = if (btn_hit.hovered) b.ui.theme.withAlpha(p.fail_accent, 0.22) else b.ui.theme.withAlpha(p.fail_accent, 0.14);
        try c.border(btn_r, btn_size / 2, stop_bg, b.ui.theme.withAlpha(p.fail_accent, 0.45), 1);
        try c.icon(.square, b.live_shimmer.centered(btn_r, 11), p.fail_accent);
        if (btn_hit.hovered) try b.w.tooltip(c, btn_r, f.s.tr("Stop subagent", "停止子智能体"));
        if (btn_hit.clicked) {
            try f.emit(.{ .cancel_run = .{ .RunID = run.ID } });
            c.requestFrame();
        }
    } else {
        const send_bg = if (can_send)
            (if (btn_hit.hovered) b.ui.theme.mix(p.accent_fill, p.text, 0.10) else p.accent_fill)
        else
            b.ui.theme.withAlpha(p.text, if (p.dark) 0.08 else 0.06);
        try c.box(btn_r, btn_size / 2, send_bg);
        const ic_col = if (can_send) p.accent_fg else p.text_subtle;
        try c.icon(.arrow_up, b.live_shimmer.centered(btn_r, 14), ic_col);
        if (btn_hit.clicked) send_now = true;
    }

    if (send_now and can_send and active_run == null) {
        const msg = try c.temp().dupe(u8, trimmed);
        try d.followup_input.setText("");
        d.following_bottom = true;
        try f.emit(.{ .send_subagent_followup = .{ .thread_id = child.ID, .text = msg } });
        c.requestFrame();
    }
}

/// Paints the ChatGPT-style subagent conversation panel directly inside the Right
/// Workspace Pane (no floating overlay, no duplicate outer glass frame or close button).
pub fn paintPanel(f: *b.Frame, panel: b.R) !void {
    const c = f.c;
    const d = &f.s.subagent_drawer;
    d.setWantedChildThread("");
    if (panel.isEmpty()) return;

    const prev_clip = c.layer.clip;
    const prev_wheel = c.layer.wheel;
    c.layer.clip = prev_clip.intersect(panel);
    defer {
        c.layer.clip = prev_clip;
        c.layer.wheel = prev_wheel;
    }
    try c.scene.pushClip(c.pixels(panel), 0);
    defer c.scene.popClip() catch unreachable;

    try paintPanelBody(f, panel, false);
}

pub fn paintDrawer(f: *b.Frame, stage: b.R) !void {
    const c = f.c;
    const d = &f.s.subagent_drawer;
    d.setWantedChildThread("");
    const slide = try drawerProgress(f);
    if (!d.open and slide <= 0.005) return;
    if (stage.isEmpty()) return;
    const layout = drawerLayout(stage, f.s.stage_rect.h, d.width, slide);
    const panel = layout.panel;
    const p = c.palette;

    // Interactive left-edge resize handle when docked side-by-side.
    if (!layout.bottom and d.open and slide >= 0.99) {
        const split_id = b.id("subagent.side.split");
        const hit_r = rect(panel.x - 5, panel.y + 12, 10, @max(0, panel.h - 24));
        try c.region(split_id, hit_r, false, .resize_horizontal);
        for (c.events.items) |ev| {
            if (ev.target == split_id and ev.input == .move and c.pressed == split_id) {
                const max_w = @max(@as(f32, 340), @min(620, stage.w - 440 - 10));
                d.width = std.math.clamp(stage.right() - ev.input.move.x, 340, max_w);
                c.requestFrame();
            }
        }
        const dragging = c.pressed == split_id;
        const hovering = c.hovered == split_id;
        if (dragging or hovering) {
            const gh: f32 = @min(44, panel.h * 0.16);
            try c.box(rect(panel.x - 2, panel.y + (panel.h - gh) / 2, 3, gh), 1.5, if (dragging) p.accent else p.text_subtle);
        }
    }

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
    } else {
        try b.ui.glass.paintIslandGlass(c, panel, 14, .right_island);
    }
    try c.scene.pushClip(c.pixels(panel.inset(.all(1))), if (layout.bottom) 0 else 13 * c.scale);
    defer c.scene.popClip() catch unreachable;

    try paintPanelBody(f, panel, true);
}

fn paintPanelBody(f: *b.Frame, panel: b.R, show_close: bool) !void {
    const c = f.c;
    const d = &f.s.subagent_drawer;
    const p = c.palette;
    const items = try collectItems(f, c.temp());
    const active_idx = selectActiveIndex(items, d);

    if (active_idx == null and !show_close) {
        _ = try b.w.emptyState(
            c,
            panel,
            .sparkles,
            f.s.tr("No subagents yet", "当前会话暂无子智能体"),
            f.s.tr("Delegated subagent conversations, thinking, and tool calls appear here.", "委派的子智能体对话、思考过程与工具调用将显示在此处。"),
            "",
        );
        return;
    }

    // ── Header Bar (52px) ────────────────────────────────────────────────────
    const hdr_h: f32 = 52;
    const head = rect(panel.x + 14, panel.y, @max(0, panel.w - 28), hdr_h);
    var actions_left = head.right();

    // Close button (standalone drawer mode only; right workspace pane provides its own tab/pane chrome).
    if (show_close) {
        const close_r = rect(actions_left - 26, head.y + (hdr_h - 26) / 2, 26, 26);
        if ((try b.w.iconButton(c, b.id("subagent.drawer.close"), close_r, .x, .{ .tooltip = f.s.tr("Close", "关闭") })).clicked) {
            d.open = false;
            try f.emit(.{ .set_subagents_pane = false });
            c.requestFrame();
        }
        actions_left = close_r.x - 4;
    }

    if (active_idx) |ai| {
        const active = items[ai];
        const child_th = childThread(f, active.data.thread_id);
        const child_run = if (child_th) |th| activeChildRun(f, th.ID) else null;
        if (d.open or !show_close) {
            if (child_th) |th| d.setWantedChildThread(th.ID);
        }

        // Open in main view button (when backed by a real child thread)
        if (child_th) |th| {
            const open_r = rect(actions_left - 26, head.y + (hdr_h - 26) / 2, 26, 26);
            if ((try b.w.iconButton(c, b.id("subagent.side.open_main"), open_r, .external_link, .{
                .tooltip = f.s.tr("Open in main view", "在主窗口打开完整会话"),
            })).clicked) {
                try f.emit(.{ .select_thread = .{ .project = th.ProjectID, .thread = th.ID } });
                d.open = false;
                try f.emit(.{ .set_subagents_pane = false });
                c.requestFrame();
            }
            actions_left = open_r.x - 4;
        }

        // Locate in main chat button (when backed by a timeline entry)
        if (active.entry_index) |ei| {
            const loc_r = rect(actions_left - 26, head.y + (hdr_h - 26) / 2, 26, 26);
            if ((try b.w.iconButton(c, b.id("subagent.side.jump"), loc_r, .locate_fixed, .{
                .tooltip = f.s.tr("Jump to main chat", "定位到主会话"),
            })).clicked) {
                jumpToEntry(f, ei);
            }
            actions_left = loc_r.x - 4;
        }

        // Left avatar + title + status/model subtitle
        const rt = b.fallback(active.data.runtime, f.thread.Runtime);
        const is_running = active.data.status == .running or child_run != null;
        const avatar_r = rect(head.x, head.y + (hdr_h - 28) / 2, 28, 28);
        if (is_running) {
            try paintSubagentAvatar(f, avatar_r, rt, !c.scheduler.reduce_motion);
        } else {
            try c.border(avatar_r, 9, b.ui.glass.glassControlBg(p, false), p.border_subtle, 1);
            try paintBrand(c, rt, b.live_shimmer.centered(avatar_r, 15));
        }

        const text_x = avatar_r.right() + 10;
        const text_w = @max(0, actions_left - text_x - 6);
        const title = b.fallback(active.data.role, f.s.tr("Subagent", "子智能体"));
        try c.labelStyled(rect(text_x, head.y + 8, text_w, 19), title, .{
            .px = 13.5,
            .weight = .semibold,
            .color = p.text,
            .ellipsis = true,
        });

        const sm = statusMeta(f, if (is_running) .running else active.data.status);
        const dot_y = head.y + 34;
        try c.box(rect(text_x, dot_y, 6, 6), 3, sm.color);
        const model_label = if (active.data.model.len > 0)
            try b.app.model_name.resolveDisplayName(c.temp(), "", active.data.model)
        else
            "";
        const sub = if (model_label.len > 0 and active.data.effort.len > 0)
            try std.fmt.allocPrint(c.temp(), "{s} · {s} · {s}", .{ sm.label, model_label, active.data.effort })
        else if (model_label.len > 0)
            try std.fmt.allocPrint(c.temp(), "{s} · {s}", .{ sm.label, model_label })
        else
            sm.label;
        try c.labelStyled(rect(text_x + 11, head.y + 28, @max(0, text_w - 11), 17), sub, .{
            .px = 11.5,
            .color = p.text_muted,
            .ellipsis = true,
        });

        // ── Optional Horizontal Subagent Switcher (only when >= 2 subagents) ─
        var y = head.bottom();
        if (items.len >= 2) {
            const strip = rect(panel.x + 12, y, @max(0, panel.w - 24), 34);
            try c.scene.pushClip(c.pixels(strip), 0);
            const old_clip = c.layer.clip;
            c.layer.clip = old_clip.intersect(strip);
            defer {
                c.layer.clip = old_clip;
                c.scene.popClip() catch unreachable;
            }
            const tab_wheel_id = b.id("subagent.side.tabs");
            try c.region(tab_wheel_id, strip, false, .default);
            for (c.events.items) |ev| {
                if (ev.target == tab_wheel_id and ev.input == .scroll) {
                    d.tab_scroll_x = @max(0, d.tab_scroll_x + ev.input.scroll.dy * 0.8);
                    c.requestFrame();
                }
            }

            const tab_rects = try c.temp().alloc(b.R, items.len);
            const tab_hits = try c.temp().alloc(b.w.Interaction, items.len);
            var tx = strip.x - d.tab_scroll_x;
            var total_w: f32 = 0;
            var active_tab_r: ?b.R = null;
            for (items, 0..) |it, idx| {
                const lbl = b.fallback(it.data.role, f.s.tr("Subagent", "子智能体"));
                const lw = @min(@as(f32, 124), try b.textWidth(c, lbl, 11.5, .medium));
                const pw = 28 + lw + 10;
                const tr_r = rect(tx, strip.y + 4, pw, 26);
                const hit = try c.control(b.w.childId(b.id("subagent.side.tab"), it.key), tr_r, true);
                if (hit.clicked) {
                    d.selected_key = it.key;
                    d.following_bottom = true;
                    d.setWantedChildThread(if (childThread(f, it.data.thread_id)) |th| th.ID else "");
                    c.requestFrame();
                }
                tab_rects[idx] = tr_r;
                tab_hits[idx] = hit;
                if (idx == ai) active_tab_r = tr_r;
                tx += pw + 6;
                total_w += pw + 6;
            }
            const max_tab_scroll = @max(@as(f32, 0), total_w - strip.w);
            if (d.tab_scroll_x > max_tab_scroll) d.tab_scroll_x = max_tab_scroll;

            for (items, 0..) |_, idx| {
                const tr_r = tab_rects[idx];
                if (idx != ai) {
                    try c.border(tr_r, 8, if (tab_hits[idx].hovered) p.surface_hover else b.ui.theme.withAlpha(p.surface, 0.55), p.border_subtle, 1);
                }
            }
            if (active_tab_r) |sel| {
                var pill = try c.elasticPillFor(b.id("subagent.side.tab.pill"), active.key, rect(sel.x - strip.x, sel.y - strip.y, sel.w, sel.h), true, 0.10, c.focus_visible);
                pill.x += strip.x;
                pill.y += strip.y;
                try b.ui.glass.paintLiquidActivePill(c, pill, 8, 1);
            }
            for (items, 0..) |it, idx| {
                const tr_r = tab_rects[idx];
                const is_sel = idx == ai;
                const it_running = it.data.status == .running or (it.data.thread_id.len > 0 and activeChildRun(f, it.data.thread_id) != null);
                const icon_r = rect(tr_r.x + 8, tr_r.y + 6.5, 13, 13);
                if (it_running) {
                    try b.live_shimmer.paintActivity(f, rect(tr_r.x + 5, tr_r.y + 3, 20, 20), 11.5, .loader, !c.scheduler.reduce_motion);
                } else {
                    try paintBrand(c, b.fallback(it.data.runtime, f.thread.Runtime), icon_r);
                }
                const lbl = b.fallback(it.data.role, f.s.tr("Subagent", "子智能体"));
                const ink = if (it.data.status == .failed) p.fail_accent else if (is_sel) p.accent else p.text_muted;
                try c.labelStyled(rect(tr_r.x + 25, tr_r.y, @max(0, tr_r.w - 33), tr_r.h), lbl, .{
                    .px = 11.5,
                    .weight = if (is_sel) .semibold else .medium,
                    .color = ink,
                    .ellipsis = true,
                });
            }
            y = strip.bottom() + 2;
        }

        try c.box(rect(panel.x + 12, y, @max(0, panel.w - 24), 1), 0, p.border_subtle);
        y += 1;

        // Reserve space at the bottom for the follow-up composer when backed by a live child thread.
        const has_composer = child_th != null;
        const composer_h: f32 = if (has_composer) blk: {
            const inner_w = @max(@as(f32, 40), panel.w - 24 - 28 - 25);
            const mh = b.w.measureEditorHeight(c, &d.followup_input, .{
                .borderless = true,
                .font = .{ .px = 13 },
                .auto_grow_lines = 4,
            }, inner_w, 1, 4);
            break :blk @max(@as(f32, 44), mh + 18);
        } else 0;
        const composer_gap: f32 = if (has_composer) composer_h + 18 else 6;

        const body = rect(panel.x, y, panel.w, @max(0, panel.bottom() - y - composer_gap));

        // Reset scroll when switching to a different subagent.
        if (d.last_selected_key != active.key) {
            d.last_selected_key = active.key;
            d.scroll_y = 0;
            d.content_h = 0;
            d.last_content_h = 0;
            d.following_bottom = true;
        }

        if (!body.isEmpty()) {
            const scroll_id = b.id("subagent.drawer.scroll");
            c.layer.wheel = scroll_id;
            const prev_max: f32 = @max(0, d.content_h - body.h);
            // Detect manual upward scroll to pause live bottom-follow.
            for (c.events.items) |ev| {
                if (ev.target == scroll_id and ev.input == .scroll) {
                    if (ev.input.scroll.dy < 0) d.following_bottom = false;
                }
            }
            const max_opt: ?f32 = if (d.content_h > 0) prev_max else null;
            const sres = try c.smoothScroll(scroll_id, &d.scroll_y, max_opt, .{});
            const painted_scroll = sres.snapped;
            if (prev_max > 0 and d.scroll_y >= prev_max - 12) d.following_bottom = true;

            try c.scene.pushClip(c.pixels(body), 0);
            defer c.scene.popClip() catch unreachable;
            const old_clip = c.layer.clip;
            c.layer.clip = old_clip.intersect(body);
            defer c.layer.clip = old_clip;
            const first_item = c.scene.items.items.len;
            const first_clip = c.scene.clips.items.len;

            const pad_x: f32 = 16;
            const content_w = @max(40, body.w - pad_x * 2);
            const start_y = body.y + 12 - painted_scroll;

            const side_entries = try resolveSideEntries(f, c.temp(), active);
            const conv_h = try b.chat.paintSideConversation(f, active.key, rect(body.x + pad_x, start_y, content_w, 0), .{
                .entries = side_entries,
                .runtime = rt,
                .running = is_running,
                .started_at = active.data.started_at,
                .ended_at = active.data.ended_at,
                .step_count_hint = active.data.step_count,
                .child_run = child_run,
            });

            const total_h = conv_h + 24;
            d.content_h = total_h;
            const max_scroll = @max(@as(f32, 0), total_h - body.h);
            if (d.following_bottom and is_running and max_scroll > d.scroll_y + 1) {
                d.scroll_y = max_scroll;
                c.requestFrame();
            } else if (d.scroll_y > max_scroll) {
                const dy = (painted_scroll - max_scroll) * c.scale;
                if (@abs(dy) > 0.01) c.scene.applyPoseAndOpacity(first_item, first_clip, 0, dy, 1, 1, 0, 0, 1);
                d.scroll_y = max_scroll;
                c.requestFrame();
            }
            d.last_content_h = total_h;

            // Floating jump-to-bottom pill when scrolled up.
            if (max_scroll - d.scroll_y > 48) {
                const jb = rect(body.right() - 40, body.bottom() - 40, 28, 28);
                const jhit = try c.control(b.id("subagent.side.bottom"), jb, true);
                try c.border(jb, 14, if (jhit.hovered) p.surface_hover else p.panel_opaque, b.ui.glass.glassCardBorder(p), 1);
                try c.icon(.chevron_down, b.live_shimmer.centered(jb, 14), if (jhit.hovered) p.text else p.text_muted);
                if (jhit.clicked) {
                    d.scroll_y = max_scroll;
                    d.following_bottom = true;
                    c.requestFrame();
                }
            }
        }

        if (child_th) |th| {
            const comp_r = rect(panel.x + 12, panel.bottom() - composer_h - 10, @max(40, panel.w - 24), composer_h);
            try paintFollowupComposer(f, comp_r, th, child_run);
        }
    } else {
        // Empty state header + clean notice
        try c.icon(.users, rect(head.x, head.y + (hdr_h - 16) / 2, 16, 16), p.accent);
        try c.labelWeight(rect(head.x + 24, head.y, @max(0, actions_left - head.x - 30), hdr_h), f.s.tr("Subagent chat", "子智能体对话"), 13.5, .semibold, p.text, false);
        try c.box(rect(panel.x + 12, head.bottom(), @max(0, panel.w - 24), 1), 0, p.border_subtle);
        const body = rect(panel.x + 16, head.bottom() + 16, @max(0, panel.w - 32), @max(0, panel.bottom() - head.bottom() - 32));
        try c.label(body, f.s.tr("No subagents in this session yet", "当前会话暂无子智能体"), 12.5, p.text_subtle, true);
    }
}

test "subagent side chat reserves conversation space and adapts width smoothly" {
    const narrow = rect(20, 40, 780, 760);
    const slide = drawerLayout(narrow, 800, 432, 0.5);
    try std.testing.expect(slide.bottom);
    try std.testing.expectEqual(narrow.w, slide.panel.w);
    try std.testing.expectEqual(slide.panel.y, slide.conversation.bottom());

    const wide = rect(0, 0, 1200, 720);
    const dock = drawerLayout(wide, 720, 432, 1.0);
    try std.testing.expect(!dock.bottom);
    try std.testing.expectEqual(@as(f32, 432), dock.panel.w);
    try std.testing.expectEqual(@as(f32, 1200 - 442), dock.conversation.w);

    // Clamps panel width so main conversation always retains >= 440px.
    const mid = rect(0, 0, 820, 720);
    const clamped = drawerLayout(mid, 720, 500, 1.0);
    try std.testing.expect(!clamped.bottom);
    try std.testing.expectEqual(@as(f32, 370), clamped.panel.w);
    try std.testing.expectEqual(@as(f32, 440), clamped.conversation.w);
}

test "subagent runtime detection and inline-to-chat entry normalization preserve thinking, tools, and reply" {
    const testing = std.testing;
    try testing.expectEqualStrings("opencode", runtimeFrom(.{ .Title = "opencode" }, ""));
    try testing.expectEqualStrings("claude", runtimeFrom(.{ .Title = "Agent" }, "claude-sonnet-4-6"));
    try testing.expectEqualStrings("codex", runtimeFrom(.{ .Title = "collab:spawn_agent" }, ""));

    var store = try b.Store.init(testing.allocator, "side-chat-test");
    defer store.deinit();
    var work = try b.WorkbenchState.init(testing.allocator);
    defer work.deinit();
    const tester = try b.ui.tester.Tester.init(testing.allocator, 1200, 720, false);
    defer tester.deinit();
    tester.ctx.scheduler.reduce_motion = true;

    const raw_json =
        \\{"role":"Codebase Researcher","model":"claude-sonnet-4-6","prompt":"Inspect auth flow",
        \\"_steps":[
        \\  {"kind":"reasoning","text":"Checking login handlers first"},
        \\  {"kind":"tool","name":"Read","arguments":{"file_path":"src/auth.zig"},"status":"completed","output":"fn login() {}"}
        \\],"summary":"Auth flow verified."}
    ;
    const entries = [_]b.p.Entry{
        .{ .Seq = 1, .ID = "sub-1", .RunID = "r1", .Kind = "tool", .Title = "Agent", .Text = raw_json, .Status = "completed" },
    };
    store.timeline = &entries;
    var f = b.Frame{ .c = tester.ctx, .s = &work, .store = &store, .snap = .{}, .thread = .{ .ID = "t1", .Runtime = "claude" } };

    const items = try collectItems(&f, tester.ctx.temp());
    try testing.expectEqual(@as(usize, 1), items.len);
    const normalized = try resolveSideEntries(&f, tester.ctx.temp(), items[0]);
    try testing.expectEqual(@as(usize, 4), normalized.len);
    try testing.expectEqualStrings("user", normalized[0].Kind);
    try testing.expectEqualStrings("Inspect auth flow", normalized[0].Text);
    try testing.expectEqualStrings("reasoning", normalized[1].Kind);
    try testing.expectEqualStrings("tool", normalized[2].Kind);
    try testing.expectEqualStrings("assistant", normalized[3].Kind);
    try testing.expectEqualStrings("Auth flow verified.", normalized[3].Text);
}

test "subagent side chat switches tabs, syncs live child thread, renders thinking/tools, and sends follow-up" {
    const testing = std.testing;
    const View = struct {
        fn draw(c: *b.C, area: b.R) !void {
            const f = b.Frame.get(c);
            f.s.stage_rect = area;
            try paintDrawer(f, area);
        }
        fn region(tester: *b.ui.tester.Tester, key: u64) !b.R {
            for (tester.ctx.layout.hitRegions()) |hit| {
                if (hit.id == key) return hit.rect.intersect(hit.clip);
            }
            return error.MissingRegion;
        }
    };

    var store = try b.Store.init(testing.allocator, "side-chat-e2e");
    defer store.deinit();
    try store.select("proj1", "parent-th");

    var work = try b.WorkbenchState.init(testing.allocator);
    defer work.deinit();
    work.language = .en;
    work.auto_fold = false;

    const tester = try b.ui.tester.Tester.init(testing.allocator, 1200, 720, true);
    defer tester.deinit();
    tester.ctx.scheduler.reduce_motion = true;

    const inline_json =
        \\{"role":"Explore Agent","model":"claude-sonnet-4-6","prompt":"Check router",
        \\"_steps":[{"kind":"reasoning","text":"Scanning routes"},{"kind":"tool","name":"Read","arguments":{"file_path":"router.zig"},"status":"completed","output":"pub fn route() {}"}],
        \\"summary":"Router looks clean."}
    ;
    const child_json =
        \\{"role":"Backend Fixer","model":"gpt-5.4","threadId":"child-th-1","prompt":"Fix auth bug","summary":"Initial patch applied."}
    ;
    const parent_entries = [_]b.p.Entry{
        .{ .Seq = 1, .ID = "e-inline", .RunID = "r1", .Kind = "tool", .Title = "Agent", .Text = inline_json, .Status = "completed" },
        .{ .Seq = 2, .ID = "e-child", .RunID = "r1", .Kind = "tool", .Title = "delegate_task", .Text = child_json, .Status = "completed" },
    };
    const threads = [_]b.p.Thread{
        .{ .ID = "parent-th", .ProjectID = "proj1", .Runtime = "claude", .Title = "Main" },
        .{ .ID = "child-th-1", .ProjectID = "proj1", .Runtime = "codex", .Title = "Backend Fixer" },
    };
    const child_timeline = [_]b.p.Entry{
        .{ .Seq = 1, .ID = "ce-1", .RunID = "cr1", .Kind = "input", .Text = "Fix auth bug" },
        .{ .Seq = 2, .ID = "ce-2", .RunID = "cr1", .Kind = "reasoning", .Text = "Inspecting token validator" },
        .{ .Seq = 3, .ID = "ce-3", .RunID = "cr1", .Kind = "tool", .Title = "Read", .Text = "{\"file_path\":\"auth.zig\"}", .OutputHead = "fn verify() bool", .Status = "completed" },
        .{ .Seq = 4, .ID = "ce-4", .RunID = "cr1", .Kind = "assistant", .Text = "Fixed the token expiry check.", .Status = "completed" },
    };

    store.timeline = &parent_entries;
    work.subagent_drawer.open = true;
    work.subagent_drawer.child_thread_id = "child-th-1";
    work.subagent_drawer.child_entries = &child_timeline;

    const snap = b.p.Snapshot{ .Threads = &threads };
    var frame = b.Frame{
        .c = tester.ctx,
        .s = &work,
        .store = &store,
        .snap = snap,
        .thread = threads[0],
    };
    tester.setView(View.draw, &frame);

    // Frame 1: defaults to latest subagent (Backend Fixer, backed by child-th-1).
    try tester.frame();
    try testing.expectEqualStrings("child-th-1", work.subagent_drawer.wantedChildThread());
    _ = try View.region(tester, b.id("subagent.side.open_main"));
    _ = try View.region(tester, b.id("subagent.side.input"));
    const send_r = try View.region(tester, b.id("subagent.side.send"));

    // Type a follow-up and click send -> emits send_subagent_followup and clears input.
    try work.subagent_drawer.followup_input.setText("Please add a unit test too.");
    tester.ctx.requestFrame();
    try tester.frame();
    try tester.click(send_r.x + send_r.w / 2, send_r.y + send_r.h / 2);
    try tester.frame();
    try testing.expectEqualStrings("", work.subagent_drawer.followup_input.text());
    var sent_followup = false;
    for (frame.actions.items) |act| {
        if (act == .send_subagent_followup) {
            try testing.expectEqualStrings("child-th-1", act.send_subagent_followup.thread_id);
            try testing.expectEqualStrings("Please add a unit test too.", act.send_subagent_followup.text);
            sent_followup = true;
        }
    }
    try testing.expect(sent_followup);

    // Click the first tab (Explore Agent, inline-only) -> switches selection and clears wanted child thread.
    const inline_key = b.w.childId(b.id("subagent.drawer.item"), b.chat.entryKey("parent-th", parent_entries[0]));
    const first_tab = try View.region(tester, b.w.childId(b.id("subagent.side.tab"), inline_key));
    try tester.click(first_tab.x + first_tab.w / 2, first_tab.y + first_tab.h / 2);
    try tester.frame();
    try testing.expectEqual(inline_key, work.subagent_drawer.selected_key);
    try testing.expectEqualStrings("", work.subagent_drawer.wantedChildThread());
}
