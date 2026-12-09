//! A delegation row consumes the same metadata for streamed and archived entries.
const std = @import("std");
const b = @import("mod.zig");
const t = @import("tool_classify.zig");
const rect = b.rect;
const A = std.mem.Allocator;
const V = std.json.Value;

pub const Status = enum { running, completed, failed, interrupted };
pub const ChildStep = struct { tool: t.ToolInfo, status: []const u8 };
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
};

fn runtimeFrom(e: b.p.Entry, model: []const u8) []const u8 {
    if (b.contains(model, "claude") or b.contains(model, "sonnet") or b.contains(model, "opus") or b.contains(model, "haiku")) return "claude";
    if (b.contains(model, "gpt") or b.contains(model, "codex") or b.contains(e.Title, "collab:") or b.contains(e.Title, "spawn_agent")) return "codex";
    if (b.contains(e.Title, "invoke_subagent")) return "agy";
    if (b.contains(model, "gemini")) return "gemini";
    if (t.oneOf(e.Title, &.{ "agent", "task" })) return "claude";
    if (t.oneOf(e.Title, &.{ "codex", "agy", "dim", "pi", "claude", "research" })) return e.Title;
    return "";
}

fn statusOf(status: []const u8, live: bool) Status {
    if (b.contains(status, "fail") or b.contains(status, "error") or b.contains(status, "declin")) return .failed;
    if (t.oneOf(status, &.{ "interrupted", "cancelled", "canceled", "shutdown", "stopped" })) return .interrupted;
    if (std.ascii.startsWithIgnoreCase(status, "completed") or t.oneOf(status, &.{ "done", "success", "finished" })) return .completed;
    if (live) return .running;
    if (t.oneOf(status, &.{ "running", "in_progress", "pendingInit" })) return .interrupted;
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

/// The result borrows the entry and its parsing arena. live describes the enclosing run.
pub fn parseSubagent(a: A, e: b.p.Entry, live: bool) !SubagentData {
    const doc = try t.payload(a, e.Text);
    const args = doc.args;
    const target = t.field(args, &.{"target"});
    const mentions = e.Delegations orelse &.{};
    const mention = if (mentions.len == 1) mentions[0] else b.p.AgentMention{};
    const model = b.fallback(t.string(args, &.{ "modelName", "model" }), b.fallback(t.string(target, &.{"model"}), mention.model));
    const runtime = b.fallback(t.string(args, &.{ "executorAgent", "runtime", "agent_runtime", "executor", "provider", "agent" }), b.fallback(t.string(target, &.{ "executorAgent", "provider", "driverKind" }), mention.agent));
    const effort = b.fallback(t.string(args, &.{ "effort", "reasoningEffort" }), b.fallback(t.string(t.field(target, &.{"options"}), &.{"effort"}), mention.effort));
    const prompt = t.string(args, &.{ "prompt", "task", "brief", "message" });
    const role = b.fallback(t.string(args, &.{ "role", "title", "nickname", "description", "task_name", "name", "agentRole", "agent_type", "TypeName" }), t.shortPath(t.string(args, &.{"agentPath"})));
    var steps: std.ArrayList(ChildStep) = .empty;
    const list = t.field(args, &.{ "_steps", "childSteps", "recent_steps", "steps" });
    if (list == .array) for (list.array.items) |item| {
        const tool = t.string(item, &.{ "tool", "name", "title" });
        const target_text = if (item == .string) item.string else t.string(item, &.{ "target", "text", "description" });
        const arg_value = t.field(item, &.{ "arguments", "input" });
        const child_raw = if (arg_value == .null) "" else if (arg_value == .string) arg_value.string else try std.json.Stringify.valueAlloc(a, arg_value, .{});
        var semantic = try t.classifyIn(a, .{ .Kind = "tool", .Title = tool, .Text = child_raw });
        semantic.target = b.fallback(semantic.target, t.preview(target_text));
        try steps.append(a, .{ .tool = semantic, .status = t.string(item, &.{ "status", "state" }) });
    };
    var summary = output(t.field(args, &.{ "final_summary", "summary", "output", "result", "response" }), 0);
    if (summary.len == 0) summary = try t.outputText(a, b.fallback(e.OutputTail, b.fallback(doc.trailing, e.OutputHead)));
    const states = t.field(args, &.{"agentsStates"});
    if (summary.len == 0 and states == .object) {
        for (states.object.values()) |state| {
            summary = output(state, 0);
            if (summary.len > 0) break;
        }
    }
    return .{
        .runtime = b.fallback(runtime, runtimeFrom(e, model)),
        .role = b.fallback(role, if (t.nameIs(e.Kind, "subagent") and !t.nameIs(e.Title, "subagent")) e.Title else t.preview(prompt)),
        .model = model,
        .effort = effort,
        .status = statusOf(b.fallback(e.Status, t.string(args, &.{ "status", "state" })), live),
        .step_count = @max(steps.items.len, t.number(args, &.{ "_stepCount", "step_count", "childCount" })),
        .steps = steps.items,
        .prompt = prompt,
        .summary = summary,
    };
}

pub fn paintCard(f: *b.Frame, key: u64, r: b.R, e: b.p.Entry, live: bool, expanded: *bool) !f32 {
    const c = f.c;
    const data = try parseSubagent(c.temp(), e, live);
    const runtime = b.fallback(data.runtime, f.thread.Runtime);
    const running = data.status == .running;
    const failed = data.status == .failed;
    const p = c.palette;
    if ((try c.control(key, rect(r.x, r.y, r.w, 40), true)).clicked) {
        expanded.* = !expanded.*;
        c.requestFrame();
    }
    const children = data.steps[data.steps.len -| 6..];
    const body_x = r.x + 33;
    const body_w = @max(1, r.w - 45);
    const prompt_h: f32 = if (data.prompt.len > 0) 26 else 0;
    const result_y = r.y + 42 + prompt_h + 24 * b.num(children.len);
    const result_key = b.keyId(key, "result");
    const result_row = rect(body_x, result_y, body_w, 26);
    const has_result = expanded.* and data.summary.len > 0;
    const result_memory = try c.memory(result_key);
    if (has_result and (try c.control(result_key, result_row, true)).clicked) {
        result_memory.index = 1 - result_memory.index;
        c.requestFrame();
    }
    const show_result = has_result and result_memory.index == 1;
    var layout = try c.text.layoutLines(c.temp(), if (show_result) data.summary else "", .{ .px = 12 * c.scale }, @max(1, body_w - 16) * c.scale, .word, false);
    defer layout.deinit();
    const result_h = if (show_result) layout.metrics.height / c.scale + 12 else 0;
    const height = if (expanded.*) result_y - r.y + @as(f32, if (has_result) 26 else 0) + result_h + 6 else 40;
    try b.w.sectionCard(c, rect(r.x, r.y, r.w, height), .{ .radius = 12 });
    try c.agentTile(runtime, rect(r.x + 9, r.y + 9, 22, 22), running);
    const status = switch (data.status) {
        .running => if (f.s.language == .en) try std.fmt.allocPrint(c.temp(), "Running · {d} {s}", .{ data.step_count, if (data.step_count == 1) "step" else "steps" }) else try std.fmt.allocPrint(c.temp(), "运行中 · {d} 步", .{data.step_count}),
        .failed => f.s.tr("Failed", "失败"),
        .completed => f.s.tr("Completed", "已完成"),
        .interrupted => f.s.tr("Interrupted", "已中断"),
    };
    const ink = if (running) p.run_accent else if (failed) p.fail_accent else if (data.status == .completed) p.ok_text else p.text_muted;
    const badge_w = @min(@max(28, r.w * 0.42), try b.textWidth(c, status, 11, .medium) + 27);
    const sx = r.right() - 28 - badge_w;
    try c.box(rect(sx, r.y + 9, badge_w, 22), 11, b.ui.theme.withAlpha(ink, 0.13));
    try b.thinking_orb.paintPhase(f, rect(sx + 3, r.y + 11, 18, 18), runtime, switch (data.status) {
        .running => .subagent,
        .failed => .error_state,
        .completed => .done,
        .interrupted => .interrupted,
    }, running);
    try c.labelWeight(rect(sx + 21, r.y, badge_w - 24, 40), status, 11, .medium, ink, false);
    try c.icon(if (expanded.*) .chevron_up else .chevron_down, rect(r.right() - 19, r.y + 14, 12, 12), p.icon_muted);
    var title_end = sx - 6;
    if ((data.model.len > 0 or data.effort.len > 0) and title_end - r.x > 145) {
        const chip = if (data.model.len > 0 and data.effort.len > 0) try std.fmt.allocPrint(c.temp(), "{s} · {s}", .{ data.model, data.effort }) else b.fallback(data.model, data.effort);
        const width = @min((title_end - r.x - 40) * 0.55, try b.textWidth(c, chip, 11, .regular) + 14);
        try b.w.badge(c, rect(title_end - width, r.y + 10, width, 20), chip, .neutral);
        title_end -= width + 6;
    }
    try c.labelWeight(rect(r.x + 39, r.y, title_end - r.x - 39, 40), b.fallback(data.role, f.s.tr("Subagent", "子智能体")), 13, .semibold, p.text, false);
    if (expanded.*) {
        var y = r.y + 42;
        if (prompt_h > 0) {
            try c.label(rect(body_x, y, body_w, 26), t.firstLine(data.prompt), 12, p.text_muted, false);
            y += 26;
        }
        for (children) |step| {
            const color = if (b.contains(step.status, "fail")) p.fail_accent else p.icon_muted;
            try c.icon(step.tool.icon, rect(body_x, y + 5, 14, 14), color);
            const label = try std.fmt.allocPrint(c.temp(), "{s}  {s}", .{ f.s.tr(step.tool.verb_en, step.tool.verb_zh), step.tool.target });
            try c.label(rect(body_x + 21, y, body_w - 21, 24), label, 12, p.text, false);
            y += 24;
        }
        if (has_result) {
            try c.icon(if (show_result) .chevron_down else .chevron_right, rect(body_x, y + 7, 12, 12), p.icon_muted);
            const title = if (show_result) f.s.tr("Result", "结果") else try std.fmt.allocPrint(c.temp(), "{s} · {s}", .{ f.s.tr("Result", "结果"), t.firstLine(data.summary) });
            try c.labelWeight(rect(body_x + 18, y, body_w - 18, 26), title, 12, .medium, p.text_muted, false);
        }
        if (show_result) {
            try c.box(rect(body_x, result_row.bottom(), body_w, result_h), 8, p.code_bg);
            try layout.emitGlyphs(c.scene, (body_x + 8) * c.scale, (result_row.bottom() + 6) * c.scale, p.text);
        }
    }
    return height;
}

pub const RunnerFilter = enum { all, claude, codex, agy, pi, dim };
pub const StatusFilter = enum { all, running, completed, failed };

pub const DrawerState = struct {
    open: bool = false,
    runner_filter: RunnerFilter = .all,
    status_filter: StatusFilter = .all,
    expanded: std.AutoHashMapUnmanaged(u64, void) = .empty,
    scroll_y: f32 = 0,

    pub fn deinit(self: *DrawerState, a: A) void {
        self.expanded.deinit(a);
        self.* = .{};
    }
};

pub fn isSubagentEntry(e: b.p.Entry) bool {
    if (b.same(e.Kind, "subagent")) return true;
    if (!b.same(e.Kind, "tool")) return false;
    return b.contains(e.Title, "subagent") or b.contains(e.Title, "spawn_agent") or b.contains(e.Title, "delegate_task") or b.contains(e.Title, "collab:") or b.same(e.Title, "Agent");
}

pub fn isPeerMessage(e: b.p.Entry) bool {
    if (b.same(e.Kind, "peer") or b.same(e.Kind, "handoff")) return true;
    if (b.same(e.Kind, "tool") and (b.contains(e.Title, "send_message") or b.contains(e.Title, "message_send"))) return true;
    return false;
}

pub fn countForThread(f: *const b.Frame) usize {
    var count: usize = 0;
    for (f.store.timeline) |e| {
        if (isSubagentEntry(e) or isPeerMessage(e)) count += 1;
    }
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

/// Floating Subagent slide-over drawer rendered inside the workbench stage.
pub fn paintDrawer(f: *b.Frame, stage: b.R) !void {
    const c = f.c;
    const d = &f.s.subagent_drawer;
    if (d.open and c.layout.focus_trap == null) {
        for (c.events.items) |ev| {
            if (ev.input == .key and ev.input.key.code == .escape) {
                d.open = false;
                c.requestFrame();
                break;
            }
        }
    }
    const dur: f64 = if (d.open) 0.220 else 0.175;
    const slide = try c.tween(b.id("subagent.drawer.slide"), if (d.open) 1.0 else 0.0, dur, .softEase);
    const scrim_a = try c.tweenFade(b.id("subagent.drawer.scrim"), if (d.open) 1.0 else 0.0, dur, .softEase);
    if (!d.open and slide <= 0.005 and scrim_a <= 0.005) return;
    if (stage.w < 220 or stage.h < 160) return;

    const p = c.palette;
    const width = @min(410, @max(220, stage.w * 0.48));
    const drawer_x = stage.right() - width * slide;
    const panel = rect(drawer_x, stage.y + 4, width - 4, @max(0, stage.h - 8));

    try c.pushOverlay(null, false);
    defer c.popOverlay();
    c.layer.interactive = d.open;

    try c.scene.pushClip(c.pixels(stage), 13 * c.scale);
    defer c.scene.popClip() catch unreachable;

    // Smooth backdrop scrim fade (0 <-> 1) over the stage; clicking outside dismisses.
    if (scrim_a > 0.005) {
        const scrim_col = if (p.dark)
            b.ui.theme.rgba(0, 0, 0, 0.36 * scrim_a)
        else
            b.ui.theme.rgba(12, 16, 28, 0.16 * scrim_a);
        try c.box(stage, 13, scrim_col);
        if (d.open) {
            if ((try c.control(b.id("subagent.drawer.scrim"), stage, true)).clicked) {
                d.open = false;
                c.requestFrame();
            }
        }
    }

    const panel_first_item = c.scene.items.items.len;
    const panel_first_clip = c.scene.clips.items.len;
    defer {
        const panel_op = std.math.clamp(slide * 1.15, 0.0, 1.0);
        if (panel_op < 0.999) {
            c.scene.applyPoseAndOpacity(panel_first_item, panel_first_clip, 0, 0, 1, 1, 0, 0, panel_op);
        }
    }

    try c.region(b.id("subagent.drawer.bg"), panel, false, .default);
    try b.ui.glass.paintOverlayGlass(c, panel, 14, .popover);
    try c.scene.pushClip(c.pixels(panel.inset(.all(1))), 13 * c.scale);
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
    };
    var fx = panel.x + 12;
    for (runner_opts, 0..) |opt, i| {
        const lbl = f.s.tr(opt.en, opt.zh);
        const pw = 16 + try b.textWidth(c, lbl, 11, .medium);
        if (fx + pw > panel.right() - 12) break;
        const pr = rect(fx, y, pw, 22);
        const active = d.runner_filter == opt.f;
        const hit = try c.control(b.w.childId(b.id("subagent.filter.runner"), i), pr, true);
        try c.border(pr, 11, if (active) p.accent_surface else if (hit.hovered) p.surface_hover else p.surface, if (active) p.accent else p.border_subtle, 1);
        try c.labelWeight(pr, lbl, 11, .medium, if (active) p.accent else p.text_muted, true);
        if (hit.clicked) {
            d.runner_filter = opt.f;
            c.requestFrame();
        }
        fx += pw + 4;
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
    for (status_opts, 0..) |opt, i| {
        const lbl = f.s.tr(opt.en, opt.zh);
        const pw = 16 + try b.textWidth(c, lbl, 11, .medium);
        if (fx + pw > panel.right() - 12) break;
        const pr = rect(fx, y, pw, 22);
        const active = d.status_filter == opt.f;
        const hit = try c.control(b.w.childId(b.id("subagent.filter.status"), i), pr, true);
        try c.border(pr, 11, if (active) p.accent_surface else if (hit.hovered) p.surface_hover else p.surface, if (active) p.accent else p.border_subtle, 1);
        try c.labelWeight(pr, lbl, 11, .medium, if (active) p.accent else p.text_muted, true);
        if (hit.clicked) {
            d.status_filter = opt.f;
            c.requestFrame();
        }
        fx += pw + 4;
    }

    y += 28;
    try c.box(rect(panel.x + 12, y, panel.w - 24, 1), 0, p.border_subtle);
    y += 8;

    const body = rect(panel.x + 10, y, panel.w - 20, @max(0, panel.bottom() - y - 10));
    if (body.isEmpty()) return;
    const scroll_id = b.id("subagent.drawer.scroll");
    c.layer.wheel = scroll_id;
    for (c.events.items) |ev| {
        if (ev.target == scroll_id and ev.input == .scroll) {
            d.scroll_y = @max(0, d.scroll_y + ev.input.scroll.dy);
        }
    }
    try c.scene.pushClip(c.pixels(body), 0);
    defer c.scene.popClip() catch unreachable;
    const old_clip = c.layer.clip;
    c.layer.clip = old_clip.intersect(body);
    defer c.layer.clip = old_clip;

    var cy = body.y - d.scroll_y;
    var rendered: usize = 0;

    // 1. Task / handoff status cards
    const tid = f.store.active_thread;
    for (f.snap.Tasks orelse &.{}, 0..) |task, ti| {
        if (tid.len > 0 and !b.same(task.SourceThreadID, tid) and !b.same(task.TargetThreadID, tid) and !b.same(task.WorkerThreadID, tid)) continue;
        const card_r = rect(body.x + 2, cy, body.w - 4, 60);
        if (!card_r.intersect(body).isEmpty()) {
            try b.w.sectionCard(c, card_r, .{ .radius = 10 });
            const st_lbl = b.fallback(task.State, f.s.tr("Queued", "排队中"));
            const bw = @min(96, 16 + try b.textWidth(c, st_lbl, 10.5, .medium));
            try b.w.badge(c, rect(card_r.right() - bw - 8, card_r.y + 8, bw, 19), st_lbl, taskTone(task.State));
            try c.icon(.list_todo, rect(card_r.x + 9, card_r.y + 10, 14, 14), p.accent);
            try c.labelWeight(rect(card_r.x + 28, card_r.y + 6, @max(0, card_r.w - bw - 42), 22), b.fallback(task.Title, task.ID), 12.5, .semibold, p.text, false);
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
                try c.labelWeight(rect(br.x + 26, br.y + 5, br.w - 86, 20), head_lbl, 11.5, .semibold, p.info, false);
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
        if (!isSubagentEntry(e)) continue;
        const live_entry = f.run != null and (e.RunID.len == 0 or b.same(e.RunID, f.run.?.ID));
        const data = try parseSubagent(c.temp(), e, live_entry);
        const rt = b.fallback(data.runtime, f.thread.Runtime);
        if (!matchesRunner(d.runner_filter, rt)) continue;
        if (!matchesStatus(d.status_filter, data.status)) continue;

        const key = b.w.childId(b.id("subagent.drawer.item"), ei);
        var exp = d.expanded.contains(key);
        const card_h = try paintCard(f, key, rect(body.x + 2, cy, body.w - 4, 0), e, live_entry, &exp);
        if (exp != d.expanded.contains(key)) {
            if (exp) try d.expanded.put(f.s.allocator, key, {}) else _ = d.expanded.remove(key);
        }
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
    const content_h = cy + d.scroll_y - body.y;
    const max_scroll = @max(0, content_h - body.h);
    d.scroll_y = std.math.clamp(d.scroll_y, 0, max_scroll);
}
