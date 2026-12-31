//! Immediate-mode controls. Supply stable IDs, keep business state in the view,
//! and apply returned values when changed. All rectangles and sizes are DIPs.
const std = @import("std");
const core = @import("core");
const ctx = @import("widget_context.zig");
const inputs = @import("zui_kit").widgets.inputs;
pub const Spinner = inputs.Spinner;
pub const LinearScale = @import("zui_kit").charts.LinearScale;
const theme = ctx.theme;
const glass = @import("glass.zig");
pub const liquid = @import("liquid.zig");
pub const paintThemeBackdrop = glass.paintThemeBackdrop;
pub const paintGlassOpticalSheen = glass.paintGlassOpticalSheen;
pub const paintLiquidGlassBevel = glass.paintLiquidGlassBevel;
pub const paintIslandGlass = glass.paintIslandGlass;
pub const paintFloatingGlass = glass.paintFloatingGlass;
pub const paintLiquidActivePill = glass.paintLiquidActivePill;
pub const choiceTrackColors = glass.choiceTrackColors;
pub const liquidGlassBorder = glass.liquidGlassBorder;
pub const liquidGlassShadow = glass.liquidGlassShadow;
pub const glassCardFill = glass.glassCardFill;
pub const glassCardBorder = glass.glassCardBorder;
pub const glassCardShadow = glass.glassCardShadow;
pub const glassControlBg = glass.glassControlBg;
pub const glassHoverBg = glass.glassHoverBg;
pub const glassHoverBorder = glass.glassHoverBorder;
pub const glassTrackBg = glass.glassTrackBg;
pub const glassActivePillBg = glass.glassActivePillBg;
pub const paintGlassRowHighlight = glass.paintGlassRowHighlight;
pub const paintLiquidMenuHighlight = glass.paintLiquidMenuHighlight;
pub const IslandKind = glass.IslandKind;
pub const OverlayKind = glass.OverlayKind;
pub const paintOverlayGlass = glass.paintOverlayGlass;
pub const paintOverlayGlassMinOpacity = glass.paintOverlayGlassMinOpacity;
pub const floatingDockGlassTint = glass.floatingDockGlassTint;
pub const floatingDockGlassBorder = glass.floatingDockGlassBorder;
pub const floatingDockGlassShadow = glass.floatingDockGlassShadow;
const effort_api = @import("effort_slider.zig");
pub const tactileEffortSlider = effort_api.tactileEffortSlider;
pub const effortSliderControl = effort_api.effortSliderControl;
pub const effortControlHeight = effort_api.effortControlHeight;
pub const EffortSliderState = effort_api.EffortSliderState;
pub const EffortSliderOptions = effort_api.EffortSliderOptions;
pub const EffortSliderResult = effort_api.EffortSliderResult;
pub const EffortControlOptions = effort_api.EffortControlOptions;
const draw = @import("scene.zig");
pub const UiContext = ctx.UiContext;
pub const SmoothScroll = ctx.SmoothScroll;
pub const View = ctx.View;
pub const viewFn = ctx.viewFn;
pub const Rect = ctx.Rect;
pub const rect = ctx.rect;
pub const childId = ctx.childId;
pub const Key = ctx.Key;
pub const Mods = ctx.Mods;
pub const Color = ctx.Color;
pub const FontWeight = ctx.FontWeight;
pub fn numericWeight(comptime value: u16) FontWeight {
    if (@hasDecl(FontWeight, "fromNumeric")) return FontWeight.fromNumeric(value);
    return if (value < 450) .regular else if (value < 600) .medium else if (value < 650) .semibold else .bold;
}
pub const LabelOptions = ctx.LabelOptions;
pub const IslandRecorder = ctx.IslandRecorder;
pub const IconId = @import("icon_renderer.zig").IconId;
pub const IconAtlas = @import("icon_renderer.zig").IconAtlas;
pub const TextEngine = @import("text.zig").Engine;
pub const Interaction = ctx.Interaction;
pub const Tone = enum { neutral, accent, success, warning, danger, info, run };
pub const Orientation = enum { horizontal, vertical };
pub const ButtonVariant = enum { primary, secondary, ghost, danger, subtle, accent_pill };
pub const ItemMark = union(enum) {
    brand: []const u8,
    file: []const u8,

    pub fn paint(mark: ItemMark, c: *UiContext, r: Rect) !void {
        switch (mark) {
            .brand => |slug| try c.brandSlug(slug, r, null),
            .file => |path| try c.fileIcon(path, r),
        }
    }
};
pub const ButtonProps = struct { variant: ButtonVariant = .secondary, label: []const u8 = "", leading: ?IconId = null, mark: ?ItemMark = null, trailing: ?IconId = null, disabled: bool = false, loading: bool = false };
pub const IconButtonOptions = struct { active: bool = false, disabled: bool = false, pill: bool = false, tooltip: []const u8 = "", icon_size: ?f32 = null, icon_color: ?Color = null };
pub const CardOptions = struct { label: []const u8, subtitle: []const u8 = "", selected: bool = false, disabled: bool = false, icon: ?IconId = null, runtime: ?[]const u8 = null };
pub const ToggleResult = struct { changed: bool, checked: bool };
pub const SliderResult = struct { changed: bool, value: f32 };
pub const IndexResult = struct { changed: bool, index: usize };
pub const SliderOptions = struct { step: f32 = 0.01, show_value: bool = true };
pub const Tab = struct { label: []const u8, icon: ?IconId = null, badge_count: ?usize = null };
pub const GlassOptions = struct { radius: f32 = 14 };
pub const SectionCardOptions = struct { radius: f32 = 13 };
pub const ModelRowOptions = struct {
    title: []const u8,
    subtitle: []const u8 = "",
    icon: IconId = .sparkles_filled,
    brand_slug: ?[]const u8 = null,
    icon_color: ?Color = null,
    context_badge: []const u8 = "",
    effort: []const u8 = "",
    effort_color: ?Color = null,
    effort_icon: ?IconId = null,
    effort_runtime: ?[]const u8 = null,
    selected: bool = false,
    favorited: bool = false,
    config_open: bool = false,
    show_config_icon: bool = false,
    /// When true, the caller paints the unified sliding hover highlight underneath the list,
    /// so `modelRow` skips painting a duplicate static hover fill (eliminating double-layer lag).
    external_hover_bg: bool = false,
    /// Optional frame-0 post-scroll hover override from the list background pass.
    force_hovered: bool = false,
};
pub const ModelRowResult = struct {
    clicked: bool = false,
    star_clicked: bool = false,
    effort_clicked: bool = false,
    hovered: bool = false,
    effort_rect: Rect = .{},
};
const num = draw.number;
const clear: Color = @splat(0);
fn toneColor(c: *UiContext, tone: Tone) Color {
    const p = &c.palette;
    return switch (tone) {
        .neutral => p.text_muted,
        .accent => p.accent,
        .success => p.success,
        .warning => p.warning,
        .danger => p.danger,
        .info => p.info,
        .run => p.run_accent,
    };
}
fn surface(c: *UiContext, v: Interaction, base: Color) Color {
    return if (v.pressed) theme.mixSurface(base, c.palette.surface_pressed, 0.6) else if (v.hovered) theme.mixSurface(base, c.palette.surface_hover, 0.45) else base;
}
fn square(r: Rect, size: f32) Rect {
    return rect(r.x + (r.w - size) / 2, r.y + (r.h - size) / 2, size, size);
}

/// Desktop toolbars keep their compact slots. Form controls use the regular
/// size wherever the row permits it, without enlarging a caller's hit area.
pub const ControlMetrics = struct {
    pub const compact: f32 = 28;
    pub const dock: f32 = 30;
    pub const regular: f32 = 32;
    pub const glass_gap: f32 = 8;
    pub const segment_gap: f32 = 2;
    pub const switch_w: f32 = 48;
    pub const switch_h: f32 = 22;
    pub const switch_gap: f32 = 12;

    /// Full Liquid Glass capsule radius (`H / 2`) for all buttons, icon buttons,
    /// dropdown triggers, button groups, and single-line inputs. Square controls
    /// naturally become crisp circles.
    pub fn radius(h: f32) f32 {
        return @max(0, h * 0.5);
    }

    /// Concentric rounded-rect radius for shell-nested rectangular controls
    /// (e.g. Windows titlebar `− □ ×` controls: `R_shell(14) - inset(6) = 8`).
    pub fn rectRadius(h: f32) f32 {
        return @min(h / 2, if (h <= 26) @as(f32, 6) else if (h < 30) @as(f32, 8) else if (h >= 40) @as(f32, 12) else 9);
    }

    pub fn segmentTrack(area: Rect) Rect {
        const h = @min(regular, area.h);
        return rect(area.x, area.y + (area.h - h) / 2, area.w, h);
    }

    pub fn segmentInset(h: f32) f32 {
        return if (h < compact) 2 else if (h >= regular) 3 else 2.5;
    }
};

/// Transform only the painted face. The layout, menu anchor, tooltip and
/// pointer capture always use the original rectangle.
/// Matches `glass-layer.tsx` + `engine.ts` (`SPRINGS.hoverX/hoverY/press`,
/// `PULL` rubber-band drag + gel bounce, and `LIGHT` + `GLOW` press optics).
pub const ButtonPress = struct {
    first: usize = 0,
    clip: usize = 0,
    amount: f32 = 0,
    vertical: f32 = 0,
    grow_x: f32 = 0,
    grow_y: f32 = 0,
    hover: f32 = 0,
    pull_x: f32 = 0,
    pull_y: f32 = 0,
    pull_sx: f32 = 1,
    pull_sy: f32 = 1,
    light: liquid.LightSample = .{},

    fn findRegionRect(c: *const UiContext, id: u64) ?Rect {
        const items = c.layer.regions.items;
        var i = items.len;
        const limit = items.len -| 6;
        while (i > limit) {
            i -= 1;
            if (items[i].hit.id == id) return items[i].hit.rect;
        }
        return null;
    }

    pub fn begin(c: *UiContext, id: u64, hit: Interaction) !ButtonPress {
        var face = ButtonPress{ .first = c.scene.items.items.len, .clip = c.scene.clips.items.len };
        const key = childId(id, 0xB17E);
        const fx_key = childId(id, 0xB180);
        if (!hit.pressed and !hit.clicked and !hit.hovered and !c.state.contains(key) and c.fxGet(fx_key) == null) return face;
        const snap = c.instant_transition or c.paused();
        const rm = c.scheduler.reduce_motion;
        // A recycled list row can appear beneath a stationary pointer
        // several frames after the original input. Do not replay its entry.
        const stale = hit.hovered and !hit.pressed and !hit.clicked and c.events.items.len == 0 and
            (if (c.state.getPtr(key)) |prior| prior.seen + 1 < c.serial else true);
        const m = try c.memory(key);
        if (stale) m.tween = .init(1, 1, 0, .linear);
        if (m.tween == null) m.tween = .init(0, 0, 0, .linear);
        face.hover = try c.tweenInteractive(key, if (hit.hovered or hit.pressed) 1 else 0, if (hit.hovered) 0.115 else 0.155, .easeOutCubic);

        if (snap or rm) {
            c.removeFx(fx_key);
            return face;
        }

        const slot = try c.fx(fx_key, .{ .button = .{} });
        const dt = slot.stepDelta(c.now, false);
        const bf = &slot.payload.button;
        const r_opt = findRegionRect(c, id);

        if (stale) {
            bf.grow_x.snap(1);
            bf.grow_y.snap(1);
            bf.press.snap(0);
            bf.pull_x.snap(0);
            bf.pull_y.snap(0);
        }

        // Capture pointer-down / keyboard activation for press LIGHT + GLOW and PULL origin.
        for (c.events.items) |ev| {
            if (ev.target != id) continue;
            switch (ev.input) {
                .down => |p| {
                    bf.down_x = p.x;
                    bf.down_y = p.y;
                    bf.dragging = true;
                    if (r_opt) |r| bf.light.triggerPress(r, p, c.now, true, false);
                },
                .key => |k| if (k.code == .enter or k.code == .space) {
                    if (r_opt) |r| bf.light.triggerPress(r, .{ .x = r.x + r.w * 0.5, .y = r.y + r.h * 0.5 }, c.now, true, false);
                },
                .up, .blur => bf.dragging = false,
                else => {},
            }
        }
        if (!hit.pressed) bf.dragging = false;

        // Quick tap (keyboard Enter/Space or sub-frame click) kicks the swell spring so
        // the button visibly grows and settles instead of skipping press motion.
        if (hit.clicked and bf.press.x < 0.35) {
            bf.press.v = @max(bf.press.v, 14.0);
            if (bf.press.x == 0 and dt == 0) bf.press.x = 0.22;
        }

        const down = hit.pressed;
        const press_act = bf.press.step(if (down) 1 else 0, liquid.press, dt, 0.012);
        bf.grow_x.snap(0);
        bf.grow_y.snap(0);

        // Rubber-band gel pull (`PULL` in `engine.ts`).
        var pull_act = false;
        if (r_opt) |r| {
            const long_side = @max(r.w, r.h);
            const is_small = long_side <= liquid.PullConstants.small_until;
            var tx: f32 = 0;
            var ty: f32 = 0;
            if (down and bf.dragging and c.pointer.x >= 0) {
                const ox: f32 = if (is_small)
                    c.pointer.x - bf.down_x
                else if (c.pointer.x < r.x)
                    c.pointer.x - r.x
                else if (c.pointer.x > r.right())
                    c.pointer.x - r.right()
                else
                    0;
                const oy: f32 = if (is_small)
                    c.pointer.y - bf.down_y
                else if (c.pointer.y < r.y)
                    c.pointer.y - r.y
                else if (c.pointer.y > r.bottom())
                    c.pointer.y - r.bottom()
                else
                    0;
                const limit = if (is_small)
                    liquid.PullConstants.small_reach + liquid.PullConstants.small_reach_per_px * long_side
                else
                    @min(liquid.PullConstants.reach_max, liquid.PullConstants.reach + liquid.PullConstants.reach_per_px * long_side);
                tx = liquid.rubberBand(ox, limit, liquid.PullConstants.resistance);
                ty = liquid.rubberBand(oy, limit, liquid.PullConstants.resistance);
            }
            const pull_law = if (down and bf.dragging)
                liquid.Response.fromPeriodBounce(liquid.PullConstants.follow_period + liquid.PullConstants.follow_per_px * long_side, 0)
            else
                liquid.pull_release;
            const px_a = bf.pull_x.step(tx, pull_law, dt, 0.06);
            const py_a = bf.pull_y.step(ty, pull_law, dt, 0.06);
            pull_act = px_a or py_a;

            const max_st = if (is_small) liquid.PullConstants.small_stretch_max else liquid.PullConstants.stretch_max;
            const kx = @min(max_st, liquid.PullConstants.stretch * @abs(bf.pull_x.x) / @max(r.w, 1) + liquid.PullConstants.stretch_per_speed * @abs(bf.pull_x.v));
            const ky = @min(max_st, liquid.PullConstants.stretch * @abs(bf.pull_y.x) / @max(r.h, 1) + liquid.PullConstants.stretch_per_speed * @abs(bf.pull_y.v));
            face.pull_x = bf.pull_x.x;
            face.pull_y = bf.pull_y.x;
            face.pull_sx = (1 + kx) / @sqrt(1 + ky);
            face.pull_sy = (1 + ky) / @sqrt(1 + kx);
            face.light = bf.light.sample(r, c.palette.dark);
        }

        const light_act = bf.light.step(down, c.now, dt, rm);
        if (r_opt) |r| face.light = bf.light.sample(r, c.palette.dark);

        face.amount = std.math.clamp(bf.press.x, -0.12, 1.15);
        face.vertical = std.math.clamp(bf.press.x, 0, 1);
        face.grow_x = 0;
        face.grow_y = 0;

        const any_active = press_act or pull_act or light_act or (hit.clicked and bf.press.v != 0);
        slot.active = any_active;
        if (any_active) {
            const speed = @max(@abs(bf.press.v) * 24, @max(@abs(bf.pull_x.v), @abs(bf.pull_y.v)));
            c.animateVelocity(@max(140, speed));
        } else if (!down and bf.press.x == 0 and bf.pull_x.x == 0 and bf.pull_y.x == 0 and bf.light.isIdle()) {
            c.removeFx(fx_key);
        }
        return face;
    }

    pub fn trackPointer(self: ButtonPress, c: *UiContext, r: Rect) void {
        // Only receive intra-control movement while a visible lens responds.
        // A grouped face can contain two adjacent hit regions.
        if (self.hover > 0 and !c.paused() and c.palette.glass_level > 0.005 and !theme.system_high_contrast) {
            var i = c.layer.regions.items.len;
            while (i > 0) {
                i -= 1;
                const region = &c.layer.regions.items[i];
                const area = region.hit.rect;
                if (!r.contains(.{ .x = area.x + area.w / 2, .y = area.y + area.h / 2 })) break;
                if (region.hit.id == c.hovered) {
                    region.track_pointer = true;
                    break;
                }
            }
        }
    }

    pub fn lean(self: ButtonPress, c: *const UiContext, r: Rect) f32 {
        return if (c.scheduler.reduce_motion) 0 else std.math.clamp((c.pointer.x - r.x) * 2 / @max(1, r.w) - 1, -1, 1) * self.hover;
    }

    pub fn lens(self: ButtonPress, c: *UiContext, r: Rect, radius: f32, rest: f32) !void {
        self.trackPointer(c, r);
        try glass.paintControlOptics(c, r, radius, rest + (1 - rest) * self.hover, self.lean(c, r), std.math.clamp(self.amount, 0, 1), self.light);
    }

    pub fn apply(self: ButtonPress, c: *UiContext, r: Rect) void {
        self.applyWithStretch(c, r, 0, 1, 1);
    }

    // Keep the stretched face inside the scissor without moving the hit target
    // or pulling a partially scrolled button back into view. All units are pixels.
    fn limitPull(delta: f32, pos: f32, size: f32, scale: f32, lo: f32, hi: f32) f32 {
        if (delta == 0 or pos < lo or pos + size > hi) return delta;
        const padding = @max(0, (scale - 1) * size / 2) + 1;
        return std.math.clamp(delta, @min(0, lo + padding - pos), @max(0, hi - padding - pos - size));
    }

    pub fn applyWithStretch(self: ButtonPress, c: *UiContext, r: Rect, extra_dy: f32, extra_sx: f32, extra_sy: f32) void {
        if (r.isEmpty()) return;
        // Restrained desktop press feel: zero hover shell wobble/ballooning (hover is
        // communicated via crisp optical light/surface/border response), and a subtle
        // 1.018x tactile swell on press + rubber-band stretch only while dragging.
        const max_sc = 1 + (2 * liquid.max_grow_px) / @max(r.w, @max(r.h, 1));
        const press_max = @min(liquid.press_scale, max_sc);
        const press_k = 1 + (press_max - 1) * self.amount;
        const sx = press_k * self.pull_sx * extra_sx;
        const sy = press_k * self.pull_sy * extra_sy;
        const has_tx = @abs(self.pull_x) > 0.01 or @abs(self.pull_y + extra_dy) > 0.01;
        const has_sc = @abs(sx - 1) > 0.0008 or @abs(sy - 1) > 0.0008;
        if (!has_tx and !has_sc) return;
        var tx = self.pull_x * c.scale;
        var ty = self.pull_y * c.scale;
        if ((tx != 0 or ty != 0) and c.scene.active_clip < c.scene.clips.items.len) {
            const clip = c.scene.clips.items[c.scene.active_clip].bounds;
            const q = c.pixels(r);
            tx = limitPull(tx, q[0], q[2], sx, num(clip.left), num(clip.right));
            ty = limitPull(ty, q[1], q[3], sy, num(clip.top), num(clip.bottom));
        }
        ty += extra_dy * c.scale;
        c.scene.applySharpContentPose(self.first, self.clip, tx, ty, sx, sy, (r.x + r.w / 2) * c.scale, (r.y + r.h / 2) * c.scale);
    }
};

/// Peek the current pinch-off reveal progress (`0..1`) of a `searchClear` droplet so
/// search glass pills can smoothly retract their right edge as the circular `×` pinches off.
pub fn searchClearReveal(c: *UiContext, id: u64, has_text: bool) f32 {
    if (c.scheduler.reduce_motion or c.instant_transition or c.paused()) return if (has_text) 1 else 0;
    const fx_key = childId(id, 0xc1eb);
    if (c.fxGet(fx_key)) |slot| return std.math.clamp(slot.payload.droplet.out.x, 0, 1);
    return if (has_text and c.serial <= 1) 1 else 0;
}

/// Give the clear affordance its own gooey droplet pinch-off (`SPRINGS.dropletOut` / `dropletIn`).
/// The input has already reserved the trailing slot, so its caret and text never scale with the icon.
pub fn searchClear(c: *UiContext, id: u64, field: Rect, has_text: bool, shortcut: ?[]const u8) !bool {
    const area = rect(field.right() - 24, field.y + (field.h - 20) / 2, 20, 20);
    return searchClearAt(c, id, @max(field.x + 12, area.x - 8), area, has_text, shortcut, false);
}

/// Sculpted circular glass `×` droplet that pinches off from `pill_end_x` into `area`
/// (`Search · 捏出清除`), melting smoothly back into the search pill when cleared.
pub fn searchClearAt(c: *UiContext, id: u64, pill_end_x: f32, area: Rect, has_text: bool, shortcut: ?[]const u8, standalone_pill: bool) !bool {
    const hit = if (has_text) try c.control(id, area, true) else Interaction{};
    const fx_key = childId(id, 0xc1eb);
    var reveal: f32 = if (has_text) 1 else 0;
    if (!c.scheduler.reduce_motion and !c.instant_transition and !c.paused() and (has_text or c.fxGet(fx_key) != null)) {
        const slot = try c.fx(fx_key, .{ .droplet = .{ .out = .{ .x = if (has_text) 0 else 1 }, .initialized = false } });
        const dt = slot.stepDelta(c.now, false);
        const df = &slot.payload.droplet;
        if (!df.initialized) {
            df.out.snap(if (c.serial <= 1 and has_text) 1 else 0);
            df.initialized = true;
        }
        const target: f32 = if (has_text) 1 else 0;
        const law = if (has_text) liquid.droplet_out else liquid.droplet_in;
        const active = df.out.step(target, law, dt, 0.01);
        slot.active = active;
        if (!has_text and df.out.x < 0.008) df.out.snap(0);
        reveal = std.math.clamp(df.out.x, 0, 1.06);
        if (active) {
            c.animateVelocity(@max(140, @abs(df.out.v) * 32));
        } else if (!has_text and df.out.x == 0) {
            c.removeFx(fx_key);
        }
    } else if (!has_text) {
        c.removeFx(fx_key);
    }
    if (reveal > 0.005) {
        const vis = std.math.clamp(reveal, 0, 1);
        const base_d = @min(area.w, area.h);
        const d = base_d * (0.48 + 0.52 * reveal);
        const rest_cx = area.x + area.w * 0.5;
        const start_cx = pill_end_x;
        const cx = start_cx + (rest_cx - start_cx) * vis;
        const cy = area.y + area.h * 0.5;
        const face = rect(cx - d * 0.5, cy - d * 0.5, d, d);
        const pal = c.palette;
        if (standalone_pill) {
            const bridge_tint = if (pal.dark) theme.withAlpha(pal.panel_opaque, 0.72) else theme.withAlpha(theme.hex(0xffffff), 0.88);
            try c.refraction.droplet(c, pill_end_x, cy, cx, d * 0.46, vis, bridge_tint);
            const first = c.scene.items.items.len;
            const clip = c.scene.clips.items.len;
            const press = if (has_text) try ButtonPress.begin(c, id, hit) else ButtonPress{};
            defer if (has_text) press.apply(c, face);
            try glass.paintLiquidButtonEx(c, face, face.h * 0.5, .glass, hit.hovered, hit.pressed, hit.focused, false, press.hover, press.lean(c, face), std.math.clamp(press.amount, 0, 1), press.light);
            const icon_scale = 0.45 + 0.55 * vis;
            const ink = if (hit.hovered or hit.focused) pal.text else pal.icon_muted;
            try c.icon(.x, square(face, d * 0.44 * icon_scale), theme.withAlpha(ink, vis * ink[3]));
            if (vis < 0.995) c.scene.applyPoseAndOpacity(first, clip, 0, 0, 1, 1, cx * c.scale, cy * c.scale, vis);
        } else {
            const fill = if (hit.pressed) pal.surface_pressed else if (hit.hovered) pal.surface_hover else pal.text_muted;
            const drop_fill = theme.fade(fill, vis * (if (hit.hovered) @as(f32, 0.92) else 0.16));
            try c.refraction.droplet(c, start_cx - 2, cy, cx, d * 0.40, vis, drop_fill);
            const pill = square(face, d * 0.80);
            try c.box(pill, pill.h * 0.5, drop_fill);
            if (vis > 0.15) try glass.paintControlLens(c, pill, pill.h * 0.5, 0.35 * vis, 0, if (hit.pressed) 0.8 else 0);
            const icon_scale = 0.4 + 0.6 * vis;
            const ink = if (hit.hovered or hit.focused) pal.text else pal.icon_muted;
            try c.icon(.x, square(face, d * 0.54 * icon_scale), theme.withAlpha(ink, vis * ink[3]));
            try c.focusRing(hit.focused, area, area.h / 2);
        }
    } else if (!has_text) {
        if (shortcut) |label| try keycap(c, rect(area.right() - 50, area.y + (area.h - 20) * 0.5, 47, 20), label);
    }
    return hit.clicked;
}

test "press feedback preserves the target, swells outward on tap, releases and sleeps" {
    const t = std.testing;
    const c = try UiContext.init(t.allocator, null);
    defer c.deinit();
    const area = rect(22, 18, 92, 32);
    const id = 108;
    try c.beginFrame(480, 200, 2, 1);
    const idle = try ButtonPress.begin(c, id, .{});
    try t.expectEqual(0, idle.amount);
    try t.expect(!c.state.contains(childId(id, 0xB17E)));
    _ = try c.finishFrame(false);

    try c.beginFrame(480, 200, 2, 1.016);
    try c.events.append(c.input_arena.allocator(), .{ .target = id, .input = .{ .key = .{ .code = .enter } } });
    const hit = try button(c, id, area, .{ .label = "Apply", .variant = .primary });
    try t.expect(hit.clicked);
    try t.expectEqual(area, c.layer.regions.items[0].hit.rect);
    // Authentic Liquid Glass grows/swells on press rather than shrinking,
    // while keeping pre-rasterized glyphs/icons at exact 1:1 scale (no hover/press font blur).
    try t.expect(c.scene.items.items[0].i.transform0[0] > 1);
    var checked_glyphs: usize = 0;
    for (c.scene.items.items) |it| {
        if (it.i.params[0] == 2 or it.i.params[0] == 3) {
            try t.expectEqual(@as(f32, 1), it.i.transform0[0]);
            try t.expectEqual(@as(f32, 1), it.i.transform1[1]);
            try t.expectEqual(@as(f32, 0), it.i.transform0[3]);
            checked_glyphs += 1;
        }
    }
    try t.expect(checked_glyphs >= 4);
    _ = try c.finishFrame(false);
    for (1..75) |i| {
        try c.beginFrame(480, 200, 2, 1.016 + @as(f64, @floatFromInt(i)) / 60);
        _ = try button(c, id, area, .{ .label = "Apply", .variant = .primary });
        _ = try c.finishFrame(false);
    }
    try t.expectEqual(0, c.animationRate());
    try t.expectEqual(1, c.scene.items.items[0].i.transform0[0]);
    c.scheduler.reduce_motion = true;
    try c.beginFrame(480, 200, 2, 2);
    try t.expectEqual(0, (try ButtonPress.begin(c, id, .{ .pressed = true })).amount);
    try t.expectEqual(0, c.animationRate());
    _ = try c.finishFrame(false);
}

test "the switch lifts into a clear capsule without moving either resting centre" {
    const t = std.testing;
    const track = rect(11, 13, 41.1, 18);
    for (0..101) |i| {
        const pos = num(i) / 100;
        const rest = switchThumb(track, pos, 0);
        const held = switchThumb(track, pos, 1);
        try t.expect(rest.x >= track.x and rest.right() <= track.right());
        try t.expectApproxEqAbs(@as(f32, 81.0 / 51.0), rest.w / rest.h, 0.001);
        try t.expectApproxEqAbs(rest.w * 1.55, held.w, 0.001);
        try t.expectApproxEqAbs(rest.x + rest.w / 2, held.x + held.w / 2, 0.001);
        try t.expect(held.h > track.h);
    }
}

test "slider value has no spring lag and search loses its clear target on dismissal" {
    const t = std.testing;
    const c = try UiContext.init(t.allocator, null);
    defer c.deinit();
    const field = rect(10, 48, 164, 30);
    for ([_]f32{ 0, 0.25, 0.8, 1 }, 0..) |value, i| {
        try c.beginFrame(500, 240, 1.5, 1 + @as(f64, @floatFromInt(i)) / 60);
        c.pressed = 11;
        try c.events.append(c.input_arena.allocator(), .{ .target = 11, .input = .{ .move = .{ .x = 20 + value * 100, .y = 18 } } });
        const res = try slider(c, 11, rect(10, 2, 120, 32), 0, .{ .show_value = false });
        try t.expectApproxEqAbs(value, res.value, 0.0001);
        const count = c.layer.regions.items.len;
        const present = i == 1 or i == 2;
        _ = try searchClear(c, 12, field, present, null);
        try t.expectEqual(count + @as(usize, @intFromBool(present)), c.layer.regions.items.len);
        _ = try c.finishFrame(false);
    }
}

fn spinner(c: *UiContext, r: Rect, ink: Color) !void {
    const time = if (c.layer.motion_layer == .workbench) c.workbench_time else c.now;
    const phase: usize = if (c.scheduler.reduce_motion) 0 else @intFromFloat(@mod(time * 12, 8));
    for (0..8) |i| {
        const angle = num(i) * std.math.pi / 4;
        const radius = r.w * 0.32;
        const dot = r.w * 0.16;
        try c.box(rect(r.x + r.w / 2 + @cos(angle) * radius - dot / 2, r.y + r.h / 2 + @sin(angle) * radius - dot / 2, dot, dot), dot, theme.withAlpha(ink, 1 - num((phase + 8 - i) % 8) * 0.1));
    }
    if (!c.scheduler.reduce_motion) c.animateAmbient();
}
pub fn button(c: *UiContext, id: u64, r: Rect, p: ButtonProps) !Interaction {
    const v = try c.control(id, r, !p.disabled and !p.loading);
    const press = try ButtonPress.begin(c, id, v);
    defer press.apply(c, r);
    if (!p.disabled and !p.loading) press.trackPointer(c, r);
    const radius = ControlMetrics.radius(r.h);
    const font_px: f32 = if (r.h <= 26) 11.5 else if (r.h >= 34) 13 else if (p.variant == .primary) 12.5 else 12;
    const weight: FontWeight = switch (p.variant) {
        .primary, .danger => numericWeight(600),
        else => numericWeight(560),
    };
    const tone: glass.ButtonTone = switch (p.variant) {
        .primary => .accent,
        .danger => .danger,
        .secondary => .glass,
        .subtle, .ghost => .subtle,
        .accent_pill => .accent_subtle,
    };
    const ink = glass.buttonInk(c.palette, tone, p.disabled);
    const lean = press.lean(c, r);
    if (p.variant == .ghost) {
        try glass.paintHoverLiquidButton(c, r, radius, tone, v.hovered, v.pressed, v.focused, p.disabled, false, press.hover, lean, press.amount, press.light);
    } else {
        try glass.paintLiquidButtonEx(c, r, radius, tone, v.hovered, v.pressed, v.focused, p.disabled, press.hover, lean, press.amount, press.light);
    }
    const size = if (r.h <= 26) @as(f32, 12) else if (r.h >= 34) @as(f32, 14.5) else 13.5;
    const icon_side = @min(size, @max(0, r.h - 6));
    const has_leading = p.leading != null or p.mark != null or p.loading;
    const has_trailing = p.trailing != null;
    const trail_side = if (has_leading and p.label.len > 0) @min(icon_side, 11.0) else icon_side;
    const pad_x: f32 = if (has_leading and has_trailing) 10 else if (r.h >= 30) 12 else if (r.h >= 27) 11 else 9;
    const inner = r.inset(.symmetric(@min(pad_x, r.w * 0.25), 0));
    const gap: f32 = 5.5;
    const trail_gap: f32 = if (has_leading) 4.5 else gap;
    if (p.label.len == 0) {
        if (has_leading and has_trailing) {
            const content_w = icon_side * 2 + gap;
            const start_x = inner.x + @max(0, (inner.w - content_w) * 0.5);
            const lead_slot = rect(start_x, r.y + (r.h - icon_side) / 2, icon_side, icon_side);
            if (p.loading) {
                try spinner(c, lead_slot, ink);
            } else if (p.mark) |mark| try mark.paint(c, lead_slot) else try c.icon(p.leading.?, lead_slot, ink);
            try c.icon(p.trailing.?, rect(start_x + icon_side + gap, r.y + (r.h - icon_side) / 2, icon_side, icon_side), ink);
        } else if (has_leading) {
            const slot = square(r, icon_side);
            if (p.loading) {
                try spinner(c, slot, ink);
            } else if (p.mark) |mark| try mark.paint(c, slot) else try c.icon(p.leading.?, slot, ink);
        } else if (has_trailing) {
            try c.icon(p.trailing.?, square(r, icon_side), ink);
        }
        return v;
    }
    if (!has_leading and !has_trailing) {
        try c.labelWeight(inner, p.label, font_px, weight, ink, true);
        return v;
    }
    const lead_w: f32 = if (has_leading) icon_side + gap else 0;
    const trail_w: f32 = if (has_trailing) trail_gap + trail_side else 0;
    const avail_w = @max(0, inner.w - lead_w - trail_w);
    const measured_tw = try labelWidth(c, p.label, font_px, weight);
    const tw = @min(avail_w, measured_tw);
    const content_w = lead_w + tw + trail_w;
    const start_x = inner.x + @max(0, (inner.w - content_w) * 0.5);
    if (has_leading) {
        const slot = rect(start_x, r.y + (r.h - icon_side) / 2, icon_side, icon_side);
        if (p.loading) {
            try spinner(c, slot, ink);
        } else if (p.mark) |mark| try mark.paint(c, slot) else try c.icon(p.leading.?, slot, ink);
    }
    try c.labelWeight(rect(start_x + lead_w, inner.y, @min(avail_w, @ceil(tw) + 2), inner.h), p.label, font_px, weight, ink, false);
    if (p.trailing) |icon| {
        try c.icon(icon, rect(start_x + lead_w + tw + trail_gap, r.y + (r.h - trail_side) / 2, trail_side, trail_side), ink);
    }
    return v;
}
pub fn iconButton(c: *UiContext, id: u64, r: Rect, icon: IconId, opts: IconButtonOptions) !Interaction {
    const v = try c.control(id, r, !opts.disabled);
    const press = try ButtonPress.begin(c, id, v);
    if (!opts.disabled) press.trackPointer(c, r);
    const p = c.palette;
    const radius = ControlMetrics.radius(r.h);
    const tone: glass.ButtonTone = if (opts.active) .accent_subtle else .subtle;
    try glass.paintHoverLiquidButton(
        c,
        r,
        radius,
        tone,
        !opts.disabled and v.hovered,
        !opts.disabled and v.pressed,
        v.focused,
        opts.disabled,
        opts.active,
        press.hover,
        press.lean(c, r),
        std.math.clamp(press.amount, 0, 1),
        press.light,
    );
    const icon_side = opts.icon_size orelse std.math.clamp(@min(r.w, r.h) * 0.50, 12, 15);
    const icon_ink = if (opts.disabled)
        glass.buttonInk(p, tone, true)
    else if (opts.icon_color) |col|
        col
    else if (opts.active or v.hovered or v.pressed)
        glass.buttonInk(p, tone, false)
    else
        theme.fade(glass.buttonInk(p, tone, false), 0.74);
    try c.icon(icon, square(r, icon_side), icon_ink);
    press.apply(c, r);
    if (v.hovered and opts.tooltip.len > 0) {
        const elapsed = c.now - c.hover_since;
        if (elapsed >= 0.5) try tooltip(c, r, opts.tooltip) else c.scheduleWake(0.5 - elapsed);
    }
    return v;
}
pub fn selectionBadge(c: *UiContext, r: Rect) !void {
    try c.box(r, r.h / 2, glass.buttonInk(c.palette, .glass, false));
    const check = if (c.palette.dark) theme.hex(0x161719) else theme.hex(0xffffff);
    try c.icon(.check, r.inset(.all(@max(1, r.h * 0.13))), check);
}
pub fn selectableCard(c: *UiContext, id: u64, r: Rect, o: CardOptions) !Interaction {
    const v = try c.control(id, r, !o.disabled);
    if (v.clicked and !o.selected) c.requestFrame();
    const p = &c.palette;
    const amount = try liquid.fill.value(c, childId(id, 0x1a7c), if (o.selected) 1 else 0);
    const selected_ink = glass.buttonInk(p.*, .glass, o.disabled);
    const fill = theme.mix(p.surface, theme.fade(selected_ink, 0.10), amount);
    const edge = theme.mix(if (v.hovered) p.border_strong else p.border_subtle, theme.fade(selected_ink, 0.38), amount);
    try c.border(r, 12, surface(c, v, fill), edge, 1 + amount * 0.5);
    const light = try liquid.surfaceLight(c, id, r, v.down or v.clicked, v.pressed, if (c.pointer.x >= 0) c.pointer else .{ .x = r.x + r.w * 0.5, .y = r.y + r.h * 0.5 }, true);
    const rim_str = @max(if (o.selected or v.hovered) @as(f32, 0.28) else 0, 4 * amount * (1 - amount));
    if (rim_str > 0.005 or light.active()) try glass.paintControlOptics(c, r, 12, rim_str, 2 * amount - 1, amount, light);
    if (v.focused and c.focus_visible) try glass.buttonFocus(c, r, 12);
    var content = r.inset(.symmetric(13, 5));
    if (o.selected) {
        try selectionBadge(c, rect(content.right() - 18, content.y + (content.h - 18) / 2, 18, 18));
        content.w -= 25;
    }
    if (o.runtime != null or o.icon != null) {
        const mark = rect(content.x, content.y + (content.h - 22) / 2, 22, 22);
        if (o.runtime) |runtime| try c.agentTile(runtime, mark, o.selected) else try c.icon(o.icon.?, mark, if (o.selected) selected_ink else p.icon_muted);
        content.x += 30;
        content.w -= 30;
    }
    const h = if (o.subtitle.len > 0) content.h / 2 else content.h;
    try c.labelWeight(rect(content.x, content.y, content.w, h), o.label, 14, .semibold, if (o.disabled) p.text_subtle else p.text, false);
    if (o.subtitle.len > 0) try c.label(rect(content.x, content.y + h, content.w, h), o.subtitle, 12, p.text_muted, false);
    return v;
}
// Reserve a trailing control without moving any of the preceding labels on hover.
fn trailingSlot(content: *Rect, width: f32, height: f32, gap: f32) Rect {
    const w = @min(content.w, width);
    const h = @min(content.h, height);
    const slot = rect(content.right() - w, content.y + (content.h - h) / 2, w, h);
    content.w = @max(0, content.w - w - gap);
    return slot;
}

/// Model picker row aligned 1:1 with the Go/MyGo spec (38px single-line / 46px with subtitle, 8px radius).
pub fn modelRow(c: *UiContext, id: u64, r: Rect, opts: ModelRowOptions) !ModelRowResult {
    if (r.isEmpty()) return .{};
    const p = &c.palette;
    const hit_r = if (opts.external_hover_bg) rect(r.x, r.y - 1, r.w, r.h + 2) else r;
    const row = try c.control(id, hit_r, true);
    var content = r.inset(.{ .left = 9, .right = 8 });
    const check = if (opts.selected) trailingSlot(&content, 13, 13, 5) else Rect{};
    var result = ModelRowResult{ .clicked = row.clicked };
    // Pre-probe hover state (frame-0 pointer hit or prior-frame hover) so pill width includes sliders icon cleanly.
    const row_hot = opts.force_hovered or row.hovered or c.hovered == childId(id, 0) or c.hovered == childId(id, 1);
    const show_sliders = opts.show_config_icon and (opts.config_open or row_hot);
    const has_effort_icon = opts.effort_icon != null or opts.effort_runtime != null;
    const has_effort_badge = opts.effort.len > 0 or has_effort_icon;
    const effort_interactive = opts.show_config_icon;
    if (has_effort_badge and content.w >= 40) {
        const icon_w: f32 = if (has_effort_icon) 12 else 0;
        const text_w: f32 = if (opts.effort.len > 0) try labelWidth(c, opts.effort, 11.5, .medium) else 0;
        const sliders_w: f32 = if (show_sliders) 10.5 else 0;
        const parts: usize = @as(usize, @intFromBool(has_effort_icon)) + @as(usize, @intFromBool(opts.effort.len > 0)) + @as(usize, @intFromBool(show_sliders));
        const gaps: f32 = if (parts > 1) @as(f32, @floatFromInt(parts - 1)) * 4 else 0;
        const pad_x: f32 = if (effort_interactive) 17 else 6;
        const width = @min(content.w * 0.48, pad_x + icon_w + text_w + sliders_w + gaps);
        result.effort_rect = trailingSlot(&content, width, 24, 4);
    }
    const star_rect = if (content.w >= 48) trailingSlot(&content, 22, 22, 4) else Rect{};
    const star: Interaction = if (star_rect.isEmpty()) .{} else try c.control(childId(id, 0), star_rect, true);
    const pill = result.effort_rect;
    const effort: Interaction = if (pill.isEmpty() or !effort_interactive) .{} else try c.control(childId(id, 1), pill, true);
    result.star_clicked = star.clicked;
    result.effort_clicked = effort.clicked;
    result.hovered = opts.force_hovered or row.hovered or star.hovered or effort.hovered;
    if (row.clicked or star.clicked or effort.clicked) c.requestFrame();

    const row_rad: f32 = 8;
    if (opts.selected) {
        try glass.paintLiquidActivePill(c, r, row_rad, 1);
        try c.icon(.check, check, p.accent);
    } else if (opts.config_open) {
        try glass.paintGlassRowHighlight(c, r, row_rad, 1, 1);
    } else if (row.pressed) {
        try c.border(r, row_rad, p.surface_pressed, p.selection_edge, 1 / c.scale);
    } else if (!opts.external_hover_bg and result.hovered) {
        try glass.paintGlassRowHighlight(c, r, row_rad, 0, 1);
    }
    try c.focusRing(row.focused, r, row_rad);
    if (content.w > 0) {
        const side = @min(18, @min(content.h, content.w));
        const icon_rect = rect(content.x, content.y + (content.h - side) / 2, side, side);
        if (opts.brand_slug) |slug| try c.brandSlug(slug, icon_rect, opts.icon_color) else try c.icons.drawBrand(c.scene, opts.icon, icon_rect, opts.icon_color, p, c.scale);
        content = content.inset(.{ .left = side + 9 });
    }
    const weight: FontWeight = if (opts.selected) .semibold else .medium;
    if (opts.subtitle.len > 0 and content.h >= 34) {
        const title_h: f32 = 17;
        const sub_h: f32 = 14;
        const total_h = title_h + 1.5 + sub_h;
        const top_y = content.y + (content.h - total_h) / 2;
        try c.labelWeight(rect(content.x, top_y, content.w, title_h), opts.title, 13.5, weight, p.text, false);
        try c.label(rect(content.x, top_y + title_h + 1.5, content.w, sub_h), opts.subtitle, 11, p.text_subtle, false);
    } else {
        if (opts.context_badge.len > 0 and content.w >= 70) {
            const width = @min(content.w * 0.40, 12 + try labelWidth(c, opts.context_badge, 10.5, .medium));
            const title_width = @min(content.w - width - 5, try labelWidth(c, opts.title, 13.5, weight));
            const h = @min(content.h, 18);
            const badge_rect = rect(content.x + title_width + 5, content.y + (content.h - h) / 2, width, h);
            try c.box(badge_rect, 5, p.surface);
            try c.labelWeight(badge_rect.inset(.symmetric(4, 0)), opts.context_badge, 10.5, .medium, p.text_muted, true);
            content.w = title_width;
        }
        try c.labelWeight(content, opts.title, 13.5, weight, p.text, false);
    }
    if (!star_rect.isEmpty() and (opts.favorited or result.hovered or opts.config_open or (star.focused and c.focus_visible) or star.pressed)) {
        const star_rad = star_rect.h * 0.5;
        if (star.hovered or star.pressed) try c.border(star_rect, star_rad, if (star.pressed) p.surface_pressed else glass.glassHoverBg(p.*), glass.glassHoverBorder(p.*), 1 / c.scale);
        try c.icon(if (opts.favorited) .star_filled else .star, square(star_rect, @min(11.5, star_rect.h)), if (opts.favorited) p.warning else p.icon_muted);
        try c.focusRing(star.focused, star_rect, star_rad);
    }
    if (!pill.isEmpty()) {
        // Resting rows keep effort label clean & borderless; selected/hovered/config-open
        // rows elevate into a full-capsule Liquid Glass button.
        const pill_id = childId(id, 1);
        const pill_rad = ControlMetrics.radius(pill.h);
        const show_glass = effort_interactive and (opts.config_open or effort.hovered or effort.pressed or result.hovered or opts.selected or (effort.focused and c.focus_visible));
        const press: ButtonPress = if (effort_interactive) try ButtonPress.begin(c, pill_id, effort) else .{};
        defer if (effort_interactive) press.apply(c, pill);
        if (effort_interactive) press.trackPointer(c, pill);
        if (show_glass) {
            try glass.paintLiquidButtonEx(
                c,
                pill,
                pill_rad,
                if (opts.config_open) .accent_subtle else .glass,
                effort.hovered,
                effort.pressed,
                effort.focused,
                false,
                press.hover,
                press.lean(c, pill),
                std.math.clamp(press.amount, 0, 1),
                press.light,
            );
        }
        var label = pill.inset(if (effort_interactive) .{ .left = 8, .right = 9 } else .{ .left = 3, .right = 3 });
        if (has_effort_icon) {
            const side = @min(12, @min(label.w, label.h));
            const mark = rect(label.x, label.y + (label.h - side) / 2, side, side);
            if (opts.effort_runtime) |runtime| try c.runtimeBrand(runtime, mark, null) else try c.icons.drawBrand(c.scene, opts.effort_icon.?, mark, null, p, c.scale);
            label = label.inset(.{ .left = side + 4 });
        }
        if (show_sliders and label.w >= 10.4) {
            const s_rect = rect(label.right() - 10.5, label.y + (label.h - 10.5) / 2, 10.5, 10.5);
            try c.icon(.sliders_horizontal, s_rect, if (opts.config_open or effort.hovered) glass.buttonInk(p.*, .glass, false) else p.text_subtle);
            label.w = @max(0, label.w - 14.5);
        }
        if (opts.effort.len > 0) {
            const effort_ink = if (opts.config_open or effort.hovered or opts.selected or result.hovered) p.text else p.text_subtle;
            try c.labelWeight(label, opts.effort, 11.5, .medium, opts.effort_color orelse effort_ink, false);
        }
        if (effort_interactive and !show_glass) try c.focusRing(effort.focused, pill, pill_rad);
    }
    return result;
}
pub fn switchToggle(c: *UiContext, id: u64, r: Rect, checked: bool) !ToggleResult {
    return switchToggleEnabled(c, id, r, checked, true);
}

fn switchThumb(track: Rect, pos: f32, lift: f32) Rect {
    // Reference 137×60 rail, 81×51 resting lens, scaled to the hit slot.
    const unit = track.h / 60;
    const h = 51 * unit;
    const width = 81 * unit;
    const travel = track.w - width - 9 * unit;
    const center = track.x + track.w / 2 + (pos - 0.5) * travel;
    const scale = 1 + 0.55 * lift;
    return rect(center - width * scale / 2, track.y + (track.h - h * scale) / 2, width * scale, h * scale);
}

pub fn switchToggleEnabled(c: *UiContext, id: u64, r: Rect, checked: bool, enabled: bool) !ToggleResult {
    const hit = try c.control(id, r, enabled);
    const unit = @max(0, @min(0.355, r.w / 137, r.h / 60));
    if (unit == 0) return .{ .changed = false, .checked = checked };
    const track = rect(r.x + (r.w - 137 * unit) / 2, r.y + (r.h - 60 * unit) / 2, 137 * unit, 60 * unit);
    const drag = try c.memory(childId(id, 0xD6A6));
    var next = checked != hit.clicked;
    const origin: f32 = @floatFromInt(@intFromBool(checked));
    const span = 47 * unit;
    if (enabled) for (c.events.items) |event| {
        if (event.target != id) continue;
        switch (event.input) {
            .down => |point| {
                drag.scroll_x = point.x;
                drag.scalar = point.x;
                drag.stamp = c.now;
                drag.flag = false;
            },
            .move => |point| if (event.dragging) {
                if (@abs(point.x - drag.scroll_x) > 3) drag.flag = true;
                if (c.now - drag.stamp > 0.08) {
                    drag.stamp = c.now;
                    drag.scalar = point.x;
                }
            },
            .up => |point| {
                if (drag.flag) {
                    const age = c.now - drag.stamp;
                    const speed = (point.x - drag.scalar) / @max(0.008, age);
                    const cancel = @abs(point.y - track.y - track.h / 2) > 24;
                    next = if (cancel) checked else if (age <= 0.08 and @abs(speed) >= 110) speed > 0 else origin + (point.x - drag.scroll_x) / span > 0.5;
                }
                drag.flag = false;
            },
            .blur => drag.flag = false,
            else => {},
        }
    };
    if (!hit.pressed) drag.flag = false;
    const active = drag.flag;
    const target = if (active) std.math.clamp(origin + (c.pointer.x - drag.scroll_x) / span, 0, 1) else @as(f32, @floatFromInt(@intFromBool(next)));
    const p = c.palette;
    if (!enabled) {
        (try c.memory(id)).spring = .init(origin);
        (try c.memory(childId(id, 0x4844))).spring = .init(0);
        try c.border(track, track.h / 2, theme.withAlpha(p.border_strong, 0.35), p.border_subtle, 1 / c.scale);
        try c.box(switchThumb(track, origin, 0), track.h / 2, theme.withAlpha(p.text_subtle, 0.55));
        return .{ .changed = false, .checked = checked };
    }
    const position = try (if (active) liquid.follow else liquid.toggle).value(c, id, target);
    const pos = std.math.clamp(position, 0, 1);
    const travelling = !active and @abs(position - target) > 0.08;
    const pressure = try liquid.press.value(c, childId(id, 0x4844), if (hit.pressed or travelling) 1 else 0);
    // Exact `pressedLens` bounds (`physics.ts`): size allows spring overshoot [-0.12, 1.15],
    // while optical clarity (`pc`) clamps to [0, 1].
    const p_bounce = if (c.scheduler.reduce_motion or !liquid.optics(c)) 0 else std.math.clamp(pressure, -0.12, 1.15);
    const pc = if (c.scheduler.reduce_motion or !liquid.optics(c)) 0 else std.math.clamp(pressure, 0, 1);
    const off = if (p.glass_level <= 0.005 or theme.system_high_contrast)
        theme.mix(p.border_strong, p.surface_raised, 0.25)
    else if (p.dark)
        theme.rgba(255, 255, 255, 0.18)
    else
        theme.rgba(120, 124, 134, 0.28);
    const off_rim = if (hit.hovered or theme.system_high_contrast)
        p.border_strong
    else if (p.dark)
        theme.rgba(255, 255, 255, 0.14)
    else
        theme.rgba(15, 23, 42, 0.10);
    const active_fill = theme.mix(off, p.accent_fill, pos);
    const track_rim = theme.mix(off_rim, theme.withAlpha(p.accent_fill, 0), pos);
    try c.border(track, track.h / 2, active_fill, track_rim, 1 / c.scale);
    const knob = switchThumb(track, position, p_bounce);
    const sw_light = try liquid.surfaceLight(c, childId(id, 0x4845), knob, hit.down, hit.pressed, if (c.pointer.x >= 0) c.pointer else .{ .x = knob.x + knob.w * 0.5, .y = knob.y + knob.h * 0.5 }, false);
    const dx = c.pointer.x - (knob.x + knob.w * 0.5);
    const dy = c.pointer.y - (knob.y + knob.h * 0.5);
    const dl = @sqrt(dx * dx + dy * dy);
    const has_ptr = (hit.hovered or hit.pressed) and c.pointer.x >= 0 and dl > 1;
    try glass.paintGlassThumb(c, knob, active_fill, pc, 2 * pos - 1, 1);
    try c.refraction.rail(c, knob, pc, 1, .{
        .area = track,
        .fill = track,
        .idle = off,
        .active = active_fill,
        .refract_ratio = 28.0 / 120.0,
        .frost_at_rest = 1.0,
        .cursor_dir = if (has_ptr) .{ dx / dl, dy / dl } else .{ 0.707, -0.707 },
        .cursor_mix = if (has_ptr) 0.85 else 0,
        .light = sw_light,
    });
    if (pc > 0.04 and liquid.optics(c)) {
        const off_edge = if (p.dark) theme.rgba(255, 255, 255, 0.26 * pc) else theme.rgba(15, 23, 42, 0.12 * pc);
        const on_edge = theme.withAlpha(theme.mix(p.accent_fill, theme.hex(0xffffff), 0.24), 0.44 * pc);
        try c.border(knob, knob.h * 0.5, @splat(0), theme.mix(off_edge, on_edge, pos), 1 / c.scale);
    }
    if (sw_light.active() and pc <= 0.028) try glass.paintPressLight(c, knob, knob.h * 0.5, sw_light);
    try c.focusRing(hit.focused, track, track.h / 2);
    return .{ .changed = next != checked, .checked = next };
}
/// Checkbox matching `controls/Checkbox.tsx`: recessed well, animated accent fill (`ω=18, ζ=1`),
/// progressively drawn checkmark stroke, and an overhanging `1.2×` clear liquid glass cap that
/// swells (`1.18×`) on `SPRINGS.press` (`ω=16, ζ=0.60`) and refracts the well + checkmark.
pub fn checkbox(c: *UiContext, id: u64, r: Rect, checked: bool, label: []const u8) !ToggleResult {
    const v = try c.control(id, r, true);
    const next = checked != v.clicked;
    const d = @min(15, @min(r.w, r.h));
    const slot = rect(r.x, r.y + (r.h - d) / 2, d, d);
    const on = std.math.clamp(try liquid.fill.value(c, childId(id, 0xc4ec), if (next) 1 else 0), 0, 1);
    const hold = try liquid.press.value(c, childId(id, 0xc4ed), if (v.pressed or v.clicked) 1 else 0);
    const lift_bounce = if (c.scheduler.reduce_motion) 0 else std.math.clamp(hold, -0.12, 1.15);
    const lift = if (c.scheduler.reduce_motion) 0 else std.math.clamp(hold, 0, 1);
    const cap_side = d * 1.2 * (1 + 0.18 * lift_bounce);
    const cap_r = square(slot, cap_side);
    const light = try liquid.surfaceLight(c, childId(id, 0xc4ee), cap_r, v.down or v.clicked, v.pressed, if (c.pointer.x >= 0) c.pointer else .{ .x = slot.x + slot.w * 0.5, .y = slot.y + slot.h * 0.5 }, true);

    // 1. Recessed well + animated gradient fill + crisp fallback checkmark.
    const pal = c.palette;
    const well_bg = if (v.hovered) glass.glassHoverBg(pal) else glass.choiceTrackColors(pal).bg;
    if (on < 1) try c.border(slot, 4, well_bg, theme.withAlpha(pal.border_strong, pal.border_strong[3] * (1 - on)), 1.25);
    if (on > 0.002) {
        const first = c.scene.items.items.len;
        const clip = c.scene.clips.items.len;
        const q = c.pixels(slot);
        const dx = @sin(135.0 * std.math.pi / 180.0);
        const dy = -@cos(135.0 * std.math.pi / 180.0);
        const half = (@abs(q[2] * dx) + @abs(q[3] * dy)) / 2;
        const cx = q[0] + q[2] / 2;
        const cy = q[1] + q[3] / 2;
        try c.scene.gradient(q, 4 * c.scale, false, .{ cx - dx * half, cy - dy * half, cx + dx * half, cy + dy * half }, &.{
            .{ .at = 0, .color = pal.send_grad[0] },
            .{ .at = 1, .color = pal.send_grad[1] },
        });
        if (on > 0.05) {
            const check_side = @min(10.5, d - 2.5);
            const check_r = square(slot, check_side);
            // Progressive horizontal reveal clip approximates stroke-dashoffset when vector fallback paints.
            if (on < 0.995) {
                try c.scene.pushClip(c.pixels(rect(check_r.x, check_r.y, check_r.w * on, check_r.h)), 0);
                try c.icon(.check, check_r, theme.hex(0xffffff));
                try c.scene.popClip();
            } else {
                try c.icon(.check, check_r, theme.hex(0xffffff));
            }
        }
        if (on < 1) c.scene.applyPoseAndOpacity(first, clip, 0, 0, 1, 1, 0, 0, on);
    }

    // 2. Overhanging 1.2× clear liquid glass cap: live local refraction while
    // hovered/pressed/toggling, zero-texture vector clear glass cap at rest.
    if (liquid.optics(c)) {
        const animating = lift > 0.015 or (on > 0.005 and on < 0.995) or v.hovered or light.active();
        if (animating and c.renderer != null and !c.scheduler.reduce_motion) {
            try c.refraction.cap(c, cap_r, slot, 4, on, on, lift, light);
        } else {
            const cap_rad = 4 * 1.2;
            const sh_q = c.pixels(rect(cap_r.x, cap_r.y + 1 + lift * 1.5, cap_r.w, cap_r.h));
            try c.scene.shadow(sh_q, cap_rad * c.scale, theme.rgba(0, 0, 0, if (pal.dark) 0.24 else 0.11), (1.8 + lift * 2.2) * c.scale, c.pixels(cap_r), false);
            try glass.paintControlOptics(c, cap_r, cap_rad, 0.55 + 0.45 * lift, 0, lift, light);
        }
    }

    try c.focusRing(v.focused, slot, 4);
    try c.label(rect(slot.right() + 8, r.y, @max(0, r.w - d - 8), r.h), label, 12, pal.text, false);
    return .{ .changed = v.clicked, .checked = next };
}
pub fn slider(c: *UiContext, id: u64, r: Rect, value: f32, o: SliderOptions) !SliderResult {
    const v = try c.control(id, r, true);
    const label_w: f32 = if (o.show_value) @min(42, r.w * 0.32) else 0;
    const inset = @min(10, @max(0, (r.w - label_w - 1) / 2));
    const width = @max(1, r.w - label_w - 2 * inset);
    const start = r.x + inset;
    var next = std.math.clamp(value, 0, 1);
    const fx_key = childId(id, 0x5268);
    const cur_thumb_x = start + width * next;
    for (c.events.items) |e| if (e.target == id) {
        switch (e.input) {
            .down => |p| {
                const slot = try c.fx(fx_key, .{ .slider = .{} });
                slot.payload.slider.light.triggerPress(r, p, c.now, false, false);
                const half_thumb = @max(14, @min(r.h * 0.85, 22));
                if (@abs(p.x - cur_thumb_x) <= half_thumb) {
                    slot.payload.slider.grabbed_thumb = true;
                    slot.payload.slider.grab_offset = p.x - cur_thumb_x;
                } else {
                    slot.payload.slider.grabbed_thumb = false;
                    slot.payload.slider.grab_offset = 0;
                    next = std.math.clamp((p.x - start) / width, 0, 1);
                }
            },
            .move => |p| if (v.pressed) {
                const off: f32 = if (c.fxGet(fx_key)) |slot| (if (slot.payload.slider.grabbed_thumb) slot.payload.slider.grab_offset else 0) else 0;
                next = std.math.clamp((p.x - off - start) / width, 0, 1);
            },
            .up => |p| {
                const off: f32 = if (c.fxGet(fx_key)) |slot| blk: {
                    const g = if (slot.payload.slider.grabbed_thumb) slot.payload.slider.grab_offset else 0;
                    slot.payload.slider.grabbed_thumb = false;
                    slot.payload.slider.grab_offset = 0;
                    break :blk g;
                } else 0;
                next = std.math.clamp((p.x - off - start) / width, 0, 1);
            },
            .blur => if (c.fxGet(fx_key)) |slot| {
                slot.payload.slider.grabbed_thumb = false;
                slot.payload.slider.grab_offset = 0;
            },
            .key => |k| next = std.math.clamp(switch (k.code) {
                .right, .up => next + o.step,
                .left, .down => next - o.step,
                .home => 0,
                .end => 1,
                else => next,
            }, 0, 1),
            else => {},
        }
    };
    const y = r.y + r.h / 2;
    try paintRange(c, id, v, rect(start, r.y, width, r.h), next, null);
    if (o.show_value) {
        var buf: [12]u8 = undefined;
        try badge(c, rect(r.right() - label_w, y - 10, label_w, 20), try std.fmt.bufPrint(&buf, "{d}%", .{@as(u32, @intFromFloat(@round(100 * next)))}), .accent);
    }
    return .{ .changed = next != value, .value = next };
}

/// Rail endpoints match the input mapping. Quantized settings keep their
/// detent and keyboard increments while using the exact `RangeSlider.tsx`
/// smoothed velocity stretch, press bounce `[-0.12, 1.15]`, and cursor-aimed refraction.
pub fn paintRange(c: *UiContext, id: u64, hit: Interaction, area: Rect, next: f32, detent: ?f32) !void {
    const key = childId(id, 0x5267);
    const fx_key = childId(id, 0x5268);
    const pos = std.math.clamp(try liquid.range.value(c, key, next), 0, 1);
    const speed: f32 = @floatCast(c.state.getPtr(key).?.spring.?.velocity);
    const engaged = hit.pressed or hit.clicked or @abs(pos - next) * area.w > 0.8;
    const pressure = try liquid.press.value(c, childId(id, 0x1e45), if (engaged) 1 else 0);
    const p_bounce = if (c.scheduler.reduce_motion or !liquid.optics(c)) 0 else std.math.clamp(pressure, -0.12, 1.15);
    const pc = if (c.scheduler.reduce_motion or !liquid.optics(c)) 0 else std.math.clamp(pressure, 0, 1);

    // Smoothed velocity stretch (`s.stretch += (target - s.stretch) * min(1, dt * 18)` in `RangeSlider.tsx`).
    const target_stretch = if (c.scheduler.reduce_motion) 0 else std.math.clamp(speed * area.w * 0.00045, -0.04, 0.04);
    var stretch: f32 = 0;
    var light_sample: liquid.LightSample = .{};
    if (engaged or @abs(target_stretch) > 0.0005 or c.fxGet(fx_key) != null) {
        const slot = try c.fx(fx_key, .{ .slider = .{} });
        const dt = slot.stepDelta(c.now, hit.down);
        const sf = &slot.payload.slider;
        if (hit.down and !sf.grabbed_thumb) sf.light.triggerPress(area, if (c.pointer.x >= 0) c.pointer else .{ .x = area.x + area.w * pos, .y = area.y + area.h * 0.5 }, c.now, false, false);
        const alpha_s: f32 = @floatCast(@min(1.0, dt * 18.0));
        sf.stretch += (target_stretch - sf.stretch) * alpha_s;
        if (@abs(sf.stretch) < 0.0004 and @abs(target_stretch) < 0.0004) sf.stretch = 0;
        stretch = sf.stretch;
        const l_act = sf.light.step(hit.pressed, c.now, dt, c.scheduler.reduce_motion);
        light_sample = sf.light.sample(area, c.palette.dark);
        const slider_active = l_act or @abs(sf.stretch) > 0.0004;
        slot.active = slider_active;
        if (slider_active) {
            c.animateVelocity(160);
        } else if (!engaged and !sf.grabbed_thumb and sf.light.isIdle()) {
            c.removeFx(fx_key);
        }
    }

    const y = area.y + area.h / 2;
    const rail = rect(area.x, y - 3, area.w, 6);
    const trk = glass.choiceTrackColors(c.palette);
    const fill = rect(area.x, rail.y, area.w * pos, rail.h);
    try c.border(rail, 3, trk.bg, trk.rim, 1 / c.scale);
    const tick = if (detent) |fraction| area.x + area.w * fraction else null;
    if (tick) |x| try c.box(rect(x - 0.75, y - 5.5, 1.5, 11), 0.75, theme.withAlpha(c.palette.text_subtle, 0.45));
    if (pos > 0) {
        if (liquid.optics(c) and fill.w > 4) {
            const fq = c.pixels(fill);
            try c.scene.gradient(fq, 3 * c.scale, false, .{ fq[0], fq[1], fq[0] + fq[2], fq[1] }, &.{
                .{ .at = 0, .color = c.palette.accent_fill },
                .{ .at = 1, .color = glass.dinggaoCaustic(c.palette) },
            });
            // Subtle precision ticks along filled slider rail (`motion-liquid-slider`).
            if (area.w >= 110) {
                const tick_col = theme.withAlpha(theme.hex(0xffffff), 0.24);
                const steps: usize = 10;
                for (1..steps) |si| {
                    const fx = area.x + area.w * (@as(f32, @floatFromInt(si)) / @as(f32, @floatFromInt(steps)));
                    if (fx >= fill.right() - 4) break;
                    const th: f32 = if (si % 2 == 0) 3.4 else 2.2;
                    try c.box(rect(fx - 0.5, y - th * 0.5, 1, th), 0.5, tick_col);
                }
            }
        } else {
            try c.box(fill, 3, c.palette.accent_fill);
        }
    }
    const unit = @max(0, @min(6.0 / 32.0, area.h / 120, area.w / 245));
    const h = unit * (68 + 52 * p_bounce) * (1 - @abs(stretch) * 0.45);
    const tw = unit * (132 + 113 * p_bounce) * (1 + @abs(stretch));
    const cx = area.x + area.w * pos;
    const inset = @min(area.w / 2, tw * 0.5 * (1 - 0.44 * pc));
    const center = std.math.clamp(cx - unit * (22 * pc + 60 * stretch), area.x + inset, area.right() - inset);
    const thumb = rect(center - tw / 2, y - h / 2, tw, h);
    if (tw > 0) {
        const dx = c.pointer.x - center;
        const dy = c.pointer.y - y;
        const dl = @sqrt(dx * dx + dy * dy);
        const has_ptr = (hit.hovered or hit.pressed) and c.pointer.x >= 0 and dl > 1;
        try glass.paintGlassThumb(c, thumb, c.palette.accent_fill, pc, stretch * 22, 1);
        try c.refraction.rail(c, thumb, pc, 1, .{
            .area = rail,
            .fill = fill,
            .idle = trk.bg,
            .active = c.palette.accent_fill,
            .detent = tick,
            .refract_ratio = 37.0 / 120.0,
            .frost_at_rest = 1.0,
            .cursor_dir = if (has_ptr) .{ dx / dl, dy / dl } else .{ 0.707, -0.707 },
            .cursor_mix = if (has_ptr) 0.85 else 0,
            .light = light_sample,
        });
        if (light_sample.active() and pc <= 0.028) try glass.paintPressLight(c, thumb, h * 0.5, light_sample);
    }
    try c.focusRing(hit.focused, thumb, h / 2);
}
fn segment(r: Rect, i: f32, count: usize, vertical: bool) Rect {
    if (vertical) {
        const h = r.h / num(count);
        return rect(r.x, r.y + h * i, r.w, h);
    }
    const w = r.w / num(count);
    return rect(r.x + w * i, r.y, w, r.h);
}
fn labelWidth(c: *UiContext, text: []const u8, px: f32, weight: FontWeight) !f32 {
    if (text.len == 0) return 0;
    const m = try c.text.measure(text, .{ .px = px * c.scale, .weight = weight }, 0);
    return m.width / c.scale;
}
fn coveredByPill(tile: Rect, pill: Rect, vertical: bool) f32 {
    const part = tile.intersect(pill);
    return if (vertical) part.h / @max(1, tile.h) else part.w / @max(1, tile.w);
}
fn itemSurface(c: *UiContext, id: u64, r: Rect, selected: bool) !void {
    const hover_t = try c.tweenInteractive(childId(id, 777), if (!selected and c.hovered == id and c.pressed == null) 1 else 0, 0.12, .disclosureOpen);
    if (c.pressed == id) {
        try c.box(r, r.h / 2, c.palette.surface_pressed);
    } else if (!selected and hover_t > 0.005) {
        const bg = glass.glassHoverBg(c.palette);
        try c.box(r, r.h / 2, theme.withAlpha(bg, bg[3] * hover_t));
    }
    if (c.layout.focused == id and c.focus_visible) try c.border(r, r.h / 2, clear, c.palette.focus, 1);
}
const segment_padding: f32 = 10;
const segment_min_padding: f32 = 3;

// Reserve both weights so selecting a different label never changes the hit
// rectangles or pushes the last digit of a counter into an ellipsis.
fn segmentLabelWidth(c: *UiContext, label: []const u8) !f32 {
    const normal = try labelWidth(c, label, 12, numericWeight(540));
    const selected = try labelWidth(c, label, 12, numericWeight(600));
    return @ceil(@max(normal, selected));
}

pub fn segmentedWidth(c: *UiContext, labels: []const []const u8, height: f32) !f32 {
    if (labels.len == 0) return 0;
    var width = 2 * ControlMetrics.segmentInset(@min(height, ControlMetrics.regular)) + ControlMetrics.segment_gap * num(labels.len - 1);
    for (labels) |label| width += 2 * segment_padding + try segmentLabelWidth(c, label);
    return width;
}

pub fn segmentedControl(c: *UiContext, id: u64, r: Rect, labels: []const []const u8, active: usize) !IndexResult {
    return segmentedControlOpts(c, id, r, labels, active, .{});
}

pub fn segmentedControlOpts(c: *UiContext, id: u64, r: Rect, labels: []const []const u8, active: usize, opts: struct { snap_on_change: bool = false }) !IndexResult {
    if (labels.len == 0) return .{ .index = active, .changed = false };
    const track = ControlMetrics.segmentTrack(r);
    const inner = track.inset(.all(ControlMetrics.segmentInset(track.h)));
    const gap = ControlMetrics.segment_gap;
    const total_gap = gap * num(labels.len - 1);
    const avail_w = @max(1, inner.w - total_gap);
    const tiles = try c.temp().alloc(Rect, labels.len);
    var natural: f32 = 0;
    for (labels, tiles) |label, *tile| {
        tile.* = inner;
        tile.w = try segmentLabelWidth(c, label);
        natural += tile.w;
    }
    // Spend the gaps around text before shrinking the labels themselves.
    const padding = @max(2 * segment_min_padding, (avail_w - natural) / num(labels.len));
    const shrink = @min(1, avail_w / (natural + padding * num(labels.len)));
    var x = inner.x;
    for (tiles) |*tile| {
        tile.x = x;
        tile.w = (tile.w + padding) * shrink;
        x = tile.right() + gap;
    }
    const result = try liquid.choose(c, id, tiles, active, .{ .bar = true, .snap_on_change = opts.snap_on_change });
    const instant = c.instant_transition;
    defer c.instant_transition = instant;
    if (opts.snap_on_change and result.changed) c.instant_transition = true;
    const pill = result.lens.bounds;
    try result.paintTrack(c, track, track.h / 2);
    try result.lens.paint(c, pill, inner.h / 2, 1);
    const hover_wash = c.palette.surface_hover;
    for (labels, tiles, 0..) |label, tile, i| {
        const key = childId(id, i);
        const selected = i == result.index;
        const hovered = c.hovered == key and c.pressed == null;
        const hover_t = try c.tweenInteractive(childId(key, 777), if (!selected and hovered) 1 else 0, 0.12, .disclosureOpen);
        if (!selected and hover_t > 0.005) {
            try c.box(tile, tile.h / 2, theme.withAlpha(hover_wash, hover_wash[3] * hover_t));
        }
        try c.focusRing(c.layout.focused == key, tile, tile.h / 2);
        const ink = theme.mix(c.palette.text_muted, c.palette.text, @max(hover_t, coveredByPill(tile, pill, false)));
        const weight = if (selected) numericWeight(600) else numericWeight(540);
        const first = c.scene.items.items.len;
        const clip = c.scene.clips.items.len;
        try c.labelWeight(tile.inset(.symmetric(segment_min_padding, 0)), label, 12, weight, ink, true);
        result.lens.magnify(c, tile, first, clip);
    }
    return .{ .index = result.index, .changed = result.changed };
}

test "segmented counts fit at either weight and keep their hit targets when selected" {
    const t = std.testing;
    const c = try UiContext.init(t.allocator, null);
    defer c.deinit();
    c.scheduler.reduce_motion = true;
    for ([_]f32{ 1, 1.25, 5.0 / 3.0, 2 }) |scale| {
        for ([_][5][]const u8{
            .{ "技能 (64)", "MCP (0)", "插件 (0)", "钩子 (0)", "本机导入 (380)" },
            .{ "Skills (64)", "MCP (17)", "Plugins (9)", "Hooks (5)", "Host import (1234)" },
        }) |labels| {
            var initial: [labels.len]Rect = undefined;
            for (0..labels.len) |selected| {
                try c.beginFrame(1440, 120, scale, c.now + 0.1);
                // Narrow the available padding without making labels elide.
                const width = try segmentedWidth(c, &labels, 32) - 24;
                const lookups = c.text.layout_hits + c.text.layout_misses;
                _ = try segmentedControl(c, 42, rect(4, 4, width, 32), &labels, selected);
                // The single-line label path only looks up a layout for ellipsis.
                try t.expectEqual(lookups, c.text.layout_hits + c.text.layout_misses);
                _ = try c.finishFrame(false);
                for (0..labels.len) |i| {
                    const tile = for (c.layout.regions.items) |region| {
                        if (region.id == childId(42, i)) break region.rect;
                    } else return error.MissingSegment;
                    if (selected == 0) initial[i] = tile else try t.expectEqual(initial[i], tile);
                }
            }
        }
    }
}

pub fn tabs(c: *UiContext, id: u64, r: Rect, items: []const Tab, active: usize, orientation: Orientation) !IndexResult {
    if (items.len == 0) return .{ .index = active, .changed = false };
    const vertical = orientation == .vertical;
    const track_rad = if (vertical) @as(f32, 12) else r.h / 2;
    const inner = r.inset(.all(2.5));
    const tiles = try c.temp().alloc(Rect, items.len);
    for (tiles, 0..) |*tile, i| tile.* = segment(inner, num(i), items.len, vertical);
    const result = try liquid.choose(c, id, tiles, active, .{ .vertical = vertical, .bar = true });
    const pill = result.lens.bounds;
    try result.paintTrack(c, r, track_rad);
    try result.lens.paint(c, pill, if (vertical) 9 else inner.h / 2, 1);
    for (items, tiles, 0..) |item, raw_tile, i| {
        const tile = rect(raw_tile.x + result.pull.x, raw_tile.y + result.pull.y, raw_tile.w, raw_tile.h);
        const key = childId(id, i);
        const selected = i == result.index;
        const hovered = c.hovered == key;
        try itemSurface(c, key, tile, selected);
        const coverage = coveredByPill(tile, pill, vertical);
        const ink = theme.mix(c.palette.text_muted, c.palette.text, if (hovered) 1 else coverage);
        const icon_ink = theme.mix(c.palette.icon_muted, c.palette.text, coverage);
        const first = c.scene.items.items.len;
        const clip = c.scene.clips.items.len;
        var content = tile.inset(.symmetric(8, 0));
        if (item.icon) |icon| {
            if (!vertical and item.badge_count == null and tile.h >= 47 and tile.w >= 56) {
                const cx = tile.x + tile.w / 2;
                const cy = tile.y + tile.h / 2;
                try c.icon(icon, rect(cx - 10, cy - 19, 20, 20), icon_ink);
                try c.labelWeight(rect(content.x, cy + 3, content.w, 16), item.label, 11, .semibold, ink, true);
                result.lens.magnify(c, tile, first, clip);
                continue;
            }
            if (!vertical and item.badge_count == null) {
                const label_w = try labelWidth(c, item.label, 12, numericWeight(540));
                content = content.inset(.symmetric(@max(0, (content.w - 18 - label_w) / 2), 0));
            }
            try c.icon(icon, rect(content.x, tile.y + (tile.h - 13) / 2, 13, 13), icon_ink);
            content.x += 18;
            content.w = @max(0, content.w - 18);
        }
        if (item.badge_count) |count| {
            var buf: [24]u8 = undefined;
            const s = try std.fmt.bufPrint(&buf, "{d}", .{count});
            const bw = num(s.len) * 7 + 12;
            try badge(c, rect(content.right() - bw, tile.y + (tile.h - 18) / 2, bw, 18), s, .neutral);
            content.w = @max(0, content.w - (bw + 4));
        }
        try c.labelWeight(content, item.label, 12, numericWeight(540), ink, !vertical and item.icon == null);
        result.lens.magnify(c, tile, first, clip);
    }
    return .{ .index = result.index, .changed = result.changed };
}
pub const ButtonGroupItem = struct {
    label: []const u8 = "",
    icon: ?IconId = null,
    active: bool = false,
    disabled: bool = false,
};

/// Shared single-body Liquid Glass button group (`GlassButtonGroup`):
/// hovering any item swells the whole glass capsule; pressing injects `LIGHT` + `GLOW`
/// at the pressed item's coordinates while separating siblings with crisp hairlines.
pub fn buttonGroup(c: *UiContext, id: u64, r: Rect, items: []const ButtonGroupItem) !?usize {
    if (items.len == 0 or r.isEmpty()) return null;
    const radius = ControlMetrics.radius(r.h);
    var any_hit = Interaction{};
    var clicked_idx: ?usize = null;
    var active_press_at: ctx.Point = .{ .x = r.x + r.w * 0.5, .y = r.y + r.h * 0.5 };
    const slot_w = r.w / num(items.len);
    const hits = try c.temp().alloc(Interaction, items.len);
    for (items, hits, 0..) |it, *h, i| {
        const tile = rect(r.x + slot_w * num(i), r.y, slot_w, r.h);
        h.* = try c.control(childId(id, i), tile, !it.disabled);
        if (h.hovered) any_hit.hovered = true;
        if (h.pressed) {
            any_hit.pressed = true;
            active_press_at = if (c.pointer.x >= 0) c.pointer else .{ .x = tile.x + tile.w * 0.5, .y = tile.y + tile.h * 0.5 };
        }
        if (h.down) {
            any_hit.down = true;
            active_press_at = if (c.pointer.x >= 0) c.pointer else .{ .x = tile.x + tile.w * 0.5, .y = tile.y + tile.h * 0.5 };
        }
        if (h.clicked) {
            any_hit.clicked = true;
            clicked_idx = i;
        }
    }
    const press = try ButtonPress.begin(c, id, any_hit);
    defer press.apply(c, r);
    press.trackPointer(c, r);
    const pal = c.palette;
    const group_light = try liquid.surfaceLight(c, id, r, any_hit.down or any_hit.clicked, any_hit.pressed, active_press_at, true);
    try glass.paintLiquidButtonEx(c, r, radius, .glass, any_hit.hovered, any_hit.pressed, false, false, press.hover, press.lean(c, r), std.math.clamp(press.amount, 0, 1), group_light);
    for (items, hits, 0..) |it, h, i| {
        const tile = rect(r.x + slot_w * num(i), r.y, slot_w, r.h);
        if (i > 0) try c.divider(rect(tile.x, tile.y + tile.h * 0.22, 1 / c.scale, tile.h * 0.56));
        const hover_t = try c.tweenInteractive(childId(childId(id, i), 777), if (!it.active and h.hovered and !it.disabled) 1 else 0, 0.12, .disclosureOpen);
        if (it.active) {
            try glass.paintLiquidButton(c, tile.inset(.all(2)), @max(@as(f32, 4), radius - 2), .accent_subtle, h.hovered, h.pressed, false, it.disabled, 0, 0, .{});
        } else if (hover_t > 0.005 and !it.disabled) {
            const bg = glass.glassHoverBg(pal);
            try c.box(tile.inset(.all(2)), @max(@as(f32, 4), radius - 2), theme.withAlpha(bg, bg[3] * hover_t));
        }
        if (h.focused and c.focus_visible) try c.border(tile, radius, clear, glass.buttonInk(pal, .glass, false), theme.focusRingWidth());
        const base = glass.buttonInk(pal, .glass, it.disabled);
        const ink = if (it.disabled or it.active or h.hovered or h.pressed) base else theme.fade(base, 0.74);
        if (it.icon) |ic| {
            const side: f32 = 13;
            if (it.label.len == 0) {
                try c.icon(ic, square(tile, side), ink);
            } else {
                const lw = try labelWidth(c, it.label, 12, numericWeight(540));
                const start_x = tile.x + @max(6, (tile.w - side - 5 - lw) * 0.5);
                try c.icon(ic, rect(start_x, tile.y + (tile.h - side) * 0.5, side, side), ink);
                try c.labelWeight(rect(start_x + side + 5, tile.y, @max(0, tile.right() - 6 - (start_x + side + 5)), tile.h), it.label, 12, numericWeight(540), ink, false);
            }
        } else if (it.label.len > 0) {
            try c.labelWeight(tile.inset(.symmetric(6, 0)), it.label, 12, numericWeight(540), ink, true);
        }
    }
    return clicked_idx;
}

pub fn badge(c: *UiContext, r: Rect, s: []const u8, tone: Tone) !void {
    const ink = toneColor(c, tone);
    const rad = r.h / 2;
    const pal = c.palette;
    const fill = theme.mix(pal.surface, ink, if (pal.dark) 0.18 else 0.14);
    if (liquid.optics(c)) {
        try c.border(r, rad, fill, theme.withAlpha(ink, if (pal.dark) 0.28 else 0.22), 1 / c.scale);
        try glass.paintControlLens(c, r, rad, 0.34, 0, 0);
    } else {
        try c.box(r, rad, fill);
    }
    try c.label(r.inset(.symmetric(3, 0)), s, 11, ink, true);
}
pub fn divider(c: *UiContext, r: Rect, vertical: bool) !void {
    const px = 1 / c.scale;
    try c.divider(if (vertical) rect(r.x + (r.w - px) / 2, r.y, px, r.h) else rect(r.x, r.y + (r.h - px) / 2, r.w, px));
}

test "section rules stay visible on all panels and hairlines land on device pixels" {
    const t = std.testing;
    const prior = theme.system_high_contrast;
    defer theme.system_high_contrast = prior;
    const c = try UiContext.init(t.allocator, null);
    defer c.deinit();
    for (std.enums.values(theme.Preset)) |preset| {
        for ([_]bool{ false, true }) |dark| {
            theme.system_high_contrast = false;
            const p = theme.palette(preset, dark);
            const ink = theme.dividerColor(p);
            const line = theme.mix(p.panel_opaque, ink, ink[3]);
            const ratio = theme.contrastRatio(line, p.panel_opaque);
            try t.expect(ratio >= 1.25 and ratio < 2);
            theme.system_high_contrast = true;
            const high = theme.dividerColor(p);
            try t.expect(theme.contrastRatio(theme.mix(p.panel_opaque, high, high[3]), p.panel_opaque) >= 2);
        }
    }
    theme.system_high_contrast = false;
    for ([_]f32{ 1, 1.25, 1.5, 2 }) |scale| {
        try c.beginFrame(200, 200, scale, scale);
        try divider(c, rect(8, 12.3, 72, 4), false);
        try divider(c, rect(16.7, 8, 4, 72), true);
        try c.divider(rect(8, 24, 72, 1));
        const items = c.scene.items.items;
        try t.expectEqual(3, items.len);
        for (items[0..2], [_]usize{ 1, 0 }) |item, axis| {
            try t.expectEqual(@round(item.i.rect[axis]), item.i.rect[axis]);
            try t.expectEqual(1, item.i.rect[axis + 2]);
            try t.expectEqual(theme.dividerColor(c.palette), item.i.color);
        }
        try t.expectEqual(scale, items[2].i.rect[3]);
        _ = try c.finishFrame(false);
    }
}

pub fn progressBar(c: *UiContext, r: Rect, fraction: f32, tone: Tone) !void {
    const track = theme.withAlpha(c.palette.text_subtle, if (c.palette.dark) 0.24 else 0.22);
    try c.box(r, r.h / 2, track);
    const fill = (inputs.Progress{ .value = fraction }).span(0).end;
    if (fill > 0) {
        try c.box(rect(r.x, r.y, r.w * fill, r.h), r.h / 2, toneColor(c, tone));
    }
}
pub fn quotaMeter(c: *UiContext, r: Rect, label: []const u8, used: u64, limit: u64, tone: Tone) !void {
    var buf: [64]u8 = undefined;
    const counts = try std.fmt.bufPrint(&buf, "{d} / {d}", .{ used, limit });
    const width = @min(r.w, num(counts.len) * 8 + 8);
    try c.label(rect(r.x, r.y, r.w - width, r.h - 8), label, 13, c.palette.text, false);
    try c.label(rect(r.right() - width, r.y, width, r.h - 8), counts, 12, toneColor(c, tone), true);
    const meter = inputs.Meter{ .value = @floatFromInt(used), .max = @floatFromInt(limit) };
    try progressBar(c, rect(r.x, r.bottom() - 5, r.w, 5), meter.fraction(), tone);
}
fn elevation(c: *UiContext, r: Rect, radius: f32, offset: f32, sigma: f32, alpha: f32) !void {
    if (r.isEmpty()) return;
    const q = c.pixels(r);
    var shadow = q;
    shadow[1] += offset * c.scale;
    const ink = theme.withAlpha(c.palette.shadow, c.palette.shadow[3] * alpha);
    try c.scene.shadow(shadow, radius * c.scale, ink, sigma * c.scale, q, false);
}
pub fn glassCard(c: *UiContext, r: Rect, o: GlassOptions) !void {
    if (r.isEmpty()) return;
    try elevation(c, r, o.radius, 5, 10, 1);
    try c.scene.backdropGlass(c.pixels(r), o.radius * c.scale, c.palette, c.scale);
    if (theme.system_high_contrast or c.palette.glass_level <= 0.005)
        try c.border(r, o.radius, @splat(0), if (theme.system_high_contrast) c.palette.border_strong else c.palette.border, 1 / c.scale);
}
pub fn sectionCard(c: *UiContext, r: Rect, opts: SectionCardOptions) !void {
    if (!c.palette.dark) try elevation(c, r, opts.radius, 2, 4, 0.55);
    try c.border(r, opts.radius, c.palette.surface_raised, c.palette.border_subtle, 1 / c.scale);
}
pub fn keycap(c: *UiContext, r: Rect, text: []const u8) !void {
    try c.border(r, 5, theme.surfaceFor(c.palette, .keycap), c.palette.border, 1 / c.scale);
    try c.labelStyled(r.inset(.symmetric(3, 0)), text, .{ .px = 11, .mono = true, .weight = .medium, .align_x = .center, .color = c.palette.text_muted });
}
pub const ModalOptions = @import("widget_overlays.zig").ModalOptions;
pub const glassModal = @import("widget_overlays.zig").glassModal;
pub const dropdown = @import("widget_overlays.zig").dropdown;
pub const DropdownIcons = @import("widget_overlays.zig").DropdownIcons;
pub const dropdownWithIcons = @import("widget_overlays.zig").dropdownWithIcons;
pub const contextMenu = @import("widget_overlays.zig").contextMenu;
pub const RichMenuItem = @import("widget_overlays.zig").RichMenuItem;
pub const RichMenuOptions = @import("widget_overlays.zig").RichMenuOptions;
pub const SubMenuResult = @import("widget_overlays.zig").SubMenuResult;
pub const richContextMenu = @import("widget_overlays.zig").richContextMenu;
pub const richContextMenuWithSub = @import("widget_overlays.zig").richContextMenuWithSub;
pub const placePopover = @import("widget_overlays.zig").placePopover;
pub const popover = @import("widget_overlays.zig").popover;
pub const popoverMounted = @import("widget_overlays.zig").popoverMounted;
pub const CornerTransition = @import("widget_overlays.zig").CornerTransition;
pub const tooltip = @import("widget_overlays.zig").tooltip;
pub const toastOverlay = @import("widget_overlays.zig").toastOverlay;
pub const Toast = @import("widget_overlays.zig").Toast;
pub const textInput = @import("widget_editor.zig").textInput;
pub const textArea = @import("widget_editor.zig").textArea;
pub const measureEditorHeight = @import("widget_editor.zig").measureContentHeight;
pub const measureEditor = @import("widget_editor.zig").measureContent;
pub const paintEditContextMenu = @import("widget_editor.zig").paintEditContextMenu;
pub const EditorOptions = @import("widget_editor.zig").Options;
pub const EditorResult = @import("widget_editor.zig").Result;
pub const InlineToken = @import("widget_editor.zig").InlineToken;
pub const MappedToken = @import("widget_editor.zig").MappedToken;
pub const TokenProjection = @import("widget_editor.zig").TokenProjection;
pub const ProjectedLayout = @import("widget_editor.zig").ProjectedLayout;
pub const layoutProjectedTokens = @import("widget_editor.zig").layoutProjectedTokens;
pub const paintProjectedTokenIcons = @import("widget_editor.zig").paintProjectedTokenIcons;
pub const projectedTokenRects = @import("widget_editor.zig").projectedTokenRects;
pub const RowView = *const fn (*UiContext, usize, Rect) anyerror!void;
pub const ListBgView = *const fn (*UiContext, Rect) anyerror!void;
pub const BeforeListPaint = *const fn (*UiContext, Rect, *core.virtual_list.VirtualList, f32) anyerror!void;
pub fn virtualListView(c: *UiContext, id: u64, r: Rect, list: *core.virtual_list.VirtualList, item_count: usize, render_row: RowView) !void {
    return virtualListViewWithBg(c, id, r, list, item_count, null, render_row);
}
pub fn virtualListViewWithBg(c: *UiContext, id: u64, r: Rect, list: *core.virtual_list.VirtualList, item_count: usize, render_bg: ?ListBgView, render_row: RowView) !void {
    return virtualListViewWithOptions(c, id, r, list, item_count, render_row, .{ .render_bg = render_bg });
}
pub const VirtualListOptions = struct {
    render_bg: ?ListBgView = null,
    /// Optional hook called after scroll/keyboard/thumb input and spring ticks,
    /// right before computing the visible window, painting rows, and painting the scrollbar.
    before_paint: ?BeforeListPaint = null,
    /// Extra rows visible behind a top translucent header, outside the scroll and input viewport.
    paint_above: f32 = 0,
    /// Extra rows visible through a floating surface, outside the scroll and input viewport.
    paint_below: f32 = 0,
    /// Extra top/bottom overscan (DIP) so outer drop shadows extending past row bounds stay seamless during scroll.
    paint_overscan: f32 = 0,
    /// Optional out-params for GPU scroll-blit: scene item index right after rows (before scrollbar) and painted rect.
    out_rows_end: ?*usize = null,
    out_row_clip: ?*usize = null,
    out_paint_rect: ?*Rect = null,
};
pub fn virtualListViewWithOptions(c: *UiContext, id: u64, r: Rect, list: *core.virtual_list.VirtualList, item_count: usize, render_row: RowView, options: VirtualListOptions) !void {
    if (list.itemCount() != item_count) try list.setItemCount(item_count);
    list.setViewportHeight(r.h);
    const layer = c.layer;
    const old_owner = layer.wheel;
    layer.wheel = id;
    defer layer.wheel = old_owner;
    const old_clip = layer.clip;
    layer.clip = old_clip.intersect(r);
    defer layer.clip = old_clip;
    try c.region(id, r, true, .default);
    const rail = rect(r.right() - 8, r.y, 8, r.h);
    const thumb_id = childId(id, std.math.maxInt(usize));
    var had_wheel = false;
    var had_trackpad = false;
    for (c.events.items) |e| {
        if (e.target == id) switch (e.input) {
            .scroll => |s| {
                list.onScroll(s.source, s.dy, c.dt);
                if (s.source == .wheel) had_wheel = true else had_trackpad = true;
            },
            .end_trackpad => |momentum| list.endTrackpad(momentum),
            .key => |k| switch (k.code) {
                .page_down => list.scrollTo(list.scroll_y + r.h),
                .page_up => list.scrollTo(list.scroll_y - r.h),
                .down => list.scrollTo(list.scroll_y + list.estimated_height),
                .up => list.scrollTo(list.scroll_y - list.estimated_height),
                .home => list.scrollTo(0),
                .end => list.scrollTo(list.maxScroll()),
                else => {},
            },
            else => {},
        };
        if (e.target == thumb_id) if (list.scrollbarGeometry(rail, 2, 28)) |bar| switch (e.input) {
            .down => |p| if (!list.beginThumbDrag(p.y, bar)) {
                list.jumpTrack(p.y, bar);
                if (list.scrollbarGeometry(rail, 2, 28)) |moved| _ = list.beginThumbDrag(p.y, moved);
            },
            .move => |p| list.dragThumb(p.y, bar),
            .up, .blur => list.endThumbDrag(),
            else => {},
        };
    }
    const list_mem = try c.memory(id);
    const prev_now = list_mem.stamp;
    list_mem.stamp = c.now;
    if (c.pressed != thumb_id) list.endThumbDrag();
    if (c.scheduler.reduce_motion) {
        // Place a wheel destination immediately and finish the scrollbar fade.
        if (list.target_y != list.scroll_y) list.scrollTo(list.target_y);
        list.endTrackpad(false);
        _ = list.tick(1);
    } else if (!c.paused()) {
        // Waking from 0-FPS idle re-anchors c.now so c.dt is ~0 on the first frame.
        // Step by half a display frame so wheel scrolling begins moving on Frame 1,
        // and advance idle scrollbar hold timers using wall-clock delta on wake.
        const wall_dt: f64 = if (prev_now > 0 and c.now > prev_now) c.now - prev_now else c.dt;
        const step_dt: f64 = if (had_wheel and list.isWheelAnimating() and c.dt < 0.001)
            0.5 / @as(f64, @floatFromInt(c.refreshRate()))
        else if (!list.isScrolling() and c.dt < 0.001 and wall_dt > c.dt)
            wall_dt
        else
            c.dt;
        _ = list.tick(step_dt);
    }
    // ProMotion VRR scroll pacing: keep full refresh cadence across wheel inertia and
    // active trackpad gestures/native momentum (preventing CADisplayLink pause/unpause
    // thrashing between trackpad samples), then drop immediately to 0 FPS on rest.
    if (list.isScrolling()) {
        const vel = @abs(list.velocity);
        const gap = @abs(list.target_y - list.scroll_y);
        const effective_speed = @max(vel, gap * 10.0);
        if (had_wheel and effective_speed >= 20) {
            c.animateVelocity(@max(effective_speed, 950.0));
        } else {
            c.animateVelocity(effective_speed);
        }
    } else if (had_trackpad or list.isTrackpadActive()) {
        const vel = @abs(list.velocity);
        c.animateVelocity(@max(vel, if (had_trackpad) @as(f64, 950.0) else 240.0));
    } else if (list.holdRemaining() > 0) {
        c.scheduleWake(list.holdRemaining());
    } else if (list.isFadingScrollbar()) {
        c.animateSubtle();
    }
    // Include the next band and its antialiasing margin without extending hit testing.
    const padding = if (options.out_row_clip != null and @import("gpu").tracks_drawables and list.isActivelyScrolling()) (draw.ScrollBlit.prefetch_px + 16) / c.scale else 0;
    if (options.before_paint) |before| try before(c, r, list, padding);
    var window = list.visibleRange(r.h, options.paint_overscan + padding);
    var paint = r;
    const old_hit_clip = layer.hit_clip;
    defer layer.hit_clip = old_hit_clip;
    if (options.paint_above > 0 and list.scroll_y > 0) {
        // Extend only the leading edge behind a translucent header without moving scroll physics or hit testing.
        const above = list.visibleRange(r.h, options.paint_above + options.paint_overscan + padding);
        if (above.first < window.first) {
            window.first = above.first;
            window.first_y = above.first_y;
        }
        paint.y -= options.paint_above;
        paint.h += options.paint_above;
        layer.hit_clip = layer.hitClip();
        layer.clip = old_clip.intersect(paint);
    }
    if (options.paint_below > 0 and list.scroll_y < list.maxScroll()) {
        // Extend only the trailing edge. Keep the first row and scroll physics anchored at r.
        window.last = @max(window.last, list.visibleRange(r.h, options.paint_below + options.paint_overscan + padding).last);
        paint.h += options.paint_below;
        layer.hit_clip = layer.hitClip();
        layer.clip = old_clip.intersect(paint);
    }
    try c.scene.pushClip(c.pixels(paint), 0);
    defer c.scene.popClip() catch unreachable;
    if (options.out_row_clip) |idx| idx.* = c.scene.active_clip;
    if (padding > 0) {
        layer.hit_clip = layer.hitClip();
        layer.clip.y -= padding;
        layer.clip.h += 2 * padding;
    }
    if (options.render_bg) |bg| try bg(c, r);
    // Snap scroll_y (not window.first_y - scroll_y) to whole device pixels while keeping
    // VirtualList.scroll_y high-precision for spring physics. Subtracting an integer-pixel
    // scroll_px preserves exact per-row subpixel phase across window.first transitions and
    // fractional scales (125%/150%), so every row translates by the exact integer dy_px used
    // by hardware scroll-blit with zero 1px rounding drift.
    const scale_f64: f64 = @max(1.0, @as(f64, c.scale));
    const scroll_px = @round(list.scroll_y * scale_f64);
    var y = window.first_y - scroll_px / scale_f64;
    for (window.first..window.last) |i| {
        const h = list.rowHeight(i);
        if (h > 0) try render_row(c, i, rect(r.x, r.y + @as(f32, @floatCast(y)), r.w, @floatCast(h)));
        y += h;
    }
    if (options.out_rows_end) |end_ptr| end_ptr.* = c.scene.items.items.len;
    if (options.out_paint_rect) |rect_ptr| rect_ptr.* = paint;
    if (c.scroll_edge_fade and list.maxScroll() > 0) {
        const fade = @min(12, r.h / 4);
        for ([_]bool{ false, true }) |bottom| {
            if (if (bottom) list.scroll_y >= list.maxScroll() else list.scroll_y <= 0) continue;
            const q = c.pixels(rect(r.x, if (bottom) paint.bottom() - fade else r.y, r.w, fade));
            const ink = theme.withAlpha(c.palette.canvas, 0.65);
            const transparent = theme.withAlpha(ink, 0);
            try c.scene.gradient(q, 0, false, .{ 0, q[1], 0, q[1] + q[3] }, &.{ .{ .at = 0, .color = if (bottom) transparent else ink }, .{ .at = 1, .color = if (bottom) ink else transparent } });
        }
    }
    if (list.scrollbarGeometry(rail, 2, 28)) |bar| {
        try c.region(thumb_id, rail, false, .grab);
        const hovering = rail.contains(c.pointer);
        const dragging = c.pressed == thumb_id;
        const vis = if (hovering or dragging) @as(f32, 1) else list.scrollbar_alpha;
        if (vis > 0) {
            const p = c.palette;
            const thumb_rgb: Color = if (p.dark) theme.hex(0xffffff) else switch (p.preset) {
                .spring_missive => theme.rgba(48, 43, 36, 1),
                .nebula => theme.rgba(34, 28, 66, 1),
                .graphite => theme.rgba(32, 32, 36, 1),
                .velvet_eclipse => theme.rgba(62, 37, 64, 1),
                .glacier_violet => theme.rgba(42, 60, 98, 1),
                .wonder_horizon => theme.rgba(68, 44, 72, 1),
                .aurora_slate => theme.rgba(28, 56, 74, 1),
            };
            const op: f32 = if (dragging) (if (p.dark) 0.52 else 0.56) else if (hovering) (if (p.dark) 0.34 else 0.38) else (if (p.dark) 0.18 else 0.20);
            const thumb = rect(bar.thumb.x + (bar.thumb.w - 4) * 0.5, bar.thumb.y, 4, bar.thumb.h);
            try c.box(thumb, 2, theme.withAlpha(thumb_rgb, vis * op));
        }
    }
}
pub fn emptyState(c: *UiContext, r: Rect, icon: IconId, title: []const u8, subtitle: []const u8, action_label: []const u8) !Interaction {
    const center = r.x + r.w / 2;
    const y = r.y + @max(0, (r.h - if (action_label.len > 0) @as(f32, 132) else 90) / 2);
    try c.icon(icon, rect(center - 16, y, 32, 32), c.palette.icon_muted);
    try c.label(rect(r.x, y + 38, r.w, 22), title, 16, c.palette.text, true);
    try c.label(rect(r.x, y + 62, r.w, 20), subtitle, 13, c.palette.text_muted, true);
    if (action_label.len == 0) return .{};
    const width = @min(r.w, 140);
    const id = std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, title), action_label);
    return button(c, id, rect(center - width / 2, y + 94, width, 32), .{ .label = action_label, .variant = .secondary });
}

test "switch drag previews the track, commits once and cancels away from the control" {
    const t = std.testing;
    const c = try UiContext.init(t.allocator, null);
    defer c.deinit();
    const area = rect(10, 10, 32, 18);
    const events = [_]ctx.Input{
        .{ .down = .{ .x = 18, .y = 19 } },
        .{ .move = .{ .x = 31, .y = 19 } },
        .{ .up = .{ .x = 36, .y = 19 } },
        .{ .down = .{ .x = 33, .y = 19 } },
        .{ .move = .{ .x = 16, .y = 19 } },
        .{ .up = .{ .x = 16, .y = 64 } },
    };
    var checked = false;
    try c.beginFrame(300, 200, 1, 0);
    _ = try switchToggle(c, 512, area, checked);
    _ = try c.finishFrame(false);
    for (events, 0..) |event, i| {
        try c.feed(event);
        try c.beginFrame(300, 200, 1, 1 + @as(f64, @floatFromInt(i)) / 60);
        const res = try switchToggle(c, 512, area, checked);
        if (i == 1) {
            const sp = c.state.get(512).?.spring.?;
            try t.expect(sp.value > 0 and sp.value < 1);
            try t.expectEqual(1, sp.target);
        }
        try t.expectEqual(i == 2, res.changed);
        checked = res.checked;
        _ = try c.finishFrame(false);
    }
    try t.expect(checked);
}

test "button pull leaves room for stretch at either clip edge and respects partial scrolling" {
    const t = std.testing;
    // A 20 px face at 1.2x grows 2 px per side. Leave another pixel for AA.
    try t.expectApproxEqAbs(@as(f32, -2), ButtonPress.limitPull(-8, 15, 20, 1.2, 10, 80), 0.001);
    try t.expectApproxEqAbs(@as(f32, 2), ButtonPress.limitPull(8, 55, 20, 1.2, 10, 80), 0.001);
    try t.expectEqual(@as(f32, -8), ButtonPress.limitPull(-8, 30, 20, 1.2, 10, 80));
    try t.expectEqual(@as(f32, -8), ButtonPress.limitPull(-8, 5, 20, 1.2, 10, 80));
}

test "button rubber-band pull translates and stretches during drag, rebounds and sleeps" {
    const t = std.testing;
    const c = try UiContext.init(t.allocator, null);
    defer c.deinit();
    const area = rect(40, 40, 60, 32);
    const id: u64 = 9001;
    try c.beginFrame(300, 200, 1, 1.0);
    _ = try button(c, id, area, .{ .label = "Go", .variant = .secondary });
    _ = try c.finishFrame(false);

    try c.feed(.{ .down = .{ .x = 70, .y = 56 } });
    try c.beginFrame(300, 200, 1, 1.016);
    _ = try button(c, id, area, .{ .label = "Go", .variant = .secondary });
    _ = try c.finishFrame(false);

    // Drag right by 40px -> rubber-band pull moves & stretches button along X, keeping hit region fixed.
    try c.feed(.{ .move = .{ .x = 110, .y = 56 } });
    for (1..10) |i| {
        try c.beginFrame(300, 200, 1, 1.016 + num(i) * 0.016);
        _ = try button(c, id, area, .{ .label = "Go", .variant = .secondary });
        _ = try c.finishFrame(false);
    }
    const pulled = c.scene.items.items[0].i;
    const pulled_center_x = pulled.transform0[0] * (area.x + area.w / 2) + pulled.transform0[2];
    try t.expect(pulled_center_x > area.x + area.w / 2 + 2.0);
    try t.expect(pulled.transform0[0] > 1.01);
    try t.expectEqual(area, c.layout.regions.items[0].rect);

    // Release -> gel rebound settles cleanly back to rest at 0 FPS.
    try c.feed(.{ .up = .{ .x = 110, .y = 56 } });
    try c.feed(.{ .move = .{ .x = 250, .y = 180 } });
    for (1..90) |i| {
        try c.beginFrame(300, 200, 1, 1.20 + num(i) * 0.016);
        _ = try button(c, id, area, .{ .label = "Go", .variant = .secondary });
        _ = try c.finishFrame(false);
    }
    try t.expectEqual(@as(u32, 0), c.animationRate());
    try t.expectEqual(@as(f32, 1), c.scene.items.items[0].i.transform0[0]);
}

test "checkbox animates fill and overhanging clear glass cap, buttonGroup activates clicked item" {
    const t = std.testing;
    const c = try UiContext.init(t.allocator, null);
    defer c.deinit();
    var checked = false;
    try c.beginFrame(360, 160, 1, 1.0);
    _ = try checkbox(c, 9101, rect(12, 12, 140, 24), checked, "Enable glass");
    _ = try buttonGroup(c, 9102, rect(12, 56, 180, 32), &.{
        .{ .label = "One", .active = true },
        .{ .label = "Two" },
    });
    _ = try c.finishFrame(false);

    // Click checkbox and second button group item.
    try c.feed(.{ .down = .{ .x = 20, .y = 24 } });
    try c.feed(.{ .up = .{ .x = 20, .y = 24 } });
    try c.beginFrame(360, 160, 1, 1.016);
    const res = try checkbox(c, 9101, rect(12, 12, 140, 24), checked, "Enable glass");
    try t.expect(res.changed and res.checked);
    checked = res.checked;
    _ = try buttonGroup(c, 9102, rect(12, 56, 180, 32), &.{
        .{ .label = "One", .active = true },
        .{ .label = "Two" },
    });
    _ = try c.finishFrame(false);

    try c.feed(.{ .down = .{ .x = 145, .y = 72 } });
    try c.feed(.{ .up = .{ .x = 145, .y = 72 } });
    try c.beginFrame(360, 160, 1, 1.032);
    const picked = try buttonGroup(c, 9102, rect(12, 56, 180, 32), &.{
        .{ .label = "One", .active = true },
        .{ .label = "Two" },
    });
    try t.expectEqual(@as(?usize, 1), picked);
    _ = try c.finishFrame(false);
}

test "selection check stays visible on the solid badge in both appearances" {
    const t = std.testing;
    const c = try UiContext.init(t.allocator, null);
    defer c.deinit();
    for ([_]bool{ false, true }) |dark| {
        c.palette = theme.palette(.spring_missive, dark);
        try c.beginFrame(200, 100, 2, if (dark) 2 else 1);
        try selectionBadge(c, rect(4, 4, 14, 14));
        const items = c.scene.items.items;
        try t.expect(items.len >= 2);
        try t.expect(theme.contrastRatio(items[0].i.color, items[1].i.color) >= 4.5);
        _ = try c.finishFrame(false);
    }
}

test "ghost buttons and iconButtons stay transparent at rest and reveal frosted liquid glass on hover or active" {
    const t = std.testing;
    const c = try UiContext.init(t.allocator, null);
    defer c.deinit();
    const ghost_r = rect(20, 20, 120, 32);
    const icon_r = rect(160, 20, 32, 32);

    // Frame 0 (rest): zero background boxes on idle ghost & inactive iconButton, content stays centered.
    try c.beginFrame(480, 160, 1, 1.0);
    _ = try button(c, 9201, ghost_r, .{ .variant = .ghost, .leading = .settings, .label = "Settings" });
    var ghost_glass: usize = 0;
    var min_x: f32 = std.math.inf(f32);
    var max_x: f32 = -std.math.inf(f32);
    for (c.scene.items.items) |it| {
        if (it.i.params[0] == 7) {
            ghost_glass += 1;
        } else if (it.i.params[0] == 2 or it.i.params[0] == 3) {
            min_x = @min(min_x, it.i.rect[0]);
            max_x = @max(max_x, it.i.rect[0] + it.i.rect[2]);
        }
    }
    try t.expectEqual(@as(usize, 0), ghost_glass);
    if (min_x < max_x) {
        const left_gap = min_x - ghost_r.x;
        const right_gap = ghost_r.right() - max_x;
        try t.expectApproxEqAbs(left_gap, right_gap, 2.5);
    }

    const start_icon = c.scene.items.items.len;
    _ = try iconButton(c, 9202, icon_r, .search, .{});
    var icon_glass: usize = 0;
    for (c.scene.items.items[start_icon..]) |it| {
        if (it.i.params[0] == 7) icon_glass += 1;
    }
    try t.expectEqual(@as(usize, 0), icon_glass);
    _ = try c.finishFrame(false);

    // Frame 1 (hovered ghost + active iconButton): both emit frosted liquid glass.
    try c.feed(.{ .move = .{ .x = 80, .y = 36 } });
    try c.beginFrame(480, 160, 1, 1.05);
    _ = try button(c, 9201, ghost_r, .{ .variant = .ghost, .leading = .settings, .label = "Settings" });
    var hov_ghost_glass: usize = 0;
    for (c.scene.items.items) |it| {
        if (it.i.params[0] == 7) hov_ghost_glass += 1;
    }
    try t.expectEqual(@as(usize, 1), hov_ghost_glass);

    const active_start = c.scene.items.items.len;
    _ = try iconButton(c, 9202, icon_r, .search, .{ .active = true });
    var active_icon_glass: usize = 0;
    for (c.scene.items.items[active_start..]) |it| {
        if (it.i.params[0] == 7) active_icon_glass += 1;
    }
    try t.expectEqual(@as(usize, 1), active_icon_glass);
    _ = try c.finishFrame(false);
}

test "buttons, iconButtons, select pills, buttonGroups, and single-line inputs share full capsule radii and 1px hairline borders" {
    const t = std.testing;
    const c = try UiContext.init(t.allocator, null);
    defer c.deinit();
    var ed = try core.editor_core.EditorCore.init(t.allocator, .{});
    defer ed.deinit();

    try t.expectEqual(@as(f32, 12), ControlMetrics.radius(24));
    try t.expectEqual(@as(f32, 14), ControlMetrics.radius(28));
    try t.expectEqual(@as(f32, 15), ControlMetrics.radius(30));
    try t.expectEqual(@as(f32, 16), ControlMetrics.radius(32));
    try t.expectEqual(@as(f32, 8), ControlMetrics.rectRadius(28));

    for ([_]f32{ 1.0, 2.0 }, 0..) |scale, si| {
        try c.beginFrame(640, 240, scale, 1.0 + num(si));
        _ = try button(c, 9301, rect(12, 12, 108, 32), .{ .variant = .primary, .label = "Save" });
        _ = try iconButton(c, 9302, rect(130, 12, 28, 28), .search, .{ .active = true });
        _ = try buttonGroup(c, 9303, rect(170, 12, 120, 32), &.{ .{ .label = "A" }, .{ .label = "B" } });
        try glass.paintSelectPill(c, rect(300, 12, 120, 30), false, false, false, false, 0, 0, .{});

        var lb_seen: usize = 0;
        for (c.scene.items.items) |it| {
            if (it.i.params[0] != 7) continue;
            lb_seen += 1;
            try t.expectApproxEqAbs(it.i.rect[3] * 0.5, it.i.radii[0], 0.01);
            try t.expectApproxEqAbs(@as(f32, 1.0), it.i.params[2], 0.01);
        }
        try t.expectEqual(@as(usize, 4), lb_seen);

        const in_start = c.scene.items.items.len;
        _ = try textInput(c, 9304, rect(12, 64, 180, 32), &ed, .{});
        var saw_input_capsule = false;
        for (c.scene.items.items[in_start..]) |it| {
            if (it.i.params[0] == 0 and @abs(it.i.rect[3] - 32 * scale) < 0.1) {
                try t.expectApproxEqAbs(16 * scale, it.i.radii[0], 0.01);
                saw_input_capsule = true;
                break;
            }
        }
        try t.expect(saw_input_capsule);

        const ta_start = c.scene.items.items.len;
        _ = try textArea(c, 9305, rect(12, 110, 180, 72), &ed, .{});
        var saw_area_rect = false;
        for (c.scene.items.items[ta_start..]) |it| {
            if (it.i.params[0] == 0 and @abs(it.i.rect[3] - 72 * scale) < 0.1) {
                try t.expectApproxEqAbs(12 * scale, it.i.radii[0], 0.01);
                saw_area_rect = true;
                break;
            }
        }
        try t.expect(saw_area_rect);
        _ = try c.finishFrame(false);
    }
}

test "modelRow effort pill stays borderless at rest and elevates to full-capsule liquid glass button when selected or active" {
    const t = std.testing;
    const c = try UiContext.init(t.allocator, null);
    defer c.deinit();

    // Unselected resting row keeps effort badge clean & borderless (no liquid button SDF).
    try c.beginFrame(480, 160, 2.0, 1.0);
    _ = try modelRow(c, 9401, rect(12, 12, 300, 40), .{
        .title = "Gemini Carbon",
        .effort = "High",
        .effort_runtime = "agy",
        .show_config_icon = true,
    });
    var rest_lb: usize = 0;
    for (c.scene.items.items) |it| {
        if (it.i.params[0] == 7) rest_lb += 1;
    }
    try t.expectEqual(@as(usize, 0), rest_lb);
    _ = try c.finishFrame(false);

    // Selected row and config-open row both emit a full-capsule Liquid Glass effort button.
    for ([_]bool{ false, true }, 0..) |cfg_open, idx| {
        try c.beginFrame(480, 160, 2.0, 2.0 + num(idx));
        const res = try modelRow(c, 9402 + idx, rect(12, 12, 300, 40), .{
            .title = "Gemini Neon",
            .effort = "XHigh",
            .effort_runtime = "agy",
            .selected = !cfg_open,
            .config_open = cfg_open,
            .show_config_icon = true,
        });
        try t.expect(!res.effort_rect.isEmpty());
        var active_lb: usize = 0;
        for (c.scene.items.items) |it| {
            if (it.i.params[0] != 7) continue;
            active_lb += 1;
            try t.expectApproxEqAbs(res.effort_rect.h * 2.0 * 0.5, it.i.radii[0], 0.05);
            try t.expectApproxEqAbs(@as(f32, 1.0), it.i.params[2], 0.01);
        }
        try t.expectEqual(@as(usize, 1), active_lb);
        _ = try c.finishFrame(false);
    }
}
