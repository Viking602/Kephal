const std = @import("std");
const b = @import("mod.zig");
const theme = b.ui.theme;

const period_sec: f64 = 2.4;
const sweep_fraction: f32 = 0.62;
const half_width: f32 = 0.42;
const floor: f32 = 0.55;
const settle_duration: f64 = 0.28;
const shimmer_step_sec: f64 = 0.033;

/// The clock is in seconds and shared by all visible workbench indicators.
pub fn shimmerPhaseAt(now: f64) f32 {
    return @floatCast(@mod(now, period_sec) / period_sec);
}

pub fn shimmerCenter(phase: f32) f32 {
    const t = phase / sweep_fraction;
    if (t >= 1) return 1 + 4 * half_width;
    return -half_width + t * t * (3 - 2 * t) * (1 + 2 * half_width);
}

pub fn shimmerAlpha(x: f32, center: f32, amount: f32) f32 {
    const resting = 1 - std.math.clamp(amount, 0, 1) * (1 - floor);
    const d = @abs(x - center) / half_width;
    if (d >= 1) return resting;
    return resting + (1 - resting) * (0.5 + 0.5 * @cos(std.math.pi * d));
}

fn paceShimmer(f: *b.Frame, phase: f32, settling: bool) !void {
    const c = f.c;
    const delay: f64 = if (settling or phase < sweep_fraction)
        shimmer_step_sec
    else
        @max(0.016, @as(f64, 1.0 - phase) * period_sec);
    c.scheduleWake(delay);
    // Keep scheduler registration only for headless test runners (window == null)
    // where frameRequested() drives test harness stepping.
    if (c.window == null) {
        try c.scheduler.register(f.s.motionId(), .workbench, true);
    }
}

pub fn paintShimmerLabel(f: *b.Frame, r: b.R, text: []const u8, px: f32, weight: b.w.FontWeight, base_ink: b.w.Color, highlight_ink: b.w.Color, active: bool) !void {
    const rx: usize = @intFromFloat(@max(0, @round(r.x)));
    const ry: usize = @intFromFloat(@max(0, @round(r.y)));
    const key = b.keyId(b.w.childId(b.id("shimmer.fade"), rx *% 65537 +% ry), text);
    return paintShimmerLabelKeyed(f, key, r, text, px, weight, base_ink, highlight_ink, active);
}

pub fn paintShimmerLabelKeyed(f: *b.Frame, key: u64, r: b.R, text: []const u8, px: f32, weight: b.w.FontWeight, base_ink: b.w.Color, highlight_ink: b.w.Color, active: bool) !void {
    const c = f.c;
    const clip = r.intersect(c.layer.clip);
    if (clip.isEmpty() or text.len == 0 or px <= 0) return;
    try c.scene.pushClip(c.pixels(clip), 0);
    defer c.scene.popClip() catch unreachable;

    const paused = c.scheduler.isPaused(.workbench);
    if (paused) {
        return c.labelWeight(r, text, px, weight, base_ink, false);
    }
    const target: f64 = if (active) 1.0 else 0.0;
    const amount = try c.tween(key, target, settle_duration, .easeInOut);

    if (amount <= 0.002) {
        return c.labelWeight(r, text, px, weight, base_ink, false);
    }

    const q = c.pixels(r);
    var layout = try c.text.layoutLines(c.temp(), text, .{ .px = px * c.scale, .weight = weight }, q[2], .none, true);
    defer layout.deinit();
    const first = c.scene.items.items.len;
    try layout.emitGlyphs(c.scene, q[0], q[1] + (q[3] - layout.line_height) / 2, base_ink);
    const glyphs = c.scene.items.items[first..];
    if (glyphs.len == 0) return;

    const phase = shimmerPhaseAt(c.workbench_time);
    try paceShimmer(f, phase, amount < 0.998);
    const center = shimmerCenter(phase);
    // Reuse the text engine's snapped glyph quads, including fallback faces and ellipsis.
    for (glyphs) |*glyph| {
        const bounds = glyph.i.rect;
        const x = (bounds[0] + bounds[2] * 0.5 - q[0]) / @max(1, layout.metrics.width);
        const alpha = shimmerAlpha(x, center, amount);
        const crest = std.math.clamp((alpha - floor) / (1 - floor), 0, 1) * amount;
        var ink = theme.mix(base_ink, highlight_ink, 0.36 * crest);
        ink[3] *= alpha;
        glyph.i.color = ink;
    }
}

pub fn paintActivity(f: *b.Frame, r: b.R, phase: b.ui.kubai_motion.Phase, live: bool) !void {
    const c = f.c;
    if (r.intersect(c.layer.clip).isEmpty()) return;
    const motion = b.ui.kubai_motion;
    if (live and !c.scheduler.reduce_motion) try c.scheduler.register(f.s.motionId(), .workbench, true);
    const kind = if (phase == .streaming) .loader else motion.kindForPhase(phase);
    try motion.paintIcon(c, kind, r, c.workbench_time, motion.resolveThemeColors(c.palette, phase), 1, live and !c.scheduler.isPaused(.workbench));
}

pub fn paintChevron(c: *b.C, r: b.R, progress: f32) !void {
    const first = c.scene.items.items.len;
    try c.icon(.chevron_right, r, c.palette.icon_muted);
    if (progress == 0 or c.scene.items.items.len == first) return;
    const angle = progress * (std.math.pi / 2.0);
    const cs = @cos(angle);
    const sn = @sin(angle);
    const x = (r.x + r.w / 2) * c.scale;
    const y = (r.y + r.h / 2) * c.scale;
    c.scene.transformLast(.{ cs, -sn, x - cs * x + sn * y }, .{ sn, cs, y - sn * x - cs * y });
}

/// Rotate chevron_down smoothly between 0° (closed) and 180° (open) in lockstep with progress ∈ [0, 1].
pub fn paintDownChevron(c: *b.C, r: b.R, progress: f32, ink: b.w.Color) !void {
    const first = c.scene.items.items.len;
    try c.icon(.chevron_down, r, ink);
    if (progress <= 0.001 or c.scene.items.items.len == first) return;
    const angle = std.math.clamp(progress, 0, 1) * std.math.pi;
    const cs = @cos(angle);
    const sn = @sin(angle);
    const x = (r.x + r.w / 2) * c.scale;
    const y = (r.y + r.h / 2) * c.scale;
    c.scene.transformLast(.{ cs, -sn, x - cs * x + sn * y }, .{ sn, cs, y - sn * x - cs * y });
}

pub fn paintPulseDot(f: *b.Frame, center_x: f32, center_y: f32, radius: f32, color: b.w.Color, active: bool) !void {
    const c = f.c;
    const bounds = b.rect(center_x - 2.3 * radius, center_y - 2.3 * radius, 4.6 * radius, 4.6 * radius);
    if (bounds.intersect(c.layer.clip).isEmpty()) return;
    try c.scene.pushClip(c.pixels(c.layer.clip), 0);
    defer c.scene.popClip() catch unreachable;
    var core = color;
    if (active and !c.scheduler.isPaused(.workbench)) {
        if (c.window != null) {
            c.scheduleWake(shimmer_step_sec);
        } else {
            try c.scheduler.register(f.s.motionId(), .workbench, true);
        }
        const phase = shimmerPhaseAt(c.workbench_time);
        const breath = 0.5 + 0.5 * @cos(2 * std.math.pi * phase);
        const outer = radius * (1 + 1.3 * phase);
        const aura = b.rect(center_x - outer, center_y - outer, 2 * outer, 2 * outer);
        try c.border(aura, outer, theme.withAlpha(color, color[3] * 0.09 * (1 - phase)), theme.withAlpha(color, color[3] * 0.36 * (1 - phase)), radius * 0.32);
        core[3] *= 0.62 + 0.38 * breath;
    }
    try c.box(b.rect(center_x - radius, center_y - radius, 2 * radius, 2 * radius), radius, core);
}

pub fn paintSpinningLoader(f: *b.Frame, r: b.R, color: b.w.Color, active: bool) !void {
    const c = f.c;
    const clip = r.intersect(c.layer.clip);
    if (clip.isEmpty()) return;
    try c.scene.pushClip(c.pixels(clip), 0);
    defer c.scene.popClip() catch unreachable;
    const size = @min(r.w, r.h);
    const x = r.x + r.w / 2;
    const y = r.y + r.h / 2;
    if (!active or c.scheduler.isPaused(.workbench))
        return c.icon(.loader, b.rect(x - size / 2, y - size / 2, size, size), color);
    if (c.window != null) {
        c.scheduleWake(shimmer_step_sec);
    } else {
        try c.scheduler.register(f.s.motionId(), .workbench, true);
    }
    const turn: f32 = @floatCast(@mod(c.workbench_time, 1.1) / 1.1);
    for (0..12) |i| {
        const tail = b.num(i) / 12;
        const angle = (turn - tail) * (2 * std.math.pi);
        const rad = size * (0.042 + 0.024 * (1 - tail));
        try c.box(b.rect(x + size * 0.36 * @cos(angle) - rad, y + size * 0.36 * @sin(angle) - rad, 2 * rad, 2 * rad), rad, theme.withAlpha(color, color[3] * (1 - 0.86 * tail)));
    }
}
