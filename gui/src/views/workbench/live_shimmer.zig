const std = @import("std");
const b = @import("mod.zig");
const theme = b.ui.theme;

const period_sec: f64 = 2.4;
const sweep_fraction: f32 = 0.62;
const half_width: f32 = 0.42;
const floor: f32 = 0.55;
const settle_duration: f64 = 0.28;

// Scroll frames arrive faster than the indicators' own wakeups. Update them on the same ticks.
pub fn indicatorTime(f: *const b.Frame, now: f64) f64 {
    const timeline = &f.s.timeline;
    if (!timeline.list.isActivelyScrolling() and timeline.list.grab_fraction == null and
        timeline.navigator.scroll == null and !f.s.side.list.isActivelyScrolling()) return now;
    const hz: f64 = @floatFromInt(@min(30, b.core.motion.FrameRateRange.subtle(f.c.refreshRate()).preferred));
    return @floor(now * hz) / hz;
}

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

pub fn paintTimedIcon(c: *b.C, kind: b.ui.kubai_motion.Kind, r: b.R, time: f64, colors: b.ui.kubai_motion.Colors, opacity: f32, live: bool) !void {
    const moving = live and !c.paused() and !c.instant_transition;
    try b.ui.kubai_motion.paintIcon(c, kind, r, time, colors, opacity, moving);
}

fn maskSample(stops: *const [17]f32, x: f32) f32 {
    const pos = std.math.clamp(x, 0, 1) * 16;
    const i: usize = @intFromFloat(pos);
    if (i == 16) return stops[16];
    return stops[i] + (stops[i + 1] - stops[i]) * (pos - b.num(i));
}

pub fn paintShimmerLabel(f: *b.Frame, r: b.R, text: []const u8, px: f32, weight: b.w.FontWeight, base_ink: b.w.Color, highlight_ink: b.w.Color, active: bool) !void {
    const key = b.keyId(b.keyId(b.id("shimmer.fade"), f.thread.ID), text);
    return paintShimmerLabelKeyed(f, key, r, text, px, weight, base_ink, highlight_ink, active);
}

pub fn paintShimmerLabelKeyed(f: *b.Frame, key: u64, r: b.R, text: []const u8, px: f32, weight: b.w.FontWeight, base_ink: b.w.Color, highlight_ink: b.w.Color, active: bool) !void {
    const c = f.c;
    const clip = r.intersect(c.layer.clip);
    if (clip.isEmpty() or text.len == 0 or px <= 0) return;
    try c.scene.pushClip(c.pixels(clip), 0);
    defer c.scene.popClip() catch unreachable;

    const paused = c.paused() or c.instant_transition;
    if (paused) {
        return b.composer.drawTnumLabel(c, r, text, px, weight, false, base_ink);
    }
    _ = highlight_ink;
    const target: f64 = if (active) 1.0 else 0.0;
    const mem = try c.memory(key);
    if (mem.tween == null) mem.tween = .init(target, target, 0, .easeInOut);
    const tw = &mem.tween.?;
    if (tw.to != target) tw.retarget(target, settle_duration, .easeInOut);
    if (c.instant_transition or (tw.active and !active and !b.isAnimatingRun(f, f.run))) tw.snap() else _ = tw.step(c.dt);
    const amount: f32 = @floatCast(tw.value);

    if (amount <= 0.002) {
        if (tw.active and !c.paused()) c.animateSubtle();
        return b.composer.drawTnumLabel(c, r, text, px, weight, false, base_ink);
    }

    const q = c.pixels(r);
    var layout = try c.text.layoutLines(c.temp(), text, .{ .px = px * c.scale, .weight = weight, .tnum = true }, q[2], .none, true);
    defer layout.deinit();
    const first = c.scene.items.items.len;
    try layout.emitGlyphs(c.scene, q[0], q[1] + (q[3] - layout.line_height) / 2, base_ink);
    const last = c.scene.items.items.len;
    if (first == last) return;
    const phase = shimmerPhaseAt(indicatorTime(f, c.workbench_time));
    const center = shimmerCenter(phase);
    if (!c.paused()) c.animateSubtle();
    var stops: [17]f32 = undefined;
    for (&stops, 0..) |*stop, i| stop.* = shimmerAlpha(b.num(i) / 16, center, amount);
    if (std.mem.allEqual(f32, &stops, stops[0])) {
        for (c.scene.items.items[first..last]) |*item| item.i.color[3] *= stops[0];
        return;
    }
    const width = @max(1, layout.metrics.width);
    const max_strip = @max(@as(f32, 6), width / 16);
    // Keep normal glyphs as a single quad sampled at their center (avoiding 1px
    // vertical slicing and 2x2 pixel-quad helper-lane waste); split only wide
    // glyphs that span beyond one shimmer stop interval.
    var needs_split = false;
    for (c.scene.items.items[first..last]) |item| {
        if (item.i.rect[2] > max_strip) {
            needs_split = true;
            break;
        }
    }
    if (!needs_split) {
        for (c.scene.items.items[first..last]) |*item| {
            const bounds = item.i.rect;
            const alpha = maskSample(&stops, (bounds[0] + bounds[2] * 0.5 - q[0]) / width);
            item.i.color[3] *= alpha;
        }
        return;
    }
    const source = try c.temp().dupe(@TypeOf(c.scene.items.items[0]), c.scene.items.items[first..last]);
    c.scene.items.shrinkRetainingCapacity(first);
    for (source) |original| {
        const bounds = original.i.rect;
        const x0 = bounds[0];
        if (bounds[2] <= max_strip) {
            var item = original;
            item.i.color[3] *= maskSample(&stops, (x0 + bounds[2] * 0.5 - q[0]) / width);
            try c.scene.items.append(c.scene.a, item);
            continue;
        }
        const pieces: usize = @max(2, @as(usize, @intFromFloat(@ceil(bounds[2] / max_strip))));
        const step = bounds[2] / b.num(pieces);
        const uv = original.i.uv;
        for (0..pieces) |p_idx| {
            const sx = x0 + step * b.num(p_idx);
            const ex = if (p_idx + 1 == pieces) x0 + bounds[2] else x0 + step * b.num(p_idx + 1);
            var slice = original;
            slice.i.color[3] *= maskSample(&stops, ((sx + ex) * 0.5 - q[0]) / width);
            slice.i.rect[0] = sx;
            slice.i.rect[2] = ex - sx;
            slice.i.uv[0] = uv[0] + (uv[2] - uv[0]) * ((sx - x0) / bounds[2]);
            slice.i.uv[2] = uv[0] + (uv[2] - uv[0]) * ((ex - x0) / bounds[2]);
            try c.scene.items.append(c.scene.a, slice);
        }
    }
}

pub fn centered(slot: b.R, size: f32) b.R {
    return b.rect(slot.x + (slot.w - size) / 2, slot.y + (slot.h - size) / 2, size, size);
}

// Atlas masks have integral pixel dimensions. Keep the destination at its
// fractional design size; the original atlas damage bounds include 2px padding.
pub fn paintGlyph(c: *b.C, glyph: b.w.IconId, r: b.R, ink: b.w.Color) !void {
    if (r.isEmpty()) return;
    try c.icon(glyph, r, ink);
    c.scene.items.items[c.scene.items.items.len - 1].i.rect = c.pixels(r);
}

pub fn breathInk(f: *b.Frame, active: bool) b.w.Color {
    const c = f.c;
    if (!active or c.paused() or c.instant_transition) return c.palette.run_accent;
    if (!c.paused()) c.animateSubtle();
    const phase = shimmerPhaseAt(indicatorTime(f, c.workbench_time));
    const opacity = 0.62 + 0.38 * (0.5 + 0.5 * @cos(2 * std.math.pi * phase));
    return theme.withAlpha(c.palette.run_accent, opacity);
}

pub fn paintActivity(f: *b.Frame, slot: b.R, size: f32, glyph: b.w.IconId, live: bool) !void {
    const c = f.c;
    const moving = live and !c.paused() and !c.instant_transition;
    if (glyph == .loader or glyph == .brain) {
        // Use Kephal's Kubai-layered orbital star-ring + twinkling center star emblem
        // for both live activity spinners and live thinking indicators.
        const emblem_size = @min(@min(slot.w, slot.h), @max(size + 3.5, 16.5));
        const emblem_r = centered(slot, emblem_size);
        if (emblem_r.intersect(c.layer.clip).isEmpty()) return;
        const colors = b.ui.kubai_motion.resolveKephalSpinColors(c.palette);
        try b.ui.kubai_motion.paintIcon(c, .kephal_spin, emblem_r, indicatorTime(f, c.workbench_time), colors, 1.0, moving);
        return;
    }
    const r = centered(slot, size);
    if (r.intersect(c.layer.clip).isEmpty()) return;
    const ink = if (glyph == .clock) c.palette.wait_accent else breathInk(f, moving);
    try paintGlyph(c, glyph, r, ink);
}

pub fn paintChevron(c: *b.C, r: b.R, progress: f32) !void {
    const first = c.scene.items.items.len;
    try paintGlyph(c, .chevron_right, r, c.palette.icon_muted);
    if (progress == 0 or c.scene.items.items.len == first) return;
    rotateLast(c, r, progress * (std.math.pi / 2.0));
}

fn rotateLast(c: *b.C, r: b.R, angle: f32) void {
    const cs = @cos(angle);
    const sn = @sin(angle);
    const x = (r.x + r.w / 2) * c.scale;
    const y = (r.y + r.h / 2) * c.scale;
    const q = &c.scene.items.items[c.scene.items.items.len - 1].i.rect;
    q[0] -= x;
    q[1] -= y;
    c.scene.transformLast(.{ cs, -sn, x }, .{ sn, cs, y });
}

/// Rotate chevron_down smoothly between 0° (closed) and 180° (open) in lockstep with progress ∈ [0, 1].
pub fn paintDownChevron(c: *b.C, r: b.R, progress: f32, ink: b.w.Color) !void {
    const first = c.scene.items.items.len;
    try c.icon(.chevron_down, r, ink);
    if (progress <= 0.001 or c.scene.items.items.len == first) return;
    rotateLast(c, r, std.math.clamp(progress, 0, 1) * std.math.pi);
}

pub fn paintPulseDot(f: *b.Frame, center_x: f32, center_y: f32, radius: f32, color: b.w.Color, active: bool) !void {
    const c = f.c;
    const bounds = b.rect(center_x - 2.3 * radius, center_y - 2.3 * radius, 4.6 * radius, 4.6 * radius);
    if (bounds.intersect(c.layer.clip).isEmpty()) return;
    try c.scene.pushClip(c.pixels(c.layer.clip), 0);
    defer c.scene.popClip() catch unreachable;
    var core = color;
    if (active and !c.instant_transition and !c.paused()) {
        if (!c.paused()) c.animateSubtle();
        const phase = shimmerPhaseAt(indicatorTime(f, c.workbench_time));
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
    if (!active or c.paused() or c.instant_transition)
        return c.icon(.loader, b.rect(x - size / 2, y - size / 2, size, size), color);
    if (!c.paused()) c.animateSubtle();
    const turn: f32 = @floatCast(@mod(indicatorTime(f, c.workbench_time), 1.1) / 1.1);
    for (0..12) |i| {
        const tail = b.num(i) / 12;
        const angle = (turn - tail) * (2 * std.math.pi);
        const rad = size * (0.042 + 0.024 * (1 - tail));
        try c.box(b.rect(x + size * 0.36 * @cos(angle) - rad, y + size * 0.36 * @sin(angle) - rad, 2 * rad, 2 * rad), rad, theme.withAlpha(color, color[3] * (1 - 0.86 * tail)));
    }
}
