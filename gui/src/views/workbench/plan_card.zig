//! Plan steps and both workbench presentations share one parsed snapshot.
const std = @import("std");
const b = @import("mod.zig");
const t = @import("tool_classify.zig");
const rect = b.rect;

pub const StepStatus = enum { pending, in_progress, completed, failed, cancelled, skipped };
pub const Step = struct { text: []const u8, status: StepStatus };
pub const PlanData = struct {
    steps: []const Step,
    explanation: []const u8 = "",
    completed: usize = 0,
    failed: usize = 0,
    cancelled: usize = 0,
    skipped: usize = 0,
    active: ?usize = null,
    run_cancelled: bool = false,

    pub fn allDone(plan: PlanData) bool {
        return plan.steps.len > 0 and plan.completed + plan.skipped == plan.steps.len;
    }

    pub fn isCancelledIncomplete(plan: PlanData) bool {
        if (plan.steps.len == 0 or plan.allDone()) return false;
        return plan.run_cancelled or plan.cancelled > 0;
    }

    pub fn effectiveStepStatus(plan: PlanData, step: Step) StepStatus {
        if (plan.run_cancelled and (step.status == .in_progress or step.status == .pending)) {
            return .cancelled;
        }
        return step.status;
    }

    pub fn isTaskRunning(plan: PlanData, f: *const b.Frame) bool {
        return plan.active != null and !plan.run_cancelled and !plan.allDone() and b.isAnimatingRun(f, f.run);
    }

    pub fn current(plan: PlanData) ?Step {
        if (!plan.run_cancelled) {
            if (plan.active) |i| return plan.steps[i];
        }
        for ([_]StepStatus{ .failed, .cancelled, .pending, .in_progress }) |status| {
            for (plan.steps) |step| if (plan.effectiveStepStatus(step) == status) return step;
        }
        return if (plan.steps.len > 0) plan.steps[plan.steps.len - 1] else null;
    }
};

fn statusOf(s: []const u8) StepStatus {
    if (t.oneOf(s, &.{ "completed", "done", "complete", "success" })) return .completed;
    if (t.oneOf(s, &.{ "inProgress", "active", "running", "in progress" })) return .in_progress;
    if (t.oneOf(s, &.{ "failed", "error", "blocked" })) return .failed;
    if (t.oneOf(s, &.{ "cancelled", "canceled", "interrupted", "aborted", "stopped" })) return .cancelled;
    if (t.oneOf(s, &.{"skipped"})) return .skipped;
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
        .cancelled => data.cancelled += 1,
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

const blink_period_sec: f64 = 1.35;

fn taskBlinkPhase(now: f64) f32 {
    return @floatCast(@mod(now, blink_period_sec) / blink_period_sec);
}

fn taskBlinkWave(now: f64) f32 {
    return 0.5 + 0.5 * @cos(2 * std.math.pi * taskBlinkPhase(now));
}

fn paintTaskBlinkDot(f: *b.Frame, center_x: f32, center_y: f32, radius: f32, color: b.w.Color, active: bool) !void {
    const c = f.c;
    const bounds = rect(center_x - 2.6 * radius, center_y - 2.6 * radius, 5.2 * radius, 5.2 * radius);
    if (bounds.intersect(c.layer.clip).isEmpty()) return;
    const animate = active and !c.instant_transition and !c.paused() and !c.scheduler.reduce_motion;
    if (animate) {
        c.animateSubtle();
        const phase = taskBlinkPhase(c.workbench_time);
        const wave = 0.5 + 0.5 * @cos(2 * std.math.pi * phase);
        const fade = (1.0 - phase) * (1.0 - phase);
        const outer = radius * (1.0 + 1.45 * phase);
        const aura = rect(center_x - outer, center_y - outer, 2 * outer, 2 * outer);
        try c.border(aura, outer, alpha(color, color[3] * 0.22 * fade), alpha(color, color[3] * 0.62 * fade), @max(@as(f32, 1.0), radius * 0.34));
        const core_r = radius * (0.86 + 0.20 * wave);
        const core = alpha(color, color[3] * (0.28 + 0.72 * wave));
        try dot(c, center_x, center_y, core_r, core);
    } else {
        try dot(c, center_x, center_y, radius, color);
    }
}

fn paintStatusGlyphBadge(c: *b.C, r: b.R, icon: b.w.IconId, ink: b.w.Color, inset_ratio: f32) !void {
    const p = c.palette;
    try c.border(r, r.h / 2, alpha(ink, if (p.dark) 0.22 else 0.14), alpha(ink, if (p.dark) 0.58 else 0.52), 1);
    try c.icon(icon, r.inset(.all(r.w * inset_ratio)), ink);
}

fn orbit(f: *b.Frame, r: b.R, plan: PlanData) !void {
    const c = f.c;
    if (plan.allDone()) {
        try paintStatusGlyphBadge(c, r, .check, c.palette.success, 0.17);
        return;
    }
    if (plan.isCancelledIncomplete()) {
        try paintStatusGlyphBadge(c, r, .x, c.palette.fail_accent, 0.19);
        return;
    }
    const x = r.x + r.w / 2;
    const y = r.y + r.h / 2;
    const running = plan.isTaskRunning(f);
    const ink = if (plan.failed > 0) c.palette.fail_accent else c.palette.accent;
    if (running and !c.instant_transition and !c.paused() and !c.scheduler.reduce_motion) {
        const wave = taskBlinkWave(c.workbench_time);
        try c.border(r, r.h / 2, alpha(ink, 0.06 + 0.16 * wave), alpha(ink, 0.28 + 0.50 * wave), 1);
        try paintTaskBlinkDot(f, x, y, r.w * 0.25, ink, true);
    } else {
        try c.border(r, r.h / 2, alpha(ink, 0.08), alpha(ink, 0.4), 1);
        try dot(c, x, y, r.w * 0.25, ink);
    }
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
    const cancelled = plan.isCancelledIncomplete();
    const main = if (prefix) |label|
        try std.fmt.allocPrint(c.temp(), "{s} {d}/{d}", .{ label, plan.completed, plan.steps.len })
    else
        try std.fmt.allocPrint(c.temp(), "{d}/{d}", .{ plan.completed, plan.steps.len });
    const w = @min(r.w, 18 + try b.textWidth(c, main, 11, .medium));
    const main_ink = if (plan.allDone()) c.palette.success else if (cancelled) c.palette.fail_accent else c.palette.accent;
    try pill(c, rect(r.x, r.y, w, 22), main, main_ink, 11);
    if (plan.failed > 0 or cancelled or plan.skipped > 0) {
        const label = if (plan.failed > 0)
            try std.fmt.allocPrint(c.temp(), "{d} {s}", .{ plan.failed, f.s.tr("failed", "失败") })
        else if (cancelled)
            (if (plan.cancelled > 0 and !plan.run_cancelled)
                try std.fmt.allocPrint(c.temp(), "{d} {s}", .{ plan.cancelled, f.s.tr("cancelled", "取消") })
            else
                f.s.tr("Cancelled", "已取消"))
        else
            try std.fmt.allocPrint(c.temp(), "{d} {s}", .{ plan.skipped, f.s.tr("skipped", "跳过") });
        const width = 18 + try b.textWidth(c, label, 11, .medium);
        if (w + 6 + width <= r.w) {
            const badge = rect(r.x + w + 6, r.y, width, 22);
            const badge_ink = if (plan.failed > 0 or cancelled) c.palette.fail_accent else c.palette.text_subtle;
            try pill(c, badge, label, badge_ink, 11);
            return badge.right();
        }
    }
    return r.x + w;
}

fn planExpandTogglePill(f: *b.Frame, key: u64, r: b.R, open: bool, progress: f32, header_hit: b.w.Interaction) !f32 {
    const c = f.c;
    const p = c.palette;
    const label = if (open) f.s.tr("Collapse", "收起") else f.s.tr("Expand", "展开");
    const width = 30 + try b.textWidth(c, label, 11, .medium);
    const box = rect(r.right() - width, r.y + (r.h - 24) / 2, width, 24);
    const hovered = header_hit.hovered and box.contains(c.pointer);
    const pressed = header_hit.pressed and box.contains(c.pointer);
    const focused = header_hit.focused and c.focus_visible;
    const toggle_hit: b.w.Interaction = .{ .hovered = hovered, .pressed = pressed, .focused = focused };
    const press = try b.w.ButtonPress.begin(c, key, toggle_hit);
    defer press.apply(c, box);
    press.trackPointer(c, box);
    try b.ui.glass.paintHoverLiquidButton(
        c,
        box,
        box.h / 2,
        .subtle,
        hovered,
        pressed,
        focused,
        false,
        false,
        press.hover,
        press.lean(c, box),
        std.math.clamp(press.amount, 0, 1),
        press.light,
    );
    const active = hovered or pressed;
    try c.labelWeight(rect(box.x + 8, box.y, box.w - 22, box.h), label, 11, .medium, if (active) p.text else p.text_muted, false);
    try b.live_shimmer.paintDownChevron(c, rect(box.right() - 19, box.y + (box.h - 12) / 2, 12, 12), progress, if (active) p.text else p.icon_muted);
    return box.x;
}

fn inlineHeaderContent(f: *b.Frame, r: b.R, plan: PlanData, open: bool) !void {
    if (r.w < 22) return;
    const c = f.c;
    const p = c.palette;
    const cancelled = plan.isCancelledIncomplete();
    const running = plan.isTaskRunning(f);
    const tile_color = if (plan.failed > 0 or cancelled) p.danger else if (plan.allDone()) p.success else p.accent;
    const tile = rect(r.x, r.y + (r.h - 22) / 2, 22, 22);
    try c.border(tile, 6.5, alpha(tile_color, if (p.dark) 0.18 else 0.11), alpha(tile_color, if (p.dark) 0.30 else 0.24), 1);
    if (plan.allDone()) {
        try c.icon(.check, tile.inset(.all(4.5)), tile_color);
    } else if (cancelled) {
        try c.icon(.x, tile.inset(.all(4.75)), tile_color);
    } else if (running and !c.instant_transition and !c.paused() and !c.scheduler.reduce_motion) {
        try paintTaskBlinkDot(f, tile.x + tile.w / 2, tile.y + tile.h / 2, 3.8, tile_color, true);
    } else {
        try c.icon(.list_checks, tile.inset(.all(4.75)), tile_color);
    }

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
    const hit = try c.control(key, r, true);
    if (hit.clicked) {
        open.* = !open.*;
        c.requestFrame();
    }
    const padding: f32 = if (shade) 12 else 11;
    const toggle_x = try planExpandTogglePill(f, b.keyId(key, "toggle"), r.inset(.symmetric(padding, 0)), open.*, progress, hit);
    if (shade) {
        try orbit(f, rect(r.x + 12, r.y + 11, 16, 16), plan);
        _ = try planProgressBadges(f, rect(r.x + 36, r.y + 8, @max(0, toggle_x - r.x - 44), 22), plan, f.s.tr("Task progress", "任务进度"));
    } else {
        const left = r.x + padding;
        try inlineHeaderContent(f, rect(left, r.y, toggle_x - 8 - left, r.h), plan, open.*);
    }
    if (shade or progress > 0) try c.box(rect(r.x, r.bottom() - 1, r.w, 1), 0, alpha(c.palette.border_subtle, if (shade) 0.45 else 0.65));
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
        const status = plan.effectiveStepStatus(step);
        const active = status == .in_progress;
        const failed = status == .failed;
        const ink = switch (status) {
            .completed => p.success,
            .failed, .cancelled => p.danger,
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
        switch (status) {
            .completed => {
                try paintStatusGlyphBadge(c, rect(x - 6, y - 6, 12, 12), .check, ink, 0.17);
            },
            .cancelled => {
                try paintStatusGlyphBadge(c, rect(x - 6, y - 6, 12, 12), .x, ink, 0.19);
            },
            .failed => {
                try paintStatusGlyphBadge(c, rect(x - 6, y - 6, 12, 12), .x, ink, 0.19);
            },
            .in_progress => {
                if (!plan.run_cancelled and b.isAnimatingRun(f, f.run) and !c.instant_transition and !c.paused() and !c.scheduler.reduce_motion) {
                    try paintTaskBlinkDot(f, x, y, 4.1, ink, true);
                } else {
                    try dot(c, x, y, 7.4, alpha(ink, 0.18));
                    try dot(c, x, y, 4.1, ink);
                }
            },
            .skipped => try dot(c, x, y, 4, alpha(p.text_subtle, 0.36)),
            .pending => try c.border(rect(x - 4.4, y - 4.4, 8.8, 8.8), 4.4, @splat(0), ink, 1.4),
        }
        const state = switch (status) {
            .completed => f.s.tr("Completed", "已完成"),
            .failed => f.s.tr("Failed", "失败"),
            .cancelled => f.s.tr("Cancelled", "已取消"),
            .in_progress => f.s.tr("In progress", "进行中"),
            .pending => f.s.tr("Not started", "未开始"),
            .skipped => f.s.tr("Skipped", "已跳过"),
        };
        const width = 16 + try b.textWidth(c, state, 11, .medium);
        const label = rect(row.right() - width - 8, y - 10, width, 20);
        if (active or failed) try pill(c, label, state, ink, 10.5) else try c.labelStyled(label, state, .{ .px = 11, .color = if (status == .completed or status == .cancelled) ink else p.text_subtle, .align_x = .right });
        const text_ink = switch (status) {
            .failed => p.danger,
            .cancelled => b.ui.theme.mix(p.text_muted, p.danger, 0.32),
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

pub fn measureCard(f: *b.Frame, key: u64, r: b.R, plan: PlanData, expanded: bool) !f32 {
    const c = f.c;
    const progress: f32 = if (c.state.get(b.keyId(key, "body"))) |mem|
        if (mem.spring) |sp| std.math.clamp(@as(f32, @floatCast(sp.value)), 0, 1) else if (expanded) 1 else 0
    else if (expanded) 1 else 0;
    if (progress <= 0.001) return 38;
    return 38 + progress * try bodyHeight(c, r, plan);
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

// Clip only the top attachment edge so the upper rounded corners and top border
// tuck seamlessly behind the session header/sheet while the outer drop shadow
// radiates cleanly around the rounded bottom-left and bottom-right corners.
fn hangingGlass(c: *b.C, r: b.R, radius: f32, is_sheet: bool, elevated: bool) !void {
    if (r.isEmpty()) return;
    const pad: f32 = if (is_sheet) 84 else 52;
    const clip = c.layer.clip.intersect(rect(r.x - pad, r.y, r.w + pad * 2, r.h + pad));
    if (clip.isEmpty()) return;
    try c.scene.pushClip(c.pixels(clip), 0);
    defer c.scene.popClip() catch unreachable;
    const surface = rect(r.x, r.y - radius, r.w, r.h + radius);
    if (is_sheet) {
        // True frosted Liquid Glass pulldown sheet (matching floating composer & interactive docks):
        // real GPU Gaussian frost + curved edge bezel refraction + sculpted bevel + floating shadows,
        // without any opaque pre-veil blocking backdrop translucency.
        const p = c.palette;
        const theme = b.ui.theme;
        const white = theme.hex(0xffffff);
        const q = c.pixels(surface);
        const rad_px = radius * c.scale;
        var sh_far = q;
        sh_far[1] += 11 * c.scale;
        try c.scene.shadow(sh_far, rad_px, b.ui.glass.floatingDockGlassShadow(p), 34 * c.scale, q, false);
        var sh_near = q;
        sh_near[1] += 2.5 * c.scale;
        try c.scene.shadow(sh_near, rad_px, if (p.dark) theme.rgba(0, 0, 0, 0.24) else theme.rgba(15, 23, 42, 0.05), 8 * c.scale, q, false);
        if (theme.system_high_contrast or p.glass_level <= 0.005) {
            const solid_bg = if (p.dark) theme.mix(p.panel_opaque, white, 0.04) else if (p.surface_raised[3] >= 200.0 / 255.0) p.surface_raised else white;
            return c.border(surface, radius, alpha(solid_bg, 1), if (theme.system_high_contrast) p.border_strong else b.ui.glass.floatingDockGlassBorder(p), 1);
        }
        const tint = b.ui.glass.floatingDockGlassTint(p, true);
        const base_a: f32 = if (p.preset == .graphite)
            (if (p.dark) @as(f32, 0.52) else 0.58)
        else if (p.dark)
            0.40
        else
            0.36;
        const fill = alpha(tint, theme.glassTint(base_a, p.glass_level));
        var lens = theme.regularGlass(p, @min(q[2], q[3]), c.scale, fill, 0.54, @splat(0));
        lens.blur = theme.glassBlur(8.5, p.glass_level) * c.scale;
        b.ui.glass.shapeLens(&lens, radius, c.scale, 1.72);
        try c.scene.backdropGlassLens(q, rad_px, lens);
        try b.ui.glass.paintFrostedLiquidRimWithBorder(c, surface, radius, true, b.ui.glass.floatingDockGlassBorder(p));
    } else try b.ui.glass.paintFloatingSurface(c, surface, radius, elevated, .liquid);
}

fn scrollBody(c: *b.C, key: u64, r: b.R, limit: f32) !f32 {
    const memory = try c.memory(key);
    const wheel = c.layer.wheel;
    c.layer.wheel = key;
    defer c.layer.wheel = wheel;
    try c.region(key, r, true, .default);
    const sres = try c.smoothScroll(key, &memory.scroll_x, limit, .{ .keyboard_page = r.h, .keyboard_line = 36 });
    return sres.snapped;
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
        const previous = c.layer.clip;
        // Keep the top clipped at `pane.y` while leaving room on left/right/bottom
        // for the glass drop shadow so it never gets trapped inside the rounded
        // bottom-left and bottom-right corner triangles.
        const shadow_pad: f32 = 84;
        const glass_clip = previous.intersect(rect(bounds.x - shadow_pad, pane.y, width + shadow_pad * 2, (edge - pane.y) + shadow_pad));
        if (!glass_clip.isEmpty()) {
            c.layer.clip = glass_clip;
            defer c.layer.clip = previous;
            try c.scene.pushClip(c.pixels(glass_clip), 0);
            defer c.scene.popClip() catch unreachable;
            try hangingGlass(c, sheet, 14, true, false);
        }
        const visible = previous.intersect(rect(bounds.x, pane.y, width, edge - pane.y));
        if (!visible.isEmpty()) {
            c.layer.clip = visible;
            defer c.layer.clip = previous;
            try c.scene.pushClip(c.pixels(visible), 0);
            defer c.scene.popClip() catch unreachable;
            try c.scene.pushClip(c.pixels(rect(sheet.x, sheet.y - 14, width, height + 14)), 14 * c.scale);
            defer c.scene.popClip() catch unreachable;
            try header(f, b.keyId(key, "header"), rect(sheet.x, sheet.y, width, 38), plan, expanded, progress, true);
            const body = rect(sheet.x, sheet.y + 38, width, body_h);
            const offset = try scrollBody(c, b.keyId(key, "scroll"), body, content_h - body_h);
            try planBody(f, body, plan, offset);
        }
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
    const cancelled = plan.isCancelledIncomplete();
    const running = plan.isTaskRunning(f);
    const ink = if (plan.allDone())
        c.palette.success
    else if (cancelled or plan.failed > 0)
        c.palette.fail_accent
    else if (running and !c.instant_transition and !c.paused() and !c.scheduler.reduce_motion)
        alpha(c.palette.accent, 0.72 + 0.28 * taskBlinkWave(c.workbench_time))
    else
        c.palette.text;
    try line.emit(c.scene, (tab.x + 27.5) * c.scale, (tab.y + 12) * c.scale + (line.ascent - line.descent) / 2, ink);
    try b.live_shimmer.paintDownChevron(c, rect(tab.right() - 21.5, tab.y + 6.25, 11.5, 11.5), progress, if (elevated) c.palette.text else c.palette.icon_muted);
    return edge - pane.y + tab.h;
}

test "top pulldown uses frosted liquid glass without Esc badge and keeps Collapse as a borderless ghost button" {
    const testing = std.testing;
    const c = try b.C.init(testing.allocator, null);
    defer c.deinit();
    var state = try b.WorkbenchState.init(testing.allocator);
    defer state.deinit();
    var store = try b.Store.init(testing.allocator, "");
    defer store.deinit();
    state.language = .zh_CN;
    const steps = [_]Step{
        .{ .text = "Audit interactive prompts", .status = .completed },
        .{ .text = "Polish frosted pulldown", .status = .completed },
    };
    const plan: PlanData = .{ .steps = &steps, .completed = 2 };
    var expanded = true;
    const pane = rect(0, 0, 760, 480);

    // Frame 0 + settle spring to fully open (progress = 1) with pointer away from Collapse button.
    try c.beginFrame(1520, 960, 2, 1.0);
    c.instant_transition = true;
    var f = b.Frame{ .c = c, .s = &state, .store = &store, .snap = .{} };
    _ = try paintTopPulldown(&f, pane, plan, &expanded);
    var glass_lenses: usize = 0;
    var opaque_preveil: usize = 0;
    var toggle_glass: usize = 0;
    for (c.scene.items.items) |it| {
        if (it.effect == 1 and it.blur > 0) glass_lenses += 1;
        if (it.i.params[0] == 0 and it.i.rect[2] >= 500 * 2 and it.i.color[3] >= 0.70) opaque_preveil += 1;
        if (it.i.params[0] == 7) toggle_glass += 1;
    }
    try testing.expect(glass_lenses >= 2); // frosted Liquid Glass sheet + hanging tab handle
    try testing.expectEqual(@as(usize, 0), opaque_preveil); // no 0.78 opaque pre-veil blocking blur
    try testing.expectEqual(@as(usize, 0), toggle_glass); // Collapse button is invisible/borderless at rest
    _ = try c.finishFrame(false);

    // Hover directly over the top-right Collapse ghost button -> blooms subtle frosted hover button.
    try c.feed(.{ .move = .{ .x = 610, .y = 19 } });
    try c.beginFrame(1520, 960, 2, 1.05);
    c.instant_transition = false;
    var f2 = b.Frame{ .c = c, .s = &state, .store = &store, .snap = .{} };
    _ = try paintTopPulldown(&f2, pane, plan, &expanded);
    var hovered_toggle_glass: usize = 0;
    for (c.scene.items.items) |it| {
        if (it.i.params[0] == 7) hovered_toggle_glass += 1;
    }
    try testing.expectEqual(@as(usize, 1), hovered_toggle_glass);
    _ = try c.finishFrame(false);

    // Keyboard Escape still collapses the pulldown even without a visible Esc badge.
    try c.feed(.{ .key = .{ .code = .escape, .mods = .{} } });
    try c.beginFrame(1520, 960, 2, 1.10);
    var f3 = b.Frame{ .c = c, .s = &state, .store = &store, .snap = .{} };
    _ = try paintTopPulldown(&f3, pane, plan, &expanded);
    try testing.expect(!expanded);
    _ = try c.finishFrame(false);
}
