const std = @import("std");
const ui = @import("ui");
const w = ui.widgets;
const m = @import("mod.zig");
const l = @import("controls.zig");
const g = @import("tabs_general.zig");
const matches = @import("settings_modal.zig").matches;
const Mode = @import("app").prefs.AppearanceMode;
const ChatFont = @import("app").prefs.ChatFont;
const StreamTextPrefs = @import("app").prefs.StreamTextPrefs;
const stream = ui.stream_text;
const syntax = @import("rich").syntax;
const rect = w.rect;
const alpha = ui.theme.withAlpha;
const hex = ui.theme.hex;

fn desktopRect(r: w.Rect, zoom: f32) w.Rect {
    return rect(r.x / zoom, r.y / zoom, r.w / zoom, r.h / zoom);
}

fn miniWindow(c: *w.UiContext, r: w.Rect, dark: bool) !void {
    const outer = c.palette;
    defer c.palette = outer;
    var pal = ui.theme.palette(outer.preset, dark);
    pal.glass_level = outer.glass_level;
    pal.wallpaper_blur = outer.wallpaper_blur;
    pal.wallpaper_clarity = outer.wallpaper_clarity;
    c.palette = pal;
    try previewBackdrop(m.Frame.get(c).s, c, r);
    const sidebar = rect(r.x, r.y, 38, r.h);
    try c.box(sidebar, 0, alpha(pal.sidebar, 0.78));
    for (0..2) |i| try c.box(rect(sidebar.x + 6 + l.num(i) * 7, sidebar.y + 7, 4, 4), 2, if (i == 0) pal.accent else pal.text_subtle);
    const body = r.inset(.{ .left = 44, .right = 6, .top = 9, .bottom = 6 });
    try c.box(rect(body.right() - 36, body.y, 36, 8), 4, pal.accent_surface);
    for ([_]f32{ 0.72, 0.58, 0.40 }, 0..) |width, i| try c.box(rect(body.x, body.y + 18 + 5 * l.num(i), width * body.w, 2), 1, alpha(pal.text_muted, 0.45));
    try c.border(rect(body.x, body.bottom() - 14, body.w, 14), 7, pal.surface_raised, pal.border, 1);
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
    const frame_w: f32 = if (c.viewport.w < 840) 132 else 152;
    const cols: usize = @intFromFloat(std.math.clamp(@floor((p.body.w + 14) / (frame_w + 14)), 1, 3));
    const mode_list = [_]Mode{ .system, .light, .dark };
    const mode_names = [_]m.Str{ s.local("System", "跟随系统"), s.tr(.light), s.tr(.dark) };
    var tiles: [3]?w.Rect = @splat(null);
    var inputs: [3]w.Interaction = @splat(.{});
    var row: w.Rect = undefined;
    for (mode_list, 0..) |mode, i| {
        if (i % cols == 0) {
            row = p.row(108);
            row.w = @min(row.w, l.num(cols) * frame_w + l.num(cols - 1) * 14);
        }
        const tile = l.column(row, i % cols, cols, 14);
        if (tile.w < 16 or tile.intersect(p.view).isEmpty()) continue;
        tiles[i] = tile;
        inputs[i] = try c.control(w.childId(m.id("appearance.mode"), i), tile, true);
        if (inputs[i].clicked) {
            s.prefs.Appearance = @tagName(mode);
            try p.f.emit(.{ .set_appearance = mode });
        }
    }
    const pal = c.palette;
    var active_idx: usize = 0;
    var active_frame: ?w.Rect = null;
    for (mode_list, 0..) |mode, i| {
        if (m.equal(m.fallback(s.prefs.Appearance, "system"), @tagName(mode))) {
            active_idx = i;
            if (tiles[i]) |tile| active_frame = rect(tile.x, tile.y, tile.w, 84);
            break;
        }
    }
    var ring_r: ?w.Rect = null;
    if (active_frame) |af| {
        const anim_r_motion = try c.liquidPill(m.id("appearance.mode.ring"), active_idx, rect(af.x - p.body.x, af.y - p.start, af.w, af.h), true, 0.04, c.focus_visible);
        var anim_r = anim_r_motion.bounds;
        anim_r.x += p.body.x;
        anim_r.y += p.start;
        ring_r = anim_r;
        if (anim_r_motion.lift > 0.005) try anim_r_motion.paint(c, anim_r, 8, anim_r_motion.lift);
        var shadow = c.pixels(anim_r);
        shadow[1] += 4 * c.scale;
        try c.scene.shadow(shadow, 8 * c.scale, alpha(if (pal.dark) hex(0) else pal.accent, if (pal.dark) 0.40 else 0.16), 6 * c.scale, c.pixels(anim_r), false);
    }
    for (mode_list, mode_names, 0..) |mode, name, i| {
        const tile = tiles[i] orelse continue;
        const input = inputs[i];
        const active = i == active_idx;
        const frame = rect(tile.x, tile.y, tile.w, 84);
        try paintMode(c, frame, mode);
        if (!active) {
            const edge = if (input.focused and c.focus_visible) pal.focus else if (input.hovered) pal.border_strong else pal.border;
            try c.border(frame, 8, @splat(0), edge, 1 / c.scale);
        } else if (input.focused and c.focus_visible) {
            try c.border(frame, 8, @splat(0), pal.focus, 1.5);
        }
        try c.labelWeight(rect(tile.x, frame.bottom() + 7, tile.w, 19), name, 12, .medium, if (active) pal.text else pal.text_muted, true);
    }
    if (ring_r) |rr| {
        if (!(inputs[active_idx].focused and c.focus_visible)) {
            try c.border(rr, 8, @splat(0), pal.accent, 1.5);
        }
    }
}

pub fn themes(p: *l.Pane) !void {
    const c = p.f.c;
    const s = p.f.s;
    var row = p.row(36);
    var x = row.x;
    var chips: [g.presets.len]?w.Rect = @splat(null);
    var inputs: [g.presets.len]w.Interaction = @splat(.{});
    for (g.presets, g.theme_names, 0..) |preset, key, i| {
        const size = try c.text.measure(preset.label(), .{ .px = 12.5 * c.scale, .weight = .medium }, 0);
        const width = @min(row.w, @ceil(size.width / c.scale) + 45);
        if (i != 0 and x + width > row.right()) {
            row = p.row(36);
            x = row.x;
        }
        const chip = rect(x, row.y, width, row.h);
        x += width + 8;
        if (chip.intersect(p.view).isEmpty()) continue;
        chips[i] = chip;
        const chip_id = w.childId(m.id("theme"), i);
        inputs[i] = try c.control(chip_id, chip, true);
        if (inputs[i].clicked) {
            s.prefs.Theme = key;
            try p.f.emit(.{ .set_theme_preset = preset });
        }
    }
    const active_idx = l.selected(&g.theme_names, s.prefs.Theme);
    for (g.presets, 0..) |_, i| {
        const chip = chips[i] orelse continue;
        if (i == active_idx) continue;
        const chip_id = w.childId(m.id("theme"), i);
        const ht = try c.tween(w.childId(chip_id, 777), if (inputs[i].hovered) 1.0 else 0.0, 0.15, .softEase);
        const rest_bg = l.glassTint(c.palette, 0.58, 0.52);
        const hov_bg = l.glassTint(c.palette, 0.84, 0.64);
        const bg = ui.theme.mix(rest_bg, hov_bg, ht);
        const edge = ui.theme.mix(c.palette.border_subtle, c.palette.border_strong, ht);
        try c.border(chip, 8, bg, edge, 1 / c.scale);
    }
    if (chips[active_idx]) |sel_chip| {
        const pill_motion = try c.liquidPill(m.id("theme.pill"), active_idx, rect(sel_chip.x - p.body.x, sel_chip.y - p.start, sel_chip.w, sel_chip.h), true, 0.08, c.focus_visible);
        var pill = pill_motion.bounds;
        pill.x += p.body.x;
        pill.y += p.start;
        if (!pill.intersect(p.view).isEmpty()) try pill_motion.paint(c, pill, 8, 1);
    }
    for (g.presets, 0..) |preset, i| {
        const chip = chips[i] orelse continue;
        const input = inputs[i];
        if (input.focused and c.focus_visible) try c.border(chip, 8, @splat(0), c.palette.focus, 1 / c.scale);
        const pal = ui.theme.palette(preset, c.palette.dark);
        const dot = rect(chip.x + 12, chip.y + 11, 14, 14);
        try c.box(dot, 7, pal.canvas);
        try c.box(dot, 7, pal.sidebar);
        {
            try c.scene.pushClip(c.pixels(dot.inset(.{ .left = 7 })), 0);
            defer c.scene.popClip() catch unreachable;
            try c.box(dot, 7, hex(switch (preset) {
                .spring_missive => 0x24b3a2,
                .nebula => 0x8b5cf6,
                .graphite => 0x2f2f2f,
                .velvet_eclipse => 0x9a2e4b,
                .glacier_violet => 0x7c6eb8,
                .wonder_horizon => 0xc64a9e,
                .aurora_slate => 0x2b8b84,
            }));
        }
        try c.border(dot, 7, @splat(0), pal.border_strong, 1 / c.scale);
        try c.labelWeight(chip.inset(.{ .left = 33 }), preset.label(), 12.5, .medium, c.palette.text, false);
    }
}

pub const wallpapers = [_]m.Str{ "", "preset:alpine-dusk", "preset:prism-waves", "preset:celestial-bloom" };

fn sky(c: *w.UiContext, r: w.Rect, inks: [4]w.Color) !void {
    const q = c.pixels(r);
    try c.scene.gradient(q, 6 * c.scale, false, .{ q[0], q[1], q[0] + q[2] * 0.12, q[1] + q[3] }, &.{
        .{ .at = 0, .color = inks[0] },    .{ .at = 0.42, .color = inks[1] },
        .{ .at = 0.68, .color = inks[2] }, .{ .at = 1, .color = inks[3] },
    });
}

fn scenic(c: *w.UiContext, s: *m.SettingsState, r: w.Rect, index: usize, softness: f32) !void {
    const q = c.pixels(r);
    if (r.isEmpty()) return;
    try c.scene.pushClip(q, 6 * c.scale);
    defer c.scene.popClip() catch unreachable;
    if (index != 2) {
        const fade = std.math.clamp(softness, 0, 1);
        if (fade < 1) try c.scene.glyph(q, try landscape(c, s, index, false), @splat(1), true);
        if (fade > 0) try c.scene.glyph(q, try landscape(c, s, index, true), .{ 1, 1, 1, fade }, true);
        return;
    }
    try sky(c, r, .{ hex(0x141938), hex(0x3d346d), hex(0x775590), hex(0x2e2452) });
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
}

// Rasterize the two strip-based landscapes once per atlas. A sharp and a soft
// endpoint bound the cache even during a continuous drag or a window resize.
const thumb_w = 160;
const thumb_h = 80;
fn landscape(c: *w.UiContext, s: *m.SettingsState, index: usize, soft: bool) !ui.scene.Rect {
    bindThumbAtlas(s, c);
    const key = w.childId(m.id("wallpaper.landscape"), 2 * index + @as(usize, @intFromBool(soft)));
    if (s.wp_thumb_cache.get(key)) |uv| return uv;
    try s.wp_thumb_cache.ensureUnusedCapacity(s.allocator, 1);
    const pixels = try c.temp().alloc(u8, thumb_w * thumb_h * 4);
    const inks: [4]w.Color = if (index == 0)
        .{ hex(0x19294d), hex(0x747eab), hex(0xf2bd9f), hex(0x6876a4) }
    else
        .{ hex(0x192448), hex(0x33486f), hex(0x455e83), hex(0x29496b) };
    const softness: f32 = @floatFromInt(@intFromBool(soft));
    const mix = ui.theme.mix;
    for (0..thumb_w) |x| {
        const u = (l.num(x) + 0.5) / thumb_w;
        const heights = [4]f32{
            0.52 + 0.075 * @sin(u * 5.4 + 0.6) + 0.032 * @sin(u * 11.7 + 1.9) - 0.04 * @cos(u * 2.8),
            0.62 + 0.065 * @sin(u * 4.6 + 2.2) + 0.038 * @cos(u * 9.8 + 0.4),
            0.73 + 0.055 * @cos(u * 5.1 + 1.1) + 0.028 * @sin(u * 13.2 + 2.7),
            0.84 + 0.045 * @sin(u * 3.9 + 3.0) + 0.020 * @cos(u * 10.5 + 0.9),
        };
        const crests = [3]f32{ 0.25 + 0.14 * @sin(u * 4.2 + 0.5), 0.50 + 0.17 * @sin(u * 3.4 + 1.9), 0.76 + 0.13 * @cos(u * 3.9 + 0.8) };
        for (0..thumb_h) |y| {
            const v = (l.num(y) + 0.5) / thumb_h;
            const t = (v + 0.48 * u) / 1.0576;
            var color = if (t < 0.42) mix(inks[0], inks[1], t / 0.42) else if (t < 0.68) mix(inks[1], inks[2], (t - 0.42) / 0.26) else mix(inks[2], inks[3], (t - 0.68) / 0.32);
            if (index == 0) {
                const dx = (u - 0.72) * 2;
                const dy = v - 0.34;
                const r = @sqrt(dx * dx + dy * dy) * 2;
                const edge = 0.20 + 0.25 * softness;
                const glow = if (r < edge) 1 - 0.58 * std.math.clamp((r - 0.12) / (edge - 0.12), 0, 1) else 0.42 * (1 - r) / (1 - edge);
                color = mix(color, mix(hex(0xffebcd), hex(0xffd6b1), r / edge), glow);
                const fade = 0.012 + softness * 0.15;
                for (heights, [_]u24{ 0x6d7894, 0x485979, 0x334463, 0x172640 }) |h, ink| {
                    color = mix(color, hex(ink), 0.5 + (v - h) / (2 * fade));
                }
            } else {
                const span = 0.14 + softness * 0.16;
                for (crests, [_]u24{ 0x60f0d5, 0xbca4ff, 0xf5b2a0 }) |h, ink| {
                    const a = (0.94 - 0.36 * softness) * std.math.clamp((v - h + span) / (span - 0.026), 0, 1);
                    const crest = mix(hex(ink), hex(0xffffff), (0.42 - 0.35 * softness) * std.math.clamp((v - h + 0.026) / 0.026, 0, 1));
                    color = mix(color, crest, a * (1 - @max(0, v - h) / span));
                }
            }
            const off = (y * thumb_w + x) * 4;
            for (color, 0..) |channel, i| pixels[off + i] = @intFromFloat(@round(channel * 255));
        }
    }
    const uv = try c.text.cacheColorRect(thumb_w, thumb_h, pixels);
    s.wp_thumb_cache.putAssumeCapacity(key, uv);
    return uv;
}

fn bindThumbAtlas(s: *m.SettingsState, c: *w.UiContext) void {
    const engine_addr = @intFromPtr(&c.text);
    if (s.wp_thumb_engine != engine_addr) {
        s.wp_thumb_cache.clearRetainingCapacity();
        s.wp_thumb_engine = engine_addr;
    }
}

fn wallpaperCaption(c: *w.UiContext, frame: w.Rect, label: m.Str) !void {
    const bar = rect(frame.x, frame.bottom() - 20, frame.w, 20);
    const q = c.pixels(bar);
    const ink = hex(0x0a0e18);
    try c.scene.gradient(q, 0, false, .{ q[0], q[1], q[0], q[1] + q[3] }, &.{
        .{ .at = 0, .color = alpha(ink, 0.14) },
        .{ .at = 0.32, .color = alpha(ink, 0.64) },
        .{ .at = 0.8, .color = ink },
        .{ .at = 1, .color = ink },
    });
    try c.labelWeight(bar.inset(.symmetric(6, 0)), label, 10.5, .medium, hex(0xffffff), false);
}

fn cacheThumb(s: *m.SettingsState, c: *w.UiContext, wp: m.CustomWallpaper) !?ui.scene.Rect {
    const rgba = wp.thumbnail_rgba orelse return null;
    if (wp.thumb_w == 0 or wp.thumb_h == 0) return null;
    bindThumbAtlas(s, c);
    const hash = m.keyed(m.id(wp.ref), rgba[0..@min(rgba.len, 64)]);
    if (s.wp_thumb_cache.get(hash)) |uv| return uv;
    const uv = c.text.cacheColorRect(wp.thumb_w, wp.thumb_h, rgba) catch return null;
    try s.wp_thumb_cache.put(s.allocator, hash, uv);
    return uv;
}

pub const PreviewKind = enum { glass, blur, clarity };

fn defaultPercent(kind: PreviewKind) u8 {
    return switch (kind) {
        .glass => 60,
        .blur => 25,
        .clarity => 50,
    };
}

fn settingsSliderPreview(c: *w.UiContext, s: *m.SettingsState, r: w.Rect, kind: PreviewKind, value: u8, wallpaper_key: m.Str) !void {
    const fraction = l.num(value) / 100;
    const pal = c.palette;
    if (kind == .glass) {
        const q = c.pixels(r);
        try c.scene.pushClip(q, 6 * c.scale);
        defer c.scene.popClip() catch unreachable;
        const gcols: [3]u24 = switch (pal.preset) {
            .spring_missive => if (pal.dark) .{ 0x132f34, 0x1e4745, 0x393424 } else .{ 0x88dccb, 0xd9ece3, 0xebd29e },
            .nebula => if (pal.dark) .{ 0x1e1a48, 0x43247a, 0x163e5c } else .{ 0xb89dfb, 0xd9d4f8, 0x95d5fa },
            .graphite => if (pal.dark) .{ 0x1a1d24, 0x2f3542, 0x14171d } else .{ 0xd2d7e0, 0xeff2f7, 0xc6cdd8 },
            .velvet_eclipse => if (pal.dark) .{ 0x0a070a, 0x6e2342, 0x3e254d } else .{ 0xe8c49a, 0xebb9c8, 0xd4c2e0 },
            .glacier_violet => if (pal.dark) .{ 0x080912, 0x4d4682, 0x2a436e } else .{ 0xdde4f4, 0xcac2ee, 0xa8c2e6 },
            .wonder_horizon => if (pal.dark) .{ 0x0d0614, 0x8d3475, 0x4f6a7e } else .{ 0xefd1c2, 0xe8b2d6, 0xbad0df },
            .aurora_slate => if (pal.dark) .{ 0x060b10, 0x246b6b, 0x243d78 } else .{ 0xbbe9f4, 0x9edcd7, 0xa5c0e4 },
        };
        try c.scene.gradient(q, 6 * c.scale, false, .{ q[0], q[1], q[0] + q[2], q[1] + q[3] }, &.{
            .{ .at = 0, .color = hex(gcols[0]) },
            .{ .at = 0.51, .color = hex(gcols[1]) },
            .{ .at = 1, .color = hex(gcols[2]) },
        });
        // Subtle glowing ambient orbs visible through the frosted "Aa" pill
        const orb1 = switch (pal.preset) {
            .spring_missive => alpha(hex(if (pal.dark) 0x4ad4c2 else 0x209e90), 0.55),
            .nebula => alpha(hex(if (pal.dark) 0xa78bfa else 0x7c3aed), 0.52),
            .graphite => alpha(hex(if (pal.dark) 0xe4eaf2 else 0x1c2028), 0.42),
            .velvet_eclipse => alpha(hex(if (pal.dark) 0xcfa06a else 0x9a2e4b), 0.58),
            .glacier_violet => alpha(hex(if (pal.dark) 0xdde4f4 else 0x7c6eb8), 0.54),
            .wonder_horizon => alpha(hex(if (pal.dark) 0xd7b7a6 else 0xc64a9e), 0.56),
            .aurora_slate => alpha(hex(if (pal.dark) 0xbbe9f4 else 0x2b8b84), 0.56),
        };
        const orb2 = switch (pal.preset) {
            .spring_missive => alpha(hex(if (pal.dark) 0xe0c486 else 0xfff0c4), 0.72),
            .nebula => alpha(hex(if (pal.dark) 0x38bdf8 else 0x60b8ff), 0.65),
            .graphite => alpha(hex(if (pal.dark) 0x6ec6a2 else 0xffffff), 0.72),
            .velvet_eclipse => alpha(hex(if (pal.dark) 0x9a2e4b else 0xcfa06a), 0.68),
            .glacier_violet => alpha(hex(if (pal.dark) 0x7c6eb8 else 0x4a6da8), 0.66),
            .wonder_horizon => alpha(hex(if (pal.dark) 0xc64a9e else 0x4f6a7e), 0.68),
            .aurora_slate => alpha(hex(if (pal.dark) 0x2b8b84 else 0x243d78), 0.68),
        };
        try c.box(rect(r.x + 5, r.y + 3, 14, 14), 7, orb1);
        try c.box(rect(r.right() - 19, r.bottom() - 15, 14, 14), 7, orb2);

        const tile = r.inset(.symmetric(6, 4));
        const pill_fill = alpha(if (pal.dark) pal.panel_opaque else hex(0xffffff), 0.96 - 0.78 * fraction);
        try c.border(tile, 4.5, pill_fill, alpha(hex(0xffffff), if (pal.dark) 0.28 else 0.86), 1 / c.scale);
        try c.labelWeight(tile, "Aa", 10.5, .semibold, pal.text, true);
    } else {
        const preset = l.selected(&wallpapers, wallpaper_key);
        try scenic(c, s, r, if (preset == 0) 0 else preset - 1, if (kind == .blur) fraction else 0);
        if (kind == .clarity) {
            const veil = if (pal.dark) hex(0x0b1220) else hex(0xf8fafc);
            const ink = if (pal.dark) hex(0xffffff) else pal.text;
            try c.box(r, 6, alpha(veil, (if (pal.dark) @as(f32, 0.70) else 0.78) * fraction));
            try c.labelWeight(r, "Aa", 12, .semibold, ink, true);
        }
    }
    try c.border(r, 6, @splat(0), pal.border, 1 / c.scale);
}

fn tactileSlider(c: *w.UiContext, key: u64, r: w.Rect, value_pct: i32, default_pct: u8) !struct { changed: bool, pct: u8 } {
    const v = try c.control(key, r, true);
    const clamped: i32 = std.math.clamp(value_pct, 0, 100);
    const start = r.x + 8;
    const width = @max(1, r.w - 16);
    var next: f32 = l.num(clamped) / 100;
    for (c.events.items) |e| if (e.target == key) {
        switch (e.input) {
            .down, .up => |pt| next = std.math.clamp((pt.x - start) / width, 0, 1),
            .move => |pt| if (v.pressed) {
                next = std.math.clamp((pt.x - start) / width, 0, 1);
            },
            .key => |k| next = std.math.clamp(switch (k.code) {
                .right, .up => next + 0.05,
                .left, .down => next - 0.05,
                .home => 0,
                .end => 1,
                else => next,
            }, 0, 1),
            else => {},
        }
    };
    const pct: u8 = if (next == l.num(clamped) / 100) @intCast(clamped) else @intFromFloat(@round(next * 20) * 5);
    next = l.num(pct) / 100;
    try w.paintRange(c, key, v, rect(start, r.y, width, r.h), next, l.num(default_pct) / 100);
    return .{ .changed = pct != clamped, .pct = pct };
}

pub fn sliderRow(p: *l.Pane, key: u64, title: m.Str, desc: m.Str, kind: PreviewKind, value: i32, divider: bool) !?u8 {
    const nominal: f32 = if (p.f.c.viewport.w < 840) 136 else 156;
    const area = try p.flatRow(title, desc, nominal + 154, 30, divider);
    if (area.intersect(p.view).isEmpty()) return null;
    const c = p.f.c;
    const pal = c.palette;
    const def_val = defaultPercent(kind);
    const reset_w: f32 = 24;
    const swatch_w: f32 = @min(68, area.w * 0.25);
    const pct_w: f32 = if (area.w >= 274) 42 else 36;
    const slider_w: f32 = @min(nominal, @max(24, area.w - swatch_w - pct_w - reset_w - 20));
    const swatch = rect(area.x, area.y, swatch_w, 30);
    const slider_r = rect(swatch.right() + 8, area.y + 2, slider_w, 26);
    const pct_r = rect(slider_r.right() + 6, area.y, pct_w, 28);
    const reset_r = rect(area.right() - reset_w, area.y + 2, reset_w, 24);

    const slid = try tactileSlider(c, key, slider_r, value, def_val);
    var shown_pct = slid.pct;
    var emitted: ?u8 = if (slid.changed) slid.pct else null;

    const is_default = shown_pct == def_val;
    const rst = try c.control(w.childId(key, 99), reset_r, !is_default);
    if (rst.clicked and !is_default) {
        shown_pct = def_val;
        emitted = def_val;
    }
    if (!is_default and (rst.hovered or rst.pressed)) {
        try c.border(reset_r, 7, if (rst.pressed) pal.surface_pressed else ui.glass.glassHoverBg(pal), ui.glass.glassHoverBorder(pal), 1 / c.scale);
    } else if (rst.focused and c.focus_visible) {
        try c.border(reset_r, 7, @splat(0), pal.focus, 1 / c.scale);
    }
    try c.icon(.rotate_ccw, l.centered(reset_r, 12.5, 12.5), if (is_default) alpha(pal.icon_muted, 0.34) else pal.icon_muted);

    try l.numericLabel(c, pct_r, try p.f.fmt("{d}%", .{shown_pct}), 12, pal.text);
    try settingsSliderPreview(c, p.f.s, swatch, kind, shown_pct, p.f.s.prefs.Wallpaper);
    if (kind == .glass and shown_pct == 0) {
        const s = p.f.s;
        const fix_lbl = s.local("Restore 60% glass", "恢复 60% 透明");
        const fix_w = @min(p.body.w, try l.buttonWidth(c, fix_lbl, .rotate_ccw));
        const fix_row = p.spacedRow(28, 6);
        if (!fix_row.intersect(p.view).isEmpty()) {
            const fix_r = rect(fix_row.right() - fix_w, fix_row.y, fix_w, 26);
            if (try l.glassButton(c, w.childId(key, 101), fix_r, fix_lbl, .rotate_ccw, true)) {
                emitted = 60;
            }
        }
    }
    return emitted;
}

fn wallpaperBadgeName(s: *const m.SettingsState, ref: m.Str) m.Str {
    if (ref.len == 0) return s.local("Default theme gradient", "默认主题渐变");
    if (m.equal(ref, "preset:alpine-dusk")) return s.local("Alpine Dusk", "远山叠影");
    if (m.equal(ref, "preset:prism-waves")) return s.local("Prism Waves", "流光折波");
    if (m.equal(ref, "preset:celestial-bloom")) return s.local("Starlight", "星海浮光");
    return std.fs.path.basename(ref);
}

fn previewBackdrop(s: *m.SettingsState, c: *w.UiContext, r: w.Rect) !void {
    const pal = c.palette;
    const wp = s.prefs.Wallpaper;
    const blur = pal.wallpaper_blur;
    const clarity = pal.wallpaper_clarity;
    const preset_idx = l.selected(&wallpapers, wp);
    if (wp.len > 0 and preset_idx > 0 and m.equal(wallpapers[preset_idx], wp)) {
        try scenic(c, s, r, preset_idx - 1, blur);
    } else if (wp.len > 0) {
        var painted_custom = false;
        for (s.data.custom_wallpapers) |cw| {
            if (m.equal(cw.ref, wp)) {
                if (try cacheThumb(s, c, cw)) |uv| {
                    const sx = r.w / l.num(cw.thumb_w);
                    const sy = r.h / l.num(cw.thumb_h);
                    const factor = if (m.equal(s.prefs.WallpaperFit, "contain")) @min(sx, sy) else @max(sx, sy);
                    const width = l.num(cw.thumb_w) * factor;
                    const height = l.num(cw.thumb_h) * factor;
                    try c.box(r, 0, pal.canvas);
                    try c.scene.pushClip(c.pixels(r), 0);
                    defer c.scene.popClip() catch unreachable;
                    const image = rect(r.x + (r.w - width) / 2, r.y + (r.h - height) / 2, width, height);
                    try c.scene.glyph(c.pixels(image), uv, @splat(1), true);
                    if (blur > 0.001) try c.scene.backdropBlur(c.pixels(r), 0, blur * 4 * c.scale);
                    painted_custom = true;
                }
                break;
            }
        }
        if (!painted_custom) try scenic(c, s, r, 0, blur);
    } else {
        const scale = c.scale;
        defer c.scale = scale;
        const zoom = r.w / 1200;
        c.scale *= zoom;
        try ui.glass.paintThemeBackdrop(c, desktopRect(r, zoom), 9 / zoom);
    }
    if (wp.len > 0 and clarity > 0) {
        const veil = if (pal.dark) hex(0x0b1220) else hex(0xf8fafc);
        try c.box(r, 0, alpha(veil, clarity * 0.45));
    }
}

fn paintMiniWorkbenchPreview(s: *m.SettingsState, c: *w.UiContext, r: w.Rect) !void {
    const pal = c.palette;
    try c.scene.pushClip(c.pixels(r), 9 * c.scale);
    defer c.scene.popClip() catch unreachable;
    try previewBackdrop(s, c, r);
    const opaque_mode = s.reduceTransparency() or pal.glass_level <= 0.01;
    const panel_alpha: f32 = if (opaque_mode) 0.98 else ui.theme.glassTint(if (pal.dark) 0.70 else 0.80, pal.glass_level);

    // Mini window topbar with subtle window chrome dots
    const bar = rect(r.x, r.y, r.w, 13);
    try c.box(bar, 0, alpha(pal.toolbar, panel_alpha));
    try c.box(rect(bar.x, bar.bottom() - 1 / c.scale, bar.w, 1 / c.scale), 0, alpha(pal.border, 0.55));
    for ([_]f32{ 0.55, 0.40, 0.28 }, 0..) |op, i|
        try c.box(rect(bar.x + 6 + l.num(i) * 6, bar.y + 4.5, 3.5, 3.5), 1.75, alpha(pal.text_subtle, op));

    // Mini sidebar + frosted chat stage
    const inner = rect(r.x + 5, bar.bottom() + 5, r.w - 10, r.h - 23);
    const side = rect(inner.x, inner.y, 34, inner.h);
    const main = rect(side.right() + 5, inner.y, inner.w - 39, inner.h);
    try c.border(side, 5, alpha(pal.sidebar, panel_alpha), alpha(pal.border, 0.65), 1 / c.scale);
    try c.border(main, 5, alpha(pal.surface_raised, panel_alpha), alpha(pal.border, 0.65), 1 / c.scale);

    // Sidebar indicator bars
    try c.box(rect(side.x + 4, side.y + 5, side.w - 8, 5), 2.5, alpha(pal.accent, 0.72));
    try c.box(rect(side.x + 4, side.y + 13, side.w - 10, 3.5), 1.75, alpha(pal.text_muted, 0.28));
    try c.box(rect(side.x + 4, side.y + 19.5, side.w - 14, 3.5), 1.75, alpha(pal.text_muted, 0.18));

    // Mini chat stage: user bubble, assistant prose lines, bottom composer pill
    const wp = s.prefs.Wallpaper;
    const clarity = pal.wallpaper_clarity;
    const ink_k: f32 = if (wp.len > 0) 0.5 + 0.5 * clarity else 0.65;
    try c.box(rect(main.right() - 36, main.y + 5, 30, 7), 3.5, pal.message_surface);
    try c.box(rect(main.x + 6, main.y + 16, main.w - 14, 3.5), 1.75, alpha(pal.text, 0.42 * ink_k + 0.16));
    try c.box(rect(main.x + 6, main.y + 23, (main.w - 14) * 0.68, 3.5), 1.75, alpha(pal.text_subtle, 0.34 * ink_k + 0.12));
    const comp = rect(main.x + 5, main.bottom() - 16, main.w - 10, 12);
    try c.border(comp, 5, pal.surface_raised, alpha(pal.border, 0.8), 1 / c.scale);
    try c.box(rect(comp.right() - 9.5, comp.y + 3, 6, 6), 3, pal.accent_fill);

    try c.border(r, 9, @splat(0), pal.border_strong, 1 / c.scale);
}

fn collectCustomWallpapers(s: *const m.SettingsState, c: *w.UiContext) ![]const m.CustomWallpaper {
    var items: std.ArrayList(m.CustomWallpaper) = .empty;
    for (s.data.custom_wallpapers) |cw| try items.append(c.temp(), cw);
    for (s.prefs.CustomWallpapers orelse &.{}) |ref| {
        const dup = for (items.items) |existing| {
            if (m.equal(existing.ref, ref)) break true;
        } else false;
        if (!dup and ref.len > 0) try items.append(c.temp(), .{ .ref = ref, .name = std.fs.path.basename(ref) });
    }
    const active_ref = s.prefs.Wallpaper;
    if (active_ref.len > 0) {
        const is_preset = for (wallpapers) |k| {
            if (m.equal(k, active_ref)) break true;
        } else false;
        const in_custom = for (items.items) |existing| {
            if (m.equal(existing.ref, active_ref)) break true;
        } else false;
        if (!is_preset and !in_custom) try items.append(c.temp(), .{ .ref = active_ref, .name = std.fs.path.basename(active_ref) });
    }
    return items.items;
}

/// Unified Wallpaper card body: Mini-Workbench live preview + action buttons on top,
/// compact 5-tile gallery strip (plus uploaded custom wallpapers) below, and conditional
/// blur / clarity / fit rows only when a wallpaper is active.
pub fn wallpaperSection(p: *l.Pane) !void {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    const pal = c.palette;
    const has_wp = s.prefs.Wallpaper.len > 0;

    // ── Top Hero Area: Mini-Workbench preview + Copy & Actions ──
    p.y += 6;
    const wide = p.body.w >= 440;
    const desc_text = s.local(
        "Import a local image, paste from clipboard, or drop an image here. Theme gradients and all frosted glass effects are preserved.",
        "支持导入本地图片、粘贴或拖入图片作为自定义壁纸；所有主题渐变与毛玻璃特效完整保留。",
    );
    const preview_w: f32 = if (wide) 146 else @min(200, p.body.w);
    const preview_h: f32 = 90;
    const meta_w = if (wide) @max(60, p.body.w - preview_w - 16) else p.body.w;
    var desc_lines_ref = try c.text.layoutLinesReadOnly(c.temp(), desc_text, .{ .px = 12 * c.scale }, @max(1, meta_w * c.scale), .word, false);
    defer desc_lines_ref.deinit();
    const desc_lines = desc_lines_ref.get().*;
    const desc_h = desc_lines.metrics.height / c.scale;
    const meta_h = 22 + 5 + desc_h + 10 + 28;
    const hero_h = if (wide) @max(preview_h, meta_h) else preview_h + 12 + meta_h;
    const hero = p.spacedRow(hero_h, 14);
    if (!hero.intersect(p.view).isEmpty()) {
        const preview_r = rect(hero.x, hero.y + (if (wide) (hero.h - preview_h) / 2 else 0), preview_w, preview_h);
        try paintMiniWorkbenchPreview(s, c, preview_r);

        const meta_x = if (wide) preview_r.right() + 16 else hero.x;
        const meta_y = if (wide) hero.y + (hero.h - meta_h) / 2 else preview_r.bottom() + 12;

        // Line 1: Title + active wallpaper badge pill
        const title_str = s.local("Custom wallpaper", "自定义壁纸");
        const title_m = try c.text.measure(title_str, .{ .px = 13.5 * c.scale, .weight = .medium }, 0);
        const title_w = @min(meta_w, @ceil(title_m.width / c.scale) + 2);
        try c.labelWeight(rect(meta_x, meta_y, title_w, 22), title_str, 13.5, .medium, pal.text, false);

        const badge_str = wallpaperBadgeName(s, s.prefs.Wallpaper);
        const badge_m = try c.text.measure(badge_str, .{ .px = 10.5 * c.scale, .weight = .medium }, 0);
        const badge_w = @min(@max(0, meta_w - title_w - 10), @ceil(badge_m.width / c.scale) + 16);
        if (badge_w >= 28) {
            const pill_r = rect(meta_x + title_w + 8, meta_y + 1, badge_w, 20);
            const pill_bg = if (has_wp) pal.accent_surface else pal.surface;
            const pill_rim = if (has_wp) alpha(pal.accent, 0.30) else pal.border_subtle;
            try c.border(pill_r, 10, pill_bg, pill_rim, 1 / c.scale);
            try c.labelWeight(pill_r.inset(.symmetric(6, 0)), badge_str, 10.5, .medium, if (has_wp) pal.accent else pal.text_muted, true);
        }

        // Line 2: Description
        try desc_lines.emitGlyphs(c.scene, meta_x * c.scale, (meta_y + 27) * c.scale, pal.text_muted);

        // Line 3: Compact action buttons
        const btn_y = meta_y + 27 + desc_h + 10;
        var bx = meta_x;
        const choose_lbl = s.local("Choose image…", "选择图片…");
        const choose_w = @min(meta_w, try l.buttonWidth(c, choose_lbl, .image));
        if (try l.glassButton(c, m.id("wallpaper.choose"), rect(bx, btn_y, choose_w, 28), choose_lbl, .image, true)) {
            try f.emit(.choose_wallpaper_file);
        }
        bx += choose_w + 8;

        const paste_lbl = s.local("Paste image", "粘贴图片");
        const paste_w = @min(@max(0, meta_x + meta_w - bx), try l.buttonWidth(c, paste_lbl, .upload));
        if (paste_w >= 40 and try l.glassButton(c, m.id("wallpaper.paste"), rect(bx, btn_y, paste_w, 28), paste_lbl, .upload, true)) {
            try f.emit(.wallpaper_paste_image);
        }
        bx += paste_w + 8;

        if (has_wp) {
            const clear_lbl = s.local("Clear", "清除");
            const clear_w = @min(@max(0, meta_x + meta_w - bx), try l.buttonWidth(c, clear_lbl, .x));
            if (clear_w >= 36 and try l.glassButton(c, m.id("wallpaper.clear"), rect(bx, btn_y, clear_w, 28), clear_lbl, .x, true)) {
                s.prefs.Wallpaper = "";
                try f.emit(.{ .set_wallpaper = "" });
            }
        }
    }

    // ── Bottom Gallery Strip: 5 Built-in Tiles + Custom Uploaded Tiles ──
    const custom_items = try collectCustomWallpapers(s, c);
    const total_tiles = 5 + custom_items.len;
    const tile_gap: f32 = 8;
    const preferred_w: f32 = 82;
    const tile_h: f32 = 50;
    const max_cols: usize = @intFromFloat(std.math.clamp(@floor((p.body.w + tile_gap) / (preferred_w + tile_gap)), 1, 7));
    const cols: usize = @min(max_cols, @max(5, total_tiles));
    const tile_w: f32 = @min(preferred_w, @max(54, (p.body.w - tile_gap * l.num(cols - 1)) / l.num(cols)));

    const preset_labels = [_]m.Str{
        s.local("None", "无壁纸"),
        s.local("Alpine Dusk", "远山叠影"),
        s.local("Prism Waves", "流光折波"),
        s.local("Starlight", "星海浮光"),
        s.local("Add", "添加"),
    };

    var grid_row: w.Rect = undefined;
    for (0..total_tiles) |place| {
        const slot = if (place == 0) 0 else if (place <= custom_items.len) place + 4 else place - custom_items.len;
        if (place % cols == 0) {
            grid_row = p.spacedRow(tile_h, 8);
        }
        const col_i = place % cols;
        const frame = rect(grid_row.x + l.num(col_i) * (tile_w + tile_gap), grid_row.y, tile_w, tile_h);
        if (frame.intersect(p.view).isEmpty()) continue;

        if (slot < 5) {
            const choose = slot == wallpapers.len;
            const value = if (slot < wallpapers.len) wallpapers[slot] else "";
            const active = !choose and m.equal(s.prefs.Wallpaper, value);
            const input = try c.control(w.childId(m.id("wallpaper"), slot), frame, true);
            const edge = if (input.focused and c.focus_visible) pal.focus else if (active) pal.accent else if (input.hovered or choose) pal.border_strong else pal.border;
            if (!choose) {
                {
                    try c.scene.pushClip(c.pixels(frame), 8 * c.scale);
                    defer c.scene.popClip() catch unreachable;
                    // Preserve the preset artwork's 54-DIP composition inside the taller captioned tile.
                    const art = rect(frame.x, frame.y, frame.w, 50);
                    if (slot > 0) {
                        try scenic(c, s, art, slot - 1, 0);
                    } else {
                        const prev_scale = c.scale;
                        defer c.scale = prev_scale;
                        const zoom = frame.w / 1200;
                        c.scale *= zoom;
                        try ui.glass.paintThemeBackdrop(c, desktopRect(frame, zoom), 0);
                    }
                    try wallpaperCaption(c, frame, preset_labels[slot]);
                }
                try c.scene.border(c.pixels(frame), 8 * c.scale, @splat(0), edge, @splat(if (active) 2 * c.scale else 1), false);
                if (active) try w.selectionBadge(c, rect(frame.right() - 18, frame.y + 4, 14, 14));
            } else {
                const bg = if (input.hovered) ui.glass.glassHoverBg(pal) else ui.glass.glassControlBg(pal, false);
                try c.box(frame, 8, bg);
                try c.scene.border(c.pixels(frame), 8 * c.scale, @splat(0), edge, @splat(1), true);
                try c.icon(.plus, rect(frame.x + (frame.w - 14) / 2, frame.y + 11, 14, 14), if (input.hovered) pal.accent else pal.icon_muted);
                try c.labelWeight(rect(frame.x + 4, frame.y + 28, frame.w - 8, 16), preset_labels[slot], 10.5, .medium, if (input.hovered) pal.accent else pal.text_muted, true);
            }
            if (input.clicked) {
                if (choose) {
                    try f.emit(.choose_wallpaper_file);
                } else {
                    s.prefs.Wallpaper = value;
                    try f.emit(.{ .set_wallpaper = value });
                }
            }
        } else {
            const ci = slot - 5;
            const item = custom_items[ci];
            const active = m.equal(s.prefs.Wallpaper, item.ref);
            const del_rect = rect(frame.right() - 19, frame.y + 4, 15, 15);
            const input = try c.control(w.childId(m.id("wallpaper.custom"), ci), frame, true);
            const del_in = try c.control(w.childId(m.id("wallpaper.delete"), ci), del_rect, true);
            {
                try c.scene.pushClip(c.pixels(frame), 8 * c.scale);
                defer c.scene.popClip() catch unreachable;
                if (try cacheThumb(s, c, item)) |uv| {
                    try c.scene.glyph(c.pixels(frame), uv, @splat(1), true);
                } else {
                    try c.box(frame, 8, if (input.hovered) pal.surface_hover else pal.canvas);
                    try c.icon(.image, l.centered(rect(frame.x, frame.y, frame.w, frame.h - 16), 16, 16), pal.text_muted);
                }
                try wallpaperCaption(c, frame, m.fallback(item.name, std.fs.path.basename(item.ref)));
            }
            const edge = if (active) pal.accent else if (input.hovered) pal.border_strong else pal.border;
            try c.border(frame, 8, @splat(0), edge, if (active) 2 else 1 / c.scale);
            if (active) try w.selectionBadge(c, rect(frame.x + 4, frame.y + 4, 14, 14));
            if (input.hovered or del_in.hovered or (del_in.focused and c.focus_visible)) {
                try c.box(del_rect, 7.5, if (del_in.hovered) pal.danger else alpha(hex(0x0f172a), 0.68));
                try c.icon(.x, l.centered(del_rect, 9.5, 9.5), hex(0xffffff));
            }
            if (del_in.clicked) {
                if (active) s.prefs.Wallpaper = "";
                try f.emit(.{ .wallpaper_delete = item.ref });
            } else if (input.clicked) {
                s.prefs.Wallpaper = item.ref;
                try f.emit(.{ .set_wallpaper = item.ref });
            }
        }
    }

    // ── Conditional Wallpaper Tuning Rows (only when a wallpaper is active) ──
    if (!has_wp) return;
    p.y += 4;
    const div_r = p.spacedRow(1 / c.scale, 2);
    if (!div_r.intersect(p.view).isEmpty()) try w.divider(c, div_r, false);

    if (try sliderRow(
        p,
        m.id("blur"),
        s.tr(.wallpaper_blur),
        s.local("Soften the wallpaper behind the workspace (default 25%).", "柔化工作区背景中的壁纸细节（默认 25%）。"),
        .blur,
        s.prefs.WallpaperBlur orelse 25,
        true,
    )) |v| {
        s.prefs.WallpaperBlur = v;
        try f.emit(.{ .set_wallpaper_blur = v });
    }
    if (try sliderRow(
        p,
        m.id("clarity"),
        s.local("Text clarity", "文字清晰度"),
        s.local("Adjust contrast behind foreground text over wallpapers (default 50%).", "增强壁纸上方正文与元数据的对比清晰度（默认 50%）。"),
        .clarity,
        s.prefs.WallpaperTextClarity orelse 50,
        true,
    )) |v| {
        s.prefs.WallpaperTextClarity = v;
        try f.emit(.{ .set_wallpaper_clarity = v });
    }
    if (try p.segmentAt(
        m.id("wallpaper.fit"),
        try p.flatRow(s.local("Wallpaper fit", "壁纸适配"), s.local("Choose whether the wallpaper fills or fits inside the window.", "选择壁纸铺满窗口或完整适应显示。"), 156, 30, false),
        &.{ s.local("Cover", "填充"), s.local("Contain", "适应") },
        @intFromBool(m.equal(s.prefs.WallpaperFit, "contain")),
    )) |i| {
        s.prefs.WallpaperFit = if (i == 0) "cover" else "contain";
        try f.emit(.{ .set_wallpaper_fit = s.prefs.WallpaperFit });
    }
}

const FontPopoverPayload = struct {
    frame: *m.Frame,
    key: u64,
    code: bool,
    current: m.Str,
    fonts: []const m.Str,
    terminal: ?*m.Terminal = null,
};

fn buildFontList(c: *w.UiContext, raw: []const m.Str, current: m.Str, code: bool) ![]const m.Str {
    const bundled = [_]m.Str{ "OpenSI Mono", "JetBrains Mono" };
    var list: std.ArrayList(m.Str) = .empty;
    try list.ensureTotalCapacity(c.temp(), raw.len + bundled.len + 2);
    list.appendAssumeCapacity("");
    if (code) list.appendSliceAssumeCapacity(&bundled);

    // The platform supplies distinct families. Only check against the pinned
    // rows, so scrolling a large font collection stays linear.
    const pinned = list.items;
    outer: for (raw) |name| {
        for (pinned) |existing| {
            if (std.ascii.eqlIgnoreCase(existing, name)) continue :outer;
        }
        list.appendAssumeCapacity(name);
    }
    for (list.items) |existing| {
        if (std.ascii.eqlIgnoreCase(existing, current)) break;
    } else list.appendAssumeCapacity(current);
    return list.items;
}

fn paintSampleInFont(c: *w.UiContext, r: w.Rect, family: m.Str, sample: m.Str, code: bool, color: w.Color, px: f32) !void {
    const prev_sans = c.text.preferred_sans;
    const prev_mono = c.text.preferred_mono;
    defer {
        c.text.preferred_sans = prev_sans;
        c.text.preferred_mono = prev_mono;
    }
    // The default row previews the actual default even while a custom face is active.
    const idx = c.text.familyIndex(family);
    if (code) c.text.preferred_mono = idx else c.text.preferred_sans = idx;
    try c.labelStyled(r, sample, .{ .px = px, .mono = code, .color = color });
}

fn fontPopoverBody(c: *w.UiContext, r: w.Rect) !void {
    const payload: *FontPopoverPayload = @ptrCast(@alignCast(c.user_data.?));
    const f = payload.frame;
    const s = f.s;
    const pal = c.palette;
    const inner = r.inset(.all(10));
    const search_key = w.childId(payload.key, 900);
    const query = try s.editor(search_key, "", false);
    if (c.layer.trap != c.layout.focus_trap) c.layer.initial_focus = search_key;
    const input = try w.textInput(c, search_key, rect(inner.x, inner.y, inner.w, 32), query, .{
        .placeholder = s.local("Search fonts…", "搜索字体…"),
        .font = .{ .px = 12.5 },
    });
    if (input.changed) s.font_picker_scroll.offset = 0;
    const q = std.mem.trim(u8, query.text(), " \t");
    const sample = if (payload.code) "0O1lI != => {}" else "Aa 汉 123";
    const list_rect = rect(inner.x, inner.y + 38, inner.w, @max(40, inner.h - 72));
    const old_ud = c.user_data;
    c.user_data = f;
    defer c.user_data = old_ud;
    var pane = try l.Pane.begin(f, list_rect, list_rect.w, w.childId(payload.key, 901), &s.font_picker_scroll);
    defer pane.restore();
    var shown: usize = 0;
    for (payload.fonts, 0..) |family, i| {
        const display = if (family.len == 0) (if (payload.terminal != null) s.local("Use code font", "跟随代码字体") else s.local("System default", "系统默认")) else family;
        if (q.len > 0 and !matches(display, q) and !matches(family, q)) continue;
        if (i == 0 or (i > 0 and (shown == 0 or i == 1))) {
            const heading = pane.spacedRow(19, 0);
            const caption = if (i == 0) s.local("Default", "默认") else s.local("Installed fonts", "已安装字体");
            try c.labelWeight(heading.inset(.symmetric(8, 0)), caption, 10.5, .medium, pal.text_subtle, false);
        }
        shown += 1;
        const row = pane.spacedRow(32, 0);
        if (row.intersect(pane.view).isEmpty()) continue;
        // A machine can have more than 900 families. Keep row IDs out of
        // the range used by the picker controls.
        const row_id = w.childId(w.childId(payload.key, 902), i);
        const act = try c.control(row_id, row, true);
        const active = std.ascii.eqlIgnoreCase(family, payload.current);
        if (active or act.hovered) {
            try ui.glass.paintGlassRowHighlight(c, row, 8, if (active) 1 else 0, 1);
        }
        const text_r = row.inset(.{ .left = 8, .right = 24 });
        const preview = if (payload.terminal != null and family.len == 0) s.prefs.CodeFont else family;
        try c.label(rect(text_r.x, text_r.y, text_r.w * 0.64, 32), display, 12.5, if (active) pal.accent else pal.text, false);
        try paintSampleInFont(c, rect(text_r.x + text_r.w * 0.66, text_r.y, text_r.w * 0.34, 32), preview, sample, payload.code, pal.text_muted, 11);
        if (active) try c.icon(.check, rect(row.right() - 20, row.y + 9, 14, 14), pal.accent);
        if (act.clicked) {
            if (payload.terminal) |term| {
                term.font = family;
                try f.emit(.{ .set_terminal = term.* });
            } else if (payload.code) {
                s.prefs.CodeFont = family;
                try f.emit(.{ .set_code_font = family });
            } else {
                s.prefs.UIFont = family;
                try f.emit(.{ .set_ui_font = family });
            }
            s.font_picker_open = null;
            c.requestFrame();
        }
    }
    if (shown == 0) try pane.note(s.local("No matching fonts", "没有匹配的字体"));
    try pane.finish();

    const footer = rect(inner.x, inner.bottom() - 28, inner.w, 28);
    try c.label(rect(footer.x, footer.y, footer.w - 86, footer.h), try f.fmt("{d} {s}", .{ shown, s.local("fonts", "种字体") }), 11.5, pal.text_subtle, false);
    if (try l.glassButton(c, w.childId(payload.key, 902), rect(footer.right() - 80, footer.y + 1, 80, 26), s.local("Reset", "重置"), .rotate_ccw, payload.current.len > 0)) {
        if (payload.terminal) |term| {
            term.font = "";
            try f.emit(.{ .set_terminal = term.* });
        } else if (payload.code) {
            s.prefs.CodeFont = "";
            try f.emit(.{ .set_code_font = "" });
        } else {
            s.prefs.UIFont = "";
            try f.emit(.{ .set_ui_font = "" });
        }
        s.font_picker_open = null;
        c.requestFrame();
    }
}

/// Compact right-aligned font dropdown row opening the searchable OS font picker popover.
pub fn fontPickerRow(p: *l.Pane, key: u64, title: m.Str, desc: m.Str, code: bool, divider: bool) !void {
    return fontPicker(p, key, title, desc, code, divider, null);
}
pub fn terminalFontPicker(p: *l.Pane, term: *m.Terminal) !void {
    return fontPicker(p, m.id("terminal.font"), p.f.s.tr(.code_font), "", true, true, term);
}
fn fontPicker(p: *l.Pane, key: u64, title: m.Str, desc: m.Str, code: bool, divider: bool, terminal: ?*m.Terminal) !void {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    const pal = c.palette;
    const current = if (terminal) |term| term.font else if (code) s.prefs.CodeFont else s.prefs.UIFont;
    const has_reset = current.len > 0;
    const display = if (current.len == 0) (if (terminal != null) s.local("Use code font", "跟随代码字体") else s.local("System default", "系统默认")) else current;
    const measured = try c.text.measure(display, .{ .px = 12.5 * c.scale, .weight = .medium }, 0);
    const pill_w = std.math.clamp(@ceil(measured.width / c.scale) + 38, 138, 248);
    const area_w = pill_w + (if (has_reset) @as(f32, 34) else 0);
    const area = try p.flatRow(title, desc, area_w, 30, divider);
    if (area.intersect(p.view).isEmpty()) return;

    const trigger_w = @min(area.w - (if (has_reset) @as(f32, 34) else 0), pill_w);
    const trigger = rect(area.right() - trigger_w, area.y, trigger_w, 30);

    if (has_reset) {
        const reset_r = rect(trigger.x - 34, area.y + 1, 28, 28);
        const rst = try c.control(w.childId(key, 999), reset_r, true);
        const bg = if (rst.pressed) pal.surface_pressed else ui.glass.glassControlBg(pal, rst.hovered);
        try c.border(reset_r, 8, bg, if (rst.focused and c.focus_visible) pal.focus else if (rst.hovered) pal.border_strong else ui.glass.glassCardBorder(pal), 1 / c.scale);
        try c.icon(.rotate_ccw, l.centered(reset_r, 13, 13), pal.icon_muted);
        if (rst.clicked) {
            if (terminal) |term| {
                term.font = "";
                try f.emit(.{ .set_terminal = term.* });
            } else if (code) {
                s.prefs.CodeFont = "";
                try f.emit(.{ .set_code_font = "" });
            } else {
                s.prefs.UIFont = "";
                try f.emit(.{ .set_ui_font = "" });
            }
            if (s.font_picker_open == key) s.font_picker_open = null;
        }
    }

    const trig_in = try c.control(key, trigger, true);
    const open_now = s.font_picker_open == key;
    {
        const press = try w.ButtonPress.begin(c, key, trig_in);
        defer press.apply(c, trigger);
        press.trackPointer(c, trigger);
        try ui.glass.paintSelectPill(
            c,
            trigger,
            trig_in.hovered,
            open_now,
            trig_in.focused,
            false,
            press.lean(c, trigger),
            std.math.clamp(press.amount, 0, 1),
            press.light,
        );
        try c.labelWeight(trigger.inset(.{ .left = 14, .right = 28 }), display, 12.5, .medium, pal.text, false);
        try c.icon(.chevron_down, rect(trigger.right() - 24, trigger.y + 8, 13, 13), alpha(pal.text, 0.56));
    }

    if (trig_in.clicked) {
        if (open_now) {
            s.font_picker_open = null;
        } else {
            s.font_picker_open = key;
            s.font_picker_scroll = .{};
            try (try s.editor(w.childId(key, 900), "", false)).setText("");
            s.menu = null;
        }
        c.requestFrame();
    }

    const pop_id = w.childId(key, 950);
    var open = s.font_picker_open == key;
    if (open or w.popoverMounted(c, pop_id)) {
        const fonts = try buildFontList(c, if (code) s.data.code_fonts else s.data.ui_fonts, current, code);
        var payload = FontPopoverPayload{ .frame = f, .key = key, .code = code, .current = current, .fonts = fonts, .terminal = terminal };
        const old = c.user_data;
        c.user_data = &payload;
        defer c.user_data = old;
        _ = try w.popover(c, pop_id, trigger, .{ .w = 376, .h = 330 }, &open, fontPopoverBody);
        if (!open and s.font_picker_open == key) s.font_picker_open = null;
    }
}

fn parseChatSize(text: m.Str) ?u8 {
    const digits = std.mem.trim(u8, text, " \t\r\n");
    if (digits.len == 0 or digits.len > 2) return null;
    for (digits) |ch| if (!std.ascii.isDigit(ch)) return null;
    const value = std.fmt.parseInt(u8, digits, 10) catch return null;
    return if (value >= ChatFont.min and value <= ChatFont.max) value else null;
}

pub fn chatFontSizeRow(p: *l.Pane) !void {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    const sizes = .{ ChatFont.min, ChatFont.max, ChatFont.default };
    const area = try p.flatRow(
        s.local("Message font size", "正文字号"),
        s.local(
            std.fmt.comptimePrint("Chat and composer text, {d}–{d} px (default {d} px).", sizes),
            std.fmt.comptimePrint("对话正文与输入框共用字号，可输入 {d}–{d} px，默认 {d} px。", sizes),
        ),
        300,
        30,
        true,
    );
    if (area.intersect(p.view).isEmpty()) return;

    const current: u8 = @intCast(s.prefs.chatFontSize());
    var next = current;
    const row_x = @max(area.x, area.right() - 158);
    if (row_x - area.x >= 64) {
        const span: f32 = ChatFont.max - ChatFont.min;
        const track = rect(area.x, area.y, row_x - area.x - 8, area.h);
        const slider = try w.slider(c, m.id("chat.size"), track, l.num(current - ChatFont.min) / span, .{ .step = 1 / span, .show_value = false });
        if (slider.changed) next = ChatFont.min + @as(u8, @intFromFloat(@round(slider.value * span)));
    }

    const field = rect(row_x + 32, area.y, 60, area.h);
    const minus = try w.button(c, m.id("chat.size.minus"), rect(row_x, area.y, 30, area.h), .{ .variant = .ghost, .label = "−", .disabled = current == ChatFont.min });
    if (minus.clicked) next = current - 1;
    const input_id = m.id("chat.size.input");
    const ed = try s.editor(input_id, try f.fmt("{d}", .{current}), false);
    const input = try w.textInput(c, input_id, field, ed, .{
        .font = .{ .px = 13, .tnum = true },
        .trailing_inset = 18,
        .invalid = c.layout.focused == input_id and ed.text().len != 0 and parseChatSize(ed.text()) == null,
    });
    try c.label(rect(field.right() - 25, field.y, 19, field.h), "px", 11.5, c.palette.text_muted, true);
    // Keep incomplete numbers editable. Only valid values change the preview or reach disk.
    if (input.changed) next = parseChatSize(ed.text()) orelse next;
    for (c.events.items) |event| {
        if (event.target != input_id or ed.composition() != null) continue;
        switch (event.input) {
            .down => ed.selectAll(),
            .key => |key| switch (key.code) {
                .up => next = @min(ChatFont.max, next + 1),
                .down => next = @max(ChatFont.min, next - 1),
                else => {},
            },
            else => {},
        }
    }
    const plus = try w.button(c, m.id("chat.size.plus"), rect(field.right() + 2, area.y, 30, area.h), .{ .variant = .ghost, .label = "+", .disabled = current == ChatFont.max });
    if (plus.clicked) next = current + 1;
    if (area.w >= 158) {
        const reset = try w.iconButton(c, m.id("chat.size.reset"), rect(area.right() - 26, area.y + 2, 26, 26), .rotate_ccw, .{
            .disabled = current == ChatFont.default,
            .tooltip = s.local("Reset message font size", "恢复默认字号"),
        });
        if (reset.clicked) next = ChatFont.default;
    }
    if (next != current) {
        s.prefs.ChatFontSize = next;
        try f.emit(.{ .set_chat_font_size = next });
    }
    if (!input.focused or input.submitted or next != current) {
        const value = try f.fmt("{d}", .{next});
        if (!m.equal(ed.text(), value)) try ed.setText(value);
        if (input.focused and (input.submitted or !input.changed)) ed.selectAll();
        if (input.submitted or next != current) c.requestFrame();
    }
}

const zig_sample =
    \\pub fn status(hour: u8) []const u8 {
    \\    if (hour < 8) return "Docked";
    \\    return "Sailing";
    \\}
;

// Tokenize the fixed sample once at compile time. Source byte offsets still
// identify each glyph after wrapping, regardless of font or window width.
const zig_kinds = blk: {
    @setEvalBranchQuota(50_000);
    var kinds: [zig_sample.len]syntax.TokenKind = @splat(.plain);
    var storage: [zig_sample.len]syntax.Token = undefined;
    var tokens = std.ArrayList(syntax.Token).initBuffer(&storage);
    var state: syntax.LineState = .{};
    var lines = std.mem.splitScalar(u8, zig_sample, '\n');
    var offset: usize = 0;
    while (lines.next()) |line| {
        tokens.clearRetainingCapacity();
        syntax.tokenizeLineInto(.failing, .zig, line, &state, &tokens) catch unreachable;
        for (tokens.items) |token| {
            @memset(kinds[offset + token.start ..][0..token.len], token.kind);
        }
        offset += line.len + 1;
    }
    break :blk kinds;
};

/// Inline live typography specimen preview card inside the Typography section.
pub fn typographyPreview(p: *l.Pane) !void {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    const pal = c.palette;
    const has_custom = s.prefs.UIFont.len > 0 or s.prefs.CodeFont.len > 0 or s.prefs.chatFontSize() != ChatFont.default;

    p.y += 8;
    const head = p.spacedRow(22, 6);
    if (!head.intersect(p.view).isEmpty()) {
        try c.labelWeight(rect(head.x, head.y, head.w - 140, head.h), s.local("Live preview", "实时预览"), 11.5, .medium, pal.text_subtle, false);
        if (has_custom) {
            const rst_lbl = s.local("Reset defaults", "恢复默认");
            const rw = @min(head.w * 0.5, try l.buttonWidth(c, rst_lbl, .rotate_ccw));
            if (try l.glassButton(c, m.id("fonts.reset_all"), rect(head.right() - rw, head.y - 2, rw, 24), rst_lbl, .rotate_ccw, true)) {
                s.prefs.UIFont = "";
                s.prefs.CodeFont = "";
                s.prefs.ChatFontSize = ChatFont.default;
                try f.emit(.{ .set_ui_font = "" });
                try f.emit(.{ .set_code_font = "" });
                try f.emit(.{ .set_chat_font_size = ChatFont.default });
            }
        }
    }

    const saved_sans = c.text.preferred_sans;
    const saved_mono = c.text.preferred_mono;
    defer {
        c.text.preferred_sans = saved_sans;
        c.text.preferred_mono = saved_mono;
    }
    c.text.preferred_sans = c.text.familyIndex(s.prefs.UIFont);
    c.text.preferred_mono = c.text.familyIndex(s.prefs.CodeFont);
    const chat_px: f32 = @floatFromInt(s.prefs.chatFontSize());
    const code_px: f32 = @max(11.5, chat_px - 1.5);
    const width = @max(1, p.body.w - 28) * c.scale;
    const prose = s.local(
        "At 8 am, the ferry Kephal sails through the mist toward a small island.",
        "清晨 8 点，Kephal 号渡轮穿过薄雾，驶向远处的小岛。",
    );
    var text_ref = try c.text.layoutLinesReadOnly(c.temp(), prose, .{ .px = chat_px * c.scale }, width, .word, false);
    defer text_ref.deinit();
    var text = text_ref.get().*;
    var code = try c.text.layoutLines(c.temp(), zig_sample, .{ .px = code_px * c.scale, .mono = true, .tnum = true }, width, .word, false);
    defer code.deinit();
    text.line_height = @max(text.line_height, @ceil(chat_px * 1.58 * c.scale));
    code.line_height = @max(code.line_height, @ceil(code_px * 1.5 * c.scale));
    const text_h = text.line_height * l.num(text.lines.items.len) / c.scale;
    const code_h = code.line_height * l.num(code.lines.items.len) / c.scale;
    const box = p.spacedRow(24 + text_h + 32 + code_h, 8);
    if (box.intersect(p.view).isEmpty()) return;

    try c.border(box, 12, pal.code_bg, pal.border_subtle, 1 / c.scale);
    const inner = box.inset(.symmetric(14, 12));
    try text.emitGlyphs(c.scene, inner.x * c.scale, inner.y * c.scale, pal.text);
    const heading_y = inner.y + text_h + 6;
    try c.icon(.file_zig, rect(inner.x, heading_y + 2, 16, 16), pal.accent2);
    try c.labelWeight(rect(inner.x + 21, heading_y, 28, 20), "Zig", 11.5, .semibold, pal.text_muted, false);
    try c.box(rect(inner.x + 50, heading_y + 10, @max(0, inner.w - 50), 1 / c.scale), 0, pal.border_subtle);
    for (code.cells.items) |*cell| cell.color = pal.codeInk(zig_kinds[cell.start]);
    try code.emitGlyphs(c.scene, inner.x * c.scale, (heading_y + 26) * c.scale, pal.text);
}

fn streamConfigOf(sp: StreamTextPrefs) stream.Config {
    return .{
        .effect = stream.Effect.parse(sp.effect),
        .unit = stream.Unit.parse(sp.unit),
        .smart_context = sp.smart_context,
        .pace_cps = sp.pace_cps,
        .buffer_ms = sp.buffer_ms,
        .transition_ms = sp.transition_ms,
        .wait_figure = sp.wait_figure,
    };
}

fn streamRangeSlider(
    p: *l.Pane,
    key: u64,
    title: m.Str,
    desc: m.Str,
    value: u16,
    min_v: u16,
    max_v: u16,
    step_v: u16,
    default_v: u16,
    unit_suffix: m.Str,
    divider: bool,
) !?u16 {
    const area = try p.flatRow(title, desc, 256, 30, divider);
    if (area.intersect(p.view).isEmpty()) return null;
    const c = p.f.c;
    const pal = c.palette;
    const reset_w: f32 = 24;
    const val_w: f32 = 64;
    const slider_w: f32 = @max(48, area.w - val_w - reset_w - 14);
    const slider_r = rect(area.x, area.y + 2, slider_w, 26);
    const val_r = rect(slider_r.right() + 6, area.y, val_w, 28);
    const reset_r = rect(area.right() - reset_w, area.y + 2, reset_w, 24);

    const v = try c.control(key, slider_r, true);
    const span_f: f32 = @floatFromInt(max_v - min_v);
    const clamped = std.math.clamp(value, min_v, max_v);
    const start = slider_r.x + 8;
    const width = @max(1, slider_r.w - 16);
    var frac: f32 = @as(f32, @floatFromInt(clamped - min_v)) / span_f;
    var interacted = false;
    for (c.events.items) |ev| if (ev.target == key) {
        switch (ev.input) {
            .down, .up => |pt| {
                frac = std.math.clamp((pt.x - start) / width, 0, 1);
                interacted = true;
            },
            .move => |pt| if (v.pressed) {
                frac = std.math.clamp((pt.x - start) / width, 0, 1);
                interacted = true;
            },
            .key => |k| {
                const step_frac = @as(f32, @floatFromInt(step_v)) / span_f;
                switch (k.code) {
                    .right, .up => {
                        frac = std.math.clamp(frac + step_frac, 0, 1);
                        interacted = true;
                    },
                    .left, .down => {
                        frac = std.math.clamp(frac - step_frac, 0, 1);
                        interacted = true;
                    },
                    .home => {
                        frac = 0;
                        interacted = true;
                    },
                    .end => {
                        frac = 1;
                        interacted = true;
                    },
                    else => {},
                }
            },
            else => {},
        }
    };
    var next_val: u16 = clamped;
    if (interacted) {
        const raw = min_v + @as(u16, @intFromFloat(@round(frac * span_f)));
        const steps = (raw - min_v + step_v / 2) / step_v;
        next_val = std.math.clamp(min_v + steps * step_v, min_v, max_v);
        frac = @as(f32, @floatFromInt(next_val - min_v)) / span_f;
    }

    try w.paintRange(c, key, v, rect(start, slider_r.y, width, slider_r.h), frac, l.num(default_v - min_v) / span_f);
    const is_default = next_val == default_v;
    const rst = try c.control(w.childId(key, 99), reset_r, !is_default);
    if (rst.clicked and !is_default) next_val = default_v;
    if (!is_default and (rst.hovered or rst.pressed)) {
        try c.border(reset_r, 7, if (rst.pressed) pal.surface_pressed else ui.glass.glassHoverBg(pal), ui.glass.glassHoverBorder(pal), 1 / c.scale);
    } else if (rst.focused and c.focus_visible) {
        try c.border(reset_r, 7, @splat(0), pal.focus, 1 / c.scale);
    }
    try c.icon(.rotate_ccw, l.centered(reset_r, 12.5, 12.5), if (is_default) alpha(pal.icon_muted, 0.34) else pal.icon_muted);

    try l.numericLabel(c, val_r, try p.f.fmt("{d}{s}", .{ next_val, unit_suffix }), 11.5, pal.text);
    return if (next_val != clamped) next_val else null;
}

fn utf8SnapPrefix(bytes: []const u8, max_chars: usize) usize {
    var i: usize = 0;
    var count: usize = 0;
    while (i < bytes.len and count < max_chars) {
        const n = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 1;
        if (i + n > bytes.len) break;
        i += n;
        count += 1;
    }
    return i;
}

fn simulatedArrivedBytes(bytes: []const u8, elapsed_sec: f64, bursty: bool) usize {
    if (elapsed_sec <= 0) return 0;
    if (!bursty) {
        // Steady network chunks arriving every 60ms (~120 chars/s).
        const ticks: usize = @intFromFloat(@floor(elapsed_sec / 0.06));
        const chars = @max(@as(usize, 6), ticks * 7);
        return utf8SnapPrefix(bytes, chars);
    }
    // Realistic jagged LLM bursts + inter-chunk stalls: 24-56 chars in uneven bursts.
    const schedule = [_]struct { t: f64, chars: usize }{
        .{ .t = 0.00, .chars = 18 },
        .{ .t = 0.22, .chars = 48 },
        .{ .t = 0.56, .chars = 96 },
        .{ .t = 0.82, .chars = 148 },
        .{ .t = 1.12, .chars = 260 },
    };
    var chars: usize = 0;
    for (schedule) |ev| {
        if (elapsed_sec >= ev.t) chars = ev.chars;
    }
    if (elapsed_sec > 1.25) chars = bytes.len;
    return utf8SnapPrefix(bytes, chars);
}

fn streamPreviewCard(p: *l.Pane, sp: StreamTextPrefs, cfg: stream.Config) !void {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    const pal = c.palette;
    const is_zh = s.language() != .en;
    const pv = &s.stream_preview;

    // Header row: Live preview + Sample tabs + Bursty toggle + Replay + Reset
    p.y += 6;
    const head = p.spacedRow(26, 6);
    if (!head.intersect(p.view).isEmpty()) {
        const title = s.local("Live preview", "实时预览");
        const tw = @ceil((try c.text.measure(title, .{ .px = 11.5 * c.scale, .weight = .medium }, 0)).width / c.scale);
        try c.labelWeight(rect(head.x, head.y, tw + 4, head.h), title, 11.5, .medium, pal.text_subtle, false);

        // Compact sample switcher next to label
        const sample_labels = [_]m.Str{
            s.local("Chat + Code", "对话 + 代码"),
            s.local("Prose", "长文"),
            s.local("Code", "代码"),
        };
        var sx = head.x + tw + 12;
        const sample_w_limit = head.right() - 220;
        if (sx + 130 < sample_w_limit) {
            var slots: [sample_labels.len]w.Rect = undefined;
            var count: usize = 0;
            for (sample_labels, 0..) |lbl, idx| {
                const lw = @ceil((try c.text.measure(lbl, .{ .px = 11 * c.scale, .weight = .medium }, 0)).width / c.scale) + 14;
                if (sx + lw > sample_w_limit) break;
                slots[idx] = rect(sx, head.y + 2, lw, 22);
                count += 1;
                sx += lw + 4;
            }
            if (count > 0) {
                const group = m.id("stream.preview.sample");
                const choice = try ui.liquid.choose(c, group, slots[0..count], pv.sample_mode, .{});
                if (choice.activated and choice.changed) {
                    pv.sample_mode = @intCast(choice.index);
                    pv.restart(c.now);
                    c.requestFrame();
                }
                if (pv.sample_mode < count) try choice.lens.paint(c, choice.lens.bounds, 11, 1);
                for (slots[0..count], 0..) |pill, idx| {
                    const active = pv.sample_mode == idx;
                    const item = w.childId(group, idx);
                    if (!active and c.hovered == item) try c.border(pill, 11, pal.surface_hover, pal.border_subtle, 1 / c.scale);
                    if (c.focus_visible and c.layout.focused == item) try c.border(pill, 11, @splat(0), pal.focus, 1 / c.scale);
                    try c.labelWeight(pill, sample_labels[idx], 11, .medium, if (active) pal.accent else pal.text_muted, true);
                }
            }
        }

        // Right-aligned controls: Reset (if customized), Replay, Bursty toggle
        var rx = head.right();
        if (!sp.isDefault()) {
            const rst_lbl = s.local("Reset", "恢复默认");
            const rw = try l.buttonWidth(c, rst_lbl, .rotate_ccw);
            rx -= rw;
            if (try l.glassButton(c, m.id("stream.reset_all"), rect(rx, head.y + 1, rw, 24), rst_lbl, .rotate_ccw, true)) {
                const def = StreamTextPrefs{};
                s.prefs.applyStreamText(def);
                try f.emit(.{ .set_stream_config = def });
                pv.restart(c.now);
            }
            rx -= 6;
        }
        const rep_lbl = s.local("Replay", "重播");
        const rep_w = try l.buttonWidth(c, rep_lbl, .play);
        rx -= rep_w;
        if (try l.glassButton(c, m.id("stream.preview.replay"), rect(rx, head.y + 1, rep_w, 24), rep_lbl, .play, true)) {
            pv.restart(c.now);
            c.requestFrame();
        }
        rx -= 6;
        const loop_lbl = s.local("Loop", "循环");
        const loop_w = @ceil((try c.text.measure(loop_lbl, .{ .px = 11 * c.scale, .weight = .medium }, 0)).width / c.scale) + 14;
        rx -= loop_w;
        if (rx > sx + 4) {
            const lr = rect(rx, head.y + 2, loop_w, 22);
            const lhit = try c.control(m.id("stream.preview.loop"), lr, true);
            try c.border(lr, 11, pal.surface, pal.border_subtle, 1 / c.scale);
            try ui.liquid.latch(c, m.id("stream.preview.loop"), lr, 11, pv.loop, lhit);
            try c.labelWeight(lr, loop_lbl, 11, .medium, if (pv.loop) pal.accent else pal.text_muted, true);
            if (lhit.clicked) {
                pv.loop = !pv.loop;
                if (pv.loop) pv.restart(c.now);
                c.requestFrame();
            }
        }
        rx -= 6;
        const burst_lbl = if (pv.bursty) s.local("Bursty", "模拟抖动") else s.local("Steady", "匀速流");
        const bw = @ceil((try c.text.measure(burst_lbl, .{ .px = 11 * c.scale, .weight = .medium }, 0)).width / c.scale) + 16;
        rx -= bw;
        if (rx > sx + 4) {
            const br = rect(rx, head.y + 2, bw, 22);
            const bhit = try c.control(m.id("stream.preview.bursty"), br, true);
            try c.border(br, 11, pal.surface, pal.border_subtle, 1 / c.scale);
            try ui.liquid.latch(c, m.id("stream.preview.bursty"), br, 11, pv.bursty, bhit);
            try c.labelWeight(br, burst_lbl, 11, .medium, if (pv.bursty) pal.accent else pal.text_muted, true);
            if (bhit.clicked) {
                pv.bursty = !pv.bursty;
                pv.restart(c.now);
                c.requestFrame();
            }
        }
    }

    // Prepare typography matching the user's real chat font & size settings.
    const saved_sans = c.text.preferred_sans;
    const saved_mono = c.text.preferred_mono;
    defer {
        c.text.preferred_sans = saved_sans;
        c.text.preferred_mono = saved_mono;
    }
    c.text.preferred_sans = c.text.familyIndex(s.prefs.UIFont);
    c.text.preferred_mono = c.text.familyIndex(s.prefs.CodeFont);

    const chat_px: f32 = std.math.clamp(@as(f32, @floatFromInt(s.prefs.chatFontSize())), 12, 22);
    const code_px: f32 = @max(11.5, chat_px - 1.5);
    const width = @max(1, p.body.w - 28) * c.scale;

    const show_prose = pv.sample_mode != 2;
    const show_code = pv.sample_mode != 1;
    const prose_text: m.Str = if (pv.sample_mode == 1)
        s.local(
            "When tokens arrive in jagged bursts, the buffer smooths every phrase into a calm cadence. Numbers like 3.14, 1,000, and links like https://kephal.dev stay intact from start to finish.",
            "当模型输出忽快忽慢、成块突发时，缓冲层会将其抚平为稳定阅读节奏。像 3.14、1,000 与 https://kephal.dev 这样的数值和链接会完整保留，直到最后一个字落定。",
        )
    else
        s.local(
            "At 8 am, the 0.4s buffer smooths bursty chunks, keeping 3.14 and 1,000 intact as words flow in.",
            "清晨 8 点，0.4s 缓冲层抚平突发片段，数值 3.14 与 1,000 完整不误断，文字顺滑流入画布。",
        );

    const prose_spec = ui.text.FontSpec{ .px = chat_px * c.scale };
    const code_spec = ui.text.FontSpec{ .px = code_px * c.scale, .mono = true, .tnum = true };

    var full_prose_h: f32 = 0;
    if (show_prose) {
        var fp_ref = try c.text.layoutLinesReadOnly(c.temp(), prose_text, prose_spec, width, .word, false);
        defer fp_ref.deinit();
        var fp = fp_ref.get().*;
        fp.line_height = @max(fp.line_height, @ceil(chat_px * 1.60 * c.scale));
        full_prose_h = @max(stream.waitFigureSide(chat_px), fp.line_height * l.num(fp.lines.items.len) / c.scale);
    }
    var full_code_h: f32 = 0;
    if (show_code) {
        var fc_ref = try c.text.layoutLinesReadOnly(c.temp(), zig_sample, code_spec, width, .word, false);
        defer fc_ref.deinit();
        var fc = fc_ref.get().*;
        fc.line_height = @max(fc.line_height, @ceil(code_px * 1.50 * c.scale));
        full_code_h = @max(stream.waitFigureSide(chat_px), fc.line_height * l.num(fc.lines.items.len) / c.scale);
    }
    const divider_gap: f32 = if (show_prose and show_code) 32 else 0;
    const footer_h: f32 = 24;
    const box = p.spacedRow(24 + full_prose_h + divider_gap + full_code_h + footer_h, 8);
    if (box.intersect(p.view).isEmpty()) return;

    // Auto-restart preview whenever config, language, or sample changes.
    var h = std.hash.Wyhash.init(0x57ea11);
    h.update(&.{ @backingInt(cfg.effect), @backingInt(cfg.unit), @intFromBool(cfg.smart_context), @intFromBool(cfg.wait_figure), pv.sample_mode, @intFromBool(pv.bursty), @intFromBool(is_zh) });
    h.update(std.mem.asBytes(&cfg.pace_cps));
    h.update(std.mem.asBytes(&cfg.buffer_ms));
    h.update(std.mem.asBytes(&cfg.transition_ms));
    const sig = h.final();
    if (pv.start_at < 0 or pv.config_sig != sig) {
        pv.config_sig = sig;
        pv.restart(c.now);
    }

    try c.border(box, 12, pal.code_bg, pal.border_subtle, 1 / c.scale);
    const inner = box.inset(.symmetric(14, 12));

    const reduced = c.scheduler.reduce_motion or c.paused() or c.instant_transition;
    const wait_dur: f64 = if (cfg.wait_figure and !reduced) 0.65 else 0.0;
    const elapsed = @max(0.0, c.now - pv.start_at);
    const in_wait = !reduced and elapsed < wait_dur;

    var status_phase: m.Str = s.local("Settled", "已落定");
    var prose_shown_len: usize = if (show_prose) prose_text.len else 0;
    var code_shown_len: usize = if (show_code) zig_sample.len else 0;
    var prose_reveal: ?*const stream.RevealTrack = null;
    var code_reveal: ?*const stream.RevealTrack = null;

    if (reduced) {
        status_phase = s.local("Reduced motion (instant)", "减少动效（立即显示）");
    } else if (in_wait) {
        prose_shown_len = 0;
        code_shown_len = 0;
        status_phase = s.local("Waiting for first token…", "等待首个字抵达…");
        c.animateAmbient();
    } else {
        const stream_t = elapsed - wait_dur;
        var prose_done = !show_prose;
        if (show_prose) {
            const arrived = simulatedArrivedBytes(prose_text, stream_t, pv.bursty);
            if (arrived != pv.prose_pacer.last_limit) pv.prose_rev += 1;
            const still_arriving = arrived < prose_text.len;
            pv.prose_pacer.stepWithConfig(c.now, prose_text[0..arrived], pv.prose_rev, still_arriving, true, false, cfg, .prose, false);
            prose_shown_len = pv.prose_pacer.shown;
            if (pv.prose_pacer.reveal.len > 0) prose_reveal = &pv.prose_pacer.reveal;
            prose_done = !still_arriving and prose_shown_len >= prose_text.len and !pv.prose_pacer.active(c.now);
        }

        var code_done = !show_code;
        if (show_code) {
            // Start code right after prose finishes arriving (or immediately in Code-only mode).
            const code_delay: f64 = if (show_prose) (if (pv.bursty) 0.90 else 0.75) else 0.0;
            const code_t = @max(0.0, stream_t - code_delay);
            const arrived = simulatedArrivedBytes(zig_sample, code_t, pv.bursty);
            if (arrived != pv.code_pacer.last_limit) pv.code_rev += 1;
            const still_arriving = arrived < zig_sample.len;
            if (arrived > 0) {
                pv.code_pacer.stepWithConfig(c.now, zig_sample[0..arrived], pv.code_rev, still_arriving, true, false, cfg, .code, false);
                code_shown_len = pv.code_pacer.shown;
                if (pv.code_pacer.reveal.len > 0) code_reveal = &pv.code_pacer.reveal;
            } else {
                code_shown_len = 0;
            }
            code_done = !still_arriving and code_shown_len >= zig_sample.len and !pv.code_pacer.active(c.now);
        }

        if (prose_done and code_done) {
            if (pv.settled_at < 0) pv.settled_at = c.now;
            if (pv.loop) {
                const rest_age = c.now - pv.settled_at;
                if (rest_age >= 1.8) {
                    pv.restart(c.now);
                    c.animateAmbient();
                } else {
                    // Sleep cleanly between loops instead of burning GPU at idle.
                    c.scheduleWake(1.8 - rest_age);
                }
                status_phase = s.local("Settled · replaying soon", "已落定 · 即将重播");
            } else {
                // Park cleanly at 0.0 FPS once settled until Replay or a setting changes.
                status_phase = s.local("Settled", "已落定");
            }
        } else {
            pv.settled_at = -1;
            status_phase = s.local("Streaming…", "流式输出中…");
            // Keep glyph transitions smooth without raising the idle or wait-indicator cadence.
            c.requestFrameRate(.fixed(@min(60, c.refreshRate())));
        }
    }

    var cursor_y = inner.y;
    if (in_wait) {
        const side = stream.waitFigureSide(chat_px);
        try stream.paintWaitFigure(c, rect(inner.x, cursor_y, side, side), true);
        try c.label(rect(inner.x + side + 10, cursor_y, @max(0, inner.w - side - 10), side), s.local("Waiting for first token…", "等待首个字抵达…"), 12, pal.text_subtle, false);
    } else {
        if (show_prose) {
            if (prose_shown_len > 0) {
                var layout_ref = try c.text.layoutLinesReadOnly(c.temp(), prose_text[0..prose_shown_len], prose_spec, width, .word, false);
                defer layout_ref.deinit();
                var layout = layout_ref.get().*;
                layout.line_height = @max(layout.line_height, @ceil(chat_px * 1.60 * c.scale));
                const first_glyph = c.scene.items.items.len;
                try layout.emitGlyphs(c.scene, inner.x * c.scale, cursor_y * c.scale, pal.text);
                if (prose_reveal) |track| {
                    try stream.applyLayoutReveal(c, &layout, first_glyph, track, cfg.resolveEffect(.prose), prose_spec, chat_px);
                }
            }
            cursor_y += full_prose_h;
        }
        if (show_code) {
            if (show_prose) {
                const heading_y = cursor_y + 6;
                try c.icon(.file_zig, rect(inner.x, heading_y + 2, 16, 16), pal.accent2);
                try c.labelWeight(rect(inner.x + 21, heading_y, 28, 20), "Zig", 11.5, .semibold, pal.text_muted, false);
                try c.box(rect(inner.x + 50, heading_y + 10, @max(0, inner.w - 50), 1 / c.scale), 0, pal.border_subtle);
                cursor_y = heading_y + 26;
            }
            if (code_shown_len > 0) {
                var code_layout = try c.text.layoutLines(c.temp(), zig_sample[0..code_shown_len], code_spec, width, .word, false);
                defer code_layout.deinit();
                code_layout.line_height = @max(code_layout.line_height, @ceil(code_px * 1.50 * c.scale));
                for (code_layout.cells.items) |*cell| {
                    if (cell.start < zig_kinds.len) cell.color = pal.codeInk(zig_kinds[cell.start]);
                }
                const first_code = c.scene.items.items.len;
                try code_layout.emitGlyphs(c.scene, inner.x * c.scale, cursor_y * c.scale, pal.text);
                if (code_reveal) |track| {
                    try stream.applyLayoutReveal(c, &code_layout, first_code, track, cfg.resolveEffect(.code), code_spec, code_px);
                }
            }
        }
    }

    // Quiet status strip at bottom of preview card showing resolved effects & pace.
    const foot_y = box.bottom() - footer_h - 2;
    try c.box(rect(inner.x, foot_y - 2, inner.w, 1 / c.scale), 0, alpha(pal.border_subtle, 0.7));
    const prose_eff = cfg.resolveEffect(.prose).label(is_zh);
    const code_eff = cfg.resolveEffect(.code).label(is_zh);
    const summary = try f.fmt(
        "{s} · {s}/{s} · {d} {s}",
        .{ status_phase, prose_eff, code_eff, cfg.pace_cps, s.local("ch/s", "字/秒") },
    );
    try c.label(rect(inner.x, foot_y + 2, inner.w, 18), summary, 11, pal.text_subtle, false);
}

/// Complete Streaming Text tuning controls + live preview inside Settings -> Appearance.
pub fn streamingTextSection(p: *l.Pane) !void {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    const is_zh = s.language() != .en;
    var sp = s.prefs.streamText();
    var changed = false;

    // 1. Five transition effects as tactile liquid-glass chips (matching Theme picker).
    const active_eff = stream.Effect.parse(sp.effect);
    p.pad(14);
    var chip_row = p.row(34);
    var x = chip_row.x;
    var chips: [stream.Effect.all.len]?w.Rect = @splat(null);
    var inputs: [stream.Effect.all.len]w.Interaction = @splat(.{});
    for (stream.Effect.all, 0..) |eff, i| {
        const lbl = eff.label(is_zh);
        const sz = try c.text.measure(lbl, .{ .px = 12.5 * c.scale, .weight = .medium }, 0);
        const width = @min(chip_row.w, @ceil(sz.width / c.scale) + 28);
        if (i != 0 and x + width > chip_row.right()) {
            chip_row = p.row(34);
            x = chip_row.x;
        }
        const chip = rect(x, chip_row.y, width, chip_row.h);
        x += width + 8;
        if (chip.intersect(p.view).isEmpty()) continue;
        chips[i] = chip;
        const cid = w.childId(m.id("stream.effect"), i);
        inputs[i] = try c.control(cid, chip, true);
        if (inputs[i].clicked and eff != active_eff) {
            sp.effect = eff.key();
            changed = true;
        }
    }
    const active_idx: usize = @backingInt(stream.Effect.parse(sp.effect));
    for (stream.Effect.all, 0..) |_, i| {
        const chip = chips[i] orelse continue;
        if (i == active_idx) continue;
        const cid = w.childId(m.id("stream.effect"), i);
        const ht = try c.tween(w.childId(cid, 777), if (inputs[i].hovered) 1.0 else 0.0, 0.15, .softEase);
        const bg = ui.theme.mix(l.glassTint(c.palette, 0.58, 0.52), l.glassTint(c.palette, 0.84, 0.64), ht);
        const edge = ui.theme.mix(c.palette.border_subtle, c.palette.border_strong, ht);
        try c.border(chip, 8, bg, edge, 1 / c.scale);
    }
    if (chips[active_idx]) |sel_chip| {
        const pill_motion = try c.liquidPill(m.id("stream.effect.pill"), active_idx, rect(sel_chip.x - p.body.x, sel_chip.y - p.start, sel_chip.w, sel_chip.h), true, 0.08, c.focus_visible);
        var pill = pill_motion.bounds;
        pill.x += p.body.x;
        pill.y += p.start;
        if (!pill.intersect(p.view).isEmpty()) try pill_motion.paint(c, pill, 8, 1);
    }
    for (stream.Effect.all, 0..) |eff, i| {
        const chip = chips[i] orelse continue;
        if (inputs[i].focused and c.focus_visible) try c.border(chip, 8, @splat(0), c.palette.focus, 1 / c.scale);
        try c.labelWeight(chip, eff.label(is_zh), 12.5, .medium, if (i == active_idx) c.palette.text else c.palette.text_muted, true);
    }

    // Short caption describing the selected transition effect.
    try l.wrapNote(p, stream.Effect.parse(sp.effect).description(is_zh), c.palette.text_muted);
    p.pad(4);
    try p.cardDivider();

    // 2. Unit segmented control: Auto | Letter | Word | Phrase
    const unit_labels = [_]m.Str{
        stream.Unit.auto.label(is_zh),
        stream.Unit.letter.label(is_zh),
        stream.Unit.word.label(is_zh),
        stream.Unit.phrase.label(is_zh),
    };
    const unit_area = try p.flatRow(
        s.local("Reveal unit", "呈现单位"),
        s.local("Choose whether prose reveals by letter, word, or phrase. Code and tool output always stream by letter.", "选择正文按逐字、逐词或逐句呈现；代码与工具输出始终保持逐字以免误断数值与链接。"),
        268,
        30,
        true,
    );
    if (try p.segmentAt(m.id("stream.unit"), unit_area, &unit_labels, @backingInt(stream.Unit.parse(sp.unit)))) |idx| {
        sp.unit = stream.Unit.all[idx].key();
        changed = true;
    }

    // 3. Smart per-content matching toggle
    const smart_r = try p.flatRow(
        s.local("Smart per-content matching", "按内容智能匹配"),
        s.local("Use Decode / Pixel trail for code & tool output and Rise for titles while prose uses your chosen effect.", "对话正文使用所选动效，代码与工具输出自动采用字符解码/像素尾迹，标题采用轻盈上浮。"),
        44,
        24,
        true,
    );
    if (try p.toggleAt(m.id("stream.smart"), smart_r, sp.smart_context)) |v| {
        sp.smart_context = v;
        changed = true;
    }

    // 4. Waiting figure toggle
    const wait_r = try p.flatRow(
        s.local("Waiting figure", "等待图形"),
        s.local("Show the Kephal mark where the reply will begin while waiting for the first token.", "等待首个字符时，在回复起始位置显示 Kephal 星环。"),
        44,
        24,
        true,
    );
    if (try p.toggleAt(m.id("stream.wait"), wait_r, sp.wait_figure)) |v| {
        sp.wait_figure = v;
        changed = true;
    }

    // 5. Pace / Buffer / Duration sliders
    if (try streamRangeSlider(
        p,
        m.id("stream.pace"),
        s.local("Reading pace", "流式语速"),
        s.local("Steady character release rate (default 110 ch/s). Automatically accelerates on fast models.", "基础稳定输出速率（默认 110 字/秒），高速模型会自动平滑提速追赶。"),
        sp.pace_cps,
        StreamTextPrefs.pace_min,
        StreamTextPrefs.pace_max,
        10,
        StreamTextPrefs.pace_default,
        s.local(" ch/s", " 字/秒"),
        true,
    )) |v| {
        sp.pace_cps = v;
        changed = true;
    }

    if (try streamRangeSlider(
        p,
        m.id("stream.buffer"),
        s.local("Smoothing buffer", "平滑缓冲窗口"),
        s.local("Target lookahead buffer to absorb burst-and-stall network chunks (default 400 ms).", "用于吸收网络突发与卡顿的平滑缓冲时间（默认 400 ms）。"),
        sp.buffer_ms,
        StreamTextPrefs.buffer_min,
        StreamTextPrefs.buffer_max,
        20,
        StreamTextPrefs.buffer_default,
        " ms",
        true,
    )) |v| {
        sp.buffer_ms = v;
        changed = true;
    }

    if (try streamRangeSlider(
        p,
        m.id("stream.duration"),
        s.local("Transition duration", "过渡时长"),
        s.local("How long each newly revealed unit takes to settle into final crisp ink (default 300 ms).", "每个新出现单位从过渡态落定为清晰文字的耗时（默认 300 ms）。"),
        sp.transition_ms,
        StreamTextPrefs.transition_min,
        StreamTextPrefs.transition_max,
        20,
        StreamTextPrefs.transition_default,
        " ms",
        false,
    )) |v| {
        sp.transition_ms = v;
        changed = true;
    }

    if (changed) {
        s.prefs.applyStreamText(sp);
        try f.emit(.{ .set_stream_config = sp });
    }

    // 6. Interactive Live Preview card driven by the exact same StreamPacer & GPU reveal engine!
    try streamPreviewCard(p, sp, streamConfigOf(sp));
}

test "streaming effect buttons stay inside the card and wrap before the caption" {
    const t = std.testing;
    const Fixture = struct {
        fn draw(c: *w.UiContext, view: w.Rect) !void {
            const s: *m.SettingsState = @ptrCast(@alignCast(c.user_data.?));
            var f = m.Frame{ .s = s, .c = c };
            var scroll: m.Scroll = .{};
            var pane = try l.Pane.begin(&f, view, view.w, m.id("stream.test"), &scroll);
            defer pane.restore();
            try pane.beginSection();
            try streamingTextSection(&pane);
            try pane.finish();
        }
    };
    for ([_]m.Str{ "zh-Hans", "en" }) |language| {
        const tester = try ui.tester.Tester.init(t.allocator, 360, 600, true);
        defer tester.deinit();
        var state = m.SettingsState.init(t.allocator);
        defer state.deinit();
        state.prefs.Language = language;
        tester.setView(Fixture.draw, &state);
        try tester.frame();
        var chips: [stream.Effect.all.len]w.Rect = undefined;
        for (&chips, 0..) |*chip, i| {
            chip.* = for (tester.ctx.layout.regions.items) |region| {
                if (region.id == w.childId(m.id("stream.effect"), i)) break region.rect;
            } else return error.MissingEffectButton;
            try t.expect(chip.y >= 12 and chip.right() <= 360 - 16);
        }
        try t.expect(chips[chips.len - 1].y >= chips[0].bottom() + 8);
    }
}

test "wallpaper slider reuses bounded artwork through zoom, blur and scroll" {
    const t = std.testing;
    const c = try w.UiContext.init(t.allocator, null);
    defer c.deinit();
    var s = m.SettingsState.init(t.allocator);
    defer s.deinit();
    for (0..101) |i| {
        const scale: f32 = if (i % 2 == 0) 1 else 2;
        try c.beginFrame(900, 600, scale, l.num(i) / 60);
        for (0..2) |preset| {
            try scenic(c, &s, rect(16 + l.num(preset) * 180, 28 + l.num(i), 120 + l.num(i) / 4, 50), preset, l.num(i) / 100);
        }
        try t.expect(c.scene.items.items.len <= 4);
        _ = try c.finishFrame(false);
    }
    try t.expectEqual(4, s.wp_thumb_cache.count());
}

test "only a visible streaming preview requests 60 Hz, then parks" {
    const t = std.testing;
    const Fixture = struct {
        state: m.SettingsState,
        hidden: bool = false,
        fn draw(c: *w.UiContext, view: w.Rect) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            var f = m.Frame{ .s = &self.state, .c = c };
            var scroll: m.Scroll = .{};
            var pane = try l.Pane.begin(&f, view, view.w, m.id("preview.cadence"), &scroll);
            defer pane.restore();
            if (self.hidden) pane.y += view.h;
            const sp = self.state.prefs.streamText();
            try streamPreviewCard(&pane, sp, streamConfigOf(sp));
            try pane.finish();
        }
    };
    const tester = try ui.tester.Tester.init(t.allocator, 760, 540, false);
    defer tester.deinit();
    var fixture = Fixture{ .state = m.SettingsState.init(t.allocator) };
    defer fixture.state.deinit();
    tester.setView(Fixture.draw, &fixture);
    try tester.frame();
    try t.expect(tester.ctx.animationRate() <= ui.platform.ambient_frame_hz);
    try tester.advance(740);
    try t.expectEqual(@as(u32, 60), tester.ctx.animationRate());
    fixture.hidden = true;
    try tester.advance(17);
    try t.expectEqual(0, tester.ctx.animationRate());
    fixture.hidden = false;
    for (0..100) |_| {
        try tester.advance(100);
        if (tester.ctx.animationRate() == 0) break;
    }
    try t.expect(fixture.state.stream_preview.settled_at >= 0);
    try t.expectEqual(0, tester.ctx.animationRate());
    tester.ctx.scheduler.reduce_motion = true;
    fixture.state.stream_preview.start_at = -1;
    try tester.advance(17);
    try t.expectEqual(0, tester.ctx.animationRate());
}
