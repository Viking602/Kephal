const std = @import("std");
const core = @import("core");
const w = @import("widgets.zig");
const liquid = @import("liquid.zig");
const C = w.UiContext;
const Rect = w.Rect;
const Point = @import("widget_context.zig").Point;
const glass = @import("glass.zig");
const theme = @import("theme.zig");
const rect = w.rect;
const num = @import("scene.zig").number;
pub const ModalMotion = enum { dialog, sheet, none };
pub const ModalOptions = struct {
    id: u64 = 0x4d4f44414c,
    open: ?*bool = null,
    content: ?w.View = null,
    radius: f32 = 18,
    dismiss_outside: bool = true,
    scrim_alpha: ?f32 = null,
    scrim_color: ?w.Color = null,
    motion: ModalMotion = .dialog,
    dialog_material: bool = false,
    shadow_y: ?f32 = null,
    shadow_blur: ?f32 = null,
};
pub const DismissResult = struct { dismissed: bool = false };
fn blocker(id: u64) u64 {
    return w.childId(id, std.math.maxInt(usize) - 1);
}
fn escape(c: *C, trap: u64) bool {
    if (c.layout.focus_trap != trap) return false;
    for (c.events.items) |e| if (e.input == .key and e.input.key.code == .escape) return true;
    return false;
}
fn outside(c: *C, trap: u64) bool {
    for (c.events.items) |e| if (e.target == trap and (e.input == .down or e.input == .context)) return true;
    return false;
}
pub fn glassModal(c: *C, viewport: Rect, r: Rect, o: ModalOptions) !DismissResult {
    const is_open = if (o.open) |open| open.* else true;
    const trap = blocker(o.id);
    var dismissed = false;
    if (is_open and (escape(c, trap) or (o.dismiss_outside and outside(c, trap)))) {
        if (o.open) |open| open.* = false;
        dismissed = true;
    }
    const want_open = is_open and !dismissed;
    const anim_id = w.childId(o.id, std.math.maxInt(usize) - 2);
    const mem = try c.memory(anim_id);
    if (!mem.flag and !want_open) {
        // Never opened yet or fully dismissed; do not mount or animate.
        return .{ .dismissed = dismissed };
    }
    const rm = c.scheduler.reduce_motion;
    const instant = c.instant_transition or o.motion == .none;
    const exit_curve = core.motion.cubicBezier(0.23, 1.0, 0.32, 1.0);
    if (mem.tween == null) {
        // Already-open initial mount (o.open == null or frame 1) starts settled at 1; interactive opens animate from 0.
        const start_v: f64 = if (instant or o.open == null or c.serial <= 1) 1 else 0;
        const enter_dur: f64 = if (start_v >= 1) 0 else if (rm) 0.15 else if (o.motion == .sheet) 0.18 else 0.20;
        const enter_ease: core.motion.Easing = if (rm or o.motion == .dialog) .easeOut else .softEase;
        mem.tween = core.motion.Tween.init(start_v, 1, enter_dur, enter_ease);
        mem.tween2 = core.motion.Tween.init(start_v, 1, if (start_v >= 1) 0 else if (rm) 0.15 else 0.20, .easeOut);
        const sheet_law = liquid.Response{ .omega = 24.0, .damping = 0.84 };
        mem.spring = if (o.motion == .dialog)
            liquid.press.motion(start_v, 0.004)
        else if (o.motion == .sheet)
            sheet_law.motion(start_v, 0.004)
        else
            null;
        if (mem.spring) |*sp| {
            sp.setTarget(1);
            if (start_v >= 1) sp.snap();
        }
        mem.flag = true;
    }
    const panel_tw = &mem.tween.?;
    const scrim_tw = &mem.tween2.?;
    const target: f64 = if (want_open) 1 else 0;
    if (panel_tw.to != target) {
        if (instant) {
            panel_tw.* = core.motion.Tween.init(target, target, 0, .linear);
            scrim_tw.* = core.motion.Tween.init(target, target, 0, .linear);
            if (mem.spring) |*sp| {
                sp.setTarget(target);
                sp.snap();
            }
        } else if (want_open) {
            // Exact `glass-dialog.tsx`: spring {ω:16, ζ:0.60} from 0.92 + 200ms ease-out opacity.
            const dur: f64 = if (rm) 0.15 else if (o.motion == .sheet) 0.18 else 0.20;
            panel_tw.retargetProportional(1, dur, 0.06, if (rm or o.motion == .dialog) .easeOut else .softEase);
            scrim_tw.retargetProportional(1, if (rm) 0.15 else 0.20, 0.05, .easeOut);
            if (o.motion == .dialog) {
                mem.spring = liquid.press.motion(panel_tw.value, 0.004);
                mem.spring.?.setTarget(1);
            } else if (o.motion == .sheet) {
                const sheet_law = liquid.Response{ .omega = 24.0, .damping = 0.84 };
                mem.spring = sheet_law.motion(panel_tw.value, 0.004);
                mem.spring.?.setTarget(1);
            }
        } else {
            // Exact `glass-dialog.tsx`: 150ms cubic-bezier(0.23, 1, 0.32, 1) sinking to 0.97 + opacity 0.
            const dur: f64 = if (rm) 0.15 else if (o.motion == .sheet) 0.13 else 0.15;
            panel_tw.retargetProportional(0, dur, 0.05, if (rm) .easeOut else if (o.motion == .sheet) .softEase else exit_curve);
            scrim_tw.retargetProportional(0, if (rm) 0.15 else 0.15, 0.05, .easeIn);
            if (mem.spring) |*sp| {
                sp.setTarget(0);
                sp.snap();
            }
        }
    }
    if (instant) {
        panel_tw.snap();
        scrim_tw.snap();
        if (mem.spring) |*sp| sp.snap();
    } else {
        _ = panel_tw.step(c.dt);
        _ = scrim_tw.step(c.dt);
        if ((o.motion == .dialog or o.motion == .sheet) and want_open and !rm) {
            if (mem.spring) |*sp| _ = sp.step(@min(c.dt, if (!sp.active) @as(f64, 1.0 / 60.0) else 0.1));
        }
    }
    const p: f32 = @floatCast(panel_tw.value);
    const sp: f32 = @floatCast(scrim_tw.value);
    const spring_val: f32 = if ((o.motion == .dialog or o.motion == .sheet) and want_open and !rm and mem.spring != null)
        @floatCast(std.math.clamp(mem.spring.?.value, 0, 1.15))
    else
        p;
    const spring_active = (o.motion == .dialog or o.motion == .sheet) and want_open and !rm and mem.spring != null and mem.spring.?.active;
    if (!want_open and p <= 0.002 and sp <= 0.002) {
        mem.flag = false;
        mem.tween = null;
        mem.tween2 = null;
        mem.spring = null;
        return .{ .dismissed = dismissed };
    }
    if (panel_tw.active or scrim_tw.active or spring_active) {
        // Animate on overlay motion layer so modal enter/exit never stalls under modal occlusion.
        c.active[1] = true;
    }

    const parent = c.layer;
    // Scrim layer (pure fade, never scaled)
    try c.pushOverlay(if (want_open) trap else null, want_open);
    defer c.popOverlay();
    c.layer.interactive = want_open;
    c.layer.motion_layer = .overlay;
    if (want_open) try c.region(trap, viewport, false, .default);
    const scrim_a = (o.scrim_alpha orelse (if (c.palette.dark) @as(f32, 0.38) else 0.16)) * sp;
    const scrim_col = if (o.scrim_color) |sc| theme.withAlpha(sc, sc[3] * sp) else w.Color{ 0, 0, 0, scrim_a };
    if (o.dialog_material and c.palette.glass_level > 0.005 and sp > 0.001) {
        // Blur once at target sigma and fade opacity smoothly instead of re-blurring
        // the entire viewport at a changing sigma on every animation frame.
        try c.scene.backdropBlur(c.pixels(viewport), 0, theme.glassBlur(7, c.palette.glass_level) * c.scale);
        c.scene.items.items[c.scene.items.items.len - 1].i.params[3] = sp;
    }
    if (scrim_a > 0.001 or scrim_col[3] > 0.001) try c.box(viewport, 0, scrim_col);

    // Panel content layer (independent pose + opacity so scrim stays unscaled)
    const first_item = c.scene.items.items.len;
    const first_clip = c.scene.clips.items.len;
    if (want_open) try c.region(o.id, r, false, .default);
    if (o.motion == .sheet and o.shadow_y == null and o.shadow_blur == null) {
        try glass.paintOverlayGlass(c, r, o.radius, .modal);
    } else {
        const pal = c.palette;
        const bounds = c.pixels(r);
        var shadow = bounds;
        shadow[1] += (o.shadow_y orelse (if (o.motion == .sheet) @as(f32, 28) else 16)) * c.scale;
        try c.scene.shadow(shadow, o.radius * c.scale, glass.liquidGlassShadow(pal), (o.shadow_blur orelse (if (o.motion == .sheet) @as(f32, 84) else 40)) * 0.5 * c.scale, bounds, false);
        const base = if (o.motion == .sheet) theme.settingsSheetBase(pal) else pal.panel_opaque;
        if (pal.glass_level <= 0.005) {
            try c.border(r, o.radius, theme.withAlpha(base, 1), glass.liquidGlassBorder(pal), 1 / c.scale);
        } else {
            const short = @min(bounds[2], bounds[3]);
            const material = if (o.motion == .sheet) theme.settingsGlass(pal, short, c.scale) else if (!o.dialog_material) blk: {
                // Model sheets have a denser reading surface than spotlight dialogs.
                var surface = theme.settingsGlass(pal, short, c.scale);
                const level = std.math.clamp(pal.glass_level, 0, 1);
                const opacity: f32 = if (pal.dark) 0.76 else 0.72;
                const veil = if (level <= 0.6) std.math.lerp(@as(f32, 1), opacity, level / 0.6) else opacity - 0.14 * (level - 0.6) / 0.4;
                surface.tint = theme.withAlpha(if (pal.dark) pal.panel_opaque else theme.mix(pal.panel_opaque, theme.hex(0xffffff), 0.32), veil);
                break :blk surface;
            } else theme.regularGlass(pal, short, c.scale, theme.withAlpha(base, theme.glassTint(if (pal.preset == .graphite) (if (pal.dark) @as(f32, 0.44) else 0.40) else if (pal.dark) 0.38 else 0.34, pal.glass_level)), 0.38, @splat(0));
            try c.scene.backdropGlassLens(bounds, o.radius * c.scale, material);
            try c.border(r, o.radius, @splat(0), glass.liquidGlassBorder(pal), 1 / c.scale);
            try glass.paintLiquidGlassBevel(c, r, o.radius, true);
        }
    }
    if (o.content) |paint| try paint(c, r);
    // Dialog press light: pressing a button inside the pane lights the dialog glass (`data-glass-pick`).
    if (want_open and o.motion == .dialog) {
        var press_inside = false;
        var press_at = Point{ .x = r.x + r.w * 0.5, .y = r.y + r.h * 0.5 };
        for (c.events.items) |ev| {
            if (ev.input == .down and r.contains(ev.input.down)) {
                press_inside = true;
                press_at = ev.input.down;
                break;
            }
        }
        const dlg_light = try liquid.surfaceLight(c, w.childId(o.id, 0xd1a1), r, press_inside, c.pressed != null and r.contains(c.pointer), press_at, true);
        if (dlg_light.active()) try glass.paintPressLight(c, r, o.radius, dlg_light);
    }
    const closed_inside = if (o.open) |open| !open.* else false;
    if (want_open and closed_inside) {
        // User clicked an in-modal Close button: release trap immediately & start smooth exit next frame.
        c.layer.interactive = false;
        c.layer.trap = null;
        c.layer.modal = false;
        if (instant) {
            _ = parent.children.pop();
            const live = c.state.getPtr(anim_id).?;
            live.flag = false;
            live.tween = null;
            live.tween2 = null;
            live.spring = null;
        }
        c.requestFrame();
        return .{ .dismissed = true };
    }
    if (p < 0.999 or @abs(spring_val - 1) > 0.001) {
        const cx = (r.x + r.w * 0.5) * c.scale;
        const cy = (r.y + r.h * 0.5) * c.scale;
        if (rm) {
            c.scene.applyPoseAndOpacity(first_item, first_clip, 0, 0, 1, 1, cx, cy, p);
        } else if (o.motion == .sheet) {
            // Elastic spring glide (ω=24, ζ=0.84, 14px rise -> gentle settle) while keeping
            // pure translation (sx=1, sy=1) so large multi-card sheets preserve batched
            // TextSurfaceCache runs and zero full-sheet raster masks on Core Animation.
            const dy = (if (want_open) (1 - spring_val) * 14 else (1 - p) * 12) * c.scale;
            const op: f32 = if (want_open) 1 else p;
            c.scene.applyPoseAndOpacity(first_item, first_clip, 0, dy, 1, 1, cx, cy, op);
        } else {
            // Exact `glass-dialog.tsx`: enters from scale 0.92 on spring {ω:16, ζ:0.60} with slight
            // overshoot past 1.0 and zero vertical jump; exits cleanly to scale 0.97.
            const sc = if (want_open) 0.92 + 0.08 * spring_val else 0.97 + 0.03 * p;
            c.scene.applyPoseAndOpacity(first_item, first_clip, 0, 0, sc, sc, cx, cy, p);
        }
    }
    return .{ .dismissed = dismissed };
}
pub fn placePopover(view: Rect, anchor: Rect, width: f32, height: f32) Rect {
    return placePanel(view, anchor, width, height, false);
}

fn placePanel(view: Rect, anchor: Rect, width: f32, height: f32, align_end: bool) Rect {
    return placePanelGap(view, anchor, width, height, align_end, if (align_end) 6 else 4);
}

fn placePanelGap(view: Rect, anchor: Rect, width: f32, height: f32, align_end: bool, gap: f32) Rect {
    const margin = @min(gap, @min(view.w, view.h) / 4);
    const placed = @import("kit_popover").placePopover(
        .{ .x = anchor.x, .y = anchor.y, .w = anchor.w, .h = anchor.h },
        .{ @min(width, view.w - 2 * margin), @min(height, view.h - 2 * margin) },
        .{ .x = view.x, .y = view.y, .w = view.w, .h = view.h },
        if (align_end) .bottom_end else .bottom_start,
        margin,
    ).rect;
    return rect(placed.x, placed.y, placed.w, placed.h);
}

fn smoothRange(lo: f32, hi: f32, x: f32) f32 {
    if (hi <= lo) return if (x >= hi) 1 else 0;
    const t = std.math.clamp((x - lo) / (hi - lo), 0, 1);
    return t * t * (3 - 2 * t);
}

pub const StretchGeom = struct {
    live_trigger: Rect,
    live_panel: Rect,
    live_radius: f32,
    trig_dy: f32 = 0,
    trig_sx: f32 = 1,
    trig_sy: f32 = 1,
    neck_strength: f32 = 0,
    panel_alpha: f32 = 1,
    list_ride_y: f32 = 0,
    animating: bool = false,
};

pub const TriggerStretch = struct {
    dy: f32 = 0,
    sx: f32 = 1,
    sy: f32 = 1,
};

pub const CornerTransition = struct {
    progress: f32,
    row_time: f32,
    entering: bool,
    mode: liquid.OverlayMode = .grow,
    open_val: f32 = 1,
    list_out: f32 = 1,
    scale_x: f32 = 1,
    scale_y: f32 = 1,
    bridge: f32 = 0,
    recoil: f32 = 0,
    const row_delay = 0.046;
    const row_step = 0.018;
    const row_duration = 0.110;
    const row_end = row_delay + row_step * 7 + row_duration;
    // `GOOEY` row stagger at quick tempo (`itemsGap = 0.06 / 2.12`, `itemsFade = 0.22 / 2.12`).
    const stretch_row_step = 0.028;
    const stretch_row_duration = 0.105;
    const stretch_row_end = stretch_row_step * 7 + stretch_row_duration;

    fn key(id: u64) u64 {
        return w.childId(id, std.math.maxInt(usize) - 3);
    }

    pub fn mounted(c: *C, id: u64) bool {
        if (c.fxGet(key(id))) |slot| return slot.payload.overlay.mounted;
        const mem = c.state.getPtr(key(id)) orelse return false;
        return mem.flag;
    }

    /// Peek current trigger sag/squash/recoil before painting a Select trigger
    /// so the trigger pill physically leans toward its emerging popup and rebounds on snap.
    pub fn peekStretch(c: *C, id: u64, anchor: Rect) TriggerStretch {
        if (c.scheduler.reduce_motion) return .{};
        const slot = c.fxGet(key(id)) orelse return .{};
        const ov = slot.payload.overlay;
        if (ov.mode != .stretch or !ov.mounted) return .{};
        const u = std.math.clamp(ov.open_spring.x, 0, 1);
        const b = std.math.clamp(ov.neck_spring.x, 0, 1.05);
        const rc = std.math.clamp(ov.recoil.x, -1.5, 1.5);
        const hold = b * smoothRange(0, 0.6, u);
        if (hold < 0.002 and @abs(rc) < 0.002) return .{};
        const half_w = @max(anchor.w * 0.5, 1);
        const half_h = @max(anchor.h * 0.5, 1);
        return .{
            .dy = ov.last_dir * (6.0 * hold - 1.2 * rc),
            .sx = (half_w - 1.5 * hold + 2.4 * rc) / half_w,
            .sy = (half_h + 1.0 * hold - 1.6 * rc) / half_h,
        };
    }

    pub fn recordStretchDir(c: *C, id: u64, dir: f32) void {
        if (c.fxGet(key(id))) |slot| slot.payload.overlay.last_dir = dir;
    }

    /// Compute the live emerging panel & sagging trigger geometry for `.stretch`
    /// (`GlassSelect` / `GlassPopup` `glass-popup.tsx:588-650`).
    pub fn stretchGeometry(t: CornerTransition, c: *const C, anchor: Rect, panel: Rect, panel_r: f32) StretchGeom {
        if (c.scheduler.reduce_motion) {
            return .{
                .live_trigger = anchor,
                .live_panel = panel,
                .live_radius = panel_r,
                .panel_alpha = t.progress,
                .animating = t.progress < 0.999,
            };
        }
        const y = std.math.clamp(t.open_val, -0.04, 1.06);
        const u = std.math.clamp(y, 0, 1);
        const b = std.math.clamp(t.bridge, 0, 1.05);
        const rc = std.math.clamp(t.recoil, -1.5, 1.5);
        if (t.entering and u >= 0.997 and b <= 0.005 and @abs(rc) <= 0.005) {
            return .{
                .live_trigger = anchor,
                .live_panel = panel,
                .live_radius = panel_r,
                .panel_alpha = 1,
                .animating = false,
            };
        }
        const dir: f32 = if (panel.y + panel.h * 0.5 < anchor.y + anchor.h * 0.5) -1 else 1;
        const hold = b * smoothRange(0, 0.6, u);
        const half_aw = @max(anchor.w * 0.5, 1);
        const half_ah = @max(anchor.h * 0.5, 1);
        const trig_dy = dir * (6.0 * hold - 1.2 * rc);
        const trig_sx = (half_aw - 1.5 * hold + 2.4 * rc) / half_aw;
        const trig_sy = (half_ah + 1.0 * hold - 1.6 * rc) / half_ah;
        const live_trigger = rect(
            anchor.x + half_aw * (1 - trig_sx),
            anchor.y + trig_dy + half_ah * (1 - trig_sy),
            anchor.w * trig_sx,
            anchor.h * trig_sy,
        );

        const edge = if (dir < 0) anchor.y else anchor.bottom();
        const panel_near = if (dir < 0) panel.bottom() else panel.y;
        const panel_far = if (dir < 0) panel.y else panel.bottom();
        const jolt = dir * 2.5 * rc * smoothRange(0, 0.35, u);
        const near = std.math.lerp(edge - dir * 6.0, panel_near - dir * 11.0 * b, smoothRange(0, 0.30, u)) + jolt;
        const far = std.math.lerp(edge - dir, panel_far, y) + jolt * 0.5;
        const hx = @max(std.math.lerp(anchor.w * 0.30, panel.w * 0.5, y) * (1 - 0.012 * rc), 4.0);
        const hy = @max(@abs(far - near) * 0.5, 4.0);
        const cx = std.math.lerp(anchor.x + half_aw, panel.x + panel.w * 0.5, u);
        const cy = (near + far) * 0.5;
        const live_panel = rect(cx - hx, cy - hy, hx * 2, hy * 2);
        const live_radius = @min(std.math.lerp(panel_r, panel_r * 1.75, b), @min(hx, hy));
        const stick_out = dir * (far - edge);
        return .{
            .live_trigger = live_trigger,
            .live_panel = live_panel,
            .live_radius = live_radius,
            .trig_dy = trig_dy,
            .trig_sx = trig_sx,
            .trig_sy = trig_sy,
            .neck_strength = b * smoothRange(0, 72.0, stick_out),
            .panel_alpha = smoothRange(0, 14.0, stick_out),
            .list_ride_y = 0.75 * jolt,
            .animating = true,
        };
    }

    pub fn sample(c: *C, id: u64, open: bool) !?CornerTransition {
        return sampleMode(c, id, open, .grow);
    }

    /// Sample popup entrance/exit with the exact upstream motion mode:
    /// - `.stretch`: Dropdown / Select (`GOOEY` at `QUICK.stretch` tempo + gooey neck bridge)
    /// - `.morph`: Popover (`MORPH` at `QUICK.morph` tempo: dual-axis bouncy unfold, soft close)
    /// - `.grow`: Context Menu (`MENU` at `QUICK.menu` tempo: leading-edge + across-axis springs, interruptible close)
    pub fn sampleMode(c: *C, id: u64, open: bool, mode: liquid.OverlayMode) !?CornerTransition {
        if (!open and !mounted(c, id)) return null;
        const k = key(id);
        const slot = try c.fx(k, .{ .overlay = .{ .mode = mode } });
        const ov = &slot.payload.overlay;
        const first_mount = !ov.mounted;
        const flipping = first_mount or ov.was_open != open;
        const dt = slot.stepDelta(c.now, flipping);
        ov.mode = mode;

        const instant = c.instant_transition or c.serial <= 1;
        const rm = c.scheduler.reduce_motion;
        if (flipping) {
            if (open) {
                ov.open_since = c.now - ov.row_time;
                ov.detached = false;
                ov.pushed = ov.open_spring.x > 0.02;
                ov.snapped = false;
                if (first_mount and mode == .stretch) {
                    ov.open_spring.snap(0);
                    ov.neck_spring.snap(0);
                    ov.recoil.snap(0);
                    ov.list_out = 0;
                    ov.row_time = 0;
                }
            } else {
                ov.close_since = c.now;
                ov.pushed = false;
                ov.snapped = false;
                ov.was_joined = ov.neck_spring.x > 0.25;
            }
            ov.mounted = true;
            ov.was_open = open;
        }

        const end_time: f32 = if (mode == .stretch) stretch_row_end else row_end;
        if (instant) {
            const tv: f32 = if (open) 1 else 0;
            ov.open_spring.snap(tv);
            ov.size_spring.snap(tv);
            ov.cross_reach.snap(tv);
            ov.cross_size.snap(tv);
            ov.neck_spring.snap(0);
            ov.recoil.snap(0);
            ov.opacity = tv;
            ov.list_out = tv;
            ov.row_time = if (open) end_time else 0;
            if (!open) {
                ov.mounted = false;
                c.removeFx(k);
                return null;
            }
            return .{ .progress = 1, .row_time = end_time, .entering = true, .mode = mode, .open_val = 1, .list_out = 1 };
        }

        const pace: f64 = if (c.focus_visible) 1.25 else 1.0;
        const target: f32 = if (open) 1 else 0;
        var any_active = false;
        const eff_dt = dt * pace;

        if (rm) {
            const dur: f32 = 0.15;
            const step_op: f32 = @floatCast(eff_dt / dur);
            ov.opacity = if (open) @min(1, ov.opacity + step_op) else @max(0, ov.opacity - step_op);
            ov.list_out = ov.opacity;
            ov.open_spring.snap(ov.opacity);
            ov.size_spring.snap(ov.opacity);
            ov.cross_reach.snap(ov.opacity);
            ov.cross_size.snap(ov.opacity);
            ov.neck_spring.snap(0);
            ov.recoil.snap(0);
            any_active = ov.opacity != target;
        } else {
            switch (mode) {
                .stretch => {
                    // Exact `GOOEY` (`engine.ts:794`) at quick tempo (`open 1.95×`, `close 1.12×`):
                    // panel emerges from inside trigger, forms molten bridge (`ATTACH {28, 1}`),
                    // thins on `snapSpeed {5.6, 1}` then lets go (`LET_GO {16, 1}`), kicks subtle
                    // recoil, and closes with list fading first in `LIST_OUT = 0.07s` while glass
                    // re-bridges and pulls back into the trigger.
                    const stretch_dt = eff_dt * (if (open) @as(f64, 1.95) else 1.12);
                    const prev_open = ov.open_spring.x;
                    const open_law: liquid.Response = if (open) .{ .omega = 11.0, .damping = 0.98 } else .{ .omega = 26.0, .damping = 0.90 };
                    const o_act = ov.open_spring.step(target, open_law, stretch_dt, 0.004);
                    if (open and ov.open_spring.x > 0.996 and @abs(ov.open_spring.v) < 0.02) ov.open_spring.snap(1);
                    if (!open and ov.open_spring.x < 0.012) ov.open_spring.snap(0);

                    const raw_p = std.math.clamp(ov.open_spring.x, 0, 1.06);
                    if (open and !ov.pushed and raw_p > 0.02) {
                        ov.pushed = true;
                        ov.recoil.v += 0.9;
                    }
                    // Attach while emerging (`prev_open < 0.22`) or re-entering (`0.04 < raw_p < 0.72`).
                    const attached = if (open) prev_open < 0.22 else (raw_p > 0.04 and raw_p < 0.72);
                    const neck_target: f32 = if (attached) (if (open) @as(f32, 1.0) else 0.85) else 0;
                    const neck_law: liquid.Response = if (attached or !open)
                        .{ .omega = 28.0, .damping = 1.0 }
                    else if (ov.snapped)
                        .{ .omega = 16.0, .damping = 1.0 }
                    else
                        .{ .omega = 5.6, .damping = 1.0 };
                    const n_act = ov.neck_spring.step(neck_target, neck_law, stretch_dt, 0.012);
                    if (open and !attached and !ov.snapped and ov.neck_spring.x < 0.36) {
                        ov.snapped = true;
                        ov.recoil.v += 1.8;
                    }
                    if (!open and !ov.was_joined and ov.neck_spring.x > 0.25) {
                        ov.was_joined = true;
                        ov.recoil.v += 0.9;
                    }
                    if (neck_target == 0 and ov.neck_spring.x < 0.015 and ov.neck_spring.v <= 0) ov.neck_spring.snap(0);
                    const r_act = ov.recoil.step(0, .{ .omega = 10.5, .damping = 0.78 }, stretch_dt, 0.008);
                    if (@abs(ov.recoil.x) < 0.006 and @abs(ov.recoil.v) < 0.02) ov.recoil.snap(0);

                    if (open) {
                        // Wait until emerging panel has nearly reached full width (`GOOEY.itemsAt`),
                        // so option text never appears sliced inside a narrower mid-flight droplet.
                        ov.list_out = smoothRange(0.72, 0.88, raw_p);
                    } else {
                        // Closing: list fades ahead of glass in `LIST_OUT = 0.07s`.
                        const fade_step: f32 = @floatCast(eff_dt / 0.07);
                        ov.list_out = @max(0, ov.list_out - fade_step);
                        if (ov.list_out <= 0.001) ov.row_time = 0;
                    }
                    ov.opacity = std.math.clamp(raw_p, 0, 1);
                    ov.size_spring.snap(ov.opacity);
                    any_active = o_act or n_act or r_act or (!open and (ov.open_spring.x > 0.015 or ov.list_out > 0.005));
                },
                .morph => {
                    // `MORPH` at `QUICK.morph`: main axis brisk, cross axis bounces out of phase; soft calm close.
                    const main_law: liquid.Response = if (open) .{ .omega = 25.5, .damping = 0.96 } else .{ .omega = 26.5, .damping = 1.0 };
                    const cross_law: liquid.Response = if (open) .{ .omega = 20.5, .damping = 0.64 } else .{ .omega = 26.5, .damping = 1.0 };
                    const o_act = ov.open_spring.step(target, main_law, eff_dt, 0.008);
                    const s_act = ov.size_spring.step(target, cross_law, eff_dt, 0.008);
                    ov.neck_spring.snap(0);
                    ov.recoil.snap(0);
                    const op_dur: f32 = if (open) 0.175 else 0.145;
                    const op_step: f32 = @floatCast(eff_dt / op_dur);
                    ov.opacity = if (open) @min(1, ov.opacity + op_step) else @max(0, ov.opacity - op_step);
                    ov.list_out = ov.opacity;
                    any_active = o_act or s_act or (ov.opacity != target);
                },
                .grow => {
                    // `MENU` at `QUICK.menu`: dual leading-edge + size springs along opening & cross axes, interruptible close.
                    const close_law = liquid.Response.fromPeriodBounce(0.20, 0.06);
                    const o_act = ov.open_spring.step(target, if (open) liquid.Response.fromPeriodBounce(0.25, 0.24) else close_law, eff_dt, 0.008);
                    const s_act = ov.size_spring.step(target, if (open) liquid.Response.fromPeriodBounce(0.20, 0.0) else close_law, eff_dt, 0.008);
                    const cr_act = ov.cross_reach.step(target, if (open) liquid.Response.fromPeriodBounce(0.28, 0.16) else close_law, eff_dt, 0.008);
                    const cs_act = ov.cross_size.step(target, if (open) liquid.Response.fromPeriodBounce(0.24, 0.12) else close_law, eff_dt, 0.008);
                    ov.neck_spring.snap(0);
                    ov.recoil.snap(0);
                    const op_dur: f32 = if (open) 0.170 else 0.145;
                    const op_step: f32 = @floatCast(eff_dt / op_dur);
                    ov.opacity = if (open) @min(1, ov.opacity + op_step) else @max(0, ov.opacity - op_step);
                    ov.list_out = ov.opacity;
                    any_active = o_act or s_act or cr_act or cs_act or (ov.opacity != target);
                },
            }
        }

        const closed_done = if (mode == .stretch and !rm)
            (!open and ov.open_spring.x <= 0.015 and ov.list_out <= 0.005)
        else
            (!open and ov.opacity <= 0.002);
        if (closed_done) {
            ov.mounted = false;
            c.removeFx(k);
            return null;
        }

        const p = std.math.clamp(ov.opacity, 0, 1);
        if (rm or c.focus_visible) {
            ov.row_time = end_time;
        } else if (mode == .stretch) {
            if (open) {
                // Items rise once the emerging panel has nearly reached full width (`GOOEY.itemsAt`).
                if (ov.open_spring.x > 0.74) {
                    ov.row_time = @min(end_time, ov.row_time + @as(f32, @floatCast(eff_dt)));
                }
                if (ov.row_time < end_time) any_active = true;
            }
        } else if (open) {
            ov.row_time = @max(ov.row_time, @as(f32, @floatCast(@min(row_end, c.now - ov.open_since))));
        } else {
            ov.row_time = @min(ov.row_time, row_end * p);
        }
        slot.active = any_active;
        if (any_active) c.animate();

        // Compute dual-axis scale matching each upstream opening law.
        var sx: f32 = 1;
        var sy: f32 = 1;
        if (!rm) switch (mode) {
            .stretch => {
                const oy = std.math.clamp(ov.open_spring.x, 0, 1.06);
                sx = 0.90 + 0.10 * oy;
                sy = 0.84 + 0.16 * oy;
            },
            .morph => {
                const main_v = std.math.clamp(ov.open_spring.x, 0, 1.06);
                const cross_v = std.math.clamp(ov.size_spring.x, 0, 1.08);
                sx = 0.86 + 0.14 * cross_v;
                sy = 0.84 + 0.16 * main_v;
            },
            .grow => {
                const reach_v = std.math.clamp(ov.open_spring.x, 0, 1.07);
                const size_v = std.math.clamp(ov.size_spring.x, 0, 1.04);
                const cross_v = std.math.clamp(0.5 * (ov.cross_reach.x + ov.cross_size.x), 0, 1.05);
                sx = 0.86 + 0.14 * cross_v;
                sy = 0.82 + 0.18 * (0.55 * reach_v + 0.45 * size_v);
            },
        };
        return .{
            .progress = p,
            .row_time = ov.row_time,
            .entering = open,
            .mode = mode,
            .open_val = ov.open_spring.x,
            .list_out = std.math.clamp(ov.list_out, 0, 1),
            .scale_x = sx,
            .scale_y = sy,
            .bridge = if (mode == .stretch and !rm) std.math.clamp(ov.neck_spring.x, 0, 1.05) else 0,
            .recoil = if (mode == .stretch and !rm) std.math.clamp(ov.recoil.x, -1.5, 1.5) else 0,
        };
    }

    /// The nearest row follows the anchor first. Keep row registration fixed
    /// and limit stagger to eight steps, regardless of the length of the menu.
    pub fn applyRow(t: CornerTransition, c: *C, panel: Rect, anchor: Rect, index: usize, count: usize, first: usize, clip: usize) void {
        const end_time: f32 = if (t.mode == .stretch) stretch_row_end else row_end;
        if (t.row_time >= end_time or count == 0) return;
        const above = panel.y + panel.h / 2 < anchor.y + anchor.h / 2;
        const order = if (above) count - 1 - index else index;
        const delay = if (t.mode == .stretch)
            stretch_row_step * num(@min(order, 7))
        else
            row_delay + row_step * num(@min(order, 7));
        const dur: f32 = if (t.mode == .stretch) stretch_row_duration else row_duration;
        const u = std.math.clamp((t.row_time - delay) / dur, 0, 1);
        if (u >= 1) return;
        if (t.entering) c.animate();
        const alpha = u * (2 - u);
        const dy: f32 = if (above) 6 else -6;
        c.scene.applyPoseAndOpacity(first, clip, 0, dy * (1 - alpha) * c.scale, 1, 1, 0, 0, alpha);
    }

    pub fn apply(t: CornerTransition, c: *C, r: Rect, anchor: Rect, first_item: usize, first_clip: usize) void {
        const p = t.progress;
        const settled = p >= 0.999 and @abs(t.scale_x - 1) < 0.001 and @abs(t.scale_y - 1) < 0.001 and @abs(t.recoil) < 0.05;
        if (settled) return;
        const upward = r.y + r.h / 2 < anchor.y + anchor.h / 2;
        // A bevel clips to the panel itself. Only nested viewports
        // (lists, editors, scroll regions) must remain at unit scale.
        const panel = c.pixels(r);
        const clipped = for (c.scene.clips.items[first_clip..]) |clip| {
            if (!std.meta.eql(clip.rect, panel)) break true;
        } else false;
        const sx: f32 = if (c.scheduler.reduce_motion or clipped) 1 else t.scale_x;
        const sy: f32 = if (c.scheduler.reduce_motion or clipped) 1 else t.scale_y;
        const travel_dip: f32 = switch (t.mode) {
            .stretch => 9,
            .morph => 6,
            .grow => 8,
        };
        const dir_sign: f32 = if (upward) 1 else -1;
        const dy_dip: f32 = if (c.scheduler.reduce_motion) 0 else ((1 - p) * travel_dip + t.recoil * 0.35) * dir_sign;
        const px_dip = std.math.clamp(anchor.x + anchor.w / 2, r.x, r.right());
        const py_dip = if (upward) r.bottom() else r.y;
        if (c.layer != c.root and first_item == 0 and first_clip == 0 and
            c.layer.offset_x == 0 and c.layer.offset_y == 0 and
            c.layer.scale_x == 1 and c.layer.scale_y == 1 and c.layer.opacity >= 0.9999)
        {
            c.layer.offset_y = dy_dip;
            c.layer.scale_x = sx;
            c.layer.scale_y = sy;
            c.layer.pivot_x = px_dip;
            c.layer.pivot_y = py_dip;
            c.layer.opacity = p;
            return;
        }
        c.scene.applyPoseAndOpacity(first_item, first_clip, 0, dy_dip * c.scale, sx, sy, px_dip * c.scale, py_dip * c.scale, p);
    }
};

pub const popoverMounted = CornerTransition.mounted;

/// Accepts a geometry.Size or dimensions with optional align_end and radius.
pub fn popover(c: *C, id: u64, anchor: Rect, size: anytype, open: *bool, content: w.View) !DismissResult {
    const was_open = open.*;
    const trap = blocker(id);
    if (open.* and (escape(c, trap) or outside(c, trap))) open.* = false;
    const t = try CornerTransition.sampleMode(c, id, open.*, .morph) orelse return .{ .dismissed = was_open };
    const r = placePanel(c.viewport, anchor, size.w, size.h, @hasField(@TypeOf(size), "align_end") and size.align_end);
    const events = c.events;
    if (!open.*) c.events = .empty;
    defer c.events = events;
    // Searchable lists keep focus in their editor and move a virtual cursor.
    const manual_navigation = @hasField(@TypeOf(size), "manual_navigation") and size.manual_navigation;
    if (!manual_navigation and c.layout.focus_trap == trap) for (c.events.items) |e| {
        if (e.input == .key and (e.input.key.code == .down or e.input.key.code == .up))
            _ = c.layout.focusNext(e.input.key.code == .up);
    };
    try c.pushOverlay(if (open.*) trap else null, false);
    defer c.popOverlay();
    c.layer.interactive = open.*;
    if (open.*) {
        try c.region(trap, c.viewport, false, .default);
        c.layer.keep_selection = @hasField(@TypeOf(size), "keep_selection") and size.keep_selection;
        try c.region(id, r, false, .default);
    }
    const first_item = c.scene.items.items.len;
    const first_clip = c.scene.clips.items.len;
    const radius: f32 = if (@hasField(@TypeOf(size), "radius")) size.radius else 14;
    const overlay_kind: glass.OverlayKind = if (@hasField(@TypeOf(size), "kind")) size.kind else .popover;
    try glass.paintOverlayGlass(c, r, radius, overlay_kind);
    if (@hasField(@TypeOf(size), "shadow_y") and @hasField(@TypeOf(size), "shadow_blur") and !r.isEmpty()) {
        // Glass may take its backdrop sample before drawing the outer shadow.
        var q = c.pixels(r);
        q[1] += size.shadow_y * c.scale;
        try c.scene.shadow(q, radius * c.scale, glass.liquidGlassShadow(c.palette), size.shadow_blur * c.scale / 2, c.pixels(r), false);
        const elevated = c.scene.items.pop().?;
        for (c.scene.items.items[first_item..]) |*item| {
            if (item.i.params[0] == 1) {
                item.* = elevated;
                break;
            }
        }
    }
    try content(c, r);
    // Surface choice light (`LIGHT` + soft `GLOW.select`) when pressing controls inside a popover.
    if (open.*) {
        var pick = false;
        var pick_at = Point{ .x = r.x + r.w * 0.5, .y = r.y + r.h * 0.5 };
        for (c.events.items) |ev| {
            if (ev.input == .down and r.contains(ev.input.down)) {
                pick = true;
                pick_at = ev.input.down;
                break;
            }
        }
        const pop_light = try liquid.surfaceLight(c, w.childId(id, 0x9091), r, pick, c.pressed != null and r.contains(c.pointer), pick_at, true);
        if (pop_light.active()) try glass.paintPressLight(c, r, radius, pop_light);
    }
    if (!open.*) {
        c.layer.children.clearRetainingCapacity();
        if (c.layer.interactive) {
            c.layer.interactive = false;
            c.layer.trap = null;
            c.requestFrame();
            if (try CornerTransition.sampleMode(c, id, false, .morph) == null) {
                _ = c.layer.parent.?.children.pop();
                return .{ .dismissed = true };
            }
        }
    }
    t.apply(c, r, anchor, first_item, first_clip);
    if (manual_navigation) {
        c.layer.scale_x = 1;
        c.layer.scale_y = 1;
    }
    return .{ .dismissed = was_open and !open.* };
}
pub const DropdownIcons = union(enum) {
    plain,
    files,
    runtimes: []const []const u8,
    models: struct { runtime: []const u8, ids: []const []const u8 },

    fn mark(icons: DropdownIcons, index: usize, label: []const u8) ?w.ItemMark {
        const logos = @import("rich").ai_logo;
        return switch (icons) {
            .plain => null,
            .files => .{ .file = label },
            .runtimes => |ids| if (index < ids.len) .{ .brand = logos.aiBrandSlug(ids[index]) } else null,
            .models => |m| if (index < m.ids.len) .{ .brand = logos.catalogModelBrandSlug(m.runtime, m.ids[index], label) } else null,
        };
    }
};

fn menu(c: *C, id: u64, anchor: Rect, options: []const []const u8, selected: usize, open: *bool, dropdown_icons: ?DropdownIcons) !w.IndexResult {
    var result = w.IndexResult{ .index = selected, .changed = false };
    const trap = blocker(id);
    const is_select = dropdown_icons != null;
    if (dropdown_icons) |icons| {
        const disabled = options.len == 0;
        const trig = try c.control(id, anchor, !disabled);
        const press = try w.ButtonPress.begin(c, id, trig);
        const sway = CornerTransition.peekStretch(c, id, anchor);
        defer press.applyWithStretch(c, anchor, sway.dy, sway.sx, sway.sy);
        if (!disabled) press.trackPointer(c, anchor);
        const pal = c.palette;
        try glass.paintSelectPill(
            c,
            anchor,
            trig.hovered,
            open.*,
            trig.focused,
            disabled,
            press.lean(c, anchor),
            std.math.clamp(press.amount, 0, 1),
            press.light,
        );
        const pad_l = @min(@as(f32, 15), @max(11, anchor.h * 0.44));
        const pad_r = @min(@as(f32, 13), @max(10, anchor.h * 0.38));
        var content = anchor.inset(.{ .left = pad_l, .right = pad_r });
        const label = if (selected < options.len) options[selected] else "";
        if (selected < options.len) if (icons.mark(selected, label)) |mark| {
            const side: f32 = 13.5;
            try mark.paint(c, rect(content.x, anchor.y + (anchor.h - side) / 2, side, side));
            content.x += side + 7;
            content.w = @max(0, content.w - (side + 7));
        };
        const chev: f32 = 13;
        const chev_ink = if (disabled) pal.text_subtle else theme.withAlpha(pal.text, 0.56);
        try c.icon(.chevron_down, rect(anchor.right() - pad_r - chev, anchor.y + (anchor.h - chev) / 2, chev, chev), chev_ink);
        content.w = @max(0, content.w - (chev + 8));
        try c.labelWeight(content, label, 13, .medium, if (disabled or selected >= options.len) pal.text_subtle else pal.text, false);
        if (trig.clicked) open.* = !open.*;
        for (c.events.items) |e| if (e.target == id and e.input == .key and e.input.key.code == .down) {
            open.* = true;
        };
    }
    if (options.len == 0) {
        open.* = false;
        return result;
    }
    if (open.* and (escape(c, trap) or outside(c, trap))) open.* = false;
    if (!open.* and !CornerTransition.mounted(c, id)) return result;
    const m = try c.memory(trap);
    const pad: f32 = if (is_select) 6 else 4;
    const row_h: f32 = if (is_select) 32 else 30;
    const row_gap: f32 = if (is_select) 2 else 1.5;
    const panel_r: f32 = if (is_select) 18 else 14;
    const row_rad: f32 = if (is_select) 12 else 9;
    const step_h = row_h + row_gap;
    const rows = @min(options.len, @as(usize, @intFromFloat(@max(1, @floor((c.viewport.h - 14) / step_h)))));
    const min_w: f32 = if (is_select) 188 else 152;
    const panel_h = pad * 2 + num(rows) * row_h + (if (rows > 1) num(rows - 1) * row_gap else 0);
    const r = if (is_select)
        placePanelGap(c.viewport, anchor, @max(min_w, anchor.w), panel_h, false, 10)
    else
        placePopover(c.viewport, anchor, @max(min_w, anchor.w), panel_h);
    if (open.* and c.layout.focus_trap != trap) {
        m.index = @min(selected, options.len - 1);
        m.first = m.index -| (rows - 1);
    }
    m.index = @min(m.index, options.len - 1);
    m.first = @min(m.first, options.len - rows);
    var scroll_moved = false;
    var scroll_trackpad = false;
    var scroll_ended = false;
    for (c.events.items) |e| {
        if (!open.* or c.layout.focus_trap != trap) break;
        switch (e.input) {
            .key => |k| switch (k.code) {
                .tab => for (m.first..m.first + rows) |i| {
                    if (e.target == w.childId(id, i)) {
                        m.index = i;
                        break;
                    }
                },
                .down, .up, .home, .end => {
                    m.index = switch (k.code) {
                        .down => (m.index + 1) % options.len,
                        .up => (m.index + options.len - 1) % options.len,
                        .home => 0,
                        else => options.len - 1,
                    };
                    m.first = std.math.clamp(m.first, m.index -| (rows - 1), m.index);
                    _ = c.layout.setFocus(w.childId(id, m.index));
                },
                .enter, .space => {
                    open.* = false;
                    result = .{ .index = m.index, .changed = m.index != selected };
                },
                else => {},
            },
            .move, .down => |p| if (r.inset(.all(pad)).contains(p)) {
                const offset: usize = @intFromFloat(@max(@as(f32, 0), (p.y - r.y - pad) / @max(@as(f32, 1), step_h)));
                m.index = @min(options.len - 1, m.first + offset);
            },
            .scroll => |s| if (r.contains(s.at)) {
                const prev_first = m.first;
                const delta: usize = @intFromFloat(@max(1, @round(@abs(s.dy) / step_h)));
                m.first = if (s.dy > 0) @min(options.len - rows, m.first +| delta) else m.first -| delta;
                m.index = std.math.clamp(m.index, m.first, m.first + rows - 1);
                if (m.first != prev_first) scroll_moved = true;
                if (s.source == .trackpad) scroll_trackpad = true;
            },
            .end_trackpad => scroll_ended = true,
            else => {},
        }
        if (e.clicked) for (m.first..m.first + rows) |i| {
            if (e.target == w.childId(id, i)) {
                open.* = false;
                result = .{ .index = i, .changed = i != selected };
                break;
            }
        };
    }
    if (open.*) try c.holdScrollCadence(trap, scroll_moved, scroll_trackpad, scroll_ended);
    const first = m.first;
    const index = m.index;
    const mode: liquid.OverlayMode = if (is_select) .stretch else .grow;
    const t = try CornerTransition.sampleMode(c, id, open.*, mode) orelse return result;
    if (mode == .stretch) {
        const dir: f32 = if (r.y + r.h * 0.5 < anchor.y + anchor.h * 0.5) -1 else 1;
        CornerTransition.recordStretchDir(c, id, dir);
    }
    try c.pushOverlay(if (open.*) trap else null, false);
    defer c.popOverlay();
    c.layer.interactive = open.*;
    if (open.*) {
        c.layer.initial_focus = w.childId(id, index);
        try c.region(trap, c.viewport, false, .default);
        try c.region(w.childId(trap, 0), r, false, .default);
    }
    const first_item = c.scene.items.items.len;
    const first_clip = c.scene.clips.items.len;

    if (mode == .stretch) {
        const geom = t.stretchGeometry(c, anchor, r, panel_r);
        if (geom.panel_alpha > 0.01 and geom.live_panel.w > 6 and geom.live_panel.h > 6) {
            const glass_first = c.scene.items.items.len;
            const glass_clip = c.scene.clips.items.len;
            if (geom.animating) {
                const env_x = @min(anchor.x, r.x);
                const env_y = @min(anchor.y, r.y);
                const env = rect(env_x, env_y, @max(anchor.right(), r.right()) - env_x, @max(anchor.bottom(), r.bottom()) - env_y);
                try glass.paintOverlayGlassAnchored(c, geom.live_panel, geom.live_radius, env, .dropdown);
            } else {
                try glass.paintOverlayGlass(c, geom.live_panel, geom.live_radius, .dropdown);
            }
            if (geom.panel_alpha < 0.999) {
                c.scene.applyPoseAndOpacity(glass_first, glass_clip, 0, 0, 1, 1, 0, 0, geom.panel_alpha);
            }
            if (geom.neck_strength > 0.02) {
                try c.refraction.gooeyNeck(c, geom.live_trigger, geom.live_panel, geom.neck_strength, geom.live_trigger.h * 0.5, geom.live_radius);
            }
            // Soft choice press light (`GLOW.select`) when picking an item in the menu.
            var picked_press = false;
            var picked_at = Point{ .x = geom.live_panel.x + geom.live_panel.w * 0.5, .y = geom.live_panel.y + geom.live_panel.h * 0.5 };
            for (c.events.items) |ev| {
                if (ev.input == .down and r.contains(ev.input.down)) {
                    picked_press = true;
                    picked_at = ev.input.down;
                    break;
                }
            }
            const menu_light = try liquid.surfaceLight(c, w.childId(id, 0x3e11), geom.live_panel, picked_press, c.pressed != null and r.contains(c.pointer), picked_at, true);
            if (menu_light.active()) try glass.paintPressLight(c, geom.live_panel, geom.live_radius, menu_light);
        }
        // Register hit regions even while rows are still emerging so keyboard & quick clicks work.
        if (open.*) {
            for (first..first + rows) |i| {
                const vis_idx = i - first;
                const tile = rect(r.x + pad, r.y + pad + num(vis_idx) * step_h, r.w - pad * 2, row_h);
                try c.region(w.childId(id, i), tile, true, .pointer);
            }
        }
        if (t.list_out > 0.01 and geom.panel_alpha > 0.05) {
            const clip_box = geom.live_panel.inset(.all(2));
            if (clip_box.w > 4 and clip_box.h > 4) {
                const list_first = c.scene.items.items.len;
                const list_clip = c.scene.clips.items.len;
                const need_panel_clip = geom.animating;
                if (need_panel_clip) try c.scene.pushClip(c.pixels(clip_box), @max(0, geom.live_radius - 2) * c.scale);
                defer if (need_panel_clip) c.scene.popClip() catch unreachable;

                // Borderless soft pill hover highlight (`data-[highlighted]:bg-black/8 dark:bg-white/12`
                // in `glass-select.tsx`), sliding smoothly between rows without heavy box borders.
                const active_tile: ?Rect = if ((c.focus_visible or r.inset(.all(pad)).contains(c.pointer)) and index >= first and index < first + rows)
                    rect(pad, pad + num(index) * step_h, r.w - pad * 2, row_h)
                else
                    null;
                const hl = try c.slidingHighlight(w.childId(id, std.math.maxInt(usize) - 4), active_tile, c.focus_visible);
                if (hl.alpha > 0.01 and !hl.r.isEmpty()) {
                    const list_clip_r = r.inset(.all(pad));
                    const hl_r = rect(r.x + hl.r.x, r.y + hl.r.y - num(first) * step_h, hl.r.w, hl.r.h);
                    if (!hl_r.intersect(list_clip_r).isEmpty()) {
                        try c.scene.pushClip(c.pixels(list_clip_r), row_rad * c.scale);
                        const pal = c.palette;
                        const hl_fill = if (pal.dark)
                            theme.withAlpha(theme.hex(0xffffff), 0.115 * hl.alpha)
                        else
                            theme.withAlpha(theme.hex(0x000000), 0.068 * hl.alpha);
                        try c.box(hl_r, row_rad, hl_fill);
                        if (c.focus_visible) {
                            try c.border(hl_r, row_rad, @splat(0), theme.withAlpha(pal.focus, 0.75 * hl.alpha), 1 / c.scale);
                        }
                        try c.scene.popClip();
                    }
                }
                for (first..first + rows) |i| {
                    const vis_idx = i - first;
                    const tile = rect(r.x + pad, r.y + pad + num(vis_idx) * step_h, r.w - pad * 2, row_h);
                    const row_first = c.scene.items.items.len;
                    const row_clip = c.scene.clips.items.len;
                    var label_r = rect(tile.x + 12, tile.y, @max(0, tile.w - 38), tile.h);
                    const icons = dropdown_icons orelse DropdownIcons.plain;
                    if (icons.mark(i, options[i])) |mark| {
                        try mark.paint(c, rect(label_r.x, tile.y + (row_h - 14) / 2, 14, 14));
                        label_r = label_r.inset(.{ .left = 20 });
                    }
                    try c.labelWeight(label_r, options[i], 13, if (i == selected) .semibold else .medium, c.palette.text, false);
                    if (i == selected) try c.icon(.check, rect(tile.right() - 24, tile.y + (row_h - 13.5) / 2, 13.5, 13.5), c.palette.text);
                    t.applyRow(c, r, anchor, vis_idx, rows, row_first, row_clip);
                }
                if (t.list_out < 0.999 or @abs(geom.list_ride_y) > 0.05) {
                    c.scene.applyPoseAndOpacity(list_first, list_clip, 0, geom.list_ride_y * c.scale, 1, 1, 0, 0, t.list_out);
                }
            }
        }
        return result;
    }

    try glass.paintOverlayGlass(c, r, panel_r, .dropdown);
    // Soft choice press light (`GLOW.select`) when picking an item in the menu.
    var picked_press = false;
    var picked_at = Point{ .x = r.x + r.w * 0.5, .y = r.y + r.h * 0.5 };
    for (c.events.items) |ev| {
        if (ev.input == .down and r.contains(ev.input.down)) {
            picked_press = true;
            picked_at = ev.input.down;
            break;
        }
    }
    const menu_light = try liquid.surfaceLight(c, w.childId(id, 0x3e11), r, picked_press, c.pressed != null and r.contains(c.pointer), picked_at, true);
    if (menu_light.active()) try glass.paintPressLight(c, r, panel_r, menu_light);
    // Persistent selected-row glass pill (Go `glassOptionRowStyle(selected)`)
    if (selected >= first and selected < first + rows) {
        const sel_tile = rect(r.x + pad, r.y + pad + num(selected - first) * step_h, r.w - pad * 2, row_h);
        try glass.paintGlassRowHighlight(c, sel_tile, row_rad, 1, 1);
    }
    // Sliding menu highlight (MyGo `paintLiquidMenuHighlight`: luminous glass + subtle accent rim + shadow)
    const active_tile: ?Rect = if ((c.focus_visible or r.inset(.all(pad)).contains(c.pointer)) and index >= first and index < first + rows)
        rect(pad, pad + num(index) * step_h, r.w - pad * 2, row_h)
    else
        null;
    const hl = try c.slidingHighlight(w.childId(id, std.math.maxInt(usize) - 4), active_tile, c.focus_visible);
    if (hl.alpha > 0.01 and !hl.r.isEmpty()) {
        const list_clip = r.inset(.all(pad));
        const hl_r = rect(r.x + hl.r.x, r.y + hl.r.y - num(first) * step_h, hl.r.w, hl.r.h);
        if (!hl_r.intersect(list_clip).isEmpty()) {
            try c.scene.pushClip(c.pixels(list_clip), row_rad * c.scale);
            try glass.paintLiquidMenuHighlight(c, hl_r, row_rad, 0, hl.alpha);
            try c.scene.popClip();
        }
    }
    for (first..first + rows) |i| {
        const vis_idx = i - first;
        const tile = rect(r.x + pad, r.y + pad + num(vis_idx) * step_h, r.w - pad * 2, row_h);
        const row_id = w.childId(id, i);
        if (open.*) try c.region(row_id, tile, true, .pointer);
        const row_first = c.scene.items.items.len;
        const row_clip = c.scene.clips.items.len;
        var label = rect(tile.x + 9, tile.y, tile.w - 34, tile.h);
        const icons = dropdown_icons orelse DropdownIcons.plain;
        if (icons.mark(i, options[i])) |mark| {
            try mark.paint(c, rect(label.x, tile.y + (row_h - 14) / 2, 14, 14));
            label = label.inset(.{ .left = 20 });
        }
        try c.label(label, options[i], 13, c.palette.text, false);
        if (i == selected) try c.icon(.check, rect(tile.right() - 22, tile.y + (row_h - 13) / 2, 13, 13), c.palette.accent);
        t.applyRow(c, r, anchor, vis_idx, rows, row_first, row_clip);
    }
    t.apply(c, r, anchor, first_item, first_clip);
    return result;
}
pub fn dropdown(c: *C, id: u64, anchor: Rect, options: []const []const u8, selected: usize, open: *bool) !w.IndexResult {
    return menu(c, id, anchor, options, selected, open, .plain);
}
pub fn dropdownWithIcons(c: *C, id: u64, anchor: Rect, options: []const []const u8, selected: usize, open: *bool, icons: DropdownIcons) !w.IndexResult {
    return menu(c, id, anchor, options, selected, open, icons);
}
/// The host opens at a context-click or keyboard menu anchor.
pub fn contextMenu(c: *C, id: u64, anchor: Rect, options: []const []const u8, selected: usize, open: *bool) !w.IndexResult {
    return menu(c, id, anchor, options, selected, open, null);
}

pub const RichMenuItem = struct {
    label: []const u8,
    shortcut: []const u8 = "",
    icon: ?w.IconId = null,
    danger: bool = false,
    enabled: bool = true,
    separator_before: bool = false,
};

pub const RichMenuOptions = struct {
    min_width: f32 = 152,
    keep_selection: bool = false,
    opened_this_frame: bool = false,
    stagger_rows: bool = true,
};

/// Liquid Glass context menu supporting section dividers, disabled rows, right-aligned
/// shortcut labels, sliding hover/focus highlight, keyboard navigation, and selection preservation.
pub fn richContextMenu(c: *C, id: u64, anchor: Rect, items: []const RichMenuItem, open: *bool, opts: RichMenuOptions) !w.IndexResult {
    var result = w.IndexResult{ .index = items.len, .changed = false };
    const trap = blocker(id);
    if (open.* and (escape(c, trap) or (!opts.opened_this_frame and outside(c, trap)))) {
        open.* = false;
        c.requestFrame();
    }
    if (items.len == 0) {
        open.* = false;
        return result;
    }
    const row_h: f32 = 30;
    const row_gap: f32 = 1.5;
    const sep_h: f32 = 9;
    const pad: f32 = 5;
    var content_w: f32 = opts.min_width;
    var total_h: f32 = pad * 2;
    for (items, 0..) |it, i| {
        if (i > 0) total_h += if (it.separator_before) sep_h else row_gap;
        total_h += row_h;
        const lw = (try c.text.measure(it.label, .{ .px = 13 * c.scale }, 0)).width / c.scale;
        const iw: f32 = if (it.icon != null) 21 else 0;
        const sw = if (it.shortcut.len > 0) (try c.text.measure(it.shortcut, .{ .px = 11.5 * c.scale }, 0)).width / c.scale + 24 else 0;
        content_w = @max(content_w, iw + lw + sw + 22 + pad * 2);
    }
    const r = placePopover(c.viewport, anchor, @ceil(content_w), total_h);
    const m = try c.memory(id);
    if (open.*) {
        if (m.index >= items.len or !items[m.index].enabled) {
            m.index = items.len;
            for (items, 0..) |it, i| {
                if (it.enabled) {
                    m.index = i;
                    break;
                }
            }
        }
        for (c.events.items) |e| {
            if (e.input == .key and c.layout.focus_trap == trap) switch (e.input.key.code) {
                .down => {
                    var step: usize = 0;
                    var next = if (m.index < items.len) m.index else items.len - 1;
                    while (step < items.len) : (step += 1) {
                        next = (next + 1) % items.len;
                        if (items[next].enabled) {
                            m.index = next;
                            _ = c.layout.setFocus(w.childId(id, next));
                            break;
                        }
                    }
                },
                .up => {
                    var step: usize = 0;
                    var prev = if (m.index < items.len) m.index else 0;
                    while (step < items.len) : (step += 1) {
                        prev = (prev + items.len - 1) % items.len;
                        if (items[prev].enabled) {
                            m.index = prev;
                            _ = c.layout.setFocus(w.childId(id, prev));
                            break;
                        }
                    }
                },
                .enter, .space => if (m.index < items.len and items[m.index].enabled) {
                    open.* = false;
                    result = .{ .index = m.index, .changed = true };
                    c.requestFrame();
                    break;
                },
                else => {},
            };
            if (e.input == .up and e.clicked) for (items, 0..) |it, i| {
                if (it.enabled and e.target == w.childId(id, i)) {
                    open.* = false;
                    result = .{ .index = i, .changed = true };
                    c.requestFrame();
                    break;
                }
            };
            if (e.input == .move) for (items, 0..) |it, i| {
                if (it.enabled and e.target == w.childId(id, i)) {
                    m.index = i;
                    break;
                }
            };
        }
    }
    // Copy the index before `sample`: it adds a memory entry, which can move `m`.
    const sel_index = m.index;
    const t = try CornerTransition.sampleMode(c, id, open.*, .grow) orelse return result;
    try c.pushOverlay(if (open.*) trap else null, false);
    defer c.popOverlay();
    c.layer.interactive = open.*;
    if (open.*) {
        if (sel_index < items.len) c.layer.initial_focus = w.childId(id, sel_index);
        // Backdrop click outside dismisses (and may clear selection), while clicking inside preserves selection.
        c.layer.keep_selection = false;
        try c.region(trap, c.viewport, false, .default);
        c.layer.keep_selection = opts.keep_selection;
        try c.region(w.childId(trap, 0), r, false, .default);
    }
    const first_item = c.scene.items.items.len;
    const first_clip = c.scene.clips.items.len;
    try glass.paintOverlayGlass(c, r, 14, .dropdown);
    var rich_pick = false;
    var rich_at = Point{ .x = r.x + r.w * 0.5, .y = r.y + r.h * 0.5 };
    for (c.events.items) |ev| {
        if (ev.input == .down and r.contains(ev.input.down)) {
            rich_pick = true;
            rich_at = ev.input.down;
            break;
        }
    }
    const rich_light = try liquid.surfaceLight(c, w.childId(id, 0x3e12), r, rich_pick, c.pressed != null and r.contains(c.pointer), rich_at, true);
    if (rich_light.active()) try glass.paintPressLight(c, r, 14, rich_light);

    // Compute row rects once for both sliding highlight and item rendering.
    var active_tile: ?Rect = null;
    var active_danger: bool = false;
    var y = r.y + pad;
    for (items, 0..) |it, i| {
        if (i > 0) y += if (it.separator_before) sep_h else row_gap;
        const tile = rect(r.x + pad, y, r.w - pad * 2, row_h);
        const row_id = w.childId(id, i);
        if (open.*) try c.region(row_id, tile, it.enabled, if (it.enabled) .pointer else .default);
        if (it.enabled and ((c.hovered == row_id) or (c.focus_visible and (c.layout.focused == row_id or sel_index == i)))) {
            active_tile = rect(pad, y - r.y, r.w - pad * 2, row_h);
            active_danger = it.danger;
        }
        y += row_h;
    }

    const hl = try c.slidingHighlight(w.childId(id, std.math.maxInt(usize) - 4), active_tile, c.focus_visible);
    if (hl.alpha > 0.01 and !hl.r.isEmpty()) {
        const hl_r = rect(r.x + hl.r.x, r.y + hl.r.y, hl.r.w, hl.r.h);
        try glass.paintLiquidMenuHighlight(c, hl_r, 8, if (active_danger) 1 else 0, hl.alpha);
    }

    y = r.y + pad;
    for (items, 0..) |it, i| {
        if (i > 0) {
            if (it.separator_before) {
                try c.box(rect(r.x + 9, y + 4, @max(0, r.w - 18), 1), 0, c.palette.border_subtle);
                y += sep_h;
            } else {
                y += row_gap;
            }
        }
        const tile = rect(r.x + pad, y, r.w - pad * 2, row_h);
        const row_first = c.scene.items.items.len;
        const row_clip = c.scene.clips.items.len;
        const base_ink = if (it.danger) c.palette.danger else c.palette.text;
        const ink = if (it.enabled) base_ink else theme.withAlpha(base_ink, base_ink[3] * 0.45);
        const icon_base = if (it.danger) c.palette.danger else c.palette.icon_muted;
        const icon_ink = if (it.enabled) icon_base else theme.withAlpha(icon_base, icon_base[3] * 0.45);
        var tx = tile.x + 9;
        if (it.icon) |ic| {
            try c.icon(ic, rect(tx, tile.y + (row_h - 13) / 2, 13, 13), icon_ink);
            tx += 21;
        }
        const sc_w: f32 = if (it.shortcut.len > 0) 58 else 0;
        try c.label(rect(tx, tile.y, @max(0, tile.right() - 9 - sc_w - tx), tile.h), it.label, 13, ink, false);
        if (it.shortcut.len > 0) {
            const sc_ink = if (it.enabled) c.palette.text_subtle else theme.withAlpha(c.palette.text_subtle, c.palette.text_subtle[3] * 0.45);
            try c.labelStyled(rect(tile.right() - sc_w - 8, tile.y, sc_w, tile.h), it.shortcut, .{ .px = 11.5, .color = sc_ink, .align_x = .right });
        }
        if (opts.stagger_rows) t.applyRow(c, r, anchor, i, items.len, row_first, row_clip);
        y += row_h;
    }
    t.apply(c, r, anchor, first_item, first_clip);
    return result;
}
pub fn tooltip(c: *C, anchor: Rect, s: []const u8) !void {
    if (s.len == 0) return;
    const measured = try c.text.measure(s, .{ .px = 12 * c.scale }, 0);
    const r = placePopover(c.viewport, anchor, measured.width / c.scale + 16, 28);
    const tip_id = std.hash.Wyhash.hash(0x544f4f4c544950, s);
    const mem = try c.memory(tip_id);
    if (mem.spring == null) mem.spring = @import("core").motion.Spring.fromDurationBounce(if (c.scheduler.reduce_motion or c.instant_transition) 1 else 0, 0.28, 0.30, 0.015);
    const sp = &mem.spring.?;
    sp.setTarget(1);
    if (c.scheduler.reduce_motion or c.instant_transition) sp.snap() else _ = sp.step(c.dt);
    const p: f32 = std.math.clamp(@as(f32, @floatCast(sp.value)), 0, 1.08);
    try c.pushOverlay(null, false);
    defer c.popOverlay();
    c.layer.topmost = true;
    c.layer.interactive = false;
    if (sp.active) c.animate();
    try w.glassCard(c, r, .{ .radius = 8 });
    try c.label(r.inset(.symmetric(6, 0)), s, 12, c.palette.text, true);
    if (p < 0.999) {
        c.layer.opacity = std.math.clamp(p, 0, 1);
        c.layer.pivot_x = r.x + r.w * 0.5;
        c.layer.pivot_y = r.y + r.h * 0.5;
        const sc = 0.97 + 0.03 * p;
        c.layer.scale_x = sc;
        c.layer.scale_y = sc;
        c.layer.offset_y = (1 - std.math.clamp(p, 0, 1)) * -3;
    }
}
pub const Toast = @import("toast.zig").ToastItem;
pub fn toastOverlay(c: *C, viewport: Rect, toasts: []const Toast) !void {
    return @import("toast.zig").paint(c, viewport, toasts);
}

test "corner overlays release input on close and replay their entrance after settling" {
    const Fixture = struct {
        open: bool = false,
        menu: bool,

        fn paint(c: *C, _: Rect) !void {
            const f: *@This() = @ptrCast(@alignCast(c.user_data.?));
            const anchor = rect(20, 20, 90, 24);
            if (f.menu) {
                _ = try contextMenu(c, 42, anchor, &.{ "First", "Second" }, 0, &f.open);
            } else {
                _ = try popover(c, 42, anchor, .{ .w = 144, .h = 68 }, &f.open, body);
            }
        }
        fn body(c: *C, r: Rect) !void {
            try c.box(r.inset(.all(8)), 4, c.palette.accent);
        }
    };
    const expect = std.testing.expect;
    for ([_]bool{ true, false }) |is_menu| {
        const t = try @import("tester.zig").Tester.init(std.testing.allocator, 300, 220, false);
        defer t.deinit();
        var f = Fixture{ .menu = is_menu };
        t.setView(Fixture.paint, &f);
        try t.frame();
        for ([_]bool{ false, true }) |reduce_motion| {
            t.ctx.scheduler.reduce_motion = reduce_motion;
            f.open = true;
            try t.advance(1000);
            try t.advance(75);
            // The fast path applies the pose when appending into the root.
            // Inspect the final draw list, not the untransformed overlay.
            const items = t.ctx.root.scene.items.items;
            // The lens scales its rectangle directly. The outer shadow and
            // other quads use the affine transform.
            const entering = for (items) |it| {
                if (it.i.params[0] == 1) break it.i;
            } else return error.MissingOverlayShadow;
            try expect(entering.params[3] > 0 and entering.params[3] < 1);
            try expect((entering.transform0[0] < 1) != reduce_motion);
            try expect(t.ctx.layout.focus_trap != null);
            try t.advance(400);
            if (is_menu) {
                try t.moveMouse(40, 60);
                try t.frame();
                try t.advance(200);
                try t.moveMouse(280, 200);
                try t.advance(40);
                const highlight = w.childId(42, std.math.maxInt(usize) - 4);
                const alpha_now = t.ctx.state.get(highlight).?.rect_anim.?.alpha.value;
                try expect(alpha_now > 0 and alpha_now < 1);
                try t.advance(180);
                try expect(t.ctx.state.get(highlight).?.rect_anim.?.alpha.value == 0);
            }
            f.open = false;
            try t.frame();
            try t.advance(65);
            const closing = t.ctx.root.children.items[0];
            try expect(!closing.interactive and closing.trap == null and t.ctx.layout.focus_trap == null);
            const opacity = t.ctx.root.scene.items.items[0].i.params[3];
            try expect(opacity > 0 and opacity < 1);
            try t.advance(160);
            try expect(t.ctx.root.children.items.len == 0 and !t.frameRequested());
        }
    }
}

test "rich context menu focuses its first row when sampling its entrance grows the memory map" {
    const Fixture = struct {
        fillers: usize,
        open: bool = true,
        fn paint(c: *C, _: Rect) !void {
            const f: *@This() = @ptrCast(@alignCast(c.user_data.?));
            // Fill the memory map so that the entrance sample of the menu is the insert that grows it.
            for (0..f.fillers) |i| _ = try c.memory(w.childId(77, i));
            const items = [_]RichMenuItem{ .{ .label = "First" }, .{ .label = "Second" } };
            _ = try richContextMenu(c, 42, rect(20, 20, 90, 24), &items, &f.open, .{ .opened_this_frame = true });
        }
    };
    for (0..48) |fillers| {
        const t = try @import("tester.zig").Tester.init(std.testing.allocator, 300, 220, false);
        defer t.deinit();
        var f = Fixture{ .fillers = fillers };
        t.setView(Fixture.paint, &f);
        try t.frame();
        const layer = t.ctx.root.children.items[0];
        try std.testing.expectEqual(@as(?u64, w.childId(42, 0)), layer.initial_focus);
    }
}

test "an interrupted menu entrance keeps its row phase and reverses without a flash" {
    const t = std.testing;
    const c = try C.init(t.allocator, null);
    defer c.deinit();
    try c.beginFrame(400, 320, 1, 0);
    _ = try c.finishFrame(false);
    const times = [_]f64{ 1.0, 1.12, 1.13, 1.16, 1.17, 1.6 };
    const show = [_]bool{ true, true, false, false, true, true };
    var prev: f32 = 0;
    for (times, show, 0..) |now, open, i| {
        try c.beginFrame(400, 320, 1, now);
        const tr = (try CornerTransition.sample(c, 111, open)).?;
        if (i == 1) try t.expect(tr.row_time > 0 and tr.row_time < CornerTransition.row_end);
        if (i == 2 or i == 4) try t.expectApproxEqAbs(prev, tr.row_time, 0.0001);
        if (i == 5) try t.expectEqual(@as(f32, CornerTransition.row_end), tr.row_time);
        prev = tr.row_time;
        _ = try c.finishFrame(false);
    }
}

test "dropdown stretch emits gooey bridge during open and dialog overshoots smoothly without vertical shift" {
    const t = std.testing;
    const c = try C.init(t.allocator, null);
    defer c.deinit();
    try c.beginFrame(400, 320, 1, 0);
    _ = try c.finishFrame(false);

    // Dropdown `.stretch` emerges from inside the trigger, sags the trigger while bridged,
    // detaches cleanly to exact settled geometry, and retracts back to 0 FPS on close.
    const anchor = rect(40, 40, 180, 34);
    const panel = rect(40, 84, 188, 146);
    try c.beginFrame(400, 320, 1, 1.0);
    const s0 = (try CornerTransition.sampleMode(c, 222, true, .stretch)).?;
    CornerTransition.recordStretchDir(c, 222, 1);
    const g0 = s0.stretchGeometry(c, anchor, panel, 18);
    try t.expect(s0.bridge <= 0.1);
    try t.expect(g0.live_panel.h < panel.h * 0.25);
    _ = try c.finishFrame(false);

    try c.beginFrame(400, 320, 1, 1.05);
    const s1 = (try CornerTransition.sampleMode(c, 222, true, .stretch)).?;
    const g1 = s1.stretchGeometry(c, anchor, panel, 18);
    try t.expect(s1.bridge > 0.25);
    try t.expect(g1.trig_dy > 0.2);
    try t.expect(g1.live_panel.h > g0.live_panel.h and g1.live_panel.h < panel.h);
    try t.expect(g1.neck_strength > 0.15);
    _ = try c.finishFrame(false);

    for (1..36) |i| {
        try c.beginFrame(400, 320, 1, 1.05 + num(i) * 0.02);
        const sn = (try CornerTransition.sampleMode(c, 222, true, .stretch)).?;
        if (i == 35) {
            const gn = sn.stretchGeometry(c, anchor, panel, 18);
            try t.expectEqual(@as(f32, 0), sn.bridge);
            try t.expect(!gn.animating);
            try t.expectApproxEqAbs(panel.y, gn.live_panel.y, 0.01);
            try t.expectApproxEqAbs(panel.h, gn.live_panel.h, 0.01);
            try t.expectEqual(@as(f32, 18), gn.live_radius);
        }
        _ = try c.finishFrame(false);
    }

    // Close: list fades ahead (`LIST_OUT = 0.07s`) while panel re-bridges and retracts, then unmounts cleanly.
    try c.beginFrame(400, 320, 1, 2.0);
    _ = (try CornerTransition.sampleMode(c, 222, false, .stretch)).?;
    _ = try c.finishFrame(false);
    try c.beginFrame(400, 320, 1, 2.08);
    const sc = (try CornerTransition.sampleMode(c, 222, false, .stretch)).?;
    try t.expect(sc.list_out <= 0.05);
    try t.expect(sc.open_val > 0.05);
    _ = try c.finishFrame(false);
    var closed_out = false;
    for (1..25) |i| {
        try c.beginFrame(400, 320, 1, 2.08 + num(i) * 0.02);
        if (try CornerTransition.sampleMode(c, 222, false, .stretch) == null) closed_out = true;
        _ = try c.finishFrame(false);
    }
    try t.expect(closed_out);
    try t.expect(!CornerTransition.mounted(c, 222));

    // Dialog enters from 0.92 with spring overshoot (> 1.0) and zero Y jump, then settles to 0 FPS.
    const Fixture = struct {
        open: bool = false,
        fn paint(ctx: *C, vp: Rect) !void {
            const f: *@This() = @ptrCast(@alignCast(ctx.user_data.?));
            _ = try glassModal(ctx, vp, rect(60, 60, 220, 140), .{ .id = 333, .open = &f.open, .motion = .dialog });
        }
    };
    const tester = try @import("tester.zig").Tester.init(t.allocator, 400, 320, false);
    defer tester.deinit();
    var f = Fixture{};
    tester.setView(Fixture.paint, &f);
    try tester.frame();
    f.open = true;
    try tester.advance(16);
    var saw_overshoot = false;
    for (0..35) |_| {
        try tester.advance(16);
        for (tester.ctx.root.scene.items.items) |it| {
            if (it.i.transform0[3] != 0 and it.i.transform0[0] > 1.001) saw_overshoot = true;
        }
    }
    try t.expect(saw_overshoot);
    for (0..40) |_| try tester.advance(16);
    try t.expectEqual(@as(u32, 0), tester.ctx.animationRate());
}
