//! Atmospheric backdrops and liquid glass, in logical DIPs.
const std = @import("std");
const ui = @import("widget_context.zig");
const draw = @import("scene.zig");
const theme = ui.theme;
const C = ui.UiContext;
const Rect = ui.Rect;
const Color = ui.Color;
const Palette = theme.Palette;
const hex = theme.hex;
const alpha = theme.withAlpha;
const clear: Color = @splat(0);
const white = hex(0xffffff);

fn ink(rgb: u24, opacity: f32) Color {
    return alpha(hex(rgb), opacity);
}
fn fade(color: Color, opacity: f32) Color {
    return alpha(color, color[3] * opacity);
}
fn stop(at: f32, color: Color) draw.Stop {
    return .{ .at = at, .color = color };
}

fn linear(c: *C, r: Rect, radius: f32, degrees: f32, stops: []const draw.Stop) !void {
    const dx = @sin(degrees * std.math.pi / 180);
    const dy = -@cos(degrees * std.math.pi / 180);
    const q = c.pixels(r);
    const half = (@abs(q[2] * dx) + @abs(q[3] * dy)) / 2;
    const x = q[0] + q[2] / 2;
    const y = q[1] + q[3] / 2;
    try c.scene.gradient(q, radius * c.scale, false, .{ x - dx * half, y - dy * half, x + dx * half, y + dy * half }, stops);
}

const Surface = struct {
    c: *C,
    r: Rect,
    radius: f32,
    fn wash(s: Surface, x: f32, y: f32, width: f32, minimum: f32, stops: []const draw.Stop) !void {
        const scale = s.c.scale;
        try s.c.scene.gradient(s.c.pixels(s.r), s.radius * scale, true, .{ (s.r.x + x * s.r.w) * scale, (s.r.y + y * s.r.h) * scale, @max(s.r.w * width, minimum) * scale, 0 }, stops);
    }
    fn glow(s: Surface, x: f32, y: f32, width: f32, minimum: f32, color: Color, end: f32) !void {
        try s.wash(x, y, width, minimum, &.{ stop(0, color), stop(end, alpha(color, 0)) });
    }
    fn base(s: Surface, comptime degrees: f32, start: u24, end: u24) !void {
        try linear(s.c, s.r, s.radius, degrees, &.{ stop(0, hex(start)), stop(1, hex(end)) });
    }
};

/// Atmospheric radial washes & FireFly 32px warm plaid grid painted over either base canvas or blurred wallpaper.
pub fn paintBackdropAtmosphere(c: *C, r: Rect, radius: f32, over_wallpaper: bool) !void {
    if (r.isEmpty()) return;
    const s = Surface{ .c = c, .r = r, .radius = radius };
    const dark = c.palette.dark;
    const boost: f32 = if (over_wallpaper) 1.25 else 1.0;
    switch (c.palette.preset) {
        .spring_missive => if (dark) {
            try s.glow(0.08, 0.02, 0.48, 420, ink(0x248f83, 0.14 * boost), 0.70);
            try s.wash(0.58, 1.02, 0.56, 480, &.{ stop(0, ink(0x6674d4, 0.15 * boost)), stop(0.44, ink(0xd17d96, 0.08 * boost)), stop(0.76, ink(0x6674d4, 0)) });
            try s.glow(0.92, 0.06, 0.34, 320, ink(0xcbb27d, 0.075 * boost), 0.68);
        } else {
            try s.glow(0.10, 0.02, 0.50, 460, ink(0x52dec9, 0.15 * boost), 0.76);
            try s.glow(0.84, 0.06, 0.40, 380, ink(0xe5c787, 0.11 * boost), 0.72);
            try s.wash(0.90, 0.96, 0.56, 520, &.{ stop(0, ink(0x7484ec, 0.14 * boost)), stop(0.44, ink(0xe78fa8, 0.095 * boost)), stop(0.78, ink(0x7484ec, 0)) });
            if (radius == 0) {
                const line = ink(0xb8904c, 0.038);
                var x: f32 = 32;
                while (x < r.w) : (x += 32) try c.box(ui.rect(r.x + x, r.y, @min(1, r.w - x), r.h), 0, line);
                var y: f32 = 32;
                while (y < r.h) : (y += 32) try c.box(ui.rect(r.x, r.y + y, r.w, @min(1, r.h - y)), 0, line);
            }
        },
        .nebula => {
            try s.glow(0.08, 0, 0.48, 420, if (dark) ink(0x6d28d9, 0.33) else ink(0xc4b5fd, 0.45), 0.62);
            try s.glow(1, 1, 0.52, 460, if (dark) ink(0x0891b2, 0.33) else ink(0xa5f3fc, 0.45), 0.62);
            try s.glow(0.62, 0.30, 0.36, 340, if (dark) ink(0xdb2777, 0.20) else ink(0xfbcfe8, 0.35), 0.65);
        },
        .graphite => if (dark) {
            try s.glow(0.10, 0.03, 0.52, 440, alpha(white, 0.055), 0.72);
            try s.glow(0.90, 0.92, 0.48, 400, ink(0xb0c2d2, 0.038), 0.72);
        } else {
            try s.glow(0.10, 0.03, 0.56, 480, alpha(white, 0.52), 0.74);
            try s.glow(0.88, 0.90, 0.50, 420, ink(0xe8eef5, 0.36), 0.72);
        },
        .velvet_eclipse => if (dark) {
            try s.glow(0.06, 0.94, 0.58, 480, ink(0xcfa06a, 0.34 * boost), 0.72);
            try s.wash(0.46, 0.98, 0.62, 520, &.{ stop(0, ink(0x9a2e4b, 0.40 * boost)), stop(0.50, ink(0x6e2342, 0.20 * boost)), stop(0.82, ink(0x9a2e4b, 0)) });
            try s.glow(0.94, 0.80, 0.52, 440, ink(0x3e254d, 0.42 * boost), 0.74);
        } else {
            try s.glow(0.08, 0.92, 0.56, 460, ink(0xe7c196, 0.42 * boost), 0.72);
            try s.glow(0.50, 0.96, 0.58, 480, ink(0xdca0b2, 0.34 * boost), 0.72);
            try s.glow(0.92, 0.78, 0.48, 400, ink(0xc5b0d4, 0.32 * boost), 0.72);
        },
        .glacier_violet => if (dark) {
            try s.glow(0.04, 0.95, 0.56, 480, ink(0xdde4f4, 0.28 * boost), 0.70);
            try s.wash(0.46, 0.90, 0.62, 520, &.{ stop(0, ink(0x7c6eb8, 0.36 * boost)), stop(0.48, ink(0x524c8c, 0.18 * boost)), stop(0.82, ink(0x7c6eb8, 0)) });
            try s.glow(0.94, 0.82, 0.54, 460, ink(0x2a436e, 0.44 * boost), 0.74);
        } else {
            try s.glow(0.06, 0.94, 0.54, 460, alpha(white, 0.65 * boost), 0.70);
            try s.glow(0.48, 0.90, 0.58, 480, ink(0xc0b6ea, 0.38 * boost), 0.72);
            try s.glow(0.94, 0.82, 0.50, 420, ink(0x9fb8df, 0.36 * boost), 0.72);
        },
        .wonder_horizon => if (dark) {
            try s.glow(0.04, 0.92, 0.56, 480, ink(0xd7b7a6, 0.32 * boost), 0.72);
            try s.wash(0.46, 0.96, 0.64, 540, &.{ stop(0, ink(0xc64a9e, 0.38 * boost)), stop(0.48, ink(0x883572, 0.18 * boost)), stop(0.82, ink(0xc64a9e, 0)) });
            try s.glow(0.94, 0.80, 0.54, 460, ink(0x4f6a7e, 0.38 * boost), 0.74);
        } else {
            try s.glow(0.06, 0.90, 0.54, 460, ink(0xeed0c1, 0.44 * boost), 0.72);
            try s.glow(0.48, 0.96, 0.58, 480, ink(0xe4a2cf, 0.36 * boost), 0.72);
            try s.glow(0.94, 0.82, 0.50, 420, ink(0xb1c7d7, 0.36 * boost), 0.72);
        },
        .aurora_slate => if (dark) {
            try s.glow(0.04, 0.95, 0.56, 480, ink(0xbbe9f4, 0.30 * boost), 0.70);
            try s.wash(0.46, 0.92, 0.62, 520, &.{ stop(0, ink(0x2b8b84, 0.38 * boost)), stop(0.48, ink(0x1e5c62, 0.19 * boost)), stop(0.82, ink(0x2b8b84, 0)) });
            try s.glow(0.94, 0.78, 0.54, 460, ink(0x243d78, 0.44 * boost), 0.74);
        } else {
            try s.glow(0.06, 0.94, 0.56, 460, ink(0xbbe9f4, 0.48 * boost), 0.72);
            try s.glow(0.48, 0.90, 0.56, 460, ink(0x8cd3ce, 0.34 * boost), 0.72);
            try s.glow(0.94, 0.80, 0.50, 420, ink(0x9ab4de, 0.34 * boost), 0.72);
        },
    }
}

pub fn paintThemeBackdrop(c: *C, r: Rect, radius: f32) !void {
    if (r.isEmpty()) return;
    const s = Surface{ .c = c, .r = r, .radius = radius };
    const dark = c.palette.dark;
    switch (c.palette.preset) {
        .spring_missive => try s.base(145, if (dark) 0x111525 else 0xf5f3ec, if (dark) 0x171e35 else 0xefece4),
        .nebula => try s.base(135, if (dark) 0x120e2a else 0xf7f4ff, if (dark) 0x0b1528 else 0xeef5fb),
        .graphite => try s.base(138, if (dark) 0x16181d else 0xe9ecf0, if (dark) 0x0d0f13 else 0xdfe3ea),
        .velvet_eclipse => try s.base(175, if (dark) 0x0a070a else 0xfbf6f3, if (dark) 0x1a0e1a else 0xf1e6eb),
        .glacier_violet => try s.base(175, if (dark) 0x080912 else 0xf4f6fc, if (dark) 0x12192e else 0xe7edf8),
        .wonder_horizon => try s.base(175, if (dark) 0x0d0614 else 0xfbf4f7, if (dark) 0x1c1026 else 0xedf1f7),
        .aurora_slate => try s.base(175, if (dark) 0x060b10 else 0xf2f8fa, if (dark) 0x0e1c29 else 0xe7eff8),
    }
    try paintBackdropAtmosphere(c, r, radius, false);
}

/// Scale a glass sheen/specular color by the user's glass_level [0, 1], matching Go `scaleGlassSheen`.
pub fn scaleGlassSheen(col: Color, glass_level: f32) Color {
    const level = std.math.clamp(glass_level, 0, 1);
    if (level <= 0.005 or col[3] <= 0.001) return clear;
    const mult = if (level <= 0.60) level / 0.60 else 1 + 0.18 * (level - 0.60) / 0.40;
    return alpha(col, std.math.clamp(col[3] * mult, 0, 1));
}

/// Shared base fill surface for translucent Settings/Glass controls & cards (Go `settingsSurfaceBase`).
pub fn glassSurfaceBase(p: Palette) Color {
    if (p.dark) return if (p.surface[3] >= 0.78) p.surface else theme.mix(p.panel_opaque, white, 0.06);
    return if (p.surface_raised[3] >= 0.78) p.surface_raised else white;
}

/// Unified glass tint fill (Go `settingsGlassTint`).
pub fn glassTintColor(p: Palette, light_alpha: f32, dark_alpha: f32) Color {
    const base_a = if (p.dark) dark_alpha else light_alpha;
    return alpha(glassSurfaceBase(p), @max(0.75 * base_a, theme.glassTint(base_a, p.glass_level)));
}

/// Tier-2 optical silk card fill shared across Settings cards (frosted translucent glass).
pub fn glassCardFill(p: Palette) Color {
    return glassTintColor(p, 0.46, 0.38);
}

/// Crystalline glass hairline rim matching the Liquid Glass sheet (Go `settingsGlassCardBorder`).
pub fn glassCardBorder(p: Palette) Color {
    if (p.glass_level <= 0.005) return p.border;
    if (p.dark) return theme.mix(p.border, alpha(white, 0.24), 0.34);
    return theme.mix(p.border, alpha(white, 0.78), 0.38);
}

/// Soft elevation shadow for frosted glass cards (Go `settingsGlassCardShadow`).
pub fn glassCardShadow(p: Palette) Color {
    return if (p.dark) ink(0, 0.26) else ink(0x121c2a, 0.045);
}

/// Translucent control fill for fields, triggers, and glass buttons (Go `settingsGlassControlBg`).
pub fn glassControlBg(p: Palette, hovered: bool) Color {
    return if (hovered) glassTintColor(p, 0.84, 0.64) else glassTintColor(p, 0.64, 0.48);
}

/// Rows, pills and menu items share the same neutral interaction colors.
pub fn glassHoverBg(p: Palette) Color {
    return p.surface_hover;
}

/// Specular hover rim paired with `glassHoverBg` (Go `settingsGlassHoverBorder`).
pub fn glassHoverBorder(p: Palette) Color {
    return if (theme.system_high_contrast) p.selection_edge else fade(p.selection_edge, 0.6);
}

/// Recessed track fill for glass controls (Go `settingsGlassTrackBg`).
pub fn glassTrackBg(p: Palette) Color {
    return glassTintColor(p, 0.34, 0.30);
}

/// Active/selected translucent pill fill (Go `settingsGlassActivePillBg`).
pub fn glassActivePillBg(p: Palette) Color {
    if (p.glass_level <= 0.005 or theme.system_high_contrast)
        return resolveButtonStyle(p, .accent_subtle, 0, 0).top;
    return p.surface_selected;
}

/// Hover/focus highlight colors for Liquid Glass dropdown and context menus (Go `liquidMenuHighlightColors`).
pub fn liquidMenuHighlightColors(p: Palette) struct { bg: Color, border: Color } {
    return .{
        .bg = glassHoverBg(p),
        .border = glassHoverBorder(p),
    };
}

/// Paint a frosted glass row highlight blending between hover and selected states (Go `paintGlassRowHighlight`).
pub fn paintGlassRowHighlight(c: *C, r: Rect, radius: f32, selected_mix: f32, alpha_val: f32) !void {
    const op = std.math.clamp(alpha_val, 0, 1);
    if (r.w <= 0.5 or r.h <= 0.5 or op <= 0.01) return;
    const p = c.palette;
    const rad = @min(radius, @min(r.w, r.h) * 0.5);
    const sm = std.math.clamp(selected_mix, 0, 1);
    const bg = theme.mixSurface(glassHoverBg(p), glassActivePillBg(p), sm);
    const bd = theme.mix(glassHoverBorder(p), p.selection_edge, sm);
    if (sm <= 0.005 and !theme.system_high_contrast) return c.box(r, rad, fade(bg, op));
    try c.border(r, rad, fade(bg, op), fade(bd, op), 1 / c.scale);
}

/// Paint the active row highlight for Liquid Glass dropdown and context menus.
/// Matches `GlassMenu` (`data-[highlighted]:bg-current/10`): a borderless soft
/// neutral translucent pill (or gentle danger tint on destructive rows) with zero
/// outer box outline or drop shadow.
pub fn paintLiquidMenuHighlight(c: *C, r: Rect, radius: f32, danger_mix: f32, alpha_val: f32) !void {
    const op = std.math.clamp(alpha_val, 0, 1);
    if (r.w <= 0.5 or r.h <= 0.5 or op <= 0.01) return;
    const p = c.palette;
    const rad = @min(radius, @min(r.w, r.h) * 0.5);
    const dm = std.math.clamp(danger_mix, 0, 1);
    if (theme.system_high_contrast) {
        const bg = theme.mixSurface(p.surface_hover, p.danger_surface, dm);
        const bd = theme.mix(p.border_strong, p.danger, dm);
        return c.border(r, rad, fade(bg, op), fade(bd, op), 1);
    }
    const danger_fill = alpha(p.danger, if (p.dark) 0.18 else 0.105);
    const bg = theme.mixSurface(p.surface_hover, danger_fill, dm);
    try c.box(r, rad, fade(bg, op));
}

pub fn paintGlassOpticalSheen(c: *C, r: Rect, radius: f32, sheen_top: Color, spec_edge: Color) !void {
    if (!r.isEmpty()) try c.scene.opticalSheen(c.pixels(r), radius * c.scale, sheen_top, spec_edge, c.scale);
}

/// Press-point internal glass light (`LIGHT`) + luminous bloom (`GLOW`),
/// matching `engine.ts` (`LIGHT` & `GLOW`). Pure GPU radial gradients clipped to
/// the rounded control bounds — zero extra textures, zero readback.
pub fn paintPressLight(c: *C, r: Rect, radius: f32, light: @import("liquid.zig").LightSample) !void {
    const p = c.palette;
    if (!light.active() or p.glass_level <= 0.005 or theme.system_high_contrast or r.isEmpty()) return;
    const rad = @min(radius, @min(r.w, r.h) / 2) * c.scale;
    const q = c.pixels(r);
    const level = @min(1, p.glass_level / 0.6);
    if (light.glow_alpha > 0.002 and light.glow_radius > 1) {
        const ga = std.math.clamp(light.glow_alpha * level * (if (p.dark) @as(f32, 0.55) else 0.75), 0, if (p.dark) @as(f32, 0.10) else 0.12);
        try c.scene.gradient(q, rad, true, .{ light.glow_x * c.scale, light.glow_y * c.scale, light.glow_radius * c.scale, 0 }, &.{
            stop(0, alpha(white, ga)),
            stop(0.35, alpha(white, ga * 0.42)),
            stop(0.70, alpha(white, ga * 0.10)),
            stop(1, clear),
        });
    }
    if (light.light_alpha > 0.002 and light.light_radius > 1) {
        const la = std.math.clamp(light.light_alpha * level * (if (p.dark) @as(f32, 0.48) else 0.65), 0, if (p.dark) @as(f32, 0.075) else 0.09);
        try c.scene.gradient(q, rad, true, .{ light.light_x * c.scale, light.light_y * c.scale, light.light_radius * c.scale, 0 }, &.{
            stop(0, alpha(white, la)),
            stop(0.38, alpha(white, la * 0.40)),
            stop(0.72, alpha(white, la * 0.10)),
            stop(1, clear),
        });
    }
}

/// Theme-harmonized Dinggao luminous caustic tint (`sky-400` `#38bdf8` blended with
/// the active theme's accent so all 7 palettes glow naturally in both Light and Dark).
pub fn dinggaoCaustic(p: Palette) Color {
    return theme.mix(p.accent_fill, hex(0x38bdf8), if (p.preset == .graphite) 0.52 else 0.36);
}

/// Soft diffused radial ambient aura behind an active or moving Liquid Glass capsule
/// (`sampleWithAura` in `motion-segmented-capsule` / `motion-magnetic-dock-pill`).
/// Pure GPU radial gradient — zero blur passes, zero backdrop readback.
pub fn paintLiquidAura(c: *C, r: Rect, radius: f32, strength: f32, tint: Color) !void {
    const p = c.palette;
    const st = std.math.clamp(strength, 0, 1);
    if (st <= 0.005 or p.glass_level <= 0.005 or theme.system_high_contrast or r.isEmpty()) return;
    const level = @min(1, p.glass_level / 0.6) * st;
    const pad_x = @min(14.0, @max(6.0, r.w * 0.07));
    const pad_y = @min(10.0, @max(5.0, r.h * 0.24));
    const halo = r.outset(.symmetric(pad_x, pad_y));
    const q = c.pixels(halo);
    const rad = @min(radius + pad_y, @min(halo.w, halo.h) * 0.5) * c.scale;
    const cx = q[0] + q[2] * 0.5;
    const cy = q[1] + q[3] * 0.52;
    const reach = @max(q[2] * 0.54, q[3] * 0.85);
    const peak: f32 = level * (if (p.dark) @as(f32, 0.24) else 0.20);
    try c.scene.gradient(q, rad, true, .{ cx, cy, reach, 0 }, &.{
        stop(0, alpha(tint, peak)),
        stop(0.48, alpha(tint, peak * 0.44)),
        stop(1, clear),
    });
}

/// Thin glass rim optics for ghost/outline/icon buttons and badges: pure neutral
/// white key rim + 0.6× far-side bounce (`uBounce.x = 0.6` in `engine.ts`) +
/// smooth top specular sheen — zero cyan bleed and zero compositor blur passes.
pub fn paintControlLens(c: *C, r: Rect, radius: f32, strength: f32, lean: f32, pressure: f32) !void {
    const p = c.palette;
    if (strength < 0.005 or p.glass_level <= 0.005 or theme.system_high_contrast or @min(r.w, r.h) < 7) return;
    const level = @min(1, p.glass_level / 0.6) * std.math.clamp(strength, 0, 1);
    const held = std.math.clamp(pressure, 0, 1);
    const tilt = std.math.clamp(lean, -1, 1);
    const rad = @min(radius, @min(r.w, r.h) / 2) * c.scale;
    const q = c.pixels(r);
    const width = @max(1, c.scale * (0.90 + 0.28 * held));
    const key = alpha(white, level * (if (p.dark) @as(f32, 0.44) else 0.90));
    const bounce = alpha(white, level * (if (p.dark) @as(f32, 0.26) else 0.54));
    const contour = alpha(white, level * (if (p.dark) @as(f32, 0.06) else 0.16));
    const soft = alpha(white, level * (if (p.dark) @as(f32, 0.12) else 0.28));
    try c.scene.conicBorder(q, rad, width, -2.25 + tilt * 0.48, &.{
        stop(0, key),      stop(0.16, soft), stop(0.28, contour), stop(0.40, soft),
        stop(0.5, bounce), stop(0.66, soft), stop(0.78, contour), stop(0.90, soft),
        stop(1, key),
    });
    const intensity = level * (if (p.dark) @as(f32, 0.11) else 0.22) * (1 - 0.28 * held);
    const x = q[0] + q[2] * (0.34 + 0.26 * tilt);
    const reach = @min(q[2] * 0.78, q[3] * 1.95);
    try c.scene.gradient(q, rad, true, .{ x, q[1] - reach * 0.32, reach, 0 }, &.{
        stop(0, alpha(white, intensity)), stop(0.58, alpha(white, intensity * 0.42)), stop(1, alpha(white, 0)),
    });
}

fn buttonSurfaceRgb(p: Palette) [3]f32 {
    const base = if (p.dark) p.panel_opaque else theme.settingsSheetBase(p);
    return .{ base[0], base[1], base[2] };
}

/// Sleek neutral dark crystal tone derived from panel luminance (82% neutral charcoal
/// + 18% panel tint) so dark Clear/Glass pills never shift lavender under press GLOW.
fn darkGlassBody(p: Palette, lift: f32) Color {
    const l = 0.2126 * p.panel_opaque[0] + 0.7152 * p.panel_opaque[1] + 0.0722 * p.panel_opaque[2];
    const neutral: Color = .{ l, l, l, 1 };
    const base = theme.mix(neutral, p.panel_opaque, 0.18);
    return theme.mix(base, white, lift);
}

fn pointerAim(c: *const C, r: Rect, active_mix: f32, fallback_lean: f32) struct { dir: [2]f32, mix: f32 } {
    // Selected buttons stay lit behind a modal. Only the interactive layer
    // should track its pointer, or every move changes the modal's backdrop.
    if (c.scheduler.isPaused(c.layer.motion_layer) or (c.layer.motion_layer == .workbench and c.hasModal()))
        return .{ .dir = .{ 0.7071, -0.7071 }, .mix = 0 };
    const mix_val = std.math.clamp(active_mix, 0, 1);
    if (mix_val <= 0.005) return .{ .dir = .{ 0.7071, -0.7071 }, .mix = 0 };
    if (c.pointer.x >= 0 and c.pointer.y >= 0) {
        const dx = c.pointer.x - (r.x + r.w * 0.5);
        const dy = c.pointer.y - (r.y + r.h * 0.5);
        const d = @sqrt(dx * dx + dy * dy);
        if (d > 0.5) {
            // Half-degree quantization matching `engine.ts:aimOf` so sub-pixel pointer jitter stays quiet.
            const step_rad = std.math.pi / 360.0;
            const ang = @round(std.math.atan2(dy, dx) / step_rad) * step_rad;
            return .{ .dir = .{ @cos(ang), @sin(ang) }, .mix = mix_val };
        }
    }
    const lx = std.math.clamp(fallback_lean, -1, 1);
    const ly: f32 = -@sqrt(@max(0.05, 1.0 - lx * lx * 0.75));
    const len = @sqrt(lx * lx + ly * ly);
    return .{ .dir = .{ lx / len, ly / len }, .mix = mix_val };
}

fn buttonDropShadow(c: *C, r: Rect, rad: f32, hm: f32, pc: f32, strength: f32) !void {
    const size = std.math.clamp(r.h / 32, 0.72, 1.25);
    const opacity: f32 = if (c.palette.dark) 0.23 else 0.09;
    try shadow(c, r, rad, (1.4 + 0.4 * hm - 0.8 * pc) * size, (4.2 + hm - 1.6 * pc) * size, ink(0, strength * opacity * (1 + 0.15 * hm - 0.40 * pc)));
}

pub fn paintSelectPill(
    c: *C,
    r: Rect,
    hovered: bool,
    open: bool,
    focused: bool,
    disabled: bool,
    lean: f32,
    pressure: f32,
    light: @import("liquid.zig").LightSample,
) !void {
    const hover_mix: f32 = if (disabled) 0 else if (hovered or open) 1 else std.math.clamp(@abs(lean), 0, 1);
    try paintLiquidButtonEx(c, r, r.h * 0.5, .subtle, hovered or open, open, focused, disabled, hover_mix, lean, pressure, light);
}

pub const ButtonTone = enum { glass, accent, danger, subtle, accent_subtle, stop };

/// One analytical face for every desktop backend. The accent role marks the
/// primary action, and accent_subtle marks a selected control.
pub fn paintLiquidButton(
    c: *C,
    r: Rect,
    radius: f32,
    tone: ButtonTone,
    hovered: bool,
    pressed: bool,
    focused: bool,
    disabled: bool,
    lean: f32,
    pressure: f32,
    light: @import("liquid.zig").LightSample,
) !void {
    const hover_mix: f32 = if (disabled) 0 else if (hovered or pressed) 1 else std.math.clamp(@abs(lean), 0, 1);
    try paintLiquidButtonEx(c, r, radius, tone, hovered, pressed, focused, disabled, hover_mix, lean, pressure, light);
}

/// Hover-revealed frosted Liquid Glass surface for quiet chrome, ghost buttons,
/// and icon buttons: strictly transparent (0 quads, 0 shadows) at rest so chrome
/// stays clean and airy, smoothly blooming into frosted Liquid Glass on
/// hover, press, focus, or explicit `active` state.
pub fn paintHoverLiquidButton(
    c: *C,
    r: Rect,
    radius: f32,
    tone: ButtonTone,
    hovered: bool,
    pressed: bool,
    focused: bool,
    disabled: bool,
    active: bool,
    hover_mix: f32,
    lean: f32,
    pressure: f32,
    light: @import("liquid.zig").LightSample,
) !void {
    if (r.isEmpty()) return;
    const focus_on = focused and c.focus_visible;
    const vis: f32 = if (disabled)
        (if (active) @as(f32, 0.42) else 0)
    else if (active or pressed or focus_on)
        1.0
    else if (hovered)
        @max(std.math.clamp(hover_mix, 0, 1), 0.08)
    else
        std.math.clamp(hover_mix, 0, 1);
    if (vis <= 0.005) return;
    const first = c.scene.items.items.len;
    const first_clip = c.scene.clips.items.len;
    try paintLiquidButtonEx(
        c,
        r,
        radius,
        tone,
        hovered or active,
        pressed,
        focused,
        disabled,
        @max(hover_mix, if (active) @as(f32, 1) else 0),
        lean,
        pressure,
        light,
    );
    if (vis < 0.995) c.scene.applyPoseAndOpacity(first, first_clip, 0, 0, 1, 1, 0, 0, vis);
}

/// Quiet translucent round capsule for titlebar / header / composer status pills:
/// whisper-soft frosted fill + delicate bright hairline rim (no heavy dark box
/// border or harsh drop shadow at rest), smoothly lifting into frosted Liquid
/// Glass when hovered, pressed, or open.
pub fn paintSoftCapsule(
    c: *C,
    r: Rect,
    hovered: bool,
    pressed: bool,
    focused: bool,
    disabled: bool,
    active: bool,
    hover_mix: f32,
    lean: f32,
    pressure: f32,
    light: @import("liquid.zig").LightSample,
) !void {
    if (r.isEmpty()) return;
    // Interpolate a single face through the entire hover/focus transition.
    try paintLiquidButtonEx(c, r, r.h / 2, if (active) .accent_subtle else .subtle, hovered or active, pressed, focused, disabled, if (active) 1 else hover_mix, lean, pressure, light);
}

/// Foreground and material form one contrast pair. Theme pigment belongs to
/// the surface behind the control, not to the button or its focus indicator.
pub fn buttonInk(p: Palette, tone: ButtonTone, disabled: bool) Color {
    const neutral = if (p.dark) hex(0xf6f6f7) else hex(0x232427);
    if (disabled) return alpha(neutral, if (theme.system_high_contrast) 0.68 else 0.42);
    return switch (tone) {
        .danger, .stop => if (p.dark) hex(0xffa4a7) else hex(0xb52434),
        .glass, .accent, .subtle, .accent_subtle => neutral,
    };
}

/// Leave a gap so the ring is visible even when it matches the primary fill.
pub fn buttonFocus(c: *C, r: Rect, radius: f32) !void {
    const width: f32 = theme.focusRingWidth();
    const outset = 2 + width;
    try c.border(r.outset(.all(outset)), radius + outset, clear, buttonInk(c.palette, .glass, false), width);
}

const ButtonStyle = struct {
    top: Color,
    bottom: Color,
    edge: Color,
    rim: f32,
};

fn idleButtonFill(p: Palette) Color {
    if (p.glass_level <= 0.005 or theme.system_high_contrast)
        return if (p.dark) hex(0x303034) else hex(0xe8e8ea);
    return if (p.dark) ink(0xffffff, 0.08) else ink(0x17181a, 0.06);
}

/// All roles share a clear film. Opacity and edge highlights establish the
/// hierarchy on all three backends, including over custom wallpapers.
fn resolveButtonStyle(p: Palette, tone: ButtonTone, hm: f32, pc: f32) ButtonStyle {
    const level = buttonGlassLevel(p);
    const primary = tone == .accent;
    const selected = tone == .accent_subtle;
    const base: f32 = switch (tone) {
        .accent => if (p.dark) 0.245 else 0.72,
        .accent_subtle => if (p.dark) 0.16 else 0.60,
        .glass, .danger, .stop => if (p.dark) 0.104 else 0.49,
        .subtle => if (p.dark) 0.072 else 0.29,
    };
    const highlight: f32 = if (p.dark) 0.055 else 0.14;
    const tint = (base + highlight * hm - 0.05 * pc) * (1 - 0.25 * theme.glassClearMix(p.glass_level));
    const edge_base: f32 = if (selected or (primary and p.dark)) 0.30 else if (p.dark) 0.16 else 0.15;
    const edge = if (p.dark) white else hex(0x14171a);
    // Fade the opaque fallback to a transparent white film in premultiplied
    // space. A straight fade to opaque white would wash out dark-mode labels.
    const solid_base = switch (tone) {
        .accent => if (p.dark) hex(0x555559) else white,
        .accent_subtle => if (p.dark) hex(0x46464a) else hex(0xdedee1),
        else => if (p.dark) hex(0x303034) else hex(0xf8f8f9),
    };
    const solid = if (p.dark)
        theme.mix(solid_base, hex(0x66666a), 0.25 * hm - 0.15 * pc)
    else
        theme.mix(solid_base, hex(0xc0c0c4), 0.16 * hm + 0.20 * pc);
    const opacity = std.math.lerp(@as(f32, 1), tint, level);
    const weight = tint * level / opacity;
    return .{
        .top = alpha(theme.mix(solid, white, weight), opacity),
        .bottom = theme.mix(solid, if (p.dark) hex(0xb3b4b6) else hex(0xf3f4f5), weight),
        .edge = alpha(edge, if (theme.system_high_contrast) 1 else edge_base + 0.10 * hm),
        .rim = (if (primary) @as(f32, 0.32) else 0.17) + 0.11 * hm,
    };
}

fn buttonGlassLevel(p: Palette) f32 {
    if (p.glass_level <= 0.005 or theme.system_high_contrast) return 0;
    return @min(1, p.glass_level / 0.60);
}

pub fn paintLiquidButtonEx(
    c: *C,
    r: Rect,
    radius: f32,
    tone: ButtonTone,
    hovered: bool,
    pressed: bool,
    focused: bool,
    disabled: bool,
    hover_mix: f32,
    lean: f32,
    pressure: f32,
    light: @import("liquid.zig").LightSample,
) !void {
    return buttonFace(c, r, radius, tone, .{ .hovered = hovered, .pressed = pressed, .focused = focused }, disabled, hover_mix, lean, pressure, light, 1);
}

/// Send and approval controls interpolate one face between idle and ready. The click target and
/// focus state are independent of the in-flight transition.
pub fn paintPrimaryTransition(c: *C, r: Rect, hit: ui.Interaction, charge: f32, press: @import("widgets.zig").ButtonPress) !Color {
    const ready = std.math.clamp(charge, 0, 1);
    try buttonFace(c, r, r.h / 2, .accent, hit, false, press.hover, press.lean(c, r), press.amount, press.light, ready);
    const p = c.palette;
    return theme.mix(buttonInk(p, .accent, true), buttonInk(p, .accent, false), ready);
}

fn buttonFace(c: *C, r: Rect, radius: f32, tone: ButtonTone, hit: ui.Interaction, disabled: bool, hover_mix: f32, lean: f32, pressure: f32, light: @import("liquid.zig").LightSample, charge: f32) !void {
    if (r.isEmpty()) return;
    const p = c.palette;
    const hovered = hit.hovered;
    const pressed = hit.pressed;
    const rad = @min(radius, @min(r.w, r.h) * 0.5);
    if (hit.focused and c.focus_visible and !disabled) try buttonFocus(c, r, rad);
    if (disabled or charge <= 0.001) {
        const edge = alpha(buttonInk(p, .glass, false), if (theme.system_high_contrast) 0.56 else 0.05);
        return c.border(r, rad, idleButtonFill(p), edge, 1 / c.scale);
    }
    const level = buttonGlassLevel(p);
    const hm: f32 = if (level == 0 and hovered) 1 else std.math.clamp(hover_mix, 0, 1);
    const pc = std.math.clamp(if (pressed) @max(pressure, 0.18) else pressure, 0, 1);
    var style = resolveButtonStyle(p, tone, hm, pc);
    if (charge < 1) {
        const idle = idleButtonFill(p);
        // Mix the premultiplied endpoints to avoid a pale flash on dark
        // wallpaper when the accent first appears.
        const opacity = std.math.lerp(idle[3], style.top[3], charge);
        const weight = charge * style.top[3] / @max(0.001, opacity);
        style.top = alpha(theme.mix(idle, style.top, weight), opacity);
        style.bottom = theme.mix(idle, style.bottom, weight);
        style.edge = fade(style.edge, charge);
        style.rim *= charge;
    }
    if (level == 0) return c.border(r, rad, style.top, style.edge, 1 / c.scale);
    if (tone == .accent) try buttonDropShadow(c, r, rad, hm, pc, charge);
    const aim = pointerAim(c, r, @max(hm, pc), lean);
    const lit = light.active() and !c.scheduler.reduce_motion;
    const center = ui.Point{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 };
    const local: [2]f32 = if (lit) .{ (light.glow_x - center.x) * c.scale, (light.glow_y - center.y) * c.scale } else .{ 0, 0 };
    try c.scene.liquidButton(c.pixels(r), rad * c.scale, .{
        .color = style.top,
        .color2_rgb = style.bottom[0..3].*,
        .rim_strength = style.rim * level,
        .border = style.edge,
        .border_width_px = 1,
        .light_mix = aim.mix,
        .light_dir = aim.dir,
        .scale = c.scale,
        .press = pc,
        .inner_strength = if (tone == .accent) 0.055 * level else 0,
        .caustic_strength = 0.045 * level,
        .press_local = local,
        .glow_radius_px = @max(1, if (lit) light.glow_radius * c.scale else r.h * c.scale),
        .glow_amount = if (lit) light.glow_power * level * 0.18 else 0,
        .light_radius_px = @max(1, if (lit) light.light_radius * c.scale else r.w * c.scale),
        .light_alpha = if (lit) @min(0.042, light.light_alpha * level * 0.28) else 0,
    });
}

/// Sculpted pill-capsule Liquid Glass search bar surface (`Search · 捏出清除`),
/// matching the circular pinch-off `×` droplet in `w.searchClearAt`.
pub fn paintSearchPill(c: *C, r: Rect, hovered: bool, focused: bool) !void {
    if (r.isEmpty()) return;
    const p = overlayPalette(c.palette);
    const rad = r.h * 0.5;
    if (p.glass_level <= 0.005 or theme.system_high_contrast) {
        const bg = if (focused) p.surface_raised else p.surface;
        const edge = if (focused) p.focus else if (hovered) p.border_strong else p.border;
        try c.border(r, rad, bg, edge, if (focused) 1.5 else 1 / c.scale);
        return;
    }
    const level = @min(1, p.glass_level / 0.6);
    const hm: f32 = if (hovered or focused) 1.0 else 0.0;
    const q = c.pixels(r);
    const aim = pointerAim(c, r, if (hovered) 0.85 else 0, 0);
    const surface_rgb = buttonSurfaceRgb(p);
    if (p.dark) {
        const body = darkGlassBody(p, if (focused) 0.092 else 0.064);
        const dark_surf = darkGlassBody(p, 0.0);
        const bd = if (focused) p.focus else alpha(white, if (hovered) 0.17 else 0.12);
        try c.scene.liquidButton(q, rad * c.scale, .{
            .color = alpha(body, theme.glassTint(if (focused) 0.48 else 0.34, p.glass_level)),
            .color2_rgb = .{ body[0], body[1], body[2] },
            .rim_strength = (0.20 + 0.10 * hm) * level,
            .border = bd,
            .border_width_px = if (focused) 1.5 * c.scale else 1.0,
            .surface_rgb = .{ dark_surf[0], dark_surf[1], dark_surf[2] },
            .light_mix = aim.mix,
            .light_dir = aim.dir,
            .scale = c.scale,
            .clear_hybrid = true,
            .dark = true,
            .inner_strength = 0,
            .caustic_strength = 0.08 * level,
        });
    } else {
        const body = theme.mix(white, theme.settingsSheetBase(p), if (focused) 0.04 else 0.14);
        const rest_bd = if (hovered) p.border_strong else p.border;
        const bd = if (focused) p.focus else alpha(rest_bd, rest_bd[3] * 0.78);
        try c.scene.liquidButton(q, rad * c.scale, .{
            .color = alpha(body, theme.glassTint(if (focused) 0.68 else 0.52, p.glass_level)),
            .color2_rgb = .{ body[0], body[1], body[2] },
            .rim_strength = (0.30 + 0.10 * hm) * level,
            .border = bd,
            .border_width_px = if (focused) 1.5 * c.scale else 1.0,
            .surface_rgb = surface_rgb,
            .light_mix = aim.mix,
            .light_dir = aim.dir,
            .scale = c.scale,
            .clear_hybrid = true,
            .dark = false,
            .inner_strength = 0,
            .caustic_strength = 0.10 * level,
        });
    }
}

/// Full control lens optics: rim catchlight + top specular + subtle warm bottom
/// caustic + press-point `LIGHT`/`GLOW`.
pub fn paintControlOptics(c: *C, r: Rect, radius: f32, strength: f32, lean: f32, pressure: f32, light: @import("liquid.zig").LightSample) !void {
    try paintControlLens(c, r, radius, strength, lean, pressure);
    try paintControlLight(c, r, radius, strength, lean, light);
}

fn paintControlLight(c: *C, r: Rect, radius: f32, strength: f32, lean: f32, light: @import("liquid.zig").LightSample) !void {
    const p = c.palette;
    if (p.glass_level > 0.005 and !theme.system_high_contrast and @min(r.w, r.h) >= 12) {
        const level = @min(1, p.glass_level / 0.6) * std.math.clamp(strength, 0, 1);
        if (level > 0.15) {
            // Subtle warm bottom caustic inside lower rim (`vec3(1.0, 0.92, 0.86)` in `engine.ts`).
            const q = c.pixels(r);
            const rad = @min(radius, @min(r.w, r.h) / 2) * c.scale;
            const warm = ink(0xffebdb, level * (if (p.dark) @as(f32, 0.065) else 0.14));
            const reach = @min(q[2] * 0.6, q[3] * 0.95);
            try c.scene.gradient(q, rad, true, .{ q[0] + q[2] * (0.5 + 0.16 * lean), q[1] + q[3] + reach * 0.22, reach, 0 }, &.{
                stop(0, warm), stop(0.55, alpha(warm, warm[3] * 0.35)), stop(1, clear),
            });
        }
    }
    if (light.active()) try paintPressLight(c, r, radius, light);
}

/// `GlassSwitch` / `RangeSlider` pill thumb:
/// - At rest (`lift == 0`): crisp pure-white pill with soft neutral grounding shadow.
/// - Pressed / dragging (`lift > 0`): dissolves cleanly to transparent glass while
///   expanding its neutral floating drop shadow beneath the CPU-refracted droplet.
pub fn paintGlassThumb(c: *C, r: Rect, tint: Color, lift: f32, lean: f32, opacity: f32) !void {
    _ = tint;
    if (r.isEmpty()) return;
    const p = c.palette;
    const rad = @min(r.w, r.h) / 2;
    const u = std.math.clamp(lift, 0, 1);
    const op = std.math.clamp(opacity, 0, 1);
    const solid_thumb = theme.system_high_contrast or p.glass_level <= 0.005;
    // Soft neutral floating drop shadow (no colored aura halo).
    try shadow(c, r, rad, 1.0 + u * 4.2, 2.2 + u * 11.5, ink(0, (if (p.dark) (0.34 + 0.14 * u) else (0.14 + 0.05 * u)) * op));
    try shadow(c, r, rad, 0.5 + u * 1.1, 1.4 + u * 2.6, ink(0, (if (p.dark) (0.20 + 0.08 * u) else (0.08 + 0.02 * u)) * op));
    if (solid_thumb) return c.border(r, rad, alpha(white, op), fade(p.border_strong, op), 1 / c.scale);
    const rest_op = op * (1 - u);
    if (rest_op > 0.01) {
        try linear(c, r, rad, 180, &.{
            stop(0, alpha(white, rest_op)),
            stop(1, alpha(hex(0xf4f6fa), rest_op)),
        });
        try c.border(r, rad, clear, alpha(white, 0.90 * rest_op), 1 / c.scale);
    }
    if (u > 0.02) {
        try paintControlLens(c, r, rad, op * u * 0.85, lean, u);
    }
}

/// Tie the bending band to the curvature of the glass. A broad planar
/// centre keeps labels readable even on a large sheet over moving content.
pub fn shapeLens(lens: *theme.GlassMaterial, radius: f32, scale: f32, depth: f32) void {
    const clear_mode = lens.blur <= 0.001;
    const max_bezel: f32 = if (clear_mode) 15.0 else 20.0;
    const rad_scale: f32 = if (clear_mode) 1.15 else 1.35;
    const bezel = @min(lens.lens[0], @min(max_bezel, @max(@as(f32, 7.0), radius * rad_scale)) * scale);
    const eff_depth = if (clear_mode) @min(depth, 1.72) else depth;
    lens.lens[0] = bezel;
    lens.lens[1] = bezel * eff_depth;
}

pub fn paintLiquidGlassBevel(c: *C, r: Rect, radius: f32, prominent: bool) !void {
    const dark = c.palette.dark;
    const level = std.math.clamp(c.palette.glass_level, 0, 1);
    if (r.w <= 8 or r.h <= 8 or level <= 0.005) return;
    const clear_u = theme.glassClearMix(level);
    const mult = if (level <= 0.60) level / 0.60 else 1 + 0.18 * clear_u;
    // Fade the interior top-half milky wash smoothly to 0 as transparency reaches 100%
    // so fully transparent mode stays crystal-clear inside while keeping crisp edge glints.
    const sheen: f32 = (if (dark) (if (prominent) @as(f32, 0.070) else 0.046) else if (prominent) @as(f32, 0.33) else 0.23) * (1.0 - clear_u);
    const spec: f32 = if (dark) (if (prominent) @as(f32, 0.27) else 0.19) else if (prominent) @as(f32, 0.94) else 0.85;
    try paintGlassOpticalSheen(c, r, radius, fade(alpha(white, sheen), mult), fade(alpha(white, spec), mult));
}

pub fn liquidGlassBorder(p: Palette) Color {
    const level = std.math.clamp(p.glass_level, 0, 1);
    if (level <= 0.005) return p.border;
    const rim = alpha(white, if (p.dark) 0.18 else 0.74);
    if (level < 0.6) return theme.mix(p.border, rim, level / 0.6);
    const boost: f32 = if (p.dark) 0.06 else 0.08;
    return alpha(rim, rim[3] + boost * (level - 0.6) / 0.4);
}

pub fn liquidGlassShadow(p: Palette) Color {
    return if (p.dark) ink(0, 0.34) else ink(0x121826, 0.14);
}

/// Overlapping text needs a diffuse background even with a clear workbench.
/// Keep the user's full range on non-occluding glass and compress only the
/// last 40% on menus and modal panels. Reuse the panel's own backdrop pass.
pub fn overlayPalette(p: Palette) Palette {
    var panel = p;
    if (theme.system_high_contrast) {
        panel.glass_level = 0;
    } else if (p.glass_level > 0.60) {
        panel.glass_level = 0.60 + 0.10 * theme.glassClearMix(p.glass_level);
    }
    return panel;
}

/// Diffuse rows of text before they reach the foreground controls. This
/// adjusts the existing lens so a sheet still needs just one backdrop.
pub fn shapeModalLens(lens: *theme.GlassMaterial, p: Palette, radius: f32, depth: f32) void {
    lens.blur = @max(lens.blur, theme.glassBlur(21, p.glass_level) * lens.scale);
    lens.tint[3] = @max(lens.tint[3], theme.glassTint(if (p.dark) 0.66 else 0.72, p.glass_level));
    shapeLens(lens, radius, lens.scale, depth);
}

/// This is painted behind the glass, at viewport scale, so focus stays on
/// the panel as the workbench becomes more transparent.
pub fn modalScrim(p: Palette) Color {
    if (p.glass_level <= 0.005 or theme.system_high_contrast)
        return if (p.dark) ink(0x060412, 0.62) else ink(0x1c1838, 0.28);
    const clear_mix = theme.glassClearMix(p.glass_level);
    return if (p.dark)
        ink(0x04060e, 0.34 + 0.10 * clear_mix)
    else
        ink(0x121826, 0.22 + 0.12 * clear_mix);
}

pub fn overlayShadow(c: *C, r: Rect, radius: f32, y: f32, blur: f32) !void {
    const p = c.palette;
    try shadow(c, r, radius, y, blur, liquidGlassShadow(p));
    // The wide shadow can fall outside a nearly full-window sheet. A short
    // contact shadow keeps the top edge and the two sides visible as well.
    const lift = theme.glassClearMix(p.glass_level);
    try shadow(c, r, radius, 3, 14, if (p.dark) ink(0, 0.19 + 0.05 * lift) else ink(0x101625, 0.11 + 0.06 * lift));
}

fn shadow(c: *C, r: Rect, radius: f32, y: f32, blur: f32, color: Color) !void {
    var q = c.pixels(r);
    q[1] += y * c.scale;
    try c.scene.shadow(q, radius * c.scale, color, blur * c.scale / 2, c.pixels(r), false);
}

pub const IslandKind = enum { toolbar, sidebar, stage, right_island };
const IslandTint = struct { rgb: Color, opacity: f32 };
fn islandTint(p: Palette, kind: IslandKind) IslandTint {
    const d = p.dark;
    const colors: [4]Color = switch (p.preset) {
        .spring_missive => if (d) .{ p.toolbar, hex(0x141a2c), hex(0x171e32), hex(0x161c2e) } else .{ hex(0xf6f4ec), hex(0xf3f1e8), hex(0xfcfbf8), hex(0xfbf9f4) },
        .nebula => if (d) .{ hex(0x161230), hex(0x15112e), hex(0x120f28), hex(0x181434) } else .{ hex(0xf3f0fc), hex(0xf1eefb), white, hex(0xf7f5fd) },
        .graphite => .{ p.toolbar, p.sidebar, p.canvas, p.canvas },
        .velvet_eclipse => if (d) .{ hex(0x150d16), hex(0x140c15), hex(0x120b14), hex(0x170f19) } else .{ hex(0xfaf3f0), hex(0xf8f0ee), hex(0xfdf9f7), hex(0xfbf5f3) },
        .glacier_violet => if (d) .{ hex(0x111424), hex(0x101322), hex(0x0f1221), hex(0x131728) } else .{ hex(0xf3f5fc), hex(0xf0f3fb), hex(0xfafbff), hex(0xf5f7fd) },
        .wonder_horizon => if (d) .{ hex(0x180e22), hex(0x160d20), hex(0x140b1d), hex(0x1a1025) } else .{ hex(0xfaf2f6), hex(0xf7eff4), hex(0xfdf9fb), hex(0xf9f3f7) },
        .aurora_slate => if (d) .{ hex(0x0d1620), hex(0x0c141d), hex(0x0b131c), hex(0x0f1924) } else .{ hex(0xf0f7f9), hex(0xedf5f8), hex(0xf8fcfd), hex(0xf2f8fa) },
    };
    const opacities: [4]f32 = switch (p.preset) {
        .spring_missive => if (d) .{ 0.64, 0.64, 0.72, 0.68 } else .{ 0.62, 0.62, 0.70, 0.66 },
        .nebula => if (d) .{ 0.60, 0.62, 0.70, 0.66 } else .{ 0.58, 0.58, 0.68, 0.64 },
        .graphite => if (d) .{ 0.66, 0.66, 0.72, 0.70 } else .{ 0.64, 0.62, 0.68, 0.66 },
        .velvet_eclipse, .glacier_violet, .wonder_horizon, .aurora_slate => if (d) .{ 0.60, 0.62, 0.70, 0.66 } else .{ 0.60, 0.60, 0.68, 0.65 },
    };
    return .{ .rgb = colors[@backingInt(kind)], .opacity = opacities[@backingInt(kind)] };
}

pub fn islandFill(p: Palette, kind: IslandKind, protection: f32) Color {
    const tint = islandTint(p, kind);
    if (p.glass_level <= 0.005 or theme.system_high_contrast) return alpha(tint.rgb, 1);
    const opacity = if (p.glass_level <= 0.60) theme.glassTint(tint.opacity, p.glass_level) else std.math.lerp(tint.opacity, if (p.dark) @as(f32, 0.24) else 0.18, theme.glassClearMix(p.glass_level));
    return alpha(tint.rgb, @max(protection, opacity));
}

/// Draw from the same filtered texture at window coordinates, with no
/// dependency on the current framebuffer and no per-island blur passes.
pub fn staticPanel(c: *C, r: Rect, radius: f32, kind: IslandKind, frame: @import("wallpaper.zig").Frame) !void {
    const p = c.palette;
    const solid = p.glass_level <= 0.005 or theme.system_high_contrast;
    const img = r.intersect(frame.bounds);
    if (!solid and frame.panel != 0 and !img.isEmpty()) {
        const partial = !std.meta.eql(img, r);
        if (partial) try c.scene.pushClip(c.pixels(r), radius * c.scale);
        defer if (partial) c.scene.popClip() catch {};
        try c.scene.image(c.pixels(img), if (partial) 0 else radius * c.scale, frame.panel, @import("wallpaper.zig").uv(frame.bounds, img), frame.revision);
    }
    const slot = @as(usize, @backingInt(kind)) + @as(usize, if (std.meta.eql(frame.bounds, c.wallpaper.bounds)) 0 else 4);
    const protection = if (solid) 0 else c.protection[slot].resolve(frame, r, islandTint(p, kind).rgb, p);
    try c.box(r, radius, islandFill(p, kind, protection));
}

pub fn paintIslandGlass(c: *C, r: Rect, radius: f32, kind: IslandKind) !void {
    if (r.isEmpty()) return;
    const p = c.palette;
    const tint = islandTint(p, kind);
    const toolbar = kind == .toolbar;
    const stage = kind == .stage;
    const right_is = kind == .right_island;
    const lift = if (toolbar) (if (p.dark) ink(0, 0.30) else ink(0x121822, 0.08)) else switch (p.preset) {
        .spring_missive => if (p.dark) ink(0, if (stage) 0.44 else 0.42) else ink(0x242a35, if (stage) 0.085 else 0.08),
        .graphite => if (p.dark) ink(0, if (stage) 0.42 else 0.40) else ink(0x121822, if (stage) 0.09 else 0.085),
        .nebula => if (p.dark) ink(0, if (stage) 0.46 else 0.44) else ink(0x442c98, if (stage) 0.09 else 0.085),
        .velvet_eclipse => if (p.dark) ink(0, if (stage) 0.48 else 0.46) else ink(0x3e254d, if (stage) 0.09 else 0.085),
        .glacier_violet => if (p.dark) ink(0, if (stage) 0.46 else 0.44) else ink(0x2a436e, if (stage) 0.09 else 0.085),
        .wonder_horizon => if (p.dark) ink(0, if (stage) 0.48 else 0.46) else ink(0x6e3262, if (stage) 0.09 else 0.085),
        .aurora_slate => if (p.dark) ink(0, if (stage) 0.46 else 0.44) else ink(0x18384e, if (stage) 0.09 else 0.085),
    };
    const sh_y: f32 = if (toolbar) 2 else if (right_is) 6 else 4;
    const sh_blur: f32 = if (toolbar) 10 else if (right_is) 22 else 18;
    if (!theme.system_high_contrast) try shadow(c, r, radius, sh_y, sh_blur, fade(lift, if (p.dark) 0.62 else 0.85));
    if (p.glass_level <= 0.005 or theme.system_high_contrast) {
        return c.border(r, radius, alpha(tint.rgb, 1), if (theme.system_high_contrast) p.border_strong else p.border, 1 / c.scale);
    }
    try staticPanel(c, r, radius, kind, if (c.wallpaper_visible) c.wallpaper else .{});
    const s = Surface{ .c = c, .r = r, .radius = radius };
    if (stage) {
        switch (p.preset) {
            .spring_missive => if (p.dark) {
                try s.wash(0.94, 0.94, 0.44, 360, &.{ stop(0, ink(0x6f7ee8, 0.13)), stop(0.45, ink(0xe48ba4, 0.075)), stop(0.74, ink(0x6f7ee8, 0)) });
                try s.glow(0.08, 0.04, 0.38, 300, ink(0x29b2a1, 0.11), 0.68);
            } else {
                try s.wash(0.94, 0.94, 0.48, 420, &.{ stop(0, ink(0x7484ec, 0.095)), stop(0.44, ink(0xe78fa8, 0.06)), stop(0.74, ink(0x7484ec, 0)) });
                try s.glow(0.08, 0.04, 0.42, 340, ink(0x52dec9, 0.09), 0.70);
            },
            .nebula => if (p.dark) {
                try s.glow(0.92, 0.92, 0.44, 360, ink(0x0891b2, 0.11), 0.72);
                try s.glow(0.08, 0.04, 0.38, 300, ink(0x6d28d9, 0.10), 0.70);
            } else {
                try s.glow(0.94, 0.94, 0.44, 380, ink(0xa5f3fc, 0.14), 0.72);
                try s.glow(0.08, 0.04, 0.38, 320, ink(0xc4b5fd, 0.13), 0.70);
            },
            .graphite => try s.glow(0.08, 0.04, if (p.dark) 0.48 else 0.52, if (p.dark) 360 else 400, alpha(white, if (p.dark) 0.032 else 0.22), 0.74),
            .velvet_eclipse => if (p.dark) {
                try s.glow(0.08, 0.94, 0.46, 360, ink(0xcfa06a, 0.12), 0.70);
                try s.glow(0.88, 0.90, 0.44, 340, ink(0x9a2e4b, 0.13), 0.72);
            } else {
                try s.glow(0.08, 0.94, 0.46, 380, ink(0xe7c196, 0.15), 0.72);
                try s.glow(0.90, 0.90, 0.44, 360, ink(0xdca0b2, 0.12), 0.72);
            },
            .glacier_violet => if (p.dark) {
                try s.glow(0.08, 0.94, 0.46, 360, ink(0xdde4f4, 0.10), 0.70);
                try s.glow(0.88, 0.90, 0.44, 340, ink(0x7c6eb8, 0.12), 0.72);
            } else {
                try s.glow(0.08, 0.94, 0.46, 380, ink(0xc0b6ea, 0.14), 0.72);
                try s.glow(0.90, 0.90, 0.44, 360, ink(0x9fb8df, 0.13), 0.72);
            },
            .wonder_horizon => if (p.dark) {
                try s.glow(0.08, 0.94, 0.46, 360, ink(0xd7b7a6, 0.11), 0.70);
                try s.glow(0.88, 0.90, 0.44, 340, ink(0xc64a9e, 0.13), 0.72);
            } else {
                try s.glow(0.08, 0.94, 0.46, 380, ink(0xeed0c1, 0.15), 0.72);
                try s.glow(0.90, 0.90, 0.44, 360, ink(0xe4a2cf, 0.13), 0.72);
            },
            .aurora_slate => if (p.dark) {
                try s.glow(0.08, 0.94, 0.46, 360, ink(0xbbe9f4, 0.11), 0.70);
                try s.glow(0.88, 0.90, 0.44, 340, ink(0x2b8b84, 0.13), 0.72);
            } else {
                try s.glow(0.08, 0.94, 0.46, 380, ink(0xbbe9f4, 0.16), 0.72);
                try s.glow(0.90, 0.90, 0.44, 360, ink(0x8cd3ce, 0.13), 0.72);
            },
        }
    } else if (right_is) {
        // MyGo `drawRightIslandAmbientAura`: 3-stop directional workspace glass aura
        switch (p.preset) {
            .spring_missive => if (p.dark) {
                try s.glow(0.16, 0.14, 0.52, 260, ink(0x248f83, 0.14), 0.72);
                try s.glow(0.86, 0.42, 0.48, 240, ink(0xcbb27d, 0.10), 0.72);
                try s.glow(0.34, 0.88, 0.48, 240, ink(0x5b7fe6, 0.09), 0.72);
            } else {
                try s.glow(0.16, 0.14, 0.54, 280, ink(0x47c1b2, 0.15), 0.72);
                try s.glow(0.86, 0.42, 0.48, 260, ink(0xe7c784, 0.14), 0.72);
                try s.glow(0.34, 0.88, 0.48, 260, ink(0x8bb4f6, 0.11), 0.72);
            },
            .nebula => if (p.dark) {
                try s.glow(0.16, 0.14, 0.52, 260, ink(0x7c3aed, 0.18), 0.72);
                try s.glow(0.86, 0.42, 0.48, 240, ink(0x2563eb, 0.14), 0.72);
                try s.glow(0.34, 0.88, 0.48, 240, ink(0x06b6d4, 0.11), 0.72);
            } else {
                try s.glow(0.16, 0.14, 0.54, 280, ink(0xa78bfa, 0.16), 0.72);
                try s.glow(0.86, 0.42, 0.48, 260, ink(0x60a5fa, 0.13), 0.72);
                try s.glow(0.34, 0.88, 0.48, 260, ink(0xf472b6, 0.10), 0.72);
            },
            .graphite => try s.glow(0.16, 0.14, 0.50, 260, alpha(white, if (p.dark) 0.036 else 0.24), 0.72),
            .velvet_eclipse => if (p.dark) {
                try s.glow(0.16, 0.86, 0.52, 260, ink(0xcfa06a, 0.16), 0.72);
                try s.glow(0.84, 0.46, 0.48, 240, ink(0x9a2e4b, 0.16), 0.72);
                try s.glow(0.34, 0.16, 0.48, 240, ink(0x3e254d, 0.14), 0.72);
            } else {
                try s.glow(0.16, 0.86, 0.54, 280, ink(0xe7c196, 0.16), 0.72);
                try s.glow(0.84, 0.46, 0.48, 260, ink(0xdca0b2, 0.14), 0.72);
                try s.glow(0.34, 0.16, 0.48, 260, ink(0xc5b0d4, 0.11), 0.72);
            },
            .glacier_violet => if (p.dark) {
                try s.glow(0.16, 0.86, 0.52, 260, ink(0xdde4f4, 0.12), 0.72);
                try s.glow(0.84, 0.46, 0.48, 240, ink(0x7c6eb8, 0.16), 0.72);
                try s.glow(0.34, 0.16, 0.48, 240, ink(0x2a436e, 0.15), 0.72);
            } else {
                try s.glow(0.16, 0.86, 0.54, 280, ink(0xc0b6ea, 0.15), 0.72);
                try s.glow(0.84, 0.46, 0.48, 260, ink(0x9fb8df, 0.14), 0.72);
                try s.glow(0.34, 0.16, 0.48, 260, alpha(white, 0.22), 0.72);
            },
            .wonder_horizon => if (p.dark) {
                try s.glow(0.16, 0.86, 0.52, 260, ink(0xd7b7a6, 0.15), 0.72);
                try s.glow(0.84, 0.46, 0.48, 240, ink(0xc64a9e, 0.17), 0.72);
                try s.glow(0.34, 0.16, 0.48, 240, ink(0x4f6a7e, 0.14), 0.72);
            } else {
                try s.glow(0.16, 0.86, 0.54, 280, ink(0xeed0c1, 0.16), 0.72);
                try s.glow(0.84, 0.46, 0.48, 260, ink(0xe4a2cf, 0.15), 0.72);
                try s.glow(0.34, 0.16, 0.48, 260, ink(0xb1c7d7, 0.13), 0.72);
            },
            .aurora_slate => if (p.dark) {
                try s.glow(0.16, 0.86, 0.52, 260, ink(0xbbe9f4, 0.14), 0.72);
                try s.glow(0.84, 0.46, 0.48, 240, ink(0x2b8b84, 0.17), 0.72);
                try s.glow(0.34, 0.16, 0.48, 240, ink(0x243d78, 0.15), 0.72);
            } else {
                try s.glow(0.16, 0.86, 0.54, 280, ink(0xbbe9f4, 0.18), 0.72);
                try s.glow(0.84, 0.46, 0.48, 260, ink(0x8cd3ce, 0.14), 0.72);
                try s.glow(0.34, 0.16, 0.48, 260, ink(0x9ab4de, 0.13), 0.72);
            },
        }
    }
    const key = alpha(white, if (p.dark) 0.21 else 0.85);
    const soft = alpha(white, if (p.dark) 0.086 else 0.48);
    const bounce = alpha(white, if (p.dark) 0.125 else 0.68);
    const contour = if (p.dark) alpha(white, 0.044) else alpha(p.text, 0.083);
    try c.scene.conicBorder(c.pixels(r), radius * c.scale, 1, -2.356, &.{
        stop(0, key),      stop(0.16, soft), stop(0.28, contour), stop(0.40, soft),
        stop(0.5, bounce), stop(0.66, soft), stop(0.78, contour), stop(0.90, soft),
        stop(1, key),
    });
}

/// Chat and Bot share one retained lens. Only its sampled content changes
/// during scroll. Keep all header paint, including the divider, inside r.
pub fn paintIslandHeaderGlass(c: *C, r: Rect, live_glass: bool) !void {
    if (r.isEmpty()) return;
    const p = overlayPalette(c.palette);
    if (theme.system_high_contrast or p.glass_level <= 0.005) {
        try c.box(r, 0, alpha(islandTint(p, .stage).rgb, 1));
    } else if (live_glass) {
        const q = c.pixels(r);
        const fill = alpha(p.toolbar, theme.glassTint(if (p.dark) 0.44 else 0.54, p.glass_level));
        var lens = theme.regularGlass(p, @min(q[2], q[3]), c.scale, fill, 0.56, clear);
        // Keep the toolbar's black and white points close to the canvas
        // while the frost diffuses passing lines of text.
        if (p.dark) lens.tone[0] *= 0.45 else lens.tone[1] = 1;
        // The default frost runs at quarter resolution or lower on HiDPI.
        lens.blur = theme.glassBlur(12, p.glass_level) * c.scale;
        try c.scene.backdropGlassLens(q, 0, lens);
    } else {
        try c.box(r, 0, alpha(p.toolbar, theme.glassTint(if (p.dark) 0.38 else 0.44, p.glass_level)));
        const lip_glint = scaleGlassSheen(alpha(white, if (p.dark) 0.06 else 0.26), p.glass_level);
        if (r.h > 2 and lip_glint[3] > 0.001) {
            try c.box(ui.rect(r.x, r.bottom() - 2, r.w, 1), 0, lip_glint);
        }
    }
    const h = @min(r.h, 1);
    try c.box(ui.rect(r.x, r.bottom() - h, r.w, h), 0, theme.dividerColor(p));
}

pub fn floatingDockGlassTint(p: Palette, elevated: bool) Color {
    return switch (p.preset) {
        .spring_missive => if (p.dark) (if (elevated) ink(0x1c233a, 0.30) else ink(0x181e32, 0.22)) else alpha(white, if (elevated) 0.26 else 0.16),
        .nebula => if (p.dark) (if (elevated) ink(0x181238, 0.28) else ink(0x161132, 0.20)) else if (elevated) ink(0xf6f5fc, 0.26) else ink(0xf4f3fa, 0.16),
        .graphite => if (p.dark) (if (elevated) ink(0x22252c, 0.48) else ink(0x1c1f25, 0.36)) else alpha(white, if (elevated) 0.58 else 0.44),
        .velvet_eclipse => if (p.dark) (if (elevated) ink(0x1b111e, 0.32) else ink(0x160d18, 0.24)) else if (elevated) ink(0xfbf5f3, 0.28) else ink(0xf9f1ef, 0.18),
        .glacier_violet => if (p.dark) (if (elevated) ink(0x151a30, 0.32) else ink(0x111528, 0.24)) else if (elevated) ink(0xf5f7fd, 0.28) else ink(0xf2f4fc, 0.18),
        .wonder_horizon => if (p.dark) (if (elevated) ink(0x1e122a, 0.32) else ink(0x180e22, 0.24)) else if (elevated) ink(0xfbf4f8, 0.28) else ink(0xf8f0f5, 0.18),
        .aurora_slate => if (p.dark) (if (elevated) ink(0x111d2a, 0.32) else ink(0x0d1722, 0.24)) else if (elevated) ink(0xf2f9fb, 0.28) else ink(0xeef6f9, 0.18),
    };
}
pub fn floatingDockGlassBorder(p: Palette) Color {
    if (p.glass_level <= 0.005) return if (p.dark) fade(p.border_strong, 0.85) else p.border;
    if (p.dark) return alpha(white, 0.145);
    return ink(switch (p.preset) {
        .spring_missive => 0x243034,
        .nebula => 0x221a52,
        .graphite => 0x181e2a,
        .velvet_eclipse => 0x3e254d,
        .glacier_violet => 0x2a436e,
        .wonder_horizon => 0x4f6a7e,
        .aurora_slate => 0x243d78,
    }, 0.062);
}
pub fn floatingDockGlassShadow(p: Palette) Color {
    if (p.dark) return ink(0, 0.28);
    return ink(switch (p.preset) {
        .spring_missive => 0x142c2c,
        .nebula => 0x1e164a,
        .graphite => 0x121822,
        .velvet_eclipse => 0x3e1e36,
        .glacier_violet => 0x22325c,
        .wonder_horizon => 0x482446,
        .aurora_slate => 0x16324a,
    }, 0.11);
}
pub fn paintFloatingGlass(c: *C, r: Rect, radius: f32, elevated: bool) !void {
    return paintFloatingSurface(c, r, radius, elevated, .liquid);
}

/// The backdrop provides the entire curved edge. Draw only interactive
/// lighting and keyboard focus above it.
pub fn paintFloatingLiquidPill(
    c: *C,
    r: Rect,
    radius: f32,
    hovered: bool,
    pressed: bool,
    focused: bool,
    hover_mix: f32,
    lean: f32,
    pressure: f32,
    light: @import("liquid.zig").LightSample,
) !void {
    if (r.isEmpty()) return;
    const p = overlayPalette(c.palette);
    const rad = @min(radius, @min(r.w, r.h) * 0.5);
    const hm = std.math.clamp(if (hovered) @max(hover_mix, 0.01) else hover_mix, 0, 1);
    const pc = std.math.clamp(if (pressed) @max(pressure, 0.15) else pressure, 0, 1);
    const focus_on = focused and c.focus_visible;

    const lift_y: f32 = 7.0 + 2.5 * hm - 2.0 * pc;
    const lift_blur: f32 = 22.0 + 6.0 * hm - 4.0 * pc;
    try shadow(c, r, rad, lift_y, lift_blur, if (p.dark) ink(0, 0.38 + 0.08 * hm) else ink(0, 0.12 + 0.04 * hm));
    try shadow(c, r, rad, 1.8 + 0.6 * hm, 5.5 + 1.5 * hm, if (p.dark) ink(0, 0.22) else ink(0, 0.055));

    if (p.glass_level <= 0.005 or theme.system_high_contrast) {
        const style = resolveButtonStyle(p, .glass, hm, pc);
        if (focus_on) try buttonFocus(c, r, rad);
        return c.border(r, rad, style.top, style.edge, 1 / c.scale);
    }

    const q = c.pixels(r);
    const veil_rgb = if (p.dark) darkGlassBody(p, 0.09 + 0.045 * hm) else white;
    const veil_base: f32 = if (p.dark) (0.44 + 0.12 * hm) else (0.38 + 0.12 * hm);
    const veil = alpha(veil_rgb, theme.glassTint(veil_base, p.glass_level));
    var lens = theme.regularGlass(p, @min(q[2], q[3]), c.scale, veil, 0.54, clear);
    lens.blur = theme.glassBlur(6.0, p.glass_level) * c.scale;
    shapeLens(&lens, rad, c.scale, 1.75);
    try c.scene.backdropGlassLens(q, rad * c.scale, lens);

    if (focus_on) try buttonFocus(c, r, rad);
    try paintControlLight(c, r, rad, @max(hm, pc), lean, light);
}
fn composerBlur(level: f32) f32 {
    return if (level <= 0.60) theme.glassBlur(7.5, level) else 7.5 - 0.75 * theme.glassClearMix(level);
}

pub fn paintFloatingSurface(c: *C, r: Rect, radius: f32, elevated: bool, material: enum { frosted, liquid, composer }) !void {
    if (r.isEmpty()) return;
    const p = overlayPalette(c.palette);
    const tint = floatingDockGlassTint(p, elevated);
    const shade = floatingDockGlassShadow(p);
    try shadow(c, r, radius, 8, 28, shade);
    if (theme.system_high_contrast) return c.border(r, radius, alpha(tint, 1), p.border_strong, 1);
    const fill = if (material == .composer)
        glassTintColor(p, if (elevated) 0.66 else 0.54, if (elevated) 0.54 else 0.44)
    else
        alpha(tint, theme.glassTint(tint[3], p.glass_level));
    if (fill[3] < 1) {
        const q = c.pixels(r);
        const liquid = material != .frosted;
        var lens = theme.regularGlass(p, @min(q[2], q[3]), c.scale, fill, if (liquid) 0.68 else 0.56, clear);
        // Preserve white highlights on pale canvases instead of tinting them gray.
        if (material == .composer and !p.dark) lens.tone[1] = 1;
        // Map the original preference once. A focused editor changes tint,
        // never the sample footprint or the amount of diffusion.
        lens.blur = c.scale * (if (material == .composer)
            composerBlur(c.palette.glass_level)
        else
            theme.glassBlur(if (liquid) (if (elevated) 5.5 else 4.75) else std.math.clamp(@min(r.w, r.h) * 0.10, 5.25, 14), p.glass_level));
        shapeLens(&lens, radius, c.scale, if (liquid) 1.65 else 1.72);
        try c.scene.backdropGlassLens(q, radius * c.scale, lens);
        // Define the edge on an empty canvas without refracting the contact shadow.
        if (material == .composer) try shadow(c, r, radius, 0.75, 4, alpha(shade, if (p.dark) 0.24 else 0.18));
        return;
    }
    try c.border(r, radius, fill, floatingDockGlassBorder(p), 1);
    try paintLiquidGlassBevel(c, r, radius, elevated);
}

/// Compact overlays need enough diffusion to break up underlying glyphs,
/// but less than a sheet that covers most of the window.
pub fn shapeOverlayLens(lens: *theme.GlassMaterial, p: Palette, radius: f32, depth: f32) void {
    lens.blur = @max(lens.blur, theme.glassBlur(10, p.glass_level) * lens.scale);
    shapeLens(lens, radius, lens.scale, depth);
}

pub const OverlayKind = enum { modal, popover, dropdown };
pub fn paintOverlayGlass(c: *C, r: Rect, radius: f32, kind: OverlayKind) !void {
    return paintOverlayGlassInternal(c, r, radius, null, kind, 0);
}
pub fn paintOverlayGlassMinOpacity(c: *C, r: Rect, radius: f32, kind: OverlayKind, min_opacity: f32) !void {
    return paintOverlayGlassInternal(c, r, radius, null, kind, min_opacity);
}
/// Like `paintOverlayGlass`, but anchors the backdrop sample grid and blur sigma
/// to a fixed `sample_bounds` envelope (covering both trigger and panel during
/// gooey `.stretch` emergence) so growing/shrinking the live rounded rect never
/// shimmers or re-blurs on every frame.
pub fn paintOverlayGlassAnchored(c: *C, r: Rect, radius: f32, sample_bounds: Rect, kind: OverlayKind) !void {
    return paintOverlayGlassInternal(c, r, radius, sample_bounds, kind, 0);
}
fn paintOverlayGlassInternal(c: *C, r: Rect, radius: f32, sample_bounds: ?Rect, kind: OverlayKind, min_opacity: f32) !void {
    if (r.isEmpty()) return;
    const p = overlayPalette(c.palette);
    const sh_y: f32 = if (kind == .modal) 28 else 16;
    const sh_blur: f32 = if (kind == .modal) 84 else 40;
    const solid = p.glass_level <= 0.005 or theme.system_high_contrast;
    const fixed_sample = kind != .modal and !solid;
    if (!fixed_sample) try overlayShadow(c, r, radius, sh_y, sh_blur);
    const surface = if (kind == .modal) theme.settingsSheetBase(p) else p.panel_opaque;
    if (solid) return c.border(r, radius, alpha(surface, 1), p.border_strong, 1);
    const q = c.pixels(r);
    const ref_r = sample_bounds orelse r;
    const ref_q = c.pixels(ref_r);
    const short = @min(ref_q[2], ref_q[3]);
    if (kind == .modal) {
        var sheet = theme.settingsGlass(p, short, c.scale);
        shapeModalLens(&sheet, p, radius, 1.95);
        return c.scene.backdropGlassLens(q, radius * c.scale, sheet);
    }
    const eff_min_opacity = min_opacity * (1.0 - theme.glassClearMix(p.glass_level));
    if (kind == .dropdown) {
        // Keep the menu legible over the text of the underlying page.
        const menu_surface = if (p.dark) darkGlassBody(p, 0.08) else theme.mix(white, p.panel_opaque, 0.18);
        const menu_base: f32 = if (p.preset == .graphite)
            (if (p.dark) @as(f32, 0.42) else 0.40)
        else if (p.dark)
            0.38
        else
            0.34;
        const tint_a = @max(eff_min_opacity, @min(theme.glassTint(menu_base, p.glass_level) * 0.90, 1));
        var lens = theme.regularGlass(p, short, c.scale, alpha(menu_surface, tint_a), 0.44, clear);
        shapeOverlayLens(&lens, p, radius, 2.02);
        try c.scene.menuGlass(q, radius * c.scale, lens, 6 * c.scale);
        if (sample_bounds != null) {
            const pad_px = 6 * c.scale;
            c.scene.items.items[c.scene.items.items.len - 1].i.uv = .{
                @min(q[0], ref_q[0]),
                @min(q[1], ref_q[1]) - pad_px,
                @max(q[0] + q[2], ref_q[0] + ref_q[2]) - @min(q[0], ref_q[0]),
                @max(q[1] + q[3], ref_q[1] + ref_q[3]) - @min(q[1], ref_q[1]) + 2 * pad_px,
            };
        }
        try shadow(c, r, radius, 14, 44, if (p.dark) ink(0, 0.42) else ink(0, 0.11));
        try shadow(c, r, radius, 3, 11, if (p.dark) ink(0, 0.22) else ink(0, 0.045));
        return;
    }
    // Liquid Glass popover (Runtime Monitor, Quota, Model Picker, Suggest Menu,
    // Sidebar Flyout, Annotations, Navigator, Toast, Drawer).
    const base: f32 = if (p.preset == .graphite)
        (if (p.dark) @as(f32, 0.44) else 0.40)
    else if (p.dark)
        0.38
    else
        0.34;
    const clarity: f32 = 0.44;
    const tint_a = @max(eff_min_opacity, @min(theme.glassTint(base, p.glass_level) * 0.88, 1));
    var lens = theme.regularGlass(p, short, c.scale, alpha(surface, tint_a), clarity, clear);
    shapeOverlayLens(&lens, p, radius, 2.05);
    if (fixed_sample) {
        // The outer shadow cuts out the menu interior. Draw it after taking
        // the sample so the menu never blurs its own moving shadow.
        try c.scene.menuGlass(q, radius * c.scale, lens, 6 * c.scale);
        if (sample_bounds != null) {
            const pad_px = 6 * c.scale;
            c.scene.items.items[c.scene.items.items.len - 1].i.uv = .{
                @min(q[0], ref_q[0]),
                @min(q[1], ref_q[1]) - pad_px,
                @max(q[0] + q[2], ref_q[0] + ref_q[2]) - @min(q[0], ref_q[0]),
                @max(q[1] + q[3], ref_q[1] + ref_q[3]) - @min(q[1], ref_q[1]) + 2 * pad_px,
            };
        }
        try overlayShadow(c, r, radius, sh_y, sh_blur);
    } else try c.scene.backdropGlassLens(q, radius * c.scale, lens);
}

pub const ChoiceTrack = struct { bg: Color, rim: Color };

/// Frosted luminous capsule track matching `GlassTabs` (`liquidglass.onemorethink.dev/docs/tabs`).
pub fn choiceTrackColors(p: Palette) ChoiceTrack {
    if (p.glass_level <= 0.005) {
        return .{ .bg = p.surface_raised, .rim = p.border };
    }
    if (p.dark) {
        return .{
            .bg = alpha(darkGlassBody(p, 0.08), theme.glassTint(0.36, p.glass_level)),
            .rim = alpha(white, 0.14),
        };
    }
    return .{
        .bg = alpha(white, theme.glassTint(0.66, p.glass_level)),
        .rim = theme.mix(p.border, white, 0.30),
    };
}

/// Elevated frosted Liquid Glass pill track for `GlassTabs` and segmented controls.
pub fn paintTabTrack(c: *C, r: Rect, radius: f32) !void {
    if (r.isEmpty()) return;
    const p = c.palette;
    const rad = @min(radius, @min(r.w, r.h) * 0.5);
    if (p.glass_level <= 0.005 or theme.system_high_contrast) {
        return c.border(r, rad, p.surface_raised, if (theme.system_high_contrast) p.border_strong else p.border, 1);
    }
    const g = p.glass_level;
    // Soft floating elevation shadow matching GlassTabs capsule.
    try shadow(c, r, rad, 2.2, 10.0, if (p.dark) ink(0, 0.26) else ink(0x0f172a, 0.065));
    try shadow(c, r, rad, 0.6, 2.4, if (p.dark) ink(0, 0.15) else ink(0x0f172a, 0.038));
    // Translucent frosted body + gentle vertical luminance gradient.
    if (p.dark) {
        const body = darkGlassBody(p, 0.07);
        try linear(c, r, rad, 180, &.{
            stop(0, alpha(theme.mix(body, white, 0.05), theme.glassTint(0.42, g))),
            stop(1, alpha(body, theme.glassTint(0.32, g))),
        });
        try c.border(r, rad, clear, alpha(white, 0.15), 1 / c.scale);
    } else {
        try linear(c, r, rad, 180, &.{
            stop(0, alpha(white, theme.glassTint(0.76, g))),
            stop(1, alpha(theme.mix(white, hex(0xf1f5f9), 0.35), theme.glassTint(0.64, g))),
        });
        try c.border(r, rad, clear, ink(0x0f172a, 0.062), 1 / c.scale);
    }
    const inner_r = r.inset(.all(0.5));
    if (inner_r.w > 4 and inner_r.h > 4) {
        const iq = c.pixels(inner_r);
        const irad = @max(0, rad - 0.5) * c.scale;
        const lvl = @min(1, g / 0.6);
        const key = alpha(white, lvl * (if (p.dark) @as(f32, 0.28) else 0.90));
        const bounce = alpha(white, lvl * (if (p.dark) @as(f32, 0.18) else 0.66));
        const soft = alpha(white, lvl * (if (p.dark) @as(f32, 0.11) else 0.46));
        const contour = alpha(white, lvl * (if (p.dark) @as(f32, 0.07) else 0.34));
        try c.scene.conicBorder(iq, irad, @max(1, c.scale), -2.356, &.{
            stop(0, key),      stop(0.16, soft), stop(0.28, contour), stop(0.40, soft),
            stop(0.5, bounce), stop(0.66, soft), stop(0.78, contour), stop(0.90, soft),
            stop(1, key),
        });
    }
}

/// Calm frosted neutral selection pill resting inside a `GlassTabs` track (`Day | Week | Month | Year`).
pub fn paintTabRestPill(c: *C, r: Rect, radius: f32, opacity: f32) !void {
    const op = std.math.clamp(opacity, 0, 1);
    if (r.w <= 2 or r.h <= 2 or op <= 0.01) return;
    const rad = @min(radius, @min(r.w, r.h) * 0.5);
    const p = c.palette;
    if (p.glass_level <= 0.005 or theme.system_high_contrast)
        return paintGlassRowHighlight(c, r, rad, 1, op);
    const tint = p.surface_selected;
    const slope: f32 = if (p.dark) 0.025 else -0.015;
    try linear(c, r, rad, 180, &.{
        stop(0, alpha(tint, (tint[3] + slope) * op)),
        stop(1, alpha(tint, (tint[3] - slope) * op)),
    });
    try c.border(r, rad, clear, fade(p.selection_edge, op), 1 / c.scale);
}

/// Cutout floating drop shadow cast beneath a lifted crystal Liquid Glass traveling lens
/// (keeps the lens interior 100% clear of shadow bleed).
pub fn paintRaisedPillShadow(c: *C, r: Rect, radius: f32, lift: f32, opacity: f32) !void {
    const p = c.palette;
    const strength = std.math.clamp(lift, 0, 1) * @min(1, p.glass_level / 0.6);
    const op = std.math.clamp(opacity, 0, 1);
    if (strength < 0.01 or op < 0.01 or p.glass_level <= 0.005 or theme.system_high_contrast) return;
    const rad = @min(radius, @min(r.w, r.h) * 0.5);
    const a = op * strength;
    const sh_far = if (p.dark) ink(0, 0.42 * a) else ink(0x0f172a, 0.14 * a);
    const sh_near = if (p.dark) ink(0, 0.22 * a) else ink(0x0f172a, 0.06 * a);
    try shadow(c, r, rad, 4.6 * strength, 14.0 * strength, sh_far);
    try shadow(c, r, rad, 1.4 * strength, 3.8 * strength, sh_near);
}

/// Lifted crystal-clear `GlassTabs` traveling lens base (painted *before* tab labels):
/// smoothly dissolves the resting pill to 0 and casts only a cutout outer drop shadow
/// around the overhanging capsule so the live track and labels stay 100% transparent
/// before `paintCrystalTabLensOverlay` refracts their edges on top.
pub fn paintRaisedPill(c: *C, r: Rect, radius: f32, lift: f32, lean: f32, opacity: f32) !void {
    _ = lean;
    const p = c.palette;
    const strength = std.math.clamp(lift, 0, 1) * @min(1, p.glass_level / 0.6);
    const op = std.math.clamp(opacity, 0, 1);
    const rad = @min(radius, @min(r.w, r.h) * 0.5);
    // Smoothly dissolve resting neutral pill into crystal-clear transparency on lift.
    if (strength < 0.99) {
        try paintTabRestPill(c, r, rad, op * (1 - strength));
    }
    try paintRaisedPillShadow(c, r, rad, lift, opacity);
}

/// Shared GPU crystal-clear Liquid Glass edge-refraction lens overlay (painted *after*
/// underlying cards, tracks, icons, and labels for both separated card strips and
/// track-backed segmented tab bars):
/// - Interior (`t >= bezel`): 100% completely transparent (`tint = clear`, `blur = 0`,
///   exact 1:1 identity tone, zero milky washout, zero flat-center zoom).
/// - Curved rim (`t < bezel`): circular-dome meniscus edge glassification with 5-tap
///   spectral dispersion of the sampled background near the curve.
/// - At rest (`lift <= 0.01`): emits zero backdrop passes (`0 FPS`).
pub fn paintCrystalTabLensOverlay(c: *C, r: Rect, radius: f32, lift: f32, lean: f32) !void {
    const p = c.palette;
    const u = std.math.clamp(lift, 0, 1);
    if (u <= 0.01 or r.isEmpty() or p.glass_level <= 0.005 or theme.system_high_contrast) return;
    const u_vis = u * (2 - u);
    const rad = @min(radius, @min(r.w, r.h) * 0.5);
    const q = c.pixels(r);
    const short_log = @min(r.w, r.h);
    const short_px = short_log * c.scale;
    const bezel = @min(@as(f32, 13.5), @max(@as(f32, 7.0), short_log * 0.25)) * c.scale;
    const refract_k = @min(bezel * 1.70, short_px * 0.40) * u_vis;
    const tilt = std.math.clamp(lean, -1, 1);
    const lx = 0.48 + tilt * 0.24;
    const ly: f32 = -0.88;
    const ll = @sqrt(lx * lx + ly * ly);
    const mat = theme.GlassMaterial{
        .scale = c.scale,
        .tint = clear,
        .lens = .{ bezel, refract_k, 0, 0 },
        .tone = .{ 0.0, 1.0, 1.0, 1.0 },
        .blur = 0,
        .sheen = clear,
        .light_dir = .{ lx / ll, ly / ll },
        .crystal = 1.0,
        .dispersion = 0.22 * u_vis,
    };
    try c.scene.backdropGlassLens(q, rad * c.scale, mat);
}

/// Real GPU crystal-clear overhanging refraction lens for separated card & capsule strips
/// (Agent providers, Appearance modes, Theme pills, Wallpaper gallery, CLI hosts/shells,
/// Sandbox modes, Extension/Model filter chips, Dock/Terminal tabs):
/// - At rest (`lift <= 0.01`): emits zero backdrop passes (`0 FPS`).
/// - During click-to-travel or drag (`lift > 0.01`): expands cleanly past the card/capsule edges,
///   casts a soft floating cutout drop shadow, and refracts the live underlying cards, rounded
///   borders, separation gaps, icons, and text through `paintCrystalTabLensOverlay` (100%
///   transparent crystal interior + curved circular-dome glass rim + spectral chromatic dispersion).
pub fn paintCardTravelLens(c: *C, r: Rect, radius: f32, lift: f32, lean: f32) !void {
    const p = c.palette;
    const u = std.math.clamp(lift, 0, 1);
    if (u <= 0.01 or p.glass_level <= 0.005 or theme.system_high_contrast) return;
    const capsule = radius >= @min(r.w, r.h) * 0.5 - 0.5;
    const grow_x = @min(@as(f32, 6.0), @max(@as(f32, 3.5), r.w * (if (capsule) @as(f32, 0.07) else 0.04))) * u;
    const grow_y = @min(@as(f32, 5.5), @max(@as(f32, 3.5), r.h * (if (capsule) @as(f32, 0.18) else 0.09))) * u;
    const lens_r = r.outset(.symmetric(grow_x, grow_y));
    const rad = if (capsule) @min(lens_r.w, lens_r.h) * 0.5 else @min(radius + grow_y * 0.65, @min(lens_r.w, lens_r.h) * 0.5);
    // Soft floating drop shadow beneath the lifted crystal lens (cutout keeps interior crystal clear).
    try shadow(c, lens_r, rad, 4.8 * u, 15.0 * u, if (p.dark) ink(0, 0.44 * u) else ink(0x0f172a, 0.15 * u));
    try shadow(c, lens_r, rad, 1.5 * u, 4.2 * u, if (p.dark) ink(0, 0.24 * u) else ink(0x0f172a, 0.065 * u));
    try paintCrystalTabLensOverlay(c, lens_r, rad, u, lean);
}

pub fn paintLiquidActivePill(c: *C, r: Rect, radius: f32, alpha_value: f32) !void {
    return paintLiquidActivePillMotion(c, r, radius, alpha_value, 0, 0, 0);
}

pub fn paintLiquidActivePillLean(c: *C, r: Rect, radius: f32, alpha_value: f32, lean: f32) !void {
    return paintLiquidActivePillMotion(c, r, radius, alpha_value, @abs(lean), lean, lean);
}

/// Navigation keeps its lifted edge and travelling reflection. The resting
/// face is shared with horizontal choices, including the solid fallback.
pub fn paintLiquidActivePillMotion(c: *C, r: Rect, radius: f32, alpha_value: f32, motion: f32, lean: f32, sheen: f32) !void {
    const op = std.math.clamp(alpha_value, 0, 1);
    if (r.w <= 4 or r.h <= 4 or op <= 0.01) return;
    const rad = @min(radius, @min(r.w, r.h) / 2);
    const p = c.palette;
    if (p.glass_level <= 0.005 or theme.system_high_contrast)
        return paintTabRestPill(c, r, rad, op);
    const m = std.math.clamp(motion, 0, 1);
    const lift_scale = std.math.clamp(r.h / 40, 0.55, 1) * (1 + 0.35 * m);
    const shade: f32 = if (p.dark) 0.22 else 0.07;
    try shadow(c, r, rad, 3 * lift_scale, 9.5 * lift_scale, ink(0, (shade + 0.06 * m) * op));
    try paintTabRestPill(c, r, rad, op * (1 - 0.30 * m));
    if (m > 0.015) {
        try paintLiquidAura(c, r, rad, m * 0.90 * op, white);
        const q = c.pixels(r);
        const sweep_u = std.math.clamp(0.5 + sheen * 0.42, 0.08, 0.92);
        const sx = q[0] + q[2] * sweep_u;
        const sy = q[1] + q[3] * (0.35 - 0.18 * lean);
        const reach = @max(q[2] * 0.34, q[3] * 1.45);
        const sheen_a = m * op * (if (p.dark) @as(f32, 0.24) else 0.44);
        try c.scene.gradient(q, rad * c.scale, true, .{ sx, sy, reach, 0 }, &.{
            stop(0, alpha(white, sheen_a)),
            stop(0.45, alpha(white, sheen_a * 0.36)),
            stop(1, clear),
        });
        try paintControlLens(c, r, rad, op * m, lean, 0.18 + 0.55 * m);
    }
}

test "menu, tab and sidebar selection layers stay neutral in all themes" {
    const t = std.testing;
    const prior = theme.system_high_contrast;
    defer theme.system_high_contrast = prior;
    for ([_]bool{ false, true }) |high| {
        theme.system_high_contrast = high;
        for ([_]bool{ false, true }) |dark| {
            const ref = theme.palette(.graphite, dark);
            for (std.enums.values(theme.Preset)) |preset| {
                var p = theme.palette(preset, dark);
                try t.expectEqual(ref.surface_hover, liquidMenuHighlightColors(p).bg);
                try t.expectEqual(p.surface_hover, p.sidebar_row_hover);
                try t.expectEqual(ref.surface_selected, p.sidebar_row_selected);
                try t.expectEqual(ref.surface_pressed, p.surface_pressed);
                try t.expectEqual(ref.selection_edge, p.selection_edge);
                try t.expect(p.surface_hover[3] < p.surface_selected[3] and p.surface_selected[3] < p.surface_pressed[3]);
                const fill = glassActivePillBg(p);
                if (high) try t.expectEqual(1, fill[3]) else try t.expectEqual(p.surface_selected, fill);
                try t.expect(theme.contrastRatio(p.text, theme.mix(p.panel_opaque, fill, fill[3])) >= 4.5);
                p.glass_level = 0;
                try t.expectEqual(1, glassActivePillBg(p)[3]);
            }
        }
    }
}

test "a translucent hover fades without a dark flash over white glass" {
    const start = alpha(white, 0.60);
    const end = theme.palette(.spring_missive, false).surface_hover;
    const mid = theme.mixSurface(start, end, 0.5);
    const rendered = theme.mix(white, mid, mid[3]);
    const expected = theme.mix(white, end, end[3] * 0.5);
    for (0..3) |i| try std.testing.expectApproxEqAbs(expected[i], rendered[i], 0.00001);
}

test "all theme variants keep control optics local and suppress them on solid surfaces" {
    const t = std.testing;
    const c = try C.init(t.allocator, null);
    defer c.deinit();
    const prior = theme.system_high_contrast;
    defer theme.system_high_contrast = prior;
    var frame: f64 = 0;
    for ([_]theme.Preset{ .spring_missive, .nebula, .graphite, .velvet_eclipse, .glacier_violet, .wonder_horizon, .aurora_slate }) |preset| {
        for ([_]bool{ false, true }) |dark| {
            for (0..3) |mode| {
                frame += 1;
                theme.system_high_contrast = mode == 2;
                c.palette = theme.palette(preset, dark);
                if (mode == 1) c.palette.glass_level = 0;
                try c.beginFrame(640, 440, 2, frame);
                try paintControlLens(c, ui.rect(20, 12, 96, 30), 15, 1, 0.75, 0.3);
                try t.expectEqual(@as(usize, if (mode == 0) 2 else 0), c.scene.items.items.len);
                try paintGlassThumb(c, ui.rect(130, 14, 19, 19), c.palette.accent, 1, -0.5, 1);
                for (c.scene.items.items) |item| try t.expectEqual(0, item.effect);
                try paintFloatingSurface(c, ui.rect(22, 80, 230, 115), 14, true, .liquid);
                try paintFloatingSurface(c, ui.rect(22, 220, 230, 115), 14, false, .composer);
                try paintOverlayGlass(c, ui.rect(30, 54, 120, 84), 14, .dropdown);
                var lenses: usize = 0;
                for (c.scene.items.items) |item| {
                    if (item.effect == 0) continue;
                    lenses += 1;
                    try t.expect(item.i.inner[0] <= 14 * 1.35 * c.scale);
                }
                try t.expectEqual(@as(usize, if (mode == 0) 3 else 0), lenses);
                _ = try c.finishFrame(false);
            }
        }
    }
}

test "liquid buttons emit single SDF shader item with neutral shadows and solid fallback" {
    const t = std.testing;
    const c = try C.init(t.allocator, null);
    defer c.deinit();
    const prior = theme.system_high_contrast;
    defer theme.system_high_contrast = prior;
    var frame: f64 = 1;
    for ([_]bool{ false, true }) |dark| {
        for ([_]ButtonTone{ .glass, .accent, .danger, .subtle, .accent_subtle, .stop }) |tone| {
            frame += 1;
            theme.system_high_contrast = false;
            c.palette = theme.palette(.spring_missive, dark);
            try c.beginFrame(320, 160, 2, frame);
            try paintLiquidButtonEx(c, ui.rect(24, 24, 108, 32), 16, tone, true, false, false, false, 1.0, 0.25, 0.0, .{});
            var lb_count: usize = 0;
            for (c.scene.items.items) |it| {
                try t.expectEqual(@as(u64, 0), it.effect);
                if (it.i.params[0] == 7) {
                    lb_count += 1;
                    try t.expect((it.flags & draw.gpu.liquid_button_batch) != 0);
                } else if (it.i.params[0] == 1) {
                    // Shadows must stay strictly neutral black (no cyan/colored halo bleed).
                    try t.expectEqual(@as(f32, 0), it.i.color[0]);
                    try t.expectEqual(@as(f32, 0), it.i.color[1]);
                    try t.expectEqual(@as(f32, 0), it.i.color[2]);
                }
            }
            try t.expectEqual(@as(usize, 1), lb_count);
            _ = try c.finishFrame(false);
        }
    }
    // Solid fallback when glass_level == 0 emits zero liquid_button shader items.
    c.palette = theme.palette(.spring_missive, false);
    c.palette.glass_level = 0;
    try c.beginFrame(320, 160, 2, frame + 1);
    try paintLiquidButtonEx(c, ui.rect(24, 24, 108, 32), 16, .glass, false, false, false, false, 0, 0, 0, .{});
    for (c.scene.items.items) |it| try t.expect(it.i.params[0] != 7);
    _ = try c.finishFrame(false);
}

test "button roles keep the same material and ink on all themes at every transparency level" {
    const t = std.testing;
    const prior = theme.system_high_contrast;
    defer theme.system_high_contrast = prior;
    for ([_]bool{ false, true }) |dark| {
        var reference = theme.palette(.graphite, dark);
        const primary_ink = buttonInk(reference, .accent, false);
        try t.expectEqual(if (dark) hex(0xf6f6f7) else hex(0x232427), primary_ink);
        try t.expectEqual(buttonInk(reference, .glass, false), primary_ink);
        for ([_]bool{ false, true }) |hc| {
            theme.system_high_contrast = hc;
            for (std.enums.values(theme.Preset)) |preset| {
                var p = theme.palette(preset, dark);
                for ([_]f32{ 0, 0.01, 0.25, 0.6, 0.8, 1 }) |level| {
                    reference.glass_level = level;
                    p.glass_level = level;
                    for (std.enums.values(ButtonTone)) |tone| {
                        const label = buttonInk(p, tone, false);
                        try t.expectEqual(buttonInk(reference, tone, false), label);
                        try t.expectEqual(buttonInk(reference, .glass, true), buttonInk(p, tone, true));
                        for ([_][2]f32{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 } }) |motion| {
                            const style = resolveButtonStyle(p, tone, motion[0], motion[1]);
                            try t.expectEqualDeep(resolveButtonStyle(reference, tone, motion[0], motion[1]), style);
                            if (hc or level == 0) try t.expectEqual(@as(f32, 1), style.top[3]);
                            if (tone == .danger or tone == .stop)
                                try t.expectEqualDeep(resolveButtonStyle(p, .glass, motion[0], motion[1]), style);
                            for ([_]Color{ style.top, style.bottom }) |endpoint| {
                                for ([_]Color{ p.canvas, p.panel_opaque }) |bg|
                                    try t.expect(theme.contrastRatio(label, theme.mix(bg, endpoint, style.top[3])) >= 4.5);
                            }
                        }
                    }
                }
            }
        }
    }
}

test "transparent primary actions keep their hierarchy and follow the glass slider" {
    const t = std.testing;
    const prior = theme.system_high_contrast;
    defer theme.system_high_contrast = prior;
    theme.system_high_contrast = false;
    for ([_]bool{ false, true }) |dark| {
        var p = theme.palette(.nebula, dark);
        const primary = resolveButtonStyle(p, .accent, 0, 0);
        const secondary = resolveButtonStyle(p, .glass, 0, 0);
        const subtle = resolveButtonStyle(p, .subtle, 0, 0);
        try t.expectEqual(alpha(white, if (dark) 0.245 else 0.72), primary.top);
        try t.expectEqual(alpha(white, if (dark) 0.104 else 0.49), secondary.top);
        try t.expectEqual(alpha(white, if (dark) 0.072 else 0.29), subtle.top);
        try t.expect(primary.rim > secondary.rim);
        for ([_]f32{ 0.25, 0.6, 0.8, 1 }) |level| {
            p.glass_level = level;
            for ([_][2]f32{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 } }) |motion| {
                var last: f32 = 1;
                for ([_]ButtonTone{ .accent, .accent_subtle, .glass, .subtle }) |tone| {
                    const opacity = resolveButtonStyle(p, tone, motion[0], motion[1]).top[3];
                    try t.expect(opacity > 0 and opacity < last);
                    last = opacity;
                }
            }
        }
        try t.expect(resolveButtonStyle(p, .accent, 0, 0).top[3] < primary.top[3]);
    }
}

test "transparent primary actions remain legible over protected black and white wallpaper" {
    const t = std.testing;
    const wallpaper = @import("wallpaper.zig");
    const prior = theme.system_high_contrast;
    defer theme.system_high_contrast = prior;
    theme.system_high_contrast = false;
    const area = ui.rect(0, 0, 240, 100);
    var grid: wallpaper.Grid = .{};
    grid.scan(&.{ 0, 0, 0, 255, 255, 255, 255, 255 }, 2, 1);
    for (std.enums.values(theme.Preset)) |preset| {
        for ([_]bool{ false, true }) |dark| {
            var p = theme.palette(preset, dark);
            const frame: wallpaper.Frame = .{ .grid = &grid, .bounds = area, .reference_ink = p.text_subtle };
            const label = buttonInk(p, .accent, false);
            for ([_]f32{ 0, 0.25, 0.6, 0.8, 1 }) |level| {
                p.glass_level = level;
                for (std.enums.values(IslandKind)) |kind| {
                    const protection = frame.minOpacity(area, islandTint(p, kind).rgb, p);
                    const panel = islandFill(p, kind, protection);
                    const bg = theme.mix(if (dark) white else hex(0), panel, panel[3]);
                    for ([_][2]f32{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 } }) |motion| {
                        const style = resolveButtonStyle(p, .accent, motion[0], motion[1]);
                        for ([_]Color{ style.top, style.bottom }) |endpoint|
                            try t.expect(theme.contrastRatio(label, theme.mix(bg, endpoint, style.top[3])) >= 4.5);
                    }
                }
            }
        }
    }
}

test "only the primary face casts a shadow and disabled controls share a quiet fallback" {
    const t = std.testing;
    const c = try C.init(t.allocator, null);
    defer c.deinit();
    const prior = theme.system_high_contrast;
    defer theme.system_high_contrast = prior;
    var frame: f64 = 0;
    for ([_]bool{ false, true }) |hc| {
        theme.system_high_contrast = hc;
        c.palette = theme.palette(.nebula, true);
        for (std.enums.values(ButtonTone)) |tone| {
            for ([_]bool{ false, true }) |disabled| {
                frame += 1;
                try c.beginFrame(320, 120, 2, frame);
                c.focus_visible = true;
                try paintLiquidButtonEx(c, ui.rect(16, 16, 120, 32), 16, tone, true, true, true, disabled, 1, 0, 1, .{});
                const items = c.scene.items.items;
                const shadowed = !hc and tone == .accent and !disabled;
                try t.expectEqual(@as(usize, if (disabled) 1 else if (shadowed) 3 else 2), items.len);
                if (shadowed) try t.expectEqual(@as(f32, 1), items[1].i.params[0]);
                const face = items[items.len - 1].i;
                if (disabled) {
                    try t.expectEqual(idleButtonFill(c.palette), face.color);
                } else {
                    try t.expect(items[0].i.rect[2] > face.rect[2]);
                    try t.expectEqual(buttonInk(c.palette, .glass, false), items[0].i.border);
                }
                try t.expectEqual(!hc and !disabled, face.params[0] == 7);
                _ = try c.finishFrame(false);
            }
        }
    }
}

test "paintFloatingLiquidPill emits real frosted backdropGlassLens and falls back cleanly on solid" {
    const t = std.testing;
    const c = try C.init(t.allocator, null);
    defer c.deinit();
    const prior = theme.system_high_contrast;
    defer theme.system_high_contrast = prior;

    for ([_]bool{ false, true }) |dark| {
        theme.system_high_contrast = false;
        c.palette = theme.palette(.spring_missive, dark);
        try c.beginFrame(320, 120, 2, if (dark) 2 else 1);
        try paintFloatingLiquidPill(c, ui.rect(80, 44, 124, 32), 16, false, false, false, 0, 0, 0, .{});
        var lenses: usize = 0;
        for (c.scene.items.items) |it| {
            if (it.effect == 1) {
                lenses += 1;
                try t.expect(it.blur > 0);
            }
        }
        try t.expectEqual(@as(usize, 1), lenses);
        _ = try c.finishFrame(false);
    }

    // Solid fallback emits zero backdrop lenses.
    c.palette = theme.palette(.spring_missive, false);
    c.palette.glass_level = 0;
    try c.beginFrame(320, 120, 2, 3);
    try paintFloatingLiquidPill(c, ui.rect(80, 44, 124, 32), 16, false, false, false, 0, 0, 0, .{});
    for (c.scene.items.items) |it| try t.expectEqual(@as(u64, 0), it.effect);
    _ = try c.finishFrame(false);
}

test "modal pointer movement leaves selected workbench buttons lit from a fixed direction" {
    const t = std.testing;
    const c = try C.init(t.allocator, null);
    defer c.deinit();
    try c.beginFrame(400, 300, 1, 1);
    try c.pushOverlay(900, true);
    try c.region(900, c.viewport, false, .default);
    const tab = ui.rect(180, 84, 80, 32);
    c.pointer = .{ .x = 230, .y = 100 };
    const right = pointerAim(c, tab, 1, 0);
    c.pointer.x = 190;
    const left = pointerAim(c, tab, 1, 0);
    try t.expect(right.mix > 0 and right.dir[0] > 0 and left.dir[0] < 0);
    c.popOverlay();

    const button = ui.rect(20, 250, 80, 32);
    const initial = pointerAim(c, button, 1, 0);
    c.pointer = .{ .x = 60, .y = 60 };
    try t.expectEqualDeep(initial, pointerAim(c, button, 1, 0));
    _ = try c.finishFrame(false);
}

test "pressed buttons keep headroom-safe press optics without overexposure across themes" {
    const t = std.testing;
    const liquid_mod = @import("liquid.zig");
    const c = try C.init(t.allocator, null);
    defer c.deinit();

    // Rapid repeated clicks must saturate at a restrained cap instead of stacking 3x brightness.
    const btn_r = ui.rect(20, 20, 160, 32);
    var fx = liquid_mod.LightFx{};
    var now: f64 = 1.0;
    for (0..6) |_| {
        fx.triggerPress(btn_r, .{ .x = 100, .y = 36 }, now, true, false);
        _ = fx.step(true, now, 1.0 / 60.0, false);
        now += 0.02;
    }
    const sample_light = fx.sample(btn_r, false);
    const sample_dark = fx.sample(btn_r, true);
    try t.expect(sample_light.glow_power <= 1.151);
    try t.expect(sample_light.light_alpha <= 0.12);
    try t.expect(sample_light.glow_alpha <= 0.15);
    try t.expect(sample_dark.light_alpha <= 0.14);
    try t.expect(sample_dark.glow_alpha <= 0.14);

    // Both button roles keep tight glow/light bounds under pressure.
    var frame: f64 = 1;
    for (std.enums.values(theme.Preset)) |preset| {
        for ([_]bool{ false, true }) |dark| {
            for ([_]ButtonTone{ .accent, .danger }) |tone| {
                c.palette = theme.palette(preset, dark);
                c.palette.glass_level = 0.60;

                frame += 1;
                try c.beginFrame(320, 120, 2, frame);
                try paintLiquidButtonEx(c, btn_r, 16, tone, true, false, false, false, 1.0, 0.0, 0.0, .{});
                var hover_luma: f32 = 0;
                for (c.scene.items.items) |it| {
                    if (it.i.params[0] == 7) {
                        hover_luma = 0.2126 * it.i.color[0] + 0.7152 * it.i.color[1] + 0.0722 * it.i.color[2];
                    }
                }
                _ = try c.finishFrame(false);

                frame += 1;
                try c.beginFrame(320, 120, 2, frame);
                const pressed_light = if (dark) sample_dark else sample_light;
                try paintLiquidButtonEx(c, btn_r, 16, tone, true, true, false, false, 1.0, 0.0, 1.0, pressed_light);
                var found = false;
                for (c.scene.items.items) |it| {
                    if (it.i.params[0] == 7) {
                        found = true;
                        const press_luma = 0.2126 * it.i.color[0] + 0.7152 * it.i.color[1] + 0.0722 * it.i.color[2];
                        try t.expect(press_luma <= hover_luma + 0.001);
                        try t.expect(it.i.uv[3] <= 0.36); // glow_amount restrained
                        try t.expect(it.i.params[1] <= 0.06); // light_alpha restrained
                    }
                }
                try t.expect(found);
                _ = try c.finishFrame(false);
            }
        }
    }
}

test "crystal tab travel lens keeps interior 100% transparent with dome refraction and rim dispersion" {
    const t = std.testing;
    const c = try C.init(t.allocator, null);
    defer c.deinit();
    const prior_hc = theme.system_high_contrast;
    defer theme.system_high_contrast = prior_hc;

    const card = ui.rect(40, 20, 152, 56);
    var frame: f64 = 1;
    for (std.enums.values(theme.Preset)) |preset| {
        for ([_]bool{ false, true }) |dark| {
            frame += 1;
            theme.system_high_contrast = false;
            c.palette = theme.palette(preset, dark);
            c.palette.glass_level = 0.60;
            try c.beginFrame(360, 140, 2, frame);
            try paintCardTravelLens(c, card, 12, 1.0, 0.4);
            var found_lens = false;
            for (c.scene.items.items) |it| {
                if (it.effect == 1) {
                    found_lens = true;
                    try t.expectEqual(@as(f32, 0), it.blur);
                    try t.expectEqual(@as(f32, 0), it.i.color[3]); // 100% transparent interior
                    try t.expectEqual([4]f32{ 0, 1, 1, 1 }, it.i.color2); // exact 1:1 identity tone
                    try t.expect(it.i.border[2] > 0.5); // circular-dome crystal mode
                    try t.expect(it.i.border[3] > 0.20); // spectral chromatic dispersion
                    try t.expect(it.i.inner[1] > it.i.inner[0]); // strong rim bend
                    try t.expect(it.i.inner[1] <= it.i.rect[3] * 0.45); // stays strictly inside lens bounds
                }
            }
            try t.expect(found_lens);
            _ = try c.finishFrame(false);
        }
    }

    // At rest (lift=0), ReduceTransparency (glass_level=0), or HighContrast emits zero backdrop lenses.
    for ([_]struct { lift: f32, gl: f32, hc: bool }{
        .{ .lift = 0, .gl = 0.60, .hc = false },
        .{ .lift = 1, .gl = 0.0, .hc = false },
        .{ .lift = 1, .gl = 0.60, .hc = true },
    }) |case| {
        frame += 1;
        theme.system_high_contrast = case.hc;
        c.palette = theme.palette(.spring_missive, false);
        c.palette.glass_level = case.gl;
        try c.beginFrame(360, 140, 2, frame);
        try paintCardTravelLens(c, card, 12, case.lift, 0);
        try t.expectEqual(@as(usize, 0), c.scene.items.items.len);
        _ = try c.finishFrame(false);
    }
}

test "live glass uses the refracted backdrop for its edge without a painted outline" {
    const t = std.testing;
    const c = try C.init(t.allocator, null);
    defer c.deinit();
    const prior = theme.system_high_contrast;
    defer theme.system_high_contrast = prior;
    theme.system_high_contrast = false;
    var frame: f64 = 0;
    for ([_]bool{ false, true }) |dark| {
        for ([_]f32{ 0.60, 1.0 }) |level| {
            frame += 1;
            c.palette = theme.palette(.spring_missive, dark);
            c.palette.glass_level = level;
            try c.beginFrame(900, 640, 2, frame);
            try paintFloatingSurface(c, ui.rect(32, 470, 792, 118), 14, true, .liquid);
            try paintFloatingSurface(c, ui.rect(32, 220, 792, 118), 14, false, .composer);
            try paintOverlayGlass(c, ui.rect(40, 20, 260, 160), 14, .popover);
            try paintOverlayGlass(c, ui.rect(320, 20, 260, 160), 14, .dropdown);
            try paintFloatingLiquidPill(c, ui.rect(400, 400, 124, 32), 16, false, false, false, 0, 0, 0, .{});
            try paintCrystalTabLensOverlay(c, ui.rect(670, 30, 96, 36), 18, 1, 0);
            var lenses: usize = 0;
            for (c.scene.items.items) |it| {
                if (it.effect == 1) {
                    lenses += 1;
                    try t.expect(it.i.inner[0] > 0 and it.i.inner[1] > 0 and it.i.border[3] > 0);
                    try t.expectEqual(@as(f32, 0), it.i.inner[2]);
                } else {
                    // Only the elevation shadows can accompany a resting lens.
                    try t.expectEqual(@as(f32, 1), it.i.params[0]);
                }
            }
            try t.expectEqual(@as(usize, 6), lenses);
            _ = try c.finishFrame(false);
        }
    }
}

test "conversation headers keep the lens and divider inside the bar across themes and accessibility modes" {
    const t = std.testing;
    const c = try C.init(t.allocator, null);
    defer c.deinit();
    const prior_hc = theme.system_high_contrast;
    defer theme.system_high_contrast = prior_hc;
    const bar = ui.rect(10, 60, 720, 43);
    var frame: f64 = 0;
    for (std.enums.values(theme.Preset)) |preset| {
        for ([_]bool{ false, true }) |dark| {
            for ([_]struct { level: f32, hc: bool = false }{
                .{ .level = 0.60 },
                .{ .level = 1 },
                .{ .level = 0 },
                .{ .level = 0.60, .hc = true },
            }) |mode| {
                theme.system_high_contrast = mode.hc;
                c.palette = theme.palette(preset, dark);
                c.palette.glass_level = mode.level;
                frame += 1;
                try c.beginFrame(1000, 400, 1.25, frame);
                try paintIslandHeaderGlass(c, bar, true);
                const items = c.scene.items.items;
                try t.expectEqual(@as(usize, 2), items.len);
                try t.expectEqual(c.pixels(bar), items[0].i.rect);
                try t.expectEqual(c.pixels(ui.rect(bar.x, bar.bottom() - 1, bar.w, 1)), items[1].i.rect);
                try t.expectEqual(@as(u64, 0), items[1].effect);
                if (mode.hc or mode.level == 0) {
                    try t.expectEqual(@as(u64, 0), items[0].effect);
                    try t.expectEqual(@as(f32, 1), items[0].i.color[3]);
                } else {
                    try t.expectEqual(@as(u64, 1), items[0].effect);
                    try t.expect(items[0].i.border[2] > 0.5 and items[0].i.inner[1] > 0);
                    if (mode.level == 1) {
                        try t.expectApproxEqAbs(9 * c.scale, items[0].blur, 0.0001);
                        try t.expect(items[0].i.color[3] >= 0.329);
                    } else {
                        try t.expect(items[0].blur >= 8 * c.scale);
                        try t.expect(items[0].i.color[3] > 0 and items[0].i.color[3] < 1);
                    }
                }
                _ = try c.finishFrame(false);
            }
        }
    }
}

test "all frosted surfaces emit Liquid Glass backdropGlassLens with crystal dome optics and zero plain blur" {
    const t = std.testing;
    const c = try C.init(t.allocator, null);
    defer c.deinit();
    const prior_hc = theme.system_high_contrast;
    defer theme.system_high_contrast = prior_hc;

    var frame: f64 = 1;
    for ([_]bool{ false, true }) |dark| {
        theme.system_high_contrast = false;
        c.palette = theme.palette(.spring_missive, dark);
        c.palette.glass_level = 0.60;

        // 1. Overlays (.modal, .dropdown, .popover), floating docks (.frosted & .liquid),
        //    floating glass bar, floating liquid pill, scrolling header, and wallpaper-backed island.
        frame += 1;
        c.wallpaper_visible = true;
        try c.beginFrame(800, 600, 2, frame);
        try paintOverlayGlass(c, ui.rect(20, 20, 240, 180), 16, .popover);
        try paintOverlayGlass(c, ui.rect(280, 20, 180, 160), 14, .dropdown);
        try paintOverlayGlass(c, ui.rect(480, 20, 260, 180), 18, .modal);
        try paintFloatingGlass(c, ui.rect(20, 220, 240, 48), 14, true);
        try paintFloatingSurface(c, ui.rect(280, 220, 240, 115), 14, true, .liquid);
        try paintFloatingSurface(c, ui.rect(540, 220, 200, 60), 14, false, .frosted);
        try paintFloatingLiquidPill(c, ui.rect(20, 360, 136, 32), 16, false, false, false, 0, 0, 0, .{});
        try paintIslandHeaderGlass(c, ui.rect(20, 410, 400, 44), true);
        try paintIslandGlass(c, ui.rect(20, 470, 300, 100), 14, .stage);

        var lens_count: usize = 0;
        for (c.scene.items.items) |it| {
            // Never fall back to legacy flat backdropBlur (effect == 2) on frosted UI surfaces.
            try t.expect(it.effect != 2);
            if (it.effect == 1) {
                lens_count += 1;
                try t.expect(it.blur > 0);
                try t.expect(it.i.border[2] > 0.5); // circular-dome crystal Liquid Glass enabled
                try t.expect(it.i.border[3] > 0.15); // spectral rim chromatic dispersion enabled
                try t.expect(it.i.inner[0] > 0 and it.i.inner[1] > it.i.inner[0]);
            }
        }
        try t.expectEqual(@as(usize, 8), lens_count);
        _ = try c.finishFrame(false);

        // 2. Non-wallpaper L1 static island MUST emit zero backdrop passes (AGENTS.md invariant).
        frame += 1;
        c.wallpaper_visible = false;
        try c.beginFrame(800, 600, 2, frame);
        try paintIslandGlass(c, ui.rect(20, 20, 300, 200), 14, .stage);
        for (c.scene.items.items) |it| try t.expectEqual(@as(u64, 0), it.effect);
        _ = try c.finishFrame(false);

        // 3. ReduceTransparency (glass_level = 0) and HighContrast emit zero backdrop lenses.
        for ([_]struct { gl: f32, hc: bool }{
            .{ .gl = 0.0, .hc = false },
            .{ .gl = 0.60, .hc = true },
        }) |fb| {
            frame += 1;
            theme.system_high_contrast = fb.hc;
            c.palette = theme.palette(.spring_missive, dark);
            c.palette.glass_level = fb.gl;
            c.wallpaper_visible = true;
            try c.beginFrame(800, 600, 2, frame);
            try paintOverlayGlass(c, ui.rect(20, 20, 240, 180), 16, .popover);
            try paintOverlayGlass(c, ui.rect(280, 20, 180, 160), 14, .dropdown);
            try paintOverlayGlass(c, ui.rect(480, 20, 260, 180), 18, .modal);
            try paintFloatingGlass(c, ui.rect(20, 220, 240, 48), 14, true);
            try paintFloatingLiquidPill(c, ui.rect(20, 360, 136, 32), 16, false, false, false, 0, 0, 0, .{});
            for (c.scene.items.items) |it| try t.expectEqual(@as(u64, 0), it.effect);
            _ = try c.finishFrame(false);
        }

        // 4. All surfaces covering text retain a diffuse reading surface at 100%.
        frame += 1;
        theme.system_high_contrast = false;
        c.palette = theme.palette(.spring_missive, dark);
        c.palette.glass_level = 1.0;
        c.wallpaper_visible = true;
        try c.beginFrame(800, 600, 2, frame);
        try paintOverlayGlass(c, ui.rect(20, 20, 240, 180), 16, .popover);
        try paintOverlayGlassMinOpacity(c, ui.rect(20, 20, 240, 60), 14, .popover, 0.84);
        try paintOverlayGlass(c, ui.rect(280, 20, 180, 160), 14, .dropdown);
        try paintOverlayGlass(c, ui.rect(480, 20, 260, 180), 18, .modal);
        const overlay_end = c.scene.items.items.len;
        var panels: usize = 0;
        for (c.scene.items.items) |it| {
            if (it.effect == 0) continue;
            try t.expectEqual(@as(u64, 1), it.effect);
            try t.expect(it.blur > 0 and it.i.color[3] > 0);
            try t.expect(it.i.border[2] > 0.5 and it.i.inner[2] == 0);
            panels += 1;
        }
        try t.expectEqual(@as(usize, 4), panels);
        try paintFloatingGlass(c, ui.rect(20, 220, 240, 48), 14, true);
        try paintFloatingSurface(c, ui.rect(280, 220, 240, 115), 14, true, .liquid);
        try paintFloatingSurface(c, ui.rect(540, 220, 200, 60), 14, false, .frosted);
        try paintFloatingLiquidPill(c, ui.rect(20, 360, 136, 32), 16, false, false, false, 0, 0, 0, .{});
        try paintIslandHeaderGlass(c, ui.rect(20, 410, 400, 44), true);
        try paintIslandGlass(c, ui.rect(20, 470, 300, 100), 14, .stage);

        var reading_lenses: usize = 0;
        for (c.scene.items.items[overlay_end..]) |it| {
            try t.expect(it.effect != 2);
            if (it.effect == 1) {
                reading_lenses += 1;
                try t.expect(it.blur > 0 and it.i.color[3] > 0);
                try t.expect(it.i.border[2] > 0.5);
                try t.expect(it.i.border[3] > 0.15);
                try t.expect(it.i.inner[0] > 0 and it.i.inner[1] > it.i.inner[0]);
            }
        }
        try t.expectEqual(@as(usize, 5), reading_lenses);
        _ = try c.finishFrame(false);
    }
}

test "sheets keep a dark scrim, contact shadow and diffuse text separation at maximum transparency" {
    const t = std.testing;
    const c = try C.init(t.allocator, null);
    defer c.deinit();
    const prior = theme.system_high_contrast;
    defer theme.system_high_contrast = prior;
    theme.system_high_contrast = false;
    var frame: f64 = 0;
    for (std.enums.values(theme.Preset)) |preset| {
        for ([_]bool{ false, true }) |dark| {
            c.palette = theme.palette(preset, dark);
            var previous: f32 = 0;
            for ([_]f32{ 0.6, 0.8, 1.0 }) |level| {
                frame += 1;
                c.palette.glass_level = level;
                const dim = modalScrim(c.palette);
                try t.expect(dim[3] > previous and dim[3] >= 0.20);
                try t.expect(@max(dim[0], dim[1], dim[2]) < 0.18);
                previous = dim[3];
                try c.beginFrame(900, 640, 2, frame);
                try paintOverlayGlass(c, ui.rect(30, 40, 840, 560), 14, .modal);
                const items = c.scene.items.items;
                try t.expectEqual(@as(usize, 3), items.len);
                for (items[0..2]) |it| {
                    try t.expectEqual(@as(f32, 1), it.i.params[0]);
                    try t.expect(it.i.color[3] > 0);
                }
                try t.expectEqual(@as(u64, 1), items[2].effect);
                try t.expect(items[2].blur >= 15 * c.scale and items[2].i.color[3] >= 0.49);
                try t.expectEqual(level, c.palette.glass_level);
                _ = try c.finishFrame(false);
            }
        }
    }
}

test "theme pigments and static islands preserve contrast across appearance settings" {
    const t = std.testing;
    for (std.enums.values(theme.Preset)) |preset| {
        for ([_]bool{ false, true }) |dark| {
            var p = theme.palette(preset, dark);
            try t.expect(theme.contrastRatio(p.primary_fg, p.primary_fill) >= 4.5);
            for (0..21) |step| {
                p.glass_level = @as(f32, @floatFromInt(step)) / 20;
                for (std.enums.values(IslandKind)) |kind| {
                    try t.expect(islandFill(p, kind, 0)[3] >= (if (dark) @as(f32, 0.23) else 0.17));
                }
            }
        }
    }
    try t.expectEqual(@as(f32, 0), composerBlur(0));
    try t.expectApproxEqAbs(@as(f32, 7.5), composerBlur(0.6), 0.001);
    try t.expectApproxEqAbs(@as(f32, 6.75), composerBlur(1), 0.001);
}

test "quiet capsules never stack edges or shadows and wallpaper islands never sample the scene" {
    const t = std.testing;
    const c = try C.init(t.allocator, null);
    defer c.deinit();
    for (0..5) |i| {
        c.palette = theme.palette(.spring_missive, i % 2 == 0);
        c.wallpaper_visible = true;
        try c.beginFrame(400, 250, 1, @floatFromInt(i + 1));
        try paintSoftCapsule(c, ui.rect(8, 8, 120, 28), true, false, false, false, false, @as(f32, @floatFromInt(i)) / 4, 0, 0, .{});
        try t.expectEqual(@as(usize, 1), c.scene.items.items.len);
        try t.expect(c.scene.items.items[0].i.params[0] == 7);
        for (std.enums.values(IslandKind)) |k| try paintIslandGlass(c, ui.rect(10, 44, 350, 186), 14, k);
        for (c.scene.items.items) |it| try t.expectEqual(@as(u64, 0), it.effect);
        _ = try c.finishFrame(false);
    }
}

test "Send reversal emits one face and at most one short shadow without sampling the backdrop" {
    const t = std.testing;
    const c = try C.init(t.allocator, null);
    defer c.deinit();
    var frame: f64 = 0;
    for ([_]bool{ false, true }) |dark| {
        c.palette = theme.palette(.velvet_eclipse, dark);
        for ([_]f32{ 0, 0.25, 0.5, 0.75, 1, 0.5, 0.25, 0 }) |charge| {
            frame += 1;
            try c.beginFrame(180, 120, 1, frame);
            const arrow = try paintPrimaryTransition(c, ui.rect(10, 10, 30, 30), .{}, charge, .{});
            const idle = buttonInk(c.palette, .accent, true);
            const active = buttonInk(c.palette, .accent, false);
            try t.expectEqual(active[0..3].*, arrow[0..3].*);
            try t.expectApproxEqAbs(std.math.lerp(idle[3], active[3], charge), arrow[3], 1.0 / 255.0);
            var faces: usize = 0;
            var shadows: usize = 0;
            for (c.scene.items.items) |it| {
                try t.expectEqual(@as(u64, 0), it.effect);
                if (it.i.params[0] == 1) shadows += 1 else faces += 1;
            }
            try t.expectEqual(@as(usize, 1), faces);
            try t.expect(shadows <= 1);
            if (charge == 0) try t.expectEqual(@as(usize, 0), shadows);
            _ = try c.finishFrame(false);
        }
    }
}
