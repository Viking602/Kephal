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
    const fill = if (input.pressed) c.palette.surface_pressed else if (input.hovered) c.palette.sidebar_row_hover else @as(w.Color, @splat(0));
    const edge = if (input.focused and c.focus_visible) c.palette.focus else @as(w.Color, @splat(0));
    try c.border(r, 8.5, fill, edge, 1 / c.scale);
    return input;
}
const white = ui.theme.hex(0xffffff);

fn glassFill(pal: ui.theme.Palette, light: f32, dark: f32) w.Color {
    const base = if (pal.dark) (if (pal.surface[3] >= 0.78) pal.surface else ui.theme.mix(pal.panel_opaque, white, 0.06)) else if (pal.surface_raised[3] >= 0.78) pal.surface_raised else white;
    return ui.theme.withAlpha(base, ui.theme.glassTint(if (pal.dark) dark else light, pal.glass_level));
}
fn rim(pal: ui.theme.Palette) w.Color {
    return ui.theme.mix(pal.border_subtle, ui.theme.withAlpha(white, if (pal.dark) 0.24 else 0.78), 0.38);
}
pub fn hoverGlass(c: *w.UiContext, r: Rect, radius: f32) !void {
    try c.border(r, radius, ui.theme.withAlpha(white, if (c.palette.dark) 0.085 else 0.60), rim(c.palette), 1 / c.scale);
}
pub fn glassCard(c: *w.UiContext, card: Rect) !void {
    const pal = c.palette;
    var shadow = c.pixels(card);
    shadow[1] += 2 * c.scale;
    try c.scene.shadow(shadow, 12 * c.scale, ui.theme.withAlpha(ui.theme.hex(0x121c2a), if (pal.dark) 0.26 else 0.045), 4 * c.scale, c.pixels(card), false);
    try c.border(card, 12, glassFill(pal, 0.58, 0.46), rim(pal), 1 / c.scale);
    try ui.glass.paintGlassOpticalSheen(c, card, 12, ui.theme.withAlpha(white, if (pal.dark) 0.026 else 0.10), ui.theme.withAlpha(white, if (pal.dark) 0.10 else 0.34));
}
pub fn buttonWidth(c: *w.UiContext, label: m.Str, icon: ?w.IconId) !f32 {
    const size = try c.text.measure(label, .{ .px = 12 * c.scale, .weight = .medium }, 0);
    return @ceil(size.width / c.scale) + @as(f32, if (icon != null) 41 else 22);
}
/// Right-align a label-sized button within its slot, keeping its actual hit target compact.
pub fn settingsGlassButton(c: *w.UiContext, key: u64, area: Rect, label: m.Str, icon: ?w.IconId, enabled: bool) !bool {
    const width = @min(area.w, try buttonWidth(c, label, icon));
    const r = rect(area.right() - width, area.y + (area.h - 28) / 2, width, 28);
    if (r.intersect(c.layer.clip).isEmpty()) return false;
    const input = if (enabled) try c.control(key, r, true) else w.Interaction{};
    try c.border(r, 9, glassFill(c.palette, if (input.hovered) 0.84 else 0.64, if (input.hovered) 0.64 else 0.48), if (input.focused and c.focus_visible) c.palette.focus else rim(c.palette), 1 / c.scale);
    var body = r.inset(.symmetric(9, 0));
    if (icon) |image| {
        try c.icon(image, rect(body.x, r.y + 7, 14, 14), if (input.hovered) c.palette.accent else c.palette.icon_muted);
        body = body.inset(.{ .left = 19 });
    }
    try c.labelWeight(body, label, 12, .medium, if (enabled) c.palette.text else c.palette.text_subtle, true);
    return input.clicked;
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
        const thumb = @min(track, @max(26, track * view.h / @max(1, scroll.height)));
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
        const h = @min(track, @max(26, track * p.view.h / p.scroll.height));
        const key = w.childId(p.key, 0);
        const y = p.view.y + 4 + (track - h) * p.scroll.offset / (p.scroll.height - p.view.h);
        try c.region(key, rect(p.view.right() - 9, p.view.y, 9, p.view.h), false, .grab);
        try c.box(rect(p.view.right() - 5, y, 3, h), 2, if (c.hovered == key) c.palette.accent else c.palette.border_strong);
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
        const row_rect = p.spacedRow(h + 26, 0);
        const y = row_rect.y + 13 + (if (stacked) 0 else (h - th) / 2);
        if (!row_rect.intersect(p.view).isEmpty()) {
            try c.labelWeight(rect(row_rect.x, y, tw, 19), title, 13.5, .medium, c.palette.text, false);
            if (desc.len > 0) try lines.emitGlyphs(c.scene, row_rect.x * c.scale, (y + 22) * c.scale, c.palette.text_muted);
            if (divider) try w.divider(c, rect(row_rect.x, row_rect.bottom() - 1 / c.scale, row_rect.w, 1 / c.scale), false);
        }
        return rect(row_rect.right() - cw, row_rect.y + 13 + (if (stacked) th + 8 else (h - height) / 2), cw, height);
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
