//! Two-tone Kubai Line icons. Only the SVG masks enter the atlas; time, ink
//! and the individual part transforms are draw parameters.
const std = @import("std");
const ui = @import("widget_context.zig");
const scene = @import("scene.zig");
const Part = @import("kubai_parts.zig").Part;
const C = ui.UiContext;
const Rect = ui.Rect;
const Color = ui.Color;
const theme = ui.theme;

pub const Kind = enum { sparkles, brain, terminal, radar, pencil_line, flask, globe, hurricane, bell_ring, hourglass, list_checks, list_todo, loader, kephal_spin, circle_check, circle_alert, circle_pause };
pub const Phase = enum { thinking, tool_shell, tool_search, tool_edit, tool_test, tool_web, streaming, approval, confirm, tool_wait, done, error_state, interrupted, idle };
pub const Colors = struct { primary: Color, secondary: Color, tint: Color };

pub fn kindForPhase(phase: Phase) Kind {
    return switch (phase) {
        .thinking => .brain,
        .tool_shell => .terminal,
        .tool_search => .radar,
        .tool_edit => .pencil_line,
        .tool_test => .flask,
        .tool_web => .globe,
        .streaming => .hurricane,
        .approval => .bell_ring,
        .confirm, .tool_wait => .hourglass,
        .done => .circle_check,
        .error_state => .circle_alert,
        .interrupted => .circle_pause,
        .idle => .sparkles,
    };
}
fn fade(col: Color, opacity: f32) Color {
    return theme.withAlpha(col, col[3] * opacity);
}
pub fn resolveThemeColors(p: theme.Palette, phase: Phase) Colors {
    var tint: f32 = if (p.dark) 0.17 else 0.13;
    const pair: [2]Color = switch (phase) {
        .approval, .confirm => .{ p.wait_accent, theme.mix(p.wait_accent, p.accent2, 0.25) },
        .done => .{ p.success, p.success },
        .error_state => .{ p.fail_accent, p.fail_accent },
        .interrupted => blk: {
            tint *= 0.7;
            break :blk .{ p.text_subtle, fade(p.text_subtle, 0.75) };
        },
        else => switch (p.preset) {
            .spring_missive => .{ p.primary, if (p.dark) p.accent2 else theme.mix(p.primary, p.accent2, 0.36) },
            .nebula => .{ if (p.dark) theme.mix(p.primary, theme.hex(0xffffff), 0.14) else p.primary, p.accent },
            .graphite => if (p.dark) .{ theme.hex(0xd4d4da), theme.hex(0x8e8e96) } else .{ theme.hex(0x2f2f33), theme.hex(0x6b6b73) },
            .velvet_eclipse => .{ p.primary, if (p.dark) p.accent2 else p.accent },
            .glacier_violet => .{ if (p.dark) p.primary else p.primary, p.accent },
            .wonder_horizon => .{ p.primary, if (p.dark) p.accent2 else p.accent },
            .aurora_slate => .{ p.primary, p.accent },
        },
    };
    return .{ .primary = pair[0], .secondary = pair[1], .tint = fade(pair[0], tint) };
}

/// Brand-faithful two-tone colors for Kephal's animated spinning-ribbon + twinkling-star
/// activity emblem across all 7 themes in both light and dark modes.
pub fn resolveKephalSpinColors(p: theme.Palette) Colors {
    const pair: [2]Color = switch (p.preset) {
        .spring_missive => if (p.dark)
            .{ p.primary_fill, p.primary }
        else
            .{ p.primary, p.primary_fill },
        .nebula => if (p.dark)
            .{ p.primary, theme.mix(p.primary, p.accent, 0.42) }
        else
            .{ p.primary, theme.mix(p.primary_fill, p.accent, 0.35) },
        .graphite => if (p.dark)
            .{ theme.hex(0x9CA5B5), theme.hex(0xE2E7F0) }
        else
            .{ theme.hex(0x363D4A), theme.hex(0x697488) },
        .velvet_eclipse => if (p.dark)
            .{ p.primary_fill, theme.mix(p.primary_fill, p.primary, 0.45) }
        else
            .{ p.primary, theme.mix(p.primary_fill, theme.hex(0xE57A93), 0.25) },
        .glacier_violet => if (p.dark)
            .{ p.primary_fill, p.primary }
        else
            .{ p.primary, p.primary_fill },
        .wonder_horizon => if (p.dark)
            .{ p.primary_fill, p.primary }
        else
            .{ p.primary, p.primary_fill },
        .aurora_slate => if (p.dark)
            .{ p.primary_fill, p.primary }
        else
            .{ p.primary, p.primary_fill },
    };
    return .{
        .primary = pair[0],
        .secondary = pair[1],
        .tint = fade(pair[1], if (p.dark) 0.48 else 0.40),
    };
}

/// Pivot and translation use the original 24-unit drawing coordinates.
const Pose = struct { x: f32 = 12, y: f32 = 12, degrees: f32 = 0, sx: f32 = 1, sy: f32 = 1, dx: f32 = 0, dy: f32 = 0 };
const Painter = struct {
    c: *C,
    dst: Rect,
    fn part(p: Painter, layer: Part, col: Color, pose: Pose) !void {
        const q = p.c.pixels(p.dst);
        const uv = try p.c.icons.motionMask(layer, @max(q[2], q[3]));
        const px = q[0] + q[2] * pose.x / 24;
        const py = q[1] + q[3] * pose.y / 24;
        const dx = q[2] * pose.dx / 24;
        const dy = q[2] * pose.dy / 24;
        try p.c.scene.maskQuad(q, uv, col);
        if (pose.degrees == 0 and pose.sx == 1 and pose.sy == 1 and dx == 0 and dy == 0) return;
        const rad = pose.degrees * (std.math.pi / 180.0);
        const cs = @cos(rad);
        const sn = @sin(rad);
        const xx = cs * pose.sx;
        const xy = -sn * pose.sy;
        const yx = sn * pose.sx;
        const yy = cs * pose.sy;
        p.c.scene.transformLast(.{ xx, xy, px - xx * px - xy * py + cs * dx - sn * dy }, .{ yx, yy, py - yx * px - yy * py + sn * dx + cs * dy });
    }
};
fn sin(t: f64) f32 {
    return @floatCast(@sin(t));
}
fn cos(t: f64) f32 {
    return @floatCast(@cos(t));
}
fn cycle(t: f64, period: f64) f32 {
    return @floatCast(@mod(t, period));
}
fn smooth(x: f32) f32 {
    return x * x * (3 - 2 * x);
}
fn scaleAt(x: f32, y: f32, s: f32) Pose {
    return .{ .x = x, .y = y, .sx = s, .sy = s };
}
const list_lines = [_]Part{ .list_lines0, .list_lines1, .list_lines2, .list_lines3 };
const spokes = [_]Part{ .loader_spokes0, .loader_spokes1, .loader_spokes2, .loader_spokes3, .loader_spokes4, .loader_spokes5, .loader_spokes6, .loader_spokes7 };

pub fn paintIcon(c: *C, kind: Kind, dst: Rect, t: f64, cols: Colors, opacity: f32, animate: bool) !void {
    if (opacity <= 0.01 or dst.w < 2 or dst.h < 2 or dst.intersect(c.layer.clip).isEmpty()) return;
    const moving = animate and !c.paused();
    if (moving) c.animateAmbient();
    const time = if (moving) t else 0;
    const p = Painter{ .c = c, .dst = dst };
    const primary = fade(cols.primary, opacity);
    const secondary = fade(cols.secondary, opacity);
    const tint = fade(cols.tint, opacity);
    switch (kind) {
        .sparkles => {
            const scale: f32 = if (moving) 0.95 + 0.09 * sin(time * 2.6) else 1;
            const big = Pose{ .x = 11, .y = 13, .degrees = 7 * sin(time * 1.3), .sx = scale, .sy = scale };
            try p.part(.sparkles_big_fill, tint, big);
            try p.part(.sparkles_big_stroke, primary, big);
            const w = sin(time * 3.2 + 2.1);
            try p.part(.sparkles_small, fade(secondary, if (moving) 0.72 + 0.28 * w else 1), scaleAt(19, 5, if (moving) 0.96 + 0.28 * w else 1));
        },
        .brain => {
            const pose = scaleAt(12, 12, 1 + 0.058 * sin(time * 2.8));
            const pulse = 0.5 + 0.5 * sin(time * 2.8 + 0.7);
            try p.part(.brain_fill, fade(tint, if (moving) 0.85 + 0.45 * pulse else 1), pose);
            try p.part(.brain_stroke, primary, pose);
            try p.part(.brain_folds, fade(secondary, if (moving) 0.62 + 0.38 * pulse else 1), pose);
        },
        .terminal => {
            try p.part(.term_win_fill, tint, .{});
            try p.part(.term_win_stroke, primary, .{});
            try p.part(.term_prompt, secondary, .{ .dx = 0.45 * @max(0, sin(time * 3)) });
            const blink = 0.5 + 0.5 * sin(time * 5.4);
            try p.part(.term_cursor, fade(secondary, if (moving) 0.16 + 0.84 * blink * blink else 1), .{});
        },
        .radar => {
            try p.part(.radar_ring_fill, tint, .{});
            try p.part(.radar_ring_stroke, primary, .{});
            try p.part(.radar_inner, fade(secondary, 0.55), .{});
            const pose = Pose{ .degrees = cycle(time * 145, 360) };
            // Warm the sweep with the static rings so the first active frame also hits the atlas.
            if (moving) try p.part(.radar_trail, fade(secondary, 0.24), pose) else _ = try c.icons.motionMask(.radar_trail, @max(dst.w, dst.h) * c.scale);
            try p.part(.radar_sweep, secondary, pose);
            try p.part(.radar_dot, primary, scaleAt(12, 12, if (moving) 0.92 + 0.16 * (0.5 + 0.5 * sin(time * 4)) else 1));
        },
        .pencil_line => {
            const pen = Pose{ .x = 6, .y = 18, .degrees = 5.5 * sin(time * 3.8), .dx = if (moving) 0.72 * cos(time * 3.8) else 0, .dy = 0.45 * sin(time * 7.6) };
            try p.part(.pencil_ink, fade(secondary, if (moving) 0.45 + 0.55 * (0.5 + 0.5 * sin(time * 3.8 - 0.6)) else 1), .{});
            try p.part(.pencil_fill, tint, pen);
            try p.part(.pencil_stroke, primary, pen);
            try p.part(.pencil_band, secondary, pen);
        },
        .flask => {
            const pose = Pose{ .y = 21, .degrees = 10 * sin(time * 3.2) };
            try p.part(.flask_fill, tint, pose);
            var liquid = pose;
            liquid.dy = if (moving) 0.45 * sin(time * 3.2 + 1.2) else 0;
            try p.part(.flask_liquid, secondary, liquid);
            try p.part(.flask_stroke, primary, pose);
            try p.part(.flask_rim, primary, pose);
        },
        .globe => {
            const ph = cycle(time * 0.65, 1) * std.math.pi;
            try p.part(.globe_fill, tint, .{});
            try p.part(.globe_equator, fade(secondary, 0.75), .{});
            try p.part(.globe_west, secondary, .{ .sx = if (moving) 0.35 + 0.95 * @abs(@cos(ph)) else 1 });
            try p.part(.globe_east, secondary, .{ .sx = if (moving) 0.35 + 0.95 * @abs(@sin(ph)) else 1 });
            try p.part(.globe_ring, primary, .{});
        },
        .hurricane => {
            const arm = Pose{ .degrees = -cycle(time * 160, 360) };
            const eye = scaleAt(12, 12, if (moving) 0.92 + 0.14 * (0.5 + 0.5 * sin(time * 3.4)) else 1);
            try p.part(.hurr_arm0, primary, arm);
            try p.part(.hurr_arm1, secondary, arm);
            try p.part(.hurr_eye_fill, tint, eye);
            try p.part(.hurr_eye_stroke, primary, eye);
        },
        .bell_ring => {
            const cyc = cycle(time, 1.8);
            const env = @exp(-cyc * 2.4);
            const bell = Pose{ .y = 3, .degrees = 12 * env * @sin(cyc * 16) };
            try p.part(.bell_clapper, secondary, .{ .y = 3, .degrees = if (moving) 16 * env * @sin(cyc * 16 - 0.45) else 0 });
            try p.part(.bell_fill, tint, bell);
            try p.part(.bell_stroke, primary, bell);
            try p.part(.bell_rim, primary, bell);
            const wave = fade(secondary, if (moving) 0.30 + 0.70 * env else 0.90);
            try p.part(.bell_wl, wave, .{});
            try p.part(.bell_wr, wave, .{});
        },
        .hourglass => {
            const u = cycle(time, 2.4) / 2.4;
            const rot: f32 = if (u < 0.36) smooth(u / 0.36) * 180 else if (u < 0.50) 180 else if (u < 0.86) 180 + 180 * smooth((u - 0.50) / 0.36) else 0;
            const pose = Pose{ .degrees = rot };
            const sy: f32 = if (moving) 0.55 + 0.45 * @abs(@cos(u * (2 * std.math.pi))) else 1;
            try p.part(.hg_fill, tint, pose);
            // Scale sand about y=20 before rotating the whole glass about y=12.
            try p.part(.hg_sand, secondary, .{ .degrees = rot, .sy = sy, .dy = 8 * (1 - sy) });
            try p.part(.hg_stroke, primary, pose);
            try p.part(.hg_bars, primary, pose);
        },
        .list_checks, .list_todo => {
            const ph = cycle(time * 1.15, 1);
            for (list_lines, 0..) |line, i| {
                const dist = @abs(ph * 4 - scene.number(i));
                const la: f32 = if (kind == .list_todo) 1 else if (moving) 0.58 + 0.42 * @max(0, 1 - @min(dist, 4 - dist) * 0.75) else 0.84;
                try p.part(line, fade(primary, la), .{});
            }
            for ([_]Part{ if (kind == .list_todo) .list_box else .list_c1, .list_c2 }, 0..) |mark, i| {
                const d = (ph - @as(f32, if (i == 0) 0.25 else 0.65)) * 4.5;
                const pulse = @exp(-d * d);
                try p.part(mark, fade(secondary, if (moving) 0.65 + 0.35 * pulse else 1), scaleAt(6, if (i == 0) 7 else 17, if (moving) 0.94 + 0.18 * pulse else 1));
            }
        },
        .loader => {
            const head = cycle(time * 7.2, 8);
            for (spokes, 0..) |spoke, i| {
                const d = @mod(head - scene.number(i) + 8, 8);
                const col = if (moving and d < 2.2) theme.mix(primary, secondary, d / 2.2 * 0.45) else primary;
                const a = if (moving) 0.22 + 0.78 * @exp(-d * 0.48) else 0.30 + 0.70 * (1 - scene.number(i) / 8);
                try p.part(spoke, fade(col, a), .{});
            }
        },
        .kephal_spin => {
            // Kubai layered motion emblem: Kephal v6 infinity ribbon spins continuously
            // clockwise (linear 165 deg/s) with overhead-light lobe shading, while the
            // anchored center 4-point creation star twinkles independently (1.05s cycle).
            const rot_deg: f32 = if (moving) cycle(time * 165.0, 360.0) else 0;
            const rot_rad: f32 = rot_deg * (std.math.pi / 180.0);
            const top_left: f32 = if (moving) 0.5 - 0.5 * @sin(rot_rad) else 0;
            const top_right: f32 = if (moving) 0.5 + 0.5 * @sin(rot_rad) else 1;
            const left_col = theme.mix(primary, secondary, if (moving) 0.10 + 0.38 * top_left else 0.0);
            const right_col = theme.mix(primary, secondary, if (moving) 0.30 + 0.45 * top_right else 0.75);
            const ribbon_pose = Pose{ .x = 12, .y = 12, .degrees = rot_deg };
            try p.part(.kephal_loop_left, left_col, ribbon_pose);
            try p.part(.kephal_loop_right, right_col, ribbon_pose);

            const wave: f32 = if (moving) 0.5 + 0.5 * sin(time * (2.0 * std.math.pi / 1.05)) else 1;
            const glint: f32 = smooth(wave);
            const flare: f32 = glint * glint;

            const halo_scale: f32 = if (moving) 0.68 + 0.54 * glint else 1.0;
            const halo_peak: f32 = if (c.palette.dark) 0.54 else 0.30;
            const halo_alpha: f32 = if (moving) 0.04 + halo_peak * flare else 0.16;
            try p.part(.kephal_star_halo, fade(secondary, halo_alpha), scaleAt(12, 12, halo_scale));

            const star_base = if (c.palette.dark)
                theme.mix(secondary, theme.hex(0xFFFFFF), 0.45)
            else
                theme.mix(primary, secondary, 0.35);
            const star_peak = if (c.palette.dark)
                theme.mix(secondary, theme.hex(0xFFFFFF), 0.88)
            else
                theme.mix(primary, theme.hex(0x042B22), 0.34);
            const star_col = if (moving) theme.mix(star_base, star_peak, 0.82 * flare) else star_peak;
            const star_alpha: f32 = if (moving) 0.18 + 0.82 * glint else 1.0;
            const star_scale: f32 = if (moving) 0.66 + 0.56 * glint else 1.0;
            try p.part(.kephal_star, fade(star_col, star_alpha), scaleAt(12, 12, star_scale));
        },
        .circle_check, .circle_alert, .circle_pause => {
            try p.part(.circle_ring_fill, tint, .{});
            try p.part(.circle_ring_stroke, primary, .{});
            // Optional active feedback shares the brain's inner-detail pulse.
            const detail = fade(secondary, if (moving) 0.62 + 0.38 * (0.5 + 0.5 * sin(time * 2.8 + 0.7)) else 1);
            switch (kind) {
                .circle_check => try p.part(.circle_check_mark, detail, .{}),
                .circle_alert => {
                    try p.part(.circle_alert_stem, detail, .{});
                    try p.part(.circle_alert_dot, detail, .{});
                },
                .circle_pause => {
                    try p.part(.circle_pause_p1, detail, .{});
                    try p.part(.circle_pause_p2, detail, .{});
                },
                else => unreachable,
            }
        },
    }
}

fn dot(c: *C, x: f32, y: f32, r: f32, col: Color) !void {
    try c.box(ui.rect(x - r, y - r, 2 * r, 2 * r), r, col);
}

/// The conic gradient paints only the circular border. Rounded endpoint dots
/// complete the arc, with constant draw count at every diameter and percentage.
fn arc(c: *C, cx: f32, cy: f32, radius: f32, stroke: f32, frac: f32, col: Color) !void {
    const outer = radius + stroke / 2;
    const q = c.pixels(ui.rect(cx - outer, cy - outer, 2 * outer, 2 * outer));
    const end = 0.75 * frac;
    const start: f32 = -135 * std.math.pi / 180.0;
    try c.scene.gradient(q, outer * c.scale, false, .{ cx * c.scale, cy * c.scale, start, 0 }, &.{ .{ .at = 0, .color = col }, .{ .at = end, .color = col }, .{ .at = end, .color = @splat(0) }, .{ .at = 1, .color = @splat(0) } });
    const it = &c.scene.items.items[c.scene.items.items.len - 1];
    it.i.params[1] = 2; // gradient border, clear interior
    it.i.params[2] = 6; // conic stops
    it.i.border = @splat(1);
    it.i.uv = @splat(stroke * c.scale);
    it.i.inner = @splat(@max(0, outer - stroke) * c.scale);
    try dot(c, cx + radius * @sin(start), cy - radius * @cos(start), stroke / 2, col);
    const angle = start + frac * (1.5 * std.math.pi);
    try dot(c, cx + radius * @sin(angle), cy - radius * @cos(angle), stroke / 2, col);
}

/// pct is a percentage in [0, 100], matching the cockpit quota display.
pub fn paintArcGauge(c: *C, dst: Rect, stroke: f32, pct: f32, fg: Color, track: Color) !void {
    const rad = @min(dst.w, dst.h) / 2 - stroke / 2 - 1.5;
    if (stroke <= 0 or rad <= 2) return;
    const cx = dst.x + dst.w / 2;
    const cy = dst.y + dst.h / 2;
    try arc(c, cx, cy, rad, stroke, 1, track);
    const frac = std.math.clamp(pct / 100, 0, 1);
    const angle = (-135 + 270 * frac) * (std.math.pi / 180.0);
    const ex = cx + rad * @sin(angle);
    const ey = cy - rad * @cos(angle);
    if (frac <= 0.004) {
        const start: f32 = -135 * std.math.pi / 180.0;
        return dot(c, cx + rad * @sin(start), cy - rad * @cos(start), stroke * 0.56, fg);
    }
    try arc(c, cx, cy, rad, stroke, frac, fg);
    try dot(c, ex, ey, stroke * 0.72, fade(fg, 0.28));
    try dot(c, ex, ey, stroke * 0.38, theme.rgba(255, 255, 255, 0.85));
}

test "kephal_spin layers rasterize cleanly, rotate ribbon continuously, twinkle center star, and settle under reduce_motion" {
    const t = std.testing;
    const rich = @import("rich");
    // 1. All 4 Kephal Kubai motion masks rasterize with clean non-empty ink and zero clipped corners.
    for ([_]Part{ .kephal_loop_left, .kephal_loop_right, .kephal_star_halo, .kephal_star }) |part| {
        const mask = try rich.svg.rasterizeAlphaMask(t.allocator, part.svg(), 32, 32);
        defer t.allocator.free(mask);
        try t.expectEqual(@as(u8, 0), mask[0]);
        try t.expectEqual(@as(u8, 0), mask[31]);
        try t.expectEqual(@as(u8, 0), mask[31 * 32]);
        try t.expectEqual(@as(u8, 0), mask[31 * 32 + 31]);
        var ink: usize = 0;
        for (mask) |v| if (v > 32) {
            ink += 1;
        };
        try t.expect(ink > 8);
    }

    // 2. Center pixel of kephal_star is solid (dead-centered at (12, 12)).
    const star_mask = try rich.svg.rasterizeAlphaMask(t.allocator, Part.kephal_star.svg(), 32, 32);
    defer t.allocator.free(star_mask);
    try t.expect(star_mask[16 * 32 + 16] > 200);

    // 3. Paint kephal_spin at two timestamps and verify ribbon rotates while center star stays unrotated & twinkles.
    const State = struct {
        anim_t: f64 = 0.25,
        loop_t0: [4]f32 = .{ 0, 0, 0, 0 },
        star_t0: [4]f32 = .{ 0, 0, 0, 0 },
        star_alpha: f32 = 0,
        count: usize = 0,
        fn view(c: *C, _: Rect) !void {
            const st: *@This() = @ptrCast(@alignCast(c.user_data.?));
            const box = ui.rect(10, 10, 17, 17);
            const cols = resolveKephalSpinColors(c.palette);
            const before = c.scene.items.items.len;
            try paintIcon(c, .kephal_spin, box, st.anim_t, cols, 1.0, true);
            st.count = c.scene.items.items.len - before;
            st.loop_t0 = c.scene.items.items[before].i.transform0;
            st.star_t0 = c.scene.items.items[before + 3].i.transform0;
            st.star_alpha = c.scene.items.items[before + 3].i.color[3];
        }
    };
    const host = try @import("tester.zig").Tester.init(t.allocator, 200, 100, false);
    defer host.deinit();
    var st: State = .{ .anim_t = 0.25 };
    host.setView(State.view, &st);
    try host.frame();
    try t.expectEqual(@as(usize, 4), st.count);
    const loop_t1 = st.loop_t0;
    const star_a1 = st.star_alpha;
    // Star does not rotate (off-diagonal transform0[1] == 0).
    try t.expectApproxEqAbs(@as(f32, 0), st.star_t0[1], 1e-4);

    st.anim_t = 0.80;
    host.ctx.requestFrame();
    try host.frame();
    try t.expectEqual(@as(usize, 4), st.count);
    const loop_t2 = st.loop_t0;
    const star_a2 = st.star_alpha;
    // Ribbon rotation matrix advanced cleanly.
    try t.expect(@abs(loop_t1[0] - loop_t2[0]) > 0.1 or @abs(loop_t1[1] - loop_t2[1]) > 0.1);
    // Star opacity twinkled distinctly between bright peak (t=0.25s) and dim trough (t=0.80s).
    try t.expect(@abs(star_a1 - star_a2) > 0.35);

    // 4. Reduced motion freezes cleanly at 0° rotation with full star visibility.
    host.ctx.scheduler.reduce_motion = true;
    st.anim_t = 1.25;
    host.ctx.requestFrame();
    try host.frame();
    try t.expectEqual(@as(usize, 4), st.count);
    try t.expectApproxEqAbs(@as(f32, 1.0), st.star_alpha, 1e-3);
}
