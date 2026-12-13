const std = @import("std");
const core = @import("core");
const ctx = @import("widget_context.zig");
const fonts = @import("text.zig");
const draw = @import("scene.zig");
const overlays = @import("widget_overlays.zig");
const theme = ctx.theme;
const Editor = core.editor_core.EditorCore;
const C = ctx.UiContext;
pub const Options = struct {
    placeholder: []const u8 = "",
    font: fonts.FontSpec = .{ .px = 14 },
    read_only: bool = false,
    borderless: bool = false,
    password: bool = false,
    invalid: bool = false,
    /// Extra logical px reserved on the left for an inline leading icon (e.g. search/folder prefix).
    leading_inset: f32 = 0,
    /// Extra logical px reserved on the right for an inline trailing control (e.g. password eye icon).
    trailing_inset: f32 = 0,
    /// When > 0, indicates the surrounding container auto-grows up to this many visual lines
    /// on the next frame, so internal scroll_y stays pinned at 0 while lines <= auto_grow_lines.
    auto_grow_lines: usize = 0,
    /// Optional display text for a paste. The returned slice only needs to
    /// survive the current edit, so a caller can use the UI frame allocator.
    paste_text: ?*const fn (*C, []const u8) anyerror![]const u8 = null,
};
pub const Result = struct { changed: bool = false, submitted: bool = false, focused: bool = false, pasted_empty: bool = false, caret_screen_rect: ?draw.Rect = null };

const bullet_utf8 = "\xe2\x80\xa2"; // U+2022 '•'

fn countCodepoints(s: []const u8) usize {
    var n: usize = 0;
    for (s) |b| {
        if ((b & 0xC0) != 0x80) n += 1;
    }
    return n;
}

fn maskTextAlloc(a: std.mem.Allocator, s: []const u8) ![]u8 {
    const n = countCodepoints(s);
    const out = try a.alloc(u8, n * bullet_utf8.len);
    for (0..n) |i| @memcpy(out[i * bullet_utf8.len ..][0..bullet_utf8.len], bullet_utf8);
    return out;
}

fn realToMaskedByte(s: []const u8, real_byte: usize) usize {
    return countCodepoints(s[0..@min(real_byte, s.len)]) * bullet_utf8.len;
}

fn maskedToRealByte(s: []const u8, masked_byte: usize) usize {
    const target_cp = masked_byte / bullet_utf8.len;
    var cp: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (cp == target_cp) return i;
        const step = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        i = @min(s.len, i + step);
        cp += 1;
    }
    return s.len;
}

fn glassFieldFill(pal: theme.Palette, active: bool) theme.Color {
    const white = theme.hex(0xffffff);
    const base = if (pal.dark)
        (if (pal.surface[3] >= 0.78) pal.surface else theme.mix(pal.panel_opaque, white, 0.06))
    else if (pal.surface_raised[3] >= 0.78)
        pal.surface_raised
    else
        white;
    const base_alpha: f32 = if (pal.dark) (if (active) 0.64 else 0.48) else (if (active) 0.84 else 0.64);
    return theme.withAlpha(base, theme.glassTint(base_alpha, pal.glass_level));
}

fn glassFieldBorder(pal: theme.Palette, hovered: bool, focused: bool, invalid: bool) theme.Color {
    if (invalid) return theme.withAlpha(pal.danger, 0.80);
    if (focused) return theme.withAlpha(pal.accent, 0.75);
    if (hovered) return pal.border_strong;
    if (pal.glass_level <= 0.005) return pal.border;
    const white = theme.hex(0xffffff);
    if (pal.dark) return theme.mix(pal.border, theme.withAlpha(white, 0.24), 0.34);
    return theme.mix(pal.border, theme.withAlpha(white, 0.78), 0.38);
}
fn rowFor(layout: fonts.Layout, byte: usize) usize {
    var row = layout.lines.items.len - 1;
    while (row > 0 and layout.lines.items[row].from > byte) row -= 1;
    return row;
}
const StableMetrics = struct { ascent: f32, descent: f32, line_height: f32 };
fn stableMetrics(c: *C, font: fonts.FontSpec) !StableMetrics {
    var spec = font;
    spec.px *= c.scale;
    // Probe both Latin and CJK so switching between placeholder, ASCII/Pinyin preedit,
    // and committed CJK text never shifts the editor baseline or line height vertically.
    var probe = try c.text.shapeSingleLine("M永", spec);
    defer probe.deinit();
    const lh = @ceil(@max(probe.line_height, probe.ascent + probe.descent));
    const lead = @floor(@max(0, lh - (probe.ascent + probe.descent)) * 0.5);
    return .{
        .ascent = @round(probe.ascent + lead),
        .descent = probe.descent,
        .line_height = lh,
    };
}
fn textLayout(c: *C, s: []const u8, o: Options, width: f32, multi: bool) !fonts.Layout {
    var spec = o.font;
    spec.px *= c.scale;
    var l = try c.text.layoutLines(c.temp(), s, spec, if (multi) @max(1, width) else 0, if (multi) .word else .none, false);
    if (stableMetrics(c, o.font)) |m| {
        l.metrics.ascent = m.ascent;
        l.metrics.descent = m.descent;
        l.line_height = m.line_height;
        l.metrics.height = m.line_height * draw.number(l.lines.items.len);
    } else |_| {}
    return l;
}
pub const ContentMetrics = struct {
    lines: usize,
    line_height: f32,

    pub fn height(metrics: ContentMetrics, min_lines: usize, max_lines: usize) f32 {
        return draw.number(std.math.clamp(metrics.lines, min_lines, max_lines)) * metrics.line_height;
    }
};
pub fn measureContent(c: *C, e: *const Editor, o: Options, inner_width_dip: f32) ContentMetrics {
    const composition = e.composition();
    const document = e.text();
    const display = if (composition) |p|
        std.mem.concat(c.temp(), u8, &.{ document[0..p.range.start], p.preedit, document[p.range.end..] }) catch document
    else
        document;
    var l = textLayout(c, display, o, @max(1, inner_width_dip) * c.scale, true) catch return .{ .lines = 1, .line_height = @ceil(o.font.px * 1.4) };
    defer l.deinit();
    return .{ .lines = l.lines.items.len, .line_height = @max(1, l.line_height / c.scale) };
}
pub fn measureContentHeight(c: *C, e: *const Editor, o: Options, inner_width_dip: f32, min_lines: usize, max_lines: usize) f32 {
    return measureContent(c, e, o, inner_width_dip).height(min_lines, max_lines);
}
fn originY(q: draw.Rect, l: fonts.Layout, multi: bool, scroll: f32) f32 {
    return @round(q[1] + if (multi) -scroll else (q[3] - l.line_height) / 2);
}
fn pointerEdit(c: *C, e: *Editor, p: ctx.Point, q: draw.Rect, o: Options, multi: bool, hscroll: f32, clicks: usize, extend: bool) !void {
    const raw = e.text();
    const shown = if (o.password) try maskTextAlloc(c.temp(), raw) else raw;
    var l = try textLayout(c, shown, o, q[2], multi);
    defer l.deinit();
    const y = p.y * c.scale - originY(q, l, multi, e.scroll_y * c.scale);
    const row: usize = @intFromFloat(std.math.clamp(@floor(y / l.line_height), 0, draw.number(l.lines.items.len - 1)));
    const at_shown = l.caretIndexForX(row, p.x * c.scale - q[0] + hscroll * c.scale);
    const at = if (o.password) maskedToRealByte(raw, at_shown) else at_shown;
    e.click(at, clicks, extend);
}
fn countClicks(state: *ctx.Memory, p: ctx.Point, now_sec: f64) usize {
    const now_ms: u64 = @as(u64, @intFromFloat(@max(0, now_sec) * 1000)) + 1;
    const repeat = state.last_click_ms != 0 and
        now_ms > state.last_click_ms and
        (now_ms - state.last_click_ms) < 400 and
        @abs(p.x - state.last_click_x) <= 6 and
        @abs(p.y - state.last_click_y) <= 6;
    state.click_count = if (repeat) (state.click_count % 3) + 1 else 1;
    state.last_click_ms = now_ms;
    state.last_click_x = p.x;
    state.last_click_y = p.y;
    return state.click_count;
}
fn writeClipboard(c: *C, s: []const u8) !bool {
    if (c.clipboard) |cb| try cb.write(cb.context, s) else if (c.window) |win| try win.clipboardWrite(s) else return false;
    return true;
}
fn readClipboard(c: *C) !?[]u8 {
    if (c.clipboard) |cb| return try cb.read(cb.context, c.a);
    if (c.window) |win| return try win.clipboardRead(c.a);
    return null;
}
fn pasteClipboard(c: *C, e: *Editor, o: Options) !bool {
    const text = (readClipboard(c) catch null) orelse return false;
    defer c.a.free(text);
    if (text.len == 0) return false;
    try e.paste(if (o.paste_text) |transform| try transform(c, text) else text);
    return true;
}

fn keyEdit(c: *C, e: *Editor, k: ctx.Key, mods: ctx.Mods, o: Options, multi: bool, width: f32, result: *Result) !void {
    if (e.composition() != null) {
        if (k == .escape) e.imeCancel();
        return;
    }
    if (mods.primary()) switch (k) {
        .a => return e.selectAll(),
        .c, .x => {
            if (!o.password and e.hasSelection() and (writeClipboard(c, e.selectedText()) catch false) and k == .x and !o.read_only) try e.deleteForward();
            return;
        },
        .v => {
            if (!o.read_only and !try pasteClipboard(c, e, o)) result.pasted_empty = true;
            return;
        },
        .z, .y => {
            if (!o.read_only) {
                if (k == .y or mods.shift) _ = try e.redo() else _ = try e.undo();
            }
            return;
        },
        else => {},
    };
    const is_mac = @import("builtin").os.tag == .macos;
    const word_mod = if (is_mac) mods.alt or mods.ctrl else mods.ctrl;
    switch (k) {
        .left => if (is_mac and mods.super) e.moveLineStart(mods.shift) else if (word_mod) e.moveWordLeft(mods.shift) else e.moveLeft(mods.shift),
        .right => if (is_mac and mods.super) e.moveLineEnd(mods.shift) else if (word_mod) e.moveWordRight(mods.shift) else e.moveRight(mods.shift),
        .home => if (mods.primary()) e.moveDocStart(mods.shift) else e.moveLineStart(mods.shift),
        .end => if (mods.primary()) e.moveDocEnd(mods.shift) else e.moveLineEnd(mods.shift),
        .up, .down => {
            if (is_mac and mods.super) {
                if (k == .up) e.moveDocStart(mods.shift) else e.moveDocEnd(mods.shift);
                return;
            }
            var l = try textLayout(c, e.text(), o, width, multi);
            defer l.deinit();
            const from = rowFor(l, e.caret);
            const to = if (k == .up) from -| 1 else @min(from + 1, l.lines.items.len - 1);
            const at = l.caretIndexForX(to, l.xForCaretIndex(from, e.caret));
            e.setSelection(if (mods.shift) e.anchor else at, at);
        },
        .enter => if (!multi) {
            result.submitted = true;
        } else if (!o.read_only) try e.insertNewline(),
        .backspace => if (!o.read_only) {
            if (word_mod) try e.deleteWordBack() else try e.backspace();
        },
        .delete => if (!o.read_only) {
            if (word_mod) try e.deleteWordForward() else try e.deleteForward();
        },
        else => {},
    }
}
fn marks(c: *C, l: fonts.Layout, start: usize, end: usize, x: f32, y: f32, underline: bool) !void {
    const blocks = try l.selectionRects(c.temp(), start, end);
    for (blocks) |block| {
        var q = block;
        q[0] += x;
        q[1] += y;
        if (underline) {
            q[1] += q[3] - 2 * c.scale;
            q[3] = @max(1, c.scale);
            c.preedit_underlines += 1;
        }
        try c.scene.box(q, 0, if (underline) c.palette.accent else c.palette.selection_bg);
    }
}

pub const EditMenuOutcome = struct {
    changed: bool = false,
    pasted_empty: bool = false,
};

/// Shared localized Liquid Glass edit context menu (Undo | Cut, Copy, Paste, Delete | Select all),
/// matching MyGo `EditItems` layout across all text inputs, text areas, and the workspace code editor.
pub fn paintEditContextMenu(
    c: *C,
    menu_id: u64,
    anchor: ctx.Rect,
    e: *Editor,
    read_only: bool,
    open: *bool,
    opened_this_frame: bool,
) !EditMenuOutcome {
    return editMenu(c, menu_id, anchor, e, .{ .read_only = read_only }, open, opened_this_frame);
}

fn editMenu(c: *C, menu_id: u64, anchor: ctx.Rect, e: *Editor, o: Options, open: *bool, opened_this_frame: bool) !EditMenuOutcome {
    const read_only = o.read_only;
    var outcome = EditMenuOutcome{};
    if (!open.* and !overlays.popoverMounted(c, menu_id)) return outcome;

    const zh = c.is_zh;
    const has_sel = e.hasSelection();
    const has_text = e.text().len > 0;
    const Action = enum { undo, cut, copy, paste, delete, select_all };
    var items_buf: [6]overlays.RichMenuItem = undefined;
    var actions_buf: [6]Action = undefined;
    var count: usize = 0;

    if (!read_only) {
        items_buf[count] = .{ .label = if (zh) "撤销" else "Undo", .enabled = e.canUndo() };
        actions_buf[count] = .undo;
        count += 1;

        items_buf[count] = .{ .label = if (zh) "剪切" else "Cut", .enabled = has_sel, .separator_before = true };
        actions_buf[count] = .cut;
        count += 1;

        items_buf[count] = .{ .label = if (zh) "复制" else "Copy", .enabled = has_sel };
        actions_buf[count] = .copy;
        count += 1;

        items_buf[count] = .{ .label = if (zh) "粘贴" else "Paste", .enabled = true };
        actions_buf[count] = .paste;
        count += 1;

        items_buf[count] = .{ .label = if (zh) "删除" else "Delete", .enabled = has_sel };
        actions_buf[count] = .delete;
        count += 1;

        items_buf[count] = .{ .label = if (zh) "全选" else "Select all", .enabled = has_text, .separator_before = true };
        actions_buf[count] = .select_all;
        count += 1;
    } else {
        items_buf[count] = .{ .label = if (zh) "复制" else "Copy", .enabled = has_sel };
        actions_buf[count] = .copy;
        count += 1;

        items_buf[count] = .{ .label = if (zh) "全选" else "Select all", .enabled = has_text, .separator_before = true };
        actions_buf[count] = .select_all;
        count += 1;
    }

    const pick = try overlays.richContextMenu(c, menu_id, anchor, items_buf[0..count], open, .{
        .min_width = if (zh) 144 else 156,
        .opened_this_frame = opened_this_frame,
    });
    if (pick.changed and pick.index < count) {
        const prev_hash = std.hash.Wyhash.hash(0, e.text());
        switch (actions_buf[pick.index]) {
            .undo => _ = try e.undo(),
            .cut => if (e.hasSelection() and (writeClipboard(c, e.selectedText()) catch false)) try e.deleteForward(),
            .copy => if (e.hasSelection()) {
                _ = writeClipboard(c, e.selectedText()) catch false;
            },
            .paste => {
                outcome.pasted_empty = !try pasteClipboard(c, e, o);
            },
            .delete => if (e.hasSelection()) try e.deleteForward(),
            .select_all => e.selectAll(),
        }
        if (std.hash.Wyhash.hash(0, e.text()) != prev_hash) outcome.changed = true;
        c.requestFrame();
    }
    return outcome;
}

fn editor(c: *C, id: u64, r: ctx.Rect, e: *Editor, o: Options, multi: bool) !Result {
    const pad_y: f32 = if (multi) 8 else if (o.borderless) 0 else 1;
    const pad_x: f32 = if (o.borderless) 8 else 10;
    const clip = r.inset(.{ .left = pad_x + o.leading_inset, .right = pad_x + o.trailing_inset, .top = pad_y, .bottom = pad_y });
    const q = c.pixels(clip);
    const old_wheel = c.layer.wheel;
    if (multi) c.layer.wheel = id;
    defer c.layer.wheel = old_wheel;
    try c.region(id, r, true, .text);
    var result = Result{ .focused = c.layout.focused == id };
    const state = try c.memory(id);
    e.options.multiline = multi;
    e.setTime(@intFromFloat(@max(0, c.now) * 1000));
    var before: ?u64 = null;
    var had_interaction = false;
    var wheel_scrolled = false;
    var keyboard_context_open = false;
    for (c.events.items) |event| if (event.target == id) {
        if (before == null) before = std.hash.Wyhash.hash(0, e.text());
        switch (event.input) {
            .down => |p| {
                had_interaction = true;
                state.ctx_menu_open = false;
                const clicks = countClicks(state, p, c.now);
                try pointerEdit(c, e, p, q, o, multi, state.scroll_x, clicks, clicks == 1 and c.shift_down);
            },
            .scroll => |s| if (multi) {
                e.scroll_y = @max(0, e.scroll_y + s.dy);
                wheel_scrolled = true;
                c.requestFrame();
            },
            .context => |p| {
                _ = c.layout.setFocus(id);
                result.focused = c.layout.focused == id;
                state.ctx_menu_open = true;
                state.ctx_menu_x = p.x;
                state.ctx_menu_y = p.y;
                state.ctx_menu_opened_serial = c.serial;
                c.requestFrame();
            },
            .move => |p| if (event.dragging) {
                had_interaction = true;
                try pointerEdit(c, e, p, q, o, multi, state.scroll_x, 1, true);
            },
            .key => |k| {
                had_interaction = true;
                if (k.code == .context_menu or (k.code == .f10 and k.mods.shift and !k.mods.ctrl and !k.mods.alt and !k.mods.super)) {
                    keyboard_context_open = true;
                    continue;
                }
                if (k.code == .escape) state.ctx_menu_open = false;
                try keyEdit(c, e, k.code, k.mods, o, multi, q[2], &result);
            },
            .text => |s| if (!o.read_only and e.composition() == null) {
                had_interaction = true;
                try e.insertText(s);
            },
            .preedit => |p| if (!o.read_only) {
                had_interaction = true;
                try e.imeUpdate(p.bytes, p.caret);
            },
            .commit => |s| if (!o.read_only) {
                had_interaction = true;
                try e.imeCommit(s);
            },
            .cancel_ime, .blur => e.imeCancel(),
            else => {},
        }
    };
    if (!result.focused) {
        e.imeCancel();
        _ = try c.caretBlink(id, false, 0, false, false);
    }
    if (before) |hash| result.changed = hash != std.hash.Wyhash.hash(0, e.text());
    if (!o.borderless) {
        const hovered = !o.read_only and (c.hovered == id or (o.trailing_inset > 0 and r.contains(c.pointer) and c.layer.clip.contains(c.pointer)));
        const focused_ring = !o.read_only and result.focused;
        const fill = glassFieldFill(c.palette, hovered or focused_ring);
        const edge = glassFieldBorder(c.palette, hovered, focused_ring, o.invalid);
        if (focused_ring) {
            const ring_col = if (o.invalid) theme.withAlpha(c.palette.danger, 0.15) else theme.withAlpha(c.palette.accent, 0.15);
            try c.border(r.inset(.all(-2)), 10, @splat(0), ring_col, 2);
        }
        try c.border(r, 8, fill, edge, 1);
    }
    if (clip.isEmpty()) return result;
    try c.scene.pushClip(q, 0);
    defer c.scene.popClip() catch unreachable;
    const composition = e.composition();
    const document = e.text();
    const raw_display = if (composition) |p| try std.mem.concat(c.temp(), u8, &.{ document[0..p.range.start], p.preedit, document[p.range.end..] }) else document;
    const display = if (o.password) try maskTextAlloc(c.temp(), raw_display) else raw_display;
    var l = try textLayout(c, display, o, q[2], multi);
    defer l.deinit();
    const raw_caret = if (composition) |p| p.range.start + p.caret_utf8_offset else e.caret;
    const caret = if (o.password) realToMaskedByte(raw_display, raw_caret) else raw_caret;
    const row = rowFor(l, caret);
    const cx = l.xForCaretIndex(row, caret);
    const cy = draw.number(row) * l.line_height;
    const caret_w = @max(1, @round(1.5 * c.scale));
    if (multi) {
        const content_h = draw.number(l.lines.items.len) * l.line_height / c.scale;
        const max_scroll = if (o.auto_grow_lines > 0 and l.lines.items.len <= o.auto_grow_lines)
            0
        else
            @max(0, content_h - q[3] / c.scale);
        if (wheel_scrolled) {
            e.scroll_y = std.math.clamp(e.scroll_y, 0, max_scroll);
        } else if (had_interaction or result.changed) {
            e.scroll_y = std.math.clamp(e.scroll_y, @max(0, (cy - @max(0, q[3] - l.line_height)) / c.scale), cy / c.scale);
            e.scroll_y = std.math.clamp(e.scroll_y, 0, max_scroll);
        } else {
            e.scroll_y = std.math.clamp(e.scroll_y, 0, max_scroll);
        }
        (try c.memory(id)).scroll_x = 0;
    } else {
        const mem = try c.memory(id);
        mem.scroll_x = std.math.clamp(mem.scroll_x, @max(0, (cx - @max(0, q[2] - caret_w)) / c.scale), cx / c.scale);
        e.scroll_y = 0;
    }
    const x = q[0] - (try c.memory(id)).scroll_x * c.scale;
    const y = originY(q, l, multi, e.scroll_y * c.scale);
    if (composition == null and e.hasSelection()) {
        const range = e.selectionRange();
        const sel_start = if (o.password) realToMaskedByte(raw_display, range.start) else range.start;
        const sel_end = if (o.password) realToMaskedByte(raw_display, range.end) else range.end;
        try marks(c, l, sel_start, sel_end, x, y, false);
    }
    var caret_y = y + cy;
    var caret_h = l.line_height;
    if (display.len == 0 and o.placeholder.len > 0) {
        var placeholder = try textLayout(c, o.placeholder, o, q[2], multi);
        defer placeholder.deinit();
        const py = originY(q, placeholder, multi, 0);
        try placeholder.emitGlyphs(c.scene, x, py, c.palette.text_subtle);
        caret_y = py;
        caret_h = @max(l.line_height, placeholder.line_height);
    } else try l.emitGlyphs(c.scene, x, y, c.palette.text);
    if (composition) |p| {
        const pre_start = if (o.password) realToMaskedByte(raw_display, p.range.start) else p.range.start;
        const pre_end = if (o.password) realToMaskedByte(raw_display, p.range.start + p.preedit.len) else p.range.start + p.preedit.len;
        try marks(c, l, pre_start, pre_end, x, y, true);
    }
    if (result.focused) {
        const caret_rect = draw.Rect{ x + cx, caret_y, caret_w, caret_h };
        c.setImeCaret(id, caret_rect, .{ .password = o.password, .multiline = multi, .read_only = o.read_only });
        result.caret_screen_rect = caret_rect;
        const show_caret = try c.caretBlink(id, true, caret, had_interaction or result.changed, composition != null);
        if (show_caret and (composition != null or !e.hasSelection())) {
            try c.scene.box(caret_rect, 0, c.palette.accent);
        }
    }
    if (keyboard_context_open) {
        const mem = try c.memory(id);
        mem.ctx_menu_open = true;
        mem.ctx_menu_x = std.math.clamp((x + cx) / c.scale, r.x + 8, r.right() - 8);
        mem.ctx_menu_y = std.math.clamp((caret_y + caret_h) / c.scale, r.y + 4, r.bottom());
        mem.ctx_menu_opened_serial = c.serial;
        c.requestFrame();
    }
    const menu_id = ctx.childId(id, 0xCE71);
    const menu_mem = try c.memory(id);
    var ctx_menu_open = menu_mem.ctx_menu_open;
    const ctx_menu_x = menu_mem.ctx_menu_x;
    const ctx_menu_y = menu_mem.ctx_menu_y;
    const opened_now = menu_mem.ctx_menu_opened_serial == c.serial;
    const menu_outcome = try editMenu(c, menu_id, ctx.rect(ctx_menu_x, ctx_menu_y, 1, 1), e, o, &ctx_menu_open, opened_now);
    if (menu_outcome.changed) result.changed = true;
    if (menu_outcome.pasted_empty) result.pasted_empty = true;
    (try c.memory(id)).ctx_menu_open = ctx_menu_open;
    return result;
}
pub fn textInput(c: *C, id: u64, r: ctx.Rect, e: *Editor, o: Options) !Result {
    return editor(c, id, r, e, o, false);
}
pub fn textArea(c: *C, id: u64, r: ctx.Rect, e: *Editor, o: Options) !Result {
    return editor(c, id, r, e, o, true);
}
