const std = @import("std");
const ui = @import("ui");
const w = ui.widgets;
const m = @import("mod.zig");
const l = @import("controls.zig");
const rect = w.rect;
const id = m.id;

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

fn savedColor(raw: ?std.json.Value, key: m.Str, fallback: w.Color) w.Color {
    const obj = raw orelse return fallback;
    if (obj != .object) return fallback;
    const value = obj.object.get(key) orelse return fallback;
    if (value != .object) return fallback;
    var rgba: [4]u8 = undefined;
    for ([_]m.Str{ "R", "G", "B", "A" }, &rgba) |channel, *out| {
        const n = value.object.get(channel) orelse return fallback;
        if (n != .integer) return fallback;
        out.* = @intCast(std.math.clamp(n.integer, 0, 255));
    }
    return if (rgba[3] == 0) fallback else ui.theme.rgb(rgba[0], rgba[1], rgba[2]);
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
    const cursor_opacity = percentage(raw, "CursorOpacity", if (m.equal(v.cursor, "bar") or m.equal(v.cursor, "underline")) 100 else 40);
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
    if (try p.toggle(id("cli.mode"), s.local("CLI mode", "CLI 模式"), v.cli_mode)) |next| {
        v.cli_mode = next;
        changed = true;
    }
    if (changed) try f.emit(.{ .set_terminal = v });
}
