const std = @import("std");
const ui = @import("ui");
const w = ui.widgets;
const m = @import("mod.zig");
const l = @import("controls.zig");
const g = @import("tabs_general.zig");
const Mode = @import("app").prefs.AppearanceMode;
const rect = w.rect;
const alpha = ui.theme.withAlpha;

fn desktopRect(r: w.Rect, zoom: f32) w.Rect {
    return rect(r.x / zoom, r.y / zoom, r.w / zoom, r.h / zoom);
}

fn miniWindow(c: *w.UiContext, r: w.Rect, dark: bool) !void {
    const outer = c.palette;
    defer c.palette = outer;
    var pal = ui.theme.palette(outer.preset, dark);
    pal.glass_level = outer.glass_level;
    c.palette = pal;
    const inner = r.inset(.all(5));
    const bar = rect(inner.x, inner.y, inner.w, 10);
    const sidebar = rect(inner.x, bar.bottom() + 3, inner.w * 0.27, inner.h - 13);
    const stage = rect(sidebar.right() + 3, sidebar.y, inner.right() - sidebar.right() - 3, sidebar.h);
    // The atmospheric washes have desktop-sized minimum radii. Paint their
    // logical canvas at thumbnail scale so the color fields shrink with it.
    {
        const scale = c.scale;
        defer c.scale = scale;
        const zoom = r.w / 1200;
        c.scale *= zoom;
        const host_wallpaper = c.wallpaper_visible;
        defer c.wallpaper_visible = host_wallpaper;
        c.wallpaper_visible = false; // This canvas contains only the preset backdrop.
        try ui.glass.paintThemeBackdrop(c, desktopRect(r, zoom), 8 / zoom);
        try ui.glass.paintIslandGlass(c, desktopRect(bar, zoom), 4 / zoom, .toolbar);
        try ui.glass.paintIslandGlass(c, desktopRect(sidebar, zoom), 5 / zoom, .sidebar);
        try ui.glass.paintIslandGlass(c, desktopRect(stage, zoom), 5 / zoom, .stage);
    }
    const edge = alpha(pal.border_strong, if (dark) 0.35 else 0.48);
    for ([_]w.Color{ pal.danger, pal.warning, pal.success }, 0..) |ink, i|
        try c.box(rect(bar.x + 4 + 5 * l.num(i), bar.y + 3.5, 3, 3), 1.5, alpha(ink, 0.85));
    try c.box(rect(bar.x + bar.w * 0.42, bar.y + 4, bar.w * 0.16, 2), 1, alpha(pal.text_subtle, 0.32));
    const sessions = sidebar.inset(.symmetric(3, 0));
    try c.box(rect(sessions.x, sidebar.y + 5, sessions.w, 9), 3, alpha(pal.accent_fill, 0.26));
    for ([_]f32{ 0.66, 0.76, 0.52 }, 0..) |width, i|
        try c.box(rect(sessions.x + 2, sidebar.y + 8 + 10 * l.num(i), sessions.w * width, 2.6), 1.3, alpha(if (i == 0) pal.accent else pal.text_muted, if (i == 0) 0.86 else 0.42));
    const content = stage.inset(.symmetric(5, 4));
    try c.box(rect(content.right() - content.w * 0.42, content.y + 2, content.w * 0.42, 8), 4, ui.theme.hex(if (dark) 0x397d71 else 0xa2e2d2));
    for ([_]f32{ 0.76, 0.63, 0.43 }, 0..) |width, i|
        try c.box(rect(content.x, content.y + 17 + 5 * l.num(i), width * content.w, 2.4), 1.2, alpha(pal.text_muted, if (i == 0) 0.46 else 0.30));
    const composer = rect(content.x, content.bottom() - 10, content.w, 10);
    try c.border(composer, 5, pal.surface_raised, edge, 0.7);
    try c.box(rect(composer.right() - 8, composer.y + 2, 6, 6), 3, pal.accent_fill);
}

fn paintMode(c: *w.UiContext, frame: w.Rect, mode: Mode) !void {
    try c.scene.pushClip(c.pixels(frame), 8 * c.scale);
    defer c.scene.popClip() catch unreachable;
    if (mode != .system) return miniWindow(c, frame, mode == .dark);
    for ([_]bool{ false, true }) |dark| {
        const half = rect(frame.x + (if (dark) frame.w / 2 else 0), frame.y, frame.w / 2, frame.h);
        try c.scene.pushClip(c.pixels(half), 0);
        defer c.scene.popClip() catch unreachable;
        try miniWindow(c, frame, dark);
    }
}

pub fn modes(p: *l.Pane) !void {
    const c = p.f.c;
    const s = p.f.s;
    const cols: usize = @intFromFloat(std.math.clamp(@floor((p.body.w + 14) / (100 + 14)), 1, 3));
    var row: w.Rect = undefined;
    for ([_]Mode{ .system, .light, .dark }, [_]m.Str{ s.local("System", "跟随系统"), s.tr(.light), s.tr(.dark) }, 0..) |mode, name, i| {
        if (i % cols == 0) {
            row = p.row(108);
            row.w = @min(row.w, l.num(cols) * 152 + l.num(cols - 1) * 14);
        }
        const tile = l.column(row, i % cols, cols, 14);
        if (tile.w < 16 or tile.intersect(p.view).isEmpty()) continue;
        const input = try c.control(w.childId(m.id("appearance.mode"), i), tile, true);
        if (input.clicked) {
            s.prefs.Appearance = @tagName(mode);
            try p.f.emit(.{ .set_appearance = mode });
        }
        const active = m.equal(m.fallback(s.prefs.Appearance, "system"), @tagName(mode));
        const frame = rect(tile.x, tile.y, tile.w, 84);
        const pal = c.palette;
        if (active) {
            var shadow = c.pixels(frame);
            shadow[1] += 4 * c.scale;
            try c.scene.shadow(shadow, 8 * c.scale, alpha(if (pal.dark) ui.theme.hex(0) else pal.accent, if (pal.dark) 0.40 else 0.16), 6 * c.scale, c.pixels(frame), false);
        }
        try paintMode(c, frame, mode);
        const edge = if (input.focused and c.focus_visible) pal.focus else if (active) pal.accent else if (input.hovered) pal.border_strong else pal.border;
        try c.border(frame, 8, @splat(0), edge, if (!active) 1 / c.scale else if (pal.preset == .spring_missive) 2 else 1.5);
        try c.labelWeight(rect(tile.x, frame.bottom() + 5, tile.w, 19), name, 12, .medium, if (active) pal.accent else pal.text_muted, true);
    }
}

pub fn themes(p: *l.Pane) !void {
    const c = p.f.c;
    const s = p.f.s;
    var row = p.row(36);
    var x = row.x;
    for (g.presets, g.theme_names, 0..) |preset, key, i| {
        const size = try c.text.measure(preset.label(), .{ .px = 13 * c.scale, .weight = .medium }, 0);
        const width = @min(row.w, @ceil(size.width / c.scale) + 45);
        if (i != 0 and x + width > row.right()) {
            row = p.row(36);
            x = row.x;
        }
        const chip = rect(x, row.y, width, row.h);
        x += width + 8;
        if (chip.intersect(p.view).isEmpty()) continue;
        const input = try c.control(w.childId(m.id("theme"), i), chip, true);
        if (input.clicked) {
            s.prefs.Theme = key;
            try p.f.emit(.{ .set_theme_preset = preset });
        }
        const active = l.selected(&g.theme_names, s.prefs.Theme) == i;
        if (active) {
            try ui.glass.paintLiquidActivePill(c, chip, 9, 1);
        } else try c.border(chip, 9, if (input.hovered) c.palette.surface_hover else c.palette.surface, c.palette.border_subtle, 1 / c.scale);
        if (input.focused and c.focus_visible) try c.border(chip, 9, @splat(0), c.palette.focus, 1 / c.scale);
        const pal = ui.theme.palette(preset, c.palette.dark);
        const dot = rect(chip.x + 12, chip.y + 11, 14, 14);
        try c.box(dot, 7, pal.canvas);
        try c.box(dot, 7, pal.sidebar);
        {
            try c.scene.pushClip(c.pixels(dot.inset(.{ .left = 7 })), 0);
            defer c.scene.popClip() catch unreachable;
            try c.box(dot, 7, pal.primary);
        }
        try c.border(dot, 7, @splat(0), pal.border, 1 / c.scale);
        try c.labelWeight(chip.inset(.{ .left = 33 }), preset.label(), 13, .medium, if (active) c.palette.accent else c.palette.text, false);
    }
}

const wallpapers = [_]m.Str{ "", "preset:alpine-dusk", "preset:prism-waves", "preset:celestial-bloom" };
const hex = ui.theme.hex;

fn sky(c: *w.UiContext, r: w.Rect, inks: [4]w.Color) !void {
    const q = c.pixels(r);
    try c.scene.gradient(q, 6 * c.scale, false, .{ q[0], q[1], q[0] + q[2] * 0.12, q[1] + q[3] }, &.{
        .{ .at = 0, .color = inks[0] },    .{ .at = 0.42, .color = inks[1] },
        .{ .at = 0.68, .color = inks[2] }, .{ .at = 1, .color = inks[3] },
    });
}

fn scenic(c: *w.UiContext, r: w.Rect, index: usize, softness: f32) !void {
    const q = c.pixels(r);
    if (r.isEmpty()) return;
    try c.scene.pushClip(q, 6 * c.scale);
    defer c.scene.popClip() catch unreachable;
    const inks: [4]w.Color = switch (index) {
        0 => .{ hex(0x19294d), hex(0x747eab), hex(0xf2bd9f), hex(0x6876a4) },
        1 => .{ hex(0x192448), hex(0x33486f), hex(0x455e83), hex(0x29496b) },
        else => .{ hex(0x141938), hex(0x3d346d), hex(0x775590), hex(0x2e2452) },
    };
    try sky(c, r, inks);
    if (index == 2) {
        const center = .{ q[0] + q[2] * 0.52, q[1] + q[3] * 0.52 };
        for ([_]f32{ 0.34, 0.58, 0.84 }) |radius| {
            const glow = alpha(hex(0xe1d8ff), 0.45 - softness * 0.30);
            try c.scene.gradient(q, 0, true, .{ center[0], center[1], radius * q[3] * 1.2, 0 }, &.{
                .{ .at = 0.79 - softness * 0.22, .color = @splat(0) }, .{ .at = 0.83, .color = glow }, .{ .at = 0.87 + softness * 0.12, .color = @splat(0) },
            });
        }
        for (0..22) |i| {
            const x = r.x + r.w * l.num((i * 37 + 7) % 97) / 100;
            const y = r.y + r.h * l.num((i * 23 + 9) % 95) / 100;
            const size = r.h * (if (i % 4 == 0) @as(f32, 0.036) else 0.019);
            try c.box(rect(x, y, size, size), size / 2, alpha(hex(0xfff4e8), 0.85 - softness * 0.75));
        }
        return;
    }
    if (index == 0) {
        try c.scene.gradient(q, 0, true, .{ q[0] + q[2] * 0.72, q[1] + q[3] * 0.34, q[3] * 0.5, 0 }, &.{
            .{ .at = 0, .color = hex(0xffe5b6) }, .{ .at = 0.12, .color = hex(0xffebcd) }, .{ .at = 0.20 + softness * 0.25, .color = alpha(hex(0xffd6b1), 0.42) }, .{ .at = 1, .color = @splat(0) },
        });
    }
    // Sample the reference wallpaper's ridgelines and silk crests across the thumbnail.
    // Integral pixel boundaries keep adjacent gradient strips continuous at fractional DPI.
    const pieces: usize = @intFromFloat(@max(1, @min(80, @floor(q[2]))));
    for (0..pieces) |i| {
        const u = (l.num(i) + 0.5) / l.num(pieces);
        const x = @round(q[0] + q[2] * l.num(i) / l.num(pieces));
        const next = @round(q[0] + q[2] * l.num(i + 1) / l.num(pieces));
        const stripe: ui.scene.Rect = .{ x, q[1], next - x, q[3] };
        const axis: ui.scene.Vec4 = .{ x, q[1], x, q[1] + q[3] };
        if (index == 0) {
            const heights = [4]f32{
                0.52 + 0.075 * @sin(u * 5.4 + 0.6) + 0.032 * @sin(u * 11.7 + 1.9) - 0.04 * @cos(u * 2.8),
                0.62 + 0.065 * @sin(u * 4.6 + 2.2) + 0.038 * @cos(u * 9.8 + 0.4),
                0.73 + 0.055 * @cos(u * 5.1 + 1.1) + 0.028 * @sin(u * 13.2 + 2.7),
                0.84 + 0.045 * @sin(u * 3.9 + 3.0) + 0.020 * @cos(u * 10.5 + 0.9),
            };
            for (heights, [_]u24{ 0x6d7894, 0x485979, 0x334463, 0x172640 }) |h, color| {
                const fade = 0.012 + softness * 0.15;
                try c.scene.gradient(stripe, 0, false, axis, &.{ .{ .at = h - fade, .color = alpha(hex(color), 0) }, .{ .at = h + fade, .color = hex(color) } });
            }
        } else {
            const crests = [3]f32{ 0.25 + 0.14 * @sin(u * 4.2 + 0.5), 0.50 + 0.17 * @sin(u * 3.4 + 1.9), 0.76 + 0.13 * @cos(u * 3.9 + 0.8) };
            for (crests, [_]u24{ 0x60f0d5, 0xbca4ff, 0xf5b2a0 }) |h, color| {
                const span = 0.14 + softness * 0.16;
                const peak = alpha(hex(color), 0.94 - 0.36 * softness);
                try c.scene.gradient(stripe, 0, false, axis, &.{ .{ .at = h - span, .color = alpha(hex(color), 0) }, .{ .at = h - 0.026, .color = peak }, .{ .at = h, .color = ui.theme.mix(peak, hex(0xffffff), 0.42 - 0.35 * softness) }, .{ .at = h + span, .color = alpha(hex(color), 0) } });
            }
        }
    }
}

pub const PreviewKind = enum { glass, blur, clarity };
pub fn settingsSliderPreview(c: *w.UiContext, r: w.Rect, kind: PreviewKind, value: u8, wallpaper_key: m.Str) !void {
    const fraction = l.num(value) / 100;
    if (kind == .glass) {
        const q = c.pixels(r);
        try c.scene.gradient(q, 6 * c.scale, false, .{ q[0], q[1], q[0] + q[2], q[1] + q[3] }, &.{
            .{ .at = 0, .color = c.palette.accent_fill }, .{ .at = 0.5, .color = ui.theme.hex(0xc0b4e3) }, .{ .at = 1, .color = c.palette.primary },
        });
        const tile = r.inset(.symmetric(8, 5));
        try c.border(tile, 4, alpha(c.palette.panel_opaque, 0.96 - 0.78 * fraction), alpha(ui.theme.hex(0xffffff), 0.82), 1 / c.scale);
        try c.box(rect(tile.x + 4, tile.y + 5, tile.w * 0.56, 2), 1, alpha(c.palette.text, 0.54));
    } else {
        const preset = l.selected(&wallpapers, wallpaper_key);
        try scenic(c, r, if (preset == 0) 0 else preset - 1, if (kind == .blur) fraction else 0);
        if (kind == .clarity) {
            try c.box(r, 6, alpha(ui.theme.hex(0x11192d), 0.70 * fraction));
            try c.labelWeight(r, "Aa", 13, .semibold, ui.theme.hex(0xffffff), true);
        }
    }
    try c.border(r, 6, @splat(0), c.palette.border, 1 / c.scale);
}
pub fn sliderRow(p: *l.Pane, key: u64, title: m.Str, desc: m.Str, kind: PreviewKind, value: i32, divider: bool) !?u8 {
    const area = try p.flatRow(title, desc, 250, 28, divider);
    if (area.intersect(p.view).isEmpty()) return null;
    const swatch = rect(area.x, area.y, @min(area.w * 0.25, 52), 28);
    const result = try p.percentControl(key, area.inset(.{ .left = swatch.w + 8 }), value);
    try settingsSliderPreview(p.f.c, swatch, kind, result orelse @intCast(std.math.clamp(value, 0, 100)), p.f.s.prefs.Wallpaper);
    return result;
}

pub fn wallpaper(p: *l.Pane) !void {
    const c = p.f.c;
    const s = p.f.s;
    const names = [_]m.Str{ s.local("None", "无"), s.local("Alpine Dusk", "山间薄雾"), s.local("Prism Waves", "丝绸波纹"), s.local("Starlight", "星野"), s.local("Choose image…", "选择图片…") };
    const custom = s.prefs.CustomWallpapers orelse &.{};
    const current = s.prefs.Wallpaper;
    const extra = for (wallpapers) |key| {
        if (m.equal(key, current)) break false;
    } else for (custom) |key| {
        if (m.equal(key, current)) break false;
    } else true;
    const cols: usize = @intFromFloat(std.math.clamp(@floor((p.body.w + 8) / 92), 1, 5));
    var row: w.Rect = undefined;
    for (0..names.len + custom.len + @intFromBool(extra)) |i| {
        if (i % cols == 0) {
            row = p.row(77);
            row.w = @min(row.w, l.num(cols) * 104 + l.num(cols - 1) * 8);
        }
        const tile = l.column(row, i % cols, cols, 8);
        if (tile.intersect(p.view).isEmpty()) continue;
        const frame = rect(tile.x, tile.y, tile.w, 54);
        const choose = i == wallpapers.len;
        const value = if (i < wallpapers.len) wallpapers[i] else if (choose) "" else if (i < names.len + custom.len) custom[i - names.len] else current;
        const active = !choose and m.equal(s.prefs.Wallpaper, value);
        const input = try c.control(w.childId(m.id("wallpaper"), i), tile, true);
        const edge = if (input.focused and c.focus_visible) c.palette.focus else if (active) c.palette.accent else if (input.hovered or choose) c.palette.border_strong else c.palette.border;
        if (i > 0 and i < wallpapers.len) {
            try scenic(c, frame, i - 1, 0);
        } else if (i == 0) {
            try sky(c, frame, .{ c.palette.canvas, ui.theme.mix(c.palette.canvas, c.palette.accent_fill, 0.20), ui.theme.mix(c.palette.canvas, c.palette.primary, 0.28), c.palette.panel_opaque });
        } else {
            try c.box(frame, 8, if (input.hovered) c.palette.surface_hover else c.palette.canvas);
            if (choose or i >= names.len) try c.icon(if (choose) .plus else .image, l.centered(frame, 18, 18), c.palette.text_muted);
        }
        try c.scene.border(c.pixels(frame), 8 * c.scale, @splat(0), edge, @splat(if (active) 2 * c.scale else 1), choose);
        if (active) try w.selectionBadge(c, rect(frame.right() - 18, frame.y + 4, 14, 14));
        const name = if (i < names.len) names[i] else std.fs.path.basename(value);
        try c.labelWeight(rect(tile.x, frame.bottom() + 4, tile.w, 19), name, 12, .medium, if (active) c.palette.accent else c.palette.text_muted, true);
        if (input.clicked) {
            if (choose) try p.f.emit(.choose_wallpaper_file) else {
                s.prefs.Wallpaper = value;
                try p.f.emit(.{ .set_wallpaper = value });
            }
        }
    }
}
