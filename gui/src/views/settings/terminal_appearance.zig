const std = @import("std");
const ui = @import("ui");
const w = ui.widgets;
const m = @import("mod.zig");
const l = @import("controls.zig");
const rect = w.rect;
const id = m.id;

const default_ansi = [16][3]u8{
    .{ 0x1e, 0x29, 0x3b }, .{ 0xef, 0x44, 0x44 }, .{ 0x22, 0xc5, 0x5e }, .{ 0xea, 0xb3, 0x08 },
    .{ 0x3b, 0x82, 0xf6 }, .{ 0xa8, 0x55, 0xf7 }, .{ 0x06, 0xb6, 0xd4 }, .{ 0xe2, 0xe8, 0xf0 },
    .{ 0x64, 0x74, 0x8b }, .{ 0xf8, 0x71, 0x71 }, .{ 0x4a, 0xde, 0x80 }, .{ 0xfd, 0xe0, 0x47 },
    .{ 0x60, 0xa5, 0xfa }, .{ 0xc0, 0x84, 0xfc }, .{ 0x22, 0xd3, 0xee }, .{ 0xf8, 0xfa, 0xfc },
};

const ansi_names = [16]m.Str{
    "Black", "Red", "Green", "Yellow", "Blue", "Magenta", "Cyan", "White",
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

fn colorFromJsonVal(value: std.json.Value) ?[3]u8 {
    if (value != .object) return null;
    var rgba: [4]u8 = undefined;
    for ([_]m.Str{ "R", "G", "B", "A" }, &rgba) |channel, *out| {
        const n = value.object.get(channel) orelse return null;
        if (n != .integer) return null;
        out.* = @intCast(std.math.clamp(n.integer, 0, 255));
    }
    return if (rgba[3] == 0) null else .{ rgba[0], rgba[1], rgba[2] };
}

fn savedColor(raw: ?std.json.Value, key: m.Str, fallback: w.Color) w.Color {
    const obj = raw orelse return fallback;
    if (obj != .object) return fallback;
    const value = obj.object.get(key) orelse return fallback;
    const rgb = colorFromJsonVal(value) orelse return fallback;
    return ui.theme.rgb(rgb[0], rgb[1], rgb[2]);
}

fn savedAnsi(raw: ?std.json.Value, idx: usize) [3]u8 {
    const obj = raw orelse return default_ansi[idx];
    if (obj != .object) return default_ansi[idx];
    const arr = obj.object.get("ANSI") orelse return default_ansi[idx];
    if (arr != .array or idx >= arr.array.items.len) return default_ansi[idx];
    return colorFromJsonVal(arr.array.items[idx]) orelse default_ansi[idx];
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

fn preview(c: *w.UiContext, r: w.Rect, v: m.Terminal, pal: ui.theme.Palette, percent: u8, cursor_opacity: u8) !void {
    try c.border(r, 8, ui.theme.withAlpha(pal.terminal_bg, 1 - l.num(percent) / 100), pal.border, 1);
    const previous = c.text.preferred_mono;
    if (c.text.familyIndex(v.font)) |family| c.text.preferred_mono = family;
    defer c.text.preferred_mono = previous;
    const line = r.inset(.symmetric(14, 6));
    const prompt = "> kephal";
    const px = l.num(v.size);
    try c.labelStyled(line, prompt, .{ .px = px, .mono = true, .color = pal.terminal_fg });
    const metrics = try c.text.measure(prompt, .{ .px = px * c.scale, .mono = true }, 0);
    const underline = m.equal(v.cursor, "underline");
    const x = line.x + metrics.width / c.scale + 2;
    if (x + 8 < line.right()) try c.box(rect(x, r.y + (r.h - px) / 2 + (if (underline) px - 2 else 0), if (m.equal(v.cursor, "bar")) 2 else 8, if (underline) 2 else px), 0, ui.theme.withAlpha(pal.terminal_cursor, l.num(cursor_opacity) / 100));
}

fn colorHexRow(p: *l.Pane, key: u64, title: m.Str, current: w.Color, swatches: []const [3]u8) !?[3]u8 {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    const rgb = colorToRgb(current);
    const hex_str = try formatHex(f, rgb);
    const ed = try s.editor(key, hex_str, false);
    const area = try p.field(title);
    if (area.intersect(p.view).isEmpty()) return null;
    const sw_r = rect(area.x, area.y + 5, 24, 24);
    try c.border(sw_r, 6, current, c.palette.border_strong, 1 / c.scale);
    const apply_w: f32 = 58;
    const inp_r = rect(sw_r.right() + 6, area.y + 2, @max(54, area.w - 30 - apply_w - 6), 30);
    const inp = try w.textInput(c, key, inp_r, ed, .{ .placeholder = "#RRGGBB", .font = .{ .px = 12, .mono = true } });
    const apply = try l.glassButton(c, w.childId(key, 1), rect(area.right() - apply_w, area.y + 3, apply_w, 28), s.local("Set", "应用"), null, l.parseHexRgb(ed.text()) != null);
    if (inp.submitted or apply) {
        if (l.parseHexRgb(ed.text())) |parsed| return parsed;
    }
    // Quick preset swatch row
    const qrow = p.row(22);
    if (!qrow.intersect(p.view).isEmpty()) {
        var sx = qrow.right() - l.num(swatches.len) * 24;
        for (swatches, 0..) |sw, i| {
            const dot = rect(sx, qrow.y + 2, 18, 18);
            sx += 24;
            const act = try c.control(w.childId(key, 10 + i), dot, true);
            try c.border(dot, 5, ui.theme.rgb(sw[0], sw[1], sw[2]), if (act.hovered) c.palette.accent else c.palette.border, 1 / c.scale);
            if (act.clicked) {
                try ed.setText(try formatHex(f, sw));
                return sw;
            }
        }
    }
    return null;
}

pub fn paint(p: *l.Pane) !void {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    try p.section(s.local("Terminal appearance", "终端外观"));
    var v = s.data.terminal;
    if (s.prefs.TerminalAppearance != null) {
        const style = s.prefs.terminalStyle();
        v = .{ .font = style.font, .size = style.size, .cursor = style.cursor, .theme = style.theme, .cli_mode = s.prefs.CLIMode };
    }
    var pal = ui.theme.palette(c.palette.preset, m.equal(v.theme, "dark") or (m.equal(v.theme, "system") and c.palette.dark));
    const raw = s.prefs.TerminalAppearance;
    const saved = percentage(raw, "BackgroundTransparency", @intFromFloat(@round((1 - pal.terminal_bg[3]) * 100)));
    if (s.terminal_preview_transparency == saved) s.terminal_preview_transparency = null;
    const percent = s.terminal_preview_transparency orelse saved;
    pal.terminal_bg = savedColor(raw, "Background", pal.terminal_bg);
    pal.terminal_fg = savedColor(raw, "Foreground", pal.terminal_fg);
    pal.terminal_cursor = savedColor(raw, "CursorColor", pal.terminal_cursor);
    const saved_cur_op = percentage(raw, "CursorOpacity", if (m.equal(v.cursor, "bar") or m.equal(v.cursor, "underline")) 100 else 40);
    if (s.terminal_cursor_opacity == saved_cur_op) s.terminal_cursor_opacity = null;
    const cursor_opacity = s.terminal_cursor_opacity orelse saved_cur_op;
    try preview(c, p.row(56), v, pal, percent, cursor_opacity);

    const fonts = s.data.code_fonts;
    const options = try c.temp().alloc(m.Str, fonts.len + 1);
    @memcpy(options[0..fonts.len], fonts);
    const has_font = fonts.len > 0 and m.equal(fonts[l.selected(fonts, v.font)], v.font);
    options[fonts.len] = v.font;
    const values = options[0 .. fonts.len + @intFromBool(!has_font)];
    const names = try c.temp().dupe(m.Str, values);
    for (names) |*entry| if (entry.len == 0) {
        entry.* = s.tr(.system);
    };
    var changed = false;
    if (try p.menu(id("terminal.font"), s.tr(.code_font), names, l.selected(values, v.font))) |i| {
        v.font = values[i];
        changed = true;
    }
    var sizes: [33]m.Str = undefined;
    for (&sizes, 8..) |*label, size| label.* = try f.fmt("{d}", .{size});
    if (try p.menu(id("terminal.size"), s.local("Font size", "字号"), &sizes, std.math.clamp(v.size, 8, 40) - 8)) |i| {
        v.size = @intCast(8 + i);
        changed = true;
    }
    const cursors = [_]m.Str{ "program", "block", "bar", "underline" };
    if (try p.segment(id("terminal.cursor"), s.local("Cursor style", "光标样式"), &.{ s.local("Program", "跟随程序"), s.local("Block", "块状"), s.local("Bar", "竖线"), s.local("Underline", "下划线") }, l.selected(&cursors, v.cursor))) |i| {
        v.cursor = cursors[i];
        changed = true;
    }
    if (try p.percent(id("terminal.cursor_opacity"), s.local("Cursor opacity", "光标不透明度"), cursor_opacity)) |next| {
        v.cursor_opacity = next;
        s.terminal_cursor_opacity = next;
        changed = true;
    }
    const themes = [_]m.Str{ "system", "light", "dark" };
    if (try p.segment(id("terminal.theme"), s.tr(.theme), &.{ s.tr(.system), s.tr(.light), s.tr(.dark) }, l.selected(&themes, v.theme))) |i| {
        v.theme = themes[i];
        changed = true;
    }
    if (try p.percent(id("terminal.transparency"), s.local("Background transparency", "背景透明度"), percent)) |next| {
        v.background_transparency = next;
        s.terminal_preview_transparency = next;
        changed = true;
    }

    // Foreground / Background / Cursor color swatches & hex editors
    const fg_swatches = [_][3]u8{ .{ 0xe2, 0xe8, 0xf0 }, .{ 0xf8, 0xfa, 0xfc }, .{ 0x1e, 0x29, 0x3b }, .{ 0xa7, 0xf3, 0xd0 }, .{ 0xfd, 0xe6, 0x8a } };
    if (try colorHexRow(p, id("terminal.fg.hex"), s.local("Foreground color", "前景色"), pal.terminal_fg, &fg_swatches)) |rgb| {
        v.foreground = rgb;
        changed = true;
    }
    const bg_swatches = [_][3]u8{ .{ 0x0f, 0x17, 0x2a }, .{ 0x11, 0x18, 0x27 }, .{ 0x00, 0x00, 0x00 }, .{ 0xf8, 0xfa, 0xfc }, .{ 0x1c, 0x19, 0x17 } };
    if (try colorHexRow(p, id("terminal.bg.hex"), s.local("Background color", "背景色"), pal.terminal_bg, &bg_swatches)) |rgb| {
        v.background = rgb;
        changed = true;
    }
    const cur_swatches = [_][3]u8{ .{ 0x38, 0xbd, 0xf8 }, .{ 0x34, 0xd3, 0x99 }, .{ 0xf5, 0x9e, 0x0b }, .{ 0xf4, 0x3f, 0x5e }, .{ 0xf8, 0xfa, 0xfc } };
    if (try colorHexRow(p, id("terminal.cursor.hex"), s.local("Cursor color", "光标颜色"), pal.terminal_cursor, &cur_swatches)) |rgb| {
        v.cursor_color = rgb;
        changed = true;
    }

    // 16-Color ANSI Palette preview & editor
    const ansi_head = try p.flatRow(s.local("16-color ANSI palette", "16 色 ANSI 调色板"), s.local("Click any ANSI swatch to customize its hex color.", "点击任意 ANSI 色块即可自定义十六进制颜色。"), 96, 28, false);
    if (!ansi_head.intersect(p.view).isEmpty() and try l.settingsGlassButton(c, id("terminal.ansi.toggle"), ansi_head, if (s.terminal_ansi_open) s.local("Hide", "收起") else s.local("Customize", "自定义"), .palette, true)) {
        s.terminal_ansi_open = !s.terminal_ansi_open;
        c.requestFrame();
    }
    // Always display compact 2x8 ANSI color swatch strip
    for (0..2) |row_i| {
        const sr = p.row(24);
        if (sr.intersect(p.view).isEmpty()) continue;
        for (0..8) |col_i| {
            const idx = row_i * 8 + col_i;
            const cell = l.column(sr, col_i, 8, 4);
            const rgb = savedAnsi(raw, idx);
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
    if (s.terminal_ansi_open) {
        const idx = s.terminal_ansi_edit_idx orelse 0;
        const cur_rgb = savedAnsi(raw, idx);
        const aed = try s.editor(id("terminal.ansi.hex"), try formatHex(f, cur_rgb), false);
        const er = p.row(30);
        if (!er.intersect(p.view).isEmpty()) {
            const lbl_w: f32 = 96;
            try c.label(rect(er.x, er.y, lbl_w, 30), try f.fmt("{d}: {s}", .{ idx, ansi_names[idx] }), 12, c.palette.text_muted, false);
            const inp = try w.textInput(c, id("terminal.ansi.hex"), rect(er.x + lbl_w + 4, er.y, @max(60, er.w - lbl_w - 78), 30), aed, .{ .placeholder = "#RRGGBB", .font = .{ .px = 12, .mono = true } });
            const apply = try l.glassButton(c, id("terminal.ansi.apply"), rect(er.right() - 68, er.y + 1, 68, 28), s.local("Apply", "应用"), null, l.parseHexRgb(aed.text()) != null);
            if (inp.submitted or apply) {
                if (l.parseHexRgb(aed.text())) |parsed| {
                    v.ansi_index = @intCast(idx);
                    v.ansi_color = parsed;
                    changed = true;
                }
            }
        }
    }

    if (try p.toggle(id("cli.mode"), s.local("CLI mode", "CLI 模式"), v.cli_mode)) |next| {
        v.cli_mode = next;
        changed = true;
    }

    // Reset to defaults button
    const reset_r = p.row(30);
    if (!reset_r.intersect(p.view).isEmpty() and try l.settingsGlassButton(c, id("terminal.reset"), reset_r, s.local("Reset terminal appearance", "恢复默认终端外观"), .rotate_ccw, true)) {
        s.terminal_preview_transparency = null;
        s.terminal_cursor_opacity = null;
        s.terminal_ansi_edit_idx = null;
        try f.emit(.{ .set_terminal = .{ .cli_mode = v.cli_mode, .reset_defaults = true } });
        return;
    }

    if (changed) try f.emit(.{ .set_terminal = v });
}
