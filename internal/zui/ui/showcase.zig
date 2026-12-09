const std = @import("std");
const draw = @import("scene.zig");
const t = @import("theme.zig");
const fonts = @import("text.zig");
const num = draw.number;
pub const Action = enum { firefly, nebula, graphite, light, dark, palette, typography, minimize, maximize, close };
const options = [_]t.Preset{ .spring_missive, .nebula, .graphite };
pub const State = struct { preset: t.Preset = .spring_missive, dark: bool = true, tab: bool = false, hover: ?Action = null };
pub const Geometry = struct {
    scale: f32,
    x: f32,
    y: f32,
    chrome: f32,
    w: f32,
    pub fn init(w: u32, h: u32, dpi: u32) Geometry {
        const dp = num(dpi) / 96;
        const top = 48 * dp;
        const sc = @max(0.25, @min((num(w) - 24 * dp) / 1000, (num(h) - top - 14 * dp) / 612));
        return .{ .w = num(w), .chrome = dp, .scale = sc, .x = (num(w) - 1000 * sc) / 2, .y = top + (num(h) - top - 612 * sc) / 2 };
    }
    pub fn hit(g: Geometry, x: f32, y: f32) ?Action {
        if (y < 48 * g.chrome and x >= g.w - 138 * g.chrome) {
            return if (x >= g.w - 46 * g.chrome) .close else if (x >= g.w - 92 * g.chrome) .maximize else .minimize;
        }
        for (controls) |c| {
            const px = (x - g.x) / g.scale;
            const py = (y - g.y) / g.scale;
            if (px >= c.q[0] and py >= c.q[1] and px < c.q[0] + c.q[2] and py < c.q[1] + c.q[3]) return c.action;
        }
        return null;
    }
};
const Control = struct { action: Action, q: draw.Rect };
const controls = [_]Control{
    .{ .action = .firefly, .q = .{ 24, 186, 330, 64 } },     .{ .action = .nebula, .q = .{ 24, 258, 330, 64 } }, .{ .action = .graphite, .q = .{ 24, 330, 330, 64 } },
    .{ .action = .light, .q = .{ 28, 466, 156, 40 } },       .{ .action = .dark, .q = .{ 186, 466, 164, 40 } },  .{ .action = .palette, .q = .{ 464, 321, 106, 34 } },
    .{ .action = .typography, .q = .{ 577, 321, 125, 34 } },
};
const Painter = struct {
    s: *draw.Scene,
    e: *fonts.Engine,
    g: Geometry,
    fn rect(p: Painter, q: draw.Rect) draw.Rect {
        return .{ p.g.x + q[0] * p.g.scale, p.g.y + q[1] * p.g.scale, q[2] * p.g.scale, q[3] * p.g.scale };
    }
    fn box(p: Painter, q: draw.Rect, r: f32, c: t.Color) !void {
        try p.s.box(p.rect(q), r * p.g.scale, c);
    }
    fn line(p: Painter, q: draw.Rect, r: f32, fill: t.Color, stroke: t.Color) !void {
        try p.s.border(p.rect(q), r * p.g.scale, fill, stroke, @splat(@max(1, p.g.scale)), false);
    }
    fn label(p: Painter, x: f32, y: f32, size: f32, weight: @FieldType(fonts.FontSpec, "weight"), mono: bool, c: t.Color, str: []const u8) !void {
        const at = p.rect(.{ x, y, 0, 0 });
        var layout = try p.e.layoutLines(p.s.a, str, .{ .px = size * p.g.scale, .weight = weight, .mono = mono }, 0, .none, false);
        defer layout.deinit();
        try layout.emitGlyphs(p.s, at[0], at[1], c);
    }
    fn grad(p: Painter, q: draw.Rect, r: f32, stops: []const draw.Stop) !void {
        const z = p.rect(q);
        try p.s.gradient(z, r * p.g.scale, false, .{ z[0], z[1], z[0] + z[2], z[1] + z[3] }, stops);
    }
    fn glow(p: Painter, q: draw.Rect, x: f32, y: f32, r: f32, c: t.Color) !void {
        const z = p.rect(.{ x, y, r, 0 });
        try p.s.gradient(p.rect(q), 0, true, z, &.{ .{ .at = 0, .color = c }, .{ .at = 1, .color = t.withAlpha(c, 0) } });
    }
};
pub fn paint(s: *draw.Scene, e: *fonts.Engine, g: Geometry, state: State, adapter: []const u8) !void {
    const pal = t.palette(state.preset, state.dark);
    s.clear = pal.canvas;
    const p = Painter{ .s = s, .e = e, .g = g };
    const chrome = Painter{ .s = s, .e = e, .g = .{ .scale = g.chrome, .x = 0, .y = 0, .w = g.w, .chrome = g.chrome } };
    try chrome.box(.{ 0, 47, g.w / g.chrome, 1 }, 0, pal.border_subtle);
    try chrome.box(.{ 19, 14, 19, 19 }, 6, pal.accent_fill);
    try chrome.box(.{ 25, 18, 3, 11 }, 1, pal.accent_fg);
    try chrome.box(.{ 29, 19, 3, 4 }, 1, pal.accent_fg);
    try chrome.box(.{ 29, 25, 4, 3 }, 1, pal.accent_fg);
    try chrome.label(49, 11, 17, .semibold, false, pal.text, "Kephal");
    try chrome.label(114, 15, 12, .regular, false, pal.text_muted, "/   Studio");
    try p.label(24, 15, 12, .semibold, true, pal.accent, "WORKSPACE  /  SETTINGS");
    try p.label(21, 36, 48, .semibold, false, pal.text, "Appearance");
    try p.label(25, 106, 15, .regular, false, pal.text_muted, "Kephal · 纯 Zig ZUI Vulkan 1.3 原生界面");
    try p.label(24, 153, 17, .semibold, false, pal.text, "Color theme");
    const stage = draw.Rect{ 385, 150, 591, 373 };
    const sq = p.rect(stage);
    try s.pushClip(sq, 20 * g.scale);
    const backdrop = atmosphere(state.preset, state.dark);
    try p.grad(stage, 0, &.{ .{ .at = 0, .color = backdrop[0] }, .{ .at = 0.52, .color = backdrop[1] }, .{ .at = 1, .color = backdrop[2] } });
    try p.glow(stage, 837, 258, 212, t.withAlpha(backdrop[3], 0.8));
    try p.glow(stage, 510, 479, 230, t.withAlpha(backdrop[2], 0.8));
    try p.label(412, 170, 11, .semibold, true, t.withAlpha(t.hex(0xffffff), 0.85), "MATERIAL PREVIEW");
    try p.box(.{ 824, 191, 74, 74 }, 37, t.withAlpha(backdrop[3], 0.80));
    try p.box(.{ 554, 385, 600, 264 }, 132, t.withAlpha(backdrop[0], 0.44));
    try p.box(.{ 282, 440, 526, 190 }, 95, t.withAlpha(backdrop[3], 0.33));
    // Two translucent swatch cards cross the lens edge, making refraction visible.
    try p.line(.{ 405, 284, 129, 94 }, 11, t.withAlpha(backdrop[0], 0.51), t.withAlpha(backdrop[3], 0.32));
    try p.box(.{ 418, 298, 29, 29 }, 8, t.withAlpha(backdrop[3], 0.70));
    try p.box(.{ 418, 345, 75, 4 }, 2, t.withAlpha(backdrop[3], 0.48));
    try p.box(.{ 418, 356, 50, 3 }, 2, t.withAlpha(backdrop[3], 0.26));
    try p.line(.{ 831, 389, 127, 104 }, 11, t.withAlpha(backdrop[0], 0.52), t.withAlpha(backdrop[3], 0.32));
    for (0..6) |n| {
        const height = 12 + draw.number(n % 4) * 8;
        try p.box(.{ 846 + draw.number(n) * 16, 463 - height, 9, height }, 3, t.withAlpha(backdrop[3], 0.58));
    }
    try s.popClip();
    const panel = draw.Rect{ 438, 242, 482, 231 };
    try s.backdropGlass(p.rect(panel), 18 * g.scale, pal, g.scale);
    try p.line(panel, 18, @splat(0), t.withAlpha(pal.text, 0.15));
    try p.label(464, 261, 28, .semibold, false, pal.text, "Liquid Glass");
    try p.label(781, 273, 12, .regular, true, pal.text_muted, "60%  GLASS");
    for (options, 0..) |id, j| {
        const c = controls[j];
        const q = c.q;
        const selected = id == state.preset;
        const hover = state.hover == c.action;
        try p.line(q, 11, if (selected) pal.accent_surface else if (hover) pal.surface_hover else pal.surface, if (selected) t.withAlpha(pal.accent, 0.75) else pal.border);
        const colors = atmosphere(id, true);
        try p.grad(.{ q[0] + 11, q[1] + 10, 63, 44 }, 7, &.{ .{ .at = 0, .color = colors[0] }, .{ .at = 0.55, .color = colors[1] }, .{ .at = 1, .color = colors[3] } });
        try p.box(.{ q[0] + 51, q[1] + 16, 12, 12 }, 6, t.withAlpha(colors[3], 0.8));
        try p.label(q[0] + 88, q[1] + 17, 18, .semibold, false, pal.text, id.label());
        try p.line(.{ q[0] + 292, q[1] + 23, 17, 17 }, 9, if (selected) pal.accent else @splat(0), if (selected) pal.accent else pal.border_strong);
        if (selected) try p.box(.{ q[0] + 297, q[1] + 28, 7, 7 }, 4, pal.accent_fg);
    }
    try p.label(24, 423, 17, .semibold, false, pal.text, "Appearance mode");
    try p.line(.{ 24, 462, 330, 48 }, 12, pal.surface, pal.border);
    for (controls[3..5], 0..) |c, j| {
        const active = state.dark == (j == 1);
        if (active or state.hover == c.action) try p.box(c.q, 8, if (active) pal.accent_surface else pal.surface_hover);
        try p.label(c.q[0] + 49, c.q[1] + 8, 16, if (active) .semibold else .regular, false, if (active) pal.accent else pal.text_muted, if (j == 0) "Light" else "Dark");
    }
    for (controls[5..], 0..) |c, j| {
        const active = state.tab == (j == 1);
        try p.box(c.q, 17, if (active) pal.primary_fill else if (state.hover == c.action) pal.surface_hover else @splat(0));
        try p.label(c.q[0] + 19, c.q[1] + 6, 14, .semibold, false, if (active) pal.primary_fg else pal.text, if (j == 0) "Palette" else "Typography");
    }
    try p.box(.{ 464, 371, 426, 1 }, 0, pal.border);
    if (state.tab) {
        try p.label(464, 386, 20, .semibold, false, pal.text, "你好 Kephal");
        try p.label(464, 426, 13, .regular, true, pal.text_muted, "0123456789  /  Cascadia Mono");
    } else {
        const swatches = [_]t.Color{ pal.accent, pal.primary, pal.success, pal.warning, pal.danger };
        const names = [_][]const u8{ "Accent", "Primary", "Success", "Warning", "Danger" };
        for (swatches, names, 0..) |c, name, j| {
            const x = 464 + num(j) * 87;
            try p.box(.{ x, 389, 76, 25 }, 6, c);
            try p.label(x, 424, 12, .regular, false, pal.text_muted, name);
        }
    }
    try p.box(.{ 24, 551, 952, 1 }, 0, pal.border_subtle);
    try p.box(.{ 25, 576, 7, 7 }, 4, pal.success);
    try p.label(42, 567, 15, .semibold, false, pal.text, adapter);
    for ([_]Action{ .minimize, .maximize, .close }, 0..) |act, j| {
        const x = g.w / g.chrome - 138 + num(j) * 46;
        if (state.hover == act) try chrome.box(.{ x, 0, 46, 47 }, 0, if (act == .close) pal.danger_surface else pal.surface_hover);
        switch (act) {
            .minimize => try chrome.box(.{ x + 18, 23, 10, 1 }, 0, pal.text),
            .maximize => try chrome.line(.{ x + 18, 18, 10, 10 }, 1, @splat(0), pal.text),
            else => try chrome.label(x + 15, 8, 22, .regular, false, pal.text, "×"),
        }
    }
}
pub fn telemetry(s: *draw.Scene, e: *fonts.Engine, g: Geometry, state: State, value: []const u8) !void {
    const p = Painter{ .s = s, .e = e, .g = g };
    const pal = t.palette(state.preset, state.dark);
    try p.line(.{ 535, 560, 441, 37 }, 18, pal.surface, pal.border);
    try p.label(551, 570, 12, .regular, true, pal.text_muted, value);
}
fn atmosphere(id: t.Preset, dark: bool) [4]t.Color {
    return switch (id) {
        .spring_missive => if (dark) .{ t.hex(0x172c47), t.hex(0x247c80), t.hex(0x486992), t.hex(0xc1dfa5) } else .{ t.hex(0x466774), t.hex(0x79b5a6), t.hex(0xc0b49d), t.hex(0xf1d7a2) },
        .nebula => if (dark) .{ t.hex(0x30254b), t.hex(0x705a9a), t.hex(0x3b557a), t.hex(0xf0afc4) } else .{ t.hex(0x70669a), t.hex(0xb5a2cd), t.hex(0x8aaebd), t.hex(0xf4c2d6) },
        .graphite => if (dark) .{ t.hex(0x262b31), t.hex(0x515b60), t.hex(0x343e47), t.hex(0xced3cc) } else .{ t.hex(0x707978), t.hex(0x95a0a3), t.hex(0x79848b), t.hex(0xe1ddd3) },
    };
}
