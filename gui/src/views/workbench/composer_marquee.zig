const std = @import("std");
const b = @import("mod.zig");
const theme = b.ui.theme;
const Color = b.w.Color;
const Stop = b.ui.scene.Stop;
const beam_len = 0.26;
const lead_len = 0.055;
const start_phase = 0.84;
const sweep_duration = 2.6;
const two_pi = std.math.pi * 2.0;

pub const MarqueeState = struct {
    focus_start: ?f64 = null,
    was_focused: bool = false,
    focus_alpha: f32 = 0,
};

pub const MarqueeColors = struct { base_rim: Color, beam1: [4]Color, beam2: [4]Color };

fn colors(comptime values: [4]u24) [4]Color {
    return .{ theme.hex(values[0]), theme.hex(values[1]), theme.hex(values[2]), theme.hex(values[3]) };
}

pub fn composerMarqueePalette(p: theme.Palette) MarqueeColors {
    return switch (p.preset) {
        .spring_missive => if (p.dark) .{
            .base_rim = theme.withAlpha(theme.hex(0x38C6B4), 0.20),
            .beam1 = colors(.{ 0x248F83, 0x34D399, 0xE3C27A, 0xA7F3D0 }),
            .beam2 = colors(.{ 0xCBB27D, 0x2DD4BF, 0x5EEAD4, 0xF3DC9F }),
        } else .{
            .base_rim = theme.withAlpha(theme.hex(0x248F83), 0.24),
            .beam1 = colors(.{ 0x248F83, 0x14B8A6, 0xD4AE62, 0x2BD4BD }),
            .beam2 = colors(.{ 0xCBB27D, 0x248F83, 0x22C5AC, 0xDFBA6D }),
        },
        .nebula => .{
            .base_rim = theme.withAlpha(p.primary_fill, if (p.dark) 0.25 else 0.22),
            .beam1 = colors(.{ 0x8B5CF6, 0x22D3EE, 0xF472B6, 0xA5F3FC }),
            .beam2 = colors(.{ 0xF472B6, 0x8B5CF6, 0x38BDF8, 0xDDD6FE }),
        },
        .graphite => if (p.dark) .{
            .base_rim = theme.rgba(255, 255, 255, 0.16),
            .beam1 = colors(.{ 0x52525B, 0x8E8E96, 0xD4D4DC, 0xF4F4F6 }),
            .beam2 = colors(.{ 0x3F3F46, 0x71717A, 0xB4B4BC, 0xE4E4E7 }),
        } else .{
            .base_rim = theme.rgba(38, 38, 42, 0.24),
            .beam1 = colors(.{ 0x52525B, 0x2F2F33, 0x18181B, 0x6B6B73 }),
            .beam2 = colors(.{ 0x71717A, 0x3F3F46, 0x27272A, 0x8E8E96 }),
        },
        .velvet_eclipse => .{
            .base_rim = theme.withAlpha(theme.hex(0xCFA06A), if (p.dark) 0.24 else 0.22),
            .beam1 = colors(.{ 0xCFA06A, 0x9A2E4B, 0x6D4585, 0xF2D3A8 }),
            .beam2 = colors(.{ 0x9A2E4B, 0xCFA06A, 0xD87093, 0x3E254D }),
        },
        .glacier_violet => .{
            .base_rim = theme.withAlpha(theme.hex(0x7C6EB8), if (p.dark) 0.26 else 0.22),
            .beam1 = colors(.{ 0xDDE4F4, 0x7C6EB8, 0x3B5D96, 0xB7C8EC }),
            .beam2 = colors(.{ 0x7C6EB8, 0x2A436E, 0xA89CE2, 0xDDE4F4 }),
        },
        .wonder_horizon => .{
            .base_rim = theme.withAlpha(theme.hex(0xC64A9E), if (p.dark) 0.26 else 0.22),
            .beam1 = colors(.{ 0xD7B7A6, 0xC64A9E, 0x4F6A7E, 0xF2D8CA }),
            .beam2 = colors(.{ 0xC64A9E, 0x6D8CA4, 0xE88AC8, 0xD7B7A6 }),
        },
        .aurora_slate => .{
            .base_rim = theme.withAlpha(theme.hex(0x2B8B84), if (p.dark) 0.26 else 0.22),
            .beam1 = colors(.{ 0xBBE9F4, 0x2B8B84, 0x243D78, 0x8DE0EC }),
            .beam2 = colors(.{ 0x2B8B84, 0x3E66B8, 0x5CC8C0, 0xBBE9F4 }),
        },
    };
}

// Travel clockwise from twelve o'clock in units of rounded perimeter length.
// Mirror the first quarter so opposite beams cross every tangent together.
fn pathOffset(r: b.R, radius: f32, u: f32) b.Point {
    const hw = r.w * 0.5;
    const hh = r.h * 0.5;
    const rad = std.math.clamp(radius, 0, @min(hw, hh));
    const x = hw - rad;
    const y = hh - rad;
    const arc = rad * (std.math.pi / 2.0);
    const t = @mod(u, 1.0);
    const half = if (t >= 0.5) t - 0.5 else t;
    const d = @min(half, 0.5 - half) * 4 * (x + arc + y);
    var p: b.Point = if (d <= x)
        .{ .x = d, .y = -hh }
    else if (d < x + arc) blk: {
        const angle = (d - x) / rad;
        break :blk .{ .x = x + rad * @sin(angle), .y = -y - rad * @cos(angle) };
    } else .{ .x = hw, .y = d - (x + arc + y) };
    if (half > 0.25) p.y = -p.y;
    if (t >= 0.5) return .{ .x = -p.x, .y = -p.y };
    return p;
}

fn angleAt(r: b.R, radius: f32, u: f32) f32 {
    const p = pathOffset(r, radius, u);
    return @mod(std.math.atan2(p.x, -p.y), two_pi);
}

pub fn perimeterPoint(r: b.R, radius: f32, u: f32) b.Point {
    if (r.isEmpty()) return .{ .x = r.x, .y = r.y };
    const p = pathOffset(r, radius, u);
    return .{ .x = r.x + r.w / 2 + p.x, .y = r.y + r.h / 2 + p.y };
}

fn smooth(x: f32) f32 {
    const t = std.math.clamp(x, 0, 1);
    return t * t * (3 - 2 * t);
}

fn inset(r: b.R, d: f32) b.R {
    return b.rect(r.x + d, r.y + d, r.w - 2 * d, r.h - 2 * d);
}

/// Center a GPU conicBorder stroke of `width` DIPs directly along `inset(r, d)` with radius `max(0, radius - d)`.
fn paintConicRing(c: *b.C, r: b.R, radius: f32, d: f32, width: f32, start_angle: f32, stops: []const Stop) !void {
    const outer = inset(r, d - width * 0.5);
    if (outer.w <= 1 or outer.h <= 1 or width <= 0) return;
    const outer_rad = @max(0, radius - d) + width * 0.5;
    try c.scene.conicBorder(c.pixels(outer), outer_rad * c.scale, width * c.scale, start_angle, stops);
}

fn steady(c: *b.C, r: b.R, radius: f32, alpha: f32) !void {
    const a = std.math.clamp(alpha, 0, 1);
    if (a <= 0.005 or r.w < 16 or r.h < 16) return;
    const p = c.palette;
    const spring = p.preset == .spring_missive;
    // Graphite and Nebula Glass both have the MyGo Nebula palette flag.
    const color = if (spring) p.accent_fill else p.primary_fill;
    const stroke_alpha: f32 = if (spring) (if (p.dark) @as(f32, 0.34) else 0.46) else 0.42;
    const halo_alpha: f32 = if (spring and p.dark) 0.09 else 0.14;
    try c.border(r, radius, @splat(0), theme.withAlpha(color, a * stroke_alpha), if (spring) 1.2 else 1.3);
    try c.border(inset(r, -1.5), radius + 1.5, @splat(0), theme.withAlpha(color, a * halo_alpha), if (spring) 2 else 2.5);
    if (!spring or r.w <= 64) return;
    const q = c.pixels(b.rect(r.x + 24, r.y, r.w - 48, 1.6));
    const teal = theme.hex(0x248F83);
    const brass = theme.hex(0xCBB27D);
    try c.scene.gradient(q, c.scale, false, .{ q[0], q[1], q[0] + q[2], q[1] }, &.{
        .{ .at = 0, .color = theme.withAlpha(teal, 0) },
        .{ .at = 0.32, .color = theme.withAlpha(teal, a * (if (p.dark) @as(f32, 0.46) else 0.75)) },
        .{ .at = 0.68, .color = theme.withAlpha(brass, a * (if (p.dark) @as(f32, 0.50) else 0.85)) },
        .{ .at = 1, .color = theme.withAlpha(brass, 0) },
    });
}

// Sample halfway between colour keys as well: on long straight runs angular
// interpolation alone stretches a short highlight as it passes the centre.
const Beam = struct {
    const offsets = [_]f32{ -beam_len, -beam_len * 0.74, -beam_len * 0.42, -beam_len * 0.14, 0, lead_len };
    const samples = offsets.len * 2 - 1;
};

fn buildMarqueeStops(
    path: b.R,
    radius: f32,
    phase: f32,
    intensity: f32,
    pal: MarqueeColors,
    alpha_scale: f32,
    base_rim_scale: f32,
    out_start_angle: *f32,
) [2 * Beam.samples + 1]Stop {
    const k = std.math.clamp(intensity, 0, 1);
    const rim = theme.withAlpha(pal.base_rim, k * pal.base_rim[3] * base_rim_scale);
    const origin = angleAt(path, radius, phase - beam_len);
    out_start_angle.* = origin;
    var stops: [2 * Beam.samples + 1]Stop = undefined;
    const strengths = [2][4]f32{ .{ 0.50, 0.88, 1.00, 0.94 }, .{ 0.42, 0.74, 0.86, 0.78 } };
    // Both beams share the same geometric samples, half a turn apart.
    stops[0] = .{ .at = 0, .color = rim };
    stops[Beam.samples] = .{ .at = 0.5, .color = rim };
    for (1..Beam.offsets.len) |j| {
        const mid = (Beam.offsets[j - 1] + Beam.offsets[j]) * 0.5;
        const mid_at = @mod(angleAt(path, radius, phase + mid) - origin, two_pi) / two_pi;
        const end_at = @mod(angleAt(path, radius, phase + Beam.offsets[j]) - origin, two_pi) / two_pi;
        for ([_][4]Color{ pal.beam1, pal.beam2 }, strengths, 0..) |beam, weights, i| {
            const at = i * Beam.samples + 2 * j;
            const shift = b.num(i) * 0.5;
            const next = if (j == Beam.offsets.len - 1) rim else theme.withAlpha(beam[j - 1], weights[j - 1] * k * alpha_scale);
            stops[at - 1] = .{ .at = mid_at + shift, .color = theme.mix(stops[at - 2].color, next, 0.5) };
            stops[at] = .{ .at = end_at + shift, .color = next };
        }
    }
    stops[stops.len - 1] = .{ .at = 1, .color = rim };
    return stops;
}

fn paintMarqueeLayers(c: *b.C, r: b.R, radius: f32, phase: f32, intensity: f32) !void {
    if (intensity <= 0.005) return;
    const pal = composerMarqueePalette(c.palette);
    const weights = if (c.palette.dark) [4]f32{ 0.12, 0.22, 0.38, 0.96 } else [4]f32{ 0.09, 0.17, 0.32, 0.95 };
    const offsets = [4]f32{ -1.5, -0.8, 0, 0.6 };
    const widths = [4]f32{ 6.0, 3.8, 2.1, 1.35 };
    const rim_scales = [4]f32{ 0, 0, 0.25, 1 };

    for (offsets, widths, weights, rim_scales) |d, width, weight, rim_scale| {
        const path = inset(r, d);
        var start_ang: f32 = 0;
        const stops = buildMarqueeStops(path, radius - d, phase, intensity, pal, weight, rim_scale, &start_ang);
        try paintConicRing(c, r, radius, d, width, start_ang, &stops);
    }
}

/// Keep one state per composer. Pass its outer border rect and corner radius in DIP.
pub fn paint(f: *b.Frame, r: b.R, radius: f32, state: *MarqueeState, focused: bool, running: bool) !void {
    const c = f.c;
    const now = c.workbench_time;
    const visible = !inset(r, -6).intersect(c.layer.clip).isEmpty() and r.w >= 16 and r.h >= 16;
    const active = focused or running;

    const focus_key = b.w.childId(b.id("composer.marquee.focus"), @intFromPtr(state));
    const focus_t = if (visible) try c.tween(focus_key, if (active) 1.0 else 0.0, 0.20, .easeOut) else if (active) @as(f32, 1.0) else 0.0;
    state.focus_alpha = focus_t;

    if (!focused or running or c.scheduler.isPaused(.workbench) or !visible) {
        state.focus_start = null;
    } else if (!state.was_focused) {
        state.focus_start = now;
    }
    state.was_focused = focused;

    if (!visible or focus_t <= 0.005) return;

    try c.scene.pushClip(c.pixels(c.layer.clip), 0);
    defer c.scene.popClip() catch unreachable;
    if (c.scheduler.isPaused(.workbench)) return steady(c, r, radius, focus_t);

    if (running) {
        c.animateAmbient();
        const phase: f32 = start_phase + @as(f32, @floatCast(@mod(now, sweep_duration) / sweep_duration));
        try paintMarqueeLayers(c, r, radius, phase, focus_t);
        return;
    }

    if (!focused) {
        // Blurring: marquee off while steady rim fades smoothly out with focus_t.
        return steady(c, r, radius, focus_t);
    }

    if (state.focus_start) |start| {
        const st: f32 = @floatCast(std.math.clamp((now - start) / sweep_duration, 0, 1));
        if (st >= 0.999) {
            state.focus_start = null;
            return steady(c, r, radius, focus_t);
        }
        c.animateAmbient();
        const eased_lap = 0.60 * smooth(st) + 0.40 * st;
        const phase = start_phase + eased_lap;
        const env: f32 = if (st < 0.08)
            smooth(st / 0.08)
        else if (st <= 0.76)
            1.0
        else
            1.0 - smooth((st - 0.76) / 0.24);
        const steady_alpha = focus_t * (0.25 + 0.75 * smooth(st / 0.88));
        try steady(c, r, radius, steady_alpha);
        try paintMarqueeLayers(c, r, radius, phase, focus_t * env);
    } else {
        try steady(c, r, radius, focus_t);
    }
}

test "marquee travels the rounded path without speeding up at a corner" {
    const t = std.testing;
    const r = b.rect(5, 10, 800, 118);
    const radius: f32 = 14;
    const length = 2 * (r.w + r.h - 4 * radius) + two_pi * radius;
    const start = perimeterPoint(r, radius, 0);
    try t.expectEqual(b.Point{ .x = 405, .y = 10 }, start);
    try t.expectEqual(start, perimeterPoint(r, radius, 1));
    try t.expectEqual(b.Point{ .x = 805, .y = 69 }, perimeterPoint(r, radius, 0.25));
    var prev = start;
    for (1..1025) |i| {
        const next = perimeterPoint(r, radius, b.num(i) / 1024);
        const dx = next.x - prev.x;
        const dy = next.y - prev.y;
        try t.expectApproxEqAbs(length / 1024, @sqrt(dx * dx + dy * dy), 0.002);
        prev = next;
    }
}

test "both marquee beams wrap continuously and keep the palette rim opacity" {
    const t = std.testing;
    const pal = composerMarqueePalette(theme.palette(.spring_missive, false));
    for ([_]b.R{ b.rect(0, 0, 652, 115), b.rect(0, 0, 1680, 120), b.rect(0, 0, 652, 390) }) |r| {
        for (0..100) |i| {
            var origin: f32 = 0;
            const stops = buildMarqueeStops(r, 14, start_phase + b.num(i) / 100, 1, pal, 1, 1, &origin);
            try t.expect(stops.len <= 32);
            try t.expectEqual(pal.base_rim, stops[0].color);
            try t.expectEqual(stops[0].color, stops[stops.len - 1].color);
            for (1..stops.len) |j| try t.expect(stops[j].at > stops[j - 1].at);
            for (0..Beam.samples) |j| try t.expectApproxEqAbs(stops[j].at + 0.5, stops[j + Beam.samples].at, 0.00001);
        }
    }
}

test "steady Spring focus rim retains distinct core, halo and top catchlight" {
    const c = try b.C.init(std.testing.allocator, null);
    defer c.deinit();
    const card = b.rect(32, 24, 340, 110);
    for ([_]bool{ false, true }, 0..) |dark, i| {
        c.palette = b.ui.theme.palette(.spring_missive, dark);
        try c.beginFrame(440, 220, 1.5, b.num(i + 1));
        try steady(c, card, 18, 1);
        const items = c.scene.items.items;
        try std.testing.expectEqual(@as(usize, 3), items.len);
        const core = items[0].i;
        try std.testing.expectEqual(c.pixels(card), core.rect);
        try std.testing.expectEqual(@as(f32, 1.2) * c.scale, core.uv[0]);
        try std.testing.expectEqual(theme.withAlpha(c.palette.accent_fill, if (dark) 0.34 else 0.46)[3], core.border[3]);
        const halo = items[1].i;
        try std.testing.expectEqual(c.pixels(inset(card, -1.5)), halo.rect);
        try std.testing.expectEqual(2 * c.scale, halo.uv[0]);
        try std.testing.expectEqual(theme.withAlpha(c.palette.accent_fill, if (dark) 0.09 else 0.14)[3], halo.border[3]);
        try std.testing.expectEqual(c.pixels(b.rect(56, 24, 292, 1.6)), items[2].i.rect);
        try std.testing.expectEqual(@as(usize, 4), c.scene.stops.items.len);
        try std.testing.expect(!c.needsFrame());
        _ = try c.finishFrame(false);
    }
}
