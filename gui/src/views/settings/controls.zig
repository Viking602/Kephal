const std = @import("std");
const ui = @import("ui");
const w = ui.widgets;
const m = @import("mod.zig");
const Rect = w.Rect;
const rect = w.rect;
pub const num = ui.scene.number;

pub fn numericLabel(c: *w.UiContext, r: Rect, value: m.Str, px: f32, color: w.Color) !void {
    const q = c.pixels(r);
    var line_ref = try c.text.layoutLinesReadOnly(c.temp(), value, .{ .px = px * c.scale, .weight = .semibold, .tnum = true }, q[2], .none, true);
    defer line_ref.deinit();
    const line = line_ref.get().*;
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
/// Quiet shell chrome: strictly transparent at rest (zero box/border/shadow) and
/// smoothly reveals frosted Liquid Glass on hover, press, or keyboard focus.
pub fn shellButton(c: *w.UiContext, key: u64, r: Rect) !w.Interaction {
    const input = try c.control(key, r, true);
    const press = try w.ButtonPress.begin(c, key, input);
    defer press.apply(c, r);
    press.trackPointer(c, r);
    try ui.glass.paintHoverLiquidButton(
        c,
        r,
        w.ControlMetrics.radius(r.h),
        .subtle,
        input.hovered,
        input.pressed,
        input.focused,
        false,
        false,
        press.hover,
        press.lean(c, r),
        std.math.clamp(press.amount, 0, 1),
        press.light,
    );
    return input;
}
/// Quiet shell chrome action button (e.g. Settings footer Back / theme toggle, top-right Close):
/// borderless & transparent at rest, smoothly revealing frosted Liquid Glass on hover/press/focus.
pub fn shellActionButton(
    c: *w.UiContext,
    key: u64,
    r: Rect,
    label: m.Str,
    leading: ?w.IconId,
    trailing: ?w.IconId,
    label_px: f32,
    icon_side: f32,
) !w.Interaction {
    const input = try c.control(key, r, true);
    const press = try w.ButtonPress.begin(c, key, input);
    defer press.apply(c, r);
    press.trackPointer(c, r);
    const pal = c.palette;
    try ui.glass.paintHoverLiquidButton(
        c,
        r,
        w.ControlMetrics.radius(r.h),
        .subtle,
        input.hovered,
        input.pressed,
        input.focused,
        false,
        false,
        press.hover,
        press.lean(c, r),
        std.math.clamp(press.amount, 0, 1),
        press.light,
    );
    const icon_ink = if (input.hovered or input.pressed) pal.text else pal.icon_muted;
    const label_ink = if (input.hovered or input.pressed) pal.text else pal.text_muted;
    const pad_x: f32 = if (r.h >= 30) 12 else 10;
    const inner = r.inset(.symmetric(@min(pad_x, r.w * 0.25), 0));
    const gap: f32 = 5.5;
    if (label.len == 0) {
        if (leading) |ic| {
            try c.icon(ic, centered(r, icon_side, icon_side), icon_ink);
        } else if (trailing) |ic| {
            try c.icon(ic, centered(r, icon_side, icon_side), icon_ink);
        }
        return input;
    }
    const lead_w: f32 = if (leading != null) icon_side + gap else 0;
    const trail_w: f32 = if (trailing != null) gap + icon_side else 0;
    const avail_tw = @max(0, inner.w - lead_w - trail_w);
    const measured = try c.text.measure(label, .{ .px = label_px * c.scale, .weight = .medium }, 0);
    const tw = @min(avail_tw, measured.width / c.scale);
    const content_w = lead_w + tw + trail_w;
    const start_x = inner.x + @max(0, (inner.w - content_w) * 0.5);
    if (leading) |ic| {
        try c.icon(ic, rect(start_x, r.y + (r.h - icon_side) / 2, icon_side, icon_side), icon_ink);
    }
    try c.labelWeight(rect(start_x + lead_w, inner.y, @min(avail_tw, tw + 1), inner.h), label, label_px, .medium, label_ink, false);
    if (trailing) |ic| {
        try c.icon(ic, rect(start_x + lead_w + tw + gap, r.y + (r.h - icon_side) / 2, icon_side, icon_side), icon_ink);
    }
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
pub fn rim(pal: ui.theme.Palette) w.Color {
    if (pal.glass_level <= 0.005) return pal.border;
    if (pal.dark) return ui.theme.mix(pal.border, ui.theme.withAlpha(white, 0.24), 0.34);
    // Keep light-mode card outer separation hairlines crisp against the light sheet
    // (the 1px inset inner border in `glassCardRadius` provides the pure white specular rim).
    return pal.border;
}
pub fn hoverGlassAlpha(c: *w.UiContext, r: Rect, radius: f32, opacity: f32) !void {
    const op = std.math.clamp(opacity, 0, 1);
    if (op <= 0.005) return;
    const pal = c.palette;
    const solid = pal.glass_level <= 0.005 or ui.theme.system_high_contrast;
    const fill = if (solid)
        ui.theme.withAlpha(pal.surface_hover, pal.surface_hover[3] * op)
    else
        ui.theme.withAlpha(white, (if (pal.dark) @as(f32, 0.085) else 0.60) * op);
    const edge_base = if (solid)
        pal.border_subtle
    else if (pal.dark)
        ui.theme.withAlpha(white, 0.16)
    else
        ui.theme.mix(pal.border, white, 0.56);
    const edge = ui.theme.withAlpha(edge_base, edge_base[3] * op);
    try c.border(r, radius, fill, edge, 1 / c.scale);
    if (!solid and r.w > 12 and r.h > 12) {
        const top_a: f32 = (if (pal.dark) @as(f32, 0.055) else 0.30) * op;
        const spec_a: f32 = (if (pal.dark) @as(f32, 0.14) else 0.68) * op;
        try ui.glass.paintGlassOpticalSheen(c, r, radius, ui.theme.withAlpha(white, top_a), ui.theme.withAlpha(white, spec_a));
    }
}
pub fn hoverGlass(c: *w.UiContext, r: Rect, radius: f32) !void {
    return hoverGlassAlpha(c, r, radius, 1);
}
/// Smooth 130ms Liquid Glass specular hover bloom (snaps cleanly under ReduceMotion).
pub fn hoverGlassTween(c: *w.UiContext, key: u64, r: Rect, radius: f32, hovered: bool) !f32 {
    const t = try c.tweenInteractive(key, if (hovered) 1.0 else 0.0, 0.13, .disclosureOpen);
    if (t > 0.005) try hoverGlassAlpha(c, r, radius, t);
    return t;
}
pub fn glassCard(c: *w.UiContext, card: Rect) !void {
    return glassCardRadius(c, card, 12);
}
pub fn glassCardRadius(c: *w.UiContext, card: Rect, radius: f32) !void {
    const pal = c.palette;
    var shadow = c.pixels(card);
    shadow[1] += 2.5 * c.scale;
    const sh_col = ui.glass.glassCardShadow(pal);
    try c.scene.shadow(shadow, radius * c.scale, sh_col, 6 * c.scale, c.pixels(card), false);
    try c.border(card, radius, glassFill(pal, 0.46, 0.38), rim(pal), 1 / c.scale);
    const level = std.math.clamp(pal.glass_level, 0, 1);
    if (level > 0.005) {
        const mult: f32 = if (level <= 0.60) level / 0.60 else 1.0 + 0.18 * (level - 0.60) / 0.40;
        // Molded diagonal studio Fresnel cushion rim matching outer Liquid Glass sheet (0 blur passes).
        if (card.w > 20 and card.h > 20) {
            const inner = card.inset(.all(0.8));
            const iq = c.pixels(inner);
            const irad = @max(1, radius - 0.8) * c.scale;
            const key = ui.theme.withAlpha(white, @min(0.96, (if (pal.dark) @as(f32, 0.24) else 0.78) * mult));
            const bounce = ui.theme.withAlpha(white, @min(0.82, (if (pal.dark) @as(f32, 0.14) else 0.52) * mult));
            const soft = ui.theme.withAlpha(white, @min(0.52, (if (pal.dark) @as(f32, 0.075) else 0.30) * mult));
            const contour = ui.theme.withAlpha(white, @min(0.32, (if (pal.dark) @as(f32, 0.035) else 0.14) * mult));
            try c.scene.conicBorder(iq, irad, @max(1, c.scale * 1.05), -2.25, &.{
                .{ .at = 0, .color = key },      .{ .at = 0.16, .color = soft }, .{ .at = 0.28, .color = contour }, .{ .at = 0.40, .color = soft },
                .{ .at = 0.5, .color = bounce }, .{ .at = 0.66, .color = soft }, .{ .at = 0.78, .color = contour }, .{ .at = 0.90, .color = soft },
                .{ .at = 1, .color = key },
            });
        }
        const top_a: f32 = (if (pal.dark) @as(f32, 0.052) else 0.28) * mult * (1.0 - ui.theme.glassClearMix(level));
        const spec_a: f32 = (if (pal.dark) @as(f32, 0.16) else 0.80) * mult;
        try ui.glass.paintGlassOpticalSheen(c, card, radius, ui.theme.withAlpha(white, top_a), ui.theme.withAlpha(white, spec_a));
    }
}
/// Small loading indicators run on the subtle clock, independently of
/// streaming content behind the sheet.
pub fn loadingIcon(c: *w.UiContext, icon: w.IconId, r: Rect, ink: w.Color) !void {
    if (r.intersect(c.layer.clip).isEmpty()) return;
    const moving = !c.scheduler.reduce_motion and !c.paused();
    const angle: f32 = if (moving) @floatCast(@mod(c.now, 0.85) / 0.85 * (2 * std.math.pi)) else 0;
    try rotatedIcon(c, icon, r, ink, angle);
    if (moving) c.animateSubtle();
}

fn paintButtonContent(c: *w.UiContext, r: Rect, label: m.Str, icon: ?w.IconId, icon_ink: w.Color, label_ink: w.Color, loading: bool) !void {
    const body = r.inset(.symmetric(@min(12, r.w * 0.25), 0));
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
            if (loading) try loadingIcon(c, spin_icon, glyph, icon_ink) else try c.icon(image, glyph, icon_ink);
            return;
        }
        const avail_text = @max(0, body.w - icon_side - gap);
        const measured = try c.text.measure(label, .{ .px = 12 * c.scale, .weight = w.numericWeight(580) }, 0);
        const tw = @min(avail_text, measured.width / c.scale);
        const start_x = body.x + @max(0, (body.w - (icon_side + gap + tw)) / 2);
        const glyph = rect(start_x, r.y + (r.h - icon_side) / 2, icon_side, icon_side);
        if (loading) try loadingIcon(c, spin_icon, glyph, icon_ink) else try c.icon(image, glyph, icon_ink);
        try c.labelWeight(rect(start_x + icon_side + gap, body.y, @max(0, body.right() - (start_x + icon_side + gap)), body.h), label, 12, w.numericWeight(580), label_ink, false);
    } else if (label.len > 0) {
        try c.labelWeight(body, label, 12, w.numericWeight(580), label_ink, true);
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
    const press = try w.ButtonPress.begin(c, key, input);
    defer press.apply(c, r);
    if (clickable) press.trackPointer(c, r);
    const radius = w.ControlMetrics.radius(r.h);
    const moving = loading and !c.scheduler.reduce_motion and !c.paused();
    const pulse: f32 = if (moving) @floatCast(0.5 + 0.5 * @sin(c.now * 4.2)) else 0;
    const alpha_mul: f32 = if (clickable or loading) 1.0 else 0.42;
    try ui.glass.paintLiquidButtonEx(
        c,
        r,
        radius,
        .accent,
        clickable and input.hovered,
        clickable and input.pressed,
        input.focused,
        !clickable and !loading,
        press.hover,
        press.lean(c, r),
        std.math.clamp(press.amount, 0, 1),
        press.light,
    );
    if (loading) {
        try c.box(r, radius, ui.theme.withAlpha(white, 0.06 + 0.08 * pulse));
    }
    const ink = ui.theme.withAlpha(white, alpha_mul);
    try paintButtonContent(c, r, label, icon, ink, ink, loading);
    return input.clicked;
}
pub fn buttonWidth(c: *w.UiContext, label: m.Str, icon: ?w.IconId) !f32 {
    const size = try c.text.measure(label, .{ .px = 12 * c.scale, .weight = w.numericWeight(580) }, 0);
    return @ceil(size.width / c.scale) + 24 + @as(f32, if (icon != null) 18 else 0);
}
/// Right-align a label-sized button within its slot, keeping its actual hit target compact.
pub fn settingsGlassButton(c: *w.UiContext, key: u64, area: Rect, label: m.Str, icon: ?w.IconId, enabled: bool) !bool {
    return settingsGlassButtonState(c, key, area, label, icon, enabled, false);
}
pub fn settingsGlassButtonState(c: *w.UiContext, key: u64, area: Rect, label: m.Str, icon: ?w.IconId, enabled: bool, loading: bool) !bool {
    const width = @min(area.w, try buttonWidth(c, label, icon orelse (if (loading) w.IconId.loader_circle else null)));
    const h = @min(area.h, w.ControlMetrics.regular);
    const r = rect(area.right() - width, area.y + (area.h - h) / 2, width, h);
    return glassButtonState(c, key, r, label, icon, enabled, loading);
}
/// Sleek Liquid Glass luminous shimmer track shown beneath active settings operations.
pub fn indeterminateBar(c: *w.UiContext, r: Rect, accent: w.Color) !void {
    if (r.isEmpty() or r.intersect(c.layer.clip).isEmpty()) return;
    const rad = @min(r.h * 0.5, 2.5);
    const pal = c.palette;
    const track_bg = if (pal.dark) ui.theme.withAlpha(white, 0.08) else ui.theme.withAlpha(accent, 0.12);
    const track_rim = if (pal.dark) ui.theme.withAlpha(white, 0.10) else ui.theme.withAlpha(accent, 0.18);
    try c.border(r, rad, track_bg, track_rim, 1 / c.scale);
    const moving = !c.scheduler.reduce_motion and !c.paused();
    const pill_w = @max(@min(r.w * 0.42, 136), @min(r.w, 42));
    const raw_phase: f32 = if (moving) @floatCast(@mod(c.now, 1.35) / 1.35) else 0.5;
    // Ease-in-out sweep velocity so the glass pulse accelerates across the middle and breathes at edges.
    const phase: f32 = if (moving) (0.5 - 0.5 * @cos(raw_phase * std.math.pi)) else 0.5;
    const start_x = r.x - pill_w * 0.85 + (r.w + pill_w * 0.70) * phase;
    const beam = rect(start_x, r.y, pill_w, r.h);
    const q = c.pixels(beam);
    const core = ui.theme.mix(accent, white, if (pal.dark) 0.42 else 0.28);
    try c.scene.pushClip(c.pixels(r), rad * c.scale);
    defer c.scene.popClip() catch unreachable;
    try c.scene.linearOklab(q, rad * c.scale, .{ q[0], q[1], q[0] + q[2], q[1] }, &.{
        .{ .at = 0.0, .color = ui.theme.withAlpha(accent, 0.0) },
        .{ .at = 0.25, .color = ui.theme.withAlpha(accent, 0.72) },
        .{ .at = 0.50, .color = ui.theme.withAlpha(core, 0.96) },
        .{ .at = 0.75, .color = ui.theme.withAlpha(accent, 0.72) },
        .{ .at = 1.0, .color = ui.theme.withAlpha(accent, 0.0) },
    });
    if (moving) c.animateSubtle();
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
    const press = try w.ButtonPress.begin(c, key, input);
    defer press.apply(c, r);
    if (clickable) press.trackPointer(c, r);
    const radius = w.ControlMetrics.radius(r.h);
    const pal = c.palette;
    const moving = loading and !c.scheduler.reduce_motion and !c.paused();
    const pulse: f32 = if (moving) @floatCast(0.5 + 0.5 * @sin(c.now * 4.2)) else 0;
    try ui.glass.paintLiquidButtonEx(
        c,
        r,
        radius,
        .glass,
        clickable and input.hovered,
        clickable and input.pressed,
        input.focused,
        !clickable and !loading,
        press.hover,
        press.lean(c, r),
        std.math.clamp(press.amount, 0, 1),
        press.light,
    );
    if (loading) {
        try c.border(r, radius, ui.theme.withAlpha(pal.accent_surface, 0.35 + 0.25 * pulse), ui.theme.withAlpha(pal.accent, 0.34 + 0.22 * pulse), 1 / c.scale);
    }
    // Keep resting & hovered button icons neutral crisp ink (no cyan bleed on hover).
    const icon_ink = if (loading) pal.accent else if (!clickable) pal.text_subtle else ui.theme.mix(pal.icon_muted, pal.text, press.hover);
    const label_ink = if (clickable or loading) pal.text else pal.text_subtle;
    try paintButtonContent(c, r, label, icon, icon_ink, label_ink, loading);
    return input.clicked;
}
pub fn dangerGlassButton(c: *w.UiContext, key: u64, r: Rect, label: m.Str, icon: ?w.IconId, enabled: bool) !bool {
    if (r.isEmpty() or r.intersect(c.layer.clip).isEmpty()) return false;
    const input = if (enabled) try c.control(key, r, true) else w.Interaction{};
    const press = try w.ButtonPress.begin(c, key, input);
    defer press.apply(c, r);
    if (enabled) press.trackPointer(c, r);
    const radius = w.ControlMetrics.radius(r.h);
    try ui.glass.paintLiquidButtonEx(
        c,
        r,
        radius,
        .danger,
        enabled and input.hovered,
        enabled and input.pressed,
        input.focused,
        !enabled,
        press.hover,
        press.lean(c, r),
        std.math.clamp(press.amount, 0, 1),
        press.light,
    );
    const ink = ui.theme.withAlpha(white, if (enabled) 1.0 else 0.42);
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
    const h = w.ControlMetrics.regular;
    const save_r = rect(foot.right() - sw, foot.y + @round((foot.h - h) / 2), sw, h);
    const reset_r = rect(save_r.x - w.ControlMetrics.glass_gap - rw, save_r.y, rw, h);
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
    var lines_ref = try c.text.layoutLinesReadOnly(c.temp(), text, .{ .px = 12 * c.scale }, @max(1, p.body.w * c.scale), .word, false);
    defer lines_ref.deinit();
    const lines = lines_ref.get().*;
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
    var lines_ref = try c.text.layoutLinesReadOnly(c.temp(), text, .{ .px = 12 * c.scale }, inner_w * c.scale, .word, false);
    defer lines_ref.deinit();
    const lines = lines_ref.get().*;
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
pub fn modelPicker(p: *Pane, key: u64, anchor: Rect, value: m.ModelChoice, empty: m.Str, allow_effort: bool) !?m.ModelChoice {
    return m.model_picker.paint(p, key, anchor, value, .{
        .scoped_runtime = null,
        .allow_cli_default = false,
        .allow_effort = allow_effort,
        .empty_label = empty,
        .show_add_provider = true,
    });
}
pub fn pickerReset(c: *w.UiContext, key: u64, r: Rect, label: m.Str) !bool {
    const hit = try c.control(key, r, true);
    const press = try w.ButtonPress.begin(c, key, hit);
    defer press.apply(c, r);
    press.trackPointer(c, r);
    try ui.glass.paintLiquidButtonEx(c, r, w.ControlMetrics.radius(r.h), .glass, hit.hovered, hit.pressed, hit.focused, false, press.hover, press.lean(c, r), std.math.clamp(press.amount, 0, 1), press.light);
    const icon_side: f32 = 11.5;
    const gap: f32 = 5;
    const inner = r.inset(.symmetric(@min(10, r.w * 0.25), 0));
    const avail_tw = @max(0, inner.w - icon_side - gap);
    const measured = try c.text.measure(label, .{ .px = 11 * c.scale, .weight = w.numericWeight(520) }, 0);
    const tw = @min(avail_tw, measured.width / c.scale);
    const content_w = icon_side + gap + tw;
    const start_x = inner.x + @max(0, (inner.w - content_w) * 0.5);
    const icon_ink = if (hit.hovered or hit.pressed) c.palette.text else c.palette.icon_muted;
    const label_ink = if (hit.hovered or hit.pressed) c.palette.text else c.palette.text_muted;
    try c.icon(.rotate_ccw, rect(start_x, r.y + (r.h - icon_side) / 2, icon_side, icon_side), icon_ink);
    try c.labelWeight(rect(start_x + icon_side + gap, inner.y, @min(avail_tw, tw + 1), inner.h), label, 11, w.numericWeight(520), label_ink, false);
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
/// Spatial Liquid Glass sub-page depth focus with early-finish crystal fade.
/// Combines subtle optical scale-focus (`0.976 -> 1.0`) around the active clip center with a
/// whisper directional cue (`0.4x` travel). Caps Frame-0 dt after idle pauses so transitions
/// never skip in a single frame and settle strictly to 0 FPS at rest.
pub const PageSlide = struct {
    first: usize,
    clips: usize,
    dx: f32 = 0,
    dy: f32 = 0,
    scale: f32 = 1.0,
    pivot_x: f32 = 0,
    pivot_y: f32 = 0,
    opacity: f32 = 1.0,

    pub fn begin(c: *w.UiContext, key: u64, selection: usize, distance: f32, duration: f64) !PageSlide {
        return beginAxis(c, key, selection, selection, distance, duration, .horizontal);
    }

    /// Vertical directional transition keyed by stable item identity + true vertical display order.
    /// Prevents random direction flips when item IDs are hashes (e.g. vertical provider sidebar).
    pub fn beginVerticalKeyed(c: *w.UiContext, key: u64, item_key: u64, order_index: usize, distance: f32, duration: f64) !PageSlide {
        return beginAxis(c, key, item_key, order_index, distance, duration, .vertical);
    }

    /// Subtle upward spatial focus bloom (ideal for filter changes over a card grid).
    pub fn beginRise(c: *w.UiContext, key: u64, selection: usize, distance: f32, duration: f64) !PageSlide {
        return beginAxis(c, key, selection, selection, distance, duration, .rise);
    }

    const Axis = enum { horizontal, vertical, rise };

    fn beginAxis(c: *w.UiContext, key: u64, item_key: u64, order_index: usize, distance: f32, duration: f64, axis: Axis) !PageSlide {
        const mem = try c.memory(key);
        var starting = false;
        if (!mem.flag) {
            mem.flag = true;
            mem.index = item_key;
            mem.first = order_index;
            mem.tween = .init(1, 1, 0, .disclosureOpen);
        } else if (mem.index != item_key) {
            mem.scalar = switch (axis) {
                .rise => 1,
                .horizontal, .vertical => if (order_index >= mem.first) 1 else -1,
            };
            mem.index = item_key;
            mem.first = order_index;
            mem.tween = .init(0, 1, duration, .disclosureOpen);
            starting = true;
        }
        const tw = &mem.tween.?;
        const step_dt: f64 = if (starting) @min(c.dt, 1.0 / 60.0) else c.dt;
        if (c.scheduler.reduce_motion or c.instant_transition) tw.snap() else if (!c.paused() and tw.step(step_dt)) c.animate();
        const p: f32 = @floatCast(std.math.clamp(tw.value, 0.0, 1.0));
        const active = p < 0.999 and mem.scalar != 0;
        const delta: f32 = if (active) (1 - p) * mem.scalar * (distance * 0.40) * c.scale else 0;
        const area = if (!c.layer.clip.isEmpty()) c.layer.clip else c.viewport;
        const px: f32 = (area.x + area.w * (if (axis == .horizontal) 0.5 + 0.14 * mem.scalar else 0.5)) * c.scale;
        const py: f32 = (area.y + area.h * (if (axis == .horizontal) @as(f32, 0.46) else 0.44)) * c.scale;
        return .{
            .first = c.scene.items.items.len,
            .clips = c.scene.clips.items.len,
            .dx = if (axis == .horizontal) delta else 0,
            .dy = if (axis != .horizontal) delta else 0,
            .scale = if (active) 0.976 + 0.024 * p else 1.0,
            .pivot_x = px,
            .pivot_y = py,
            .opacity = if (active) std.math.clamp(p / 0.60, 0.0, 1.0) else 1.0,
        };
    }

    pub fn finish(slide: PageSlide, c: *w.UiContext) void {
        if (slide.dx != 0 or slide.dy != 0 or slide.scale != 1 or slide.opacity < 0.999) {
            c.scene.applyPoseAndOpacity(slide.first, slide.clips, slide.dx, slide.dy, slide.scale, slide.scale, slide.pivot_x, slide.pivot_y, slide.opacity);
        }
    }
};

/// Direction-aware Liquid Glass spatial depth view transition.
/// Combines optical scale-focus (`0.974 -> 1.0`) around bounds pivot + whisper directional cue +
/// early-finish crystal opacity. Caps Frame-0 dt after idle pauses, respects reduce_motion,
/// and settles strictly to 0 FPS at rest (1:1 sharp glyphs once settled).
pub const ViewTransition = struct {
    first: usize,
    clips: usize,
    dx: f32,
    dy: f32,
    scale: f32,
    opacity: f32,
    pivot_x: f32,
    pivot_y: f32,

    pub fn begin(
        c: *w.UiContext,
        key: u64,
        selection: usize,
        bounds: Rect,
        distance: f32,
        duration_forward: f64,
        duration_back: f64,
    ) !ViewTransition {
        return beginAxis(c, key, selection, bounds, distance, duration_forward, duration_back, false);
    }

    pub fn beginVertical(
        c: *w.UiContext,
        key: u64,
        selection: usize,
        bounds: Rect,
        distance: f32,
        duration_forward: f64,
        duration_back: f64,
    ) !ViewTransition {
        return beginAxis(c, key, selection, bounds, distance, duration_forward, duration_back, true);
    }

    fn beginAxis(
        c: *w.UiContext,
        key: u64,
        selection: usize,
        bounds: Rect,
        distance: f32,
        duration_forward: f64,
        duration_back: f64,
        vertical: bool,
    ) !ViewTransition {
        const mem = try c.memory(key);
        var starting = false;
        if (!mem.flag) {
            mem.flag = true;
            mem.index = selection;
            mem.scalar = 0;
            mem.tween = .init(1, 1, 0, .disclosureOpen);
        } else if (mem.index != selection) {
            const forward = selection > mem.index;
            mem.scalar = if (forward) 1 else -1;
            mem.index = selection;
            starting = true;
            if (c.scheduler.reduce_motion or c.instant_transition) {
                mem.tween = .init(1, 1, 0, .disclosureOpen);
            } else {
                mem.tween = .init(
                    0,
                    1,
                    if (forward) duration_forward else duration_back,
                    .disclosureOpen,
                );
            }
        }
        const tw = &mem.tween.?;
        const step_dt: f64 = if (starting) @min(c.dt, 1.0 / 60.0) else c.dt;
        if (c.scheduler.reduce_motion or c.instant_transition) tw.snap() else if (!c.paused() and tw.step(step_dt)) c.animate();
        const p: f32 = @floatCast(std.math.clamp(tw.value, 0.0, 1.0));
        const active = p < 0.999 and mem.scalar != 0;
        const opacity: f32 = if (!active) 1.0 else std.math.clamp(p / 0.60, 0.0, 1.0);
        const delta: f32 = if (!active) 0.0 else (1.0 - p) * mem.scalar * (distance * 0.40) * c.scale;
        const sc: f32 = if (!active) 1.0 else 0.974 + 0.026 * p;
        return .{
            .first = c.scene.items.items.len,
            .clips = c.scene.clips.items.len,
            .dx = if (vertical) 0.0 else delta,
            .dy = if (vertical) delta else 0.0,
            .scale = sc,
            .opacity = opacity,
            .pivot_x = (bounds.x + bounds.w * (if (vertical) @as(f32, 0.5) else 0.5 + 0.14 * mem.scalar)) * c.scale,
            .pivot_y = (bounds.y + bounds.h * 0.46) * c.scale,
        };
    }

    pub fn finish(t: ViewTransition, c: *w.UiContext) void {
        if (t.dx != 0 or t.dy != 0 or t.scale != 1 or t.opacity < 0.999) {
            c.scene.applyPoseAndOpacity(t.first, t.clips, t.dx, t.dy, t.scale, t.scale, t.pivot_x, t.pivot_y, t.opacity);
        }
    }
};

/// Smooth Liquid Glass collapsible disclosure for Settings sections and accordions.
/// Animates clipped vertical height (`240ms` `.disclosureOpen` open / `180ms` `.softEase` close),
/// updates the clip rect exact-to-height on Frame 0 via `Scene.updateClipRect`, fades content
/// cleanly ahead of settle, and settles strictly to 0 FPS.
pub const Disclosure = struct {
    pane: *Pane,
    height_key: u64,
    fraction: f32,
    start_y: f32,
    old_clip: Rect,
    clip_idx: usize,
    first_item: usize,
    first_clip: usize,

    pub fn begin(p: *Pane, key: u64, open: bool) !?Disclosure {
        const c = p.f.c;
        const fraction = try c.tweenInteractive(
            key,
            if (open) 1 else 0,
            if (open) 0.26 else 0.20,
            if (open) .disclosureOpen else .softEase,
        );
        if (fraction <= 0.002) return null;
        const height_key = w.childId(key, 0xD15C);
        const mem = try c.memory(height_key);
        const start_y = p.y;
        const old_clip = c.layer.clip;
        const clip_h: f32 = if (fraction >= 0.998)
            20_000
        else if (mem.scalar > 1)
            @max(1, mem.scalar * fraction)
        else
            20_000;
        const clip = rect(p.view.x, start_y, p.view.w, clip_h);
        c.layer.clip = old_clip.intersect(clip);
        try c.scene.pushClip(c.pixels(clip), 0);
        return .{
            .pane = p,
            .height_key = height_key,
            .fraction = fraction,
            .start_y = start_y,
            .old_clip = old_clip,
            .clip_idx = c.scene.clips.items.len - 1,
            .first_item = c.scene.items.items.len,
            .first_clip = c.scene.clips.items.len,
        };
    }

    pub fn finish(d: Disclosure) !void {
        const p = d.pane;
        const c = p.f.c;
        const natural_h = @max(0, p.y - d.start_y);
        (try c.memory(d.height_key)).scalar = natural_h;
        if (d.fraction < 0.998) {
            const live_h = @max(1, natural_h * d.fraction);
            c.scene.updateClipRect(d.clip_idx, c.pixels(rect(p.view.x, d.start_y, p.view.w, live_h)));
            const op = std.math.clamp(d.fraction * 1.25, 0, 1);
            const dy = -(1 - d.fraction) * 10.0 * c.scale;
            c.scene.applyPoseAndOpacity(d.first_item, d.first_clip, 0, dy, 1, 1, 0, 0, op);
        }
        c.scene.popClip() catch unreachable;
        c.layer.clip = d.old_clip;
        p.y = d.start_y + natural_h * d.fraction;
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
            if (e.target == thumb_id and max_y > 0) switch (e.input) {
                .down => |p| {
                    const relative = p.y - view.y - 4 - travel * scroll.offset / max_y;
                    scroll.grab = if (relative >= 0 and relative < thumb) relative else thumb / 2;
                    scroll.offset = std.math.clamp((p.y - view.y - 4 - scroll.grab) / travel * max_y, 0, max_y);
                },
                .move => |p| if (e.dragging) {
                    scroll.offset = std.math.clamp((p.y - view.y - 4 - scroll.grab) / travel * max_y, 0, max_y);
                },
                else => {},
            };
        }
        const sres = try c.smoothScroll(key, &scroll.offset, max_y, .{ .keyboard_page = view.h, .keyboard_line = 40 });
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
        return .{ .f = f, .view = view, .body = body, .key = key, .scroll = scroll, .start = view.y - sres.snapped, .y = view.y - sres.snapped, .old_wheel = old_wheel, .old_clip = old_clip };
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
        const t = try c.tweenInteractive(w.childId(key, 777), target, 0.14, .disclosureOpen);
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
            c.refraction.shift(c.scene, g.first_item, items.len - count);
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
        const tw = if (stacked) p.body.w else p.body.w - cw - 20;
        var lines_ref = try c.text.layoutLinesReadOnly(c.temp(), desc, .{ .px = 12 * c.scale }, @max(1, tw * c.scale), .word, false);
        defer lines_ref.deinit();
        var lines = lines_ref.get().*;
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
        return p.toggleAtEnabled(key, r, value, true);
    }
    pub fn toggleAtEnabled(p: *Pane, key: u64, r: Rect, value: bool, enabled: bool) !?bool {
        if (r.intersect(p.view).isEmpty()) return null;
        const h = @min(r.h, w.ControlMetrics.regular);
        const sw_w = @min(w.ControlMetrics.switch_w, r.w);
        const sw = rect(r.right() - sw_w, r.y + (r.h - h) / 2, sw_w, h);
        const res = try w.switchToggleEnabled(p.f.c, key, sw, value, enabled);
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
        var lines_ref = try c.text.layoutLinesReadOnly(c.temp(), txt, .{ .px = 12 * c.scale, .weight = .semibold, .tnum = true }, 0, .none, true);
        defer lines_ref.deinit();
        const lines = lines_ref.get().*;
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

test "PageSlide and ViewTransition apply spatial scale focus and honor reduce_motion" {
    const t = std.testing;
    const c = try w.UiContext.init(t.allocator, null);
    defer c.deinit();

    const bounds = rect(20, 40, 640, 420);
    const slide_key = m.id("test.page.slide");
    const tr_key = m.id("test.view.transition");

    // Cold frame settles immediately.
    try c.beginFrame(800, 600, 1, 1.0);
    c.layer.clip = bounds;
    const cold_slide = try PageSlide.begin(c, slide_key, 0, 16, 0.22);
    const cold_tr = try ViewTransition.begin(c, tr_key, 0, bounds, 16, 0.22, 0.19);
    try t.expectApproxEqAbs(@as(f32, 1.0), cold_slide.scale, 0.0001);
    try t.expectApproxEqAbs(@as(f32, 1.0), cold_tr.scale, 0.0001);

    // Selection change activates optical scale-focus (< 1.0) + subtle directional drift.
    try c.beginFrame(800, 600, 1, 1.016);
    c.instant_transition = false;
    c.layer.clip = bounds;
    const mid_slide = try PageSlide.begin(c, slide_key, 1, 16, 0.22);
    const mid_tr = try ViewTransition.begin(c, tr_key, 1, bounds, 16, 0.22, 0.19);
    try t.expect(mid_slide.scale >= 0.975 and mid_slide.scale < 0.999);
    try t.expect(mid_tr.scale >= 0.973 and mid_tr.scale < 0.999);
    try t.expect(mid_slide.dx > 0 and mid_slide.dx < 7.0);
    try t.expect(mid_tr.dx > 0 and mid_tr.dx < 7.0);

    // After duration elapses, both settle cleanly to 1:1 scale.
    try c.beginFrame(800, 600, 1, 1.40);
    c.instant_transition = false;
    c.layer.clip = bounds;
    const end_slide = try PageSlide.begin(c, slide_key, 1, 16, 0.22);
    const end_tr = try ViewTransition.begin(c, tr_key, 1, bounds, 16, 0.22, 0.19);
    try t.expectApproxEqAbs(@as(f32, 1.0), end_slide.scale, 0.0001);
    try t.expectApproxEqAbs(@as(f32, 1.0), end_tr.scale, 0.0001);

    // ReduceMotion snaps transitions immediately.
    c.scheduler.reduce_motion = true;
    try c.beginFrame(800, 600, 1, 1.416);
    c.instant_transition = false;
    c.layer.clip = bounds;
    const rm_slide = try PageSlide.begin(c, slide_key, 2, 16, 0.22);
    const rm_tr = try ViewTransition.begin(c, tr_key, 2, bounds, 16, 0.22, 0.19);
    try t.expectApproxEqAbs(@as(f32, 1.0), rm_slide.scale, 0.0001);
    try t.expectApproxEqAbs(@as(f32, 1.0), rm_tr.scale, 0.0001);
}
