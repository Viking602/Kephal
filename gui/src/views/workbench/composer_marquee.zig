const std = @import("std");
const b = @import("mod.zig");
const theme = b.ui.theme;
const Color = b.w.Color;
const Stop = b.ui.scene.Stop;
const beam_len = 0.26;
const lead_len = 0.055;
const start_phase = 0.84;
const sweep_duration = 2.6;
const half_pi = std.math.pi / 2.0;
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
            .base_rim = theme.withAlpha(theme.hex(0x3BB4A5), 0.22),
            .beam1 = colors(.{ 0x248F83, 0x3BB4A5, 0xC69D52, 0xE8D2A0 }),
            .beam2 = colors(.{ 0xC69D52, 0x3BB4A5, 0x5EEAD4, 0xE8D2A0 }),
        } else .{
            .base_rim = theme.withAlpha(theme.hex(0x3BB4A5), 0.22),
            .beam1 = colors(.{ 0x3BB4A5, 0x5EEAD4, 0xD2AA5C, 0xEED9A8 }),
            .beam2 = colors(.{ 0xD2AA5C, 0x3BB4A5, 0x5EEAD4, 0xEED9A8 }),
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

    /// Conic angle in radians [0, 2*pi) clockwise from 12 o'clock, matching GPU conicBorder.
    fn angleAt(p: Perimeter, u: f32) f32 {
        const pt = p.at(u);
        const cx = p.r.x + p.r.w * 0.5;
        const cy = p.r.y + p.r.h * 0.5;
        var ang = std.math.atan2(pt.x - cx, -(pt.y - cy));
        if (ang < 0) ang += two_pi;
        return ang;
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

/// Center a GPU conicBorder stroke of `width` DIPs directly along `inset(r, d)` with radius `max(0, radius - d)`.
fn paintConicRing(c: *b.C, r: b.R, radius: f32, d: f32, width: f32, start_angle: f32, stops: []const Stop) !void {
    const outer = inset(r, d - width * 0.5);
    if (outer.w <= 1 or outer.h <= 1 or width <= 0) return;
    const outer_rad = @max(0, radius - d) + width * 0.5;
    try c.scene.conicBorder(c.pixels(outer), outer_rad * c.scale, width * c.scale, start_angle, stops);
}

/// Calm steady focus rim once the one-shot sweep settles (0.0 FPS):
/// outer soft halo (-0.8 / 3.4 @ 0.16 Light / 0.20 Dark) + crisp core rim (+0.4 / 1.35 @ 0.58 Light / 0.62 Dark).
fn steady(c: *b.C, r: b.R, radius: f32, alpha: f32) !void {
    const a = std.math.clamp(alpha, 0, 1);
    if (a <= 0.005 or r.w < 16 or r.h < 16) return;
    const p = c.palette;
    const halo_a: f32 = (if (p.dark) @as(f32, 0.20) else 0.16) * a;
    const crisp_a: f32 = (if (p.dark) @as(f32, 0.62) else 0.58) * a;

    const palette_stops: [5]Color = switch (p.preset) {
        .spring_missive => .{
            theme.hex(0x248F83),
            theme.hex(0x3BB4A5),
            theme.hex(0xC69D52),
            theme.hex(0xE8D2A0),
            theme.hex(0x3BB4A5),
        },
        .nebula => .{
            theme.hex(0x8B5CF6),
            theme.hex(0x22D3EE),
            theme.hex(0xF472B6),
            theme.hex(0x38BDF8),
            theme.hex(0x8B5CF6),
        },
        .graphite => if (p.dark) .{
            theme.hex(0x8E8E96),
            theme.hex(0xD4D4DC),
            theme.hex(0xF4F4F6),
            theme.hex(0xB4B4BC),
            theme.hex(0x8E8E96),
        } else .{
            theme.hex(0x2F2F33),
            theme.hex(0x52525B),
            theme.hex(0x71717A),
            theme.hex(0x3F3F46),
            theme.hex(0x2F2F33),
        },
    };

    const start_ang: f32 = 0.84 * two_pi;
    const ats = [_]f32{ 0.0, 0.18, 0.42, 0.66, 0.84, 1.0 };
    var halo_stops: [6]Stop = undefined;
    var crisp_stops: [6]Stop = undefined;
    for (0..6) |i| {
        const col = palette_stops[i % palette_stops.len];
        halo_stops[i] = .{ .at = ats[i], .color = theme.withAlpha(col, halo_a) };
        crisp_stops[i] = .{ .at = ats[i], .color = theme.withAlpha(col, crisp_a) };
    }
    try paintConicRing(c, r, radius, -0.8, 3.4, start_ang, &halo_stops);
    try paintConicRing(c, r, radius, 0.4, 1.35, start_ang, &crisp_stops);
}

fn buildMarqueeStops(
    path: Perimeter,
    phase: f32,
    intensity: f32,
    pal: MarqueeColors,
    alpha_scale: f32,
    base_rim_scale: f32,
    out_start_angle: *f32,
) [13]Stop {
    const k = std.math.clamp(intensity, 0, 1) * alpha_scale;
    const base_col = theme.withAlpha(pal.base_rim, pal.base_rim[3] * std.math.clamp(intensity, 0, 1) * base_rim_scale);
    const base_ang = path.angleAt(phase - beam_len);
    out_start_angle.* = base_ang;

    const atFor = struct {
        fn call(p: Perimeter, base: f32, frac: f32) f32 {
            var delta = p.angleAt(frac) - base;
            while (delta < 0) delta += two_pi;
            while (delta >= two_pi) delta -= two_pi;
            return delta / two_pi;
        }
    }.call;

    const b1 = pal.beam1;
    const b2 = pal.beam2;
    return .{
        // Primary luminous comet
        .{ .at = 0.0, .color = base_col },
        .{ .at = atFor(path, base_ang, phase - beam_len * 0.74), .color = theme.withAlpha(b1[0], 0.50 * k) },
        .{ .at = atFor(path, base_ang, phase - beam_len * 0.42), .color = theme.withAlpha(b1[1], 0.88 * k) },
        .{ .at = atFor(path, base_ang, phase - beam_len * 0.14), .color = theme.withAlpha(b1[2], 1.00 * k) },
        .{ .at = atFor(path, base_ang, phase), .color = theme.withAlpha(b1[3], 0.94 * k) },
        .{ .at = atFor(path, base_ang, phase + lead_len), .color = base_col },
        // 180-degree opposing companion comet
        .{ .at = atFor(path, base_ang, phase + 0.5 - beam_len), .color = base_col },
        .{ .at = atFor(path, base_ang, phase + 0.5 - beam_len * 0.74), .color = theme.withAlpha(b2[0], 0.42 * k) },
        .{ .at = atFor(path, base_ang, phase + 0.5 - beam_len * 0.42), .color = theme.withAlpha(b2[1], 0.74 * k) },
        .{ .at = atFor(path, base_ang, phase + 0.5 - beam_len * 0.14), .color = theme.withAlpha(b2[2], 0.86 * k) },
        .{ .at = atFor(path, base_ang, phase + 0.5), .color = theme.withAlpha(b2[3], 0.78 * k) },
        .{ .at = atFor(path, base_ang, phase + 0.5 + lead_len), .color = base_col },
        .{ .at = 1.0, .color = base_col },
    };
}

fn paintMarqueeLayers(c: *b.C, r: b.R, radius: f32, phase: f32, intensity: f32) !void {
    if (intensity <= 0.005) return;
    const pal = composerMarqueePalette(c.palette);
    const weights = if (c.palette.dark) [4]f32{ 0.12, 0.22, 0.38, 0.96 } else [4]f32{ 0.065, 0.125, 0.24, 0.92 };
    const offsets = [4]f32{ -2.0, -1.0, -0.2, 0.55 };
    const widths = [4]f32{ 7.4, 4.4, 2.5, 1.55 };
    const rim_scales = [4]f32{ 0.0, 0.0, 0.16, 0.32 };

    for (offsets, widths, weights, rim_scales) |d, width, weight, rim_scale| {
        const path = Perimeter.init(inset(r, d), @max(0, radius - d));
        var start_ang: f32 = 0;
        const stops = buildMarqueeStops(path, phase, intensity, pal, weight, rim_scale, &start_ang);
        try paintConicRing(c, r, radius, d, width, start_ang, &stops);
    }
}

/// Keep one state per composer. Pass its outer border rect and corner radius in DIP.
pub fn paint(f: *b.Frame, r: b.R, radius: f32, state: *MarqueeState, focused: bool, running: bool) !void {
    const c = f.c;
    const now = c.workbench_time;
    const visible = !inset(r, -6).intersect(c.layer.clip).isEmpty() and r.w >= 16 and r.h >= 16;
    const active = focused or running;

    // 200ms NonMotion fade-in/out on focus/blur (smooth even under reduce_motion).
    const focus_key = b.w.childId(b.id("composer.marquee.focus"), @intFromPtr(state));
    const focus_t = if (visible) try c.tweenFade(focus_key, if (active) 1.0 else 0.0, 0.20, .easeOut) else if (active) @as(f32, 1.0) else 0.0;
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
        try c.scheduler.register(f.s.motionId(), .workbench, true);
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
        try c.scheduler.register(f.s.motionId(), .workbench, true);
        const eased_lap = 0.60 * smooth(st) + 0.40 * st;
        const phase = start_phase + eased_lap;
        const env: f32 = if (st < 0.08)
            smooth(st / 0.08)
        else if (st <= 0.76)
            1.0
        else
            1.0 - smooth((st - 0.76) / 0.24);
        const steady_alpha = focus_t * (0.12 + 0.88 * smooth((st - 0.58) / 0.42));
        try steady(c, r, radius, steady_alpha);
        try paintMarqueeLayers(c, r, radius, phase, focus_t * env);
    } else {
        try steady(c, r, radius, focus_t);
    }
}
