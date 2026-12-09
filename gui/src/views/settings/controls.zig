const std = @import("std");
const ui = @import("ui");
const w = ui.widgets;
const m = @import("mod.zig");
const Rect = w.Rect;
const rect = w.rect;
pub const num = ui.scene.number;

pub fn numericLabel(c: *w.UiContext, r: Rect, value: m.Str, px: f32, color: w.Color) !void {
    const q = c.pixels(r);
    var line = try c.text.layoutLines(c.temp(), value, .{ .px = px * c.scale, .weight = .semibold, .tnum = true }, q[2], .none, true);
    defer line.deinit();
    try line.emitGlyphs(c.scene, q[0] + (q[2] - line.metrics.width) / 2, q[1] + (q[3] - line.line_height) / 2, color);
}

pub fn column(r: Rect, index: usize, count: usize, gap: f32) Rect {
    const width = @max(0, (r.w - gap * num(count - 1)) / num(count));
    return rect(r.x + num(index) * (width + gap), r.y, width, r.h);
}
pub fn centered(view: Rect, width: f32, height: f32) Rect {
    const bw = @min(view.w, width);
    const bh = @min(view.h, height);
    return rect(view.x + (view.w - bw) / 2, view.y + (view.h - bh) / 2, bw, bh);
}
/// Quiet shell chrome, with the keyboard focus ring inside the hit target.
pub fn shellButton(c: *w.UiContext, key: u64, r: Rect) !w.Interaction {
    const input = try c.control(key, r, true);
    const target: f64 = if (input.pressed) 1.0 else if (input.hovered) 0.65 else 0.0;
    const t = try c.tweenFade(w.childId(key, 777), target, 0.15, .softEase);
    const pal = c.palette;
    const hover_bg = if (pal.glass_level <= 0.005) pal.surface_hover else ui.theme.withAlpha(white, if (pal.dark) 0.085 else 0.60);
    const fill = if (t <= 0.005)
        @as(w.Color, @splat(0))
    else if (t <= 0.65)
        ui.theme.withAlpha(hover_bg, hover_bg[3] * (t / 0.65))
    else
        ui.theme.mix(hover_bg, pal.surface_pressed, (t - 0.65) / 0.35);
    const edge = if (input.focused and c.focus_visible) pal.focus else @as(w.Color, @splat(0));
    try c.border(r, 8, fill, edge, 1 / c.scale);
    return input;
}
const white = ui.theme.hex(0xffffff);

pub fn glassTint(pal: ui.theme.Palette, light: f32, dark: f32) w.Color {
    return glassFill(pal, light, dark);
}
fn glassFill(pal: ui.theme.Palette, light: f32, dark: f32) w.Color {
    const base = if (pal.dark) (if (pal.surface[3] >= 0.78) pal.surface else ui.theme.mix(pal.panel_opaque, white, 0.06)) else if (pal.surface_raised[3] >= 0.78) pal.surface_raised else white;
    return ui.theme.withAlpha(base, ui.theme.glassTint(if (pal.dark) dark else light, pal.glass_level));
}
fn rim(pal: ui.theme.Palette) w.Color {
    if (pal.glass_level <= 0.005) return pal.border;
    if (pal.dark) return ui.theme.mix(pal.border, ui.theme.withAlpha(white, 0.24), 0.34);
    return ui.theme.mix(pal.border, ui.theme.withAlpha(white, 0.78), 0.38);
}
pub fn hoverGlassAlpha(c: *w.UiContext, r: Rect, radius: f32, opacity: f32) !void {
    const op = std.math.clamp(opacity, 0, 1);
    if (op <= 0.005) return;
    const pal = c.palette;
    const solid = pal.glass_level <= 0.005;
    const fill = if (solid)
        ui.theme.withAlpha(pal.surface_hover, pal.surface_hover[3] * op)
    else
        ui.theme.withAlpha(white, (if (pal.dark) @as(f32, 0.085) else 0.60) * op);
    const edge_base = if (solid)
        pal.border_subtle
    else if (pal.dark)
        ui.theme.withAlpha(white, 0.15)
    else
        ui.theme.mix(pal.border, white, 0.52);
    const edge = ui.theme.withAlpha(edge_base, edge_base[3] * op);
    try c.border(r, radius, fill, edge, 1 / c.scale);
}
pub fn hoverGlass(c: *w.UiContext, r: Rect, radius: f32) !void {
    return hoverGlassAlpha(c, r, radius, 1);
}
pub fn glassCard(c: *w.UiContext, card: Rect) !void {
    const pal = c.palette;
    var shadow = c.pixels(card);
    shadow[1] += 2 * c.scale;
    const sh_col = if (pal.dark) ui.theme.rgba(0, 0, 0, 0.26) else ui.theme.rgba(18, 28, 42, 0.045);
    try c.scene.shadow(shadow, 12 * c.scale, sh_col, 5 * c.scale, c.pixels(card), false);
    try c.border(card, 12, glassFill(pal, 0.56, 0.46), rim(pal), 1 / c.scale);
    const level = std.math.clamp(pal.glass_level, 0, 1);
    if (level > 0.005) {
        const mult: f32 = if (level <= 0.60) level / 0.60 else 1.0 + 0.18 * (level - 0.60) / 0.40;
        const top_a: f32 = (if (pal.dark) @as(f32, 0.036) else 0.20) * mult;
        const spec_a: f32 = (if (pal.dark) @as(f32, 0.11) else 0.66) * mult;
        try ui.glass.paintGlassOpticalSheen(c, card, 12, ui.theme.withAlpha(white, top_a), ui.theme.withAlpha(white, spec_a));
    }
}
/// Solid primary accent CTA button (e.g. "+ Add provider", "Update to vX.Y.Z", "Save & Apply").
pub fn accentButton(c: *w.UiContext, key: u64, r: Rect, label: m.Str, icon: ?w.IconId, enabled: bool) !bool {
    if (r.isEmpty() or r.intersect(c.layer.clip).isEmpty()) return false;
    const input = if (enabled) try c.control(key, r, true) else w.Interaction{};
    const pal = c.palette;
    const target: f64 = if (!enabled) 0.0 else if (input.pressed) -1.0 else if (input.hovered) 1.0 else 0.0;
    const t = try c.tweenFade(w.childId(key, 777), target, 0.15, .softEase);
    const fill = if (!enabled)
        ui.theme.withAlpha(pal.accent_fill, 0.38)
    else if (t < -0.005)
        ui.theme.mix(pal.accent_fill, ui.theme.hex(0x000000), 0.14 * (-t))
    else if (t > 0.005)
        ui.theme.mix(pal.accent_fill, white, 0.08 * t)
    else
        pal.accent_fill;
    const edge = if (input.focused and c.focus_visible) pal.focus else ui.theme.withAlpha(pal.accent_fill, 0.9);
    const ink = white;
    try c.border(r, 8, fill, edge, 1 / c.scale);
    var body = r.inset(.symmetric(10, 0));
    if (icon) |image| {
        try c.icon(image, rect(body.x, r.y + (r.h - 14) / 2, 14, 14), ink);
        body = body.inset(.{ .left = 18 });
    }
    try c.labelWeight(body, label, 12, .semibold, ink, true);
    return input.clicked;
}
pub fn buttonWidth(c: *w.UiContext, label: m.Str, icon: ?w.IconId) !f32 {
    const size = try c.text.measure(label, .{ .px = 12 * c.scale, .weight = .medium }, 0);
    return @ceil(size.width / c.scale) + @as(f32, if (icon != null) 41 else 22);
}
/// Right-align a label-sized button within its slot, keeping its actual hit target compact.
pub fn settingsGlassButton(c: *w.UiContext, key: u64, area: Rect, label: m.Str, icon: ?w.IconId, enabled: bool) !bool {
    const width = @min(area.w, try buttonWidth(c, label, icon));
    const r = rect(area.right() - width, area.y + (area.h - 28) / 2, width, 28);
    return glassButton(c, key, r, label, icon, enabled);
}
/// Left-aligned compact glass button for action bars.
pub fn glassButton(c: *w.UiContext, key: u64, r: Rect, label: m.Str, icon: ?w.IconId, enabled: bool) !bool {
    if (r.isEmpty() or r.intersect(c.layer.clip).isEmpty()) return false;
    const input = if (enabled) try c.control(key, r, true) else w.Interaction{};
    const pal = c.palette;
    const target: f64 = if (!enabled) 0.0 else if (input.pressed) 1.0 else if (input.hovered) 0.7 else 0.0;
    const t = try c.tweenFade(w.childId(key, 777), target, 0.15, .softEase);
    const hov = @min(@as(f32, 1.0), t / 0.7);
    const prs = @max(@as(f32, 0.0), (t - 0.7) / 0.3);
    const rest_fill = glassFill(pal, 0.64, 0.48);
    const hov_fill = glassFill(pal, 0.84, 0.64);
    const base_fill = if (!enabled) glassFill(pal, 0.44, 0.36) else ui.theme.mix(rest_fill, hov_fill, hov);
    const fill = if (prs > 0.005) ui.theme.mix(base_fill, pal.surface_pressed, 0.35 * prs) else base_fill;
    const edge = if (input.focused and c.focus_visible) pal.focus else if (!enabled) pal.border_subtle else ui.theme.mix(rim(pal), pal.border_strong, hov);
    try c.border(r, 8, fill, edge, 1 / c.scale);
    var body = r.inset(.symmetric(9, 0));
    if (icon) |image| {
        const icon_ink = if (!enabled) pal.text_subtle else ui.theme.mix(pal.icon_muted, pal.accent, hov);
        try c.icon(image, rect(body.x, r.y + (r.h - 14) / 2, 14, 14), icon_ink);
        body = body.inset(.{ .left = 19 });
    }
    try c.labelWeight(body, label, 12, .medium, if (enabled) pal.text else pal.text_subtle, true);
    return input.clicked;
}
pub fn dangerGlassButton(c: *w.UiContext, key: u64, r: Rect, label: m.Str, icon: ?w.IconId, enabled: bool) !bool {
    if (r.isEmpty() or r.intersect(c.layer.clip).isEmpty()) return false;
    const input = if (enabled) try c.control(key, r, true) else w.Interaction{};
    const pal = c.palette;
    const target: f64 = if (!enabled) 0.0 else if (input.pressed) 1.0 else if (input.hovered) 0.7 else 0.0;
    const t = try c.tweenFade(w.childId(key, 777), target, 0.15, .softEase);
    const fill = if (!enabled) glassFill(pal, 0.4, 0.3) else ui.theme.withAlpha(pal.danger, 0.08 + 0.12 * t);
    const edge = if (input.focused and c.focus_visible) pal.focus else ui.theme.withAlpha(pal.danger, if (enabled) 0.42 + 0.16 * t else 0.18);
    const ink = if (enabled) pal.danger else pal.text_subtle;
    try c.border(r, 8, fill, edge, 1 / c.scale);
    var body = r.inset(.symmetric(9, 0));
    if (icon) |image| {
        try c.icon(image, rect(body.x, r.y + (r.h - 14) / 2, 14, 14), ink);
        body = body.inset(.{ .left = 19 });
    }
    try c.labelWeight(body, label, 12, .medium, ink, true);
    return input.clicked;
}
pub fn copyText(f: *m.Frame, text: m.Str) !void {
    if (text.len == 0) return;
    if (f.c.clipboard) |cb| cb.write(cb.context, text) catch {} else if (f.c.window) |win| win.clipboardWrite(text) catch {} else f.c.copy_request = text;
    try f.emit(.{ .copy_text = text });
}
pub fn parseHexRgb(raw: m.Str) ?[3]u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n#");
    if (trimmed.len != 6) return null;
    var out: [3]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, trimmed) catch return null;
    return out;
}
pub fn wrapNote(p: *Pane, text: m.Str, color: w.Color) !void {
    if (text.len == 0) return;
    const c = p.f.c;
    var lines = try c.text.layoutLines(c.temp(), text, .{ .px = 12 * c.scale }, @max(1, p.body.w * c.scale), .word, false);
    defer lines.deinit();
    const h = @max(18, lines.metrics.height / c.scale);
    const r = p.row(h);
    if (!r.intersect(p.view).isEmpty()) try lines.emitGlyphs(c.scene, r.x * c.scale, r.y * c.scale, color);
}
pub fn banner(p: *Pane, text: m.Str, tone: w.Tone) !void {
    if (text.len == 0) return;
    const c = p.f.c;
    const pal = c.palette;
    const ink = switch (tone) {
        .success => pal.success,
        .warning => pal.warning,
        .danger => pal.danger,
        .accent => pal.accent,
        .info => pal.info,
        .run => pal.run_accent,
        .neutral => pal.text_muted,
    };
    const fill = switch (tone) {
        .success => pal.success_surface,
        .warning => pal.warning_surface,
        .danger => pal.danger_surface,
        .accent => pal.accent_surface,
        .info => pal.info_surface,
        else => pal.surface,
    };
    const inner_w = @max(1, p.body.w - 24);
    var lines = try c.text.layoutLines(c.temp(), text, .{ .px = 12 * c.scale }, inner_w * c.scale, .word, false);
    defer lines.deinit();
    const h = @max(32, lines.metrics.height / c.scale + 16);
    const r = p.row(h);
    if (r.intersect(p.view).isEmpty()) return;
    try c.border(r, 9, fill, ui.theme.withAlpha(ink, 0.30), 1 / c.scale);
    try lines.emitGlyphs(c.scene, (r.x + 12) * c.scale, (r.y + 8) * c.scale, ink);
}
pub fn selected(options: []const m.Str, current: m.Str) usize {
    for (options, 0..) |item, i| if (m.equal(item, current)) return i;
    return 0;
}
pub fn choiceSurface(c: *w.UiContext, r: Rect, input: w.Interaction, active: bool) !void {
    const pal = c.palette;
    const fill = if (active) ui.theme.mix(pal.panel_opaque, pal.accent_fill, if (pal.dark) 0.20 else 0.11) else if (input.hovered) pal.surface_hover else pal.surface;
    const edge = if (input.focused and c.focus_visible) pal.focus else if (active) pal.accent else pal.border;
    try c.border(r, 9, fill, edge, if (active) 1.6 else 1 / c.scale);
}
pub fn button(f: *m.Frame, key: u64, r: Rect, label: m.Str, variant: w.ButtonVariant, action: m.SettingsAction) !void {
    if (!r.intersect(f.c.layer.clip).isEmpty() and (try w.button(f.c, key, r, .{ .label = label, .variant = variant })).clicked) try f.emit(action);
}
pub fn choice(f: *m.Frame, key: u64, r: Rect, values: []const m.Str, current: usize) !?usize {
    return choiceWithIcons(f, key, r, values, current, .plain);
}
pub fn choiceWithIcons(f: *m.Frame, key: u64, r: Rect, values: []const m.Str, current: usize, icons: w.DropdownIcons) !?usize {
    if (r.intersect(f.c.layer.clip).isEmpty()) return null;
    const pal = f.c.palette;
    defer f.c.palette = pal;
    f.c.palette.surface_raised = glassFill(pal, 0.64, 0.48);
    f.c.palette.border = rim(pal);
    var open = f.s.menu == key;
    const result = try w.dropdownWithIcons(f.c, key, r, values, current, &open, icons);
    if (open) f.s.menu = key else if (f.s.menu == key) {
        f.s.menu = null;
    }
    if (result.changed) {
        f.c.requestFrame();
        return result.index;
    }
    return null;
}
fn scrollbarThumbColor(pal: ui.theme.Palette, state: f32) w.Color {
    const spec: struct { r: u8, g: u8, b: u8, rest: f32, hover: f32, active: f32 } = if (pal.dark)
        .{ .r = 255, .g = 255, .b = 255, .rest = 0.18, .hover = 0.34, .active = 0.52 }
    else switch (pal.preset) {
        .spring_missive => .{ .r = 48, .g = 43, .b = 36, .rest = 0.20, .hover = 0.38, .active = 0.56 },
        .nebula => .{ .r = 34, .g = 28, .b = 66, .rest = 0.18, .hover = 0.36, .active = 0.54 },
        .graphite => .{ .r = 32, .g = 32, .b = 36, .rest = 0.22, .hover = 0.40, .active = 0.58 },
    };
    const a = if (state <= 0.5)
        std.math.lerp(spec.rest, spec.hover, state * 2.0)
    else
        std.math.lerp(spec.hover, spec.active, (state - 0.5) * 2.0);
    return ui.theme.rgba(spec.r, spec.g, spec.b, a);
}
/// The pane owns wheel routing and clipping for every child, including editors.
/// Store the measured height for the next input frame; tabs keep separate offsets.
pub const Pane = struct {
    f: *m.Frame,
    view: Rect,
    body: Rect,
    y: f32,
    start: f32,
    key: u64,
    scroll: *m.Scroll,
    old_clip: Rect,
    old_wheel: ?u64,
    group: ?struct { outer: Rect, first_item: usize } = null,
    pub fn begin(f: *m.Frame, view: Rect, width: f32, key: u64, scroll: *m.Scroll) !Pane {
        const c = f.c;
        const old_clip = c.layer.clip;
        const old_wheel = c.layer.wheel;
        const max_y = @max(0, scroll.height - view.h);
        const thumb_id = w.childId(key, 0);
        const track = @max(1, view.h - 8);
        const thumb = @min(track, @max(28, track * view.h / @max(1, scroll.height)));
        const travel = @max(1, track - thumb);
        for (c.events.items) |e| {
            if (e.target == key) switch (e.input) {
                .scroll => |v| scroll.offset += v.dy,
                .key => |k| switch (k.code) {
                    .down => scroll.offset += 40,
                    .up => scroll.offset -= 40,
                    .page_down => scroll.offset += view.h,
                    .page_up => scroll.offset -= view.h,
                    .home => scroll.offset = 0,
                    .end => scroll.offset = max_y,
                    else => {},
                },
                else => {},
            };
            if (e.target == thumb_id and max_y > 0) switch (e.input) {
                .down => |p| {
                    const relative = p.y - view.y - 4 - travel * scroll.offset / max_y;
                    scroll.grab = if (relative >= 0 and relative < thumb) relative else thumb / 2;
                    scroll.offset = (p.y - view.y - 4 - scroll.grab) / travel * max_y;
                },
                .move => |p| if (e.dragging) {
                    scroll.offset = (p.y - view.y - 4 - scroll.grab) / travel * max_y;
                },
                else => {},
            };
        }
        scroll.offset = std.math.clamp(scroll.offset, 0, max_y);
        try c.scene.pushClip(c.pixels(view), 0);
        c.layer.wheel = key;
        c.layer.clip = old_clip.intersect(view);
        errdefer {
            c.layer.wheel = old_wheel;
            c.layer.clip = old_clip;
            c.scene.popClip() catch unreachable;
        }
        try c.region(key, view, true, .default);
        const bw = @min(width, @max(0, view.w - 16));
        const body = rect(view.x + (view.w - bw) / 2, view.y, bw, view.h);
        return .{ .f = f, .view = view, .body = body, .key = key, .scroll = scroll, .start = view.y - scroll.offset, .y = view.y - scroll.offset, .old_wheel = old_wheel, .old_clip = old_clip };
    }
    pub fn restore(p: *Pane) void {
        p.f.c.layer.wheel = p.old_wheel;
        p.f.c.layer.clip = p.old_clip;
        p.f.c.scene.popClip() catch unreachable;
    }
    pub fn finish(p: *Pane) !void {
        const c = p.f.c;
        try p.endSection();
        p.scroll.height = p.y - p.start + 8;
        if (p.scroll.offset > @max(0, p.scroll.height - p.view.h)) c.requestFrame();
        if (p.scroll.height <= p.view.h) return;
        const track = p.view.h - 8;
        const h = @min(track, @max(28, track * p.view.h / p.scroll.height));
        const key = w.childId(p.key, 0);
        const y = p.view.y + 4 + (track - h) * p.scroll.offset / (p.scroll.height - p.view.h);
        try c.region(key, rect(p.view.right() - 10, p.view.y, 10, p.view.h), false, .grab);
        const target: f64 = if (c.pressed == key) 1.0 else if (c.hovered == key) 0.5 else 0.0;
        const t = try c.tweenFade(w.childId(key, 777), target, 0.15, .softEase);
        try c.box(rect(p.view.right() - 6, y, 4, h), 2, scrollbarThumbColor(c.palette, t));
    }
    pub fn row(p: *Pane, height: f32) Rect {
        return p.spacedRow(height, 8);
    }
    pub fn spacedRow(p: *Pane, height: f32, gap: f32) Rect {
        const r = rect(p.body.x, p.y, p.body.w, height);
        p.y += height + gap;
        return r;
    }
    pub fn section(p: *Pane, text: m.Str) !void {
        return p.sectionHeading(text, null);
    }
    pub fn sectionHeading(p: *Pane, text: m.Str, runtime: ?m.Str) !void {
        try p.heading(text, runtime);
        try p.beginSection();
    }
    pub fn heading(p: *Pane, text: m.Str, runtime: ?m.Str) !void {
        try p.endSection();
        const c = p.f.c;
        var r = p.spacedRow(17, 8).inset(.symmetric(4, 0));
        if (r.intersect(p.view).isEmpty()) return;
        if (runtime) |rid| {
            try c.runtimeBrand(rid, rect(r.x, r.y + 2, 18, 18), null);
            r = r.inset(.{ .left = 24 });
        }
        try c.labelWeight(r, text, 12, .semibold, c.palette.text_subtle, false);
    }
    pub fn beginSection(p: *Pane) !void {
        try p.endSection();
        p.group = .{ .outer = rect(p.body.x, p.y, p.body.w, 0), .first_item = p.f.c.scene.items.items.len };
        p.body = p.body.inset(.symmetric(16, 0));
        p.y += 6;
    }
    pub fn endSection(p: *Pane) !void {
        const g = p.group orelse return;
        const c = p.f.c;
        const card = rect(g.outer.x, g.outer.y, g.outer.w, p.y - g.outer.y + 4);
        if (!card.intersect(p.view).isEmpty()) {
            // The final row determines the height. Move the card's paint commands
            // behind its children without measuring twice or replaying input.
            const count = c.scene.items.items.len - g.first_item;
            try glassCard(c, card);
            const items = c.scene.items.items[g.first_item..];
            std.mem.rotate(@TypeOf(items[0]), items, count);
        }
        p.y = card.bottom() + 16;
        p.body.x = card.x;
        p.body.w = card.w;
        p.group = null;
    }
    pub fn note(p: *Pane, text: m.Str) !void {
        try p.f.c.label(p.row(26), text, 13, p.f.c.palette.text_muted, false);
    }
    /// A flat group already supplies the 16-DIP horizontal inset. Stack the control
    /// below both labels when reserving its natural width leaves too little text space.
    pub fn flatRow(p: *Pane, title: m.Str, desc: m.Str, width: f32, height: f32, divider: bool) !Rect {
        const c = p.f.c;
        const stacked = p.body.w < width + 140;
        const cw = @min(p.body.w, width);
        const tw = if (stacked) p.body.w else p.body.w - cw - 16;
        var lines = try c.text.layoutLines(c.temp(), desc, .{ .px = 12 * c.scale }, @max(1, tw * c.scale), .word, false);
        defer lines.deinit();
        const th = 19 + (if (desc.len > 0) 3 + lines.metrics.height / c.scale else 0);
        const h = if (stacked) th + 8 + height else @max(th, height);
        const row_rect = p.spacedRow(h + 22, 0);
        const y = row_rect.y + 11 + (if (stacked) 0 else (h - th) / 2);
        if (!row_rect.intersect(p.view).isEmpty()) {
            try c.labelWeight(rect(row_rect.x, y, tw, 19), title, 13.5, .medium, c.palette.text, false);
            if (desc.len > 0) try lines.emitGlyphs(c.scene, row_rect.x * c.scale, (y + 22) * c.scale, c.palette.text_muted);
            if (divider) try w.divider(c, rect(row_rect.x, row_rect.bottom() - 1 / c.scale, row_rect.w, 1 / c.scale), false);
        }
        return rect(row_rect.right() - cw, row_rect.y + 11 + (if (stacked) th + 8 else (h - height) / 2), cw, height);
    }
    pub fn field(p: *Pane, text: m.Str) !Rect {
        const stacked = p.body.w < 320;
        const r = p.row(if (stacked) 62 else 34);
        if (p.group) |g| {
            if (r.y > g.outer.y + 40 and !r.intersect(p.view).isEmpty())
                try w.divider(p.f.c, rect(r.x, r.y - 4, r.w, 1 / p.f.c.scale), false);
        }
        const label_width = @min(220, r.w * 0.42);
        const label = rect(r.x, r.y, if (stacked) r.w else label_width - 6, if (stacked) 25 else r.h);
        try p.f.c.label(label, text, 14, p.f.c.palette.text, false);
        const width = @min(216, if (stacked) r.w else r.w - label_width);
        return rect(r.right() - width, if (stacked) r.y + 28 else r.y, width, 34);
    }
    pub fn menu(p: *Pane, key: u64, text: m.Str, opts: []const m.Str, index: usize) !?usize {
        return choice(p.f, key, try p.field(text), opts, index);
    }
    pub fn segment(p: *Pane, key: u64, text: m.Str, opts: []const m.Str, index: usize) !?usize {
        return p.segmentAt(key, try p.field(text), opts, index);
    }
    pub fn segmentAt(p: *Pane, key: u64, r: Rect, opts: []const m.Str, index: usize) !?usize {
        if (r.intersect(p.view).isEmpty()) return null;
        const c = p.f.c;
        const pal = c.palette;
        defer c.palette = pal;
        c.palette.surface = glassFill(pal, 0.34, 0.30);
        c.palette.surface_raised = glassFill(pal, 0.82, 0.68);
        c.palette.border_subtle = rim(pal);
        const res = try w.segmentedControl(c, key, r, opts, index);
        return if (res.changed) res.index else null;
    }
    pub fn toggle(p: *Pane, key: u64, text: m.Str, value: bool) !?bool {
        return p.toggleAt(key, try p.field(text), value);
    }
    pub fn toggleAt(p: *Pane, key: u64, r: Rect, value: bool) !?bool {
        if (r.intersect(p.view).isEmpty()) return null;
        const res = try w.switchToggle(p.f.c, key, rect(r.right() - 44, r.y + (r.h - 24) / 2, 44, 24), value);
        return if (res.changed) res.checked else null;
    }
    pub fn percent(p: *Pane, key: u64, text: m.Str, value: i32) !?u8 {
        const r = try p.field(text);
        if (r.intersect(p.view).isEmpty()) return null;
        return p.percentControl(key, r, value);
    }
    pub fn percentControl(p: *Pane, key: u64, r: Rect, value: i32) !?u8 {
        const c = p.f.c;
        const raised = c.palette.surface_raised;
        defer c.palette.surface_raised = raised;
        c.palette.surface_raised = ui.theme.mix(c.palette.panel_opaque, c.palette.text_muted, 0.20);
        const bw = @min(44, r.w * 0.32);
        const res = try w.slider(c, key, r.inset(.{ .right = bw + 6 }), num(std.math.clamp(value, 0, 100)) / 100, .{ .show_value = false });
        const percent_value: u8 = @intFromFloat(@round(res.value * 100));
        const badge = rect(r.right() - bw, r.y + (r.h - 22) / 2, bw, 22);
        try c.border(badge, 11, c.palette.accent_surface, ui.theme.withAlpha(c.palette.accent, 0.22), 1 / c.scale);
        try numericLabel(c, badge, try p.f.fmt("{d}%", .{percent_value}), 12, c.palette.accent);
        return if (res.changed and percent_value != value) percent_value else null;
    }
    pub fn pair(p: *Pane, text: m.Str, value: m.Str) !void {
        try p.f.c.labelStyled(try p.field(text), value, .{ .px = 14, .color = p.f.c.palette.text_muted, .align_x = .right });
    }
    pub fn edit(p: *Pane, key: u64, label: m.Str, initial: m.Str, placeholder: m.Str) !*m.Editor {
        const e = try p.f.s.editor(key, initial, false);
        const r = try p.field(label);
        if (!r.intersect(p.view).isEmpty()) _ = try w.textInput(p.f.c, key, r, e, .{ .placeholder = placeholder });
        return e;
    }
};
