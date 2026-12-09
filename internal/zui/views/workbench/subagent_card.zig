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
