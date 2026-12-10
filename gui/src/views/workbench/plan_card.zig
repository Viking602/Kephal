//! Plan steps and both workbench presentations share one parsed snapshot.
const std = @import("std");
const b = @import("mod.zig");
const t = @import("tool_classify.zig");
const rect = b.rect;

pub const StepStatus = enum { pending, in_progress, completed, failed, skipped };
pub const Step = struct { text: []const u8, status: StepStatus };
pub const PlanData = struct {
    steps: []const Step,
    explanation: []const u8 = "",
    completed: usize = 0,
    failed: usize = 0,
    skipped: usize = 0,
    active: ?usize = null,

    pub fn allDone(plan: PlanData) bool {
        return plan.steps.len > 0 and plan.completed + plan.skipped == plan.steps.len;
    }

    pub fn current(plan: PlanData) ?Step {
        if (plan.active) |i| return plan.steps[i];
        for ([_]StepStatus{ .failed, .pending }) |status| {
            for (plan.steps) |step| if (step.status == status) return step;
        }
        return if (plan.steps.len > 0) plan.steps[plan.steps.len - 1] else null;
    }
};

fn statusOf(s: []const u8) StepStatus {
    if (t.oneOf(s, &.{ "completed", "done", "complete", "success" })) return .completed;
    if (t.oneOf(s, &.{ "inProgress", "active", "running", "in progress" })) return .in_progress;
    if (t.oneOf(s, &.{ "failed", "error", "blocked" })) return .failed;
    if (t.oneOf(s, &.{ "skipped", "cancelled", "canceled" })) return .skipped;
    return .pending;
}

fn markdownStep(raw: []const u8) ?Step {
    var line = t.trim(raw);
    if (line.len < 3) return null;
    var numbered = false;
    if (std.ascii.isDigit(line[0])) {
        var i: usize = 1;
        while (i < line.len and std.ascii.isDigit(line[i])) i += 1;
        if (i + 1 >= line.len or (line[i] != '.' and line[i] != ')') or !std.ascii.isWhitespace(line[i + 1])) return null;
        line = t.trim(line[i + 1 ..]);
        numbered = true;
    } else if (std.mem.startsWith(u8, line, "- ") or std.mem.startsWith(u8, line, "* ")) line = t.trim(line[2..]) else return null;
    var status: StepStatus = .pending;
    if (line.len >= 3 and line[0] == '[' and line[2] == ']') {
        status = switch (line[1]) {
            'x', 'X' => .completed,
            ' ' => .pending,
            '~', '>' => .in_progress,
            '!' => .failed,
            '-' => .skipped,
            else => return null,
        };
        line = t.trim(line[3..]);
    } else if (!numbered) return null;
    return if (line.len > 0) .{ .text = line, .status = status } else null;
}

/// Plan text and step storage live as long as the entry and caller's arena.
pub fn parsePlan(a: std.mem.Allocator, e: b.p.Entry) !?PlanData {
    var steps: std.ArrayList(Step) = .empty;
    const doc = try t.payload(a, e.Text);
    var list = t.planSteps(doc.args);
    if (list == .null and (t.nameIs(e.Kind, "plan") or t.oneOf(e.Title, &.{ "todo_write", "write_todos" }))) list = t.field(doc.args, &.{ "entries", "items" });
    if (list == .array) {
        for (list.array.items) |item| {
            const text = t.trim(if (item == .string) item.string else t.string(item, &.{ "step", "title", "content", "text", "activeForm" }));
            if (text.len != 0) try steps.append(a, .{ .text = text, .status = statusOf(t.string(item, &.{ "status", "state" })) });
        }
    } else if (doc.root == .null) {
        var lines = std.mem.splitScalar(u8, doc.trailing, '\n');
        while (lines.next()) |line| if (markdownStep(line)) |step| try steps.append(a, step);
    }
    if (steps.items.len == 0) {
        // Markdown-only implementation plans (e.g. prose without bullets) still render an Implementation plan card.
        const raw_body = t.trim(if (doc.root == .null) doc.trailing else t.string(doc.args, &.{ "explanation", "plan", "summary", "text" }));
        if (t.nameIs(e.Kind, "plan") and raw_body.len > 0) {
            return .{ .steps = &.{}, .explanation = raw_body };
        }
        return null;
    }
    var explanation = t.string(doc.args, &.{"explanation"});
    if (explanation.len == 0) explanation = t.string(t.field(doc.args, &.{"plan"}), &.{"explanation"});
    var data: PlanData = .{ .steps = steps.items, .explanation = t.trim(explanation) };
    for (data.steps, 0..) |step, i| switch (step.status) {
        .completed => data.completed += 1,
        .failed => data.failed += 1,
        .skipped => data.skipped += 1,
        .in_progress => if (data.active == null) {
            data.active = i;
        },
        else => {},
    };
    return data;
}

const alpha = b.ui.theme.withAlpha;
pub const Drag = struct { y: f32, fraction: f32, moved: bool = false };

fn dot(c: *b.C, x: f32, y: f32, radius: f32, ink: b.w.Color) !void {
    try c.box(rect(x - radius, y - radius, 2 * radius, 2 * radius), radius, ink);
}

fn orbit(f: *b.Frame, r: b.R, plan: PlanData) !void {
    const c = f.c;
    const x = r.x + r.w / 2;
    const y = r.y + r.h / 2;
    const ink = if (plan.failed > 0) c.palette.fail_accent else if (plan.allDone()) c.palette.success else c.palette.accent;
    try c.border(r, r.h / 2, alpha(ink, 0.08), alpha(ink, 0.4), 1);
    try b.live_shimmer.paintPulseDot(f, x, y, r.w * 0.25, ink, plan.active != null and plan.failed == 0 and b.isAnimatingRun(f, f.run));
}

fn pill(c: *b.C, r: b.R, label: []const u8, ink: b.w.Color, size: f32) !void {
    try c.border(r, r.h / 2, alpha(ink, if (c.palette.dark) 0.17 else 0.10), alpha(ink, 0.24), 1);
    var line = try c.text.layoutLines(c.temp(), label, .{ .px = size * c.scale, .weight = .medium, .tnum = true }, @max(1, r.w - 10) * c.scale, .none, true);
    defer line.deinit();
    try line.emitGlyphs(c.scene, (r.x + r.w / 2) * c.scale - line.metrics.width / 2, (r.y + r.h / 2) * c.scale - line.line_height / 2, ink);
}

fn planProgressBadges(f: *b.Frame, r: b.R, plan: PlanData, prefix: ?[]const u8) !f32 {
    if (r.w <= 0) return r.x;
    const c = f.c;
    const main = if (prefix) |label|
        try std.fmt.allocPrint(c.temp(), "{s} {d}/{d}", .{ label, plan.completed, plan.steps.len })
    else
        try std.fmt.allocPrint(c.temp(), "{d}/{d}", .{ plan.completed, plan.steps.len });
    const w = @min(r.w, 18 + try b.textWidth(c, main, 11, .medium));
    try pill(c, rect(r.x, r.y, w, 22), main, if (plan.allDone()) c.palette.success else c.palette.accent, 11);
    if (plan.failed + plan.skipped > 0) {
        const fail = plan.failed > 0;
        const label = try std.fmt.allocPrint(c.temp(), "{d} {s}", .{ if (fail) plan.failed else plan.skipped, if (fail) f.s.tr("failed", "失败") else f.s.tr("skipped", "跳过") });
        const width = 18 + try b.textWidth(c, label, 11, .medium);
        if (w + 6 + width <= r.w) {
            const badge = rect(r.x + w + 6, r.y, width, 22);
            try pill(c, badge, label, if (fail) c.palette.fail_accent else c.palette.text_subtle, 11);
            return badge.right();
        }
    }
    return r.x + w;
}

fn planExpandTogglePill(f: *b.Frame, r: b.R, open: bool, progress: f32) !f32 {
    const c = f.c;
    const label = if (open) f.s.tr("Collapse", "收起") else f.s.tr("Expand", "展开");
    const width = 30 + try b.textWidth(c, label, 11, .medium);
    const box = rect(r.right() - width, r.y + (r.h - 23) / 2, width, 23);
    try c.border(box, 11.5, alpha(c.palette.surface_raised, 0.5), c.palette.border_subtle, 1);
    try c.labelWeight(rect(box.x + 8, box.y, box.w - 22, 23), label, 11, .medium, c.palette.text_muted, false);
    try b.live_shimmer.paintDownChevron(c, rect(box.right() - 19, box.y + 5.5, 12, 12), progress, c.palette.icon_muted);
    return box.x;
}

fn inlineHeaderContent(f: *b.Frame, r: b.R, plan: PlanData, open: bool) !void {
    if (r.w < 22) return;
    const c = f.c;
    const p = c.palette;
    const tile_color = if (plan.failed > 0) p.danger else if (plan.allDone()) p.success else p.accent;
    const tile = rect(r.x, r.y + (r.h - 22) / 2, 22, 22);
    try c.border(tile, 6.5, alpha(tile_color, if (p.dark) 0.18 else 0.11), alpha(tile_color, if (p.dark) 0.30 else 0.24), 1);
    try c.icon(.list_checks, tile.inset(.all(4.75)), tile_color);

    const title = f.s.tr("Execution plan", "执行计划");
    const title_x = tile.right() + 8;
    const title_w = @min(r.right() - title_x, try b.textWidth(c, title, 12.5, .medium));
    try c.labelWeight(rect(title_x, r.y, title_w, r.h), title, 12.5, .medium, p.text, false);
    const badges_x = title_x + title_w + 8;
    const badges_end = try planProgressBadges(f, rect(badges_x, tile.y, r.right() - badges_x, tile.h), plan, null);
    if (!open) if (plan.current()) |step| {
        const divider_x = badges_end + 8;
        const divider_w = try b.textWidth(c, "·", 11, .regular);
        const step_x = divider_x + divider_w + 8;
        if (r.right() - step_x >= 12) {
            try c.label(rect(divider_x, r.y, divider_w, r.h), "·", 11, p.text_subtle, false);
            try c.label(rect(step_x, r.y, r.right() - step_x, r.h), step.text, 12, p.text_muted, false);
        }
    };
}

fn header(f: *b.Frame, key: u64, r: b.R, plan: PlanData, open: *bool, progress: f32, shade: bool) !void {
    const c = f.c;
    if ((try c.control(key, r, true)).clicked) {
        open.* = !open.*;
        c.requestFrame();
    }
    const padding: f32 = if (shade) 12 else 11;
    const toggle_x = try planExpandTogglePill(f, r.inset(.symmetric(padding, 0)), open.*, progress);
    if (shade) {
        try orbit(f, rect(r.x + 12, r.y + 11, 16, 16), plan);
        const cap = rect(toggle_x - 34, r.y + 9, 28, 20);
        try c.border(cap, 6, alpha(c.palette.surface_raised, 0.55), c.palette.border_subtle, 1);
        try c.labelStyled(cap, "Esc", .{ .px = 9.5, .mono = true, .weight = .medium, .color = c.palette.text_subtle, .align_x = .center });
        _ = try planProgressBadges(f, rect(r.x + 36, r.y + 8, cap.x - r.x - 42, 22), plan, f.s.tr("Task progress", "任务进度"));
    } else {
        const left = r.x + padding;
        try inlineHeaderContent(f, rect(left, r.y, toggle_x - 8 - left, r.h), plan, open.*);
    }
    if (shade or progress > 0) try c.box(rect(r.x, r.bottom() - 1, r.w, 1), 0, alpha(c.palette.border_subtle, 0.65));
}

fn renderPlanStepRail(f: *b.Frame, area: b.R, plan: PlanData, clip: b.R) !void {
    const c = f.c;
    const p = c.palette;
    const first: usize = @intFromFloat(@max(0, @floor((clip.y - area.y) / 36)));
    if (first >= plan.steps.len) return;
    for (plan.steps[first..], first..) |step, i| {
        const row = rect(area.x, area.y + b.num(i) * 36, area.w, 36);
        if (row.y >= clip.bottom()) break;
        if (row.bottom() <= clip.y) continue;
        const active = step.status == .in_progress;
        const failed = step.status == .failed;
        const ink = switch (step.status) {
            .completed => p.success,
            .failed => p.danger,
            .in_progress => p.accent,
            else => p.border_strong,
        };
        if (active or failed) {
            const fill = if (active and !p.dark) alpha(b.ui.theme.hex(0xffffff), b.ui.theme.glassTint(0.62, p.glass_level)) else alpha(ink, if (p.dark) 0.11 else 0.055);
            try c.border(row.inset(.symmetric(0, 2)), 10, fill, alpha(ink, if (failed and !p.dark) 0.20 else 0.24), 1);
        }
        const x = row.x + 19;
        const y = row.y + 18;
        if (i != 0) try c.box(rect(x - 0.75, row.y, 1.5, 12), 0, alpha(ink, 0.42));
        if (i + 1 < plan.steps.len) try c.box(rect(x - 0.75, y + 6, 1.5, 12), 0, alpha(ink, 0.42));
        switch (step.status) {
            .completed => {
                try dot(c, x, y, 5.5, ink);
                try dot(c, x, y, 2, p.surface_raised);
            },
            .failed, .in_progress => {
                try dot(c, x, y, if (failed) 7.2 else 7.4, alpha(ink, 0.18));
                try dot(c, x, y, if (failed) 4.3 else 4.1, ink);
            },
            .skipped => try dot(c, x, y, 4, alpha(p.text_subtle, 0.36)),
            .pending => try c.border(rect(x - 4.4, y - 4.4, 8.8, 8.8), 4.4, @splat(0), ink, 1.4),
        }
        const state = switch (step.status) {
            .completed => f.s.tr("Completed", "已完成"),
            .failed => f.s.tr("Failed", "失败"),
            .in_progress => f.s.tr("In progress", "进行中"),
            .pending => f.s.tr("Not started", "未开始"),
            .skipped => f.s.tr("Skipped", "已跳过"),
        };
        const width = 16 + try b.textWidth(c, state, 11, .medium);
        const label = rect(row.right() - width - 8, y - 10, width, 20);
        if (active or failed) try pill(c, label, state, ink, 10.5) else try c.labelStyled(label, state, .{ .px = 11, .color = if (step.status == .completed) ink else p.text_subtle, .align_x = .right });
        const text_ink = switch (step.status) {
            .failed => p.danger,
            .skipped => p.text_subtle,
            .completed => b.ui.theme.mix(p.text, p.text_muted, 0.22),
            .in_progress => p.text,
            .pending => p.text_muted,
        };
        try c.labelWeight(rect(x + 19, row.y, label.x - x - 23, 36), step.text, 12.5, b.weight(450), text_ink, false);
    }
}

fn layoutExplanation(c: *b.C, r: b.R, bytes: []const u8, paint: bool) !f32 {
    if (bytes.len == 0) return 0;
    var layout = try c.text.layoutLines(c.temp(), bytes, .{ .px = 12 * c.scale }, @max(1, r.w - 40) * c.scale, .word, false);
    defer layout.deinit();
    if (paint) try layout.emitGlyphs(c.scene, (r.x + 20) * c.scale, r.y * c.scale, c.palette.text_muted);
    return layout.metrics.height / c.scale + 6;
}

fn bodyHeight(c: *b.C, r: b.R, plan: PlanData) !f32 {
    return 18 + b.num(plan.steps.len) * 36 + try layoutExplanation(c, r, plan.explanation, false);
}

fn planBody(f: *b.Frame, r: b.R, plan: PlanData, offset: f32) !void {
    const c = f.c;
    const clip = r.intersect(c.layer.clip);
    if (clip.isEmpty()) return;
    try c.scene.pushClip(c.pixels(clip), 0);
    defer c.scene.popClip() catch unreachable;
    const top = rect(r.x, r.y + 6 - offset, r.w, 0);
    const h = try layoutExplanation(c, top, plan.explanation, true);
    try renderPlanStepRail(f, rect(r.x + 10, top.y + h, r.w - 20, 0), plan, clip);
}

pub fn paintCard(f: *b.Frame, key: u64, r: b.R, plan: PlanData, expanded: *bool) !f32 {
    const c = f.c;
    const progress = std.math.clamp(try c.spring(b.keyId(key, "body"), if (expanded.*) 1 else 0), 0, 1);
    const height = 38 + progress * try bodyHeight(c, r, plan);
    try b.w.glassCard(c, rect(r.x, r.y, r.w, height), .{ .radius = 12 });
    try header(f, key, rect(r.x, r.y, r.w, 38), plan, expanded, progress, false);
    if (progress > 0) try planBody(f, rect(r.x, r.y + 38, r.w, height - 38), plan, 0);
    return height;
}

// Clip the top corners and top border into the attachment edge. The glass
// primitive has one radius, so its material extends behind the session header.
fn hangingGlass(c: *b.C, r: b.R, radius: f32, is_sheet: bool, elevated: bool) !void {
    if (r.isEmpty()) return;
    try c.scene.pushClip(c.pixels(r), 0);
    defer c.scene.popClip() catch unreachable;
    const surface = rect(r.x, r.y - radius, r.w, r.h + radius);
    if (is_sheet) {
        // Veil high-contrast chat glyphs before sampling the sheet's glass.
        try c.box(surface, radius, alpha(c.palette.panel_opaque, 0.78));
        try b.ui.glass.paintOverlayGlass(c, surface, radius, .dropdown);
    } else try b.ui.glass.paintFloatingGlass(c, surface, radius, elevated);
}

fn scrollBody(c: *b.C, key: u64, r: b.R, limit: f32) !f32 {
    const memory = try c.memory(key);
    const wheel = c.layer.wheel;
    c.layer.wheel = key;
    defer c.layer.wheel = wheel;
    try c.region(key, r, true, .default);
    for (c.events.items) |ev| if (ev.target == key) switch (ev.input) {
        .scroll => |s| memory.scroll_x += s.dy,
        .key => |k| switch (k.code) {
            .up => memory.scroll_x -= 36,
            .down => memory.scroll_x += 36,
            .page_up => memory.scroll_x -= r.h,
            .page_down => memory.scroll_x += r.h,
            .home => memory.scroll_x = 0,
            .end => memory.scroll_x = limit,
            else => {},
        },
        else => {},
    };
    memory.scroll_x = std.math.clamp(memory.scroll_x, 0, limit);
    return memory.scroll_x;
}

pub fn paintTopPulldown(f: *b.Frame, pane: b.R, plan: PlanData, expanded: *bool) !f32 {
    const c = f.c;
    const key = b.keyId(b.id("plan.shade"), f.thread.ID);
    const spring_key = b.keyId(key, "unroll");
    const width = @min(pane.w, std.math.clamp(pane.w - 32, 300, 520));
    const bounds = rect(pane.x + (pane.w - width) / 2, pane.y, width, 0);
    const content_h = try bodyHeight(c, bounds, plan);
    const body_h = @min(300, content_h, @max(0, pane.h - 62));
    const height = body_h + 38;
    var progress = std.math.clamp(try c.spring(spring_key, if (expanded.*) 1 else 0), 0, 1);
    const drag = &f.s.timeline.dock_drag;
    for (c.events.items) |ev| {
        if (ev.target == key) switch (ev.input) {
            .down => |at| drag.* = .{ .y = at.y, .fraction = progress },
            .up, .move => |at| if (drag.*) |*d| {
                const dy = at.y - d.y;
                d.moved = d.moved or @abs(dy) > 3;
                if (d.moved) {
                    progress = std.math.clamp(d.fraction + dy / height, 0, 1);
                    (try c.memory(spring_key)).spring = .init(progress);
                }
                if (ev.input == .up) {
                    if (d.moved) expanded.* = progress >= (if (expanded.*) @as(f32, 0.76) else 0.24) else if (ev.clicked) expanded.* = !expanded.*;
                    drag.* = null;
                }
                c.requestFrame();
            },
            .key => |k| if (k.code == .enter or k.code == .space) {
                expanded.* = !expanded.*;
                c.requestFrame();
            },
            else => {},
        };
        if (ev.input == .blur) drag.* = null;
        if (c.layout.focus_trap == null and ev.input == .key and ev.input.key.code == .escape and expanded.*) {
            expanded.* = false;
            drag.* = null;
            c.requestFrame();
        }
    }
    if (drag.*) |d| if (d.moved) {
        progress = std.math.clamp(d.fraction + (c.pointer.y - d.y) / height, 0, 1);
        (try c.memory(spring_key)).spring = .init(progress);
    };
    if (expanded.* or drag.* != null) {
        if ((try c.control(b.keyId(key, "outside"), pane, true)).clicked) {
            expanded.* = false;
            c.requestFrame();
        }
    }
    const edge = pane.y + progress * height;
    if (progress > 0.001) {
        const sheet = rect(bounds.x, edge - height, width, height);
        const visible = rect(bounds.x, pane.y, width, edge - pane.y);
        const previous = c.layer.clip;
        c.layer.clip = previous.intersect(visible);
        defer c.layer.clip = previous;
        try c.scene.pushClip(c.pixels(c.layer.clip), 0);
        defer c.scene.popClip() catch unreachable;
        try hangingGlass(c, sheet, 14, true, false);
        try header(f, b.keyId(key, "header"), rect(sheet.x, sheet.y, width, 38), plan, expanded, progress, true);
        const body = rect(sheet.x, sheet.y + 38, width, body_h);
        const offset = try scrollBody(c, b.keyId(key, "scroll"), body, content_h - body_h);
        try planBody(f, body, plan, offset);
    }
    const counter = try std.fmt.allocPrint(c.temp(), "{d}/{d}", .{ plan.completed, plan.steps.len });
    var line = try c.text.shapeSingleLine(counter, .{ .px = 11.5 * c.scale, .weight = .medium, .tnum = true });
    defer line.deinit();
    const tab_w = 9 + 13 + 5.5 + line.width / c.scale + 5.5 + 11.5 + 10;
    const tab = rect(pane.x + (pane.w - tab_w) / 2, edge, tab_w, 24);
    const elevated = expanded.* or drag.* != null or tab.contains(c.pointer);
    try hangingGlass(c, tab, 10, false, elevated);
    try c.region(key, tab, true, .pointer);
    try orbit(f, rect(tab.x + 9, tab.y + 5.5, 13, 13), plan);
    const ink = if (plan.allDone()) c.palette.success else if (plan.failed > 0) c.palette.fail_accent else c.palette.text;
    try line.emit(c.scene, (tab.x + 27.5) * c.scale, (tab.y + 12) * c.scale + (line.ascent - line.descent) / 2, ink);
    try b.live_shimmer.paintDownChevron(c, rect(tab.right() - 21.5, tab.y + 6.25, 11.5, 11.5), progress, if (elevated) c.palette.text else c.palette.icon_muted);
    return edge - pane.y + tab.h;
}
