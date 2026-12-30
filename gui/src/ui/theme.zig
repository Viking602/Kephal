const std = @import("std");
pub const Color = [4]f32;
pub fn rgb(r: u8, g: u8, b: u8) Color {
    return rgba(r, g, b, 1);
}
pub fn rgba(r: u8, g: u8, b: u8, a: f32) Color {
    return .{ unit(r), unit(g), unit(b), quantize(a) };
}
fn unit(v: u8) f32 {
    return @as(f32, @floatFromInt(v)) / 255;
}
fn quantize(x: f32) f32 {
    @setEvalBranchQuota(12000);
    return @round(std.math.clamp(x, 0, 1) * 255) / 255;
}
pub fn hex(v: u24) Color {
    return rgb(@truncate(v >> 16), @truncate(v >> 8), @truncate(v));
}
pub fn withAlpha(c: Color, alpha: f32) Color {
    return .{ c[0], c[1], c[2], quantize(alpha) };
}
pub fn mix(a: Color, b: Color, t: f32) Color {
    var c: Color = undefined;
    for (&c, a, b) |*v, x, y| v.* = quantize(std.math.lerp(x, y, std.math.clamp(t, 0, 1)));
    return c;
}
/// Interpolate translucent layers in premultiplied space. A bright panel
/// transitioning to a faint dark wash must not flash gray halfway through.
pub fn mixSurface(a: Color, b: Color, t: f32) Color {
    if (t <= 0) return a;
    if (t >= 1) return b;
    const opacity = std.math.lerp(a[3], b[3], t);
    if (opacity == 0) return @splat(0);
    return withAlpha(mix(a, b, t * b[3] / opacity), opacity);
}
pub fn premul(c: Color) Color {
    return .{ c[0] * c[3], c[1] * c[3], c[2] * c[3], c[3] };
}
pub const Preset = enum {
    spring_missive,
    nebula,
    graphite,
    velvet_eclipse,
    glacier_violet,
    wonder_horizon,
    aurora_slate,
    pub fn label(self: Preset) []const u8 {
        return switch (self) {
            .spring_missive => "FireFly",
            .nebula => "Nebula Glass",
            .graphite => "Graphite",
            .velvet_eclipse => "Velvet Eclipse",
            .glacier_violet => "Glacier Violet",
            .wonder_horizon => "Wonder Horizon",
            .aurora_slate => "Aurora Slate",
        };
    }
    pub fn id(self: Preset) []const u8 {
        return switch (self) {
            .spring_missive => "spring-missive",
            .nebula => "nebula-glass",
            .graphite => "graphite",
            .velvet_eclipse => "velvet-eclipse",
            .glacier_violet => "glacier-violet",
            .wonder_horizon => "wonder-horizon",
            .aurora_slate => "aurora-slate",
        };
    }
};
pub const Palette = struct {
    preset: Preset,
    dark: bool,
    glass_level: f32 = 0.60,
    wallpaper_blur: f32 = 0.25,
    wallpaper_clarity: f32 = 0.50,
    canvas: Color,
    bg2: Color,
    toolbar: Color,
    toolbar_border: Color,
    sidebar: Color,
    sidebar_border: Color,
    sidebar_control: Color,
    sidebar_row_hover: Color = undefined,
    sidebar_row_selected: Color = undefined,
    surface: Color,
    surface_raised: Color,
    panel_opaque: Color,
    surface_hover: Color = undefined,
    surface_selected: Color = undefined,
    surface_pressed: Color = undefined,
    selection_edge: Color = undefined,
    border: Color,
    border_subtle: Color,
    border_strong: Color,
    text: Color,
    text_muted: Color,
    text_subtle: Color,
    multiplier_text: Color,
    icon_muted: Color,
    accent: Color,
    accent_fill: Color,
    accent_fg: Color,
    accent2: Color,
    accent2_fill: Color,
    primary: Color,
    primary_fill: Color,
    primary_fg: Color,
    primary_hover: Color,
    primary_pressed: Color,
    message_surface: Color,
    message_border: Color,
    code_bg: Color,
    code_border: Color,
    success: Color,
    warning: Color,
    warning_fill: Color,
    danger: Color,
    info: Color,
    terminal_bg: Color,
    terminal_fg: Color,
    shadow: Color,
    ultra_grad: [3]Color,
    focus_grad: [3]Color,
    send_grad: [2]Color,
    /// The theme swatch and small session indicators share this solid ink.
    /// Running text can use a darker shade for legibility on light glass.
    marker: Color = undefined,
    run_accent: Color,
    ok_text: Color,
    diff_add: Color,
    diff_del: Color,
    fail_accent: Color,
    wait_accent: Color,
    highlight_bg: Color,
    selection_bg: Color = undefined,
    accent_surface: Color = undefined,
    success_surface: Color = undefined,
    warning_surface: Color = undefined,
    danger_surface: Color = undefined,
    info_surface: Color = undefined,
    focus: Color = undefined,
    terminal_cursor: Color = undefined,
    inline_code_fg: Color = undefined,
    inline_code_bg: Color = undefined,
    inline_code_border: Color = undefined,
    trace_bar_bg: Color = undefined,
    trace_bar_border: Color = undefined,

    /// Token colors shared by chat code blocks and the typography preview.
    pub fn codeInk(p: *const Palette, kind: @import("rich").syntax.TokenKind) Color {
        return switch (kind) {
            .keyword, .diff_hunk => p.accent2,
            .type_name, .func => p.info,
            .string, .diff_add => p.ok_text,
            .number, .property => p.wait_accent,
            .comment => p.text_subtle,
            .diff_del => p.fail_accent,
            else => p.text,
        };
    }
};
// Accessed only by the UI thread. Settings and workbench resolve palettes independently.
pub threadlocal var system_high_contrast: bool = false;

/// Shared DIP width for keyboard rings and focused input borders.
pub fn focusRingWidth() f32 {
    return if (system_high_contrast) 2 else 1.5;
}

/// A translucent tint keeps section rules visible on glass and opaque panels.
pub fn dividerColor(p: Palette) Color {
    if (system_high_contrast) return withAlpha(p.text, 0.48);
    if (p.dark) return rgba(255, 255, 255, 0.15);
    return switch (p.preset) {
        .graphite => rgba(22, 26, 34, 0.15),
        .spring_missive => rgba(42, 46, 54, 0.16),
        .nebula => rgba(34, 26, 82, 0.15),
        .velvet_eclipse => rgba(62, 37, 77, 0.16),
        .glacier_violet => rgba(42, 67, 110, 0.16),
        .wonder_horizon => rgba(79, 54, 92, 0.16),
        .aurora_slate => rgba(28, 58, 78, 0.16),
    };
}

/// A reading well is backed by a known pigment. Surface tokens can be
/// translucent white washes (or an opaque graphite) and must keep their alpha.
pub const SurfaceRole = enum { column, rail, inset, keycap, section };
pub fn surfaceFor(p: Palette, role: SurfaceRole) Color {
    if (system_high_contrast) return p.panel_opaque;
    return switch (role) {
        .column, .rail => if (p.dark)
            withAlpha(p.panel_opaque, 0.74)
        else
            withAlpha(p.surface, if (role == .column) 0.62 else 0.55),
        .inset => if (p.dark) p.surface else withAlpha(p.surface, 0.50),
        .keycap => if (p.dark) p.surface else withAlpha(p.surface, 0.72),
        .section => withAlpha(p.text, if (p.dark) 0.024 else 0.017),
    };
}

/// A parent transition attenuates the source, including its existing alpha.
pub fn fade(c: Color, opacity: f32) Color {
    return withAlpha(c, c[3] * std.math.clamp(opacity, 0, 1));
}

pub fn settingsSheetBase(p: Palette) Color {
    return if (p.dark) p.panel_opaque else if (p.preset == .graphite) hex(0xf8f9fb) else p.canvas;
}

/// Bound the light end of a white-label gradient even when it sits over
/// white. A weighted RGB norm is a cheap conservative estimate for sRGB.
pub fn whiteLabelFill(base: Color, opacity: f32) Color {
    const rms = @sqrt(0.2126 * base[0] * base[0] + 0.7152 * base[1] * base[1] + 0.0722 * base[2] * base[2]);
    const ceiling = 1 - 0.588 / @max(0.60, opacity);
    if (rms <= ceiling) return base;
    return mix(hex(0), base, ceiling / rms);
}

pub fn palette(preset: Preset, dark: bool) Palette {
    var p = (if (dark) dark_palettes else light_palettes)[@backingInt(preset)];
    // Row feedback stays neutral on every preset. Accent is reserved for
    // indicators and focus. Text-range selection has its own color below.
    const neutral = if (dark) hex(0xffffff) else hex(0x191a1e);
    const gain: f32 = if (system_high_contrast) 1.5 else 1;
    p.surface_hover = withAlpha(neutral, gain * (if (dark) @as(f32, 0.085) else 0.06));
    p.surface_selected = withAlpha(neutral, gain * (if (dark) @as(f32, 0.125) else 0.10));
    p.surface_pressed = withAlpha(neutral, gain * (if (dark) @as(f32, 0.17) else 0.145));
    p.selection_edge = withAlpha(neutral, if (system_high_contrast) 0.68 else 0.18);
    p.sidebar_row_hover = p.surface_hover;
    p.sidebar_row_selected = p.surface_selected;
    const t: f32 = if (dark) 0.14 else 0.10;
    p.marker = switch (preset) {
        .nebula => if (dark) p.run_accent else hex(0x8B5CF6),
        // Velvet's dark primary is also the amber waiting indicator.
        .velvet_eclipse => if (dark) p.run_accent else p.primary,
        else => p.primary,
    };
    if (p.primary_fg[0] > 0.95) p.primary_fill = whiteLabelFill(p.primary_fill, 1);
    p.accent_surface = mix(p.canvas, p.accent_fill, t);
    p.success_surface = mix(p.canvas, p.success, t);
    p.warning_surface = mix(p.canvas, p.warning_fill, t);
    p.danger_surface = mix(p.canvas, p.danger, t);
    p.info_surface = mix(p.canvas, p.info, t);
    p.focus = withAlpha(p.accent, 0.75);
    p.terminal_cursor = p.accent;
    const code_tint = if (preset == .spring_missive)
        (if (dark) rgb(79, 226, 205) else rgb(36, 179, 162))
    else
        p.accent;
    const trace_tint = if (preset == .spring_missive and !dark) code_tint else p.run_accent;
    p.inline_code_fg = if (preset == .spring_missive and dark) hex(0x84C6BD) else p.accent;
    p.inline_code_bg = withAlpha(code_tint, if (dark) 0.11 else 0.095);
    p.inline_code_border = withAlpha(code_tint, 0.22);
    p.trace_bar_bg = withAlpha(trace_tint, if (dark) 0.08 else 0.065);
    p.trace_bar_border = withAlpha(trace_tint, 0.16);
    p.selection_bg = switch (preset) {
        .graphite => if (dark) rgba(110, 146, 200, 0.28) else rgba(56, 78, 112, 0.22),
        .nebula => if (dark) rgba(96, 165, 250, 0.34) else rgba(79, 129, 255, 0.25),
        .spring_missive => if (dark) rgba(96, 165, 250, 0.32) else rgba(59, 130, 246, 0.24),
        .velvet_eclipse => if (dark) rgba(207, 160, 106, 0.30) else rgba(154, 46, 75, 0.20),
        .glacier_violet => if (dark) rgba(124, 110, 184, 0.34) else rgba(124, 110, 184, 0.22),
        .wonder_horizon => if (dark) rgba(198, 74, 158, 0.32) else rgba(198, 74, 158, 0.20),
        .aurora_slate => if (dark) rgba(43, 139, 132, 0.34) else rgba(43, 139, 132, 0.22),
    };
    if (system_high_contrast) {
        p.marker = mix(p.marker, p.text, 0.25);
        p.border = mix(p.border, p.text, 0.40);
        p.border_subtle = mix(p.border_subtle, p.text, 0.30);
        p.text_muted = mix(p.text_muted, p.text, 0.35);
        p.text_subtle = mix(p.text_subtle, p.text, 0.24);
        p.multiplier_text = mix(p.multiplier_text, p.text, 0.24);
        p.focus = p.text;
    }
    return p;
}
const dark_palettes = [7]Palette{
    .{
        .preset = .spring_missive,
        .dark = true,
        .canvas = hex(0x121626),
        .bg2 = hex(0x161D32),
        .toolbar = rgba(18, 23, 39, 0.78),
        .toolbar_border = rgba(255, 255, 255, 0.08),
        .sidebar = rgba(17, 22, 37, 0.88),
        .sidebar_border = rgba(255, 255, 255, 0.075),
        .sidebar_control = rgba(255, 255, 255, 0.055),
        .surface = rgba(255, 255, 255, 0.05),
        .surface_raised = rgba(255, 255, 255, 0.08),
        .panel_opaque = hex(0x181E32),
        .border = rgba(255, 255, 255, 0.09),
        .border_subtle = rgba(255, 255, 255, 0.055),
        .border_strong = rgba(203, 178, 125, 0.18),
        .text = hex(0xE1E1DC),
        .text_muted = hex(0xB1BACD),
        .text_subtle = hex(0xA1ADC4),
        .multiplier_text = hex(0xA1ADC4),
        .icon_muted = hex(0x9EA8BE),
        .accent = hex(0x4AC2B2),
        .accent_fill = hex(0x248F83),
        .accent_fg = hex(0xFFFFFF),
        .accent2 = hex(0xCBB27D),
        .accent2_fill = hex(0xBA9F68),
        .primary = hex(0x4AC2B2),
        .primary_fill = hex(0x248F83),
        .primary_fg = hex(0xFFFFFF),
        .primary_hover = hex(0x2DA496),
        .primary_pressed = hex(0x1D7A70),
        .message_surface = rgba(36, 143, 131, 0.14),
        .message_border = rgba(74, 194, 178, 0.22),
        .code_bg = rgba(11, 14, 24, 0.72),
        .code_border = rgba(255, 255, 255, 0.09),
        .success = hex(0x4CC39B),
        .warning = hex(0xDFBA78),
        .warning_fill = hex(0xCCA561),
        .danger = hex(0xDF7690),
        .info = hex(0x8391E8),
        .terminal_bg = rgba(10, 13, 22, 0.88),
        .terminal_fg = hex(0xDFE5F2),
        .shadow = rgba(0, 0, 0, 0.52),
        .ultra_grad = .{ hex(0x7583DC), hex(0xD4859D), hex(0xCBB27D) },
        .focus_grad = .{ hex(0x248F83), hex(0xCBB27D), hex(0x7583DC) },
        .send_grad = .{ hex(0x1E8C80), hex(0x34A99B) },
        .run_accent = hex(0x4AC2B2),
        .ok_text = hex(0x4CC39B),
        .diff_add = hex(0x4CC39B),
        .diff_del = hex(0xDF7690),
        .fail_accent = hex(0xDF7690),
        .wait_accent = hex(0xDFBA78),
        .highlight_bg = rgba(74, 194, 178, 0.13),
    },
    .{
        .preset = .nebula,
        .dark = true,
        .canvas = hex(0x110E24),
        .bg2 = hex(0x0C1426),
        .toolbar = rgba(17, 14, 36, 0.30),
        .toolbar_border = rgba(255, 255, 255, 0.10),
        .sidebar = rgba(255, 255, 255, 0.055),
        .sidebar_border = rgba(255, 255, 255, 0.10),
        .sidebar_control = rgba(255, 255, 255, 0.06),
        .surface = rgba(255, 255, 255, 0.06),
        .surface_raised = rgba(255, 255, 255, 0.09),
        .panel_opaque = rgb(20, 16, 44),
        .border = rgba(255, 255, 255, 0.10),
        .border_subtle = rgba(255, 255, 255, 0.07),
        .border_strong = rgba(255, 255, 255, 0.18),
        .text = hex(0xE5E1F2),
        .text_muted = hex(0xBBB3D4),
        .text_subtle = hex(0xA59CBF),
        .multiplier_text = hex(0xA59CBF),
        .icon_muted = hex(0xB2A9CB),
        .accent = hex(0x22D3EE),
        .accent_fill = hex(0x22D3EE),
        .accent_fg = hex(0xFFFFFF),
        .accent2 = hex(0xF472B6),
        .accent2_fill = hex(0xF472B6),
        .primary = hex(0x8B5CF6),
        .primary_fill = hex(0x8B5CF6),
        .primary_fg = hex(0xFFFFFF),
        .primary_hover = hex(0x9B72F8),
        .primary_pressed = hex(0x7C3AED),
        .message_surface = rgba(139, 92, 246, 0.28),
        .message_border = rgba(255, 255, 255, 0.15),
        .code_bg = rgba(8, 6, 20, 0.55),
        .code_border = rgba(255, 255, 255, 0.10),
        .success = hex(0x34D399),
        .warning = hex(0xFBBF24),
        .warning_fill = hex(0xFBBF24),
        .danger = hex(0xFB7185),
        .info = hex(0x22D3EE),
        .terminal_bg = rgba(6, 5, 16, 0.78),
        .terminal_fg = hex(0xC9D3EE),
        .shadow = rgba(0, 0, 0, 0.65),
        .ultra_grad = .{ hex(0x8B5CF6), hex(0xF472B6), hex(0xFBBF24) },
        .focus_grad = .{ hex(0x8B5CF6), hex(0x22D3EE), hex(0xF472B6) },
        .send_grad = .{ hex(0x8B5CF6), hex(0x22D3EE) },
        .run_accent = hex(0xA78BFA),
        .ok_text = hex(0x34D399),
        .diff_add = hex(0x34D399),
        .diff_del = hex(0xFB7185),
        .fail_accent = hex(0xF87171),
        .wait_accent = hex(0xFBBF24),
        .highlight_bg = rgba(167, 139, 250, 0.16),
    },
    .{
        .preset = .graphite,
        .dark = true,
        .canvas = hex(0x1E2026),
        .bg2 = hex(0x111317),
        .toolbar = hex(0x1B1D23),
        .toolbar_border = rgba(255, 255, 255, 0.12),
        .sidebar = hex(0x17191F),
        .sidebar_border = rgba(255, 255, 255, 0.11),
        .sidebar_control = rgba(255, 255, 255, 0.065),
        .surface = hex(0x24272F),
        .surface_raised = hex(0x2C2F38),
        .panel_opaque = hex(0x22252C),
        .border = rgba(255, 255, 255, 0.105),
        .border_subtle = rgba(255, 255, 255, 0.062),
        .border_strong = rgba(255, 255, 255, 0.19),
        .text = hex(0xEFF1F5),
        .text_muted = hex(0xB6BCC7),
        .text_subtle = hex(0xA2A8B5),
        .multiplier_text = hex(0xA2A8B5),
        .icon_muted = hex(0x9EA5B2),
        .accent = hex(0xD8DCE4),
        .accent_fill = hex(0xBCC2CE),
        .accent_fg = hex(0x15171C),
        .accent2 = hex(0xA5ACB8),
        .accent2_fill = hex(0x8B929F),
        .primary = hex(0xEFF1F5),
        .primary_fill = hex(0xE6E9EF),
        .primary_fg = hex(0x16181D),
        .primary_hover = hex(0xF7F8FA),
        .primary_pressed = hex(0xD4D8E0),
        .message_surface = hex(0x2A2D36),
        .message_border = rgba(255, 255, 255, 0.12),
        .code_bg = hex(0x16181D),
        .code_border = rgba(255, 255, 255, 0.09),
        .success = hex(0x6EC6A2),
        .warning = hex(0xD6B66F),
        .warning_fill = hex(0xC4A255),
        .danger = hex(0xDB8D89),
        .info = hex(0xA6B7CC),
        .terminal_bg = hex(0x13151A),
        .terminal_fg = hex(0xE7EAEF),
        .shadow = rgba(0, 0, 0, 0.50),
        .ultra_grad = .{ hex(0x78808F), hex(0xCBB073), hex(0xE5E8EE) },
        .focus_grad = .{ hex(0x7B8290), hex(0xD8DCE4), hex(0x585E6B) },
        .send_grad = .{ hex(0x383C46), hex(0x4F5563) },
        .run_accent = hex(0xA5B4C8),
        .ok_text = hex(0x6FBF9A),
        .diff_add = hex(0x6FBF9A),
        .diff_del = hex(0xD88A86),
        .fail_accent = hex(0xD88A86),
        .wait_accent = hex(0xD4B46A),
        .highlight_bg = rgba(255, 255, 255, 0.09),
    },
    .{
        .preset = .velvet_eclipse,
        .dark = true,
        .canvas = hex(0x0F0A10),
        .bg2 = hex(0x1D1220),
        .toolbar = rgba(17, 11, 19, 0.78),
        .toolbar_border = rgba(255, 242, 232, 0.09),
        .sidebar = rgba(15, 10, 17, 0.88),
        .sidebar_border = rgba(255, 242, 232, 0.08),
        .sidebar_control = rgba(255, 242, 232, 0.055),
        .surface = rgba(255, 244, 236, 0.055),
        .surface_raised = rgba(255, 244, 236, 0.09),
        .panel_opaque = hex(0x160E18),
        .border = rgba(255, 242, 232, 0.095),
        .border_subtle = rgba(255, 242, 232, 0.055),
        .border_strong = rgba(207, 160, 106, 0.24),
        .text = hex(0xEFE7E2),
        .text_muted = hex(0xC6B3B8),
        .text_subtle = hex(0xA89199),
        .multiplier_text = hex(0xA89199),
        .icon_muted = hex(0xB49FA7),
        .accent = hex(0xCFA06A),
        .accent_fill = hex(0xB5844E),
        .accent_fg = hex(0x120A0E),
        .accent2 = hex(0xD87093),
        .accent2_fill = hex(0x9A2E4B),
        .primary = hex(0xE0B27C),
        .primary_fill = hex(0xA83656),
        .primary_fg = hex(0xFFFFFF),
        .primary_hover = hex(0xBC4264),
        .primary_pressed = hex(0x8D2A45),
        .message_surface = rgba(154, 46, 75, 0.22),
        .message_border = rgba(207, 160, 106, 0.26),
        .code_bg = rgba(10, 7, 10, 0.76),
        .code_border = rgba(207, 160, 106, 0.13),
        .success = hex(0x5BC49B),
        .warning = hex(0xE0B27C),
        .warning_fill = hex(0xCFA06A),
        .danger = hex(0xEA6D8B),
        .info = hex(0xA78CD9),
        .terminal_bg = rgba(10, 7, 10, 0.90),
        .terminal_fg = hex(0xEFE7E2),
        .shadow = rgba(0, 0, 0, 0.58),
        .ultra_grad = .{ hex(0xCFA06A), hex(0x9A2E4B), hex(0x6D4585) },
        .focus_grad = .{ hex(0xCFA06A), hex(0x9A2E4B), hex(0x5B3870) },
        .send_grad = .{ hex(0xB87E45), hex(0x9A2E4B) },
        .run_accent = hex(0xE5ADCD),
        .ok_text = hex(0x5BC49B),
        .diff_add = hex(0x5BC49B),
        .diff_del = hex(0xEA6D8B),
        .fail_accent = hex(0xEA6D8B),
        .wait_accent = hex(0xE0B27C),
        .highlight_bg = rgba(229, 173, 205, 0.14),
    },
    .{
        .preset = .glacier_violet,
        .dark = true,
        .canvas = hex(0x0D101D),
        .bg2 = hex(0x141C32),
        .toolbar = rgba(13, 16, 29, 0.78),
        .toolbar_border = rgba(221, 228, 244, 0.095),
        .sidebar = rgba(11, 14, 26, 0.88),
        .sidebar_border = rgba(221, 228, 244, 0.085),
        .sidebar_control = rgba(221, 228, 244, 0.055),
        .surface = rgba(221, 228, 244, 0.055),
        .surface_raised = rgba(221, 228, 244, 0.09),
        .panel_opaque = hex(0x121628),
        .border = rgba(221, 228, 244, 0.10),
        .border_subtle = rgba(221, 228, 244, 0.058),
        .border_strong = rgba(124, 110, 184, 0.28),
        .text = hex(0xE6ECF8),
        .text_muted = hex(0xB6C0DA),
        .text_subtle = hex(0x95A2C4),
        .multiplier_text = hex(0x95A2C4),
        .icon_muted = hex(0xA4B0D0),
        .accent = hex(0x96B5E8),
        .accent_fill = hex(0x4A6DA8),
        .accent_fg = hex(0xFFFFFF),
        .accent2 = hex(0xC5BBE8),
        .accent2_fill = hex(0x7C6EB8),
        .primary = hex(0xACA0E2),
        .primary_fill = hex(0x7C6EB8),
        .primary_fg = hex(0xFFFFFF),
        .primary_hover = hex(0x8D7FC8),
        .primary_pressed = hex(0x6658A2),
        .message_surface = rgba(124, 110, 184, 0.22),
        .message_border = rgba(221, 228, 244, 0.22),
        .code_bg = rgba(8, 9, 18, 0.76),
        .code_border = rgba(221, 228, 244, 0.10),
        .success = hex(0x5EC9A8),
        .warning = hex(0xE0BC7A),
        .warning_fill = hex(0xCAA462),
        .danger = hex(0xEC7894),
        .info = hex(0x96B5E8),
        .terminal_bg = rgba(8, 9, 18, 0.90),
        .terminal_fg = hex(0xDDE4F4),
        .shadow = rgba(0, 0, 0, 0.56),
        .ultra_grad = .{ hex(0xDDE4F4), hex(0x7C6EB8), hex(0x3B5D96) },
        .focus_grad = .{ hex(0x7C6EB8), hex(0x96B5E8), hex(0xDDE4F4) },
        .send_grad = .{ hex(0x7C6EB8), hex(0x3B5D96) },
        .run_accent = hex(0xA396DE),
        .ok_text = hex(0x5EC9A8),
        .diff_add = hex(0x5EC9A8),
        .diff_del = hex(0xEC7894),
        .fail_accent = hex(0xEC7894),
        .wait_accent = hex(0xE0BC7A),
        .highlight_bg = rgba(124, 110, 184, 0.16),
    },
    .{
        .preset = .wonder_horizon,
        .dark = true,
        .canvas = hex(0x120A1B),
        .bg2 = hex(0x1E132A),
        .toolbar = rgba(19, 10, 27, 0.78),
        .toolbar_border = rgba(236, 218, 224, 0.095),
        .sidebar = rgba(16, 9, 24, 0.88),
        .sidebar_border = rgba(236, 218, 224, 0.085),
        .sidebar_control = rgba(236, 218, 224, 0.055),
        .surface = rgba(236, 218, 224, 0.055),
        .surface_raised = rgba(236, 218, 224, 0.09),
        .panel_opaque = hex(0x180F22),
        .border = rgba(236, 218, 224, 0.10),
        .border_subtle = rgba(236, 218, 224, 0.058),
        .border_strong = rgba(198, 74, 158, 0.28),
        .text = hex(0xF2E9EE),
        .text_muted = hex(0xC8B6C4),
        .text_subtle = hex(0xA792A4),
        .multiplier_text = hex(0xA792A4),
        .icon_muted = hex(0xB4A0B1),
        .accent = hex(0x88B0C8),
        .accent_fill = hex(0x4F6A7E),
        .accent_fg = hex(0xFFFFFF),
        .accent2 = hex(0xD7B7A6),
        .accent2_fill = hex(0xB89480),
        .primary = hex(0xE078BE),
        .primary_fill = hex(0xC64A9E),
        .primary_fg = hex(0xFFFFFF),
        .primary_hover = hex(0xD45BAE),
        .primary_pressed = hex(0xA83A84),
        .message_surface = rgba(198, 74, 158, 0.22),
        .message_border = rgba(215, 183, 166, 0.26),
        .code_bg = rgba(13, 6, 20, 0.74),
        .code_border = rgba(215, 183, 166, 0.13),
        .success = hex(0x5DC6A4),
        .warning = hex(0xE4BE98),
        .warning_fill = hex(0xCFA47A),
        .danger = hex(0xF07394),
        .info = hex(0x8AB4CE),
        .terminal_bg = rgba(13, 6, 20, 0.88),
        .terminal_fg = hex(0xF2E9EE),
        .shadow = rgba(0, 0, 0, 0.58),
        .ultra_grad = .{ hex(0xD7B7A6), hex(0xC64A9E), hex(0x6D8CA4) },
        .focus_grad = .{ hex(0xC64A9E), hex(0xD7B7A6), hex(0x6D8CA4) },
        .send_grad = .{ hex(0xC64A9E), hex(0x5C7C94) },
        .run_accent = hex(0xE078BE),
        .ok_text = hex(0x5DC6A4),
        .diff_add = hex(0x5DC6A4),
        .diff_del = hex(0xF07394),
        .fail_accent = hex(0xF07394),
        .wait_accent = hex(0xE4BE98),
        .highlight_bg = rgba(198, 74, 158, 0.16),
    },
    .{
        .preset = .aurora_slate,
        .dark = true,
        .canvas = hex(0x0A1118),
        .bg2 = hex(0x101E2C),
        .toolbar = rgba(10, 17, 24, 0.78),
        .toolbar_border = rgba(187, 233, 244, 0.095),
        .sidebar = rgba(9, 15, 22, 0.88),
        .sidebar_border = rgba(187, 233, 244, 0.085),
        .sidebar_control = rgba(187, 233, 244, 0.055),
        .surface = rgba(187, 233, 244, 0.055),
        .surface_raised = rgba(187, 233, 244, 0.09),
        .panel_opaque = hex(0x0E1721),
        .border = rgba(187, 233, 244, 0.10),
        .border_subtle = rgba(187, 233, 244, 0.058),
        .border_strong = rgba(43, 139, 132, 0.30),
        .text = hex(0xE4F0F4),
        .text_muted = hex(0xA8C2CE),
        .text_subtle = hex(0x88A4B4),
        .multiplier_text = hex(0x88A4B4),
        .icon_muted = hex(0x96B2C2),
        .accent = hex(0x79C4DC),
        .accent_fill = hex(0x3B7AA8),
        .accent_fg = hex(0xFFFFFF),
        .accent2 = hex(0xBBE9F4),
        .accent2_fill = hex(0x7CC5D6),
        .primary = hex(0x4FC2B8),
        .primary_fill = hex(0x2B8B84),
        .primary_fg = hex(0xFFFFFF),
        .primary_hover = hex(0x379E96),
        .primary_pressed = hex(0x22726C),
        .message_surface = rgba(43, 139, 132, 0.22),
        .message_border = rgba(187, 233, 244, 0.24),
        .code_bg = rgba(6, 11, 16, 0.76),
        .code_border = rgba(187, 233, 244, 0.10),
        .success = hex(0x4EC9A5),
        .warning = hex(0xE2BF7E),
        .warning_fill = hex(0xCCA462),
        .danger = hex(0xE8748E),
        .info = hex(0x78B6E8),
        .terminal_bg = rgba(6, 11, 16, 0.90),
        .terminal_fg = hex(0xDCF0F6),
        .shadow = rgba(0, 0, 0, 0.56),
        .ultra_grad = .{ hex(0xBBE9F4), hex(0x2B8B84), hex(0x3E66B8) },
        .focus_grad = .{ hex(0x2B8B84), hex(0xBBE9F4), hex(0x3E66B8) },
        .send_grad = .{ hex(0x2B8B84), hex(0x2B5298) },
        .run_accent = hex(0x4FC2B8),
        .ok_text = hex(0x4EC9A5),
        .diff_add = hex(0x4EC9A5),
        .diff_del = hex(0xE8748E),
        .fail_accent = hex(0xE8748E),
        .wait_accent = hex(0xE2BF7E),
        .highlight_bg = rgba(43, 139, 132, 0.16),
    },
};
const light_palettes = [7]Palette{
    .{
        .preset = .spring_missive,
        .dark = false,
        .canvas = hex(0xFCFBF8),
        .bg2 = hex(0xF3F1EA),
        .toolbar = rgba(248, 246, 240, 0.80),
        .toolbar_border = rgba(214, 208, 194, 0.72),
        .sidebar = hex(0xF3F1EA),
        .sidebar_border = rgba(214, 208, 194, 0.64),
        .sidebar_control = rgba(252, 251, 247, 0.88),
        .surface = hex(0xF7F5EE),
        .surface_raised = hex(0xFFFFFF),
        .panel_opaque = hex(0xFAF8F2),
        .border = hex(0xDFDAD0),
        .border_subtle = hex(0xECE8DE),
        .border_strong = hex(0xC9C2B3),
        .text = hex(0x2B303A),
        .text_muted = hex(0x4D5666),
        .text_subtle = hex(0x586273),
        .multiplier_text = hex(0x586273),
        .icon_muted = hex(0x566071),
        .accent = hex(0x117A6D),
        .accent_fill = hex(0x25A999),
        .accent_fg = hex(0xFFFFFF),
        .accent2 = hex(0x8B6320),
        .accent2_fill = hex(0xE2C385),
        .primary = hex(0x117A6D),
        .primary_fill = hex(0x25A999),
        .primary_fg = hex(0xFFFFFF),
        .primary_hover = hex(0x1D9788),
        .primary_pressed = hex(0x168275),
        .message_surface = hex(0xE5FAF5),
        .message_border = rgba(37, 169, 153, 0.28),
        .code_bg = hex(0xFFFFFF),
        .code_border = hex(0xE2DED2),
        .success = hex(0x0F7B5A),
        .warning = hex(0x94560A),
        .warning_fill = hex(0xE2C385),
        .danger = hex(0xBC3658),
        .info = hex(0x4A59C4),
        .terminal_bg = hex(0xFAF8F2),
        .terminal_fg = hex(0x242A35),
        .shadow = rgba(36, 42, 53, 0.11),
        .ultra_grad = .{ hex(0x6F7EE8), hex(0xE48BA4), hex(0xE2C385) },
        .focus_grad = .{ hex(0x25A999), hex(0xE2C385), hex(0x6F7EE8) },
        .send_grad = .{ hex(0x22A494), hex(0x3CC7B5) },
        .run_accent = hex(0x117A6D),
        .ok_text = hex(0x0F7B5A),
        .diff_add = hex(0x0F7B5A),
        .diff_del = hex(0xBC3658),
        .fail_accent = hex(0xBC3658),
        .wait_accent = hex(0x94560A),
        .highlight_bg = rgba(36, 179, 162, 0.11),
    },
    .{
        .preset = .nebula,
        .dark = false,
        .canvas = hex(0xF4F1FF),
        .bg2 = hex(0xEEF5FB),
        .toolbar = rgba(255, 255, 255, 0.42),
        .toolbar_border = rgba(34, 26, 82, 0.10),
        .sidebar = rgba(255, 255, 255, 0.66),
        .sidebar_border = rgba(34, 26, 82, 0.10),
        .sidebar_control = rgba(34, 26, 82, 0.04),
        .surface = rgba(255, 255, 255, 0.72),
        .surface_raised = rgba(255, 255, 255, 0.90),
        .panel_opaque = hex(0xF3F2F8),
        .border = rgba(34, 26, 82, 0.10),
        .border_subtle = rgba(34, 26, 82, 0.06),
        .border_strong = rgba(34, 26, 82, 0.16),
        .text = hex(0x2A2541),
        .text_muted = hex(0x504864),
        .text_subtle = hex(0x5F5675),
        .multiplier_text = hex(0x5F5675),
        .icon_muted = hex(0x4F4970),
        .accent = hex(0x0E7490),
        .accent_fill = hex(0x0891B2),
        .accent_fg = hex(0xFFFFFF),
        .accent2 = hex(0xBE185D),
        .accent2_fill = hex(0xDB2777),
        .primary = hex(0x6D28D9),
        .primary_fill = hex(0x7C3AED),
        .primary_fg = hex(0xFFFFFF),
        .primary_hover = hex(0x6D28D9),
        .primary_pressed = hex(0x5B21B6),
        .message_surface = rgba(124, 58, 237, 0.22),
        .message_border = rgba(34, 26, 82, 0.11),
        .code_bg = rgba(34, 26, 82, 0.05),
        .code_border = rgba(34, 26, 82, 0.10),
        .success = hex(0x047857),
        .warning = hex(0x9A4A06),
        .warning_fill = hex(0xF59E0B),
        .danger = hex(0xBE123C),
        .info = hex(0x0E7490),
        .terminal_bg = rgba(250, 249, 255, 0.92),
        .terminal_fg = hex(0x16203B),
        .shadow = rgba(60, 44, 130, 0.21),
        .ultra_grad = .{ hex(0x7C3AED), hex(0xDB2777), hex(0xF59E0B) },
        .focus_grad = .{ hex(0x7C3AED), hex(0x0891B2), hex(0xDB2777) },
        .send_grad = .{ hex(0x7C3AED), hex(0x0891B2) },
        .run_accent = hex(0x6D28D9),
        .ok_text = hex(0x047857),
        .diff_add = hex(0x047857),
        .diff_del = hex(0xBE123C),
        .fail_accent = hex(0xBE123C),
        .wait_accent = hex(0x9A4A06),
        .highlight_bg = rgba(109, 40, 217, 0.10),
    },
    .{
        .preset = .graphite,
        .dark = false,
        .canvas = hex(0xF6F7F9),
        .bg2 = hex(0xE4E7EC),
        .toolbar = hex(0xF3F5F8),
        .toolbar_border = rgba(255, 255, 255, 0.82),
        .sidebar = hex(0xF0F2F5),
        .sidebar_border = rgba(255, 255, 255, 0.78),
        .sidebar_control = rgba(255, 255, 255, 0.68),
        .surface = hex(0xEEF0F4),
        .surface_raised = hex(0xFFFFFF),
        .panel_opaque = hex(0xF5F6F9),
        .border = rgba(22, 26, 34, 0.095),
        .border_subtle = rgba(22, 26, 34, 0.055),
        .border_strong = rgba(22, 26, 34, 0.165),
        .text = hex(0x181A1F),
        .text_muted = hex(0x383D46),
        .text_subtle = hex(0x474C56),
        .multiplier_text = hex(0x474C56),
        .icon_muted = hex(0x474D57),
        .accent = hex(0x242830),
        .accent_fill = hex(0x343944),
        .accent_fg = hex(0xFFFFFF),
        .accent2 = hex(0x484E58),
        .accent2_fill = hex(0x636A76),
        .primary = hex(0x1B1D22),
        .primary_fill = hex(0x23262D),
        .primary_fg = hex(0xF5F7FA),
        .primary_hover = hex(0x30343D),
        .primary_pressed = hex(0x14161A),
        .message_surface = hex(0xFFFFFF),
        .message_border = rgba(255, 255, 255, 0.88),
        .code_bg = hex(0xF3F5F8),
        .code_border = rgba(22, 26, 34, 0.08),
        .success = hex(0x225F48),
        .warning = hex(0x6D551F),
        .warning_fill = hex(0x937532),
        .danger = hex(0x8B3F3C),
        .info = hex(0x344152),
        .terminal_bg = hex(0x1D1F24),
        .terminal_fg = hex(0xE7EAEF),
        .shadow = rgba(18, 24, 34, 0.09),
        .ultra_grad = .{ hex(0x4A5362), hex(0x8C743E), hex(0x3B404B) },
        .focus_grad = .{ hex(0x333842), hex(0x78808E), hex(0x23262D) },
        .send_grad = .{ hex(0x202227), hex(0x333740) },
        .run_accent = hex(0x3B4554),
        .ok_text = hex(0x306A4F),
        .diff_add = hex(0x306A4F),
        .diff_del = hex(0x944743),
        .fail_accent = hex(0x944743),
        .wait_accent = hex(0x765D24),
        .highlight_bg = rgba(47, 47, 47, 0.09),
    },
    .{
        .preset = .velvet_eclipse,
        .dark = false,
        .canvas = hex(0xFAF6F3),
        .bg2 = hex(0xF2E8ED),
        .toolbar = rgba(252, 247, 244, 0.72),
        .toolbar_border = rgba(62, 37, 77, 0.11),
        .sidebar = rgba(250, 243, 242, 0.76),
        .sidebar_border = rgba(62, 37, 77, 0.10),
        .sidebar_control = rgba(62, 37, 77, 0.045),
        .surface = rgba(255, 252, 250, 0.76),
        .surface_raised = rgba(255, 255, 255, 0.94),
        .panel_opaque = hex(0xF8F2EF),
        .border = rgba(62, 37, 77, 0.12),
        .border_subtle = rgba(62, 37, 77, 0.065),
        .border_strong = rgba(154, 46, 75, 0.24),
        .text = hex(0x261822),
        .text_muted = hex(0x5A424E),
        .text_subtle = hex(0x705663),
        .multiplier_text = hex(0x705663),
        .icon_muted = hex(0x664C5A),
        .accent = hex(0x93632C),
        .accent_fill = hex(0xB58146),
        .accent_fg = hex(0xFFFFFF),
        .accent2 = hex(0x5B3870),
        .accent2_fill = hex(0x764D8E),
        .primary = hex(0x8C2743),
        .primary_fill = hex(0x9A2E4B),
        .primary_fg = hex(0xFFFFFF),
        .primary_hover = hex(0xAE3858),
        .primary_pressed = hex(0x7E223C),
        .message_surface = rgba(154, 46, 75, 0.11),
        .message_border = rgba(154, 46, 75, 0.24),
        .code_bg = rgba(62, 37, 77, 0.045),
        .code_border = rgba(62, 37, 77, 0.11),
        .success = hex(0x0F7B5A),
        .warning = hex(0x9A6420),
        .warning_fill = hex(0xCFA06A),
        .danger = hex(0xB6284F),
        .info = hex(0x5B3D8A),
        .terminal_bg = hex(0xF6EFF2),
        .terminal_fg = hex(0x261822),
        .shadow = rgba(62, 37, 77, 0.15),
        .ultra_grad = .{ hex(0xCFA06A), hex(0x9A2E4B), hex(0x5B3870) },
        .focus_grad = .{ hex(0xB58146), hex(0x9A2E4B), hex(0x5B3870) },
        .send_grad = .{ hex(0xB58146), hex(0x9A2E4B) },
        .run_accent = hex(0x9A2E4B),
        .ok_text = hex(0x0F7B5A),
        .diff_add = hex(0x0F7B5A),
        .diff_del = hex(0xB6284F),
        .fail_accent = hex(0xB6284F),
        .wait_accent = hex(0x9A6420),
        .highlight_bg = rgba(154, 46, 75, 0.10),
    },
    .{
        .preset = .glacier_violet,
        .dark = false,
        .canvas = hex(0xF4F6FC),
        .bg2 = hex(0xE8EDF8),
        .toolbar = rgba(246, 248, 254, 0.72),
        .toolbar_border = rgba(42, 67, 110, 0.11),
        .sidebar = rgba(242, 245, 253, 0.76),
        .sidebar_border = rgba(42, 67, 110, 0.10),
        .sidebar_control = rgba(42, 67, 110, 0.045),
        .surface = rgba(255, 255, 255, 0.76),
        .surface_raised = rgba(255, 255, 255, 0.94),
        .panel_opaque = hex(0xF0F3FA),
        .border = rgba(42, 67, 110, 0.12),
        .border_subtle = rgba(42, 67, 110, 0.065),
        .border_strong = rgba(124, 110, 184, 0.26),
        .text = hex(0x1C2136),
        .text_muted = hex(0x495272),
        .text_subtle = hex(0x5F698A),
        .multiplier_text = hex(0x5F698A),
        .icon_muted = hex(0x525C7E),
        .accent = hex(0x2A436E),
        .accent_fill = hex(0x3B5B92),
        .accent_fg = hex(0xFFFFFF),
        .accent2 = hex(0x6D5FAD),
        .accent2_fill = hex(0x7C6EB8),
        .primary = hex(0x5B4D9C),
        .primary_fill = hex(0x6E60AE),
        .primary_fg = hex(0xFFFFFF),
        .primary_hover = hex(0x7C6EB8),
        .primary_pressed = hex(0x564894),
        .message_surface = rgba(124, 110, 184, 0.14),
        .message_border = rgba(42, 67, 110, 0.20),
        .code_bg = rgba(42, 67, 110, 0.055),
        .code_border = rgba(42, 67, 110, 0.12),
        .success = hex(0x0F7A5C),
        .warning = hex(0x945B10),
        .warning_fill = hex(0xD8A85A),
        .danger = hex(0xBE2D56),
        .info = hex(0x2A528E),
        .terminal_bg = hex(0xEEF2FA),
        .terminal_fg = hex(0x1C2136),
        .shadow = rgba(42, 67, 110, 0.16),
        .ultra_grad = .{ hex(0x7C6EB8), hex(0x4A6DA8), hex(0x9CB4DC) },
        .focus_grad = .{ hex(0x7C6EB8), hex(0x3B5B92), hex(0x98A8D8) },
        .send_grad = .{ hex(0x7C6EB8), hex(0x2A436E) },
        .run_accent = hex(0x5B4D9C),
        .ok_text = hex(0x0F7A5C),
        .diff_add = hex(0x0F7A5C),
        .diff_del = hex(0xBE2D56),
        .fail_accent = hex(0xBE2D56),
        .wait_accent = hex(0x945B10),
        .highlight_bg = rgba(124, 110, 184, 0.11),
    },
    .{
        .preset = .wonder_horizon,
        .dark = false,
        .canvas = hex(0xFAF4F7),
        .bg2 = hex(0xEEF1F6),
        .toolbar = rgba(251, 245, 248, 0.72),
        .toolbar_border = rgba(79, 106, 126, 0.11),
        .sidebar = rgba(249, 242, 246, 0.76),
        .sidebar_border = rgba(79, 106, 126, 0.10),
        .sidebar_control = rgba(79, 106, 126, 0.045),
        .surface = rgba(255, 252, 254, 0.76),
        .surface_raised = rgba(255, 255, 255, 0.94),
        .panel_opaque = hex(0xF7EFF4),
        .border = rgba(79, 106, 126, 0.12),
        .border_subtle = rgba(79, 106, 126, 0.065),
        .border_strong = rgba(198, 74, 158, 0.24),
        .text = hex(0x281A2C),
        .text_muted = hex(0x59465D),
        .text_subtle = hex(0x6E5A72),
        .multiplier_text = hex(0x6E5A72),
        .icon_muted = hex(0x624E67),
        .accent = hex(0x3E5A70),
        .accent_fill = hex(0x4F6A7E),
        .accent_fg = hex(0xFFFFFF),
        .accent2 = hex(0x9A6B54),
        .accent2_fill = hex(0xC2957E),
        .primary = hex(0xA2307E),
        .primary_fill = hex(0xB83E91),
        .primary_fg = hex(0xFFFFFF),
        .primary_hover = hex(0xC64A9E),
        .primary_pressed = hex(0x942A72),
        .message_surface = rgba(198, 74, 158, 0.13),
        .message_border = rgba(198, 74, 158, 0.25),
        .code_bg = rgba(79, 106, 126, 0.055),
        .code_border = rgba(79, 106, 126, 0.12),
        .success = hex(0x0F7B5A),
        .warning = hex(0x9A5B2A),
        .warning_fill = hex(0xD7B7A6),
        .danger = hex(0xBE2258),
        .info = hex(0x3D627E),
        .terminal_bg = hex(0xF5EEF3),
        .terminal_fg = hex(0x281A2C),
        .shadow = rgba(112, 54, 98, 0.15),
        .ultra_grad = .{ hex(0xC64A9E), hex(0xC89982), hex(0x4F6A7E) },
        .focus_grad = .{ hex(0xC64A9E), hex(0xD7B7A6), hex(0x4F6A7E) },
        .send_grad = .{ hex(0xC64A9E), hex(0x4F6A7E) },
        .run_accent = hex(0xA2307E),
        .ok_text = hex(0x0F7B5A),
        .diff_add = hex(0x0F7B5A),
        .diff_del = hex(0xBE2258),
        .fail_accent = hex(0xBE2258),
        .wait_accent = hex(0x9A5B2A),
        .highlight_bg = rgba(198, 74, 158, 0.10),
    },
    .{
        .preset = .aurora_slate,
        .dark = false,
        .canvas = hex(0xF2F8FA),
        .bg2 = hex(0xE8F0F8),
        .toolbar = rgba(244, 250, 252, 0.72),
        .toolbar_border = rgba(36, 61, 120, 0.11),
        .sidebar = rgba(239, 247, 250, 0.76),
        .sidebar_border = rgba(36, 61, 120, 0.10),
        .sidebar_control = rgba(36, 61, 120, 0.045),
        .surface = rgba(255, 255, 255, 0.78),
        .surface_raised = rgba(255, 255, 255, 0.94),
        .panel_opaque = hex(0xEEF5F8),
        .border = rgba(36, 61, 120, 0.12),
        .border_subtle = rgba(36, 61, 120, 0.065),
        .border_strong = rgba(43, 139, 132, 0.26),
        .text = hex(0x15242E),
        .text_muted = hex(0x3F5868),
        .text_subtle = hex(0x557080),
        .multiplier_text = hex(0x557080),
        .icon_muted = hex(0x476273),
        .accent = hex(0x243D78),
        .accent_fill = hex(0x30529C),
        .accent_fg = hex(0xFFFFFF),
        .accent2 = hex(0x1E728A),
        .accent2_fill = hex(0x3B96AD),
        .primary = hex(0x1E6E68),
        .primary_fill = hex(0x2B8B84),
        .primary_fg = hex(0xFFFFFF),
        .primary_hover = hex(0x339C94),
        .primary_pressed = hex(0x1E726B),
        .message_surface = rgba(43, 139, 132, 0.14),
        .message_border = rgba(43, 139, 132, 0.26),
        .code_bg = rgba(36, 61, 120, 0.05),
        .code_border = rgba(36, 61, 120, 0.11),
        .success = hex(0x0F7B5A),
        .warning = hex(0x945B10),
        .warning_fill = hex(0xD8A85A),
        .danger = hex(0xBC3056),
        .info = hex(0x244C8A),
        .terminal_bg = hex(0xEAF3F6),
        .terminal_fg = hex(0x15242E),
        .shadow = rgba(24, 54, 78, 0.15),
        .ultra_grad = .{ hex(0x2B8B84), hex(0x56A8C4), hex(0x243D78) },
        .focus_grad = .{ hex(0x2B8B84), hex(0x6AC2D6), hex(0x243D78) },
        .send_grad = .{ hex(0x2B8B84), hex(0x243D78) },
        .run_accent = hex(0x1E6E68),
        .ok_text = hex(0x0F7B5A),
        .diff_add = hex(0x0F7B5A),
        .diff_del = hex(0xBC3056),
        .fail_accent = hex(0xBC3056),
        .wait_accent = hex(0x945B10),
        .highlight_bg = rgba(43, 139, 132, 0.11),
    },
};
/// 0..1 ramp above the 60% frosted default toward 100% completely clear Liquid Glass.
pub fn glassClearMix(level: f32) f32 {
    const l = std.math.clamp(level, 0, 1);
    if (l <= 0.6) return 0;
    if (l >= 0.995) return 1;
    return (l - 0.6) / 0.4;
}
pub fn glassTint(base: f32, level: f32) f32 {
    const l = std.math.clamp(level, 0, 1);
    if (l <= 0.005) return 1;
    if (l <= 0.6) return std.math.lerp(@as(f32, 1), base, l / 0.6);
    if (l >= 0.995) return 0;
    return std.math.lerp(base, @as(f32, 0), (l - 0.6) / 0.4);
}
pub fn glassClarity(base: f32, level: f32) f32 {
    const l = std.math.clamp(level, 0, 1);
    if (l <= 0.005) return 0;
    if (l <= 0.6) return std.math.lerp(@min(base, 0.08), base, l / 0.6);
    return std.math.lerp(base, @min(0.8, @max(base + 0.26, 0.72)), (l - 0.6) / 0.4);
}
pub fn glassBlur(base: f32, level: f32) f32 {
    const l = std.math.clamp(level, 0, 1);
    if (l <= 0.005 or l >= 0.995) return 0;
    if (l <= 0.6) return base * (0.45 + 0.55 * l / 0.6);
    return base * (1.0 - (l - 0.6) / 0.4);
}
pub const GlassMaterial = struct {
    scale: f32 = 1,
    tint: Color,
    lens: [4]f32,
    tone: [4]f32,
    blur: f32,
    sheen: Color,
    /// Normalized rim-specular direction (defaults to vertical for frosted panels).
    light_dir: [2]f32 = .{ 0, 1 },
    /// > 0.5 selects circular-dome refraction.
    crystal: f32 = 0,
    /// Relative spectral chromatic dispersion along the curved rim (`0` = 1-tap fast path).
    dispersion: f32 = 0,
};
fn paneTone(levels: [3]f32, clarity: f32, weight: f32) f32 {
    const value = if (clarity <= 0.5) std.math.lerp(levels[0], levels[1], clarity * 2) else std.math.lerp(levels[1], levels[2], 2 * clarity - 1);
    return std.math.lerp(levels[0], value, weight);
}
/// A linear luminance ramp and a convex mix of gray and source color
/// keep saturated markers inside the same bounds as a white table header.
/// Fade both corrections out with the frost so clear glass stays 1:1.
fn glassTone(level: f32, black: f32, white: f32) [4]f32 {
    const u = glassClearMix(level);
    return .{
        std.math.lerp(black, 0, u),
        std.math.lerp(white, 1, u),
        1,
        std.math.lerp(@as(f32, 0.94), 1, u),
    };
}

/// Headers and terminals pass the background through without lifting shadows.
pub fn neutralGlassTone(p: Palette) [4]f32 {
    return glassTone(p.glass_level, if (p.dark) 0.02 else 0, 0.95);
}

/// Regular Liquid Glass settings sheet. The shader takes device pixels.
pub fn settingsGlass(p: Palette, short_px: f32, scale: f32) GlassMaterial {
    const l = std.math.clamp(p.glass_level, 0, 1);
    const clear_u = glassClearMix(l);
    const base: f32 = if (p.preset == .graphite) (if (p.dark) @as(f32, 0.56) else 0.66) else if (p.dark) 0.50 else 0.60;
    const tint = withAlpha(settingsSheetBase(p), glassTint(base, l));
    const sheen_alpha = quantize(quantize(if (p.dark) 0.036 else 0.22) * 0.55);
    const sheen_scale = (if (l <= 0.6) l / 0.6 else 1.0) * (1.0 - clear_u);
    return regularGlass(p, short_px, scale, tint, 0.42, rgba(255, 255, 255, sheen_alpha * sheen_scale));
}

/// Regular Liquid Glass lens shared by sheets, dropdowns, popovers, and floating docks.
/// Morphs continuously from solid (0%) -> frosted Liquid Glass (60% default) ->
/// completely transparent crystal Liquid Glass (100%: zero blur, zero veil, 1:1 interior).
pub fn regularGlass(p: Palette, short_px: f32, scale: f32, tint: Color, clarity: f32, sheen: Color) GlassMaterial {
    const m = short_px / scale;
    const t = std.math.clamp((m - 100) / 100, 0, 1);
    const weight = t * t * (3 - 2 * t);
    const k = glassClarity(clarity, p.glass_level);
    const clear_u = glassClearMix(p.glass_level);
    const live = p.glass_level > 0.005;
    // Sleek circular-dome curved rim band (12..20 DIP frosted, 12..15 DIP crystal clear)
    // so edge glassification wraps passing content cleanly around rounded corners.
    const frosted_bezel = @min(paneTone(.{ 16, 20, 21 }, k, weight), m * 0.23) * scale;
    const crystal_bezel = @min(@as(f32, 15.0), m * 0.23) * scale;
    const bezel = std.math.lerp(frosted_bezel, crystal_bezel, clear_u);
    const refract_k = std.math.lerp(@min(2.05 * bezel, short_px * 0.40), @min(1.72 * bezel, short_px * 0.40), clear_u);
    const tone = if (p.dark)
        glassTone(p.glass_level, paneTone(.{ 0.12, 0.11, 0.08 }, k, weight), paneTone(.{ 0.56, 0.66, 0.88 }, k, weight))
    else
        glassTone(p.glass_level, paneTone(.{ 0.32, 0.18, 0.10 }, k, weight), 0.95);
    const frosted_disp: f32 = if (live) std.math.clamp(0.24 + 0.10 * k, 0.22, 0.32) else 0.0;
    const dispersion: f32 = if (live) std.math.lerp(frosted_disp, 0.22, clear_u) else 0.0;
    return .{
        .scale = scale,
        .tint = tint,
        // The edge comes from displaced backdrop pixels, with no painted rim.
        .lens = .{ bezel, refract_k, 0, 0 },
        .tone = tone,
        .blur = glassBlur(std.math.clamp(m * 0.055, 4.75, 8.5), p.glass_level) * scale,
        .sheen = withAlpha(sheen, sheen[3] * (1.0 - clear_u)),
        .light_dir = .{ 0.4629, -0.8864 },
        .crystal = if (live) 1.0 else 0.0,
        .dispersion = dispersion,
    };
}
fn bezier(t: f32, a: f32, b: f32) f32 {
    const u = 1 - t;
    return 3 * u * u * t * a + 3 * u * t * t * b + t * t * t;
}
pub fn cubicBezier(x: f32, x1: f32, y1: f32, x2: f32, y2: f32) f32 {
    if (x <= 0) return 0;
    if (x >= 1) return 1;
    var lo: f32 = 0;
    var hi: f32 = 1;
    for (0..22) |_| {
        const t = (lo + hi) * 0.5;
        if (bezier(t, x1, x2) < x) lo = t else hi = t;
    }
    return bezier((lo + hi) * 0.5, y1, y2);
}
pub fn themeWaveEase(x: f32) f32 {
    return cubicBezier(x, 0.22, 0.85, 0.32, 1);
}

fn linearizeChannel(v: f32) f32 {
    const c = std.math.clamp(v, 0, 1);
    return if (c <= 0.04045) c / 12.92 else std.math.pow(f32, (c + 0.055) / 1.055, 2.4);
}

/// WCAG 2.1 relative luminance in [0, 1].
pub fn relativeLuminance(c: Color) f32 {
    return 0.2126 * linearizeChannel(c[0]) + 0.7152 * linearizeChannel(c[1]) + 0.0722 * linearizeChannel(c[2]);
}

/// WCAG 2.1 contrast ratio in [1, 21].
pub fn contrastRatio(a: Color, b: Color) f32 {
    const la = relativeLuminance(a);
    const lb = relativeLuminance(b);
    return (@max(la, lb) + 0.05) / (@min(la, lb) + 0.05);
}

/// Guarantee cursor legibility against the effective terminal background.
/// Preserves `cursor` when contrast >= 2.2; otherwise falls back to `fallback` or high-contrast ink.
pub fn ensureCursorContrast(cursor: Color, bg: Color, fallback: Color) Color {
    if (contrastRatio(cursor, bg) >= 2.2) return cursor;
    if (contrastRatio(fallback, bg) >= 2.2) return withAlpha(fallback, cursor[3]);
    const safe = if (relativeLuminance(bg) > 0.35) hex(0x1E293B) else hex(0xF1F5F9);
    return withAlpha(safe, cursor[3]);
}

/// High-contrast 16-color ANSI defaults tuned separately for light and dark terminal backgrounds.
pub fn terminalAnsiDefaults(light_bg: bool) [16][3]u8 {
    if (light_bg) return .{
        .{ 0x1e, 0x29, 0x3b }, .{ 0xdc, 0x26, 0x26 }, .{ 0x15, 0x80, 0x3d }, .{ 0xb4, 0x53, 0x09 },
        .{ 0x25, 0x63, 0xeb }, .{ 0x93, 0x33, 0xea }, .{ 0x0e, 0x74, 0x90 }, .{ 0x47, 0x55, 0x69 },
        .{ 0x64, 0x74, 0x8b }, .{ 0xef, 0x44, 0x44 }, .{ 0x16, 0xa3, 0x4a }, .{ 0xd9, 0x77, 0x06 },
        .{ 0x3b, 0x82, 0xf6 }, .{ 0xa8, 0x55, 0xf7 }, .{ 0x08, 0x91, 0xb2 }, .{ 0x0f, 0x17, 0x2a },
    };
    return .{
        .{ 0x1e, 0x29, 0x3b }, .{ 0xef, 0x44, 0x44 }, .{ 0x22, 0xc5, 0x5e }, .{ 0xea, 0xb3, 0x08 },
        .{ 0x3b, 0x82, 0xf6 }, .{ 0xa8, 0x55, 0xf7 }, .{ 0x06, 0xb6, 0xd4 }, .{ 0xe2, 0xe8, 0xf0 },
        .{ 0x64, 0x74, 0x8b }, .{ 0xf8, 0x71, 0x71 }, .{ 0x4a, 0xde, 0x80 }, .{ 0xfd, 0xe0, 0x47 },
        .{ 0x60, 0xa5, 0xfa }, .{ 0xc0, 0x84, 0xfc }, .{ 0x22, 0xd3, 0xee }, .{ 0xf8, 0xfa, 0xfc },
    };
}
test "all fourteen complete palettes, alpha, contrast, calibrated glass and wave easing" {
    for (std.enums.values(Preset)) |preset_id| for ([_]bool{ false, true }) |dark| {
        const p = palette(preset_id, dark);
        try std.testing.expectEqual(preset_id, p.preset);
        try std.testing.expect(preset_id.label().len > 0 and preset_id.id().len > 0);
        inline for (@typeInfo(Palette).@"struct".field_names) |field| {
            if (@TypeOf(@field(p, field)) == Color) try std.testing.expect(@field(p, field)[3] > 0);
        }
        try std.testing.expectEqual(p.accent, p.terminal_cursor);
        try std.testing.expect(contrastRatio(p.text, p.canvas) >= 7.0);
    };
    try std.testing.expectEqual(hex(0x121626), palette(.spring_missive, true).canvas);
    try std.testing.expectEqual(Color{ 0.5, 0.25, 0, 0.5 }, premul(.{ 1, 0.5, 0, 0.5 }));
    try std.testing.expectApproxEqAbs(@as(f32, 0.42), glassClarity(0.42, 0.6), 0.0001);
    try std.testing.expect(themeWaveEase(0.5) > 0.85 and themeWaveEase(1) == 1);
}

test "theme markers stand out against their halo and the selected swatch tick" {
    const t = std.testing;
    const prior = system_high_contrast;
    defer system_high_contrast = prior;
    system_high_contrast = false;
    try t.expectEqual(hex(0x8B5CF6), palette(.nebula, false).marker);
    try t.expectEqual(hex(0xA78BFA), palette(.nebula, true).marker);
    for ([_]bool{ false, true }) |high| {
        system_high_contrast = high;
        for (std.enums.values(Preset)) |preset| {
            for ([_]bool{ false, true }) |dark| {
                const p = palette(preset, dark);
                try t.expectEqual(1, p.marker[3]);
                try t.expect(!std.meta.eql(p.marker, p.wait_accent));
                try t.expect(!std.meta.eql(p.marker, p.danger));
                const tick = if (dark) p.canvas else hex(0xffffff);
                try t.expect(contrastRatio(tick, p.marker) >= 4);
                const halo = mix(p.panel_opaque, p.marker, 0.18);
                try t.expect(contrastRatio(halo, p.marker) >= 3);
            }
        }
    }
}

test "system high contrast and the light Graphite sheet use MyGo palette tokens" {
    const prior = system_high_contrast;
    defer system_high_contrast = prior;
    system_high_contrast = false;
    const regular = palette(.graphite, false);
    system_high_contrast = true;
    const high = palette(.graphite, false);
    try std.testing.expectEqual(mix(regular.border, regular.text, 0.40), high.border);
    try std.testing.expectEqual(mix(regular.border_subtle, regular.text, 0.30), high.border_subtle);
    try std.testing.expectEqual(mix(regular.text_muted, regular.text, 0.35), high.text_muted);
    try std.testing.expectEqual(mix(regular.text_subtle, regular.text, 0.24), high.text_subtle);
    try std.testing.expectEqual(mix(regular.multiplier_text, regular.text, 0.24), high.multiplier_text);
    try std.testing.expectEqual(high.text, high.focus);
    try std.testing.expectEqual(withAlpha(hex(0xf8f9fb), 0.66), settingsGlass(high, 350, 1).tint);
}

test "glass transparency spans 0 percent solid, 60 percent frosted default, and 100 percent pure clear Liquid Glass" {
    const t = std.testing;
    try t.expectEqual(@as(f32, 1.0), glassTint(0.60, 0.0));
    try t.expectApproxEqAbs(@as(f32, 0.60), glassTint(0.60, 0.60), 0.0001);
    try t.expectEqual(@as(f32, 0.0), glassTint(0.60, 1.0));

    try t.expectEqual(@as(f32, 0.0), glassBlur(8.0, 0.0));
    try t.expectApproxEqAbs(@as(f32, 8.0), glassBlur(8.0, 0.60), 0.0001);
    try t.expectEqual(@as(f32, 0.0), glassBlur(8.0, 1.0));

    try t.expectEqual(@as(f32, 0.0), glassClearMix(0.0));
    try t.expectEqual(@as(f32, 0.0), glassClearMix(0.60));
    try t.expectApproxEqAbs(@as(f32, 0.5), glassClearMix(0.80), 0.0001);
    try t.expectEqual(@as(f32, 1.0), glassClearMix(1.0));

    for ([_]bool{ false, true }) |dark| {
        var p = palette(.spring_missive, dark);
        p.glass_level = 1.0;
        const m = settingsGlass(p, 400, 2);
        try t.expectEqual(@as(f32, 0.0), m.tint[3]);
        try t.expectEqual(@as(f32, 0.0), m.blur);
        try t.expectEqual([4]f32{ 0, 1, 1, 1 }, m.tone);
        try t.expectEqual(@as(f32, 0.0), m.sheen[3]);
        try t.expect(m.crystal > 0.5);
        try t.expect(m.dispersion > 0.18);
    }
}

test "frosted glass leaves highlight headroom and keeps saturated colors in gamut" {
    const t = std.testing;
    for ([_]bool{ false, true }) |dark| {
        var p = palette(.spring_missive, dark);
        for ([_]f32{ 0.2, 0.6, 0.8, 0.95, 1.0 }) |level| {
            p.glass_level = level;
            const dock = regularGlass(p, 236, 2, withAlpha(p.panel_opaque, glassTint(0.16, level)), 0.68, @splat(0));
            const sheet = settingsGlass(p, 1200, 2);
            for ([_][4]f32{ dock.tone, sheet.tone, neutralGlassTone(p) }) |tone| {
                if (level == 1) {
                    try t.expectEqual([4]f32{ 0, 1, 1, 1 }, tone);
                    continue;
                }
                // With gamma 1, each channel is a weighted average of the
                // channel and the luminance mapped into [black, white].
                try t.expect(tone[0] >= 0 and tone[0] < tone[1] and tone[1] < 1);
                try t.expectEqual(@as(f32, 1), tone[2]);
                try t.expect(tone[3] >= 0 and tone[3] <= 1);
            }
            if (!dark and level == 0.8) {
                const white = std.math.lerp(dock.tone[1], 1, dock.tint[3]);
                try t.expect(white >= 0.96 and white <= 0.98);
            }
        }
    }
}

test "reading wells preserve dark pigment across all themes" {
    for (std.enums.values(Preset)) |preset| {
        const p = palette(preset, true);
        for (std.enums.values(SurfaceRole)) |role| {
            const fill = surfaceFor(p, role);
            const bg = mix(p.panel_opaque, fill, fill[3]);
            try std.testing.expect(contrastRatio(p.text_subtle, bg) >= 4.5);
        }
        try std.testing.expect(fade(p.surface, 0.5)[3] <= p.surface[3]);
    }
}
