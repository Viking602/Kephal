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
    return alpha(glassSurfaceBase(p), theme.glassTint(base_a, p.glass_level));
}

/// Tier-2 optical silk card fill shared across Settings cards (Go `settingsGlassCardMaterial`: 0.50 light / 0.44 dark).
pub fn glassCardFill(p: Palette) Color {
    return glassTintColor(p, 0.50, 0.44);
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

/// Luminous translucent hover highlight for rows, pills, and icon buttons on glass surfaces (Go `settingsGlassHoverBg`).
pub fn glassHoverBg(p: Palette) Color {
    if (p.glass_level <= 0.005) return p.surface_hover;
    if (p.dark) return alpha(white, 0.085);
    return alpha(white, 0.60);
}

/// Specular hover rim paired with `glassHoverBg` (Go `settingsGlassHoverBorder`).
pub fn glassHoverBorder(p: Palette) Color {
    if (p.glass_level <= 0.005) return p.border_subtle;
    if (p.dark) return alpha(white, 0.15);
    return theme.mix(p.border, white, 0.52);
}

/// Recessed track fill for glass controls (Go `settingsGlassTrackBg`).
pub fn glassTrackBg(p: Palette) Color {
    return glassTintColor(p, 0.34, 0.30);
}

/// Active/selected translucent pill fill (Go `settingsGlassActivePillBg`).
pub fn glassActivePillBg(p: Palette) Color {
    if (p.dark) {
        if (p.preset == .graphite) return alpha(white, 0.13);
        return p.accent_surface;
    }
    return alpha(white, theme.glassTint(0.76, p.glass_level));
}

/// Hover/focus highlight colors for Liquid Glass dropdown and context menus (Go `liquidMenuHighlightColors`).
pub fn liquidMenuHighlightColors(p: Palette) struct { bg: Color, border: Color } {
    return .{
        .bg = theme.mix(glassHoverBg(p), p.accent, 0.12),
        .border = theme.mix(glassHoverBorder(p), p.accent, 0.24),
    };
}

/// Paint a frosted glass row highlight blending between hover and selected states (Go `paintGlassRowHighlight`).
pub fn paintGlassRowHighlight(c: *C, r: Rect, radius: f32, selected_mix: f32, alpha_val: f32) !void {
    const op = std.math.clamp(alpha_val, 0, 1);
    if (r.w <= 0.5 or r.h <= 0.5 or op <= 0.01) return;
    const p = c.palette;
    const rad = @min(radius, @min(r.w, r.h) * 0.5);
    const sm = std.math.clamp(selected_mix, 0, 1);
    const bg = theme.mix(glassHoverBg(p), glassActivePillBg(p), sm);
    const bd = theme.mix(glassHoverBorder(p), alpha(p.accent, 0.32), sm);
    if (p.glass_level > 0.005) {
        const sh: Color = if (sm >= 0.5)
            (if (!p.dark) alpha(p.primary_fill, 0.10) else clear)
        else if (p.dark)
            ink(0, 0.24)
        else
            fade(p.shadow, 0.18);
        if (sh[3] > 0.001) {
            try shadow(c, r, rad, 1, if (sm >= 0.5) 5 else 6, fade(sh, op));
        }
    }
    try c.border(r, rad, fade(bg, op), fade(bd, op), 1);
}

/// Paint the active row highlight for Liquid Glass dropdown and context menus (Go `paintLiquidMenuHighlight`).
pub fn paintLiquidMenuHighlight(c: *C, r: Rect, radius: f32, danger_mix: f32, alpha_val: f32) !void {
    const op = std.math.clamp(alpha_val, 0, 1);
    if (r.w <= 0.5 or r.h <= 0.5 or op <= 0.01) return;
    const p = c.palette;
    const rad = @min(radius, @min(r.w, r.h) * 0.5);
    const dm = std.math.clamp(danger_mix, 0, 1);
    const norm = liquidMenuHighlightColors(p);
    const bg = theme.mix(norm.bg, p.danger_surface, dm);
    const bd = theme.mix(norm.border, alpha(p.danger, 0.28), dm);
    if (p.glass_level > 0.005 and dm < 0.95) {
        const sh = if (p.dark) ink(0, 0.24) else fade(p.shadow, 0.18);
        try shadow(c, r, rad, 1, 6, fade(sh, op * (1 - dm)));
    }
    try c.border(r, rad, fade(bg, op), fade(bd, op), 1);
}

/// MyGo `paintFloatingDockTopCatchlight`: 1px sculpted specular top lip + 1.4px chromatic prism kiss.
pub fn paintFloatingDockTopCatchlight(c: *C, r: Rect, _: f32, alpha_val: f32) !void {
    const p = c.palette;
    const op = std.math.clamp(alpha_val, 0, 1);
    if (p.glass_level <= 0.005 or op <= 0.01 or r.w <= 64 or r.h <= 12) return;
    const inset = @min(r.w * 0.12, 28);
    const spec_a: f32 = (if (p.dark) @as(f32, 0.24) else 0.84) * op;
    const spec = scaleGlassSheen(alpha(white, spec_a), p.glass_level);
    if (spec[3] > 0.001) {
        const span = r.w - inset * 1.3;
        if (span > 4) {
            const q_top = c.pixels(ui.rect(r.x + inset * 0.65, r.y + 0.5, span, 1.0));
            try c.scene.gradient(q_top, 0.5 * c.scale, false, .{ q_top[0], q_top[1], q_top[0] + q_top[2], q_top[1] }, &.{
                stop(0, clear),
                stop(0.16, spec),
                stop(0.65, alpha(spec, spec[3] * 0.72)),
                stop(1, clear),
            });
        }
    }
    if (p.preset == .graphite) return;
    const prism_span = r.w - inset * 2;
    if (prism_span <= 4) return;
    const q_prism = c.pixels(ui.rect(r.x + inset, r.y, prism_span, 1.4));
    const left_col, const right_col, const a1, const a2 = switch (p.preset) {
        .spring_missive => .{ hex(0x248f83), hex(0xcbb27d), (if (p.dark) @as(f32, 0.24) else 0.32) * op, (if (p.dark) @as(f32, 0.28) else 0.42) * op },
        .nebula => .{ p.send_grad[0], p.send_grad[1], (if (p.dark) @as(f32, 0.28) else 0.22) * op, (if (p.dark) @as(f32, 0.28) else 0.22) * op },
        .velvet_eclipse => .{ hex(0xcfa06a), hex(0x9a2e4b), (if (p.dark) @as(f32, 0.28) else 0.24) * op, (if (p.dark) @as(f32, 0.28) else 0.24) * op },
        .glacier_violet => .{ hex(0xdde4f4), hex(0x7c6eb8), (if (p.dark) @as(f32, 0.26) else 0.22) * op, (if (p.dark) @as(f32, 0.28) else 0.24) * op },
        .wonder_horizon => .{ hex(0xd7b7a6), hex(0xc64a9e), (if (p.dark) @as(f32, 0.28) else 0.24) * op, (if (p.dark) @as(f32, 0.28) else 0.24) * op },
        .aurora_slate => .{ hex(0xbbe9f4), hex(0x2b8b84), (if (p.dark) @as(f32, 0.26) else 0.24) * op, (if (p.dark) @as(f32, 0.28) else 0.24) * op },
        .graphite => unreachable,
    };
    const c1 = scaleGlassSheen(alpha(left_col, a1), p.glass_level);
    const c2 = scaleGlassSheen(alpha(right_col, a2), p.glass_level);
    try c.scene.gradient(q_prism, 0.7 * c.scale, false, .{ q_prism[0], q_prism[1], q_prism[0] + q_prism[2], q_prism[1] }, &.{
        stop(0, clear),
        stop(0.20, c1),
        stop(0.80, c2),
        stop(1, clear),
    });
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
        const ga = std.math.clamp(light.glow_alpha * level, 0, 0.72);
        const col = alpha(white, ga);
        try c.scene.gradient(q, rad, true, .{ light.glow_x * c.scale, light.glow_y * c.scale, light.glow_radius * c.scale, 0 }, &.{
            stop(0, col),
            stop(0.45, alpha(white, ga * 0.48)),
            stop(1, clear),
        });
    }
    if (light.light_alpha > 0.002 and light.light_radius > 1) {
        const la = std.math.clamp(light.light_alpha * level, 0, 0.55);
        try c.scene.gradient(q, rad, true, .{ light.light_x * c.scale, light.light_y * c.scale, light.light_radius * c.scale, 0 }, &.{
            stop(0, alpha(white, la)),
            stop(0.55, alpha(white, la * 0.42)),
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

/// Thin glass over an already composited surface using Dinggao's dual-direction Fresnel:
/// crisp pure-white top-left key rim (`dirA`) + luminous sky/accent lower-right caustic
/// bounce (`dirB`) + smooth top dome grazing sheen. Compact controls never trigger blur.
pub fn paintControlLens(c: *C, r: Rect, radius: f32, strength: f32, lean: f32, pressure: f32) !void {
    const p = c.palette;
    if (strength < 0.005 or p.glass_level <= 0.005 or theme.system_high_contrast or @min(r.w, r.h) < 7) return;
    const level = @min(1, p.glass_level / 0.6) * std.math.clamp(strength, 0, 1);
    const held = std.math.clamp(pressure, 0, 1);
    const tilt = std.math.clamp(lean, -1, 1);
    const rad = @min(radius, @min(r.w, r.h) / 2) * c.scale;
    const q = c.pixels(r);
    const width = @max(1, c.scale * (0.92 + 0.34 * held));
    const key = alpha(white, level * (if (p.dark) @as(f32, 0.52) else 0.96));
    const caustic = dinggaoCaustic(p);
    const bounce = alpha(theme.mix(white, caustic, if (p.dark) 0.62 else 0.52), level * (if (p.dark) @as(f32, 0.44) else 0.68));
    const contour = alpha(theme.mix(white, caustic, 0.28), level * (if (p.dark) @as(f32, 0.10) else 0.22));
    const soft = alpha(white, level * (if (p.dark) @as(f32, 0.14) else 0.34));
    try c.scene.conicBorder(q, rad, width, -2.25 + tilt * 0.48, &.{
        stop(0, key),      stop(0.16, soft), stop(0.28, contour), stop(0.40, soft),
        stop(0.5, bounce), stop(0.66, soft), stop(0.78, contour), stop(0.90, soft),
        stop(1, key),
    });
    const intensity = level * (if (p.dark) @as(f32, 0.15) else 0.32) * (1 - 0.28 * held);
    const x = q[0] + q[2] * (0.34 + 0.26 * tilt);
    const reach = @min(q[2] * 0.78, q[3] * 1.95);
    try c.scene.gradient(q, rad, true, .{ x, q[1] - reach * 0.32, reach, 0 }, &.{
        stop(0, alpha(white, intensity)), stop(0.58, alpha(white, intensity * 0.44)), stop(1, alpha(white, 0)),
    });
}

/// Sculpted pill-capsule Liquid Glass surface for Select / Dropdown triggers,
/// matching `GlassSelect` (`rounded-full`, soft floating elevation shadow,
/// frosted translucent interior, crisp outer hairline, 1px inset curved luminous
/// bevel ring, top catchlight, warm lower caustic, and press `LIGHT` + `GLOW`).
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
    if (r.isEmpty()) return;
    const p = c.palette;
    const rad = r.h * 0.5;
    const hot = !disabled and (hovered or open);
    const solid = p.glass_level <= 0.005 or theme.system_high_contrast;
    if (solid) {
        const bg = if (disabled) glassTintColor(p, 0.44, 0.36) else glassControlBg(p, hot);
        const edge = if (focused and c.focus_visible)
            p.focus
        else if (hot)
            p.border_strong
        else
            glassCardBorder(p);
        try c.border(r, rad, bg, edge, if (focused and c.focus_visible) 1.5 else 1);
        return;
    }

    const level = @min(1, p.glass_level / 0.6);
    const lift_k: f32 = if (disabled) 0.45 else if (open) 1.15 else if (hovered) 1.08 else 1.0;
    // 1. Soft pillowy elevation shadow + tight contact shadow (matches GlassSelect on grid).
    if (!disabled) {
        try shadow(c, r, rad, 4.5 * lift_k, 16 * lift_k, if (p.dark) ink(0, 0.34) else ink(0x101824, 0.068));
        try shadow(c, r, rad, 1.0, 3.0, if (p.dark) ink(0, 0.20) else ink(0x101824, 0.040));
    }

    // 2. Translucent frosted glass body with folded upper dome specular wash (zero clip mask).
    if (p.dark) {
        const top_a: f32 = if (disabled) 0.06 else if (hot) 0.21 else 0.17;
        const dome_a: f32 = if (disabled) 0.05 else if (hot) 0.13 else 0.095;
        const mid_a: f32 = if (disabled) 0.04 else if (hot) 0.105 else 0.075;
        const bot_a: f32 = if (disabled) 0.05 else if (hot) 0.14 else 0.10;
        try c.box(r, rad, alpha(p.panel_opaque, theme.glassTint(0.38, p.glass_level)));
        try linear(c, r, rad, 180, &.{
            stop(0, alpha(white, top_a)),
            stop(0.28, alpha(white, dome_a)),
            stop(0.55, alpha(white, mid_a)),
            stop(1, alpha(white, bot_a)),
        });
    } else {
        const top_a = theme.glassTint(if (disabled) 0.56 else if (hot) 0.88 else 0.80, p.glass_level);
        const dome_a = theme.glassTint(if (disabled) 0.46 else if (hot) 0.74 else 0.64, p.glass_level);
        const mid_a = theme.glassTint(if (disabled) 0.40 else if (hot) 0.66 else 0.56, p.glass_level);
        const bot_a = theme.glassTint(if (disabled) 0.46 else if (hot) 0.76 else 0.66, p.glass_level);
        try linear(c, r, rad, 180, &.{
            stop(0, alpha(white, top_a)),
            stop(0.28, alpha(white, dome_a)),
            stop(0.56, alpha(hex(0xf8f9fb), mid_a)),
            stop(1, alpha(hex(0xf2f4f8), bot_a)),
        });
    }

    // 3. Crisp 1px outer hairline + flush inner luminous bevel ring (thick curved glass rim,
    // no double-ring gap, matching `GlassSelect` in both light and dark modes).
    const outer_rim = if (focused and c.focus_visible)
        p.focus
    else if (p.dark)
        alpha(white, if (hot) 0.24 else 0.16)
    else
        ink(0x0f172a, if (hot) 0.125 else 0.092);
    try c.border(r, rad, clear, outer_rim, if (focused and c.focus_visible) 1.5 else 1 / c.scale);

    if (!disabled and r.w > 10 and r.h > 10) {
        const inner = r.inset(.all(0.75));
        const inner_rad = @max(1, inner.h * 0.5);
        const rim_w = @max(1, c.scale * (if (p.dark) @as(f32, 1.1) else 1.55));
        const top_hi = alpha(white, level * (if (p.dark) @as(f32, 0.26) else 0.96));
        if (hot or @abs(lean) > 0.01 or pressure > 0.01) {
            if (open) try paintLiquidAura(c, r, rad, 0.65, dinggaoCaustic(p));
            const side_soft = alpha(white, level * (if (p.dark) @as(f32, 0.10) else 0.48));
            const bot_caustic = alpha(theme.mix(white, dinggaoCaustic(p), if (p.dark) 0.58 else 0.48), level * (if (p.dark) @as(f32, 0.34) else 0.78));
            try c.scene.conicBorder(c.pixels(inner), inner_rad * c.scale, rim_w, -2.25 + lean * 0.38, &.{
                stop(0, top_hi),
                stop(0.24, side_soft),
                stop(0.50, bot_caustic),
                stop(0.76, side_soft),
                stop(1, top_hi),
            });
            const q = c.pixels(r);
            const spec_x = q[0] + q[2] * (0.42 + 0.28 * std.math.clamp(lean, -1, 1));
            const spec_reach = @max(q[2] * 0.55, q[3] * 1.4);
            const spec_a = level * (if (p.dark) @as(f32, 0.065) else 0.18) * 1.35 * (1 - 0.28 * std.math.clamp(pressure, 0, 1));
            try c.scene.gradient(q, rad * c.scale, true, .{ spec_x, q[1] - spec_reach * 0.45, spec_reach, 0 }, &.{
                stop(0, alpha(white, spec_a)),
                stop(0.55, alpha(white, spec_a * 0.38)),
                stop(1, clear),
            });
            const caust_c = alpha(dinggaoCaustic(p), level * (if (p.dark) @as(f32, 0.08) else 0.11));
            const caust_reach = @min(q[2] * 0.65, q[3] * 0.98);
            try c.scene.gradient(q, rad * c.scale, true, .{ q[0] + q[2] * (0.62 + 0.16 * lean), q[1] + q[3] + caust_reach * 0.22, caust_reach, 0 }, &.{
                stop(0, caust_c),
                stop(0.55, alpha(caust_c, caust_c[3] * 0.35)),
                stop(1, clear),
            });
        } else {
            try c.border(inner, inner_rad, clear, alpha(white, level * (if (p.dark) @as(f32, 0.20) else 0.86)), if (p.dark) 1.0 else 1.45);
        }
        if (light.active()) try paintPressLight(c, r, rad, light);
    }
}

pub const ButtonTone = enum { glass, accent, danger, subtle };

/// Global sculpted Liquid Glass button surface (`Get Started`, `Done`, `Copy`, `Liquid`),
/// sharing the same molded dome + flush curved inner bevel + floating shadow + cursor specular +
/// press `LIGHT`/`GLOW` optics as `paintSelectPill`, with zero compositor blur passes (0 FPS idle).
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
    if (r.isEmpty()) return;
    const p = c.palette;
    const rad = @min(radius, @min(r.w, r.h) * 0.5);
    const solid = p.glass_level <= 0.005 or theme.system_high_contrast;
    const alpha_mul: f32 = if (disabled) 0.42 else 1.0;

    if (solid) {
        const bg: Color = switch (tone) {
            .accent => if (disabled) alpha(p.send_grad[0], alpha_mul) else if (pressed) theme.mix(p.send_grad[0], hex(0), 0.10) else if (hovered) theme.mix(p.send_grad[0], white, 0.08) else p.send_grad[0],
            .danger => if (disabled) alpha(p.danger, alpha_mul) else if (pressed) theme.mix(p.danger, hex(0), 0.12) else if (hovered) theme.mix(p.danger, white, 0.08) else p.danger,
            .glass => if (disabled) alpha(p.surface, p.surface[3] * alpha_mul) else if (pressed) p.surface_pressed else if (hovered) p.surface_hover else p.surface_raised,
            .subtle => if (disabled) alpha(p.surface, p.surface[3] * alpha_mul) else if (pressed) p.surface_pressed else if (hovered) p.surface_hover else glassControlBg(p, false),
        };
        const edge: Color = if (focused and c.focus_visible)
            p.focus
        else switch (tone) {
            .accent, .danger => clear,
            .glass, .subtle => if (hovered or pressed) p.border_strong else p.border,
        };
        try c.border(r, rad, bg, edge, if (focused and c.focus_visible) 1.5 else 1 / c.scale);
        return;
    }

    const level = @min(1, p.glass_level / 0.6);
    const q = c.pixels(r);
    const lift_k: f32 = if (disabled) 0.4 else if (pressed) 0.72 else if (hovered) 1.12 else 1.0;

    switch (tone) {
        .accent => {
            var c0 = p.send_grad[0];
            var c1 = p.send_grad[1];
            if (disabled) {
                c0 = alpha(c0, alpha_mul);
                c1 = alpha(c1, alpha_mul);
            } else if (pressed) {
                c0 = theme.mix(c0, hex(0), 0.08);
                c1 = theme.mix(c1, hex(0), 0.08);
            } else if (hovered) {
                c0 = theme.mix(c0, white, 0.10);
                c1 = theme.mix(c1, white, 0.10);
            }
            if (!disabled) {
                try shadow(c, r, rad, 4.0 * lift_k, 14 * lift_k, alpha(p.send_grad[0], if (p.dark) 0.40 else 0.28));
            }
            const dx = @sin(135.0 * std.math.pi / 180.0);
            const dy = -@cos(135.0 * std.math.pi / 180.0);
            const half = (@abs(q[2] * dx) + @abs(q[3] * dy)) / 2;
            const cx = q[0] + q[2] / 2;
            const cy = q[1] + q[3] / 2;
            try c.scene.gradient(q, rad * c.scale, false, .{ cx - dx * half, cy - dy * half, cx + dx * half, cy + dy * half }, &.{
                stop(0, c0),
                stop(1, c1),
            });
            // Folded top dome sheen via rounded-rect gradient (zero clip mask).
            if (!disabled) {
                try linear(c, r, rad, 180, &.{
                    stop(0, alpha(white, 0.26 * level)),
                    stop(0.36, alpha(white, 0.05 * level)),
                    stop(0.52, clear),
                    stop(1, clear),
                });
            }
            const rim_col = if (focused and c.focus_visible) p.focus else alpha(white, (if (hovered) @as(f32, 0.42) else 0.28) * alpha_mul);
            try c.border(r, rad, clear, rim_col, if (focused and c.focus_visible) 1.5 else 1 / c.scale);
            if (!disabled and r.w > 10 and r.h > 10) {
                const inner = r.inset(.all(0.75));
                const inner_rad = @max(1, @min(rad - 0.75, inner.h * 0.5));
                if (hovered or pressed or @abs(lean) > 0.01) {
                    try c.scene.conicBorder(c.pixels(inner), inner_rad * c.scale, @max(1, c.scale * 1.15), -std.math.pi * 0.5 + lean * 0.36, &.{
                        stop(0, alpha(white, 0.56 * level)),
                        stop(0.24, alpha(white, 0.14 * level)),
                        stop(0.50, alpha(white, 0.34 * level)),
                        stop(0.76, alpha(white, 0.14 * level)),
                        stop(1, alpha(white, 0.56 * level)),
                    });
                } else {
                    try c.border(inner, inner_rad, clear, alpha(white, 0.28 * level), 1 / c.scale);
                }
                if (light.active()) try paintPressLight(c, r, rad, light);
            }
        },
        .danger => {
            var fill = p.danger;
            if (disabled) {
                fill = alpha(fill, alpha_mul);
            } else if (pressed) {
                fill = theme.mix(fill, hex(0), 0.10);
            } else if (hovered) {
                fill = theme.mix(fill, white, 0.10);
            }
            if (!disabled) {
                try shadow(c, r, rad, 3.5 * lift_k, 12 * lift_k, alpha(p.danger, if (p.dark) 0.38 else 0.24));
            }
            try c.box(r, rad, fill);
            if (!disabled) {
                try linear(c, r, rad, 180, &.{
                    stop(0, alpha(white, 0.22 * level)),
                    stop(0.42, clear),
                    stop(1, clear),
                });
            }
            try c.border(r, rad, clear, if (focused and c.focus_visible) p.focus else alpha(white, 0.24 * alpha_mul), if (focused and c.focus_visible) 1.5 else 1 / c.scale);
            if (!disabled and light.active()) try paintPressLight(c, r, rad, light);
        },
        .glass, .subtle => {
            const subtle = tone == .subtle;
            if (!disabled and (!subtle or hovered)) {
                const sh_scale: f32 = if (subtle) 0.55 else 1.0;
                try shadow(c, r, rad, 3.5 * lift_k * sh_scale, 12 * lift_k * sh_scale, if (p.dark) ink(0, 0.28 * sh_scale) else ink(0x101824, 0.068 * sh_scale));
            }
            const hot = !disabled and (hovered or pressed);
            if (p.dark) {
                const base_a: f32 = if (subtle) 0.22 else 0.38;
                const top_a: f32 = if (disabled) 0.05 else if (pressed) 0.21 else if (hovered) 0.19 else if (subtle) 0.10 else 0.15;
                const mid_a: f32 = if (disabled) 0.03 else if (pressed) 0.12 else if (hovered) 0.10 else if (subtle) 0.05 else 0.075;
                const bot_a: f32 = if (disabled) 0.04 else if (pressed) 0.15 else if (hovered) 0.13 else if (subtle) 0.06 else 0.10;
                try c.box(r, rad, alpha(p.panel_opaque, theme.glassTint(base_a, p.glass_level) * alpha_mul));
                try linear(c, r, rad, 180, &.{
                    stop(0, alpha(white, top_a)),
                    stop(0.38, alpha(white, mid_a)),
                    stop(1, alpha(white, bot_a)),
                });
            } else {
                const k: f32 = if (subtle) 0.78 else 1.0;
                const top_b: f32 = if (disabled) 0.50 else if (pressed) 0.90 else if (hovered) 0.86 else 0.78;
                const mid_b: f32 = if (disabled) 0.36 else if (pressed) 0.74 else if (hovered) 0.68 else 0.58;
                const bot_b: f32 = if (disabled) 0.42 else if (pressed) 0.82 else if (hovered) 0.76 else 0.66;
                const top_a = theme.glassTint(top_b * k, p.glass_level);
                const mid_a = theme.glassTint(mid_b * k, p.glass_level);
                const bot_a = theme.glassTint(bot_b * k, p.glass_level);
                try linear(c, r, rad, 180, &.{
                    stop(0, alpha(white, top_a)),
                    stop(0.40, alpha(hex(0xf8f9fb), mid_a)),
                    stop(1, alpha(hex(0xf1f3f7), bot_a)),
                });
            }
            const outer_rim = if (focused and c.focus_visible)
                p.focus
            else if (p.dark)
                alpha(white, if (hot) 0.24 else if (subtle) 0.11 else 0.16)
            else
                ink(0x0f172a, if (hot) 0.125 else if (subtle) 0.065 else 0.090);
            try c.border(r, rad, clear, outer_rim, if (focused and c.focus_visible) 1.5 else 1 / c.scale);

            if (!disabled and r.w > 10 and r.h > 10) {
                const inner = r.inset(.all(0.75));
                const inner_rad = @max(1, @min(rad - 0.75, inner.h * 0.5));
                const rim_k: f32 = if (subtle and !hot) 0.72 else 1.0;
                if (hot or @abs(lean) > 0.01 or pressure > 0.01) {
                    if (!subtle and (hovered or pressed)) try paintLiquidAura(c, r, rad, if (pressed) 0.72 else 0.48, dinggaoCaustic(p));
                    const rim_w = @max(1, c.scale * (if (p.dark) @as(f32, 1.1) else 1.5));
                    const top_hi = alpha(white, level * rim_k * (if (p.dark) @as(f32, 0.34) else 0.96));
                    const side_soft = alpha(white, level * rim_k * (if (p.dark) @as(f32, 0.09) else 0.46));
                    const bot_hi = alpha(theme.mix(white, dinggaoCaustic(p), if (p.dark) 0.58 else 0.48), level * rim_k * (if (p.dark) @as(f32, 0.32) else 0.78));
                    try c.scene.conicBorder(c.pixels(inner), inner_rad * c.scale, rim_w, -2.25 + lean * 0.38, &.{
                        stop(0, top_hi),
                        stop(0.24, side_soft),
                        stop(0.50, bot_hi),
                        stop(0.76, side_soft),
                        stop(1, top_hi),
                    });
                    const spec_x = q[0] + q[2] * (0.42 + 0.28 * std.math.clamp(lean, -1, 1));
                    const spec_reach = @max(q[2] * 0.55, q[3] * 1.4);
                    const spec_a = level * rim_k * (if (p.dark) @as(f32, 0.065) else 0.17) * 1.35 * (1 - 0.28 * std.math.clamp(pressure, 0, 1));
                    try c.scene.gradient(q, rad * c.scale, true, .{ spec_x, q[1] - spec_reach * 0.45, spec_reach, 0 }, &.{
                        stop(0, alpha(white, spec_a)),
                        stop(0.55, alpha(white, spec_a * 0.36)),
                        stop(1, clear),
                    });
                } else {
                    try c.border(inner, inner_rad, clear, alpha(white, level * rim_k * (if (p.dark) @as(f32, 0.18) else 0.84)), if (p.dark) 1.0 else 1.35);
                }
                if (light.active()) try paintPressLight(c, r, rad, light);
            }
        },
    }
}

/// Sculpted pill-capsule Liquid Glass search bar surface (`Search · 捏出清除`),
/// matching the circular pinch-off `×` droplet in `w.searchClearAt`.
pub fn paintSearchPill(c: *C, r: Rect, hovered: bool, focused: bool) !void {
    if (r.isEmpty()) return;
    const p = c.palette;
    const rad = r.h * 0.5;
    if (p.glass_level <= 0.005 or theme.system_high_contrast) {
        const bg = if (focused) p.surface_raised else p.surface;
        const edge = if (focused) p.focus else if (hovered) p.border_strong else p.border;
        try c.border(r, rad, bg, edge, if (focused) 1.25 else 1 / c.scale);
        return;
    }
    const level = @min(1, p.glass_level / 0.6);
    const lift_k: f32 = if (focused) 1.12 else if (hovered) 1.05 else 0.92;
    try shadow(c, r, rad, 3.0 * lift_k, 11 * lift_k, if (p.dark) ink(0, 0.26) else ink(0x101824, 0.058));
    if (p.dark) {
        try c.box(r, rad, alpha(p.panel_opaque, theme.glassTint(if (focused) 0.44 else 0.34, p.glass_level)));
        try linear(c, r, rad, 180, &.{
            stop(0, alpha(white, if (focused) 0.13 else 0.095)),
            stop(0.5, alpha(white, if (focused) 0.08 else 0.055)),
            stop(1, alpha(white, if (focused) 0.11 else 0.08)),
        });
    } else {
        try linear(c, r, rad, 180, &.{
            stop(0, alpha(white, theme.glassTint(if (focused) 0.84 else 0.72, p.glass_level))),
            stop(0.55, alpha(hex(0xf8f9fb), theme.glassTint(if (focused) 0.74 else 0.60, p.glass_level))),
            stop(1, alpha(hex(0xf2f4f8), theme.glassTint(if (focused) 0.80 else 0.68, p.glass_level))),
        });
    }
    const edge = if (focused)
        alpha(p.accent, if (p.dark) 0.72 else 0.65)
    else if (p.dark)
        alpha(white, if (hovered) 0.22 else 0.14)
    else
        ink(0x0f172a, if (hovered) 0.12 else 0.085);
    try c.border(r, rad, clear, edge, if (focused) 1.25 / c.scale else 1 / c.scale);
    if (r.w > 10 and r.h > 10) {
        const inner = r.inset(.all(0.75));
        const inner_rad = @max(1, inner.h * 0.5);
        try c.border(inner, inner_rad, clear, alpha(white, level * (if (p.dark) @as(f32, 0.18) else 0.84)), if (p.dark) 1.0 else 1.25);
    }
}

/// Full control lens optics: rim catchlight + top specular + subtle warm bottom
/// caustic + press-point `LIGHT`/`GLOW`.
pub fn paintControlOptics(c: *C, r: Rect, radius: f32, strength: f32, lean: f32, pressure: f32, light: @import("liquid.zig").LightSample) !void {
    try paintControlLens(c, r, radius, strength, lean, pressure);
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

/// The known track colour is carried through the thumb as it lifts. A
/// bright rim and lower reflection remain legible on either side of the fill.
pub fn paintGlassThumb(c: *C, r: Rect, tint: Color, lift: f32, lean: f32, opacity: f32) !void {
    if (r.isEmpty()) return;
    const p = c.palette;
    const rad = @min(r.w, r.h) / 2;
    const u = std.math.clamp(lift, 0, 1);
    const op = std.math.clamp(opacity, 0, 1);
    const solid_thumb = theme.system_high_contrast or p.glass_level <= 0.005;
    if (!solid_thumb and u > 0.04) {
        try paintLiquidAura(c, r, rad, u * 0.72 * op, theme.mix(tint, dinggaoCaustic(p), 0.45));
    }
    try shadow(c, r, rad, 1 + u * 3, 1.8 + 4.2 * u, ink(0, (if (p.dark) @as(f32, 0.42) else 0.20) * op));
    if (solid_thumb) return c.border(r, rad, alpha(white, op), fade(p.border_strong, op), 1 / c.scale);
    const through = @min(1, p.glass_level / 0.6) * u;
    const caust = theme.mix(tint, dinggaoCaustic(p), 0.48);
    const edge = theme.mix(hex(0xe9ebef), caust, 0.36 * through);
    try linear(c, r, rad, 175, &.{
        stop(0, alpha(white, op)),
        stop(0.24, alpha(white, (1 - 0.42 * through) * op)),
        stop(0.58, alpha(theme.mix(white, caust, 0.18 * through), (1 - 0.92 * through) * op)),
        stop(0.86, alpha(edge, (0.64 + 0.28 * u) * op)),
        stop(1, alpha(theme.mix(white, caust, 0.35 * through), op)),
    });
    try paintControlLens(c, r, rad, op, lean, u);
}

/// Tie the bending band to the curvature of the glass. A broad planar
/// centre keeps labels readable even on a large sheet over moving content.
fn shapeLens(lens: *theme.GlassMaterial, radius: f32, scale: f32, depth: f32) void {
    const bezel = @min(lens.lens[0], @max(6, radius * 1.35) * scale);
    lens.lens[0] = bezel;
    lens.lens[1] = bezel * depth;
    lens.lens[3] = @max(1, 0.85 * scale);
}

pub fn paintLiquidGlassBevel(c: *C, r: Rect, radius: f32, prominent: bool) !void {
    const level = std.math.clamp(c.palette.glass_level, 0, 1);
    if (r.w <= 8 or r.h <= 8 or level <= 0.005) return;
    const mult = if (level <= 0.60) level / 0.60 else 1 + 0.18 * (level - 0.60) / 0.40;
    const sheen: f32 = if (c.palette.dark) (if (prominent) @as(f32, 0.070) else 0.046) else if (prominent) @as(f32, 0.33) else 0.23;
    const spec: f32 = if (c.palette.dark) (if (prominent) @as(f32, 0.27) else 0.19) else if (prominent) @as(f32, 0.94) else 0.85;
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
    return if (p.dark) ink(0, 0.58) else ink(0x121826, 0.14);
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
        .spring_missive => if (d) .{ 0.76, 0.76, 0.82, 0.80 } else .{ 0.74, 0.74, 0.80, 0.78 },
        .nebula => if (d) .{ 0.72, 0.74, 0.80, 0.78 } else .{ 0.70, 0.70, 0.78, 0.74 },
        .graphite => if (d) .{ 0.76, 0.76, 0.80, 0.80 } else .{ 0.74, 0.72, 0.76, 0.76 },
        .velvet_eclipse, .glacier_violet, .wonder_horizon, .aurora_slate => if (d) .{ 0.72, 0.74, 0.79, 0.77 } else .{ 0.72, 0.72, 0.78, 0.76 },
    };
    return .{ .rgb = colors[@backingInt(kind)], .opacity = opacities[@backingInt(kind)] };
}

fn islandBorder(p: Palette, kind: IslandKind) Color {
    const level = std.math.clamp(p.glass_level, 0, 1);
    if (level <= 0.005) return p.border;
    const base_alpha: f32 = if (p.dark)
        (if (kind == .toolbar) 0.13 else 0.12)
    else switch (p.preset) {
        .graphite => switch (kind) {
            .toolbar => 0.66,
            .sidebar => 0.62,
            .stage => 0.68,
            .right_island => 0.66,
        },
        else => switch (kind) {
            .toolbar => 0.72,
            .sidebar => 0.68,
            .stage => 0.74,
            .right_island => 0.72,
        },
    };
    const rim = alpha(white, base_alpha);
    if (level < 0.6) return theme.mix(p.border, rim, level / 0.6);
    const boost: f32 = if (p.dark) 0.04 else 0.06;
    return alpha(rim, @min(0.94, base_alpha + boost * (level - 0.6) / 0.4));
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
    try shadow(c, r, radius, sh_y, sh_blur, lift);
    const s = Surface{ .c = c, .r = r, .radius = radius };
    if (p.glass_level <= 0.005) {
        const solid = if (stage and p.preset == .nebula and !p.dark) hex(0xf7f5fd) else alpha(tint.rgb, 1);
        try c.border(r, radius, solid, p.border, 1);
        if (stage and p.preset == .spring_missive) {
            if (p.dark) {
                try s.wash(0.94, 0.94, 0.44, 360, &.{ stop(0, ink(0x6f7ee8, 0.13)), stop(0.45, ink(0xe48ba4, 0.075)), stop(0.74, ink(0x6f7ee8, 0)) });
                try s.glow(0.08, 0.04, 0.38, 300, ink(0x29b2a1, 0.11), 0.68);
            } else {
                try s.wash(0.94, 0.94, 0.48, 420, &.{ stop(0, ink(0x7484ec, 0.095)), stop(0.44, ink(0xe78fa8, 0.06)), stop(0.74, ink(0x7484ec, 0)) });
                try s.glow(0.08, 0.04, 0.42, 340, ink(0x52dec9, 0.09), 0.70);
            }
        }
        return;
    }
    const fill = alpha(tint.rgb, theme.glassTint(tint.opacity, p.glass_level));
    if (c.wallpaper_visible and fill[3] < 1) try c.scene.backdropBlur(c.pixels(r), radius * c.scale, theme.glassBlur(8, p.glass_level) * c.scale);
    try c.box(r, radius, fill);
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
    try c.border(r, radius, clear, islandBorder(p, kind), 1);
    if (p.glass_level > 0.005 and !theme.system_high_contrast and r.w > 24 and r.h > 24) {
        // Molded inner specular cushion rim (`apple-glass-split-sidebar` thick glass wall feel).
        const cushion = r.inset(.all(1.0));
        const lvl = @min(1, p.glass_level / 0.6);
        try c.border(cushion, @max(1, radius - 1.0), clear, alpha(white, lvl * (if (p.dark) @as(f32, 0.055) else 0.42)), 1 / c.scale);
    }
    if (stage or right_is) {
        try paintLiquidGlassBevel(c, r, radius, false);
    } else {
        // Frosted glass sheen for Topbar & Sidebar without corner radial wash bleed
        const level = std.math.clamp(p.glass_level, 0, 1);
        const mult = if (level <= 0.60) level / 0.60 else 1 + 0.18 * (level - 0.60) / 0.40;
        try paintGlassOpticalSheen(c, r, radius, fade(alpha(white, if (p.dark) 0.044 else 0.26), mult), fade(alpha(white, if (p.dark) 0.13 else 0.78), mult));
    }
}

/// Translucent Liquid Glass header bar for the main stage (regular Chat & Bot headers).
/// When `live_glass` is true and transparency is enabled, emits a quarter-resolution
/// (`down=4`, `blur >= 8px`) retained `backdropGlassLens` so scrolled messages frost
/// smoothly behind the header while keeping GPU cost flat (0 blur passes at rest or
/// when only the composer/bottom updates, and ~1/16th pixel area during scroll),
/// paired with a luminous inner edge catchlight, crisp 1px bottom divider hairline,
/// and a soft 7px downward scroll-lip shadow (`conv-scroll-lip`).
pub fn paintIslandHeaderGlass(c: *C, r: Rect, scroll_y: f64, live_glass: bool) !void {
    if (r.isEmpty()) return;
    const p = c.palette;
    const base = islandTint(p, .stage).rgb;
    const tint_rgb = p.toolbar;

    if (p.glass_level <= 0.005) {
        try c.box(r, 0, alpha(base, 1));
    } else if (live_glass) {
        const q = c.pixels(r);
        // Theme-matched translucent tint (using `p.toolbar`, matching the Workspace right-island
        // header and top command bar) without white-bleaching tone lift so the theme's own
        // atmospheric wash (e.g. FireFly mint/warm parchment) shines faithfully through the glass.
        const tint_a: f32 = if (p.preset == .graphite)
            (if (p.dark) @as(f32, 0.36) else 0.34)
        else if (p.dark)
            0.28
        else
            0.24;
        const fill = alpha(tint_rgb, theme.glassTint(tint_a, p.glass_level));
        var lens = theme.regularGlass(p, @min(q[2], q[3]), c.scale, fill, 0.56, clear);
        // Guarantee physical blur >= 8px so Scene.backdrop always runs at quarter-resolution
        // (down=4, 1/16th pixels) across 100%..200% DPI without GPU spikes during scroll.
        lens.blur = @max(@as(f32, 8.0), theme.glassBlur(5.5, p.glass_level) * c.scale);
        lens.lens[0] = @min(lens.lens[0], 10 * c.scale);
        lens.lens[1] = lens.lens[0] * 0.65;
        lens.lens[2] = 0;
        // Preserve authentic theme luminance & chroma (no white-out lift in light mode).
        lens.tone = if (p.dark) .{ 0.02, 0.98, 1.0, 1.14 } else .{ 0.0, 1.0, 1.0, 1.12 };
        try c.scene.backdropGlassLens(q, 0, lens);
    } else {
        try c.box(r, 0, alpha(tint_rgb, theme.glassTint(if (p.dark) 0.38 else 0.44, p.glass_level)));
    }

    if (p.glass_level > 0.005 and r.h > 2) {
        const lip_glint = scaleGlassSheen(alpha(white, if (p.dark) 0.06 else 0.26), p.glass_level);
        if (lip_glint[3] > 0.001) {
            try c.box(ui.rect(r.x, r.bottom() - 2, r.w, 1), 0, lip_glint);
        }
    }
    const scroll_k: f32 = if (scroll_y > 1.0) @floatCast(std.math.clamp((scroll_y - 1.0) / 14.0, 0.0, 1.0)) else 0;
    const divider = if (scroll_k > 0.01)
        theme.mix(p.border_subtle, p.border, 0.35 * scroll_k)
    else
        p.border_subtle;
    try c.box(ui.rect(r.x, r.bottom() - 1, r.w, 1), 0, divider);

    if (scroll_k > 0.01) {
        const lip_col = if (p.dark) ink(0, 0.24 * scroll_k) else ink(0x141a24, 0.055 * scroll_k);
        if (lip_col[3] > 0.001) {
            try linear(c, ui.rect(r.x, r.bottom(), r.w, 7), 0, 180, &.{
                stop(0, lip_col),
                stop(1, clear),
            });
        }
    }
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
    if (p.dark) return alpha(white, 0.16);
    return ink(switch (p.preset) {
        .spring_missive => 0x243034,
        .nebula => 0x221a52,
        .graphite => 0x181e2a,
        .velvet_eclipse => 0x3e254d,
        .glacier_violet => 0x2a436e,
        .wonder_horizon => 0x4f6a7e,
        .aurora_slate => 0x243d78,
    }, 0.11);
}
pub fn floatingDockGlassShadow(p: Palette) Color {
    if (p.dark) return ink(0, 0.46);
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
    return paintFloatingSurface(c, r, radius, elevated, .frosted);
}
pub fn paintFloatingSurface(c: *C, r: Rect, radius: f32, elevated: bool, material: enum { frosted, liquid }) !void {
    if (r.isEmpty()) return;
    const p = c.palette;
    const tint = floatingDockGlassTint(p, elevated);
    try shadow(c, r, radius, 8, 28, floatingDockGlassShadow(p));
    if (theme.system_high_contrast) return c.border(r, radius, alpha(tint, 1), p.border_strong, 1);
    var fill = alpha(tint, theme.glassTint(tint[3], p.glass_level));
    if (fill[3] < 1) {
        if (material == .liquid) {
            const q = c.pixels(r);
            var lens = theme.regularGlass(p, @min(q[2], q[3]), c.scale, fill, 0.68, clear);
            // Keep text behind the editor soft without losing the shapes of passing messages.
            // Use >= 4.75 DIP so 2x Retina reaches the quarter-resolution (d=4) blur tier
            // even at high glass_level (theme.glassBlur scales down to 0.85x at level=1.0).
            lens.blur = theme.glassBlur(if (elevated) 5.5 else 4.75, p.glass_level) * c.scale;
            shapeLens(&lens, radius, c.scale, 1.25);
            try c.scene.backdropGlassLens(q, radius * c.scale, lens);
            fill = clear;
        } else {
            try c.scene.backdropBlur(c.pixels(r), radius * c.scale, theme.glassBlur(std.math.clamp(@min(r.w, r.h) * 0.10, 3, 20), p.glass_level) * c.scale);
        }
    }
    try c.border(r, radius, fill, floatingDockGlassBorder(p), 1);
    try paintLiquidGlassBevel(c, r, radius, elevated);
}

fn overlayPaneBlur(m: f32, clarity: f32, level: f32) f32 {
    const t = std.math.clamp((m - 100) / 100, 0, 1);
    const weight = t * t * (3 - 2 * t);
    const k = theme.glassClarity(clarity, level);
    const at = if (k <= 0.5) std.math.lerp(@as(f32, 10), 5, k * 2) else std.math.lerp(@as(f32, 5), 2, 2 * k - 1);
    const cap = std.math.lerp(@as(f32, 10), at, weight);
    return @min(@max(m * 0.035, 1), cap);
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
    const p = c.palette;
    const sh_y: f32 = if (kind == .modal) 28 else 16;
    const sh_blur: f32 = if (kind == .modal) 84 else 40;
    const solid = p.glass_level <= 0.005 or theme.system_high_contrast;
    const fixed_sample = kind != .modal and !solid;
    if (!fixed_sample) try shadow(c, r, radius, sh_y, sh_blur, liquidGlassShadow(p));
    const surface = if (kind == .modal) theme.settingsSheetBase(p) else p.panel_opaque;
    if (solid) return c.border(r, radius, alpha(surface, 1), p.border_strong, 1);
    const q = c.pixels(r);
    const ref_r = sample_bounds orelse r;
    const ref_q = c.pixels(ref_r);
    const short = @min(ref_q[2], ref_q[3]);
    if (kind == .modal) {
        var sheet = theme.settingsGlass(p, short, c.scale);
        shapeLens(&sheet, radius, c.scale, 1.35);
        try c.scene.backdropGlassLens(q, radius * c.scale, sheet);
        try c.border(r, radius, clear, liquidGlassBorder(p), 1);
        try paintLiquidGlassBevel(c, r, radius, true);
        return;
    }
    // 1:1 with MyGo `liquidDropdownMaterial` / `liquidPopoverMaterial` + `plugins/glass/glass.go`:
    // translucent tint (0.34 light / 0.38 dark, Graphite 0.40/0.44 * 0.88 shader factor) + crisp
    // clarity-scaled liquid lens refraction so underlying content visibly shines through menus.
    const base: f32 = if (p.preset == .graphite)
        (if (p.dark) @as(f32, 0.44) else 0.40)
    else if (p.dark)
        0.38
    else
        0.34;
    const clarity: f32 = if (kind == .dropdown) 0.52 else 0.44;
    const tint_a = @max(min_opacity, @min(theme.glassTint(base, p.glass_level) * 0.88, 1));
    var lens = theme.regularGlass(p, short, c.scale, alpha(surface, tint_a), clarity, clear);
    shapeLens(&lens, radius, c.scale, 1.55);
    lens.blur = overlayPaneBlur(short / c.scale, clarity, p.glass_level) * c.scale;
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
        try shadow(c, r, radius, sh_y, sh_blur, liquidGlassShadow(p));
    } else try c.scene.backdropGlassLens(q, radius * c.scale, lens);
    try c.border(r, radius, clear, liquidGlassBorder(p), 1);
    const l = std.math.clamp(p.glass_level, 0, 1);
    const mult = if (l <= 0.60) l / 0.60 else 1 + 0.18 * (l - 0.60) / 0.40;
    const sheen_top: f32 = (if (p.dark) @as(f32, 0.055) else 0.28) * 0.65 * mult;
    const spec_edge: f32 = @min(sheen_top * 2.2, 0.82);
    try paintGlassOpticalSheen(c, r, radius, alpha(white, sheen_top), alpha(white, spec_edge));
}

pub const ChoiceTrack = struct { bg: Color, rim: Color };

/// MyGo `glassChoiceTrackColors`: frosted recessed capsule track harmonized to the active theme.
pub fn choiceTrackColors(p: Palette) ChoiceTrack {
    if (p.glass_level <= 0.005) {
        return .{ .bg = p.surface_pressed, .rim = p.border };
    }
    if (p.dark) {
        return .{
            .bg = alpha(white, 0.075),
            .rim = alpha(white, 0.12),
        };
    }
    return switch (p.preset) {
        .spring_missive => .{
            .bg = ink(0x443e32, 0.085),
            .rim = alpha(white, 0.62),
        },
        .nebula => .{
            .bg = ink(0x30246c, 0.075),
            .rim = alpha(white, 0.62),
        },
        .graphite => .{
            .bg = ink(0x161a22, 0.072),
            .rim = alpha(white, 0.50),
        },
        .velvet_eclipse => .{
            .bg = ink(0x3e254d, 0.08),
            .rim = alpha(white, 0.62),
        },
        .glacier_violet => .{
            .bg = ink(0x2a436e, 0.08),
            .rim = alpha(white, 0.64),
        },
        .wonder_horizon => .{
            .bg = ink(0x523050, 0.08),
            .rim = alpha(white, 0.62),
        },
        .aurora_slate => .{
            .bg = ink(0x1c4252, 0.08),
            .rim = alpha(white, 0.64),
        },
    };
}

/// Reconstruct the local track through a crystal Dinggao liquid lens (`motion-segmented-capsule`):
/// soft radial ambient aura, cool crystalline translucency, top-left dome sheen, and
/// dual-direction white/caustic Fresnel rim — zero compositor blur splits.
pub fn paintRaisedPill(c: *C, r: Rect, radius: f32, lift: f32, lean: f32, opacity: f32) !void {
    const p = c.palette;
    const strength = lift * @min(1, p.glass_level / 0.6);
    const op = std.math.clamp(opacity, 0, 1);
    const caust = dinggaoCaustic(p);
    if (strength > 0.02) {
        try paintLiquidAura(c, r, radius, strength * 0.92 * op, caust);
    }
    // Keep resting pill softly anchored at both ends so landing is completely seamless.
    try paintLiquidActivePillMotion(c, r, radius, op * (1 - 0.58 * strength), 0, lean, 0);
    if (strength < 0.01) return;
    const a = op * strength;
    const cool = theme.mix(white, caust, 0.34);
    const sh_col = if (p.dark) ink(0, 0.30 * a) else alpha(theme.mix(hex(0x0f172a), caust, 0.36), 0.15 * a);
    try shadow(c, r, radius, 3.0, 9.5, sh_col);
    try linear(c, r, radius, 162 + lean * 12, &.{
        stop(0, alpha(white, a * (if (p.dark) @as(f32, 0.32) else 0.66))),
        stop(0.18, alpha(cool, a * (if (p.dark) @as(f32, 0.18) else 0.26))),
        stop(0.48, alpha(white, a * (if (p.dark) @as(f32, 0.04) else 0.08))),
        stop(0.78, alpha(cool, a * (if (p.dark) @as(f32, 0.14) else 0.18))),
        stop(0.93, alpha(caust, a * (if (p.dark) @as(f32, 0.26) else 0.28))),
        stop(1, alpha(theme.mix(white, caust, 0.30), a * (if (p.dark) @as(f32, 0.28) else 0.56))),
    });
    try paintControlLens(c, r, radius, a * 0.95, lean, lift * 0.72);
}

pub fn paintLiquidActivePill(c: *C, r: Rect, radius: f32, alpha_value: f32) !void {
    return paintLiquidActivePillMotion(c, r, radius, alpha_value, 0, 0, 0);
}

pub fn paintLiquidActivePillLean(c: *C, r: Rect, radius: f32, alpha_value: f32, lean: f32) !void {
    return paintLiquidActivePillMotion(c, r, radius, alpha_value, @abs(lean), lean, lean);
}

/// Dinggao-inspired Liquid Glass active pill for navigation lists, sidebars, settings rails,
/// and segmented controls:
/// - At rest: molded translucent crystal cushion + dual-direction white/caustic Fresnel rim.
/// - In motion (`motion > 0.01`): blooms a soft diffused radial ambient aura, opens optical
///   crystal translucency, sweeps a diagonal specular glass sheen across its surface
///   (`apple-glass-calendar-lens`), and rotates the white/cyan-accent Fresnel rim — unmistakable
///   Liquid Glass optics while keeping icons and text 100% razor-sharp!
pub fn paintLiquidActivePillMotion(c: *C, r: Rect, radius: f32, alpha_value: f32, motion: f32, lean: f32, sheen: f32) !void {
    const op = std.math.clamp(alpha_value, 0, 1);
    if (r.w <= 4 or r.h <= 4 or op <= 0.01) return;
    const rad = @min(radius, @min(r.w, r.h) / 2);
    const p = c.palette;
    if (p.glass_level <= 0.005 or theme.system_high_contrast) {
        const selected = p.sidebar_row_selected;
        const bg = if (p.dark) alpha(theme.mix(p.panel_opaque, selected, selected[3]), 1) else if (p.preset == .graphite) hex(0xeaedf1) else white;
        const rim = if (p.dark) p.border_strong else switch (p.preset) {
            .spring_missive => ink(0x25a999, 0.34),
            .nebula => ink(0x7c3aed, 0.30),
            .graphite => hex(0xb8bdc6),
            .velvet_eclipse => ink(0x9a2e4b, 0.32),
            .glacier_violet => ink(0x7c6eb8, 0.32),
            .wonder_horizon => ink(0xc64a9e, 0.30),
            .aurora_slate => ink(0x2b8b84, 0.32),
        };
        return c.border(r, rad, fade(bg, op), fade(rim, op), 1);
    }
    const m = std.math.clamp(motion, 0, 1);
    const caust = dinggaoCaustic(p);
    // 1. Soft diffused radial ambient aura (subtle at rest, glowing cleanly during liquid glide).
    if (m > 0.015) {
        try paintLiquidAura(c, r, rad, m * 0.90 * op, caust);
    }

    const colors: [4]Color = switch (p.preset) {
        .spring_missive => if (p.dark) .{ ink(0x38b2a4, 0.22 * op), ink(0x4ac2b2, 0.11 * op), ink(0xcbb27d, 0.15 * op), ink(0xdaf6f0, 0.26 * op) } else .{ alpha(white, 0.78 * op), ink(0xe2f7f3, 0.62 * op), ink(0xfdfbf4, 0.84 * op), alpha(white, 0.94 * op) },
        .nebula => if (p.dark) .{ ink(0x8b5cf6, 0.25 * op), ink(0x38bdf8, 0.13 * op), ink(0xba9cff, 0.18 * op), ink(0xe8e2ff, 0.26 * op) } else .{ alpha(white, 0.78 * op), ink(0xeee8ff, 0.60 * op), ink(0xe7f8ff, 0.80 * op), alpha(white, 0.94 * op) },
        .graphite => if (p.dark) .{ alpha(white, 0.14 * op), ink(0xcee0e0, 0.09 * op), ink(0xf4f8fc, 0.15 * op), alpha(white, 0.24 * op) } else .{ alpha(white, 0.90 * op), ink(0xf3f7fb, 0.80 * op), alpha(white, 0.96 * op), ink(0x161a22, 0.08 * op) },
        .velvet_eclipse => if (p.dark) .{ ink(0xcfa06a, 0.23 * op), ink(0x9a2e4b, 0.17 * op), ink(0x5c3670, 0.16 * op), ink(0xf2dcc2, 0.26 * op) } else .{ alpha(white, 0.78 * op), ink(0xf9e8ec, 0.62 * op), ink(0xfbf1e6, 0.82 * op), alpha(white, 0.94 * op) },
        .glacier_violet => if (p.dark) .{ ink(0x7c6eb8, 0.25 * op), ink(0x3b5d96, 0.16 * op), ink(0xdde4f4, 0.15 * op), ink(0xdde4f4, 0.28 * op) } else .{ alpha(white, 0.78 * op), ink(0xece9fb, 0.62 * op), ink(0xe6f1fd, 0.82 * op), alpha(white, 0.94 * op) },
        .wonder_horizon => if (p.dark) .{ ink(0xc64a9e, 0.24 * op), ink(0xd7b7a6, 0.15 * op), ink(0x4f6a7e, 0.16 * op), ink(0xf4dceb, 0.26 * op) } else .{ alpha(white, 0.78 * op), ink(0xf8e7f3, 0.62 * op), ink(0xf7ede7, 0.82 * op), alpha(white, 0.94 * op) },
        .aurora_slate => if (p.dark) .{ ink(0x2b8b84, 0.25 * op), ink(0xbbe9f4, 0.14 * op), ink(0x243d78, 0.18 * op), ink(0xc9f0f8, 0.27 * op) } else .{ alpha(white, 0.78 * op), ink(0xe2f6f5, 0.62 * op), ink(0xe5f2fd, 0.82 * op), alpha(white, 0.94 * op) },
    };
    // 2. Floating liquid shadow (expands gently during transit, tinted subtly by caustic).
    const lift_scale = std.math.clamp(r.h / 40, 0.55, 1) * (1 + 0.35 * m);
    if (p.dark) {
        try shadow(c, r, rad, 3 * lift_scale, 9.5 * lift_scale, ink(0, (0.32 + 0.12 * m) * op));
        try c.box(r, rad, alpha(white, (0.04 + 0.03 * m) * op));
        try linear(c, r, rad, 118 + lean * 12, &.{
            stop(0, fade(colors[0], 1 - 0.18 * m)),
            stop(0.56, fade(colors[1], 1 - 0.30 * m)),
            stop(1, fade(theme.mix(colors[2], caust, 0.28 * m), 1)),
        });
    } else {
        const sh_col = alpha(theme.mix(hex(0x162436), caust, 0.34), (0.105 + 0.055 * m) * op);
        try shadow(c, r, rad, 3 * lift_scale, 9.5 * lift_scale, sh_col);
        try shadow(c, r, rad, 1, 2.5, ink(0x121822, (0.045 + 0.02 * m) * op));
        // While gliding, center becomes airier and crystal-clear while bottom-right catches caustic light.
        try linear(c, r, rad, 118 + lean * 12, &.{
            stop(0, fade(colors[0], 1 - 0.16 * m)),
            stop(0.54, fade(colors[1], 1 - 0.34 * m)),
            stop(1, fade(theme.mix(colors[2], caust, 0.22 * m), 1 - 0.10 * m)),
        });
    }

    // 3. Molded liquid glass inner depth + travelling diagonal specular sheen while gliding.
    if (m > 0.015) {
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
        // Lower-right liquid caustic bloom inside the curved rim (`fresnelB` glow).
        const caust_a = m * op * (if (p.dark) @as(f32, 0.24) else 0.22);
        const cr = @max(q[2] * 0.38, q[3] * 1.25);
        try c.scene.gradient(q, rad * c.scale, true, .{ q[0] + q[2] * (0.72 + 0.12 * lean), q[1] + q[3] + cr * 0.15, cr, 0 }, &.{
            stop(0, alpha(caust, caust_a)),
            stop(0.55, alpha(caust, caust_a * 0.35)),
            stop(1, clear),
        });
    }

    // 4. Crisp outer optical contour + Dinggao dual-direction white/caustic Fresnel rim.
    const rim_col = if (m > 0.015) theme.mix(colors[3], alpha(white, if (p.dark) 0.48 else 0.98), m * 0.65) else colors[3];
    try c.border(r, rad, clear, rim_col, 1 / c.scale);
    try paintControlLens(c, r, rad, op * (0.85 + 0.15 * m), lean, 0.18 + 0.55 * m);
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
                try paintOverlayGlass(c, ui.rect(30, 54, 120, 84), 14, .dropdown);
                var lenses: usize = 0;
                for (c.scene.items.items) |item| {
                    if (item.effect == 0) continue;
                    lenses += 1;
                    try t.expect(item.i.inner[0] <= 14 * 1.35 * c.scale);
                }
                try t.expectEqual(@as(usize, if (mode == 0) 2 else 0), lenses);
                _ = try c.finishFrame(false);
            }
        }
    }
}
