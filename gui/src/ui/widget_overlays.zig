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
    radius: f32 = 14,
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
    const sheet_law = liquid.Response{ .omega = 20.0, .damping = 0.90 };
    const freshly_created = mem.tween == null;
    if (freshly_created) {
        // Already-open initial mount (o.open == null or frame 1) starts settled at 1; interactive opens animate from 0.
        const start_v: f64 = if (instant or o.open == null or c.serial <= 1) 1 else 0;
        const enter_dur: f64 = if (start_v >= 1) 0 else if (rm) 0.15 else if (o.motion == .sheet) 0.22 else 0.20;
        const enter_ease: core.motion.Easing = if (rm or o.motion == .dialog) .easeOut else .disclosureOpen;
        mem.tween = core.motion.Tween.init(start_v, 1, enter_dur, enter_ease);
        mem.tween2 = core.motion.Tween.init(start_v, 1, if (start_v >= 1) 0 else if (rm) 0.15 else if (o.motion == .sheet) 0.24 else 0.20, .easeOut);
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
    const flipping = panel_tw.to != target;
    if (flipping) {
        if (instant) {
            panel_tw.* = core.motion.Tween.init(target, target, 0, .linear);
            scrim_tw.* = core.motion.Tween.init(target, target, 0, .linear);
            if (mem.spring) |*sp| {
                sp.setTarget(target);
                sp.snap();
            }
        } else if (want_open) {
            // Exact `glass-dialog.tsx`: spring {ω:16, ζ:0.60} from 0.92 + 200ms ease-out opacity.
            // Large Settings `.sheet` uses critically-soft Liquid Glass spring {ω:20, ζ:0.90} with zero wobble.
            const dur: f64 = if (rm) 0.15 else if (o.motion == .sheet) 0.22 else 0.20;
            panel_tw.retargetProportional(1, dur, 0.06, if (rm or o.motion == .dialog) .easeOut else .disclosureOpen);
            scrim_tw.retargetProportional(1, if (rm) 0.15 else if (o.motion == .sheet) 0.24 else 0.20, 0.05, .easeOut);
            if (o.motion == .dialog) {
                mem.spring = liquid.press.motion(panel_tw.value, 0.004);
                mem.spring.?.setTarget(1);
            } else if (o.motion == .sheet) {
                mem.spring = sheet_law.motion(panel_tw.value, 0.004);
                mem.spring.?.setTarget(1);
            }
        } else {
            // Exact `glass-dialog.tsx`: 150ms cubic-bezier(0.23, 1, 0.32, 1) sinking to 0.97 + opacity 0.
            const dur: f64 = if (rm) 0.15 else if (o.motion == .sheet) 0.175 else 0.15;
            panel_tw.retargetProportional(0, dur, 0.05, if (rm) .easeOut else exit_curve);
            scrim_tw.retargetProportional(0, if (rm) 0.15 else if (o.motion == .sheet) 0.175 else 0.15, 0.05, .easeIn);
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
        // At 0 FPS idle, the first frame's dt includes idle time; cap frame 0 to 1/60s,
        // then advance tweens by actual elapsed time so in-flight transitions stay on wall-clock schedule.
        const starting = freshly_created or flipping;
        const tw_dt: f64 = if (starting) @min(c.dt, 1.0 / 60.0) else c.dt;
        const sp_dt: f64 = if (starting) @min(c.dt, 1.0 / 60.0) else @min(c.dt, 0.1);
        _ = panel_tw.step(tw_dt);
        _ = scrim_tw.step(tw_dt);
        if ((o.motion == .dialog or o.motion == .sheet) and want_open and !rm) {
            if (mem.spring) |*sp| _ = sp.step(sp_dt);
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
    const scrim = o.scrim_color orelse if (o.scrim_alpha) |a| w.Color{ 0, 0, 0, a } else glass.modalScrim(c.palette);
    // Compose at most one viewport blur. Further dialogs consume only
    // the remaining dimming budget above the still-visible parent.
    const parent_dim = c.modal_dimming;
    const ceiling: f32 = if (c.palette.dark) 0.52 else 0.36;
    const remaining = @max(0, ceiling - parent_dim) / @max(0.001, 1 - parent_dim);
    // Alpha is quantized to 8 bits. Round the remaining budget down, so
    // a stack never becomes darker than its ceiling.
    const strength = if (parent_dim > 0) @min(scrim[3], @floor(remaining * 255) / 255) else scrim[3];
    const scrim_col = theme.withAlpha(scrim, strength * sp);
    c.modal_dimming += (1 - parent_dim) * scrim_col[3];
    if (parent_dim == 0 and o.dialog_material and !theme.system_high_contrast and c.palette.glass_level > 0.005 and sp > 0.001) {
        // Blur once at target sigma and fade opacity smoothly instead of re-blurring
        // the entire viewport at a changing sigma on every animation frame.
        const scrim_blur = theme.glassBlur(7, c.palette.glass_level) * c.scale;
        if (scrim_blur > 0.35 * c.scale) {
            try c.scene.backdropBlur(c.pixels(viewport), 0, scrim_blur);
            c.scene.items.items[c.scene.items.items.len - 1].i.params[3] = sp;
        }
    }
    if (scrim_col[3] > 0.001) try c.box(viewport, 0, scrim_col);

    // Panel content layer (independent pose + opacity so scrim stays unscaled)
    const first_item = c.scene.items.items.len;
    const first_clip = c.scene.clips.items.len;
    if (want_open) try c.region(o.id, r, false, .default);
    if (o.motion == .sheet and o.shadow_y == null and o.shadow_blur == null) {
        try glass.paintOverlayGlass(c, r, o.radius, .modal);
    } else {
        const pal = glass.overlayPalette(c.palette);
        const bounds = c.pixels(r);
        const shadow_y = o.shadow_y orelse (if (o.motion == .sheet) @as(f32, 28) else 16);
        const shadow_blur = o.shadow_blur orelse (if (o.motion == .sheet) @as(f32, 84) else 40);
        try glass.overlayShadow(c, r, o.radius, shadow_y, shadow_blur);
        const base = if (o.motion == .sheet) theme.settingsSheetBase(pal) else pal.panel_opaque;
        if (pal.glass_level <= 0.005) {
            try c.border(r, o.radius, theme.withAlpha(base, 1), if (theme.system_high_contrast) pal.border_strong else glass.liquidGlassBorder(pal), 1 / c.scale);
        } else {
            const short = @min(bounds[2], bounds[3]);
            var material = if (o.motion == .sheet) theme.settingsGlass(pal, short, c.scale) else if (!o.dialog_material) blk: {
                // Model sheets use a denser reading surface.
                var surface = theme.settingsGlass(pal, short, c.scale);
                const opacity: f32 = if (pal.dark) 0.72 else 0.68;
                surface.tint = theme.withAlpha(if (pal.dark) pal.panel_opaque else theme.mix(pal.panel_opaque, theme.hex(0xffffff), 0.32), theme.glassTint(opacity, pal.glass_level));
                break :blk surface;
            } else theme.regularGlass(pal, short, c.scale, theme.withAlpha(base, theme.glassTint(if (pal.preset == .graphite) (if (pal.dark) @as(f32, 0.44) else 0.40) else if (pal.dark) 0.38 else 0.34, pal.glass_level)), 0.38, @splat(0));
            glass.shapeModalLens(&material, pal, o.radius, 1.65);
            try c.scene.backdropGlassLens(bounds, o.radius * c.scale, material);
            if (pal.dark) try c.border(r, o.radius, @splat(0), theme.withAlpha(pal.text, 0.16), 1 / c.scale);
        }
    }
    // Dialog press light sits on the dialog glass surface behind foreground controls/text.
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
    if (o.content) |paint| try paint(c, r);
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
            // Critically-soft Liquid Glass glide (ω=20, ζ=0.90, 24px rise -> calm settle) with
            // crystal fade completing ahead of glide settle, while keeping pure translation
            // (sx=1, sy=1) so large multi-card sheets preserve batched TextSurfaceCache runs
            // and zero full-sheet raster masks on Core Animation.
            const dy = (if (want_open) (1 - spring_val) * 24 else (1 - p) * 16) * c.scale;
            const op: f32 = if (want_open) std.math.clamp(p * 1.15, 0, 1) else p;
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
    // Surface choice light (`LIGHT` + soft `GLOW.select`) stays on the popover glass behind foreground content.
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
    try content(c, r);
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

const menu_pad: f32 = 6;
const menu_row_h: f32 = 34;
const menu_row_gap: f32 = 2;
const menu_sep_h: f32 = 11;
const menu_panel_r: f32 = 22;
const menu_row_rad: f32 = 16; // Exact concentric inner pill radius: menu_panel_r - menu_pad = 16
const menu_row_px: f32 = 13;
const menu_icon_size: f32 = 15;
const menu_icon_gap: f32 = 10;
const menu_sub_gap: f32 = 8;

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
        const pad_x = @min(@as(f32, 13), @max(10, anchor.h * 0.39));
        var content = anchor.inset(.symmetric(pad_x, 0));
        const label = if (selected < options.len) options[selected] else "";
        if (selected < options.len) if (icons.mark(selected, label)) |mark| {
            const side: f32 = 13.5;
            try mark.paint(c, rect(content.x, anchor.y + (anchor.h - side) / 2, side, side));
            content.x += side + 7;
            content.w = @max(0, content.w - (side + 7));
        };
        const chev: f32 = 13;
        const ink = glass.buttonInk(pal, .subtle, disabled or selected >= options.len);
        const chev_ink = if (disabled) ink else theme.fade(ink, 0.72);
        var next_open = open.*;
        if (trig.clicked) next_open = !next_open;
        for (c.events.items) |e| if (e.target == id and e.input == .key and e.input.key.code == .down) {
            next_open = true;
        };
        const chev_r = rect(anchor.right() - pad_x - chev, anchor.y + (anchor.h - chev) / 2, chev, chev);
        const chev_rot = try c.tweenInteractive(
            w.childId(id, 0xC4E7),
            if (next_open) 1 else 0,
            if (next_open) 0.18 else 0.14,
            if (next_open) .disclosureOpen else .softEase,
        );
        const chev_first = c.scene.items.items.len;
        try c.icon(.chevron_down, chev_r, chev_ink);
        if (chev_rot > 0.001 and c.scene.items.items.len > chev_first) {
            const angle = chev_rot * std.math.pi;
            const cx = (chev_r.x + chev_r.w * 0.5) * c.scale;
            const cy = (chev_r.y + chev_r.h * 0.5) * c.scale;
            const cs = @cos(angle);
            const sn = @sin(angle);
            c.scene.transformLast(.{ cs, -sn, cx - cs * cx + sn * cy }, .{ sn, cs, cy - sn * cx - cs * cy });
        }
        content.w = @max(0, content.w - (chev + 8));
        try c.labelWeight(content, label, 13, .medium, ink, false);
        open.* = next_open;
    }
    if (options.len == 0) {
        open.* = false;
        return result;
    }
    if (open.* and (escape(c, trap) or outside(c, trap))) open.* = false;
    if (!open.* and !CornerTransition.mounted(c, id)) return result;
    const m = try c.memory(trap);
    const pad: f32 = menu_pad;
    const row_h: f32 = menu_row_h;
    const row_gap: f32 = menu_row_gap;
    const panel_r: f32 = menu_panel_r;
    const row_rad: f32 = menu_row_rad;
    const step_h = row_h + row_gap;
    const max_visible_rows: usize = 8;
    const avail_rows: usize = @intFromFloat(@max(1, @floor((c.viewport.h - 24) / step_h)));
    const rows = @min(options.len, @min(max_visible_rows, avail_rows));
    const scrollable = options.len > rows;
    const sb_pad: f32 = if (scrollable) 7 else 0;
    const min_w: f32 = if (is_select) 188 else 176;
    const max_select_w: f32 = @max(@as(f32, 260), anchor.w);
    var desired_w: f32 = @max(min_w, anchor.w);
    {
        const icons = dropdown_icons orelse DropdownIcons.plain;
        const has_check = selected < options.len;
        for (options, 0..) |opt, i| {
            const lw = (try c.text.measure(opt, .{ .px = 13 * c.scale, .weight = .medium }, 0)).width / c.scale;
            const mark_w: f32 = if (icons.mark(i, opt) != null) menu_icon_size + menu_icon_gap else 0;
            const check_w: f32 = if (has_check) 22 else 0;
            const opt_w = @ceil(pad * 2 + sb_pad + menu_row_px * 2 + mark_w + lw + check_w);
            desired_w = @max(desired_w, if (is_select) @min(max_select_w, opt_w) else opt_w);
        }
    }
    const visible_h = num(rows) * row_h + (if (rows > 1) num(rows - 1) * row_gap else 0);
    const total_h = num(options.len) * row_h + (if (options.len > 1) num(options.len - 1) * row_gap else 0);
    const max_scroll: f32 = @max(0, total_h - visible_h);
    const panel_h = pad * 2 + visible_h;
    const r = if (is_select)
        placePanelGap(c.viewport, anchor, desired_w, panel_h, false, 10)
    else
        placePopover(c.viewport, anchor, desired_w, panel_h);
    const list_clip_r = r.inset(.all(pad));
    const scroll_id = w.childId(trap, 1);
    if (open.* and c.layout.focus_trap != trap) {
        m.index = @min(selected, options.len - 1);
        const init_first: usize = if (scrollable and m.index >= rows)
            @min(options.len - rows, m.index -| (rows / 2))
        else
            0;
        m.first = init_first;
        m.scroll_x = std.math.clamp(num(init_first) * step_h, 0, max_scroll);
        if (c.smooth_scrolls.getPtr(scroll_id)) |ss| ss.* = .{};
    }
    m.index = @min(m.index, options.len - 1);
    m.scroll_x = std.math.clamp(m.scroll_x, 0, max_scroll);
    var scroll_y = m.scroll_x;
    if (open.* and scrollable) {
        const sres = try c.smoothScroll(scroll_id, &m.scroll_x, max_scroll, .{ .hit_rect = r });
        scroll_y = std.math.clamp(sres.snapped, 0, max_scroll);
    } else if (!scrollable) {
        m.scroll_x = 0;
        scroll_y = 0;
    }
    var vis_first: usize = if (scrollable) @min(options.len - 1, @as(usize, @intFromFloat(@max(0, @floor(scroll_y / step_h))))) else 0;
    var vis_end: usize = if (scrollable) @min(options.len, @as(usize, @intFromFloat(@ceil((scroll_y + visible_h) / step_h))) + 1) else options.len;
    for (c.events.items) |e| {
        if (!open.* or c.layout.focus_trap != trap) break;
        switch (e.input) {
            .key => |k| switch (k.code) {
                .tab => for (vis_first..vis_end) |i| {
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
                    if (scrollable) {
                        const row_top = num(m.index) * step_h;
                        const row_bot = row_top + row_h;
                        if (row_top < scroll_y) {
                            scroll_y = row_top;
                        } else if (row_bot > scroll_y + visible_h) {
                            scroll_y = row_bot - visible_h;
                        }
                        scroll_y = std.math.clamp(scroll_y, 0, max_scroll);
                        m.scroll_x = scroll_y;
                        if (c.smooth_scrolls.getPtr(scroll_id)) |ss| {
                            ss.target_y = scroll_y;
                            ss.velocity = 0;
                            ss.motion = .idle;
                        }
                        vis_first = @min(options.len - 1, @as(usize, @intFromFloat(@max(0, @floor(scroll_y / step_h)))));
                        vis_end = @min(options.len, @as(usize, @intFromFloat(@ceil((scroll_y + visible_h) / step_h))) + 1);
                    }
                    _ = c.layout.setFocus(w.childId(id, m.index));
                },
                .enter, .space => {
                    open.* = false;
                    result = .{ .index = m.index, .changed = m.index != selected };
                },
                else => {},
            },
            .move, .down => |p| if (list_clip_r.contains(p)) {
                const offset: usize = @intFromFloat(@max(@as(f32, 0), (p.y - list_clip_r.y + scroll_y) / @max(@as(f32, 1), step_h)));
                m.index = @min(options.len - 1, offset);
            },
            else => {},
        }
        if (e.clicked) for (vis_first..vis_end) |i| {
            if (e.target == w.childId(id, i)) {
                open.* = false;
                result = .{ .index = i, .changed = i != selected };
                break;
            }
        };
    }
    m.first = vis_first;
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
        const prev_wheel = c.layer.wheel;
        if (scrollable) c.layer.wheel = scroll_id;
        defer c.layer.wheel = prev_wheel;
        try c.region(w.childId(trap, 0), r, false, .default);
    }
    const first_item = c.scene.items.items.len;
    const first_clip = c.scene.clips.items.len;
    const row_w = @max(0, r.w - pad * 2 - sb_pad);
    const vis_count = @max(@as(usize, 1), @min(rows, vis_end - vis_first));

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
            const prev_wheel = c.layer.wheel;
            const prev_hit_clip = c.layer.hit_clip;
            if (scrollable) {
                c.layer.wheel = scroll_id;
                c.layer.hit_clip = list_clip_r;
            }
            defer {
                c.layer.wheel = prev_wheel;
                c.layer.hit_clip = prev_hit_clip;
            }
            for (vis_first..vis_end) |i| {
                const tile = rect(r.x + pad, list_clip_r.y + num(i) * step_h - scroll_y, row_w, row_h);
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

                if (scrollable) try c.scene.pushClip(c.pixels(list_clip_r), row_rad * c.scale);
                const active_tile: ?Rect = if ((c.focus_visible or list_clip_r.contains(c.pointer)) and index >= vis_first and index < vis_end)
                    rect(pad, pad + num(index) * step_h, row_w, row_h)
                else
                    null;
                const hl = try c.slidingHighlight(w.childId(id, std.math.maxInt(usize) - 4), active_tile, c.focus_visible);
                if (hl.alpha > 0.01 and !hl.r.isEmpty()) {
                    const hl_r = rect(r.x + hl.r.x, r.y + hl.r.y - scroll_y, hl.r.w, hl.r.h);
                    if (!hl_r.intersect(list_clip_r).isEmpty()) {
                        if (!scrollable) try c.scene.pushClip(c.pixels(list_clip_r), row_rad * c.scale);
                        try glass.paintLiquidMenuHighlight(c, hl_r, row_rad, 0, hl.alpha);
                        if (c.focus_visible) {
                            try c.border(hl_r, row_rad, @splat(0), theme.withAlpha(c.palette.focus, 0.75 * hl.alpha), 1 / c.scale);
                        }
                        if (!scrollable) try c.scene.popClip();
                    }
                }
                const has_sel_stretch = selected < options.len;
                const stretch_right_reserve: f32 = if (has_sel_stretch) menu_row_px + 20 else menu_row_px;
                for (vis_first..vis_end) |i| {
                    const vis_idx = @min(vis_count - 1, i - vis_first);
                    const tile = rect(r.x + pad, list_clip_r.y + num(i) * step_h - scroll_y, row_w, row_h);
                    const row_first = c.scene.items.items.len;
                    const row_clip = c.scene.clips.items.len;
                    var label_r = rect(tile.x + menu_row_px, tile.y, @max(0, tile.w - menu_row_px - stretch_right_reserve), tile.h);
                    const icons = dropdown_icons orelse DropdownIcons.plain;
                    if (icons.mark(i, options[i])) |mark| {
                        try mark.paint(c, rect(label_r.x, tile.y + (row_h - menu_icon_size) / 2, menu_icon_size, menu_icon_size));
                        label_r = label_r.inset(.{ .left = menu_icon_size + menu_icon_gap });
                    }
                    try c.labelWeight(label_r, options[i], 13, if (i == selected) .semibold else .medium, c.palette.text, false);
                    if (i == selected) try c.icon(.check, rect(tile.right() - menu_row_px - 14, tile.y + (row_h - 14) / 2, 14, 14), c.palette.text);
                    t.applyRow(c, r, anchor, vis_idx, vis_count, row_first, row_clip);
                }
                if (scrollable) try c.scene.popClip();
                if (scrollable) try paintMenuScrollbar(c, list_clip_r, r.right(), scroll_y, visible_h, total_h);
                if (t.list_out < 0.999 or @abs(geom.list_ride_y) > 0.05) {
                    c.scene.applyPoseAndOpacity(list_first, list_clip, 0, geom.list_ride_y * c.scale, 1, 1, 0, 0, t.list_out);
                }
            }
        }
        return result;
    }

    try glass.paintOverlayGlass(c, r, panel_r, .dropdown);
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
    if (scrollable) try c.scene.pushClip(c.pixels(list_clip_r), row_rad * c.scale);
    // Borderless sliding neutral pill highlight (`GlassMenu` `data-[highlighted]:bg-current/10`).
    const active_tile: ?Rect = if ((c.focus_visible or list_clip_r.contains(c.pointer)) and index >= vis_first and index < vis_end)
        rect(pad, pad + num(index) * step_h, row_w, row_h)
    else
        null;
    const hl = try c.slidingHighlight(w.childId(id, std.math.maxInt(usize) - 4), active_tile, c.focus_visible);
    if (hl.alpha > 0.01 and !hl.r.isEmpty()) {
        const hl_r = rect(r.x + hl.r.x, r.y + hl.r.y - scroll_y, hl.r.w, hl.r.h);
        if (!hl_r.intersect(list_clip_r).isEmpty()) {
            if (!scrollable) try c.scene.pushClip(c.pixels(list_clip_r), row_rad * c.scale);
            try glass.paintLiquidMenuHighlight(c, hl_r, row_rad, 0, hl.alpha);
            if (c.focus_visible) {
                try c.border(hl_r, row_rad, @splat(0), theme.withAlpha(c.palette.focus, 0.75 * hl.alpha), 1 / c.scale);
            }
            if (!scrollable) try c.scene.popClip();
        }
    }
    const has_sel = selected < options.len;
    {
        const prev_wheel = c.layer.wheel;
        const prev_hit_clip = c.layer.hit_clip;
        if (scrollable) {
            c.layer.wheel = scroll_id;
            c.layer.hit_clip = list_clip_r;
        }
        defer {
            c.layer.wheel = prev_wheel;
            c.layer.hit_clip = prev_hit_clip;
        }
        for (vis_first..vis_end) |i| {
            const vis_idx = @min(vis_count - 1, i - vis_first);
            const tile = rect(r.x + pad, list_clip_r.y + num(i) * step_h - scroll_y, row_w, row_h);
            const row_id = w.childId(id, i);
            if (open.*) try c.region(row_id, tile, true, .pointer);
            const row_first = c.scene.items.items.len;
            const row_clip = c.scene.clips.items.len;
            const right_reserve: f32 = if (has_sel) menu_row_px + 20 else menu_row_px;
            var label = rect(tile.x + menu_row_px, tile.y, @max(0, tile.w - menu_row_px - right_reserve), tile.h);
            const icons = dropdown_icons orelse DropdownIcons.plain;
            if (icons.mark(i, options[i])) |mark| {
                try mark.paint(c, rect(label.x, tile.y + (row_h - menu_icon_size) / 2, menu_icon_size, menu_icon_size));
                label = label.inset(.{ .left = menu_icon_size + menu_icon_gap });
            }
            try c.labelWeight(label, options[i], 13, if (i == selected) .semibold else .medium, c.palette.text, false);
            if (i == selected) try c.icon(.check, rect(tile.right() - menu_row_px - 14, tile.y + (row_h - 14) / 2, 14, 14), c.palette.text);
            t.applyRow(c, r, anchor, vis_idx, vis_count, row_first, row_clip);
        }
    }
    if (scrollable) try c.scene.popClip();
    if (scrollable) try paintMenuScrollbar(c, list_clip_r, r.right(), scroll_y, visible_h, total_h);
    t.apply(c, r, anchor, first_item, first_clip);
    return result;
}
fn paintMenuScrollbar(c: *C, list_r: Rect, r_right: f32, scroll_y: f32, visible_h: f32, total_h: f32) !void {
    if (total_h <= visible_h + 0.5 or list_r.h < 36) return;
    // Stay strictly inside the straight vertical wall of the R=22 rounded menu panel.
    const corner_inset: f32 = 12;
    const track_top = list_r.y + corner_inset;
    const track_h = @max(12, list_r.h - corner_inset * 2);
    const ratio = std.math.clamp(visible_h / total_h, 0.14, 1.0);
    const thumb_h = @min(track_h, @max(@as(f32, 24), track_h * ratio));
    const frac = std.math.clamp(scroll_y / @max(1, total_h - visible_h), 0, 1);
    const thumb_y = track_top + (track_h - thumb_h) * frac;
    const thumb_col = if (c.palette.dark) theme.rgba(255, 255, 255, 0.28) else theme.rgba(15, 23, 42, 0.22);
    try c.box(rect(r_right - 6.5, thumb_y, 3, thumb_h), 1.5, thumb_col);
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
    checked: bool = false,
    children: []const RichMenuItem = &.{},
};

pub const RichMenuOptions = struct {
    min_width: f32 = 176,
    keep_selection: bool = false,
    opened_this_frame: bool = false,
    stagger_rows: bool = true,
};

pub const SubMenuResult = struct {
    index: usize,
    sub_index: ?usize = null,
    changed: bool = false,
};

const RichMenuMetrics = struct {
    w: f32,
    h: f32,
    icon_col: f32 = 0,
    shortcut_col: f32 = 0,

    const glyph_space = 22;
    const shortcut_gap = 12;

    fn paintRow(self: RichMenuMetrics, c: *C, tile: Rect, it: RichMenuItem) !void {
        const base_ink = if (it.danger) c.palette.danger else c.palette.text;
        const ink = if (it.enabled) base_ink else theme.withAlpha(base_ink, base_ink[3] * 0.40);
        const tx_start = tile.x + menu_row_px;
        if (it.icon) |ic| {
            try c.icon(ic, rect(tx_start, tile.y + (menu_row_h - menu_icon_size) / 2, menu_icon_size, menu_icon_size), ink);
        }
        const tx = tx_start + self.icon_col;
        const shortcut_col_w = @min(self.shortcut_col, @max(0, tile.right() - menu_row_px - tx));
        const right_w: f32 = if (it.children.len > 0 or it.checked)
            glyph_space
        else if (it.shortcut.len > 0)
            shortcut_col_w + shortcut_gap
        else
            0;
        try c.labelWeight(rect(tx, tile.y, @max(0, tile.right() - menu_row_px - right_w - tx), tile.h), it.label, 13, .medium, ink, false);
        if (it.children.len > 0) {
            try c.icon(.chevron_right, rect(tile.right() - menu_row_px - 13, tile.y + (menu_row_h - 13) / 2, 13, 13), theme.withAlpha(ink, ink[3] * 0.52));
        } else if (it.checked) {
            try c.icon(.check, rect(tile.right() - menu_row_px - 14, tile.y + (menu_row_h - 14) / 2, 14, 14), ink);
        } else if (it.shortcut.len > 0 and shortcut_col_w > 0) {
            const sc_ink = theme.withAlpha(ink, ink[3] * 0.48);
            try c.labelStyled(rect(tile.right() - menu_row_px - shortcut_col_w, tile.y, shortcut_col_w, tile.h), it.shortcut, .{ .px = 12, .color = sc_ink, .align_x = .right });
        }
    }
};

fn measureRichMenu(c: *C, items: []const RichMenuItem, min_w: f32) !RichMenuMetrics {
    var metrics = RichMenuMetrics{ .w = min_w, .h = menu_pad * 2 };
    var plain_w: f32 = 0;
    var shortcut_label_w: f32 = 0;
    for (items, 0..) |it, i| {
        if (it.icon != null) metrics.icon_col = menu_icon_size + menu_icon_gap;
        if (i > 0) metrics.h += if (it.separator_before) menu_sep_h else menu_row_gap;
        metrics.h += menu_row_h;
        const lw = (try c.text.measure(it.label, .{ .px = 13 * c.scale, .weight = .medium }, 0)).width / c.scale;
        if (it.children.len > 0 or it.checked) {
            plain_w = @max(plain_w, lw + RichMenuMetrics.glyph_space);
        } else if (it.shortcut.len > 0) {
            const sw = (try c.text.measure(it.shortcut, .{ .px = 12 * c.scale }, 0)).width / c.scale;
            metrics.shortcut_col = @max(metrics.shortcut_col, 32, @ceil(sw) + 2);
            shortcut_label_w = @max(shortcut_label_w, lw);
        } else {
            plain_w = @max(plain_w, lw);
        }
    }
    // The widest shortcut and widest label sharing its column can belong to different rows.
    const paired_w = if (metrics.shortcut_col == 0) 0 else shortcut_label_w + RichMenuMetrics.shortcut_gap + metrics.shortcut_col;
    metrics.w = @ceil(@max(min_w, menu_pad * 2 + menu_row_px * 2 + metrics.icon_col + @max(plain_w, paired_w)));
    return metrics;
}

fn richMenuRowY(items: []const RichMenuItem, target_idx: usize) f32 {
    var y: f32 = menu_pad;
    for (items, 0..) |it, i| {
        if (i > 0) y += if (it.separator_before) menu_sep_h else menu_row_gap;
        if (i == target_idx) return y;
        y += menu_row_h;
    }
    return y;
}

fn placeSubmenu(view: Rect, parent_r: Rect, row_y: f32, sub_w: f32, sub_h: f32) struct { r: Rect, on_left: bool } {
    const margin: f32 = 6;
    const w_fit = @min(sub_w, @max(80, view.w - margin * 2));
    const h_fit = @min(sub_h, @max(46, view.h - margin * 2));
    const right_x = parent_r.right() + menu_sub_gap;
    const left_x = parent_r.x - menu_sub_gap - w_fit;
    const on_left = (right_x + w_fit > view.right() - margin) and (left_x >= view.x + margin);
    const sx = if (on_left)
        std.math.clamp(left_x, view.x + margin, @max(view.x + margin, view.right() - margin - w_fit))
    else
        std.math.clamp(right_x, view.x + margin, @max(view.x + margin, view.right() - margin - w_fit));
    const sy = std.math.clamp(row_y - menu_pad, view.y + margin, @max(view.y + margin, view.bottom() - margin - h_fit));
    return .{ .r = rect(sx, sy, w_fit, h_fit), .on_left = on_left };
}

fn pointInTriangle(p: Point, a: Point, b: Point, d: Point) bool {
    const s1 = (p.x - b.x) * (a.y - b.y) - (a.x - b.x) * (p.y - b.y);
    const s2 = (p.x - d.x) * (b.y - d.y) - (b.x - d.x) * (p.y - d.y);
    const s3 = (p.x - a.x) * (d.y - a.y) - (d.x - a.x) * (p.y - a.y);
    const has_neg = (s1 < 0) or (s2 < 0) or (s3 < 0);
    const has_pos = (s1 > 0) or (s2 > 0) or (s3 > 0);
    return !(has_neg and has_pos);
}

/// Pure safe-triangle check for cascading menus: returns true while the pointer is
/// gliding diagonally from a parent menu row toward its open submenu panel.
pub fn inSubmenuSafeTriangle(prev: Point, cur: Point, parent_r: Rect, sub_r: Rect, on_left: bool) bool {
    const dir: f32 = if (on_left) -1 else 1;
    if ((cur.x - prev.x) * dir < -1.0) return false;
    const band = @min(@as(f32, 90), @max(@as(f32, 56), parent_r.w * 0.45));
    const in_exit_band = if (on_left) cur.x <= parent_r.x + band else cur.x >= parent_r.right() - band;
    if (!in_exit_band) return false;
    const near_x = if (on_left) sub_r.right() else sub_r.x;
    const top_c = Point{ .x = near_x, .y = sub_r.y - 8 };
    const bot_c = Point{ .x = near_x, .y = sub_r.bottom() + 8 };
    return pointInTriangle(cur, prev, top_c, bot_c);
}

/// Liquid Glass context menu supporting section dividers, disabled rows, right-aligned
/// shortcut labels, sliding pill highlight, keyboard navigation, and selection preservation.
pub fn richContextMenu(c: *C, id: u64, anchor: Rect, items: []const RichMenuItem, open: *bool, opts: RichMenuOptions) !w.IndexResult {
    const res = try richContextMenuWithSub(c, id, anchor, items, open, opts);
    return .{
        .index = res.index,
        .changed = res.changed and res.sub_index == null,
    };
}

/// Liquid Glass context menu with first-class cascading submenus (`RichMenuItem.children`),
/// safe-triangle hover stability, and keyboard `Right`/`Left` navigation.
pub fn richContextMenuWithSub(c: *C, id: u64, anchor: Rect, items: []const RichMenuItem, open: *bool, opts: RichMenuOptions) !SubMenuResult {
    var result = SubMenuResult{ .index = items.len, .sub_index = null, .changed = false };
    const trap = blocker(id);
    const sub_mem_key = w.childId(id, 0x50B1);
    const sub_anim_key = w.childId(id, 0x50B2);
    const sub_hl_key = w.childId(id, 0x50B3);
    const sub_id_base = w.childId(id, 0x50B4);

    if (open.* and (escape(c, trap) or (!opts.opened_this_frame and outside(c, trap)))) {
        open.* = false;
        c.requestFrame();
    }
    if (items.len == 0) {
        open.* = false;
        return result;
    }

    const metrics = try measureRichMenu(c, items, opts.min_width);
    const r = placePopover(c.viewport, anchor, metrics.w, metrics.h);

    // Snapshot previous state before any map-growing memory insertions.
    var sel_index: usize = (try c.memory(id)).index;
    var sub_open: bool = false;
    var sub_parent_idx: usize = items.len;
    var sub_sel_idx: usize = 0;
    var prev_ptr = c.pointer;
    var safe_since: f64 = 0;
    {
        const sm = try c.memory(sub_mem_key);
        sub_open = sm.flag;
        sub_parent_idx = sm.index;
        sub_sel_idx = sm.first;
        prev_ptr = if (sm.seen + 1 == c.serial) .{ .x = sm.ctx_menu_x, .y = sm.ctx_menu_y } else c.pointer;
        safe_since = sm.stamp;
    }

    if (!open.*) {
        sub_open = false;
    } else {
        if (sel_index >= items.len or !items[sel_index].enabled) {
            sel_index = items.len;
            for (items, 0..) |it, i| {
                if (it.enabled) {
                    sel_index = i;
                    break;
                }
            }
        }
        if (sub_open and (sub_parent_idx >= items.len or !items[sub_parent_idx].enabled or items[sub_parent_idx].children.len == 0)) {
            sub_open = false;
        }
        // Compute current open submenu rect for safe-triangle & pointer hit testing.
        var open_sub_r: Rect = .{};
        var open_sub_left = false;
        if (sub_open) {
            const sub_items = items[sub_parent_idx].children;
            const sub_m = try measureRichMenu(c, sub_items, 152);
            const placed = placeSubmenu(c.viewport, r, r.y + richMenuRowY(items, sub_parent_idx), sub_m.w, sub_m.h);
            open_sub_r = placed.r;
            open_sub_left = placed.on_left;
            if (sub_sel_idx >= sub_items.len or !sub_items[sub_sel_idx].enabled) {
                sub_sel_idx = sub_items.len;
                for (sub_items, 0..) |cit, ci| {
                    if (cit.enabled) {
                        sub_sel_idx = ci;
                        break;
                    }
                }
            }
        }

        for (c.events.items) |e| {
            if (e.input == .key and c.layout.focus_trap == trap) switch (e.input.key.code) {
                .down => {
                    if (sub_open and sub_parent_idx < items.len and items[sub_parent_idx].children.len > 0) {
                        const sub_items = items[sub_parent_idx].children;
                        var step: usize = 0;
                        var next = if (sub_sel_idx < sub_items.len) sub_sel_idx else sub_items.len - 1;
                        while (step < sub_items.len) : (step += 1) {
                            next = (next + 1) % sub_items.len;
                            if (sub_items[next].enabled) {
                                sub_sel_idx = next;
                                _ = c.layout.setFocus(w.childId(sub_id_base, next));
                                break;
                            }
                        }
                    } else {
                        var step: usize = 0;
                        var next = if (sel_index < items.len) sel_index else items.len - 1;
                        while (step < items.len) : (step += 1) {
                            next = (next + 1) % items.len;
                            if (items[next].enabled) {
                                sel_index = next;
                                _ = c.layout.setFocus(w.childId(id, next));
                                break;
                            }
                        }
                    }
                },
                .up => {
                    if (sub_open and sub_parent_idx < items.len and items[sub_parent_idx].children.len > 0) {
                        const sub_items = items[sub_parent_idx].children;
                        var step: usize = 0;
                        var prev = if (sub_sel_idx < sub_items.len) sub_sel_idx else 0;
                        while (step < sub_items.len) : (step += 1) {
                            prev = (prev + sub_items.len - 1) % sub_items.len;
                            if (sub_items[prev].enabled) {
                                sub_sel_idx = prev;
                                _ = c.layout.setFocus(w.childId(sub_id_base, prev));
                                break;
                            }
                        }
                    } else {
                        var step: usize = 0;
                        var prev = if (sel_index < items.len) sel_index else 0;
                        while (step < items.len) : (step += 1) {
                            prev = (prev + items.len - 1) % items.len;
                            if (items[prev].enabled) {
                                sel_index = prev;
                                _ = c.layout.setFocus(w.childId(id, prev));
                                break;
                            }
                        }
                    }
                },
                .right => {
                    if (!sub_open and sel_index < items.len and items[sel_index].enabled and items[sel_index].children.len > 0) {
                        sub_open = true;
                        sub_parent_idx = sel_index;
                        sub_sel_idx = 0;
                        for (items[sel_index].children, 0..) |cit, ci| {
                            if (cit.enabled) {
                                sub_sel_idx = ci;
                                break;
                            }
                        }
                        _ = c.layout.setFocus(w.childId(sub_id_base, sub_sel_idx));
                        c.requestFrame();
                    }
                },
                .left => {
                    if (sub_open) {
                        sub_open = false;
                        if (sub_parent_idx < items.len) {
                            sel_index = sub_parent_idx;
                            _ = c.layout.setFocus(w.childId(id, sel_index));
                        }
                        c.requestFrame();
                    }
                },
                .enter, .space => {
                    if (sub_open and sub_parent_idx < items.len) {
                        const sub_items = items[sub_parent_idx].children;
                        if (sub_sel_idx < sub_items.len and sub_items[sub_sel_idx].enabled) {
                            open.* = false;
                            sub_open = false;
                            result = .{ .index = sub_parent_idx, .sub_index = sub_sel_idx, .changed = true };
                            c.requestFrame();
                            break;
                        }
                    } else if (sel_index < items.len and items[sel_index].enabled) {
                        if (items[sel_index].children.len > 0) {
                            sub_open = true;
                            sub_parent_idx = sel_index;
                            sub_sel_idx = 0;
                            for (items[sel_index].children, 0..) |cit, ci| {
                                if (cit.enabled) {
                                    sub_sel_idx = ci;
                                    break;
                                }
                            }
                            _ = c.layout.setFocus(w.childId(sub_id_base, sub_sel_idx));
                            c.requestFrame();
                        } else {
                            open.* = false;
                            result = .{ .index = sel_index, .sub_index = null, .changed = true };
                            c.requestFrame();
                            break;
                        }
                    }
                },
                else => {},
            };
            if (e.input == .up and e.clicked) {
                var handled_click = false;
                if (sub_open and sub_parent_idx < items.len) {
                    const sub_items = items[sub_parent_idx].children;
                    for (sub_items, 0..) |cit, ci| {
                        if (cit.enabled and e.target == w.childId(sub_id_base, ci)) {
                            open.* = false;
                            sub_open = false;
                            result = .{ .index = sub_parent_idx, .sub_index = ci, .changed = true };
                            c.requestFrame();
                            handled_click = true;
                            break;
                        }
                    }
                }
                if (handled_click) break;
                for (items, 0..) |it, i| {
                    if (it.enabled and e.target == w.childId(id, i)) {
                        if (it.children.len > 0) {
                            sub_open = !(sub_open and sub_parent_idx == i);
                            sub_parent_idx = i;
                            sub_sel_idx = 0;
                            sel_index = i;
                            c.requestFrame();
                        } else {
                            open.* = false;
                            sub_open = false;
                            result = .{ .index = i, .sub_index = null, .changed = true };
                            c.requestFrame();
                        }
                        break;
                    }
                }
            }
            if (e.input == .move) {
                const moved_pt = e.input.move;
                var in_sub_row = false;
                if (sub_open and sub_parent_idx < items.len) {
                    const sub_items = items[sub_parent_idx].children;
                    for (sub_items, 0..) |cit, ci| {
                        if (cit.enabled and e.target == w.childId(sub_id_base, ci)) {
                            sub_sel_idx = ci;
                            in_sub_row = true;
                            safe_since = 0;
                            break;
                        }
                    }
                }
                if (!in_sub_row) {
                    for (items, 0..) |it, i| {
                        if (it.enabled and e.target == w.childId(id, i)) {
                            if (sub_open and sub_parent_idx != i and !open_sub_r.isEmpty()) {
                                const guarded = inSubmenuSafeTriangle(prev_ptr, moved_pt, r, open_sub_r, open_sub_left);
                                if (guarded) {
                                    if (safe_since == 0) safe_since = c.now;
                                    if (c.now - safe_since < 0.90) {
                                        c.scheduleWake(0.08);
                                        break;
                                    }
                                }
                            }
                            safe_since = 0;
                            sel_index = i;
                            if (it.children.len > 0) {
                                if (!sub_open or sub_parent_idx != i) {
                                    sub_open = true;
                                    sub_parent_idx = i;
                                    sub_sel_idx = 0;
                                    c.requestFrame();
                                }
                            } else if (sub_open) {
                                sub_open = false;
                                c.requestFrame();
                            }
                            break;
                        }
                    }
                }
            }
        }
    }

    // Persist updated state before sampling transitions (which can grow `c.state`).
    {
        const m_save = try c.memory(id);
        m_save.index = sel_index;
    }
    {
        const sm_save = try c.memory(sub_mem_key);
        sm_save.flag = sub_open;
        sm_save.index = sub_parent_idx;
        sm_save.first = sub_sel_idx;
        sm_save.ctx_menu_x = c.pointer.x;
        sm_save.ctx_menu_y = c.pointer.y;
        sm_save.stamp = safe_since;
    }

    const t = try CornerTransition.sampleMode(c, id, open.*, .grow) orelse {
        if (c.state.getPtr(sub_anim_key)) |sa| {
            sa.flag = false;
            sa.tween = null;
        }
        return result;
    };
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
    try glass.paintOverlayGlass(c, r, menu_panel_r, .dropdown);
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
    if (rich_light.active()) try glass.paintPressLight(c, r, menu_panel_r, rich_light);

    // Compute parent row rects & active highlight (keeps parent trigger highlighted while its submenu is open).
    var active_tile: ?Rect = null;
    var active_danger: bool = false;
    var y = r.y + menu_pad;
    for (items, 0..) |it, i| {
        if (i > 0) y += if (it.separator_before) menu_sep_h else menu_row_gap;
        const tile = rect(r.x + menu_pad, y, r.w - menu_pad * 2, menu_row_h);
        const row_id = w.childId(id, i);
        if (open.*) try c.region(row_id, tile, it.enabled, if (it.enabled) .pointer else .default);
        const row_hovered = it.enabled and ((c.hovered == row_id) or (c.focus_visible and !sub_open and (c.layout.focused == row_id or sel_index == i)));
        if (row_hovered) {
            active_tile = rect(menu_pad, y - r.y, r.w - menu_pad * 2, menu_row_h);
            active_danger = it.danger;
        }
        y += menu_row_h;
    }
    if (active_tile == null and sub_open and sub_parent_idx < items.len and items[sub_parent_idx].enabled) {
        const sub_y = richMenuRowY(items, sub_parent_idx);
        active_tile = rect(menu_pad, sub_y, r.w - menu_pad * 2, menu_row_h);
        active_danger = items[sub_parent_idx].danger;
    }

    const hl = try c.slidingHighlight(w.childId(id, std.math.maxInt(usize) - 4), active_tile, c.focus_visible);
    if (hl.alpha > 0.01 and !hl.r.isEmpty()) {
        const hl_r = rect(r.x + hl.r.x, r.y + hl.r.y, hl.r.w, hl.r.h);
        try glass.paintLiquidMenuHighlight(c, hl_r, menu_row_rad, if (active_danger) 1 else 0, hl.alpha);
        if (c.focus_visible and !sub_open) {
            try c.border(hl_r, menu_row_rad, @splat(0), theme.withAlpha(c.palette.focus, 0.75 * hl.alpha), 1 / c.scale);
        }
    }

    const sep_inset: f32 = menu_pad + menu_row_px;

    y = r.y + menu_pad;
    for (items, 0..) |it, i| {
        if (i > 0) {
            if (it.separator_before) {
                try c.divider(rect(r.x + sep_inset, y + 5, @max(0, r.w - sep_inset * 2), 1));
                y += menu_sep_h;
            } else {
                y += menu_row_gap;
            }
        }
        const tile = rect(r.x + menu_pad, y, r.w - menu_pad * 2, menu_row_h);
        const row_first = c.scene.items.items.len;
        const row_clip = c.scene.clips.items.len;
        try metrics.paintRow(c, tile, it);
        if (opts.stagger_rows) t.applyRow(c, r, anchor, i, items.len, row_first, row_clip);
        y += menu_row_h;
    }
    t.apply(c, r, anchor, first_item, first_clip);

    // Cascading Liquid Glass Submenu panel (`GlassMenuSubContent`).
    const want_sub = open.* and sub_open and sub_parent_idx < items.len and items[sub_parent_idx].children.len > 0;
    var render_sub_idx: usize = sub_parent_idx;
    var sub_p: f32 = 0;
    {
        const sa = try c.memory(sub_anim_key);
        if (want_sub) {
            const switched = !sa.flag or sa.index != sub_parent_idx;
            sa.index = sub_parent_idx;
            sa.flag = true;
            if (switched or sa.tween == null) {
                const start_v: f64 = if (c.instant_transition or c.serial <= 1) 1 else 0;
                const dur: f64 = if (start_v >= 1) 0 else if (c.scheduler.reduce_motion) 0.12 else 0.15;
                sa.tween = core.motion.Tween.init(start_v, 1, dur, if (c.scheduler.reduce_motion) .easeOut else core.motion.cubicBezier(0.23, 1.0, 0.32, 1.0));
            } else if (sa.tween.?.to != 1) {
                sa.tween.?.retargetProportional(1, if (c.scheduler.reduce_motion) 0.12 else 0.15, 0.04, if (c.scheduler.reduce_motion) .easeOut else core.motion.cubicBezier(0.23, 1.0, 0.32, 1.0));
            }
            const step_dt: f64 = if (switched) @min(c.dt, 1.0 / 60.0) else c.dt;
            if (c.instant_transition) sa.tween.?.snap() else _ = sa.tween.?.step(step_dt);
            if (sa.tween.?.active) c.animate();
            sub_p = @floatCast(std.math.clamp(sa.tween.?.value, 0, 1));
            render_sub_idx = sa.index;
        } else if (sa.flag and sa.tween != null and sa.index < items.len and items[sa.index].children.len > 0) {
            const flipping = sa.tween.?.to != 0;
            if (flipping) {
                sa.tween.?.retargetProportional(0, if (c.scheduler.reduce_motion) 0.10 else 0.10, 0.03, .easeIn);
            }
            const step_dt: f64 = if (flipping) @min(c.dt, 1.0 / 60.0) else c.dt;
            if (c.instant_transition or !open.*) sa.tween.?.snap() else _ = sa.tween.?.step(step_dt);
            sub_p = @floatCast(std.math.clamp(sa.tween.?.value, 0, 1));
            render_sub_idx = sa.index;
            if (sub_p <= 0.004) {
                sa.flag = false;
                sa.tween = null;
                sub_p = 0;
            } else if (sa.tween.?.active) {
                c.animate();
            }
        }
    }

    if (sub_p > 0.004 and render_sub_idx < items.len and items[render_sub_idx].children.len > 0) {
        const sub_items = items[render_sub_idx].children;
        const sub_m = try measureRichMenu(c, sub_items, 152);
        const placed = placeSubmenu(c.viewport, r, r.y + richMenuRowY(items, render_sub_idx), sub_m.w, sub_m.h);
        const sub_r = placed.r;
        const sub_first = c.scene.items.items.len;
        const sub_clip = c.scene.clips.items.len;
        if (want_sub) try c.region(w.childId(trap, 1), sub_r, false, .default);
        try glass.paintOverlayGlass(c, sub_r, menu_panel_r, .dropdown);

        var sub_active_tile: ?Rect = null;
        var sub_active_danger = false;
        var sy = sub_r.y + menu_pad;
        for (sub_items, 0..) |cit, ci| {
            if (ci > 0) sy += if (cit.separator_before) menu_sep_h else menu_row_gap;
            const ctile = rect(sub_r.x + menu_pad, sy, sub_r.w - menu_pad * 2, menu_row_h);
            const crow_id = w.childId(sub_id_base, ci);
            if (want_sub) try c.region(crow_id, ctile, cit.enabled, if (cit.enabled) .pointer else .default);
            if (cit.enabled and ((c.hovered == crow_id) or (c.focus_visible and (c.layout.focused == crow_id or sub_sel_idx == ci)))) {
                sub_active_tile = rect(menu_pad, sy - sub_r.y, sub_r.w - menu_pad * 2, menu_row_h);
                sub_active_danger = cit.danger;
            }
            sy += menu_row_h;
        }
        const sub_hl = try c.slidingHighlight(sub_hl_key, sub_active_tile, c.focus_visible);
        if (sub_hl.alpha > 0.01 and !sub_hl.r.isEmpty()) {
            const shl_r = rect(sub_r.x + sub_hl.r.x, sub_r.y + sub_hl.r.y, sub_hl.r.w, sub_hl.r.h);
            try glass.paintLiquidMenuHighlight(c, shl_r, menu_row_rad, if (sub_active_danger) 1 else 0, sub_hl.alpha);
            if (c.focus_visible) {
                try c.border(shl_r, menu_row_rad, @splat(0), theme.withAlpha(c.palette.focus, 0.75 * sub_hl.alpha), 1 / c.scale);
            }
        }
        sy = sub_r.y + menu_pad;
        for (sub_items, 0..) |cit, ci| {
            if (ci > 0) {
                if (cit.separator_before) {
                    try c.divider(rect(sub_r.x + sep_inset, sy + 5, @max(0, sub_r.w - sep_inset * 2), 1));
                    sy += menu_sep_h;
                } else {
                    sy += menu_row_gap;
                }
            }
            const ctile = rect(sub_r.x + menu_pad, sy, sub_r.w - menu_pad * 2, menu_row_h);
            try sub_m.paintRow(c, ctile, cit);
            sy += menu_row_h;
        }
        if (sub_p < 0.999) {
            const rm = c.scheduler.reduce_motion;
            const sc: f32 = if (rm) 1 else 0.97 + 0.03 * sub_p;
            const dx: f32 = if (rm) 0 else (1 - sub_p) * (if (placed.on_left) @as(f32, 4) else -4) * c.scale;
            const px = (if (placed.on_left) sub_r.right() else sub_r.x) * c.scale;
            const py = (sub_r.y + menu_pad + menu_row_h * 0.5) * c.scale;
            c.scene.applyPoseAndOpacity(sub_first, sub_clip, dx, 0, sc, sc, px, py, sub_p);
        }
    }
    return result;
}
pub fn tooltip(c: *C, anchor: Rect, s: []const u8) !void {
    if (s.len == 0) return;
    const measured = try c.text.measure(s, .{ .px = 12 * c.scale }, 0);
    const r = placePopover(c.viewport, anchor, measured.width / c.scale + 16, 28);
    const tip_id = std.hash.Wyhash.hash(0x544f4f4c544950, s);
    const prev_seen = if (c.state.get(tip_id)) |prev| prev.seen else 0;
    const fresh = prev_seen == 0 or prev_seen + 1 < c.serial;
    const mem = try c.memory(tip_id);
    const rm = c.scheduler.reduce_motion;
    if (fresh or mem.tween == null) {
        mem.tween = @import("core").motion.Tween.init(if (rm or c.instant_transition) 1 else 0, 1, 0.14, .disclosureOpen);
    }
    const tw = &mem.tween.?;
    const tip_dt: f64 = if (fresh) @min(c.dt, 1.0 / 60.0) else c.dt;
    if (rm or c.instant_transition) tw.snap() else if (!c.paused()) _ = tw.step(tip_dt);
    const p: f32 = std.math.clamp(@as(f32, @floatCast(tw.value)), 0, 1);
    try c.pushOverlay(null, false);
    defer c.popOverlay();
    c.layer.topmost = true;
    c.layer.interactive = false;
    if (tw.active) c.animate();
    try w.glassCard(c, r, .{ .radius = 8 });
    if (c.palette.glass_level > 0.005 and !theme.system_high_contrast) {
        const clear_u = theme.glassClearMix(c.palette.glass_level);
        const sheen = if (c.palette.dark) theme.rgba(255, 255, 255, 0.08 * (1.0 - clear_u)) else theme.rgba(255, 255, 255, 0.42 * (1.0 - clear_u));
        const edge = if (c.palette.dark) theme.rgba(255, 255, 255, 0.18) else theme.rgba(255, 255, 255, 0.72);
        try glass.paintGlassOpticalSheen(c, r, 8, sheen, edge);
    }
    try c.label(r.inset(.symmetric(6, 0)), s, 12, c.palette.text, true);
    if (p < 0.999) {
        const above = r.y + r.h * 0.5 < anchor.y + anchor.h * 0.5;
        c.layer.opacity = p;
        c.layer.offset_y = if (rm) 0 else (1 - p) * (if (above) @as(f32, 4) else -4);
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

test "rich menus measure shortcut and label columns across rows" {
    const t = std.testing;
    const tester = try @import("tester.zig").Tester.init(t.allocator, 640, 360, false);
    defer tester.deinit();
    const long = "Open in a separate workspace";
    const chord = "Ctrl+Alt+Shift+Enter";
    const mixed = try measureRichMenu(tester.ctx, &.{
        .{ .label = long, .shortcut = "F2" },
        .{ .label = "Go", .shortcut = chord },
    }, 0);
    const paired = try measureRichMenu(tester.ctx, &.{.{ .label = long, .shortcut = chord }}, 0);
    try t.expectEqual(paired.w, mixed.w);
    const checked = try measureRichMenu(tester.ctx, &.{.{ .label = "Go", .checked = true, .shortcut = chord }}, 0);
    try t.expectEqual(0, checked.shortcut_col);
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

test "glassModal dims the full viewport behind sheets and dialogs and honors accessibility" {
    const t = std.testing;
    const c = try C.init(t.allocator, null);
    defer c.deinit();
    const prior = theme.system_high_contrast;
    defer theme.system_high_contrast = prior;
    var frame: f64 = 0;
    for ([_]ModalMotion{ .sheet, .dialog }) |motion| {
        for (0..3) |mode| {
            frame += 1;
            theme.system_high_contrast = mode == 2;
            c.palette = theme.palette(.spring_missive, false);
            c.palette.glass_level = if (mode == 1) 0 else 1;
            try c.beginFrame(640, 480, 1, frame);
            _ = try glassModal(c, c.viewport, rect(48, 36, 544, 408), .{ .motion = motion, .dialog_material = motion == .dialog });
            const items = c.root.children.items[0].scene.items.items;
            try t.expectEqual(glass.modalScrim(c.palette), items[0].i.color);
            try t.expectEqual(c.pixels(c.viewport), items[0].i.rect);
            const face = items[items.len - 1];
            if (mode == 0) {
                try t.expectEqual(@as(u64, 1), face.effect);
                try t.expect(face.blur >= 15 and face.i.color[3] >= 0.49);
            } else {
                for (items) |it| try t.expectEqual(@as(u64, 0), it.effect);
                try t.expectEqual(@as(f32, 1), face.i.color[3]);
            }
            _ = try c.finishFrame(false);
        }
    }
}

test "glassModal sheet caps first-frame dt after long idle on both open and close and settles to 0 FPS" {
    const t = std.testing;
    const Fixture = struct {
        open: bool = false,
        fn paint(ctx: *C, vp: Rect) !void {
            const f: *@This() = @ptrCast(@alignCast(ctx.user_data.?));
            _ = try glassModal(ctx, vp, rect(24, 24, 352, 272), .{
                .id = 444,
                .open = &f.open,
                .motion = .sheet,
            });
        }
    };
    const tester = try @import("tester.zig").Tester.init(t.allocator, 400, 320, false);
    defer tester.deinit();
    var f = Fixture{};
    tester.setView(Fixture.paint, &f);
    try tester.frame();
    try tester.frame();
    try t.expectEqual(@as(u32, 0), tester.ctx.animationRate());

    // Simulate a 5-second idle period before opening Settings sheet.
    f.open = true;
    try tester.advance(5000);
    const anim_id = w.childId(444, std.math.maxInt(usize) - 2);
    const mem_open = tester.ctx.state.getPtr(anim_id) orelse return error.MissingSheetAnim;
    try t.expect(mem_open.tween.?.active and mem_open.tween.?.value < 0.65);
    try t.expect(mem_open.spring.?.active and mem_open.spring.?.value < 0.35);
    try t.expect(tester.ctx.animationRate() > 0);

    // Settle cleanly to 0 FPS.
    for (0..40) |_| try tester.advance(16);
    try t.expectEqual(@as(u32, 0), tester.ctx.animationRate());
    try t.expectApproxEqAbs(@as(f64, 1.0), tester.ctx.state.getPtr(anim_id).?.tween.?.value, 0.001);

    // Simulate another 5-second idle period before closing Settings sheet.
    f.open = false;
    try tester.advance(5000);
    const mem_close = tester.ctx.state.getPtr(anim_id) orelse return error.MissingSheetCloseAnim;
    try t.expect(mem_close.tween.?.value > 0.50);
    try t.expect(tester.ctx.animationRate() > 0);

    for (0..25) |_| try tester.advance(16);
    try t.expectEqual(@as(u32, 0), tester.ctx.animationRate());
    try t.expect(!tester.ctx.state.getPtr(anim_id).?.flag);
}

test "tooltip caps first-frame dt after hover delay, replays on re-hover, and stays at unit scale" {
    const t = std.testing;
    const Fixture = struct {
        show: bool = false,
        fn paint(ctx: *C, _: Rect) !void {
            const f: *@This() = @ptrCast(@alignCast(ctx.user_data.?));
            if (f.show) try tooltip(ctx, rect(60, 120, 80, 28), "Copy path");
        }
    };
    const tester = try @import("tester.zig").Tester.init(t.allocator, 320, 240, false);
    defer tester.deinit();
    var f = Fixture{};
    tester.setView(Fixture.paint, &f);
    try tester.frame();
    try tester.frame();

    // Simulate a 500ms hover-wake idle gap before the tooltip mounts.
    f.show = true;
    try tester.advance(500);
    const tip_id = std.hash.Wyhash.hash(0x544f4f4c544950, "Copy path");
    const mem1 = tester.ctx.state.getPtr(tip_id) orelse return error.MissingTooltipAnim;
    try t.expect(mem1.tween.?.active and mem1.tween.?.value < 0.70);
    try t.expect(tester.ctx.animationRate() > 0);
    const tip_layer = tester.ctx.root.children.items[tester.ctx.root.children.items.len - 1];
    try t.expectEqual(@as(f32, 1.0), tip_layer.scale_x);
    try t.expectEqual(@as(f32, 1.0), tip_layer.scale_y);

    // Settle cleanly to 0 FPS.
    for (0..20) |_| try tester.advance(16);
    try t.expectEqual(@as(u32, 0), tester.ctx.animationRate());
    try t.expectApproxEqAbs(@as(f64, 1.0), tester.ctx.state.getPtr(tip_id).?.tween.?.value, 0.001);

    // Hide for a frame, pause 500ms, then re-hover -> entrance must replay smoothly.
    f.show = false;
    try tester.advance(16);
    f.show = true;
    try tester.advance(500);
    const mem2 = tester.ctx.state.getPtr(tip_id).?;
    try t.expect(mem2.tween.?.active and mem2.tween.?.value < 0.70);

    for (0..20) |_| try tester.advance(16);
    try t.expectEqual(@as(u32, 0), tester.ctx.animationRate());
}

test "inSubmenuSafeTriangle protects diagonal travel toward submenu and releases on vertical or reverse moves" {
    const t = std.testing;
    const parent_r = rect(40, 40, 180, 200);
    const sub_r = rect(228, 120, 160, 120);
    // Moving diagonally down-right from inside parent's right exit band toward submenu stays guarded.
    try t.expect(inSubmenuSafeTriangle(.{ .x = 170, .y = 140 }, .{ .x = 195, .y = 165 }, parent_r, sub_r, false));
    // Moving straight down on the left side (outside exit band) or moving left away from submenu is not guarded.
    try t.expect(!inSubmenuSafeTriangle(.{ .x = 60, .y = 140 }, .{ .x = 60, .y = 175 }, parent_r, sub_r, false));
    try t.expect(!inSubmenuSafeTriangle(.{ .x = 195, .y = 140 }, .{ .x = 170, .y = 140 }, parent_r, sub_r, false));
    // Left-flipped submenu works symmetrically.
    const sub_left = rect(40, 120, 160, 120);
    const parent_right = rect(208, 40, 180, 200);
    try t.expect(inSubmenuSafeTriangle(.{ .x = 250, .y = 140 }, .{ .x = 222, .y = 170 }, parent_right, sub_left, true));
}

test "richContextMenuWithSub opens cascading submenu on hover and keyboard, picks child item, and settles to 0 FPS" {
    const t = std.testing;
    const sub_items = [_]RichMenuItem{
        .{ .label = "Favourites" },
        .{ .label = "Archive" },
    };
    const menu_items = [_]RichMenuItem{
        .{ .label = "Share", .icon = .external_link },
        .{ .label = "Move to", .icon = .folder_open, .children = &sub_items },
        .{ .label = "Delete", .icon = .trash_2, .danger = true, .separator_before = true },
    };
    const Fixture = struct {
        open: bool = true,
        picked: ?SubMenuResult = null,
        fn paint(ctx: *C, _: Rect) !void {
            const f: *@This() = @ptrCast(@alignCast(ctx.user_data.?));
            const res = try richContextMenuWithSub(ctx, 901, rect(40, 40, 1, 1), &menu_items, &f.open, .{ .opened_this_frame = ctx.serial <= 2 });
            if (res.changed) f.picked = res;
        }
    };
    const tester = try @import("tester.zig").Tester.init(t.allocator, 640, 400, false);
    defer tester.deinit();
    var f = Fixture{};
    tester.setView(Fixture.paint, &f);
    try tester.frame();
    try tester.frame();
    // Settle entrance.
    for (0..35) |_| try tester.advance(16);
    try t.expectEqual(@as(u32, 0), tester.ctx.animationRate());

    // Hover parent row 1 ("Move to") -> opens cascading submenu beside parent.
    const move_id = w.childId(901, 1);
    const move_r = for (tester.ctx.layout.regions.items) |h| {
        if (h.id == move_id) break h.rect;
    } else return error.MissingMoveRow;
    try tester.moveMouse(move_r.x + move_r.w * 0.5, move_r.y + move_r.h * 0.5);
    try tester.advance(16);
    const sub_id_base = w.childId(901, 0x50B4);
    const archive_id = w.childId(sub_id_base, 1);
    const archive_r = for (tester.ctx.layout.regions.items) |h| {
        if (h.id == archive_id) break h.rect;
    } else return error.MissingSubmenuRow;
    // Submenu sits to the right of the parent menu.
    try t.expect(archive_r.x > move_r.right());
    for (0..20) |_| try tester.advance(16);
    try t.expectEqual(@as(u32, 0), tester.ctx.animationRate());

    // Clicking "Archive" in the submenu returns index=1, sub_index=1 and closes cleanly.
    try tester.click(archive_r.x + archive_r.w * 0.5, archive_r.y + archive_r.h * 0.5);
    try tester.frame();
    try t.expect(!f.open);
    try t.expect(f.picked != null);
    try t.expectEqual(@as(usize, 1), f.picked.?.index);
    try t.expectEqual(@as(?usize, 1), f.picked.?.sub_index);
    for (0..30) |_| try tester.advance(16);
    try t.expectEqual(@as(u32, 0), tester.ctx.animationRate());
}

test "dialog press light paints behind foreground buttons instead of washing over them" {
    const t = std.testing;
    const Fixture = struct {
        open: bool = true,
        btn_rect: Rect = .{},
        fn content(ctx: *C, r: Rect) !void {
            const f: *@This() = @ptrCast(@alignCast(ctx.user_data.?));
            f.btn_rect = rect(r.right() - 150, r.bottom() - 48, 130, 32);
            _ = try w.button(ctx, 7702, f.btn_rect, .{ .label = "Archive", .variant = .primary });
        }
        fn paint(ctx: *C, _: Rect) !void {
            const f: *@This() = @ptrCast(@alignCast(ctx.user_data.?));
            _ = try glassModal(ctx, ctx.viewport, rect(140, 100, 360, 180), .{
                .id = 7701,
                .open = &f.open,
                .motion = .dialog,
                .content = content,
            });
        }
    };
    const tester = try @import("tester.zig").Tester.init(t.allocator, 640, 400, false);
    defer tester.deinit();
    var f = Fixture{};
    tester.setView(Fixture.paint, &f);
    try tester.frame();
    for (0..35) |_| try tester.advance(16);

    // Press the primary button inside the dialog; advance a frame so the press light spring rises,
    // and verify the dialog surface light stays behind the foreground button.
    try tester.mouseDown(f.btn_rect.x + f.btn_rect.w * 0.5, f.btn_rect.y + f.btn_rect.h * 0.5);
    try tester.advance(16);
    try tester.advance(16);
    var button_idx: ?usize = null;
    var light_idx: ?usize = null;
    for (tester.ctx.scene.items.items, 0..) |it, idx| {
        if (it.i.params[0] == 7) {
            button_idx = idx;
        } else if (it.i.params[0] == 0 and it.i.params[2] >= 7.5 and it.i.rect[2] >= 350) {
            // Radial gradient painted over the 360x180 dialog glass surface.
            light_idx = idx;
        }
    }
    try t.expect(button_idx != null);
    try t.expect(light_idx != null);
    try t.expect(light_idx.? < button_idx.?);
}

test "long dropdown caps height to fixed 8 rows with translucent Liquid Glass and smooth scrolling" {
    const t = std.testing;
    const branches = [_][]const u8{
        "main",
        "perf/continuous-history",
        "feat/async-http-browser",
        "review/65-application",
        "review/65-bench",
        "review/65-http",
        "review/65-browser",
        "review/65-base",
        "feat/perf-timestamp",
        "feat/alpha4-issues",
        "feat/zui-gui",
        "vortex/1127d440c75",
        "akivili/1364c07e0eb5",
        "origin/fix/78-79-steer",
        "origin/fix/73-74-settings",
        "origin/fix/bot-opencode",
    };
    const Fixture = struct {
        open: bool = true,
        selected: usize = 0,
        changed: bool = false,
        fn paint(ctx: *C, _: Rect) !void {
            const f: *@This() = @ptrCast(@alignCast(ctx.user_data.?));
            const anchor = rect(80, 740, 120, 26);
            const res = try dropdown(ctx, 8801, anchor, &branches, f.selected, &f.open);
            if (res.changed) {
                f.selected = res.index;
                f.changed = true;
            }
        }
    };
    const tester = try @import("tester.zig").Tester.init(t.allocator, 480, 820, false);
    defer tester.deinit();
    tester.ctx.instant_transition = true;
    var f = Fixture{};
    tester.setView(Fixture.paint, &f);
    try tester.frame();

    // 1. Fixed max height = 8 rows (298 DIP) even in an 820px viewport + airy frosted Liquid Glass.
    var panel_rect: ?[4]f32 = null;
    for (tester.ctx.root.scene.items.items) |it| {
        if (it.effect == 1) {
            panel_rect = it.i.rect;
            try t.expectApproxEqAbs(@as(f32, 298), it.i.rect[3], 0.5);
            try t.expect(it.i.color[3] > 0.15 and it.i.color[3] <= 0.40);
            try t.expect(it.blur > 0);
            try t.expect(it.i.border[2] > 0.5);
            try t.expect(it.i.border[3] > 0.15);
        }
    }
    try t.expect(panel_rect != null);

    // 2. Smooth wheel scroll advances into later branches and lets user pick a scrolled item.
    const pr = panel_rect.?;
    try tester.wheel(pr[0] + pr[2] * 0.5, pr[1] + pr[3] * 0.5, 420);
    for (0..40) |_| try tester.advance(16);
    try t.expectEqual(@as(u32, 0), tester.ctx.animationRate());
    try tester.click(pr[0] + pr[2] * 0.5, pr[1] + pr[3] - 20);
    try tester.frame();
    try t.expect(!f.open);
    try t.expect(f.changed);
    try t.expect(f.selected >= 12);
}

test "nested sheets spend the remaining dimming budget and reset it at frame boundaries" {
    const t = std.testing;
    const c = try C.init(t.allocator, null);
    defer c.deinit();
    const prev = theme.system_high_contrast;
    defer theme.system_high_contrast = prev;
    theme.system_high_contrast = false;
    for ([_]bool{ false, true }, 0..) |dark, i| {
        c.palette = theme.palette(.velvet_eclipse, dark);
        try c.beginFrame(640, 480, 1, @floatFromInt(i + 1));
        try t.expectEqual(@as(f32, 0), c.modal_dimming);
        const ceiling: f32 = if (dark) 0.52 else 0.36;
        for (0..3) |j| {
            _ = try glassModal(c, c.viewport, rect(80, 60, 480, 360), .{ .id = 400 + j, .motion = .dialog, .dialog_material = true, .scrim_alpha = 0.3 });
            try t.expect(c.modal_dimming <= ceiling + 0.0001);
        }
        try t.expectApproxEqAbs(ceiling, c.modal_dimming, 1.0 / 255.0);
        var full_blurs: usize = 0;
        for (c.root.children.items) |layer| {
            for (layer.scene.items.items) |item| {
                if (item.blur > 0 and std.meta.eql(item.i.rect, c.pixels(c.viewport))) full_blurs += 1;
            }
        }
        try t.expectEqual(@as(usize, 1), full_blurs);
        _ = try c.finishFrame(false);
    }
}
