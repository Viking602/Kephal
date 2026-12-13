const std = @import("std");
const ui = @import("ui");
const w = ui.widgets;
const m = @import("mod.zig");
const l = @import("controls.zig");
const g = @import("tabs_general.zig");
const matches = @import("settings_modal.zig").matches;
const Mode = @import("app").prefs.AppearanceMode;
const ChatFont = @import("app").prefs.ChatFont;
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
        var anim_r = try c.elasticPillFor(m.id("appearance.mode.ring"), active_idx, rect(af.x - p.body.x, af.y - p.start, af.w, af.h), true, 0.04, c.focus_visible);
        anim_r.x += p.body.x;
        anim_r.y += p.start;
        ring_r = anim_r;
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
        var pill = try c.elasticPillFor(m.id("theme.pill"), active_idx, rect(sel_chip.x - p.body.x, sel_chip.y - p.start, sel_chip.w, sel_chip.h), true, 0.08, c.focus_visible);
        pill.x += p.body.x;
        pill.y += p.start;
        if (!pill.intersect(p.view).isEmpty()) try ui.glass.paintLiquidActivePill(c, pill, 8, 1);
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
    const engine_addr = @intFromPtr(&c.text);
    if (s.wp_thumb_engine != engine_addr) {
        s.wp_thumb_cache.clearRetainingCapacity();
        s.wp_thumb_engine = engine_addr;
    }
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

pub fn settingsSliderPreview(c: *w.UiContext, r: w.Rect, kind: PreviewKind, value: u8, wallpaper_key: m.Str) !void {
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
        };
        const orb2 = switch (pal.preset) {
            .spring_missive => alpha(hex(if (pal.dark) 0xe0c486 else 0xfff0c4), 0.72),
            .nebula => alpha(hex(if (pal.dark) 0x38bdf8 else 0x60b8ff), 0.65),
            .graphite => alpha(hex(if (pal.dark) 0x6ec6a2 else 0xffffff), 0.72),
        };
        try c.box(rect(r.x + 5, r.y + 3, 14, 14), 7, orb1);
        try c.box(rect(r.right() - 19, r.bottom() - 15, 14, 14), 7, orb2);

        const tile = r.inset(.symmetric(6, 4));
        const pill_fill = alpha(if (pal.dark) pal.panel_opaque else hex(0xffffff), 0.96 - 0.78 * fraction);
        try c.border(tile, 4.5, pill_fill, alpha(hex(0xffffff), if (pal.dark) 0.28 else 0.86), 1 / c.scale);
        try c.labelWeight(tile, "Aa", 10.5, .semibold, pal.text, true);
    } else {
        const preset = l.selected(&wallpapers, wallpaper_key);
        try scenic(c, r, if (preset == 0) 0 else preset - 1, if (kind == .blur) fraction else 0);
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
    const pal = c.palette;
    const cy = r.y + r.h / 2;
    const track_h: f32 = 4.5;
    const track_y = cy - track_h / 2;
    const track_bg = if (pal.dark) alpha(hex(0xffffff), 0.14) else alpha(pal.border_strong, 0.55);
    try c.box(rect(start, track_y, width, track_h), track_h / 2, track_bg);

    // Subtle default detent tick (e.g. 60% for glass, 25% for blur, 50% for clarity)
    const def_x = start + width * (l.num(default_pct) / 100);
    try c.box(rect(def_x - 0.75, track_y - 2.5, 1.5, track_h + 5), 0.75, alpha(pal.text_subtle, 0.45));

    // Active filled track
    const fill_w = width * next;
    if (fill_w > 1) try c.box(rect(start, track_y, fill_w, track_h), track_h / 2, pal.accent_fill);

    // Tactile white circular thumb with drop shadow and accent rim
    const thumb_d: f32 = if (v.pressed) 15 else if (v.hovered) 14.5 else 14;
    const thumb = rect(start + fill_w - thumb_d / 2, cy - thumb_d / 2, thumb_d, thumb_d);
    try c.box(rect(thumb.x, thumb.y + 1, thumb.w, thumb.h), thumb_d / 2, alpha(hex(0x0f172a), if (pal.dark) 0.42 else 0.16));
    const thumb_fill = if (pal.dark) hex(0xf3f6fa) else hex(0xffffff);
    const thumb_rim = if (v.focused and c.focus_visible) pal.focus else alpha(pal.accent, if (v.hovered or v.pressed) 0.85 else 0.48);
    try c.border(thumb, thumb_d / 2, thumb_fill, thumb_rim, 1.25);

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
    try settingsSliderPreview(c, swatch, kind, shown_pct, p.f.s.prefs.Wallpaper);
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
        try scenic(c, r, preset_idx - 1, blur);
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
        if (!painted_custom) try scenic(c, r, 0, blur);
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
    var desc_lines = try c.text.layoutLines(c.temp(), desc_text, .{ .px = 12 * c.scale }, @max(1, meta_w * c.scale), .word, false);
    defer desc_lines.deinit();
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
                        try scenic(c, art, slot - 1, 0);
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
    const fill = if (trig_in.pressed) pal.surface_pressed else ui.glass.glassControlBg(pal, trig_in.hovered or open_now);
    const rim = if (trig_in.focused and c.focus_visible) pal.focus else if (open_now) alpha(pal.accent, 0.75) else if (trig_in.hovered) pal.border_strong else ui.glass.glassCardBorder(pal);
    try c.border(trigger, 8, fill, rim, 1 / c.scale);
    try c.labelWeight(trigger.inset(.{ .left = 11, .right = 26 }), display, 12.5, .medium, pal.text, false);
    try c.icon(.chevron_down, rect(trigger.right() - 22, trigger.y + 8, 14, 14), pal.icon_muted);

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
    var text = try c.text.layoutLines(c.temp(), prose, .{ .px = chat_px * c.scale }, width, .word, false);
    defer text.deinit();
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
