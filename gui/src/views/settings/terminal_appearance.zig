const std = @import("std");
const ui = @import("ui");
const w = ui.widgets;
const m = @import("mod.zig");
const l = @import("controls.zig");
const rect = w.rect;
const id = m.id;

const ansi_names = [16]m.Str{
    "Black",    "Red",    "Green",    "Yellow",    "Blue",    "Magenta",    "Cyan",    "White",
    "Br.Black", "Br.Red", "Br.Green", "Br.Yellow", "Br.Blue", "Br.Magenta", "Br.Cyan", "Br.White",
};

fn percentage(raw: ?std.json.Value, key: m.Str, fallback: u8) u8 {
    const obj = raw orelse return fallback;
    if (obj != .object) return fallback;
    const setting = obj.object.get(key) orelse return fallback;
    const value = switch (setting) {
        .integer => setting,
        .object => blk: {
            const flag = setting.object.get("Set") orelse return fallback;
            if (flag != .bool or !flag.bool) return fallback;
            break :blk setting.object.get("Value") orelse return fallback;
        },
        else => return fallback,
    };
    return if (value == .integer) @intCast(std.math.clamp(value.integer, 0, 100)) else fallback;
}

fn colorToRgb(col: w.Color) [3]u8 {
    return .{
        @intFromFloat(@round(std.math.clamp(col[0], 0, 1) * 255)),
        @intFromFloat(@round(std.math.clamp(col[1], 0, 1) * 255)),
        @intFromFloat(@round(std.math.clamp(col[2], 0, 1) * 255)),
    };
}

fn formatHex(f: *m.Frame, rgb: [3]u8) !m.Str {
    return f.fmt("#{X:0>2}{X:0>2}{X:0>2}", .{ rgb[0], rgb[1], rgb[2] });
}

fn preview(c: *w.UiContext, r: w.Rect, v: m.Terminal, pal: ui.theme.Palette, ansi2: [3]u8, percent: u8, cursor_opacity: u8) !void {
    try c.border(r, 8, ui.theme.withAlpha(pal.terminal_bg, 1 - l.num(percent) / 100), pal.border, 1);
    const previous = c.text.preferred_mono;
    if (c.text.familyIndex(v.font)) |family| c.text.preferred_mono = family;
    defer c.text.preferred_mono = previous;
    const line = r.inset(.symmetric(12, 9));
    const px = l.num(v.size);
    const prompt = "❯ ";
    const prefix = (try c.text.measure(prompt, .{ .px = px * c.scale, .mono = true }, 0)).width / c.scale;
    const command = "git status";
    const cmd_width = (try c.text.measure(command, .{ .px = px * c.scale, .mono = true }, 0)).width / c.scale;
    const cell = (try c.text.measure("0", .{ .px = px * c.scale, .mono = true }, 0)).width / c.scale;
    try c.labelStyled(line, prompt, .{ .px = px, .mono = true, .color = ui.theme.rgb(ansi2[0], ansi2[1], ansi2[2]) });
    try c.labelStyled(line.inset(.{ .left = prefix }), command, .{ .px = px, .mono = true, .color = pal.terminal_fg });
    const underline = m.equal(v.cursor, "underline");
    const x = line.x + prefix + cmd_width;
    if (x + cell <= line.right()) try c.box(rect(x, line.y + (line.h - px) / 2 + (if (underline) px - 2 else 0), if (m.equal(v.cursor, "bar")) 2 else cell, if (underline) 2 else px), 0, ui.theme.withAlpha(pal.terminal_cursor, l.num(cursor_opacity) / 100));
}

const ColorMenu = struct {
    frame: *m.Frame,
    key: u64,
    ed: *m.Editor,
    swatches: []const [3]u8,
    result: ?[3]u8 = null,
    open: bool,
    fn paint(c: *w.UiContext, r: w.Rect) !void {
        const menu: *ColorMenu = @ptrCast(@alignCast(c.user_data.?));
        const inner = r.inset(.all(10));
        const input = try w.textInput(c, menu.key, rect(inner.x, inner.y, inner.w - 62, 30), menu.ed, .{ .placeholder = "#RRGGBB", .font = .{ .px = 12, .mono = true } });
        const color = l.parseHexRgb(menu.ed.text());
        const apply = try l.accentButton(c, w.childId(menu.key, 1), rect(inner.right() - 56, inner.y, 56, 30), menu.frame.s.local("Set", "应用"), null, color != null);
        if (input.submitted or apply) menu.result = color;
        for (menu.swatches, 0..) |sw, i| {
            const dot = rect(inner.x + l.num(i) * 27, inner.y + 39, 21, 21);
            const hit = try c.control(w.childId(menu.key, 10 + i), dot, true);
            try c.border(dot, 5, ui.theme.rgb(sw[0], sw[1], sw[2]), if (hit.hovered) c.palette.accent else c.palette.border_strong, 1);
            if (hit.clicked) {
                try menu.ed.setText(try formatHex(menu.frame, sw));
                menu.result = sw;
            }
        }
        if (menu.result != null) menu.open = false;
    }
};
fn colorHexRow(p: *l.Pane, key: u64, title: m.Str, current: w.Color, swatches: []const [3]u8) !?[3]u8 {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    const value = try formatHex(f, colorToRgb(current));
    const anchor = try p.flatRow(title, "", 118, 28, true);
    if (anchor.intersect(p.view).isEmpty()) return null;
    const hit = try c.control(w.childId(key, 99), anchor, true);
    const open_now = s.terminal_color_open == key;
    const chev_rot = try c.tweenInteractive(w.childId(key, 101), if (open_now) 1 else 0, if (open_now) 0.18 else 0.14, if (open_now) .disclosureOpen else .softEase);
    {
        const press = try w.ButtonPress.begin(c, w.childId(key, 99), hit);
        defer press.apply(c, anchor);
        press.trackPointer(c, anchor);
        try ui.glass.paintSelectPill(
            c,
            anchor,
            hit.hovered,
            open_now,
            hit.focused,
            false,
            press.lean(c, anchor),
            std.math.clamp(press.amount, 0, 1),
            press.light,
        );
        try c.border(rect(anchor.x + 8, anchor.y + 6, 16, 16), 8, current, c.palette.border_strong, 1);
        const ink = ui.glass.buttonInk(c.palette, .subtle, false);
        try c.labelStyled(anchor.inset(.{ .left = 30, .right = 20 }), value, .{ .px = 11.5, .mono = true, .color = ink });
        try l.rotatedIcon(c, .chevron_down, rect(anchor.right() - 18, anchor.y + 9, 10, 10), ui.theme.fade(ink, 0.72), chev_rot * std.math.pi);
    }
    if (hit.clicked) {
        s.terminal_color_open = if (s.terminal_color_open == key) null else key;
        if (s.terminal_color_open == key) try (try s.editor(key, value, false)).setText(value);
    }
    const popup = w.childId(key, 100);
    if (s.terminal_color_open != key and !w.popoverMounted(c, popup)) return null;
    var menu = ColorMenu{ .frame = f, .key = key, .ed = try s.editor(key, value, false), .swatches = swatches, .open = s.terminal_color_open == key };
    const old = c.user_data;
    c.user_data = &menu;
    defer c.user_data = old;
    _ = try w.popover(c, popup, anchor, .{ .w = 216, .h = 80, .align_end = true }, &menu.open, ColorMenu.paint);
    if (!menu.open and s.terminal_color_open == key) s.terminal_color_open = null;
    return menu.result;
}

pub fn paint(p: *l.Pane) !void {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    try p.section(s.local("Terminal appearance", "终端外观"));
    var v = s.data.terminal;
    if (s.prefs.TerminalAppearance != null) {
        const style = s.prefs.terminalStyle();
        v = .{ .font = style.font, .size = style.size, .cursor = style.cursor, .theme = style.theme };
    }
    const effective_dark = m.equal(v.theme, "dark") or (m.equal(v.theme, "system") and c.palette.dark);
    var pal = ui.theme.palette(c.palette.preset, effective_dark);
    const raw = s.prefs.TerminalAppearance;
    const saved = percentage(raw, "BackgroundTransparency", @intFromFloat(@round((1 - pal.terminal_bg[3]) * 100)));
    if (s.terminal_preview_transparency == saved) s.terminal_preview_transparency = null;
    const percent = s.terminal_preview_transparency orelse saved;

    const theme_bg = ui.theme.withAlpha(pal.terminal_bg, 1);
    const theme_fg = ui.theme.withAlpha(pal.terminal_fg, 1);
    const raw_bg = s.prefs.terminalModeColor("Background", effective_dark);
    const raw_fg = s.prefs.terminalModeColor("Foreground", effective_dark);
    const raw_cur = s.prefs.terminalModeColor("CursorColor", effective_dark);
    var bg_opt = if (raw_bg) |mc| ui.theme.rgb(mc.rgba[0], mc.rgba[1], mc.rgba[2]) else null;
    var fg_opt = if (raw_fg) |mc| ui.theme.rgb(mc.rgba[0], mc.rgba[1], mc.rgba[2]) else null;
    var cur_opt = if (raw_cur) |mc| ui.theme.rgb(mc.rgba[0], mc.rgba[1], mc.rgba[2]) else null;
    if (!effective_dark) {
        if (bg_opt) |bg| {
            if (!raw_bg.?.explicit_mode and fg_opt == null and ui.theme.contrastRatio(theme_fg, bg) < 2.5) bg_opt = null;
        }
        const eff_bg = bg_opt orelse theme_bg;
        if (fg_opt) |fg| {
            if (!raw_fg.?.explicit_mode and bg_opt == null and ui.theme.contrastRatio(fg, eff_bg) < 2.5) fg_opt = null;
        }
        if (cur_opt) |cur| {
            if (!raw_cur.?.explicit_mode and ui.theme.contrastRatio(cur, eff_bg) < 2.2) cur_opt = null;
        }
    }
    pal.terminal_bg = bg_opt orelse pal.terminal_bg;
    pal.terminal_fg = fg_opt orelse pal.terminal_fg;
    pal.terminal_cursor = cur_opt orelse ui.theme.ensureCursorContrast(pal.terminal_cursor, ui.theme.withAlpha(pal.terminal_bg, 1), pal.terminal_fg);

    const is_light_bg = ui.theme.relativeLuminance(pal.terminal_bg) > 0.35;
    const default_ansi = ui.theme.terminalAnsiDefaults(is_light_bg);
    const mode_ansi = s.prefs.terminalModeAnsi(effective_dark);
    var resolved_ansi: [16][3]u8 = undefined;
    for (0..16) |i| resolved_ansi[i] = mode_ansi[i] orelse default_ansi[i];

    const saved_cur_op = percentage(raw, "CursorOpacity", if (m.equal(v.cursor, "bar") or m.equal(v.cursor, "underline")) 100 else 40);
    if (s.terminal_cursor_opacity == saved_cur_op) s.terminal_cursor_opacity = null;
    const cursor_opacity = s.terminal_cursor_opacity orelse saved_cur_op;

    var changed = false;
    try @import("appearance_previews.zig").terminalFontPicker(p, &v);
    const size_area = try p.flatRow(s.local("Font size", "字号"), "", 162, 26, true);
    const size_slider = try w.slider(c, id("terminal.size"), rect(size_area.x, size_area.y, 112, 26), l.num(std.math.clamp(v.size, 9, 32) - 9) / 23, .{ .step = 1.0 / 23.0, .show_value = false });
    if (size_slider.changed) {
        v.size = @intFromFloat(9 + @round(size_slider.value * 23));
        changed = true;
    }
    try l.numericLabel(c, rect(size_area.right() - 42, size_area.y, 42, 26), try f.fmt("{d}px", .{v.size}), 12, c.palette.text);
    const cursors = [_]m.Str{ "program", "block", "bar", "underline" };
    const cursor_labels = [_]m.Str{ s.local("Program", "跟随程序"), s.local("Block", "块状"), s.local("Bar", "竖线"), s.local("Underline", "下划线") };
    var cursor_w: f32 = 8;
    for (cursor_labels) |lbl| {
        const m_sz = try c.text.measure(lbl, .{ .px = 12 * c.scale, .weight = w.numericWeight(600) }, 0);
        cursor_w += @ceil(m_sz.width / c.scale) + 22;
    }
    const cursor_r = try p.flatRow(s.local("Cursor style", "光标样式"), "", @min(p.body.w, @max(240, cursor_w)), 31, false);
    if (try p.segmentAt(id("terminal.cursor"), cursor_r, &cursor_labels, l.selected(&cursors, v.cursor))) |i| {
        v.cursor = cursors[i];
        changed = true;
    }
    if (try p.percent(id("terminal.cursor_opacity"), s.local("Cursor opacity", "光标不透明度"), cursor_opacity)) |next| {
        v.cursor_opacity = next;
        s.terminal_cursor_opacity = next;
        changed = true;
    }
    if (try p.percent(id("terminal.transparency"), s.local("Background transparency", "背景透明度"), percent)) |next| {
        v.background_transparency = next;
        s.terminal_preview_transparency = next;
        changed = true;
    }

    // Mode-synced Foreground / Background / Cursor color swatches & hex editors (Light & Dark saved independently)
    const mode_hint = if (effective_dark)
        s.local("Editing Dark theme colors (saved separately from Light)", "当前编辑暗色主题配色（与亮色模式独立保存）")
    else
        s.local("Editing Light theme colors (saved separately from Dark)", "当前编辑亮色主题配色（与暗色模式独立保存）");
    p.pad(6);
    try c.label(p.spacedRow(18, 2), mode_hint, 11.5, c.palette.text_subtle, false);

    const fg_swatches: [5][3]u8 = if (effective_dark)
        .{ .{ 0xe2, 0xe8, 0xf0 }, .{ 0xf8, 0xfa, 0xfc }, .{ 0xa7, 0xf3, 0xd0 }, .{ 0xfd, 0xe6, 0x8a }, .{ 0xc9, 0xd3, 0xee } }
    else
        .{ .{ 0x24, 0x2a, 0x35 }, .{ 0x0f, 0x17, 0x2a }, .{ 0x16, 0x20, 0x3b }, .{ 0x14, 0x53, 0x2d }, .{ 0x45, 0x1a, 0x03 } };
    if (try colorHexRow(p, id("terminal.fg.hex"), s.local("Foreground color", "前景色"), pal.terminal_fg, &fg_swatches)) |rgb| {
        v.foreground = rgb;
        v.color_mode_dark = effective_dark;
        changed = true;
    }
    const bg_swatches: [5][3]u8 = if (effective_dark)
        .{ .{ 0x0f, 0x17, 0x2a }, .{ 0x11, 0x18, 0x27 }, .{ 0x0a, 0x0d, 0x16 }, .{ 0x13, 0x15, 0x1a }, .{ 0x1c, 0x19, 0x17 } }
    else
        .{ .{ 0xfa, 0xf8, 0xf2 }, .{ 0xff, 0xff, 0xff }, .{ 0xfa, 0xf9, 0xff }, .{ 0xf6, 0xf7, 0xf9 }, .{ 0x1d, 0x1f, 0x24 } };
    if (try colorHexRow(p, id("terminal.bg.hex"), s.local("Background color", "背景色"), pal.terminal_bg, &bg_swatches)) |rgb| {
        v.background = rgb;
        v.color_mode_dark = effective_dark;
        changed = true;
    }
    const cur_swatches: [5][3]u8 = if (effective_dark)
        .{ .{ 0x38, 0xbd, 0xf8 }, .{ 0x34, 0xd3, 0x99 }, .{ 0xf5, 0x9e, 0x0b }, .{ 0xf4, 0x3f, 0x5e }, .{ 0xf8, 0xfa, 0xfc } }
    else
        .{ .{ 0x11, 0x7a, 0x6d }, .{ 0x4f, 0x46, 0xe5 }, .{ 0x1e, 0x29, 0x3b }, .{ 0xb4, 0x53, 0x09 }, .{ 0xbe, 0x12, 0x3c } };
    if (try colorHexRow(p, id("terminal.cursor.hex"), s.local("Cursor color", "光标颜色"), pal.terminal_cursor, &cur_swatches)) |rgb| {
        v.cursor_color = rgb;
        v.color_mode_dark = effective_dark;
        changed = true;
    }

    // 16-Color ANSI Palette preview & editor
    const ansi_btn_lbl = if (s.terminal_ansi_open) s.local("Hide", "收起") else s.local("Customize", "自定义");
    const ansi_btn_w = try l.buttonWidth(c, ansi_btn_lbl, .palette);
    const ansi_head = try p.flatRow(s.local("16-color ANSI palette", "16 色 ANSI 调色板"), s.local("Click any ANSI swatch to customize its hex color.", "点击任意 ANSI 色块即可自定义十六进制颜色。"), ansi_btn_w, 28, false);
    if (!ansi_head.intersect(p.view).isEmpty() and try l.settingsGlassButton(c, id("terminal.ansi.toggle"), ansi_head, ansi_btn_lbl, .palette, true)) {
        s.terminal_ansi_open = !s.terminal_ansi_open;
        c.requestFrame();
    }
    // Always display compact 2x8 ANSI color swatch strip
    for (0..2) |row_i| {
        var sr = p.spacedRow(20, 4);
        sr.x = sr.right() - @min(sr.w, 181);
        sr.w = @min(sr.w, 181);
        if (sr.intersect(p.view).isEmpty()) continue;
        for (0..8) |col_i| {
            const idx = row_i * 8 + col_i;
            const cell = l.column(sr, col_i, 8, 3);
            const rgb = resolved_ansi[idx];
            const sel = s.terminal_ansi_edit_idx == idx;
            const act = try c.control(w.childId(id("terminal.ansi"), idx), cell, true);
            try c.border(cell, 5, ui.theme.rgb(rgb[0], rgb[1], rgb[2]), if (sel) c.palette.accent else c.palette.border, if (sel) 2 else 1 / c.scale);
            if (act.clicked) {
                s.terminal_ansi_open = true;
                s.terminal_ansi_edit_idx = idx;
                try (try s.editor(id("terminal.ansi.hex"), "", false)).setText(try formatHex(f, rgb));
                c.requestFrame();
            }
        }
    }
    if (try l.Disclosure.begin(p, id("terminal.ansi.disclosure"), s.terminal_ansi_open)) |disc| {
        const idx = s.terminal_ansi_edit_idx orelse 0;
        const cur_rgb = resolved_ansi[idx];
        const aed = try s.editor(id("terminal.ansi.hex"), try formatHex(f, cur_rgb), false);
        const er = p.row(30);
        if (!er.intersect(p.view).isEmpty()) {
            const lbl_w: f32 = 96;
            const apply_lbl = s.local("Apply", "应用");
            const apply_w = @max(@as(f32, 68), try l.buttonWidth(c, apply_lbl, null));
            try c.label(rect(er.x, er.y, lbl_w, 30), try f.fmt("{d}: {s}", .{ idx, ansi_names[idx] }), 12, c.palette.text_muted, false);
            const inp = try w.textInput(c, id("terminal.ansi.hex"), rect(er.x + lbl_w + 4, er.y, @max(60, er.w - lbl_w - 4 - apply_w - w.ControlMetrics.glass_gap), 30), aed, .{ .placeholder = "#RRGGBB", .font = .{ .px = 12, .mono = true } });
            const apply = try l.glassButton(c, id("terminal.ansi.apply"), rect(er.right() - apply_w, er.y, apply_w, 30), apply_lbl, null, l.parseHexRgb(aed.text()) != null);
            if (inp.submitted or apply) {
                if (l.parseHexRgb(aed.text())) |parsed| {
                    v.ansi_index = @intCast(idx);
                    v.ansi_color = parsed;
                    v.color_mode_dark = effective_dark;
                    changed = true;
                }
            }
        }
        try disc.finish();
    }

    const customized = raw != null or v.font.len > 0 or v.size != 13 or !m.equal(v.cursor, "program");
    const row = p.spacedRow(@max(40, l.num(v.size) + 18), 12);
    const reset_w: f32 = if (customized) @min(row.w * 0.45, 142) else 0;
    try preview(c, row.inset(.{ .right = if (customized) reset_w + 8 else 0 }), v, pal, resolved_ansi[2], percent, cursor_opacity);
    if (customized and try l.settingsGlassButton(c, id("terminal.reset"), rect(row.right() - reset_w, row.y, reset_w, row.h), s.local("Reset appearance", "重置外观"), .rotate_ccw, true)) {
        s.terminal_preview_transparency = null;
        s.terminal_cursor_opacity = null;
        s.terminal_ansi_edit_idx = null;
        try f.emit(.{ .set_terminal = .{ .reset_defaults = true } });
        return;
    }

    if (changed) try f.emit(.{ .set_terminal = v });
}
