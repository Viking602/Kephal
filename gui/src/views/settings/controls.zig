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
    const t = try c.tween(w.childId(key, 777), target, 0.15, .softEase);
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
    return glassCardRadius(c, card, 12);
}
pub fn glassCardRadius(c: *w.UiContext, card: Rect, radius: f32) !void {
    const pal = c.palette;
    var shadow = c.pixels(card);
    shadow[1] += 2 * c.scale;
    const sh_col = ui.glass.glassCardShadow(pal);
    try c.scene.shadow(shadow, radius * c.scale, sh_col, 5 * c.scale, c.pixels(card), false);
    try c.border(card, radius, glassFill(pal, 0.50, 0.44), rim(pal), 1 / c.scale);
    const level = std.math.clamp(pal.glass_level, 0, 1);
    if (level > 0.005) {
        const mult: f32 = if (level <= 0.60) level / 0.60 else 1.0 + 0.18 * (level - 0.60) / 0.40;
        const top_a: f32 = (if (pal.dark) @as(f32, 0.036) else 0.20) * mult;
        const spec_a: f32 = (if (pal.dark) @as(f32, 0.11) else 0.66) * mult;
        try ui.glass.paintGlassOpticalSheen(c, card, radius, ui.theme.withAlpha(white, top_a), ui.theme.withAlpha(white, spec_a));
    }
}
fn paintButtonContent(c: *w.UiContext, r: Rect, label: m.Str, icon: ?w.IconId, icon_ink: w.Color, label_ink: w.Color, loading: bool) !void {
    const body = r.inset(.symmetric(10, 0));
    const effective_icon: ?w.IconId = icon orelse (if (loading) w.IconId.loader_circle else null);
    if (effective_icon) |image| {
        const icon_side: f32 = 12.5;
        const gap: f32 = 5.5;
        const spin_icon: w.IconId = switch (image) {
            .refresh, .refresh_cw, .rotate_cw => image,
            else => .loader_circle,
        };
        if (label.len == 0) {
            const glyph = rect(r.x + (r.w - icon_side) / 2, r.y + (r.h - icon_side) / 2, icon_side, icon_side);
            if (loading) {
                const moving = !c.scheduler.reduce_motion and !c.paused();
                const angle: f32 = if (moving) @floatCast(@mod(c.now, 0.85) / 0.85 * (2 * std.math.pi)) else 0;
                try rotatedIcon(c, spin_icon, glyph, icon_ink, angle);
                if (moving) c.animateAmbient();
            } else try c.icon(image, glyph, icon_ink);
            return;
        }
        const avail_text = @max(0, body.w - icon_side - gap);
        const measured = try c.text.measure(label, .{ .px = 12 * c.scale, .weight = w.numericWeight(540) }, 0);
        const tw = @min(avail_text, measured.width / c.scale);
        const start_x = body.x + @max(0, (body.w - (icon_side + gap + tw)) / 2);
        const glyph = rect(start_x, r.y + (r.h - icon_side) / 2, icon_side, icon_side);
        if (loading) {
            const moving = !c.scheduler.reduce_motion and !c.paused();
            const angle: f32 = if (moving) @floatCast(@mod(c.now, 0.85) / 0.85 * (2 * std.math.pi)) else 0;
            try rotatedIcon(c, spin_icon, glyph, icon_ink, angle);
            if (moving) c.animateAmbient();
        } else try c.icon(image, glyph, icon_ink);
        try c.labelWeight(rect(start_x + icon_side + gap, body.y, @max(0, body.right() - (start_x + icon_side + gap)), body.h), label, 12, w.numericWeight(540), label_ink, false);
    } else if (label.len > 0) {
        try c.labelWeight(body, label, 12, w.numericWeight(540), label_ink, true);
    }
}
/// Solid primary SendGrad CTA button (e.g. "+ Add provider", "Update to vX.Y.Z", "Save & Apply").
pub fn accentButton(c: *w.UiContext, key: u64, r: Rect, label: m.Str, icon: ?w.IconId, enabled: bool) !bool {
    return accentButtonState(c, key, r, label, icon, enabled, false);
}
pub fn accentButtonState(c: *w.UiContext, key: u64, r: Rect, label: m.Str, icon: ?w.IconId, enabled: bool, loading: bool) !bool {
    if (r.isEmpty() or r.intersect(c.layer.clip).isEmpty()) return false;
    const clickable = enabled and !loading;
    const input = if (clickable) try c.control(key, r, true) else w.Interaction{};
    const pal = c.palette;
    const target: f64 = if (!clickable) 0.0 else if (input.pressed) -1.0 else if (input.hovered) 1.0 else 0.0;
    const t = try c.tween(w.childId(key, 777), target, 0.15, .softEase);
    const moving = loading and !c.scheduler.reduce_motion and !c.paused();
    const pulse: f32 = if (moving) @floatCast(0.5 + 0.5 * @sin(c.now * 4.2)) else 0;
    const alpha_mul: f32 = if (clickable or loading) 1.0 else 0.42;
    var c0 = pal.send_grad[0];
    var c1 = pal.send_grad[1];
    if (loading) {
        c0 = ui.theme.mix(c0, white, 0.05 + 0.09 * pulse);
        c1 = ui.theme.mix(c1, white, 0.05 + 0.09 * pulse);
    } else if (!clickable) {
        c0 = ui.theme.withAlpha(c0, alpha_mul);
        c1 = ui.theme.withAlpha(c1, alpha_mul);
    } else if (t < -0.005) {
        c0 = ui.theme.mix(c0, ui.theme.hex(0x000000), 0.10 * (-t));
        c1 = ui.theme.mix(c1, ui.theme.hex(0x000000), 0.10 * (-t));
    } else if (t > 0.005) {
        c0 = ui.theme.mix(c0, white, 0.08 * t);
        c1 = ui.theme.mix(c1, white, 0.08 * t);
    }
    const q = c.pixels(r);
    if (clickable or loading) {
        var sh = q;
        sh[1] += 2 * c.scale;
        try c.scene.shadow(sh, 8 * c.scale, ui.theme.withAlpha(pal.send_grad[0], 0.32), 7 * c.scale, q, false);
    }
    const dx = @sin(135.0 * std.math.pi / 180.0);
    const dy = -@cos(135.0 * std.math.pi / 180.0);
    const half = (@abs(q[2] * dx) + @abs(q[3] * dy)) / 2;
    const cx = q[0] + q[2] / 2;
    const cy = q[1] + q[3] / 2;
    try c.scene.gradient(q, 8 * c.scale, false, .{ cx - dx * half, cy - dy * half, cx + dx * half, cy + dy * half }, &.{
        .{ .at = 0, .color = c0 },
        .{ .at = 1, .color = c1 },
    });
    if (r.w > 4) try c.box(rect(r.x + 2, r.y + 0.5, r.w - 4, 1), 0.5, ui.theme.withAlpha(white, 0.24 * alpha_mul));
    if (input.focused and c.focus_visible) try c.border(r, 8, @splat(0), pal.focus, 1.5);
    const ink = ui.theme.withAlpha(white, alpha_mul);
    try paintButtonContent(c, r, label, icon, ink, ink, loading);
    return input.clicked;
}
pub fn buttonWidth(c: *w.UiContext, label: m.Str, icon: ?w.IconId) !f32 {
    const size = try c.text.measure(label, .{ .px = 12 * c.scale, .weight = w.numericWeight(540) }, 0);
    return @ceil(size.width / c.scale) + 24 + @as(f32, if (icon != null) 18 else 0);
}
/// Right-align a label-sized button within its slot, keeping its actual hit target compact.
pub fn settingsGlassButton(c: *w.UiContext, key: u64, area: Rect, label: m.Str, icon: ?w.IconId, enabled: bool) !bool {
    return settingsGlassButtonState(c, key, area, label, icon, enabled, false);
}
pub fn settingsGlassButtonState(c: *w.UiContext, key: u64, area: Rect, label: m.Str, icon: ?w.IconId, enabled: bool, loading: bool) !bool {
    const width = @min(area.w, try buttonWidth(c, label, icon orelse (if (loading) w.IconId.loader_circle else null)));
    const r = rect(area.right() - width, area.y + (area.h - 28) / 2, width, 28);
    return glassButtonState(c, key, r, label, icon, enabled, loading);
}
/// Sleek animated indeterminate shimmer track shown beneath active settings operations.
pub fn indeterminateBar(c: *w.UiContext, r: Rect, accent: w.Color) !void {
    if (r.isEmpty() or r.intersect(c.layer.clip).isEmpty()) return;
    const rad = @min(r.h * 0.5, 2.0);
    try c.box(r, rad, ui.theme.withAlpha(accent, 0.14));
    const moving = !c.scheduler.reduce_motion and !c.paused();
    const pill_w = @max(@min(r.w * 0.35, 110), @min(r.w, 36));
    const phase: f32 = if (moving) @floatCast(@mod(c.now, 1.25) / 1.25) else 0.35;
    const start_x = r.x - pill_w + (r.w + pill_w) * phase;
    const vis_x = @max(r.x, start_x);
    const vis_r = @min(r.right(), start_x + pill_w);
    if (vis_r > vis_x + 1) {
        try c.box(rect(vis_x, r.y, vis_r - vis_x, r.h), rad, ui.theme.withAlpha(accent, 0.85));
    }
    if (moving) c.animateAmbient();
}
/// Left-aligned compact glass button for action bars.
pub fn rotatedIcon(c: *w.UiContext, icon: w.IconId, r: Rect, ink: w.Color, angle: f32) !void {
    const first = c.scene.items.items.len;
    try c.icon(icon, r, ink);
    if (angle == 0 or c.scene.items.items.len == first) return;
    const x = (r.x + r.w / 2) * c.scale;
    const y = (r.y + r.h / 2) * c.scale;
    const cs = @cos(angle);
    const sn = @sin(angle);
    c.scene.transformLast(.{ cs, -sn, x - cs * x + sn * y }, .{ sn, cs, y - sn * x - cs * y });
}
pub fn glassButton(c: *w.UiContext, key: u64, r: Rect, label: m.Str, icon: ?w.IconId, enabled: bool) !bool {
    return glassButtonState(c, key, r, label, icon, enabled, false);
}
pub fn glassButtonState(c: *w.UiContext, key: u64, r: Rect, label: m.Str, icon: ?w.IconId, enabled: bool, loading: bool) !bool {
    if (r.isEmpty() or r.intersect(c.layer.clip).isEmpty()) return false;
    const clickable = enabled and !loading;
    const input = if (clickable) try c.control(key, r, true) else w.Interaction{};
    const pal = c.palette;
    const target: f64 = if (!clickable) 0.0 else if (input.pressed) 1.0 else if (input.hovered) 0.7 else 0.0;
    const t = try c.tween(w.childId(key, 777), target, 0.15, .softEase);
    const hov = @min(@as(f32, 1.0), t / 0.7);
    const prs = @max(@as(f32, 0.0), (t - 0.7) / 0.3);
    const rest_fill = glassFill(pal, 0.64, 0.48);
    const hov_fill = glassFill(pal, 0.84, 0.64);
    const moving = loading and !c.scheduler.reduce_motion and !c.paused();
    const pulse: f32 = if (moving) @floatCast(0.5 + 0.5 * @sin(c.now * 4.2)) else 0;
    const base_fill = if (loading)
        ui.theme.mix(rest_fill, pal.accent_surface, 0.35 + 0.25 * pulse)
    else if (!clickable)
        glassFill(pal, 0.44, 0.36)
    else
        ui.theme.mix(rest_fill, hov_fill, hov);
    const fill = if (prs > 0.005) ui.theme.mix(base_fill, pal.surface_pressed, 0.35 * prs) else base_fill;
    const edge = if (input.focused and c.focus_visible)
        pal.focus
    else if (loading)
        ui.theme.withAlpha(pal.accent, 0.34 + 0.22 * pulse)
    else if (!clickable)
        pal.border_subtle
    else
        ui.theme.mix(rim(pal), pal.border_strong, hov);
    try c.border(r, 8, fill, edge, 1 / c.scale);
    const icon_ink = if (loading) pal.accent else if (!clickable) pal.text_subtle else ui.theme.mix(pal.icon_muted, pal.accent, hov);
    const label_ink = if (clickable or loading) pal.text else pal.text_subtle;
    try paintButtonContent(c, r, label, icon, icon_ink, label_ink, loading);
    return input.clicked;
}
pub fn dangerGlassButton(c: *w.UiContext, key: u64, r: Rect, label: m.Str, icon: ?w.IconId, enabled: bool) !bool {
    if (r.isEmpty() or r.intersect(c.layer.clip).isEmpty()) return false;
    const input = if (enabled) try c.control(key, r, true) else w.Interaction{};
    const pal = c.palette;
    const target: f64 = if (!enabled) 0.0 else if (input.pressed) 1.0 else if (input.hovered) 0.7 else 0.0;
    const t = try c.tween(w.childId(key, 777), target, 0.15, .softEase);
    const fill = if (!enabled) glassFill(pal, 0.4, 0.3) else ui.theme.withAlpha(pal.danger, 0.08 + 0.12 * t);
    const edge = if (input.focused and c.focus_visible) pal.focus else ui.theme.withAlpha(pal.danger, if (enabled) 0.42 + 0.16 * t else 0.18);
    const ink = if (enabled) pal.danger else pal.text_subtle;
    try c.border(r, 8, fill, edge, 1 / c.scale);
    try paintButtonContent(c, r, label, icon, ink, ink, false);
    return input.clicked;
}
pub const DraftAction = enum { none, reset, save };
pub fn draftFooter(p: *Pane, key: u64, reset_key: u64, save_key: u64, reset_label: m.Str, saving: bool) !DraftAction {
    const c = p.f.c;
    const s = p.f.s;
    _ = p.spacedRow(53, 0);
    const foot = rect(p.body.x, p.view.bottom() - 53, p.body.w, 53);
    try c.region(key, foot, false, .default);
    try c.box(foot, 0, glassFill(c.palette, 0.72, 0.64));
    try c.box(rect(foot.x, foot.y, foot.w, 1), 0, c.palette.border_subtle);
    const save = if (saving) s.local("Saving…", "正在保存…") else s.local("Save & apply", "保存并应用");
    const sw = @min(foot.w * 0.44, try buttonWidth(c, save, .save));
    const rw = @min(foot.w * 0.32, try buttonWidth(c, reset_label, .rotate_ccw));
    const save_r = rect(foot.right() - sw, foot.y + 13, sw, 28);
    const reset_r = rect(save_r.x - 8 - rw, save_r.y, rw, 28);
    try c.box(rect(foot.x + 3, foot.y + 23.5, 7, 7), 3.5, c.palette.warning);
    try c.labelWeight(rect(foot.x + 17, foot.y + 13, reset_r.x - foot.x - 23, 28), if (saving) save else s.local("Unsaved changes", "有未保存的更改"), 12, w.numericWeight(540), if (saving) c.palette.text_muted else c.palette.warning, false);
    if (try glassButton(c, reset_key, reset_r, reset_label, .rotate_ccw, !saving)) return .reset;
    if (saving) {
        _ = try glassButtonState(c, save_key, save_r, save, .save, false, true);
    } else if (try accentButton(c, save_key, save_r, save, .save, true)) return .save;
    return .none;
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
    for (options, 0..) |item, i| if (m.equal(item, current) or (m.equal(item, "nebula-glass") and m.equal(current, "nebula"))) return i;
    return 0;
}
pub fn choiceSurface(c: *w.UiContext, r: Rect, input: w.Interaction, active: bool) !void {
    const pal = c.palette;
    const fill = if (active) ui.theme.mix(pal.panel_opaque, pal.accent_fill, if (pal.dark) 0.20 else 0.11) else if (input.hovered) ui.glass.glassHoverBg(pal) else glassFill(pal, 0.54, 0.46);
    const edge = if (input.focused and c.focus_visible) pal.focus else if (active) pal.accent else if (input.hovered) ui.glass.glassHoverBorder(pal) else rim(pal);
    try c.border(r, 9, fill, edge, if (active) 1.5 else 1 / c.scale);
}
const ModelMenu = struct {
    frame: *m.Frame,
    key: u64,
    selected: m.ModelChoice,
    allow_effort: bool,
    open: bool,
    result: ?m.ModelChoice = null,
    fn paint(c: *w.UiContext, r: Rect) !void {
        const menu: *ModelMenu = @ptrCast(@alignCast(c.user_data.?));
        const f = menu.frame;
        const s = f.s;
        const search = w.childId(menu.key, m.id("model.search"));
        const ed = try s.editor(search, "", false);
        if (c.layer.trap != c.layout.focus_trap) c.layer.initial_focus = search;
        const inner = r.inset(.all(10));
        const input = try w.textInput(c, search, rect(inner.x, inner.y, inner.w, 32), ed, .{ .placeholder = s.local("Search models or agents…", "搜索模型或智能体…"), .font = .{ .px = 13 } });
        if (input.changed) s.settings_model_scroll.offset = 0;
        var levels: []const m.Str = &.{};
        for (s.data.runtimes) |rt| {
            if (!m.equal(m.protocol.canonicalRuntimeId(m.fallback(rt.ID, rt.Name)), menu.selected.provider)) continue;
            for (rt.Models orelse &.{}) |model| if (m.equal(model.id, menu.selected.model)) {
                levels = model.efforts orelse &.{};
                break;
            };
        }
        const has_effort = menu.allow_effort and levels.len > 0;
        const list_r = inner.inset(.{ .top = 39, .bottom = if (has_effort) 57 else 0 });
        {
            var list = try Pane.begin(f, list_r, list_r.w, w.childId(menu.key, m.id("model.results")), &s.settings_model_scroll);
            defer list.restore();
            const query = std.mem.trim(u8, ed.text(), " \t");
            var idx: usize = 0;
            var shown: usize = 0;
            for (s.data.runtimes) |rt| {
                const runtime = m.protocol.canonicalRuntimeId(m.fallback(rt.ID, rt.Name));
                if (runtime.len == 0) continue;
                var group = false;
                for (rt.Models orelse &.{}) |model| {
                    idx += 1;
                    const name = m.fallback(model.name, model.id);
                    if (query.len > 0 and std.ascii.findIgnoreCase(name, query) == null and std.ascii.findIgnoreCase(model.id, query) == null and std.ascii.findIgnoreCase(runtime, query) == null and std.ascii.findIgnoreCase(rt.Name, query) == null) continue;
                    if (!group) {
                        const head = list.spacedRow(22, 2);
                        if (!head.intersect(list_r).isEmpty()) {
                            try c.runtimeBrand(runtime, rect(head.x + 4, head.y + 4, 14, 14), null);
                            try c.labelWeight(head.inset(.{ .left = 24 }), m.fallback(rt.Name, runtime), 11, .medium, c.palette.text_muted, false);
                        }
                        group = true;
                    }
                    shown += 1;
                    const row = list.spacedRow(34, 0);
                    if (row.intersect(list_r).isEmpty()) continue;
                    const row_id = w.childId(menu.key, idx);
                    const hit = try c.control(row_id, row.inset(.{ .right = 27 }), true);
                    const favorite_r = rect(row.right() - 26, row.y + 5, 24, 24);
                    const star = try c.control(w.childId(row_id, m.id("favorite")), favorite_r, true);
                    const favorite = for (s.data.favorites) |item| {
                        if (m.equal(item.model, model.id) and m.equal(item.provider, runtime)) break true;
                    } else false;
                    const active = m.equal(menu.selected.model, model.id) and m.equal(menu.selected.provider, runtime);
                    if (active or hit.hovered) try ui.glass.paintGlassRowHighlight(c, row, 7, if (active) 1 else 0, 1);
                    try c.modelBrand(runtime, model.id, rect(row.x + 8, row.y + 9, 16, 16), null);
                    try c.labelWeight(row.inset(.{ .left = 31, .right = 48 }), name, 13, w.numericWeight(540), c.palette.text, false);
                    if (active) try c.icon(.check, rect(row.right() - 46, row.y + 10, 14, 14), c.palette.accent);
                    if (star.hovered) try c.box(favorite_r, 6, ui.glass.glassHoverBg(c.palette));
                    if (favorite or star.hovered or hit.hovered or star.focused) try c.icon(.star, favorite_r.inset(.all(5)), if (favorite) c.palette.accent else c.palette.icon_muted);
                    if (star.clicked) try f.emit(.{ .toggle_favorite_model = .{ .provider = runtime, .model = model.id } });
                    if (hit.clicked or (input.submitted and shown == 1)) {
                        menu.result = .{ .provider = runtime, .model = model.id, .effort = if (active) menu.selected.effort else model.default_effort };
                        menu.open = false;
                    }
                }
            }
            if (shown == 0) try list.note(s.local("No matching models", "没有匹配的模型"));
            try list.finish();
        }
        if (has_effort) {
            const result = try ui.effort_slider.flowCapsuleSlider(c, w.childId(menu.key, m.id("model.effort")), rect(inner.x, list_r.bottom() + 6, inner.w, 48), .{ .levels = levels, .current_index = selected(levels, menu.selected.effort), .runtime = menu.selected.provider, .compact = true });
            if (result.changed) {
                menu.result = menu.selected;
                menu.result.?.effort = levels[result.index];
            }
        }
    }
};
pub fn modelPicker(p: *Pane, key: u64, anchor: Rect, value: m.ModelChoice, empty: m.Str, allow_effort: bool) !?m.ModelChoice {
    const c = p.f.c;
    const s = p.f.s;
    if (anchor.intersect(p.view).isEmpty()) return null;
    var display = m.fallback(value.model, empty);
    var count: usize = 0;
    for (s.data.runtimes) |rt| {
        const rid = m.protocol.canonicalRuntimeId(m.fallback(rt.ID, rt.Name));
        const models = rt.Models orelse &.{};
        if (models.len > 0) count += 1 + models.len;
        if (m.equal(rid, value.provider)) for (models) |model| if (m.equal(model.id, value.model)) {
            display = m.fallback(model.name, model.id);
            break;
        };
    }
    const hit = try c.control(key, anchor, true);
    try c.border(anchor, anchor.h / 2, ui.glass.glassControlBg(c.palette, hit.hovered), if (hit.hovered) c.palette.border_strong else rim(c.palette), 1);
    if (value.provider.len > 0) try c.runtimeBrand(value.provider, rect(anchor.x + 9, anchor.y + (anchor.h - 14) / 2, 14, 14), null) else try c.icon(.sparkles, rect(anchor.x + 9, anchor.y + (anchor.h - 14) / 2, 14, 14), c.palette.icon_muted);
    const caption = if (allow_effort and value.effort.len > 0) try p.f.fmt("{s} · {s}", .{ display, @import("thinking_level.zig").label(s, value.effort) }) else display;
    try c.labelWeight(anchor.inset(.{ .left = 28, .right = 22 }), caption, 12, w.numericWeight(540), c.palette.text, false);
    try c.icon(.chevron_down, rect(anchor.right() - 18, anchor.y + (anchor.h - 12) / 2, 12, 12), c.palette.text_subtle);
    if (hit.clicked) {
        s.menu = if (s.menu == key) null else key;
        s.settings_model_scroll = .{};
        try (try s.editor(w.childId(key, m.id("model.search")), "", false)).setText("");
        c.requestFrame();
    }
    const popup = w.childId(key, m.id("model.picker"));
    if (s.menu != key and !w.popoverMounted(c, popup)) return null;
    var menu = ModelMenu{ .frame = p.f, .key = key, .selected = value, .allow_effort = allow_effort, .open = s.menu == key };
    const old = c.user_data;
    c.user_data = &menu;
    defer c.user_data = old;
    _ = try w.popover(c, popup, anchor, .{ .w = 340, .h = @min(420, 86 + num(count) * 32 + @as(f32, if (allow_effort) 57 else 0)), .align_end = true }, &menu.open, ModelMenu.paint);
    if (!menu.open and s.menu == key) s.menu = null;
    return menu.result;
}
pub fn pickerReset(c: *w.UiContext, key: u64, r: Rect, label: m.Str) !bool {
    const hit = try c.control(key, r, true);
    try c.border(r, 13, if (hit.hovered) ui.glass.glassHoverBg(c.palette) else ui.glass.glassControlBg(c.palette, false), if (hit.hovered) ui.glass.glassHoverBorder(c.palette) else rim(c.palette), 1);
    try c.icon(.rotate_ccw, rect(r.x + 8, r.y + (r.h - 11) / 2, 11, 11), c.palette.icon_muted);
    try c.labelWeight(r.inset(.{ .left = 20, .right = 5 }), label, 11, w.numericWeight(520), c.palette.text_muted, true);
    return hit.clicked;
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
        .velvet_eclipse => .{ .r = 62, .g = 37, .b = 64, .rest = 0.20, .hover = 0.38, .active = 0.56 },
        .glacier_violet => .{ .r = 42, .g = 60, .b = 98, .rest = 0.19, .hover = 0.37, .active = 0.55 },
        .wonder_horizon => .{ .r = 68, .g = 44, .b = 72, .rest = 0.19, .hover = 0.37, .active = 0.55 },
        .aurora_slate => .{ .r = 28, .g = 56, .b = 74, .rest = 0.19, .hover = 0.37, .active = 0.55 },
    };
    const a = if (state <= 0.5)
        std.math.lerp(spec.rest, spec.hover, state * 2.0)
    else
        std.math.lerp(spec.hover, spec.active, (state - 0.5) * 2.0);
    return ui.theme.rgba(spec.r, spec.g, spec.b, a);
}
/// The pane owns wheel routing and clipping for every child, including editors.
/// Store the measured height for the next input frame; tabs keep separate offsets.
pub const PageSlide = struct {
    first: usize,
    clips: usize,
    delta: f32,
    pub fn begin(c: *w.UiContext, key: u64, selection: usize, distance: f32, duration: f64) !PageSlide {
        const mem = try c.memory(key);
        if (!mem.flag) {
            mem.flag = true;
            mem.index = selection;
            mem.tween = .init(1, 1, 0, .easeOutCubic);
        } else if (mem.index != selection) {
            mem.scalar = if (selection > mem.index) 1 else -1;
            mem.index = selection;
            mem.tween = .init(0, 1, duration, .easeOutCubic);
        }
        const tw = &mem.tween.?;
        if (c.scheduler.reduce_motion or c.instant_transition) tw.snap() else if (!c.paused() and tw.step(c.dt)) c.animate();
        return .{ .first = c.scene.items.items.len, .clips = c.scene.clips.items.len, .delta = (1 - @as(f32, @floatCast(tw.value))) * mem.scalar * distance * c.scale };
    }
    pub fn finish(slide: PageSlide, c: *w.UiContext) void {
        if (slide.delta != 0) c.scene.applyPoseAndOpacity(slide.first, slide.clips, slide.delta, 0, 1, 1, 0, 0, 1);
    }
};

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
        const t = try c.tween(w.childId(key, 777), target, 0.15, .softEase);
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
        try c.labelWeight(r, text, 12, .medium, c.palette.text_subtle, false);
    }
    pub fn beginSection(p: *Pane) !void {
        try p.endSection();
        p.group = .{ .outer = rect(p.body.x, p.y, p.body.w, 0), .first_item = p.f.c.scene.items.items.len };
        p.body = p.body.inset(.symmetric(16, 0));
    }
    pub fn endSection(p: *Pane) !void {
        const g = p.group orelse return;
        const c = p.f.c;
        const card = rect(g.outer.x, g.outer.y, g.outer.w, p.y - g.outer.y);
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
    pub fn pad(p: *Pane, amount: f32) void {
        p.y += amount;
    }
    pub fn actionRow(p: *Pane, height: f32) Rect {
        p.y += 10;
        const r = rect(p.body.x, p.y, p.body.w, height);
        p.y += height + 12;
        return r;
    }
    pub fn cardDivider(p: *Pane) !void {
        if (p.group == null) return;
        const r = rect(p.body.x - 16, p.y, p.body.w + 32, 1);
        if (!r.intersect(p.view).isEmpty()) try p.f.c.box(r, 0, p.f.c.palette.border_subtle);
        p.y += 1;
    }
    pub fn note(p: *Pane, text: m.Str) !void {
        if (p.group != null) {
            p.y += 12;
            const r = p.spacedRow(20, 12);
            if (!r.intersect(p.view).isEmpty()) try p.f.c.label(r, text, 12, p.f.c.palette.text_muted, false);
        } else {
            try p.f.c.label(p.row(26), text, 12, p.f.c.palette.text_muted, false);
        }
    }
    /// A flat group already supplies the 16-DIP horizontal inset. Stack the control
    /// below both labels when reserving its natural width leaves too little text space.
    pub fn flatRow(p: *Pane, title: m.Str, desc: m.Str, width: f32, height: f32, divider: bool) !Rect {
        const c = p.f.c;
        const stacked = p.body.w < width + 140;
        const cw = @min(p.body.w, width);
        const tw = if (stacked) p.body.w else p.body.w - cw - 18;
        var lines = try c.text.layoutLines(c.temp(), desc, .{ .px = 12 * c.scale }, @max(1, tw * c.scale), .word, false);
        defer lines.deinit();
        lines.line_height = 12 * 1.45 * c.scale;
        const th = 19 + (if (desc.len > 0) 3 + num(lines.metrics.line_count) * 12 * 1.45 else 0);
        const h = if (stacked) th + 8 + height else @max(th, height);
        const pad_y = 13;
        const row_rect = p.spacedRow(h + 2 * pad_y, 0);
        const y = row_rect.y + pad_y + (if (stacked) 0 else (h - th) / 2);
        if (!row_rect.intersect(p.view).isEmpty()) {
            try c.labelWeight(rect(row_rect.x, y, tw, 19), title, 13.5, w.numericWeight(560), c.palette.text, false);
            if (desc.len > 0) try lines.emitGlyphs(c.scene, row_rect.x * c.scale, (y + 22) * c.scale, c.palette.text_muted);
            if (divider) try c.box(rect(row_rect.x - 16, row_rect.bottom() - 1, row_rect.w + 32, 1), 0, c.palette.border_subtle);
        }
        return rect(row_rect.right() - cw, row_rect.y + pad_y + (if (stacked) th + 8 else (h - height) / 2), cw, height);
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
        try p.f.c.labelWeight(label, text, 13, .medium, p.f.c.palette.text, false);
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
        const res = try w.switchToggle(p.f.c, key, rect(r.right() - 32, r.y + (r.h - 18) / 2, 32, 18), value);
        return if (res.changed) res.checked else null;
    }
    pub fn percent(p: *Pane, key: u64, text: m.Str, value: i32) !?u8 {
        const r = try p.field(text);
        if (r.intersect(p.view).isEmpty()) return null;
        return p.percentControl(key, r, value);
    }
    pub fn percentControl(p: *Pane, key: u64, r: Rect, value: i32) !?u8 {
        const c = p.f.c;
        const bw = @min(44, r.w * 0.30);
        const res = try w.slider(c, key, r.inset(.{ .right = bw + 6 }), num(std.math.clamp(value, 0, 100)) / 100, .{ .show_value = false });
        const percent_value: u8 = @intFromFloat(@round(res.value * 100));
        const pct_r = rect(r.right() - bw, r.y, bw, r.h);
        const txt = try p.f.fmt("{d}%", .{percent_value});
        var lines = try c.text.layoutLines(c.temp(), txt, .{ .px = 12 * c.scale, .weight = .semibold, .tnum = true }, 0, .none, true);
        defer lines.deinit();
        const tx = pct_r.right() * c.scale - lines.metrics.width;
        const ty = pct_r.y * c.scale + (pct_r.h * c.scale - lines.metrics.height) / 2;
        try lines.emitGlyphs(c.scene, tx, ty, c.palette.text_muted);
        return if (res.changed and percent_value != value) percent_value else null;
    }
    pub fn pair(p: *Pane, text: m.Str, value: m.Str) !void {
        try p.f.c.labelStyled(try p.field(text), value, .{ .px = 12.5, .color = p.f.c.palette.text_muted, .align_x = .right });
    }
    pub fn edit(p: *Pane, key: u64, label: m.Str, initial: m.Str, placeholder: m.Str) !*m.Editor {
        const e = try p.f.s.editor(key, initial, false);
        const r = try p.field(label);
        if (!r.intersect(p.view).isEmpty()) _ = try w.textInput(p.f.c, key, r, e, .{ .placeholder = placeholder, .font = .{ .px = 12.5 } });
        return e;
    }
};
