//! Immediate-mode controls. Supply stable IDs, keep business state in the view,
//! and apply returned values when changed. All rectangles and sizes are DIPs.
const std = @import("std");
const core = @import("core");
const ctx = @import("widget_context.zig");
const theme = ctx.theme;
const glass = @import("glass.zig");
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
pub const paintFloatingDockTopCatchlight = glass.paintFloatingDockTopCatchlight;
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
/// Sample once when the sheet opens. The host can also project accessibility changes while it is open.
pub fn systemReducesTransparency() bool {
    const platform = @import("platform");
    if (@hasDecl(platform, "systemReducesTransparency")) return platform.systemReducesTransparency();
    return switch (@import("builtin").os.tag) {
        .windows, .linux => @import("kit_appearance").detect().reduce_transparency,
        else => false,
    };
}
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
    return if (v.pressed) theme.mix(base, c.palette.surface_pressed, 0.6) else if (v.hovered) theme.mix(base, c.palette.surface_hover, 0.45) else base;
}
fn ring(c: *UiContext, v: Interaction, r: Rect, radius: f32) !void {
    if (v.focused and c.focus_visible) try c.border(r, radius, clear, c.palette.focus, 1.5);
}
fn square(r: Rect, size: f32) Rect {
    return rect(r.x + (r.w - size) / 2, r.y + (r.h - size) / 2, size, size);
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
    const pal = &c.palette;
    const white = theme.hex(0xffffff);
    const black = theme.hex(0x000000);
    const radius: f32 = if (p.variant == .accent_pill)
        r.h / 2
    else if (r.h <= 26)
        6
    else if (r.h >= 34)
        10
    else
        8;
    const font_px: f32 = if (r.h <= 26) 11.5 else if (r.h >= 34) 13 else if (p.variant == .primary) 12.5 else 12;
    const weight: FontWeight = switch (p.variant) {
        .primary, .danger => numericWeight(600),
        else => numericWeight(560),
    };
    const alpha_mul: f32 = if (p.disabled) 0.42 else 1.0;
    const ink_base = switch (p.variant) {
        .primary, .danger => white,
        .accent_pill => pal.accent,
        else => pal.text,
    };
    const ink = if (p.disabled) theme.withAlpha(ink_base, ink_base[3] * alpha_mul) else ink_base;
    const icon_ink_base = switch (p.variant) {
        .primary, .danger => white,
        .accent_pill => pal.accent,
        .secondary, .ghost, .subtle => if (v.hovered or v.pressed) pal.text else pal.icon_muted,
    };
    const icon_ink = if (p.disabled) theme.withAlpha(icon_ink_base, icon_ink_base[3] * alpha_mul) else icon_ink_base;

    switch (p.variant) {
        .primary => {
            var c0 = pal.send_grad[0];
            var c1 = pal.send_grad[1];
            if (!p.disabled) {
                if (v.pressed) {
                    c0 = theme.mix(c0, black, 0.08);
                    c1 = theme.mix(c1, black, 0.08);
                } else if (v.hovered) {
                    c0 = theme.mix(c0, white, 0.08);
                    c1 = theme.mix(c1, white, 0.08);
                }
                const q = c.pixels(r);
                var sh = q;
                sh[1] += 2 * c.scale;
                try c.scene.shadow(sh, radius * c.scale, theme.withAlpha(pal.send_grad[0], 0.32), 7 * c.scale, q, false);
            } else {
                c0 = theme.withAlpha(c0, alpha_mul);
                c1 = theme.withAlpha(c1, alpha_mul);
            }
            const q = c.pixels(r);
            const dx = @sin(135.0 * std.math.pi / 180.0);
            const dy = -@cos(135.0 * std.math.pi / 180.0);
            const half = (@abs(q[2] * dx) + @abs(q[3] * dy)) / 2;
            const cx = q[0] + q[2] / 2;
            const cy = q[1] + q[3] / 2;
            try c.scene.gradient(q, radius * c.scale, false, .{ cx - dx * half, cy - dy * half, cx + dx * half, cy + dy * half }, &.{
                .{ .at = 0, .color = c0 },
                .{ .at = 1, .color = c1 },
            });
            if (r.w > 4) try c.box(rect(r.x + 2, r.y + 0.5, r.w - 4, 1), 0.5, theme.withAlpha(white, 0.24 * alpha_mul));
        },
        .danger => {
            var fill = pal.danger;
            if (!p.disabled) {
                if (v.pressed) {
                    fill = theme.mix(fill, black, 0.12);
                } else if (v.hovered) {
                    fill = theme.mix(fill, white, 0.08);
                }
                const q = c.pixels(r);
                var sh = q;
                sh[1] += 2 * c.scale;
                try c.scene.shadow(sh, radius * c.scale, theme.withAlpha(pal.danger, 0.32), 6 * c.scale, q, false);
            } else {
                fill = theme.withAlpha(fill, alpha_mul);
            }
            try c.box(r, radius, fill);
        },
        .secondary => {
            const fill = if (p.disabled)
                theme.withAlpha(pal.surface, pal.surface[3] * alpha_mul)
            else if (v.pressed)
                pal.surface_pressed
            else if (v.hovered)
                pal.surface_hover
            else
                pal.surface_raised;
            const edge = if (p.disabled)
                theme.withAlpha(pal.border, pal.border[3] * alpha_mul)
            else if (v.hovered or v.pressed)
                pal.border_strong
            else
                pal.border;
            try c.border(r, radius, fill, edge, 1);
        },
        .ghost => {
            const fill = if (p.disabled)
                clear
            else if (v.pressed)
                pal.surface_pressed
            else if (v.hovered)
                glass.glassHoverBg(pal.*)
            else
                clear;
            const edge = if (!p.disabled and v.hovered) glass.glassHoverBorder(pal.*) else clear;
            if (fill[3] > 0.001 or edge[3] > 0.001) try c.border(r, radius, fill, edge, 1);
        },
        .subtle => {
            const fill = if (p.disabled)
                theme.withAlpha(pal.surface, pal.surface[3] * alpha_mul)
            else if (v.pressed)
                pal.surface_pressed
            else
                glass.glassControlBg(pal.*, v.hovered);
            const edge = if (!p.disabled and (v.hovered or v.pressed)) glass.glassHoverBorder(pal.*) else clear;
            try c.border(r, radius, fill, edge, 1);
        },
        .accent_pill => {
            const base = pal.accent_surface;
            const fill = if (p.disabled) theme.withAlpha(base, base[3] * alpha_mul) else surface(c, v, base);
            try c.border(r, radius, fill, clear, 1);
        },
    }
    try ring(c, v, r, radius);
    const size = if (r.h <= 26) @as(f32, 12) else if (r.h >= 34) @as(f32, 14.5) else 13.5;
    const icon_side = @min(size, @max(0, r.h - 6));
    const pad_x: f32 = if (r.h <= 26) 9 else 10;
    var label_rect = r.inset(.symmetric(@min(pad_x, r.w * 0.25), 0));
    const has_leading = p.leading != null or p.mark != null or p.loading;
    if (has_leading and p.trailing == null and p.label.len > 0) {
        const gap: f32 = 5.5;
        const avail_w = @max(0, label_rect.w - icon_side - gap);
        const tw = @min(avail_w, try labelWidth(c, p.label, font_px, weight));
        const start_x = label_rect.x + @max(0, (label_rect.w - (icon_side + gap + tw)) / 2);
        const slot = rect(start_x, r.y + (r.h - icon_side) / 2, icon_side, icon_side);
        if (p.loading) {
            try spinner(c, slot, ink);
        } else if (p.mark) |mark| try mark.paint(c, slot) else try c.icon(p.leading.?, slot, icon_ink);
        const text_r = rect(start_x + icon_side + gap, label_rect.y, @max(0, label_rect.right() - (start_x + icon_side + gap)), label_rect.h);
        try c.labelWeight(text_r, p.label, font_px, weight, ink, false);
        return v;
    }
    if (has_leading) {
        const slot = if (p.label.len == 0 and p.trailing == null) square(r, icon_side) else rect(label_rect.x, r.y + (r.h - icon_side) / 2, icon_side, icon_side);
        if (p.loading) {
            try spinner(c, slot, ink);
        } else if (p.mark) |mark| try mark.paint(c, slot) else try c.icon(p.leading.?, slot, icon_ink);
        label_rect.x += icon_side + 5.5;
        label_rect.w = @max(0, label_rect.w - (icon_side + 5.5));
    }
    if (p.trailing) |icon| {
        try c.icon(icon, rect(r.right() - 8 - icon_side, r.y + (r.h - icon_side) / 2, icon_side, icon_side), icon_ink);
        label_rect.w = @max(0, label_rect.w - (icon_side + 5.5));
    }
    try c.labelWeight(label_rect, p.label, font_px, weight, ink, true);
    return v;
}
pub fn iconButton(c: *UiContext, id: u64, r: Rect, icon: IconId, opts: IconButtonOptions) !Interaction {
    const v = try c.control(id, r, !opts.disabled);
    const p = c.palette;
    const radius = if (opts.pill) r.h / 2 else @min(8, r.h / 3);
    if (!opts.disabled) {
        if (opts.active) {
            try c.border(r, radius, glass.glassActivePillBg(p), theme.withAlpha(p.accent, 0.28), 1);
        } else if (v.pressed) {
            try c.border(r, radius, p.surface_pressed, glass.glassHoverBorder(p), 1);
        } else if (v.hovered) {
            try c.border(r, radius, glass.glassHoverBg(p), glass.glassHoverBorder(p), 1);
        }
    } else if (opts.active) {
        const bg = glass.glassActivePillBg(p);
        try c.border(r, radius, theme.withAlpha(bg, bg[3] * 0.42), theme.withAlpha(p.accent, 0.14), 1);
    }
    try ring(c, v, r, radius);
    const icon_side = opts.icon_size orelse std.math.clamp(@min(r.w, r.h) * 0.50, 12, 15);
    const icon_ink = if (opts.disabled)
        theme.withAlpha(p.icon_muted, p.icon_muted[3] * 0.42)
    else if (opts.icon_color) |col|
        col
    else if (opts.active)
        p.accent
    else if (v.hovered or v.pressed)
        p.text
    else
        p.icon_muted;
    try c.icon(icon, square(r, icon_side), icon_ink);
    if (v.hovered and opts.tooltip.len > 0) {
        const elapsed = c.now - c.hover_since;
        if (elapsed >= 0.5) try tooltip(c, r, opts.tooltip) else c.scheduleWake(0.5 - elapsed);
    }
    return v;
}
pub fn selectionBadge(c: *UiContext, r: Rect) !void {
    try c.box(r, r.h / 2, c.palette.accent_fill);
    try c.icon(.check, r.inset(.all(@max(1, r.h * 0.13))), c.palette.accent_fg);
}
pub fn selectableCard(c: *UiContext, id: u64, r: Rect, o: CardOptions) !Interaction {
    const v = try c.control(id, r, !o.disabled);
    if (v.clicked and !o.selected) c.requestFrame();
    const p = &c.palette;
    const fill = if (o.selected) p.accent_surface else p.surface;
    try c.border(r, 12, surface(c, v, fill), if (o.selected) p.accent else if (v.hovered) p.border_strong else p.border_subtle, if (o.selected) 1.5 else 1);
    try ring(c, v, r, 12);
    var content = r.inset(.symmetric(13, 5));
    if (o.selected) {
        try selectionBadge(c, rect(content.right() - 18, content.y + (content.h - 18) / 2, 18, 18));
        content.w -= 25;
    }
    if (o.runtime != null or o.icon != null) {
        const mark = rect(content.x, content.y + (content.h - 22) / 2, 22, 22);
        if (o.runtime) |runtime| try c.agentTile(runtime, mark, o.selected) else try c.icon(o.icon.?, mark, if (o.selected) p.accent else p.icon_muted);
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
        const pad_x: f32 = if (effort_interactive) 13 else 6;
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
        try c.border(r, row_rad, theme.withAlpha(p.accent_surface, 0.55), theme.withAlpha(p.accent, 0.35), 1);
    } else if (row.pressed) {
        try c.border(r, row_rad, p.surface_pressed, p.border_subtle, 1);
    } else if (!opts.external_hover_bg and result.hovered) {
        const hover_fill = if (p.dark) theme.rgba(255, 255, 255, 0.068) else theme.withAlpha(theme.mix(p.surface_raised, p.surface_hover, 0.26), 0.90);
        try c.border(r, row_rad, hover_fill, p.border_subtle, 1);
    }
    if (c.focus_visible) try ring(c, row, r, row_rad);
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
        if (star.hovered or star.pressed) try c.box(star_rect, 6, if (star.pressed) p.surface_pressed else p.surface_hover);
        try c.icon(if (opts.favorited) .star_filled else .star, square(star_rect, @min(11.5, star_rect.h)), if (opts.favorited) p.warning else p.icon_muted);
        if (c.focus_visible) try ring(c, star, star_rect, 6);
    }
    if (!pill.isEmpty()) {
        // Resting rows keep effort label clean & borderless; selected/hovered/config-open rows elevate into a crisp pill (Go parity).
        if (effort_interactive) {
            if (opts.config_open) {
                try c.border(pill, 6.5, p.accent_surface, theme.withAlpha(p.accent, 0.55), 1);
            } else if (effort.hovered or effort.pressed) {
                try c.border(pill, 6.5, if (effort.pressed) p.surface_pressed else p.surface_raised, p.border, 1);
            } else if (result.hovered or opts.selected) {
                try c.border(pill, 6.5, theme.withAlpha(p.surface, if (p.dark) 0.72 else 0.75), p.border_subtle, 1);
            }
        }
        var label = pill.inset(if (effort_interactive) .{ .left = 6, .right = 7 } else .{ .left = 3, .right = 3 });
        if (has_effort_icon) {
            const side = @min(12, @min(label.w, label.h));
            const mark = rect(label.x, label.y + (label.h - side) / 2, side, side);
            if (opts.effort_runtime) |runtime| try c.runtimeBrand(runtime, mark, null) else try c.icons.drawBrand(c.scene, opts.effort_icon.?, mark, null, p, c.scale);
            label = label.inset(.{ .left = side + 4 });
        }
        if (show_sliders and label.w >= 10.4) {
            const s_rect = rect(label.right() - 10.5, label.y + (label.h - 10.5) / 2, 10.5, 10.5);
            try c.icon(.sliders_horizontal, s_rect, if (opts.config_open or effort.hovered) p.accent else p.text_subtle);
            label.w = @max(0, label.w - 14.5);
        }
        if (opts.effort.len > 0) {
            const effort_ink = if (opts.config_open or effort.hovered or opts.selected or result.hovered) p.text else p.text_subtle;
            try c.labelWeight(label, opts.effort, 11.5, .medium, effort_ink, false);
        }
        if (effort_interactive and c.focus_visible) try ring(c, effort, pill, 6.5);
    }
    return result;
}
pub fn switchToggle(c: *UiContext, id: u64, r: Rect, checked: bool) !ToggleResult {
    const v = try c.control(id, r, true);
    const next = checked != v.clicked;
    const t = try c.springWith(id, 0.20, 0.12, 0.0005, if (next) 1 else 0);
    const pos = std.math.clamp(t, 0, 1);
    const p = c.palette;
    const track = rect(r.x + (r.w - 32) / 2, r.y + (r.h - 18) / 2, 32, 18);
    const trk = glass.choiceTrackColors(p);
    const base_border = if (v.hovered) p.border_strong else trk.rim;
    try c.box(track, 9, trk.bg);
    const q = c.pixels(track);
    if (pos > 0) try c.scene.gradient(q, 9 * c.scale, false, .{ q[0], q[1], q[0] + q[2], q[1] }, &.{
        .{ .at = 0, .color = theme.withAlpha(p.send_grad[0], pos) },
        .{ .at = 1, .color = theme.withAlpha(p.send_grad[1], pos) },
    });
    try c.border(track, 9, clear, theme.mix(base_border, theme.withAlpha(p.accent, 0.55), pos), 1);
    const knob = rect(track.x + 3 + 14 * pos, track.y + 3, 12, 12);
    const kq = c.pixels(knob);
    try c.scene.shadow(.{ kq[0], kq[1] + c.scale, kq[2], kq[3] }, 6 * c.scale, theme.rgba(0, 0, 0, 0.28), 1.5 * c.scale, kq, false);
    try c.box(knob, 6, theme.hex(0xffffff));
    try ring(c, v, track, 9);
    return .{ .changed = v.clicked, .checked = next };
}
pub fn checkbox(c: *UiContext, id: u64, r: Rect, checked: bool, label: []const u8) !ToggleResult {
    const v = try c.control(id, r, true);
    const next = checked != v.clicked;
    const d = @min(15, @min(r.w, r.h));
    const tile = rect(r.x, r.y + (r.h - d) / 2, d, d);
    if (next) {
        const q = c.pixels(tile);
        const dx = @sin(135.0 * std.math.pi / 180.0);
        const dy = -@cos(135.0 * std.math.pi / 180.0);
        const half = (@abs(q[2] * dx) + @abs(q[3] * dy)) / 2;
        const cx = q[0] + q[2] / 2;
        const cy = q[1] + q[3] / 2;
        try c.scene.gradient(q, 4 * c.scale, false, .{ cx - dx * half, cy - dy * half, cx + dx * half, cy + dy * half }, &.{
            .{ .at = 0, .color = c.palette.send_grad[0] },
            .{ .at = 1, .color = c.palette.send_grad[1] },
        });
        try c.icon(.check, square(tile, @min(10, d - 2)), theme.hex(0xffffff));
    } else {
        try c.border(tile, 4, if (v.hovered) glass.glassHoverBg(c.palette) else clear, c.palette.border_strong, 1.5);
    }
    try ring(c, v, tile, 4);
    try c.label(rect(tile.right() + 7, r.y, @max(0, r.w - d - 7), r.h), label, 12, c.palette.text, false);
    return .{ .changed = v.clicked, .checked = next };
}
pub fn slider(c: *UiContext, id: u64, r: Rect, value: f32, o: SliderOptions) !SliderResult {
    const v = try c.control(id, r, true);
    const label_w: f32 = if (o.show_value) @min(42, r.w * 0.32) else 0;
    const width = @max(1, r.w - label_w - 18);
    const start = r.x + 8;
    var next = std.math.clamp(value, 0, 1);
    for (c.events.items) |e| if (e.target == id) {
        switch (e.input) {
            .down, .up => |p| next = std.math.clamp((p.x - start) / width, 0, 1),
            .move => |p| if (v.pressed) {
                next = std.math.clamp((p.x - start) / width, 0, 1);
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
    const trk = glass.choiceTrackColors(c.palette);
    try c.box(rect(start, y - 2, width, 4), 2, trk.bg);
    try c.box(rect(start, y - 2, width * next, 4), 2, c.palette.accent_fill);
    const thumb_d: f32 = if (v.pressed) 15.6 else if (v.hovered) 14.8 else 14.0;
    const thumb = rect(start + next * width - thumb_d / 2, y - thumb_d / 2, thumb_d, thumb_d);
    const tq = c.pixels(thumb);
    try c.scene.shadow(.{ tq[0], tq[1] + 1.5 * c.scale, tq[2], tq[3] }, (thumb_d / 2) * c.scale, theme.rgba(0, 0, 0, if (c.palette.dark) 0.42 else 0.22), 3 * c.scale, tq, false);
    try c.border(thumb, thumb_d / 2, theme.hex(0xffffff), if (v.hovered or v.pressed) c.palette.accent else c.palette.border, 1);
    try ring(c, v, thumb, thumb_d / 2);
    if (o.show_value) {
        var buf: [12]u8 = undefined;
        try badge(c, rect(r.right() - label_w, y - 10, label_w, 20), try std.fmt.bufPrint(&buf, "{d}%", .{@as(u32, @intFromFloat(@round(100 * next)))}), .accent);
    }
    return .{ .changed = next != value, .value = next };
}
fn segment(r: Rect, i: f32, count: usize, vertical: bool) Rect {
    if (vertical) {
        const h = r.h / num(count);
        return rect(r.x, r.y + h * i, r.w, h);
    }
    const w = r.w / num(count);
    return rect(r.x + w * i, r.y, w, r.h);
}
fn selection(c: *UiContext, id: u64, tiles: []const Rect, active: usize, vertical: bool) !IndexResult {
    const count = tiles.len;
    var next = @min(active, count - 1);
    for (tiles, 0..) |tile, i| {
        const key = childId(id, i);
        const v = try c.control(key, tile, true);
        if (v.clicked) next = i;
        for (c.events.items) |e| if (e.target == key and e.input == .key) {
            const code = e.input.key.code;
            if (code == (if (vertical) Key.down else Key.right)) next = (i + 1) % count else if (code == (if (vertical) Key.up else Key.left)) next = (i + count - 1) % count else continue;
            _ = c.layout.setFocus(childId(id, next));
        };
    }
    return .{ .index = next, .changed = next != active };
}
fn labelWidth(c: *UiContext, text: []const u8, px: f32, weight: FontWeight) !f32 {
    if (text.len == 0) return 0;
    const m = try c.text.measure(text, .{ .px = px * c.scale, .weight = weight }, 0);
    return m.width / c.scale;
}
fn itemSurface(c: *UiContext, id: u64, r: Rect, selected: bool) !void {
    if (c.pressed == id) {
        try c.box(r, r.h / 2, c.palette.surface_pressed);
    } else if (c.hovered == id and !selected) {
        try c.box(r, r.h / 2, glass.glassHoverBg(c.palette));
    }
    if (c.layout.focused == id and c.focus_visible) try c.border(r, r.h / 2, clear, c.palette.focus, 1);
}
pub fn segmentedControl(c: *UiContext, id: u64, r: Rect, labels: []const []const u8, active: usize) !IndexResult {
    if (labels.len == 0) return .{ .index = active, .changed = false };
    const track_h: f32 = if (r.h < 30.5) r.h else 31;
    const inset_pad: f32 = if (track_h < 28) 2.0 else 2.5;
    const track = rect(r.x, r.y + (r.h - track_h) / 2, r.w, track_h);
    const inner = track.inset(.all(inset_pad));
    const gap: f32 = if (labels.len > 1) 2 else 0;
    const total_gap = gap * num(labels.len - 1);
    const avail_w = @max(1, inner.w - total_gap);
    const pad_x: f32 = 10;
    const tiles = try c.temp().alloc(Rect, labels.len);
    const label_ws = try c.temp().alloc(f32, labels.len);
    var natural: f32 = 0;
    for (labels, tiles, label_ws) |label, *tile, *lw| {
        tile.* = inner;
        lw.* = try labelWidth(c, label, 12, numericWeight(540));
        tile.w = 2 * pad_x + lw.*;
        natural += tile.w;
    }
    const extra = @max(0, avail_w - natural) / num(labels.len);
    const shrink = @min(1, avail_w / @max(1, natural));
    var x = inner.x;
    for (tiles) |*tile| {
        tile.x = x;
        tile.w = tile.w * shrink + extra;
        x = tile.right() + gap;
    }
    const result = try selection(c, id, tiles, active, false);
    const sel = tiles[result.index];
    var pill = try c.elasticPillFor(id, result.index, rect(sel.x - inner.x, sel.y - inner.y, sel.w, sel.h), true, 0.15, c.focus_visible);
    pill.x += inner.x;
    pill.y += inner.y;
    const trk = glass.choiceTrackColors(c.palette);
    try c.border(track, track.h / 2, trk.bg, trk.rim, 1);
    try glass.paintLiquidActivePill(c, pill, inner.h / 2, 1);
    for (labels, tiles, label_ws, 0..) |label, tile, lw, i| {
        const key = childId(id, i);
        const selected = i == result.index;
        const hovered = c.hovered == key;
        if (!selected and hovered) {
            try c.box(tile, tile.h / 2, glass.glassHoverBg(c.palette));
        }
        try ring(c, .{ .focused = c.layout.focused == key }, tile, tile.h / 2);
        const eff_pad = @min(pad_x, @max(@as(f32, 3), (tile.w - lw) * 0.5));
        try c.labelWeight(tile.inset(.symmetric(eff_pad, 0)), label, 12, numericWeight(540), if (selected or hovered) c.palette.text else c.palette.text_muted, true);
    }
    return result;
}
pub fn tabs(c: *UiContext, id: u64, r: Rect, items: []const Tab, active: usize, orientation: Orientation) !IndexResult {
    if (items.len == 0) return .{ .index = active, .changed = false };
    const vertical = orientation == .vertical;
    const track_rad = if (vertical) @as(f32, 12) else r.h / 2;
    const trk = glass.choiceTrackColors(c.palette);
    try c.border(r, track_rad, trk.bg, trk.rim, 1);
    const inner = r.inset(.all(2.5));
    const tiles = try c.temp().alloc(Rect, items.len);
    for (tiles, 0..) |*tile, i| tile.* = segment(inner, num(i), items.len, vertical);
    const result = try selection(c, id, tiles, active, vertical);
    const sel_tile = tiles[result.index];
    var pill = try c.elasticPillFor(id, result.index, rect(sel_tile.x - inner.x, sel_tile.y - inner.y, sel_tile.w, sel_tile.h), !vertical, 0.15, c.focus_visible);
    pill.x += inner.x;
    pill.y += inner.y;
    try glass.paintLiquidActivePill(c, pill, if (vertical) 9 else inner.h / 2, 1);
    for (items, tiles, 0..) |item, tile, i| {
        const key = childId(id, i);
        const selected = i == result.index;
        const hovered = c.hovered == key;
        try itemSurface(c, key, tile, selected);
        const ink = if (selected or hovered) c.palette.text else c.palette.text_muted;
        const icon_ink = if (selected) c.palette.text else c.palette.icon_muted;
        var content = tile.inset(.symmetric(8, 0));
        if (item.icon) |icon| {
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
    }
    return result;
}
pub fn badge(c: *UiContext, r: Rect, s: []const u8, tone: Tone) !void {
    const ink = toneColor(c, tone);
    try c.box(r, r.h / 2, theme.mix(c.palette.surface, ink, 0.15));
    try c.label(r.inset(.symmetric(3, 0)), s, 11, ink, true);
}
pub fn divider(c: *UiContext, r: Rect, vertical: bool) !void {
    try c.box(if (vertical) rect(r.x + r.w / 2, r.y, 1 / c.scale, r.h) else rect(r.x, r.y + r.h / 2, r.w, 1 / c.scale), 0, c.palette.border);
}
pub fn progressBar(c: *UiContext, r: Rect, fraction: f32, tone: Tone) !void {
    const track = theme.withAlpha(c.palette.text_subtle, if (c.palette.dark) 0.24 else 0.22);
    try c.box(r, r.h / 2, track);
    const fill = std.math.clamp(fraction, 0, 1);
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
    try progressBar(c, rect(r.x, r.bottom() - 5, r.w, 5), if (limit > 0) num(used) / num(limit) else 0, tone);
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
    const rim = theme.rgba(255, 255, 255, if (c.palette.dark) 0.18 else 0.82);
    try c.border(r, o.radius, clear, rim, 1 / c.scale);
}
pub fn sectionCard(c: *UiContext, r: Rect, opts: SectionCardOptions) !void {
    if (!c.palette.dark) try elevation(c, r, opts.radius, 2, 4, 0.55);
    try c.border(r, opts.radius, c.palette.surface_raised, c.palette.border_subtle, 1 / c.scale);
}
pub fn keycap(c: *UiContext, r: Rect, text: []const u8) !void {
    try c.border(r, 5, c.palette.surface_raised, c.palette.border, 1 / c.scale);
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
pub const richContextMenu = @import("widget_overlays.zig").richContextMenu;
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
pub fn virtualListView(c: *UiContext, id: u64, r: Rect, list: *core.virtual_list.VirtualList, item_count: usize, render_row: RowView) !void {
    return virtualListViewWithBg(c, id, r, list, item_count, null, render_row);
}
pub fn virtualListViewWithBg(c: *UiContext, id: u64, r: Rect, list: *core.virtual_list.VirtualList, item_count: usize, render_bg: ?ListBgView, render_row: RowView) !void {
    return virtualListViewWithOptions(c, id, r, list, item_count, render_row, .{ .render_bg = render_bg });
}
pub const VirtualListOptions = struct {
    render_bg: ?ListBgView = null,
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
