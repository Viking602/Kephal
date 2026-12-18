//! Runtime-aware procedural GPU activity orb sharing the workbench clock and
//! the theme's Kubai Line inks. Includes 340ms two-stage vector phase morphing,
//! Spring(0.22s, 0.08) hover micro-lift/tilt, and Spring(0.36s, 0.06) settled contraction.
//! Freezes cleanly to 0 FPS when occluded or reduce_motion.
const std = @import("std");
const b = @import("mod.zig");
const motion = b.ui.kubai_motion;
const theme = b.ui.theme;
const Color = b.w.Color;
const rect = b.rect;

const phase_morph_dur: f64 = 0.34;

pub const OrbPhase = enum {
    idle,
    thinking,
    tool_shell,
    tool_search,
    tool_edit,
    tool_test,
    tool_web,
    streaming,
    approval,
    confirm,
    tool_wait,
    subagent,
    done,
    error_state,
    interrupted,
    waiting,

    pub fn semantic(phase: OrbPhase) motion.Phase {
        return switch (phase) {
            .subagent => .idle,
            .waiting => .tool_wait,
            inline else => |tag| @field(motion.Phase, @tagName(tag)),
        };
    }

    pub fn isSettled(phase: OrbPhase) bool {
        return switch (phase) {
            .done, .error_state, .interrupted => true,
            else => false,
        };
    }

    pub fn isLive(phase: OrbPhase, running: bool) bool {
        return running and switch (phase) {
            .idle, .done, .error_state, .interrupted, .approval, .confirm, .waiting, .tool_wait => false,
            else => true,
        };
    }
};

pub const RuntimeHarmonics = struct {
    primary: Color,
    secondary: Color,
    tertiary: Color,
    rings: u8 = 2,
    speed: f32 = 1.0,
};

pub fn runtimeHarmonics(runtime: []const u8, pal: theme.Palette) RuntimeHarmonics {
    const id = b.p.canonicalRuntimeId(runtime);
    if (b.same(id, "claude")) return .{
        .primary = theme.hex(if (pal.dark) 0xE88D67 else 0xC96442),
        .secondary = theme.hex(if (pal.dark) 0xF5C29B else 0xDF8E64),
        .tertiary = theme.hex(if (pal.dark) 0xD97757 else 0xB85231),
        .rings = 2,
        .speed = 0.92,
    };
    if (b.same(id, "codex")) return .{
        .primary = theme.hex(if (pal.dark) 0x10B981 else 0x0D9488),
        .secondary = theme.hex(if (pal.dark) 0x5EEAD4 else 0x14B8A6),
        .tertiary = theme.hex(if (pal.dark) 0x38BDF8 else 0x0284C7),
        .rings = 2,
        .speed = 1.15,
    };
    if (b.same(id, "agy")) return .{
        .primary = theme.hex(if (pal.dark) 0x60A5FA else 0x2563EB),
        .secondary = theme.hex(if (pal.dark) 0xC084FC else 0x9333EA),
        .tertiary = theme.hex(if (pal.dark) 0xFBBF24 else 0xD97706),
        .rings = 3,
        .speed = 1.25,
    };
    if (b.same(id, "pi")) return .{
        .primary = theme.hex(if (pal.dark) 0xF472B6 else 0xDB2777),
        .secondary = theme.hex(if (pal.dark) 0xA78BFA else 0x7C3AED),
        .tertiary = theme.hex(if (pal.dark) 0x38BDF8 else 0x0284C7),
        .rings = 2,
        .speed = 1.32,
    };
    if (b.same(id, "dim")) return .{
        .primary = theme.hex(if (pal.dark) 0x93C5FD else 0x3B82F6),
        .secondary = theme.hex(if (pal.dark) 0xCBD5E1 else 0x64748B),
        .tertiary = theme.hex(if (pal.dark) 0x818CF8 else 0x4F46E5),
        .rings = 2,
        .speed = 0.85,
    };
    return .{
        .primary = pal.accent,
        .secondary = pal.accent2,
        .tertiary = pal.info,
        .rings = 2,
        .speed = 1.0,
    };
}

const MorphCurves = struct {
    out_op: f32,
    out_scale: f32,
    out_dy_frac: f32,
    out_rot_deg: f32,
    in_op: f32,
    in_scale: f32,
    in_dy_frac: f32,
    in_rot_deg: f32,
    pulse: f32,
};

/// Two-stage vector phase morph choreography (MyGo `kubaiMorphStageCurves`):
/// outgoing glyph compresses/lifts/counter-rotates over u ∈ [0, 0.50];
/// incoming glyph blooms with +0.065*sin(pi*v) overshoot over u ∈ [0.30, 1.0].
fn morphStageCurves(u_raw: f32) MorphCurves {
    const u = std.math.clamp(u_raw, 0, 1);
    const out_t = std.math.clamp(u / 0.50, 0, 1);
    const out_ease = out_t * out_t * (3 - 2 * out_t);

    const in_t = std.math.clamp((u - 0.30) / 0.70, 0, 1);
    const inv = 1 - in_t;
    const in_ease = 1 - inv * inv * inv;
    const bloom: f32 = 0.065 * @sin(in_t * std.math.pi);
    const in_op: f32 = @floatCast(b.core.motion.Easing.sample(.easeOut, std.math.clamp(in_t * 1.38, 0, 1)));

    return .{
        .out_op = 1 - out_ease,
        .out_scale = 1.0 - 0.34 * out_ease,
        .out_dy_frac = -0.13 * out_ease,
        .out_rot_deg = -11.0 * out_ease,
        .in_op = in_op,
        .in_scale = 0.62 + 0.38 * in_ease + bloom,
        .in_dy_frac = 0.13 * (1 - in_ease),
        .in_rot_deg = 11.0 * (1 - in_ease),
        .pulse = @sin(u * std.math.pi),
    };
}

/// Compose T(cx, cy + dy) * R(rot_deg) * S(scale) * T(-cx, -cy) onto recorded scene items in pixels.
fn applyAffineToRange(scene: *b.ui.scene.Scene, first_item: usize, cx_px: f32, cy_px: f32, dy_px: f32, rot_deg: f32, scale: f32) void {
    if (dy_px == 0 and rot_deg == 0 and scale == 1) return;
    const rad = rot_deg * (std.math.pi / 180.0);
    const cs = @cos(rad) * scale;
    const sn = @sin(rad) * scale;
    const m00 = cs;
    const m01 = -sn;
    const m02 = cx_px - m00 * cx_px - m01 * cy_px;
    const m10 = sn;
    const m11 = cs;
    const m12 = cy_px + dy_px - m10 * cx_px - m11 * cy_px;

    for (scene.items.items[first_item..]) |*it| {
        const a0 = it.i.transform0[0];
        const b0 = it.i.transform0[1];
        const c0 = it.i.transform0[2];
        const d0 = it.i.transform1[0];
        const e0 = it.i.transform1[1];
        const f0 = it.i.transform1[2];

        const nx0 = m00 * a0 + m01 * d0;
        const nx1 = m00 * b0 + m01 * e0;
        const nx2 = m00 * c0 + m01 * f0 + m02;
        const ny0 = m10 * a0 + m11 * d0;
        const ny1 = m10 * b0 + m11 * e0;
        const ny2 = m10 * c0 + m11 * f0 + m12;

        it.i.transform0 = .{ nx0, nx1, nx2, 1 };
        it.i.transform1 = .{ ny0, ny1, ny2, 3 };
        const q = it.i.rect;
        const x = nx0 * q[0] + nx1 * q[1] + nx2;
        const y = ny0 * q[0] + ny1 * q[1] + ny2;
        const xx = nx0 * q[2];
        const xy = nx1 * q[3];
        const yx = ny0 * q[2];
        const yy = ny1 * q[3];
        it.area = .{
            .left = @intFromFloat(@floor(x + @min(0, xx) + @min(0, xy) - 2)),
            .top = @intFromFloat(@floor(y + @min(0, yx) + @min(0, yy) - 2)),
            .right = @intFromFloat(@ceil(x + @max(0, xx) + @max(0, xy) + 2)),
            .bottom = @intFromFloat(@ceil(y + @max(0, yx) + @max(0, yy) + 2)),
        };
        it.classes = 1;
    }
}

pub fn effortSpeed(effort: []const u8) f64 {
    if (b.same(effort, "low")) return 1.18;
    if (b.same(effort, "high")) return 0.96;
    if (b.same(effort, "xhigh") or b.same(effort, "extra-high")) return 0.90;
    if (b.same(effort, "max") or b.same(effort, "ultra") or b.same(effort, "persistent")) return 0.84;
    return 1.04;
}

fn paintStyledPhase(
    c: *b.C,
    r: b.R,
    time: f64,
    phase: OrbPhase,
    live: bool,
    alpha: f32,
    scale_mul: f32,
    dy_px: f32,
    rot_deg: f32,
) !void {
    if (alpha <= 0.01) return;
    const first_item = c.scene.items.items.len;
    const semantic = phase.semantic();
    const is_thinking = semantic == .thinking;
    const colors = if (is_thinking)
        motion.resolveKephalSpinColors(c.palette)
    else
        motion.resolveThemeColors(c.palette, semantic);
    const kind: motion.Kind = if (is_thinking) .kephal_spin else motion.kindForPhase(semantic);
    try b.live_shimmer.paintTimedIcon(c, kind, r, time, colors, alpha, live);
    if (dy_px != 0 or rot_deg != 0 or scale_mul != 1) {
        const cx_px = (r.x + r.w * 0.5) * c.scale;
        const cy_px = (r.y + r.h * 0.5) * c.scale;
        applyAffineToRange(c.scene, first_item, cx_px, cy_px, dy_px * c.scale, rot_deg, scale_mul);
    }
}

pub fn paint(f: *b.Frame, r: b.R, runtime: []const u8, running: bool) !void {
    return paintPhase(f, r, runtime, if (running) .thinking else .idle, running);
}

pub fn paintPhase(f: *b.Frame, r: b.R, runtime: []const u8, phase: OrbPhase, running: bool) !void {
    const rw: usize = @intFromFloat(@max(0, @round(r.w)));
    const orb_key = b.keyId(b.keyId(b.w.childId(b.id("orb.state"), rw), f.thread.ID), runtime);
    return paintPhaseKeyed(f, orb_key, r, runtime, phase, running);
}

pub fn paintPhaseKeyed(f: *b.Frame, orb_key: u64, r: b.R, runtime: []const u8, phase: OrbPhase, running: bool) !void {
    _ = runtime;
    const c = f.c;
    const clip = r.intersect(c.layer.clip);
    if (clip.isEmpty()) return;
    const live = phase.isLive(running);
    const settled_phase = phase.isSettled();
    const rm = c.scheduler.reduce_motion or c.instant_transition;
    const paused = c.paused();
    const animate_now = live and !paused and !rm;

    const mem = try c.memory(orb_key);

    const cur_tag: usize = @backingInt(phase);
    const initialized = mem.flag;
    var prev_phase: OrbPhase = phase;
    var prev_was_live = false;
    if (initialized) {
        prev_phase = @fromBackingInt(@intCast(mem.index & 0xff));
        prev_was_live = (mem.index & 0x100) != 0;
    }

    // Track 340ms two-stage vector phase morph when active mode changes.
    var morph_from: OrbPhase = if (initialized) @fromBackingInt(@intCast(mem.first & 0xff)) else phase;
    var morph_start: f64 = mem.stamp;
    if (!initialized) {
        mem.flag = true;
        mem.index = cur_tag | (if (live) @as(usize, 0x100) else 0);
        mem.first = cur_tag;
        mem.stamp = -10;
        morph_from = phase;
        morph_start = -10;
    } else if (cur_tag != (mem.index & 0xff)) {
        if (!rm and !paused and live and prev_was_live and !settled_phase) {
            const prev_elapsed = c.workbench_time - morph_start;
            if (morph_start < 0 or prev_elapsed >= phase_morph_dur * 0.40) {
                morph_from = prev_phase;
                morph_start = c.workbench_time;
            }
        } else {
            morph_from = phase;
            morph_start = -10;
        }
        mem.index = cur_tag | (if (live) @as(usize, 0x100) else 0);
        mem.first = @backingInt(morph_from);
        mem.stamp = morph_start;
    } else {
        mem.index = cur_tag | (if (live) @as(usize, 0x100) else 0);
    }

    var morph_active = false;
    var morph_u: f32 = 1.0;
    if (!rm and !paused and live and morph_start >= 0 and morph_from != phase) {
        const el = c.workbench_time - morph_start;
        if (el >= 0 and el < phase_morph_dur) {
            morph_u = @floatCast(std.math.clamp(el / phase_morph_dur, 0, 1));
            morph_active = true;
        } else {
            mem.first = cur_tag;
            mem.stamp = -10;
        }
    }

    if (animate_now and prev_was_live and c.dt > 0 and c.dt < 0.25) {
        const tick = b.live_shimmer.indicatorTime;
        const elapsed = tick(f, c.workbench_time) - tick(f, c.workbench_time - c.dt);
        mem.scalar += @floatCast(elapsed * effortSpeed(f.thread.Effort));
    }
    const icon_time: f64 = mem.scalar;

    // Spring(0.36s, 0.06) settled contraction when a live orb transitions into done/error/interrupted.
    const settle_key = b.w.childId(orb_key, 1);
    const settle_target: f64 = if (settled_phase) 1.0 else 0.0;
    const settle_k: f32 = blk: {
        if (settled_phase and !prev_was_live and !initialized) break :blk 1.0;
        if (!settled_phase and !prev_was_live) break :blk 0.0;
        const sm = try c.memory(settle_key);
        if (sm.spring == null) {
            const start_v: f64 = if (settled_phase and prev_was_live and !rm) 0.0 else settle_target;
            sm.spring = b.core.motion.Spring.fromDurationBounce(start_v, 0.36, 0.06, 0.004);
        }
        break :blk std.math.clamp(try c.springWith(settle_key, 0.36, 0.06, 0.004, settle_target), 0, 1);
    };
    const settling = settled_phase and settle_k < 0.995 and !rm and !paused;

    // Spring(0.22s, 0.08) hover micro-lift/tilt (scale 1.05, rot ±6°), strictly 0 FPS when untouched.
    const side = @min(r.w, r.h);
    const cx = r.x + r.w * 0.5;
    const cy = r.y + r.h * 0.5;
    const hovered = !rm and !paused and !settled_phase and r.contains(c.pointer);
    var hover_scale: f32 = 1.0;
    var hover_rot_deg: f32 = 0.0;
    var hover_dy: f32 = 0.0;
    const gs_key = b.w.childId(orb_key, 2);
    const gx_key = b.w.childId(orb_key, 3);
    const gy_key = b.w.childId(orb_key, 4);
    const has_hover_state = hovered or c.state.contains(gs_key);
    if (has_hover_state and !rm and !paused) {
        const inv_rad = 1.0 / @max(side * 0.5, 8.0);
        const target_gx: f64 = if (hovered) std.math.clamp((c.pointer.x - cx) * inv_rad, -1.0, 1.0) else 0.0;
        const target_gy: f64 = if (hovered) std.math.clamp((c.pointer.y - cy) * inv_rad, -1.0, 1.0) else 0.0;
        const gs = std.math.clamp(try c.springWith(gs_key, 0.22, 0.08, 0.01, if (hovered) 1.0 else 0.0), 0, 1);
        const gx = try c.springWith(gx_key, 0.22, 0.08, 0.01, target_gx);
        const gy = try c.springWith(gy_key, 0.22, 0.08, 0.01, target_gy);
        hover_scale = 1.0 + 0.05 * gs;
        hover_rot_deg = gx * 6.0 * gs;
        hover_dy = gy * 1.2 * gs;
    }

    try c.scene.pushClip(c.pixels(clip), 0);
    defer c.scene.popClip() catch unreachable;

    if (morph_active) {
        const mc = morphStageCurves(morph_u);
        const colors = motion.resolveThemeColors(c.palette, phase.semantic());
        if (mc.pulse > 0.02) {
            const halo_r = side * (0.42 + 0.12 * mc.pulse);
            try c.box(rect(cx - halo_r, cy - halo_r, halo_r * 2, halo_r * 2), halo_r, theme.withAlpha(colors.primary, 0.11 * mc.pulse));
        }
        try paintStyledPhase(c, r, icon_time, morph_from, true, mc.out_op, hover_scale * mc.out_scale, hover_dy + mc.out_dy_frac * side, hover_rot_deg + mc.out_rot_deg);
        try paintStyledPhase(c, r, icon_time, phase, true, mc.in_op, hover_scale * mc.in_scale, hover_dy + mc.in_dy_frac * side, hover_rot_deg + mc.in_rot_deg);
    } else if (settling) {
        // Contract outgoing live icon into settled status glyph.
        const out_op = 1.0 - settle_k;
        const out_sc = 1.0 - 0.28 * settle_k;
        if (prev_phase != phase) {
            try paintStyledPhase(c, r, icon_time, prev_phase, false, out_op, out_sc, 0, 0);
        }
        const in_sc = 1.08 - 0.08 * settle_k;
        try paintStyledPhase(c, r, icon_time, phase, false, settle_k, in_sc, 0, 0);
    } else {
        try paintStyledPhase(c, r, icon_time, phase, animate_now, 1.0, hover_scale, hover_dy, hover_rot_deg);
    }
}
