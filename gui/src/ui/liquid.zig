//! Native Liquid Glass selection & motion kit. Positions are logical points.
//! Motion constants, springs, rubber-band pull, press light/glow, and dual-layer
//! lens physics match Liquid Glass UI (MIT, see docs/liquid-glass-kit.md).
const std = @import("std");
const core = @import("core");
const ctx = @import("widget_context.zig");
const glass = @import("glass.zig");
const C = ctx.UiContext;
const Rect = ctx.Rect;
const Point = ctx.Point;
const rect = ctx.rect;
const child = ctx.childId;
const Spring = core.motion.Spring;

pub const Response = struct {
    omega: f64,
    damping: f64,

    pub fn fromPeriodBounce(period_s: f64, bounce: f64) Response {
        return .{
            .omega = 2 * std.math.pi / @max(0.01, period_s),
            .damping = std.math.clamp(1 - bounce, 0.05, 1.0),
        };
    }

    pub fn period(r: Response) f64 {
        return 2 * std.math.pi / r.omega;
    }

    pub fn motion(r: Response, x: f64, epsilon: f64) Spring {
        return .fromDurationBounce(x, r.period(), 1 - r.damping, epsilon);
    }

    pub fn value(r: Response, c: *C, id: u64, target: f64) !f32 {
        return c.springWith(id, r.period(), 1 - r.damping, 0.004, target);
    }

    pub fn advance(r: Response, x: *f32, v: *f32, target: f32, dt: f64, epsilon: f64) void {
        if (x.* == target and v.* == 0) return;
        if (dt <= 0) return;
        var sp = r.motion(x.*, epsilon);
        sp.velocity = v.*;
        sp.setTarget(target);
        _ = sp.step(dt);
        if (@abs(sp.value - target) < epsilon and @abs(sp.velocity) < epsilon * 12) sp.snap();
        x.* = @floatCast(sp.value);
        v.* = @floatCast(sp.velocity);
    }
};

// Core springs matching upstream engine.ts (`SPRINGS`, `TAB_BAR`, `PULL`, `LIGHT`, `GLOW`).
pub const press: Response = .{ .omega = 16, .damping = 0.60 };
pub const hover_x: Response = .{ .omega = 17, .damping = 0.42 };
pub const hover_y: Response = .{ .omega = 12, .damping = 0.34 };
pub const droplet_out: Response = .{ .omega = 5, .damping = 0.72 };
pub const droplet_in: Response = .{ .omega = 13, .damping = 0.70 };
pub const bud_body: Response = .{ .omega = 9, .damping = 0.60 };
pub const bud_out: Response = .{ .omega = 10.8, .damping = 0.75 };
pub const bud_in: Response = .{ .omega = 31.46, .damping = 1.0 };
pub const slide: Response = .{ .omega = 16.5, .damping = 0.78 };
pub const follow: Response = .{ .omega = 40, .damping = 0.999 };
pub const toggle: Response = .{ .omega = 15, .damping = 0.70 };
pub const range: Response = .{ .omega = 30, .damping = 1.0 };
pub const fill: Response = .{ .omega = 18, .damping = 1.0 };
pub const tab_bar: Response = .{ .omega = 2 * std.math.pi / 0.40, .damping = 0.85 };
pub const tab_bar_follow: Response = .{ .omega = 2 * std.math.pi / 0.20, .damping = 0.85 };
pub const bar_size: Response = .{ .omega = 2 * std.math.pi / 0.25, .damping = 1.0 };
pub const bar_clear_fade: Response = .{ .omega = 2 * std.math.pi / 0.26, .damping = 1.0 };
pub const bar_flex: Response = .{ .omega = 2 * std.math.pi / 0.38, .damping = 0.72 };
pub const pull_release: Response = Response.fromPeriodBounce(0.50, 0.42);
pub const light_rise: Response = Response.fromPeriodBounce(0.24, 0.20);
pub const light_fade: Response = Response.fromPeriodBounce(0.42, 0.0);
pub const glow_rise: Response = .{ .omega = 60, .damping = 1.0 };
pub const glow_rise_small: Response = .{ .omega = 24, .damping = 1.0 };
pub const glow_rise_brief: Response = .{ .omega = 90, .damping = 1.0 };
pub const glow_fade: Response = .{ .omega = 5.5, .damping = 1.0 };
pub const glow_fade_brief: Response = .{ .omega = 20, .damping = 1.0 };
pub const glow_spread: Response = .{ .omega = 5.0, .damping = 1.0 };
pub const glow_spread_brief: Response = .{ .omega = 16, .damping = 1.0 };

// Button hover/press swell & pull constants (`glass-layer.tsx` & `engine.ts` `PULL`).
pub const press_scale: f32 = 1.018;
pub const hover_scale: f32 = 1.04;
pub const hover_grow: f32 = 0.08;
pub const max_grow_px: f32 = 6.0;

pub const PullConstants = struct {
    pub const small_until: f32 = 72;
    pub const small_reach: f32 = 4;
    pub const small_reach_per_px: f32 = 0.15;
    pub const reach: f32 = 3;
    pub const reach_per_px: f32 = 0.04;
    pub const reach_max: f32 = 10;
    pub const resistance: f32 = 0.55;
    pub const follow_period: f64 = 0.18;
    pub const follow_per_px: f64 = 5e-4;
    pub const stretch: f32 = 0.5;
    pub const stretch_per_speed: f32 = 7e-5;
    pub const small_stretch_max: f32 = 0.20;
    pub const stretch_max: f32 = 0.12;
};

/// Rubber band from `engine.ts`: a short pull follows almost 1:1, a long one
/// nears `limit` asymptotically and never exceeds it.
pub fn rubberBand(offset: f32, limit: f32, resistance: f32) f32 {
    if (!(limit > 0)) return 0;
    const sign: f32 = if (offset < 0) -1 else if (offset > 0) 1 else 0;
    return sign * limit * (1 - 1 / (@abs(offset) * resistance / limit + 1));
}

pub const SpringF32 = struct {
    x: f32 = 0,
    v: f32 = 0,

    pub fn step(self: *SpringF32, target: f32, r: Response, dt: f64, eps: f64) bool {
        if (self.x == target and self.v == 0) return false;
        if (dt <= 0) return true;
        r.advance(&self.x, &self.v, target, dt, eps);
        return self.x != target or self.v != 0;
    }

    pub fn snap(self: *SpringF32, target: f32) void {
        self.x = target;
        self.v = 0;
    }

    pub fn active(self: SpringF32, target: f32) bool {
        return self.x != target or self.v != 0;
    }
};

/// Press-point internal glass light (`LIGHT`) + entering luminous bloom (`GLOW`).
pub const LightFx = struct {
    light: SpringF32 = .{},
    light_x: f32 = 0,
    light_y: f32 = 0,
    glow: SpringF32 = .{},
    glow_spread: SpringF32 = .{},
    glow_x: f32 = 0,
    glow_y: f32 = 0,
    glow_hold_until: f64 = 0,
    glow_target: f32 = 0,
    glow_small: bool = false,
    glow_brief: bool = false,
    glow_select: bool = false,

    pub fn triggerPress(self: *LightFx, r: Rect, screen_at: Point, now: f64, with_glow: bool, is_select: bool) void {
        const lx = std.math.clamp(screen_at.x - r.x, 0, r.w);
        const ly = std.math.clamp(screen_at.y - r.y, 0, r.h);
        self.light_x = lx;
        self.light_y = ly;
        if (with_glow) {
            self.glow_x = lx;
            self.glow_y = ly;
            self.glow_small = r.w <= r.h * 2.2;
            self.glow_brief = false;
            self.glow_select = is_select;
            self.glow_hold_until = now + (if (is_select) @as(f64, 0.12) else 0.16);
            const cap: f32 = if (is_select) 0.45 else 1.15;
            const add: f32 = if (is_select) 0.45 else 0.85;
            self.glow_target = @min(cap, self.glow.x + add);
            self.glow_spread.snap(0);
        }
    }

    pub fn triggerBrief(self: *LightFx, r: Rect, now: f64) void {
        self.glow_x = r.w * 0.5;
        self.glow_y = r.h * 0.5;
        self.glow_small = r.w <= r.h * 2.2;
        self.glow_brief = true;
        self.glow_select = false;
        self.glow_hold_until = now + 0.05;
        self.glow_target = 0.85;
        self.glow_spread.snap(0);
    }

    pub fn step(self: *LightFx, held: bool, now: f64, dt: f64, reduce_motion: bool) bool {
        if (reduce_motion) {
            self.light.snap(if (held) 1 else 0);
            self.glow.snap(0);
            self.glow_spread.snap(0);
            self.glow_target = 0;
            return false;
        }
        const light_target: f32 = if (held) 1 else 0;
        const light_law = if (held) light_rise else light_fade;
        const light_active = self.light.step(light_target, light_law, dt, 0.008);
        if (!held and self.light.x < 0.005 and @abs(self.light.v) < 0.02) self.light.snap(0);

        const holding_glow = self.glow_target > 0 and now < self.glow_hold_until;
        const g_target: f32 = if (holding_glow or (held and self.glow_target > 0 and !self.glow_brief and !self.glow_select)) self.glow_target else 0;
        if (g_target == 0 and self.glow_target > 0 and now >= self.glow_hold_until) self.glow_target = 0;
        const glow_law = if (g_target > self.glow.x)
            (if (self.glow_brief) glow_rise_brief else if (self.glow_small) glow_rise_small else glow_rise)
        else if (self.glow_brief)
            glow_fade_brief
        else
            glow_fade;
        const glow_active = self.glow.step(g_target, glow_law, dt, 0.015);
        if (g_target == 0 and self.glow.x < 0.025 and self.glow.v <= 0) self.glow.snap(0);

        const spread_target: f32 = if (holding_glow or held or self.glow.x > 0.025) 1 else 0;
        const spread_law = if (self.glow_brief) glow_spread_brief else glow_spread;
        const spread_active = if (self.glow.x > 0.025) self.glow_spread.step(spread_target, spread_law, dt, 0.015) else blk: {
            self.glow_spread.snap(0);
            break :blk false;
        };
        return light_active or (glow_active and (g_target > 0 or self.glow.x >= 0.025)) or (spread_active and self.glow.x >= 0.025) or holding_glow;
    }

    pub fn isIdle(self: LightFx) bool {
        return self.light.x <= 0.002 and self.light.v == 0 and self.glow.x <= 0.005 and self.glow.v == 0 and self.glow_target == 0;
    }

    pub fn sample(self: LightFx, r: Rect, dark: bool) LightSample {
        const long_side = @max(r.w, r.h);
        const l_rad = std.math.clamp(0.48 * long_side, 24, 92);
        const l_strength: f32 = if (dark) 0.12 else 0.10;
        const l_alpha = std.math.clamp(self.light.x, 0, 1.05) * l_strength;
        const base_reach: f32 = if (self.glow_select) 1.15 else if (self.glow_small) 0.55 else 0.90;
        const spread_mult: f32 = if (self.glow_select) 0.85 else if (self.glow_small) 0.55 else 1.35;
        const g_rad = @max(12, r.h * (base_reach + spread_mult * std.math.clamp(self.glow_spread.x, 0, 1)));
        const g_alpha = std.math.clamp(self.glow.x, 0, 1.15) * (if (dark) @as(f32, 0.11) else 0.12);
        const g_power = std.math.clamp(self.glow.x, 0, 1.15);
        return .{
            .light_x = r.x + std.math.clamp(self.light_x, 0, r.w),
            .light_y = r.y + std.math.clamp(self.light_y, 0, r.h),
            .light_radius = l_rad,
            .light_alpha = l_alpha,
            .glow_x = r.x + std.math.clamp(self.glow_x, 0, r.w),
            .glow_y = r.y + std.math.clamp(self.glow_y, 0, r.h),
            .glow_radius = g_rad,
            .glow_alpha = g_alpha,
            .glow_power = g_power,
        };
    }
};

pub const LightSample = struct {
    light_x: f32 = 0,
    light_y: f32 = 0,
    light_radius: f32 = 0,
    light_alpha: f32 = 0,
    glow_x: f32 = 0,
    glow_y: f32 = 0,
    glow_radius: f32 = 0,
    glow_alpha: f32 = 0,
    /// Normalized optical press-glow intensity (`0..1.15`) fed into headroom-safe shader lift.
    glow_power: f32 = 0,

    pub fn active(self: LightSample) bool {
        return self.light_alpha > 0.002 or self.glow_alpha > 0.002 or self.glow_power > 0.002;
    }
};

pub const ButtonFx = struct {
    press: SpringF32 = .{},
    grow_x: SpringF32 = .{},
    grow_y: SpringF32 = .{},
    pull_x: SpringF32 = .{},
    pull_y: SpringF32 = .{},
    down_x: f32 = 0,
    down_y: f32 = 0,
    dragging: bool = false,
    light: LightFx = .{},
};

pub const OverlayMode = enum { stretch, morph, grow };

pub const OverlayFx = struct {
    mode: OverlayMode = .stretch,
    open_spring: SpringF32 = .{},
    size_spring: SpringF32 = .{},
    cross_reach: SpringF32 = .{},
    cross_size: SpringF32 = .{},
    neck_spring: SpringF32 = .{},
    recoil: SpringF32 = .{},
    opacity: f32 = 0,
    list_out: f32 = 0,
    last_dir: f32 = 1,
    row_time: f32 = 0,
    open_since: f64 = 0,
    close_since: f64 = 0,
    settle_until: f64 = 0,
    was_open: bool = false,
    pushed: bool = false,
    snapped: bool = false,
    was_joined: bool = false,
    detached: bool = false,
    mounted: bool = false,
    pick_light: LightFx = .{},
};

pub const TabFx = struct {
    bud: SpringF32 = .{},
    bud_index: usize = 0,
    bud_active: bool = false,
    highlight_fade: f32 = 1,
    bar_swell: SpringF32 = .{},
    bar_pull_x: SpringF32 = .{},
    bar_pull_y: SpringF32 = .{},
    landing: LightFx = .{},
};

pub const SliderFx = struct {
    stretch: f32 = 0,
    grabbed_thumb: bool = false,
    grab_offset: f32 = 0,
    light: LightFx = .{},
};

pub const InputFx = struct {
    was_invalid: bool = false,
    shake_start: f64 = -10,
    light: LightFx = .{},
};

pub const DropletFx = struct {
    out: SpringF32 = .{},
    initialized: bool = false,
};

pub const ToastFx = struct {
    arrive: SpringF32 = .{},
    arrive_initialized: bool = false,
    swipe_x: f32 = 0,
    swipe_vx: f32 = 0,
    swipe_down_x: f32 = 0,
    swiping: bool = false,
    dismissed_dir: f32 = 0,
};

pub const IconMorphFx = struct {
    morph: SpringF32 = .{},
    pulse: f32 = 0,
    was_active: bool = false,
};

pub const FxPayload = union(enum) {
    light: LightFx,
    button: ButtonFx,
    overlay: OverlayFx,
    tab: TabFx,
    slider: SliderFx,
    input: InputFx,
    droplet: DropletFx,
    toast: ToastFx,
    icon_morph: IconMorphFx,
};

pub const FxSlot = struct {
    seen: u64,
    last_now: f64 = 0,
    active: bool = false,
    payload: FxPayload,

    /// Compute step delta immune to 0-FPS idle pauses: when waking from rest
    /// (`!self.active` or `force_start`), clamps to one 60 Hz frame (`1/60s`) so
    /// newly triggered animations never get swallowed by elapsed idle time.
    pub fn stepDelta(self: *FxSlot, now: f64, force_start: bool) f64 {
        const raw = @max(0, now - self.last_now);
        self.last_now = now;
        return if (!self.active or force_start) @min(raw, 1.0 / 60.0) else @min(raw, 0.4);
    }
};

pub const Pose = struct {
    bounds: Rect,
    lift: f32 = 0,
    clear: f32 = 0,
    lean: f32 = 0,
    sheen: f32 = 0,
    zoom: f32 = 1.075,
    /// True for interactive tab bars / held or dragged segmented lenses (larger overhang).
    lens_optics: bool = false,
    /// True for traveling selection pills (`liquid.travel` / `c.liquidPill`): glides as a
    /// crystal-transparent edge-refracting Liquid Glass droplet across list/sidebar/rail rows.
    travel_glass: bool = false,
    track_bounds: ?Rect = null,
    track_radius: f32 = 0,
    glow: LightSample = .{},
    bud_bounds: ?Rect = null,
    bud_amount: f32 = 0,
    rest_alpha: f32 = 1,

    pub fn paint(p: Pose, c: *C, area: Rect, radius: f32, opacity: f32) !void {
        if (area.isEmpty() or opacity < 0.01) return;
        const clarity = @max(p.clear, p.lift);
        const effective_op = opacity * p.rest_alpha;
        if (!p.lens_optics) {
            if (!p.travel_glass or clarity < 0.005 or !optics(c)) {
                if (effective_op >= 0.01) {
                    const motion = if (optics(c)) std.math.clamp(clarity, 0, 1) else 0;
                    try glass.paintLiquidActivePillMotion(c, area, radius, effective_op, motion, if (motion > 0.01) p.lean else 0, p.sheen);
                }
                if (p.glow.active() and optics(c)) try glass.paintPressLight(c, area, radius, p.glow);
            } else {
                // Traveling sidebar / rail / list selection lens: dissolves the resting cushion
                // smoothly into a crystal-transparent Liquid Glass droplet with curved-edge
                // dome refraction & rainbow chromatic dispersion while keeping horizontal width
                // cleanly inside the sidebar walls.
                const cl = std.math.clamp(clarity, 0, 1);
                const u_vis = cl * (2 - cl);
                const u_geom = if (p.lift > 0) std.math.clamp(p.lift, 0, 1.06) else 0;
                const dx = @min(@as(f32, 2.5), area.w * 0.025) * u_geom;
                const dy = @min(@as(f32, 4.0), area.h * 0.14) * u_geom;
                const q = rect(area.x - dx, area.y - dy, area.w + 2 * dx, area.h + 2 * dy);
                const rad = @min(radius + dy * 0.45, @min(q.w, q.h) * 0.5);
                if (u_vis < 0.99 and effective_op >= 0.01) {
                    try glass.paintLiquidActivePillMotion(c, area, radius, effective_op * (1 - u_vis), 0, 0, 0);
                }
                try glass.paintRaisedPillShadow(c, q, rad, u_vis, effective_op);
                c.refraction.tabLens(c, q, rad, u_vis, effective_op, p.lean, p.glow);
            }
        } else if (clarity < 0.005 or !optics(c)) {
            if (effective_op >= 0.01) {
                try glass.paintTabRestPill(c, area, radius, effective_op);
            }
            if (p.glow.active() and optics(c)) try glass.paintPressLight(c, area, radius, p.glow);
        } else {
            // Overhanging clear crystal Liquid Glass tab lens: 100% transparent interior,
            // circular-dome curved edge refraction + rainbow chromatic dispersion over the live framebuffer.
            const rise = std.math.clamp(p.lift, 0, 1.08);
            const cl = std.math.clamp(clarity, 0, 1);
            const u_geom = if (rise > 0) std.math.clamp(rise, 0, 1.06) else 0;
            const u_vis = cl * (2 - cl);
            const capsule = radius >= @min(area.h, area.w) / 2 - 0.5;
            const dx = @min(6.5, @max(3.8, area.w * 0.075)) * u_geom;
            const dy = @min(if (capsule) @as(f32, 5.5) else 4.2, @max(3.5, area.h * 0.22)) * u_geom;
            const q = rect(area.x - dx, area.y - dy, area.w + 2 * dx, area.h + 2 * dy);
            const rad = if (capsule) @min(q.h, q.w) / 2 else radius + dy * 0.5;
            try glass.paintRaisedPill(c, q, rad, u_vis, p.lean, effective_op);
            c.refraction.tabLens(c, q, rad, u_vis, effective_op, p.lean, p.glow);
        }
        // Hold-to-bud-apart lens under an unselected segment or vertical list row (`HOLD = 100ms`).
        if (p.bud_bounds) |bud_r| if (p.bud_amount > 0.01 and optics(c)) {
            const b = std.math.clamp(p.bud_amount, 0, 1.06);
            const bc = std.math.clamp(p.bud_amount, 0, 1);
            const capsule = radius >= @min(bud_r.h, bud_r.w) / 2 - 0.5;
            const scale = 0.78 + 0.22 * b;
            const bdx = if (p.lens_optics) @min(6.0, @max(3.5, bud_r.w * 0.07)) else @min(@as(f32, 2.5), bud_r.w * 0.025);
            const bdy = if (p.lens_optics) @min(if (capsule) @as(f32, 5.5) else 3.8, @max(3.5, bud_r.h * 0.20)) else @min(@as(f32, 3.8), bud_r.h * 0.14);
            const bw = bud_r.w * scale + 2 * bdx * bc;
            const bh = bud_r.h * scale + 2 * bdy * bc;
            const bq = rect(bud_r.x + (bud_r.w - bw) / 2, bud_r.y + (bud_r.h - bh) / 2, bw, bh);
            const brad = if (capsule) @min(bq.h, bq.w) / 2 else @min(radius + bdy * 0.45 * bc, @min(bq.w, bq.h) * 0.5);
            if (p.lens_optics) {
                try glass.paintRaisedPill(c, bq, brad, bc, 0, bc * opacity);
            } else {
                try glass.paintRaisedPillShadow(c, bq, brad, bc, bc * opacity);
            }
            c.refraction.tabLens(c, bq, brad, bc, bc * opacity, 0, .{});
        };
    }

    pub fn coverage(p: Pose, tile: Rect) f32 {
        const part = p.bounds.intersect(tile);
        return std.math.clamp(part.w * part.h / @max(1, tile.w * tile.h), 0, 1);
    }

    /// Optical lift factor in `[0, 1]` for separated card/capsule strips (`track_bounds == null`).
    pub fn raised(p: Pose, c: *const C) f32 {
        if (!p.lens_optics or !optics(c)) return 0;
        return std.math.clamp(@max(p.lift, p.clear), 0, 1);
    }

    /// Paint ONLY the calm resting selection cushion for separated card/capsule strips
    /// (called *before* card content). Dissolves smoothly to zero as the crystal travel lens lifts,
    /// leaving individual card faces, borders, and separation gaps completely intact.
    pub fn paintRest(p: Pose, c: *C, area: Rect, radius: f32, opacity: f32) !void {
        if (area.isEmpty() or opacity < 0.01) return;
        const rest_k = 1 - p.raised(c);
        const effective_op = opacity * p.rest_alpha * rest_k;
        if (effective_op >= 0.01) {
            try glass.paintTabRestPill(c, area, radius, effective_op);
        }
        if (rest_k >= 0.99 and p.glow.active() and optics(c)) {
            try glass.paintPressLight(c, area, radius, p.glow);
        }
    }

    /// Paint the real transparent GPU crystal-clear overhanging refraction lens for separated
    /// card/capsule strips (called *after* all card faces, borders, icons, and text):
    /// - At rest (`raised <= 0.01`): emits zero backdrop passes (`0 FPS`).
    /// - During click-to-travel or drag (`raised > 0.01`): refracts the live framebuffer
    ///   (preserving every card edge, separation gap, brand square, and glyph with zero opaque erasure).
    pub fn paintTravelOverlay(p: Pose, c: *C, area: Rect, radius: f32, opacity: f32) !void {
        if (opacity < 0.01 or !optics(c)) return;
        const u = p.raised(c) * std.math.clamp(opacity * p.rest_alpha, 0, 1);
        if (u > 0.01 and !area.isEmpty()) {
            try glass.paintCardTravelLens(c, area, radius, u, p.lean);
            if (p.glow.active()) try glass.paintPressLight(c, area, radius, p.glow);
        }
        if (p.bud_bounds) |bud_r| if (p.bud_amount > 0.01 and !bud_r.isEmpty()) {
            const bc = std.math.clamp(p.bud_amount, 0, 1) * std.math.clamp(opacity, 0, 1);
            if (bc > 0.01) {
                const b = std.math.clamp(p.bud_amount, 0, 1.06);
                const scale = 0.78 + 0.22 * b;
                const bw = bud_r.w * scale;
                const bh = bud_r.h * scale;
                const bq = rect(bud_r.x + (bud_r.w - bw) / 2, bud_r.y + (bud_r.h - bh) / 2, bw, bh);
                try glass.paintCardTravelLens(c, bq, radius, bc, 0);
            }
        };
    }

    /// Mark foreground tab labels/icons for the deferred crystal GPU edge-refraction
    /// overlay (`c.refraction.resolve`) so the lens splices cleanly right on top of the
    /// tab bar without flat-interior text magnification.
    pub fn magnify(p: Pose, c: *C, _: Rect, first: usize, _: usize) void {
        const clarity = @max(p.clear, p.lift);
        const has_main = p.lens_optics and clarity >= 0.005;
        const has_bud = p.bud_bounds != null and p.bud_amount > 0.01;
        if ((!has_main and !has_bud) or !optics(c)) return;
        _ = c.refraction.markInk(c.scene, first);
    }
};

pub fn optics(c: *const C) bool {
    return c.palette.glass_level > 0.005 and !ctx.theme.system_high_contrast;
}

pub const Travel = struct {
    horizontal: bool = true,
    snap: bool = false,
    squeeze: f32 = 0.12,
    keyboard: bool = false,
    held: bool = false,
    dragging: bool = false,
    bar: bool = false,
    /// Vertical list / sidebar / rail selection capsule: preserves resting
    /// `paintLiquidActivePill` card styling and width-safe overhang while delivering
    /// full crystal-refracting Liquid Glass press-hold lift and drag elasticity.
    list_pill: bool = false,
};

fn distance(a: Rect, b: Rect) f32 {
    return @max(@abs(a.x - b.x), @abs(a.y - b.y), @abs(a.w - b.w), @abs(a.h - b.h));
}

/// Exact, velocity-preserving retargeting with separate lift/clarity springs
/// and spring-driven acceleration flex (`glass-tab-bar-motion.ts`).
pub fn travel(c: *C, id: u64, key: ?u64, target: Rect, o: Travel) !Pose {
    const mem = try c.memory(id);
    if (mem.rect_anim == null) mem.rect_anim = .{};
    const a = &mem.rect_anim.?;
    const changed = if (key) |k| a.last_key != k else distance(a.to, target) > 0.5;
    const dt = @max(0, c.now - a.start);
    const snap = o.snap or c.instant_transition or c.scheduler.reduce_motion or c.paused();
    const settled = std.meta.eql(a.from, a.to) and std.meta.eql(a.velocity, Rect{}) and
        a.rise == 0 and a.rise_v == 0 and a.clear == 0 and a.clear_v == 0 and
        a.flex_x == 0 and a.flex_vx == 0 and a.flex_y == 0 and a.flex_vy == 0;
    const elastic_lens = o.bar or o.held or o.dragging;
    const is_lens = !o.list_pill and elastic_lens;
    if (!a.initialized or snap or (!changed and !o.held and !a.was_active and (settled or dt >= 0.35))) {
        a.* = .{ .initialized = true, .last_key = key orelse 0, .from = target, .to = target, .start = c.now };
        mem.stamp = 0;
        return .{ .bounds = target, .zoom = if (o.bar) 1.13 else 1.07, .lens_optics = is_lens, .travel_glass = true };
    }
    const just_held = o.held and !a.was_active;
    if (changed or o.held or o.dragging) {
        if (changed and !o.keyboard) mem.stamp = c.now + (if (o.bar) @as(f64, 0.18) else 0.17);
        if (just_held) mem.stamp = c.now + (if (o.bar) @as(f64, 0.22) else 0.12);
        a.last_key = key orelse 0;
    } else if (!a.was_active and key != null) {
        a.from.x += target.x - a.to.x;
        a.from.y += target.y - a.to.y;
        a.from.w += target.w - a.to.w;
        a.from.h += target.h - a.to.h;
    }
    const moving = distance(a.from, a.to) > 0 or !std.meta.eql(a.velocity, Rect{});
    const step = if ((changed and !o.dragging) or (just_held and !moving)) @as(f64, 0) else @min(dt, 0.4);
    a.start = c.now;
    a.to = target;
    a.was_active = o.held;
    const response = if (o.dragging) (if (o.bar) tab_bar_follow else follow) else if (o.bar or o.keyboard) tab_bar else slide;
    const prev_vx = a.velocity.x;
    const prev_vy = a.velocity.y;
    inline for (.{ "x", "y", "w", "h" }, 0..) |field, i| {
        const law = if (o.bar and i >= 2) bar_size else response;
        law.advance(&@field(a.from, field), &@field(a.velocity, field), @field(target, field), step, 0.125);
    }
    // Separate lift size (`bar_size` / `press`) and clarity (`rise` 0.25s up, `fade` 0.40s down).
    const near_band = @min(8, target.h * 0.25);
    const up = o.held or (!o.keyboard and (c.now < mem.stamp or distance(a.from, target) > near_band));
    const lift_law = if (o.bar) bar_size else press;
    lift_law.advance(&a.rise, &a.rise_v, if (up) 1 else 0, step, 0.016);
    if (!up and a.rise <= 0) {
        a.rise = 0;
        a.rise_v = 0;
    }
    const clear_law = if (up) bar_size else bar_clear_fade;
    clear_law.advance(&a.clear, &a.clear_v, if (up) 1 else 0, step, 0.024);
    if (!up and a.clear <= 0.025) {
        a.clear = 0;
        a.clear_v = 0;
    }

    // Acceleration-driven flex spring (`createFlex` in `glass-tab-bar-motion.ts`).
    const speed_x = a.velocity.x;
    const speed_y = a.velocity.y;
    if (step > 0.0005 and !o.keyboard) {
        const acc_x = (speed_x - prev_vx) / @as(f32, @floatCast(step));
        const acc_y = (speed_y - prev_vy) / @as(f32, @floatCast(step));
        const kick_x = std.math.clamp(acc_x * 0.00008, -0.35, 0.35);
        const kick_y = std.math.clamp(acc_y * 0.00008, -0.35, 0.35);
        a.flex_vx += kick_x;
        a.flex_vy += kick_y;
    }
    bar_flex.advance(&a.flex_x, &a.flex_vx, 0, step, 0.015);
    bar_flex.advance(&a.flex_y, &a.flex_vy, 0, step, 0.015);
    a.prev_vx = speed_x;
    a.prev_vy = speed_y;

    const speed = if (o.horizontal) speed_x else speed_y;
    const spatial = distance(a.from, target) > 0 or !std.meta.eql(a.velocity, Rect{});
    const landed = a.was_moving and !spatial and !o.held and !o.keyboard and (a.rise > 0.05 or a.clear > 0.05);
    a.was_moving = spatial;

    // Brief landing glow (`GLOW_BRIEF`) when a lens finishes traveling to its destination.
    const glow_key = child(id, 0x610a);
    var glow_sample: LightSample = .{};
    if (landed and optics(c) and !c.scheduler.reduce_motion) {
        const slot = try c.fx(glow_key, .{ .light = .{} });
        slot.payload.light.triggerBrief(target, c.now);
    }
    if (c.fxGet(glow_key)) |slot| {
        const gdt = slot.stepDelta(c.now, landed);
        const glow_running = slot.payload.light.step(false, c.now, gdt, c.scheduler.reduce_motion);
        slot.active = glow_running;
        glow_sample = slot.payload.light.sample(target, c.palette.dark);
        if (glow_running) c.animateVelocity(160) else if (slot.payload.light.isIdle()) c.removeFx(glow_key);
    }

    const flex_active = a.flex_x != 0 or a.flex_vx != 0 or a.flex_y != 0 or a.flex_vy != 0;
    const lift_active = a.rise_v != 0 or a.rise != @as(f32, @floatFromInt(@intFromBool(up)));
    const clear_active = a.clear_v != 0 or a.clear != @as(f32, @floatFromInt(@intFromBool(up)));
    if (spatial or lift_active or clear_active or flex_active or (up and !o.held)) {
        c.animateVelocity(if (changed or just_held) 450 else @max(@abs(speed), @max(@abs(a.rise_v), @abs(a.clear_v)) * 24));
    }

    const shape = a.from;
    const size = @max(1, if (o.horizontal) shape.w else shape.h);
    const vel_strain = @abs(speed) / (@abs(speed) + size * 10);
    const flex_axis = if (o.horizontal) a.flex_x else a.flex_y;
    const flex_k: f32 = if (elastic_lens) 0.36 else 0.22;
    const flex_strain = std.math.clamp(flex_axis * flex_k, -0.05, if (elastic_lens) @as(f32, 0.11) else 0.06);
    // Volume-conserving Dinggao fluid deformation (`motion-segmented-capsule`):
    // elongates along travel while gently compressing inward perpendicular to travel.
    const stretch_k: f32 = if (elastic_lens) 0.18 else 0.11;
    const max_stretch: f32 = if (elastic_lens) 0.18 else 0.11;
    const stretch = size * std.math.clamp(stretch_k * vel_strain + flex_strain, -0.04, max_stretch);
    const perp_sq: f32 = if (elastic_lens) @max(o.squeeze, 0.05) else @min(o.squeeze, 0.032);
    const min_narrow: f32 = if (elastic_lens) 0.94 else 0.972;
    const narrow = std.math.clamp(1 - perp_sq * vel_strain - @max(0, flex_strain) * 0.28, min_narrow, 1.0);
    const w = @max(1, if (o.horizontal) shape.w + stretch else shape.w * narrow);
    const h = @max(1, if (o.horizontal) shape.h * narrow else shape.h + stretch);
    const drift = std.math.clamp(-speed * (if (elastic_lens) @as(f32, 0.003) else 0.002), -2.5, 2.5);
    const dx_drift = if (o.horizontal and spatial) drift else 0;
    const dy_drift = if (!o.horizontal and spatial) drift else 0;
    return .{
        .bounds = if (!spatial and !flex_active) target else rect(shape.x + (shape.w - w) / 2 + dx_drift, shape.y + (shape.h - h) / 2 + dy_drift, w, h),
        .lift = std.math.clamp(a.rise, 0, 1.08),
        .clear = std.math.clamp(a.clear, 0, 1),
        .lean = std.math.clamp(speed / 480, -1, 1),
        .sheen = std.math.clamp(speed / 340, -1, 1),
        .zoom = if (o.bar) 1.13 else 1.07,
        .lens_optics = is_lens,
        .travel_glass = true,
        .glow = glow_sample,
    };
}

pub const Group = struct {
    index: usize,
    changed: bool,
    activated: bool,
    lens: Pose,
    pull: Point = .{},
    bar_sx: f32 = 1,
    bar_sy: f32 = 1,

    /// The surrounding bar swells gently when pressed and stretches along drag
    /// rubber-band (`weigh(w, h)` in `glass-tab-bar-motion.ts`), keeping physical
    /// hit targets and focus rings fixed in the original layout.
    pub fn paintTrack(g: Group, c: *C, r: Rect, radius: f32) !void {
        const amount = @max(g.lens.lift, g.lens.clear);
        const swell_x = @min(4, r.w * 0.025) * amount + (g.bar_sx - 1) * r.w * 0.5;
        const swell_y = @min(2.5, r.h * 0.05) * amount + (g.bar_sy - 1) * r.h * 0.5;
        const bar_r = rect(r.x + g.pull.x - swell_x, r.y + g.pull.y - swell_y, r.w + 2 * swell_x, r.h + 2 * swell_y);
        try track(c, bar_r, radius + @max(0, swell_y));
    }
};

pub const Options = struct {
    vertical: bool = false,
    /// Page tabs preview while dragging, then land on the committed page immediately.
    snap_on_change: bool = false,
    bar: bool = false,
    ids: ?[]const u64 = null,
    hits: ?[]ctx.Interaction = null,

    fn key(o: Options, id: u64, i: usize) u64 {
        return if (o.ids) |ids| ids[i] else child(id, i);
    }
};

fn nearest(tiles: []const Rect, point: Point) usize {
    var best: f32 = std.math.inf(f32);
    var index: usize = 0;
    for (tiles, 0..) |tile, i| {
        const x = point.x - std.math.clamp(point.x, tile.x, tile.right());
        const y = point.y - std.math.clamp(point.y, tile.y, tile.bottom());
        const score = x * x + y * y;
        if (score < best) {
            index = i;
            best = score;
        }
    }
    return index;
}

/// One capture for each option. Preview follows the pointer, but the data
/// changes exactly once, on release. Holding an unselected segment buds a clear
/// glass lens right under the pointer (`HOLD = 100ms`); dragging pulls the bar
/// through a rubber band and releases with gel bounce.
pub fn choose(c: *C, id: u64, tiles: []const Rect, active: usize, o: Options) !Group {
    if (tiles.len == 0) return .{ .index = active, .changed = false, .activated = false, .lens = .{ .bounds = .{} } };
    const last = tiles.len - 1;
    var next = @min(active, last);
    var pressed: ?usize = null;
    var activated = false;
    var bounds = tiles[0];
    for (tiles, 0..) |tile, i| {
        const hit = try c.control(o.key(id, i), tile, true);
        if (o.hits) |hits| hits[i] = hit;
        if (hit.pressed) pressed = i;
        bounds = bounds.united(tile);
    }
    const capture = try c.memory(child(id, 0x11f7));
    for (c.events.items) |ev| {
        const src = ev.target orelse continue;
        for (0..tiles.len) |i| {
            if (src != o.key(id, i)) continue;
            switch (ev.input) {
                .down => |p| {
                    capture.scroll_x = p.x;
                    capture.scalar = p.y;
                    capture.stamp = c.now;
                    capture.flag = false;
                },
                .move => |p| if (ev.dragging and @max(@abs(p.x - capture.scroll_x), @abs(p.y - capture.scalar)) > 3) {
                    capture.flag = true;
                },
                .up => |p| {
                    if (capture.flag and bounds.outset(.symmetric(if (o.vertical) 18 else 40, if (o.vertical) 40 else 18)).contains(p)) {
                        next = nearest(tiles, p);
                        _ = c.layout.setFocus(o.key(id, next));
                        activated = true;
                    } else if (ev.clicked) {
                        next = i;
                        activated = true;
                    }
                    capture.flag = false;
                },
                .blur => capture.flag = false,
                .key => |k| {
                    const forward = if (o.vertical) ctx.Key.down else ctx.Key.right;
                    const back = if (o.vertical) ctx.Key.up else ctx.Key.left;
                    if (k.code == forward) next = (i + 1) % tiles.len else if (k.code == back) next = (i + last) % tiles.len else switch (k.code) {
                        .home => next = 0,
                        .end => next = last,
                        .enter, .space => next = i,
                        else => break,
                    }
                    activated = true;
                    _ = c.layout.setFocus(o.key(id, next));
                },
                else => {},
            }
            break;
        }
    }

    var dest = next;
    const dragging = pressed != null and capture.flag;
    // Hold-to-bud-apart on an unselected segment (`GlassLens`: HOLD = 100ms).
    var budding = false;
    var bud_idx: usize = next;
    if (pressed) |i| {
        if (dragging) {
            dest = nearest(tiles, c.pointer);
        } else if (i == next or o.bar) {
            dest = i;
        } else if (c.now - capture.stamp >= 0.1) {
            budding = true;
            bud_idx = i;
        } else {
            c.scheduleRefresh(0.1 - (c.now - capture.stamp));
        }
    } else capture.flag = false;

    const tab_fx_key = child(id, 0x7ab0);
    var bud_amount: f32 = 0;
    var bud_tile: ?Rect = null;
    var rest_alpha: f32 = 1;
    var pull = Point{};
    var bar_sx: f32 = 1;
    var bar_sy: f32 = 1;

    const snap = o.snap_on_change and next != active;
    if (snap or c.instant_transition) c.removeFx(tab_fx_key);
    const want_tab_fx = !snap and !c.instant_transition and !c.scheduler.reduce_motion and !c.paused() and
        (budding or (o.bar and (pressed != null or dragging)) or c.fxGet(tab_fx_key) != null);
    if (want_tab_fx) {
        const slot = try c.fx(tab_fx_key, .{ .tab = .{} });
        const fdt = slot.stepDelta(c.now, false);
        const tf = &slot.payload.tab;
        if (budding) {
            tf.bud_index = @min(bud_idx, last);
            tf.bud_active = true;
        } else if (tf.bud_active and (dragging or activated or pressed == null)) {
            tf.bud_active = false;
        }
        const bud_target: f32 = if (tf.bud_active) 1 else 0;
        const bud_moving = tf.bud.step(bud_target, press, fdt, 0.012);
        if (!tf.bud_active and tf.bud.x < 0.01) tf.bud.snap(0);
        const fade_target: f32 = if (tf.bud_active) 0 else 1;
        const fade_step: f32 = @floatCast(@min(1.0, fdt / 0.14));
        if (tf.highlight_fade != fade_target) {
            if (fade_target < tf.highlight_fade) tf.highlight_fade = @max(0, tf.highlight_fade - fade_step) else tf.highlight_fade = @min(1, tf.highlight_fade + fade_step);
        }
        bud_amount = std.math.clamp(tf.bud.x, 0, 1.12);
        if (bud_amount > 0.01) bud_tile = tiles[@min(tf.bud_index, last)];
        rest_alpha = tf.highlight_fade;

        var bar_moving = false;
        if (o.bar) {
            const long_side = @max(bounds.w, bounds.h);
            const limit_x = @min(@as(f32, 8), 2.5 + 0.02 * long_side);
            const limit_y = @min(@as(f32, 4), 1.5 + 0.015 * bounds.h);
            const raw_dx = if (dragging) c.pointer.x - capture.scroll_x else 0;
            const raw_dy = if (dragging) c.pointer.y - capture.scalar else 0;
            const tx = rubberBand(raw_dx, limit_x, 0.55);
            const ty = rubberBand(raw_dy, limit_y, 0.55);
            const pull_law = if (dragging) bar_size else pull_release;
            const px_act = tf.bar_pull_x.step(tx, pull_law, fdt, 0.08);
            const py_act = tf.bar_pull_y.step(ty, pull_law, fdt, 0.08);
            const swell_act = tf.bar_swell.step(if (pressed != null) 1 else 0, bar_size, fdt, 0.015);
            bar_moving = px_act or py_act or swell_act;
            pull = .{ .x = tf.bar_pull_x.x, .y = tf.bar_pull_y.x };
            const grow = 1 + @min(@as(f32, 0.03), 4.0 / @max(bounds.w, 1)) * std.math.clamp(tf.bar_swell.x, 0, 1);
            const strain = std.math.clamp(@abs(pull.x) / @max(bounds.w, 1) * 0.45, 0, 0.04);
            bar_sx = grow + strain;
            bar_sy = @max(0.94, grow - strain * 0.65);
        }
        const fade_moving = tf.highlight_fade != fade_target;
        const tab_fx_active = bud_moving or bar_moving or fade_moving;
        slot.active = tab_fx_active;
        if (tab_fx_active) {
            c.animateVelocity(220);
        } else if (!tf.bud_active and tf.bud.x == 0 and tf.highlight_fade == 1 and
            tf.bar_pull_x.x == 0 and tf.bar_pull_y.x == 0 and tf.bar_swell.x == 0)
        {
            c.removeFx(tab_fx_key);
        }
    }

    var goal = tiles[dest];
    if (dragging) {
        const start = tiles[pressed.?];
        if (o.vertical) {
            goal.y = std.math.clamp(start.y + (start.h - goal.h) / 2 + c.pointer.y - capture.scalar, bounds.y, @max(bounds.y, bounds.bottom() - goal.h));
        } else {
            goal.x = std.math.clamp(start.x + (start.w - goal.w) / 2 + c.pointer.x - capture.scroll_x, bounds.x, @max(bounds.x, bounds.right() - goal.w));
        }
    }
    goal.x -= bounds.x;
    goal.y -= bounds.y;
    var lens = try travel(c, child(id, 0x1e45), dest, goal, .{
        .horizontal = !o.vertical,
        .snap = snap,
        .keyboard = c.focus_visible,
        .held = pressed != null and (dragging or (!budding and dest == pressed.?)),
        .dragging = dragging,
        .bar = o.bar,
    });
    lens.bounds.x += bounds.x + pull.x;
    lens.bounds.y += bounds.y + pull.y;
    lens.lens_optics = o.bar or dragging or (pressed != null and !budding);
    lens.track_bounds = bounds.outset(.all(2.5));
    lens.track_radius = if (o.vertical) 12 else (bounds.h + 5) / 2;
    lens.bud_bounds = bud_tile;
    lens.bud_amount = bud_amount;
    lens.rest_alpha = rest_alpha;
    return .{
        .index = next,
        .changed = next != active,
        .activated = activated,
        .lens = lens,
        .pull = pull,
        .bar_sx = bar_sx,
        .bar_sy = bar_sy,
    };
}

pub fn track(c: *C, area: Rect, radius: f32) !void {
    try glass.paintTabTrack(c, area, radius);
}

pub const ScrubItem = struct {
    id: u64,
    key: u64,
    index: usize,
    doc_y: f32,
    h: f32,
};

pub const ScrubSpec = struct {
    viewport: Rect,
    scroll_y: f32 = 0,
    max_scroll: f32 = 0,
    active_index: ?usize = null,
    allow_edge_scroll: bool = true,
    snap_on_release: bool = false,
    pad_x: f32 = 48,
    pad_y: f32 = 48,
};

pub const ScrubState = struct {
    /// True while pressing the active row OR dragging (> 3 DIP) from any selectable row.
    held: bool = false,
    /// True while dragging (> 3 DIP): lens follows pointer smoothly across rows without premature commits.
    dragging: bool = false,
    /// True on the release frame of a drag gesture (commit or cancel) so row `hit.clicked` is suppressed.
    consumed_click: bool = false,
    /// Row index to commit once on pointer release inside tolerance.
    commit_index: ?usize = null,
    /// Live preview row index nearest the pointer while held/dragging.
    preview_index: ?usize = null,
    /// Document-space target top Y for the dragged crystal lens.
    drag_doc_y: ?f32 = null,
    /// Target pill height matching the hovered row while dragging.
    drag_h: f32 = 0,
    /// Smooth edge auto-scroll delta (logical DIPs) when dragging near the top/bottom of a scrollable list.
    auto_scroll_dy: f32 = 0,
    /// Hold-to-bud on an unselected row (`HOLD = 100ms` without moving > 3 DIP yet).
    bud_index: ?usize = null,
    bud_doc_y: f32 = 0,
    bud_h: f32 = 0,
    bud_amount: f32 = 0,
    rest_alpha: f32 = 1,

    pub fn active(s: ScrubState) bool {
        return s.held or s.dragging or s.bud_amount > 0.01;
    }
};

fn nearestScrubItem(items: []const ScrubItem, doc_y: f32) ScrubItem {
    var best = items[0];
    var best_edge: f32 = std.math.inf(f32);
    var best_center: f32 = std.math.inf(f32);
    for (items) |item| {
        const clamped = std.math.clamp(doc_y, item.doc_y, item.doc_y + item.h);
        const edge = @abs(doc_y - clamped);
        const center = @abs(doc_y - (item.doc_y + item.h * 0.5));
        if (edge < best_edge - 0.001 or (@abs(edge - best_edge) <= 0.001 and center < best_center)) {
            best = item;
            best_edge = edge;
            best_center = center;
        }
    }
    return best;
}

pub fn scrubActive(c: *C, id: u64) bool {
    if (c.state.getPtr(child(id, 0x5c2b))) |m| {
        if (m.scrub_id != 0 or m.flag) return true;
    }
    return c.fxGet(child(id, 0x5c7a)) != null;
}

/// Press-and-hold + vertical drag scrubbing for scrollable/virtualized Liquid Glass
/// selection lists (sidebar thread list, CLI tabs, Settings rail, provider rails, file lists).
/// - Holding the active row lifts the crystal lens immediately (`0 ms`).
/// - Dragging (> 3 DIP) from any selectable row glides the crystal-transparent refracting
///   lens smoothly with the pointer, supports gentle edge auto-scroll, previews without
///   premature switching, and commits once on release inside tolerance (or springs back on cancel).
/// - Holding an unselected row >= 100 ms without dragging buds a crystal droplet under it.
/// - Zero allocations, zero overhead when idle (`0 FPS` at rest), respects `ReduceMotion`.
pub fn scrubList(c: *C, id: u64, items: []const ScrubItem, spec: ScrubSpec) !ScrubState {
    const cap_id = child(id, 0x5c2b);
    const fx_key = child(id, 0x5c7a);
    var out = ScrubState{};
    if (items.len == 0) {
        if (c.state.getPtr(cap_id)) |m| {
            m.flag = false;
            m.scrub_id = 0;
        }
        if (c.fxGet(fx_key) != null) c.removeFx(fx_key);
        return out;
    }

    const existing = c.state.getPtr(cap_id);
    const had_state = existing != null and (existing.?.scrub_id != 0 or existing.?.flag);
    const had_fx = c.fxGet(fx_key) != null;
    var relevant_event = false;
    for (c.events.items) |ev| {
        switch (ev.input) {
            .down, .move, .up, .blur => {
                relevant_event = true;
                break;
            },
            else => {},
        }
    }
    if (!had_state and !had_fx and c.pressed == null and !relevant_event) return out;

    const capture = try c.memory(cap_id);
    for (c.events.items) |ev| {
        switch (ev.input) {
            .down => |p| {
                const src = ev.target orelse continue;
                for (items) |item| {
                    if (item.id != src) continue;
                    capture.scrub_id = item.id;
                    capture.scroll_x = p.x;
                    capture.scalar = p.y;
                    capture.stamp = c.now;
                    capture.flag = false;
                    const row_screen_y = spec.viewport.y + item.doc_y - spec.scroll_y;
                    capture.scrub_grab_y = std.math.clamp(p.y - row_screen_y, 0, @max(1, item.h));
                    break;
                }
            },
            .move => |p| {
                if (capture.scrub_id != 0 and ev.target == capture.scrub_id and ev.dragging) {
                    if (@max(@abs(p.x - capture.scroll_x), @abs(p.y - capture.scalar)) > 3) {
                        capture.flag = true;
                    }
                }
            },
            .up => |p| {
                if (capture.scrub_id != 0 and ev.target == capture.scrub_id) {
                    if (capture.flag) {
                        out.consumed_click = true;
                        if (spec.viewport.outset(.symmetric(spec.pad_x, spec.pad_y)).contains(p)) {
                            const doc_y = (p.y - spec.viewport.y) + spec.scroll_y;
                            const best = nearestScrubItem(items, doc_y);
                            out.commit_index = best.index;
                            _ = c.layout.setFocus(best.id);
                        }
                    }
                    capture.flag = false;
                    capture.scrub_id = 0;
                }
            },
            .blur => {
                if (capture.scrub_id != 0 and (ev.target == null or ev.target == capture.scrub_id)) {
                    capture.flag = false;
                    capture.scrub_id = 0;
                }
            },
            else => {},
        }
    }
    if (capture.scrub_id != 0 and c.pressed != capture.scrub_id) {
        capture.flag = false;
        capture.scrub_id = 0;
    }

    var budding = false;
    var bud_row: ?ScrubItem = null;
    if (capture.scrub_id != 0 and c.pressed == capture.scrub_id) {
        var pressed_item: ?ScrubItem = null;
        for (items) |item| {
            if (item.id == capture.scrub_id) {
                pressed_item = item;
                break;
            }
        }
        if (pressed_item) |pi| {
            if (capture.flag) {
                out.dragging = true;
                out.held = true;
                if (spec.allow_edge_scroll and spec.max_scroll > 0.5 and !c.scheduler.reduce_motion) {
                    const edge = @min(@as(f32, 28.0), spec.viewport.h * 0.18);
                    const in_x = c.pointer.x >= spec.viewport.x - spec.pad_x and c.pointer.x <= spec.viewport.right() + spec.pad_x;
                    if (in_x and edge > 2) {
                        const dt_s: f32 = @floatCast(@min(@max(c.dt, 0.008), 0.05));
                        if (c.pointer.y < spec.viewport.y + edge and spec.scroll_y > 0.5) {
                            const k = std.math.clamp((spec.viewport.y + edge - c.pointer.y) / edge, 0, 1.5);
                            out.auto_scroll_dy = -k * k * 240.0 * dt_s;
                            c.animateScroll();
                        } else if (c.pointer.y > spec.viewport.bottom() - edge and spec.scroll_y < spec.max_scroll - 0.5) {
                            const k = std.math.clamp((c.pointer.y - (spec.viewport.bottom() - edge)) / edge, 0, 1.5);
                            out.auto_scroll_dy = k * k * 240.0 * dt_s;
                            c.animateScroll();
                        }
                    }
                }
                const eff_scroll = std.math.clamp(spec.scroll_y + out.auto_scroll_dy, 0, @max(0, spec.max_scroll));
                const ptr_doc_y = (c.pointer.y - spec.viewport.y) + eff_scroll;
                const target_item = nearestScrubItem(items, ptr_doc_y);
                out.preview_index = target_item.index;
                out.drag_h = target_item.h;
                var min_y = items[0].doc_y;
                var max_bot = items[0].doc_y + items[0].h;
                for (items[1..]) |it| {
                    min_y = @min(min_y, it.doc_y);
                    max_bot = @max(max_bot, it.doc_y + it.h);
                }
                out.drag_doc_y = std.math.clamp(ptr_doc_y - capture.scrub_grab_y, min_y, @max(min_y, max_bot - target_item.h));
            } else if (spec.active_index != null and pi.index == spec.active_index.?) {
                out.held = true;
                out.preview_index = pi.index;
            } else if (c.now - capture.stamp >= 0.1) {
                budding = true;
                bud_row = pi;
            } else {
                c.scheduleRefresh(0.1 - (c.now - capture.stamp));
            }
        } else {
            capture.flag = false;
            capture.scrub_id = 0;
        }
    }

    // A committed page selection must not inherit a fading hold preview.
    if (spec.snap_on_release and capture.scrub_id == 0) {
        if (had_fx) c.removeFx(fx_key);
        return out;
    }
    const want_fx = !c.scheduler.reduce_motion and !c.paused() and (budding or c.fxGet(fx_key) != null);
    if (want_fx) {
        const slot = try c.fx(fx_key, .{ .tab = .{} });
        const fdt = slot.stepDelta(c.now, false);
        const tf = &slot.payload.tab;
        if (budding) {
            tf.bud_index = bud_row.?.index;
            tf.bud_active = true;
        } else if (tf.bud_active and (out.dragging or out.consumed_click or capture.scrub_id == 0)) {
            tf.bud_active = false;
        }
        const bud_target: f32 = if (tf.bud_active) 1 else 0;
        const bud_moving = tf.bud.step(bud_target, press, fdt, 0.012);
        if (!tf.bud_active and tf.bud.x < 0.01) tf.bud.snap(0);
        const fade_target: f32 = if (tf.bud_active) 0 else 1;
        const fade_step: f32 = @floatCast(@min(1.0, fdt / 0.14));
        if (tf.highlight_fade != fade_target) {
            if (fade_target < tf.highlight_fade) tf.highlight_fade = @max(0, tf.highlight_fade - fade_step) else tf.highlight_fade = @min(1, tf.highlight_fade + fade_step);
        }
        out.bud_amount = std.math.clamp(tf.bud.x, 0, 1.12);
        out.rest_alpha = tf.highlight_fade;
        if (out.bud_amount > 0.01) {
            for (items) |it| {
                if (it.index == tf.bud_index) {
                    out.bud_index = it.index;
                    out.bud_doc_y = it.doc_y;
                    out.bud_h = it.h;
                    break;
                }
            }
        }
        const fx_active = bud_moving or tf.highlight_fade != fade_target;
        slot.active = fx_active;
        if (fx_active) {
            c.animateVelocity(220);
        } else if (!tf.bud_active and tf.bud.x == 0 and tf.highlight_fade == 1) {
            c.removeFx(fx_key);
        }
    }
    return out;
}

/// Virtualized lists can blit again as soon as their selection comes to rest.
pub fn inFlight(c: *C, id: u64) bool {
    const mem = c.state.getPtr(id) orelse return false;
    if (mem.seen != c.serial) return false;
    const a = mem.rect_anim orelse return false;
    return a.initialized and (a.rise != 0 or a.rise_v != 0 or a.clear != 0 or a.clear_v != 0 or
        a.flex_x != 0 or a.flex_vx != 0 or a.flex_y != 0 or a.flex_vy != 0 or
        !std.meta.eql(a.from, a.to) or !std.meta.eql(a.velocity, Rect{}));
}

/// A lone mode button (there is no neighbouring slot to travel from).
pub fn latch(c: *C, id: u64, area: Rect, radius: f32, selected: bool, hit: ctx.Interaction) !void {
    const u = try selectedAmount(c, id, selected);
    if (hit.hovered and u < 0.95) try c.box(area, radius, glass.glassHoverBg(c.palette));
    if (u > 0.005) {
        const t = if (c.scheduler.reduce_motion) 0 else 4 * u * (1 - u);
        const pose = Pose{ .bounds = area, .lift = t, .clear = t, .lean = u * 2 - 1 };
        try pose.paint(c, area, radius, u);
    }
    if (hit.focused and c.focus_visible) try c.border(area, radius, @splat(0), c.palette.focus, 1 / c.scale);
}

/// Inactive toolbar icons have no state allocation. A first activation starts
/// from zero if the preceding frame registered the control unselected.
pub fn selectedAmount(c: *C, id: u64, selected: bool) !f32 {
    const k = child(id, 0x1a7c);
    if (!c.state.contains(k)) {
        const touched = c.pressed == id or (for (c.events.items) |event| {
            if (event.target == id and (event.clicked or event.input == .key)) break true;
        } else false);
        if (touched) (try c.memory(k)).spring = .init(0) else if (!selected) return 0;
    }
    return std.math.clamp(try toggle.value(c, k, if (selected) 1 else 0), 0, 1);
}

/// Surface press light helper for cards, menus, popovers, dialogs, and inputs (`LIGHT` + optional soft `GLOW.select`).
pub fn surfaceLight(c: *C, id: u64, r: Rect, trigger: bool, held: bool, at: Point, with_select_glow: bool) !LightSample {
    const key = child(id, 0x1164);
    if (!trigger and !held and c.fxGet(key) == null) return .{};
    const slot = try c.fx(key, .{ .light = .{} });
    const dt = slot.stepDelta(c.now, trigger);
    if (trigger) slot.payload.light.triggerPress(r, at, c.now, with_select_glow, with_select_glow);
    const active = slot.payload.light.step(held, c.now, dt, c.scheduler.reduce_motion);
    slot.active = active;
    const s = slot.payload.light.sample(r, c.palette.dark);
    if (active) c.animateVelocity(160) else if (!held and slot.payload.light.isIdle()) c.removeFx(key);
    return s;
}

/// Apple-feel spring icon morph (`Copy -> Copied ✓` / `Action -> Done ✓`):
/// smoothly cross-scales `idle_icon` into `active_icon` on `SPRINGS.press` (`ω=16, ζ=0.60`)
/// with a soft expanding luminous halo pulse on activation, retiring immediately at rest (0 FPS).
pub fn iconMorph(
    c: *C,
    id: u64,
    r: Rect,
    idle_icon: @import("rich").icons.IconId,
    active_icon: @import("rich").icons.IconId,
    active: bool,
    idle_ink: ctx.Color,
    active_ink: ctx.Color,
    opacity: f32,
) !void {
    const op = std.math.clamp(opacity, 0, 1);
    if (op <= 0.005 or r.isEmpty()) return;
    const key = child(id, 0x1c04);
    var p: f32 = if (active) 1 else 0;
    var pulse: f32 = 0;
    const rm = c.scheduler.reduce_motion or c.instant_transition;
    if (!rm and (active or c.fxGet(key) != null)) {
        const slot = try c.fx(key, .{ .icon_morph = .{} });
        const im = &slot.payload.icon_morph;
        const flipped = im.was_active != active;
        const dt = slot.stepDelta(c.now, flipped);
        if (active and !im.was_active) im.pulse = 0.001;
        im.was_active = active;
        const moving = im.morph.step(if (active) 1 else 0, press, dt, 0.008);
        if (!active and im.morph.x < 0.01 and @abs(im.morph.v) < 0.05) im.morph.snap(0);
        if (active and @abs(im.morph.x - 1) < 0.008 and @abs(im.morph.v) < 0.05) im.morph.snap(1);
        var pulse_moving = false;
        if (im.pulse > 0) {
            im.pulse += @as(f32, @floatCast(dt / 0.34));
            if (im.pulse >= 1) {
                im.pulse = 0;
            } else {
                pulse = im.pulse;
                pulse_moving = true;
            }
        }
        const any_act = moving or pulse_moving;
        slot.active = any_act;
        if (any_act) {
            c.animateVelocity(180);
        } else if (!active and im.morph.x == 0 and im.pulse == 0) {
            c.removeFx(key);
        }
        p = std.math.clamp(im.morph.x, 0, 1.15);
    } else if (!active) {
        c.removeFx(key);
    }

    const cx = (r.x + r.w * 0.5) * c.scale;
    const cy = (r.y + r.h * 0.5) * c.scale;
    // Soft expanding AirDrop-style confirmation halo when activating.
    if (pulse > 0.005 and pulse < 0.995 and !rm) {
        const ease = 1 - (1 - pulse) * (1 - pulse);
        const halo_a = (1 - ease) * (1 - ease) * 0.28 * op;
        if (halo_a > 0.003) {
            const side = @max(r.w, r.h) * (1.05 + 0.95 * ease);
            const hr = rect(r.x + (r.w - side) * 0.5, r.y + (r.h - side) * 0.5, side, side);
            try c.border(hr, side * 0.5, ctx.theme.withAlpha(active_ink, halo_a * 0.45), ctx.theme.withAlpha(active_ink, halo_a), 1.25 / c.scale);
        }
    }

    const vis = std.math.clamp(p, 0, 1);
    if (vis < 0.995) {
        const a0 = (1 - vis) * op;
        const sc0 = 0.55 + 0.45 * (1 - vis);
        const first = c.scene.items.items.len;
        const clip = c.scene.clips.items.len;
        try c.icon(idle_icon, r, ctx.theme.withAlpha(idle_ink, idle_ink[3] * a0));
        if (sc0 < 0.999) c.scene.applyPoseAndOpacity(first, clip, 0, 0, sc0, sc0, cx, cy, 1);
    }
    if (vis > 0.005) {
        const a1 = vis * op;
        const sc1 = 0.48 + 0.52 * p; // naturally overshoots slightly past 1.0 on spring!
        const first = c.scene.items.items.len;
        const clip = c.scene.clips.items.len;
        try c.icon(active_icon, r, ctx.theme.withAlpha(active_ink, active_ink[3] * a1));
        if (@abs(sc1 - 1) > 0.002) c.scene.applyPoseAndOpacity(first, clip, 0, 0, sc1, sc1, cx, cy, 1);
    }
}

const Sample = struct {
    selection: usize = 0,
    commits: usize = 0,
    vertical: bool = false,
    bar: bool = true,
    lens: Pose = .{ .bounds = .{} },
    const TestClient = @import("tester.zig").Tester;
    const horizontal_tiles = [_]Rect{ rect(10, 16, 56, 24), rect(69, 16, 98, 24), rect(170, 16, 70, 24) };
    const vertical_tiles = [_]Rect{ rect(10, 16, 106, 24), rect(10, 46, 106, 24), rect(10, 76, 106, 24) };

    fn draw(c: *C, _: Rect) !void {
        const self: *Sample = @ptrCast(@alignCast(c.user_data.?));
        const tiles = if (self.vertical) vertical_tiles else horizontal_tiles;
        const result = try choose(c, 76, &tiles, self.selection, .{ .bar = self.bar, .vertical = self.vertical });
        if (result.changed) self.commits += 1;
        self.selection = result.index;
        self.lens = result.lens;
        try result.paintTrack(c, tiles[0].united(tiles[2]).outset(.all(3)), 12);
        try result.lens.paint(c, result.lens.bounds, 12, 1);
    }
};

test "segmented drag crosses unequal slots, commits once, cancels outside and sleeps" {
    const t = std.testing;
    const view = try Sample.TestClient.init(t.allocator, 320, 145, false);
    defer view.deinit();
    var sample = Sample{};
    view.setView(Sample.draw, &sample);
    try view.frame();
    try view.mouseDown(26, 25);
    try view.advance(16);
    try view.moveMouse(182, 25);
    for (0..8) |_| try view.advance(16);
    try t.expect(sample.lens.lift > 0.5 and sample.lens.bounds.x > 100);
    try t.expectEqual(0, sample.commits);
    try t.expectEqual(child(76, 0), view.hitIdAt(26, 25).?);
    try view.mouseUp(182, 25);
    try view.advance(16);
    try t.expectEqual(2, sample.selection);
    try t.expectEqual(1, sample.commits);
    try view.mouseDown(205, 25);
    try view.moveMouse(34, 25);
    try view.advance(16);
    try view.mouseUp(34, 115);
    for (0..80) |_| try view.advance(16);
    try t.expectEqual(1, sample.commits);
    try t.expectEqual(Sample.horizontal_tiles[2], sample.lens.bounds);
    try t.expectEqual(0, sample.lens.lift);
    try t.expectEqual(0, view.ctx.animationRate());
    try t.expectEqual(0, view.ctx.next_wake_at);
}

test "vertical tab bar supports keyboard and reduced motion with no late selection" {
    const t = std.testing;
    const view = try Sample.TestClient.init(t.allocator, 320, 145, false);
    defer view.deinit();
    var sample = Sample{ .vertical = true };
    view.setView(Sample.draw, &sample);
    try view.frame();
    try view.click(24, 27);
    try view.advance(16);
    try view.keyDown(.down, .{});
    try view.advance(16);
    try t.expectEqual(1, sample.selection);
    try view.advance(65);
    try t.expect(sample.lens.bounds.y > 16 and sample.lens.bounds.y < 46);
    view.ctx.scheduler.reduce_motion = true;
    try view.keyDown(.end, .{});
    try view.advance(16);
    try t.expectEqual(2, sample.selection);
    try t.expectEqual(Sample.vertical_tiles[2], sample.lens.bounds);
    try t.expectEqual(0, sample.lens.lift);
    try view.keyDown(.home, .{});
    try view.advance(16);
    try t.expectEqual(0, sample.selection);
    try t.expectEqual(0, view.ctx.animationRate());
}

test "a glass selection keeps its velocity across reversal and follows reflow without restarting" {
    const t = std.testing;
    const c = try C.init(t.allocator, null);
    defer c.deinit();
    try c.beginFrame(640, 240, 2, 1);
    const a = rect(2, 30, 84, 22);
    const b = rect(142, 30, 55, 22);
    _ = try travel(c, 24, 1, a, .{});
    _ = try travel(c, 24, 2, b, .{});
    c.now += 0.072;
    const before = try travel(c, 24, 2, b, .{});
    const reversed = try travel(c, 24, 1, a, .{});
    try t.expectEqual(before, reversed);
    try t.expect(before.lean > 0.1 and before.lift > 0.1);
    const translated = try travel(c, 24, 1, rect(2, 60, 84, 22), .{});
    try t.expectApproxEqAbs(before.bounds.y + 30, translated.bounds.y, 0.001);
    try t.expectEqual(before.lift, translated.lift);
    for (0..80) |_| {
        c.now += 0.016;
        _ = try travel(c, 24, 1, rect(2, 60, 84, 22), .{});
    }
    try t.expect(!inFlight(c, 24));
}

test "rubberBand approaches limit asymptotically and hold-to-bud grows under unselected segment" {
    const t = std.testing;
    try t.expectEqual(@as(f32, 0), rubberBand(0, 10, 0.55));
    const small = rubberBand(2, 10, 0.55);
    const huge = rubberBand(1000, 10, 0.55);
    try t.expect(small > 0.9 and small < 2.0);
    try t.expect(huge > 9.5 and huge < 10.0);
    try t.expectApproxEqAbs(-small, rubberBand(-2, 10, 0.55), 0.0001);

    const view = try Sample.TestClient.init(t.allocator, 320, 145, false);
    defer view.deinit();
    var sample = Sample{ .bar = false };
    view.setView(Sample.draw, &sample);
    try view.frame();
    // Press and hold an unselected option (> 100ms) -> buds a clear lens under option 2 while resting highlight fades.
    try view.mouseDown(200, 25);
    try view.advance(16);
    try t.expectEqual(@as(f32, 0), sample.lens.bud_amount);
    try view.advance(120);
    for (0..6) |_| try view.advance(16);
    try t.expect(sample.lens.bud_amount > 0.5);
    try t.expect(sample.lens.rest_alpha < 0.5);
    try view.mouseUp(200, 25);
    for (0..80) |_| try view.advance(16);
    try t.expectEqual(@as(usize, 2), sample.selection);
    try t.expectEqual(@as(f32, 0), sample.lens.bud_amount);
    try t.expectEqual(@as(u32, 0), view.ctx.animationRate());
}

test "iconMorph cross-scales with halo pulse and retires to 0 FPS" {
    const t = std.testing;
    const MorphSample = struct {
        active: bool = false,
        fn draw(c: *C, _: Rect) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            try iconMorph(c, 901, rect(20, 20, 14, 14), .copy, .check, self.active, c.palette.icon_muted, c.palette.accent, 1);
        }
    };
    const view = try Sample.TestClient.init(t.allocator, 120, 80, false);
    defer view.deinit();
    var s = MorphSample{};
    view.setView(MorphSample.draw, &s);
    try view.frame();
    try t.expectEqual(@as(u32, 0), view.ctx.animationRate());

    // Activate: morphs Copy -> Check with spring + expanding halo ring, then settles cleanly to 0 FPS.
    s.active = true;
    try view.advance(16);
    try t.expect(view.ctx.animationRate() > 0);
    for (0..80) |_| try view.advance(16);
    try t.expectEqual(@as(u32, 0), view.ctx.animationRate());

    // Deactivate: morphs back cleanly and retires its FxSlot to 0 FPS.
    s.active = false;
    try view.advance(16);
    try t.expect(view.ctx.animationRate() > 0);
    for (0..80) |_| try view.advance(16);
    try t.expectEqual(@as(u32, 0), view.ctx.animationRate());
    try t.expect(view.ctx.fxGet(child(901, 0x1c04)) == null);
}

test "list-row travel glides with crystal liquid glass optics without ballooning walls and retires at rest" {
    const t = std.testing;
    const c = try C.init(t.allocator, null);
    defer c.deinit();
    try c.beginFrame(320, 240, 2, 1.0);
    const r0 = rect(6, 10, 240, 32);
    const r1 = rect(6, 46, 240, 32);
    _ = try travel(c, 88, 1, r0, .{ .horizontal = false, .squeeze = 0.05 });
    _ = try travel(c, 88, 2, r1, .{ .horizontal = false, .squeeze = 0.05 });
    c.now += 0.048;
    const mid = try travel(c, 88, 2, r1, .{ .horizontal = false, .squeeze = 0.05 });
    try t.expect(!mid.lens_optics);
    try t.expect(mid.travel_glass);
    try t.expect(mid.bounds.h <= r1.h * 1.13);
    try t.expect(mid.bounds.w <= r1.w + 0.01);
    try mid.paint(c, mid.bounds, 8.5, 1);
    _ = try c.finishFrame(false);
    try t.expectEqual(@as(usize, 0), c.refraction.used);
    var crystal_lenses: usize = 0;
    for (c.scene.items.items) |it| {
        if (it.effect == 1 and it.blur == 0 and it.i.border[2] > 0.5 and it.i.border[3] > 0 and it.i.color[3] == 0) {
            crystal_lenses += 1;
        }
    }
    try t.expectEqual(@as(usize, 1), crystal_lenses);

    // Settled state emits zero backdrop glass lenses (0 FPS at rest).
    for (0..80) |_| {
        try c.beginFrame(320, 240, 2, c.now + 0.016);
        const settled = try travel(c, 88, 2, r1, .{ .horizontal = false, .squeeze = 0.05 });
        try settled.paint(c, settled.bounds, 8.5, 1);
        _ = try c.finishFrame(false);
    }
    var settled_lenses: usize = 0;
    for (c.scene.items.items) |it| {
        if (it.effect == 1) settled_lenses += 1;
    }
    try t.expectEqual(@as(usize, 0), settled_lenses);
}

test "scrubList press-hold lifts crystal droplet, drags to commit once, cancels outside, buds on hold, and settles to 0 FPS" {
    const t = std.testing;
    const ListSample = struct {
        active: usize = 0,
        commits: usize = 0,
        last_scrub: ScrubState = .{},
        last_pose: Pose = .{ .bounds = .{} },
        fn draw(c: *C, _: Rect) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            const view = rect(10, 20, 220, 180);
            var items: [4]ScrubItem = undefined;
            for (0..4) |i| {
                const y = @as(f32, @floatFromInt(i)) * 40;
                const row_id = child(991, i);
                items[i] = .{ .id = row_id, .key = row_id, .index = i, .doc_y = y, .h = 36 };
            }
            const scrub = try scrubList(c, 990, &items, .{
                .viewport = view,
                .active_index = self.active,
                .allow_edge_scroll = false,
            });
            self.last_scrub = scrub;
            if (scrub.commit_index) |ci| {
                self.active = ci;
                self.commits += 1;
            }
            const target = if (scrub.dragging)
                rect(0, scrub.drag_doc_y.?, view.w, scrub.drag_h)
            else
                rect(0, items[self.active].doc_y, view.w, items[self.active].h);
            const target_key = if (scrub.dragging)
                items[scrub.preview_index orelse self.active].key
            else
                items[self.active].key;
            var pose = try travel(c, 992, target_key, target, .{
                .horizontal = false,
                .squeeze = 0.05,
                .held = scrub.held,
                .dragging = scrub.dragging,
                .list_pill = true,
            });
            pose.rest_alpha = scrub.rest_alpha;
            if (scrub.bud_amount > 0.01 and scrub.bud_index != null and !scrub.dragging) {
                pose.bud_bounds = rect(view.x, view.y + scrub.bud_doc_y, view.w, scrub.bud_h);
                pose.bud_amount = scrub.bud_amount;
            }
            self.last_pose = pose;
            try pose.paint(c, rect(view.x + pose.bounds.x, view.y + pose.bounds.y, pose.bounds.w, pose.bounds.h), 8.5, 1);
            const lens_start = c.scene.items.items.len;
            for (items) |it| {
                const hit = try c.control(it.id, rect(view.x, view.y + it.doc_y, view.w, it.h), true);
                if (hit.clicked and !scrub.consumed_click) {
                    self.active = it.index;
                    self.commits += 1;
                }
            }
            _ = c.refraction.markInk(c.scene, lens_start);
        }
    };

    const view = try Sample.TestClient.init(t.allocator, 320, 240, false);
    defer view.deinit();
    var s = ListSample{};
    view.setView(ListSample.draw, &s);
    try view.frame();
    try t.expectEqual(@as(u32, 0), view.ctx.animationRate());

    // 1. Press & hold on active row 0 -> immediately lifts crystal droplet (list_pill keeps lens_optics=false).
    try view.mouseDown(80, 38);
    try view.advance(16);
    try view.advance(32);
    try view.advance(32);
    try t.expect(s.last_scrub.held);
    try t.expect(!s.last_scrub.dragging);
    try t.expect(!s.last_pose.lens_optics);
    try t.expect(s.last_pose.lift > 0.15);

    // 2. Drag down to row 2 -> previews row 2 without premature commit, then commits once on release.
    try view.moveMouse(80, 118);
    try view.advance(16);
    try view.advance(32);
    try t.expect(s.last_scrub.dragging);
    try t.expectEqual(@as(?usize, 2), s.last_scrub.preview_index);
    try t.expectEqual(@as(usize, 0), s.active);
    try t.expectEqual(@as(usize, 0), s.commits);

    try view.mouseUp(80, 118);
    try view.advance(16);
    try t.expectEqual(@as(usize, 2), s.active);
    try t.expectEqual(@as(usize, 1), s.commits);
    for (0..80) |_| try view.advance(16);
    try t.expectEqual(@as(u32, 0), view.ctx.animationRate());

    // 3. Drag far outside release tolerance -> cancels cleanly without switching active row.
    try view.mouseDown(80, 118);
    try view.advance(16);
    try view.moveMouse(300, 38);
    try view.advance(16);
    try t.expect(s.last_scrub.dragging);
    try view.mouseUp(300, 38);
    try view.advance(16);
    try t.expectEqual(@as(usize, 2), s.active);
    try t.expectEqual(@as(usize, 1), s.commits);
    for (0..80) |_| try view.advance(16);
    try t.expectEqual(@as(u32, 0), view.ctx.animationRate());

    // 4. Hold unselected row 0 >= 100ms -> buds a crystal droplet under row 0, then settles cleanly to 0 FPS.
    try view.mouseDown(80, 38);
    try view.advance(16);
    try t.expectEqual(@as(f32, 0), s.last_scrub.bud_amount);
    try view.advance(120);
    for (0..6) |_| try view.advance(16);
    try t.expectEqual(@as(?usize, 0), s.last_scrub.bud_index);
    try t.expect(s.last_scrub.bud_amount > 0.4);
    try view.mouseUp(80, 38);
    for (0..80) |_| try view.advance(16);
    try t.expectEqual(@as(usize, 0), s.active);
    try t.expectEqual(@as(f32, 0), s.last_scrub.bud_amount);
    try t.expectEqual(@as(u32, 0), view.ctx.animationRate());
}
