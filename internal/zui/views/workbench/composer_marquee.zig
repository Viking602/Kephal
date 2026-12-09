const std = @import("std");
const b = @import("mod.zig");
const theme = b.ui.theme;
const Color = b.w.Color;
const beam_len = 0.26;
const lead_len = 0.055;
const start_phase = 0.84;
const half_pi = std.math.pi / 2.0;

pub const MarqueeState = struct {
    focus_start: ?f64 = null,
    was_focused: bool = false,
};

pub const MarqueeColors = struct { base_rim: Color, beam1: [4]Color, beam2: [4]Color };

fn colors(comptime values: [4]u24) [4]Color {
    return .{ theme.hex(values[0]), theme.hex(values[1]), theme.hex(values[2]), theme.hex(values[3]) };
}

pub fn composerMarqueePalette(p: theme.Palette) MarqueeColors {
    return switch (p.preset) {
        .spring_missive => if (p.dark) .{
            .base_rim = theme.withAlpha(theme.hex(0x38c6b4), 0.20),
            .beam1 = colors(.{ 0x248f83, 0x34d399, 0xe3c27a, 0xa7f3d0 }),
            .beam2 = colors(.{ 0xcbb27d, 0x2dd4bf, 0x5eead4, 0xf3dc9f }),
        } else .{
            .base_rim = theme.withAlpha(theme.hex(0x248f83), 0.24),
            .beam1 = colors(.{ 0x248f83, 0x14b8a6, 0xd4ae62, 0x2bd4bd }),
            .beam2 = colors(.{ 0xcbb27d, 0x248f83, 0x22c5ac, 0xdfba6d }),
        },
        .nebula => .{
            .base_rim = theme.withAlpha(p.primary_fill, if (p.dark) 0.25 else 0.22),
            .beam1 = colors(.{ 0x8b5cf6, 0x22d3ee, 0xf472b6, 0xa5f3fc }),
            .beam2 = colors(.{ 0xf472b6, 0x8b5cf6, 0x38bdf8, 0xddd6fe }),
        },
        .graphite => if (p.dark) .{
            .base_rim = theme.rgba(255, 255, 255, 0.16),
            .beam1 = colors(.{ 0x52525b, 0x8e8e96, 0xd4d4dc, 0xf4f4f6 }),
            .beam2 = colors(.{ 0x3f3f46, 0x71717a, 0xb4b4bc, 0xe4e4e7 }),
        } else .{
            .base_rim = theme.rgba(38, 38, 42, 0.24),
            .beam1 = colors(.{ 0x52525b, 0x2f2f33, 0x18181b, 0x6b6b73 }),
            .beam2 = colors(.{ 0x71717a, 0x3f3f46, 0x27272a, 0x8e8e96 }),
        },
    };
}

const Perimeter = struct {
    r: b.R,
    radius: f32,
    horizontal: f32,
    vertical: f32,
    arc: f32,
    length: f32,

    fn init(r: b.R, radius: f32) Perimeter {
        const rad = std.math.clamp(radius, 0, @min(r.w, r.h) / 2);
        const h = r.w - 2 * rad;
        const v = r.h - 2 * rad;
        const arc = rad * half_pi;
        return .{ .r = r, .radius = rad, .horizontal = h, .vertical = v, .arc = arc, .length = 2 * (h + v) + 4 * arc };
    }

    fn corner(p: Perimeter, cx: f32, cy: f32, angle: f32) b.Point {
        return .{ .x = cx + p.radius * @cos(angle), .y = cy + p.radius * @sin(angle) };
    }

    fn at(p: Perimeter, u: f32) b.Point {
        const r = p.r;
        const rad = p.radius;
        // Start at twelve o'clock, halfway along the top straight.
        var d = @mod(u * p.length + p.horizontal * 0.5, p.length);
        if (d < p.horizontal) return .{ .x = r.x + rad + d, .y = r.y };
        d -= p.horizontal;
        if (d < p.arc) return p.corner(r.right() - rad, r.y + rad, d / rad - half_pi);
        d -= p.arc;
        if (d < p.vertical) return .{ .x = r.right(), .y = r.y + rad + d };
        d -= p.vertical;
        if (d < p.arc) return p.corner(r.right() - rad, r.bottom() - rad, d / rad);
        d -= p.arc;
        if (d < p.horizontal) return .{ .x = r.right() - rad - d, .y = r.bottom() };
        d -= p.horizontal;
        if (d < p.arc) return p.corner(r.x + rad, r.bottom() - rad, d / rad + half_pi);
        d -= p.arc;
        if (d < p.vertical) return .{ .x = r.x, .y = r.bottom() - rad - d };
        d -= p.vertical;
        if (rad == 0) return .{ .x = r.x, .y = r.y };
        return p.corner(r.x + rad, r.y + rad, std.math.pi + d / rad);
    }
};

pub fn perimeterPoint(r: b.R, radius: f32, u: f32) b.Point {
    if (r.isEmpty()) return .{ .x = r.x, .y = r.y };
    return Perimeter.init(r, radius).at(u);
}

fn smooth(x: f32) f32 {
    const t = std.math.clamp(x, 0, 1);
    return t * t * (3 - 2 * t);
}

fn inset(r: b.R, d: f32) b.R {
    return b.rect(r.x + d, r.y + d, r.w - 2 * d, r.h - 2 * d);
}

fn steady(c: *b.C, r: b.R, radius: f32, a: f32) !void {
    const p = c.palette;
    const spring = p.preset == .spring_missive;
    const ink = if (spring) p.accent_fill else if (p.preset == .nebula) p.primary_fill else p.accent;
    const stroke: f32 = if (spring) (if (p.dark) @as(f32, 0.34) else 0.46) else if (p.preset == .nebula) 0.42 else 0.50;
    try c.border(inset(r, -1.5), radius + 1.5, @splat(0), theme.withAlpha(ink, (if (spring and p.dark) @as(f32, 0.09) else 0.14) * a), if (p.preset == .nebula) 2.5 else 2);
    try c.border(r, radius, @splat(0), theme.withAlpha(ink, stroke * a), if (p.preset == .nebula) 1.3 else 1.2);
    if (spring and r.w > 64) {
        const q = c.pixels(b.rect(r.x + 24, r.y, r.w - 48, 1.6));
        const teal = theme.hex(0x248f83);
        const gold = theme.hex(0xcbb27d);
        try c.scene.gradient(q, c.scale, false, .{ q[0], q[1], q[0] + q[2], q[1] }, &.{
            .{ .at = 0, .color = theme.withAlpha(teal, 0) },
            .{ .at = 0.32, .color = theme.withAlpha(teal, a * (if (p.dark) @as(f32, 0.46) else 0.75)) },
            .{ .at = 0.68, .color = theme.withAlpha(gold, a * (if (p.dark) @as(f32, 0.50) else 0.85)) },
            .{ .at = 1, .color = theme.withAlpha(gold, 0) },
        });
    }
}

const Triplet = [3]f32;

fn mul3(matrix: [3]Triplet, vector: Triplet) Triplet {
    var result: Triplet = undefined;
    for (&result, matrix) |*out, row| out.* = row[0] * vector[0] + row[1] * vector[1] + row[2] * vector[2];
    return result;
}

fn toLab(color: Color) Triplet {
    var linear: Triplet = undefined;
    for (&linear, color[0..3]) |*out, x| out.* = if (x <= 0.04045) x / 12.92 else std.math.pow(f32, (x + 0.055) / 1.055, 2.4);
    var lms = mul3(.{ .{ 0.41222147, 0.53633254, 0.05144599 }, .{ 0.21190350, 0.68069955, 0.10739696 }, .{ 0.08830246, 0.28171884, 0.62997870 } }, linear);
    for (&lms) |*v| v.* = std.math.cbrt(v.*);
    return mul3(.{ .{ 0.21045426, 0.79361779, -0.00407205 }, .{ 1.97799850, -2.42859221, 0.45059371 }, .{ 0.02590404, 0.78277177, -0.80867577 } }, lms);
}

fn fromLab(lab: Triplet) Color {
    var lms = mul3(.{ .{ 1, 0.39633778, 0.21580376 }, .{ 1, -0.10556135, -0.06385417 }, .{ 1, -0.08948418, -1.29148555 } }, lab);
    for (&lms) |*v| v.* = v.* * v.* * v.*;
    const linear = mul3(.{ .{ 4.07674166, -3.30771159, 0.23096993 }, .{ -1.26843800, 2.60975740, -0.34131940 }, .{ -0.00419609, -0.70341861, 1.70761470 } }, lms);
    var color: Color = @splat(1);
    for (color[0..3], linear) |*out, x| out.* = std.math.clamp(if (x <= 0.0031308) 12.92 * x else 1.055 * std.math.pow(f32, x, 1.0 / 2.4) - 0.055, 0, 1);
    return color;
}

// Reuse the reference Oklab gradient across the four optical passes.
const Ramp = [3][17]Color;
fn ribbon(inks: [4]Color) Ramp {
    var result: Ramp = undefined;
    var start = toLab(inks[0]);
    for (&result, inks[1..]) |*segment, next| {
        const end = toLab(next);
        for (segment, 0..) |*color, i| {
            var lab: Triplet = undefined;
            for (&lab, start, end) |*v, a, z| v.* = std.math.lerp(a, z, b.num(i) / 16);
            color.* = fromLab(lab);
        }
        start = end;
    }
    return result;
}

const ramps_by_theme = blk: {
    @setEvalBranchQuota(3000000);
    var ramps: [3][2][2]Ramp = undefined;
    for ([_]theme.Preset{ .spring_missive, .nebula, .graphite }) |preset| {
        for ([_]bool{ false, true }) |dark| {
            const pal = composerMarqueePalette(theme.palette(preset, dark));
            ramps[@backingInt(preset)][@intFromBool(dark)] = .{ ribbon(pal.beam1), ribbon(pal.beam2) };
        }
    }
    break :blk ramps;
};

fn ribbonColor(ramp: *const Ramp, j: usize, t: f32) Color {
    if (j == 0) return ramp[0][0];
    if (j == 4) return ramp[2][16];
    const sample = t * 16;
    const i: usize = @min(15, @as(usize, @intFromFloat(sample)));
    return theme.mix(ramp[j - 1][i], ramp[j - 1][i + 1], sample - b.num(i));
}

// Sample the six original tail, shoulder, core and tip stops in arc length.
fn beam(c: *b.C, path: Perimeter, head: f32, width: f32, intensity: f32, ramp: *const Ramp, companion: bool) !void {
    const stops = [_]f32{ -beam_len, -beam_len * 0.74, -beam_len * 0.42, -beam_len * 0.14, 0, lead_len };
    const alphas = if (companion) [6]f32{ 0, 0.42, 0.74, 0.86, 0.78, 0 } else [6]f32{ 0, 0.50, 0.88, 1, 0.94, 0 };

    const rad = width * 0.5;
    var pos = path.at(head + stops[0]);
    for (0..5) |j| {
        const length = (stops[j + 1] - stops[j]) * path.length;
        var d: f32 = 0;
        while (d < length) {
            // Long straights use capsules. Subpixel chords keep quarter-arcs round at 2x DPI.
            var step = @min(3.2, length - d);
            const start = head + stops[j];
            var end = path.at(start + (d + step) / path.length);
            if (@abs(pos.x - end.x) > 0.001 and @abs(pos.y - end.y) > 0.001) {
                step = @min(step, 0.72 / c.scale);
                end = path.at(start + (d + step) / path.length);
            }
            const mix = (d + step * 0.5) / length;
            const a = std.math.lerp(alphas[j], alphas[j + 1], mix) * intensity;
            // Account for the overlapping round caps, especially on tightly sampled arcs.
            const coverage = 1 - std.math.pow(f32, 1 - a, step / (step + width));
            const ink = theme.withAlpha(ribbonColor(ramp, j, mix), coverage);
            const capsule = b.rect(@min(pos.x, end.x) - rad, @min(pos.y, end.y) - rad, @abs(pos.x - end.x) + width, @abs(pos.y - end.y) + width);
            if (!capsule.intersect(c.layer.clip).isEmpty()) try c.box(capsule, rad, ink);
            pos = end;
            d += step;
        }
    }
}

/// Keep one state per composer. Pass its outer border rect and corner radius in DIP.
pub fn paint(f: *b.Frame, r: b.R, radius: f32, state: *MarqueeState, focused: bool, running: bool) !void {
    const c = f.c;
    const now = c.workbench_time;
    const visible = !inset(r, -6).intersect(c.layer.clip).isEmpty() and r.w >= 16 and r.h >= 16;
    if (!focused or running or c.scheduler.isPaused(.workbench) or !visible) {
        state.focus_start = null;
    } else if (!state.was_focused) state.focus_start = now;
    state.was_focused = focused;
    if (!visible or (!focused and !running)) return;

    try c.scene.pushClip(c.pixels(c.layer.clip), 0);
    defer c.scene.popClip() catch unreachable;
    if (c.scheduler.isPaused(.workbench)) return steady(c, r, radius, 1);

    var phase: f32 = start_phase;
    var intensity: f32 = 1;
    if (running) {
        phase += @floatCast(@mod(now, 2.6) / 2.6);
    } else if (state.focus_start) |start| {
        const t: f32 = @floatCast(std.math.clamp((now - start) / 2.6, 0, 1));
        if (t >= 0.999) {
            state.focus_start = null;
            return steady(c, r, radius, 1);
        }
        phase += 0.60 * smooth(t) + 0.40 * t;
        intensity = if (t < 0.08) smooth(t / 0.08) else if (t <= 0.76) 1 else 1 - smooth((t - 0.76) / 0.24);
        try steady(c, r, radius, 0.25 + 0.75 * smooth(t / 0.88));
    } else return steady(c, r, radius, 1);

    try c.scheduler.register(f.s.motionId(), .workbench, true);
    if (intensity <= 0.005) return;
    const pal = composerMarqueePalette(c.palette);
    const ramps = &ramps_by_theme[@backingInt(c.palette.preset)][@intFromBool(c.palette.dark)];
    try c.border(r, radius, @splat(0), theme.withAlpha(pal.base_rim, pal.base_rim[3] * intensity * 0.35), 1.55);
    const weights = if (c.palette.dark) [4]f32{ 0.12, 0.22, 0.38, 0.96 } else [4]f32{ 0.09, 0.17, 0.32, 0.95 };
    for ([_]f32{ -2, -1, -0.2, 0.55 }, [_]f32{ 7.4, 4.4, 2.5, 1.55 }, weights) |d, width, weight| {
        const path = Perimeter.init(inset(r, d), @max(0, radius - d));
        try beam(c, path, phase, width, intensity * weight, &ramps[0], false);
        try beam(c, path, phase + 0.5, width, intensity * weight, &ramps[1], true);
    }
}
