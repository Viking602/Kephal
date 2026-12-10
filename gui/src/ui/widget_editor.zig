const std = @import("std");
const core = @import("core");
const ctx = @import("widget_context.zig");
const fonts = @import("text.zig");
const draw = @import("scene.zig");
const overlays = @import("widget_overlays.zig");
const theme = ctx.theme;
const Editor = core.editor_core.EditorCore;
const C = ctx.UiContext;
pub const Options = struct { placeholder: []const u8 = "", font: fonts.FontSpec = .{ .px = 14 }, read_only: bool = false, borderless: bool = false };
pub const Result = struct { changed: bool = false, submitted: bool = false, focused: bool = false, caret_screen_rect: ?draw.Rect = null };
fn rowFor(layout: fonts.Layout, byte: usize) usize {
    var row = layout.lines.items.len - 1;
    while (row > 0 and layout.lines.items[row].from > byte) row -= 1;
    return row;
}
fn textLayout(c: *C, s: []const u8, o: Options, width: f32, multi: bool) !fonts.Layout {
    var spec = o.font;
    spec.px *= c.scale;
    return c.text.layoutLines(c.temp(), s, spec, if (multi) @max(1, width) else 0, if (multi) .word else .none, false);
}
fn originY(q: draw.Rect, l: fonts.Layout, multi: bool, scroll: f32) f32 {
    return q[1] + if (multi) -scroll else (q[3] - l.line_height) / 2;
}
fn pointerEdit(c: *C, e: *Editor, p: ctx.Point, q: draw.Rect, o: Options, multi: bool, hscroll: f32, extend: bool) !void {
    var l = try textLayout(c, e.text(), o, q[2], multi);
    defer l.deinit();
    const y = p.y * c.scale - originY(q, l, multi, e.scroll_y * c.scale);
    const row: usize = @intFromFloat(std.math.clamp(@floor(y / l.line_height), 0, draw.number(l.lines.items.len - 1)));
    const at = l.caretIndexForX(row, p.x * c.scale - q[0] + hscroll * c.scale);
    e.click(at, 1, extend);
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
fn keyEdit(c: *C, e: *Editor, k: ctx.Key, mods: ctx.Mods, o: Options, multi: bool, width: f32, result: *Result) !void {
    if (e.composition() != null) {
        if (k == .escape) e.imeCancel();
        return;
    }
    if (mods.primary()) switch (k) {
        .a => return e.selectAll(),
        .c, .x => {
            if (e.hasSelection() and try writeClipboard(c, e.selectedText()) and k == .x and !o.read_only) try e.deleteForward();
            return;
        },
        .v => {
            if (!o.read_only) if (try readClipboard(c)) |s| {
                defer c.a.free(s);
                try e.paste(s);
            };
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
        try c.scene.box(q, 0, if (underline) c.palette.accent else ctx.theme.withAlpha(c.palette.accent_fill, 0.36));
    }
}
fn editor(c: *C, id: u64, r: ctx.Rect, e: *Editor, o: Options, multi: bool) !Result {
    const pad_y: f32 = if (multi) 4 else if (o.borderless) 0 else 1;
    const clip = r.inset(.symmetric(8, pad_y));
    const q = c.pixels(clip);
    try c.region(id, r, true, .text);
    var result = Result{ .focused = c.layout.focused == id };
    const state = try c.memory(id);
    e.options.multiline = multi;
    e.setTime(@intFromFloat(@max(0, c.now) * 1000));
    var before: ?u64 = null;
    var had_interaction = false;
    for (c.events.items) |event| if (event.target == id) {
        if (before == null) before = std.hash.Wyhash.hash(0, e.text());
        switch (event.input) {
            .down => |p| {
                had_interaction = true;
                state.ctx_menu_open = false;
                try pointerEdit(c, e, p, q, o, multi, state.scroll_x, false);
            },
            .context => |p| {
                state.ctx_menu_open = true;
                state.ctx_menu_x = p.x;
                state.ctx_menu_y = p.y;
                c.requestFrame();
            },
            .move => |p| if (event.dragging) {
                had_interaction = true;
                try pointerEdit(c, e, p, q, o, multi, state.scroll_x, true);
            },
            .key => |k| {
                had_interaction = true;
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
    if (!o.borderless) try c.border(r, 8, if (c.hovered == id) c.palette.surface_hover else c.palette.surface, if (result.focused) c.palette.accent else c.palette.border, 1);
    if (clip.isEmpty()) return result;
    try c.scene.pushClip(q, 0);
    defer c.scene.popClip() catch unreachable;
    const composition = e.composition();
    const document = e.text();
    const display = if (composition) |p| try std.mem.concat(c.temp(), u8, &.{ document[0..p.range.start], p.preedit, document[p.range.end..] }) else document;
    var l = try textLayout(c, display, o, q[2], multi);
    defer l.deinit();
    const caret = if (composition) |p| p.range.start + p.caret_utf8_offset else e.caret;
    const row = rowFor(l, caret);
    const cx = l.xForCaretIndex(row, caret);
    const cy = draw.number(row) * l.line_height;
    const caret_w = @max(1, @round(1.5 * c.scale));
    if (multi) {
        e.scroll_y = std.math.clamp(e.scroll_y, @max(0, (cy - @max(0, q[3] - l.line_height)) / c.scale), cy / c.scale);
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
        try marks(c, l, range.start, range.end, x, y, false);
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
    if (composition) |p| try marks(c, l, p.range.start, p.range.start + p.preedit.len, x, y, true);
    if (result.focused) {
        const caret_rect = draw.Rect{ x + cx, caret_y, caret_w, caret_h };
        c.caret_screen_rect = caret_rect;
        result.caret_screen_rect = caret_rect;
        const show_caret = try c.caretBlink(id, true, caret, had_interaction or result.changed, composition != null);
        if (show_caret and (composition != null or !e.hasSelection())) {
            try c.scene.box(caret_rect, 0, c.palette.accent);
        }
    }
    const menu_id = ctx.childId(id, 0xCE71);
    const menu_mem = try c.memory(id);
    var ctx_menu_open = menu_mem.ctx_menu_open;
    const ctx_menu_x = menu_mem.ctx_menu_x;
    const ctx_menu_y = menu_mem.ctx_menu_y;
    if (ctx_menu_open or overlays.popoverMounted(c, menu_id)) {
        const anchor = ctx.rect(ctx_menu_x, ctx_menu_y, 1, 1);
        const MenuAction = enum { cut, copy, paste, select_all, undo, redo };
        const Item = struct { label: []const u8, shortcut: []const u8, action: MenuAction, enabled: bool };
        const is_mac = @import("builtin").os.tag == .macos;
        const has_sel = e.hasSelection();
        const items = [_]Item{
            .{ .label = "Cut", .shortcut = if (is_mac) "⌘X" else "Ctrl+X", .action = .cut, .enabled = has_sel and !o.read_only },
            .{ .label = "Copy", .shortcut = if (is_mac) "⌘C" else "Ctrl+C", .action = .copy, .enabled = has_sel },
            .{ .label = "Paste", .shortcut = if (is_mac) "⌘V" else "Ctrl+V", .action = .paste, .enabled = !o.read_only },
            .{ .label = "Select All", .shortcut = if (is_mac) "⌘A" else "Ctrl+A", .action = .select_all, .enabled = e.text().len > 0 },
            .{ .label = "Undo", .shortcut = if (is_mac) "⌘Z" else "Ctrl+Z", .action = .undo, .enabled = !o.read_only },
            .{ .label = "Redo", .shortcut = if (is_mac) "⇧⌘Z" else "Ctrl+Y", .action = .redo, .enabled = !o.read_only },
        };
        const StateBox = struct {
            var editor_ptr: *Editor = undefined;
            var open_ptr: *bool = undefined;
            var changed_ptr: *bool = undefined;
            var base_id: u64 = 0;
            var item_list: [6]Item = undefined;
            fn paint(ui_c: *C, pr: ctx.Rect) anyerror!void {
                var active_row: ?ctx.Rect = null;
                var hits: [6]ctx.Interaction = undefined;
                var py = pr.y + 5;
                for (item_list, 0..) |it, idx| {
                    const menu_row = ctx.rect(pr.x + 5, py, pr.w - 10, 28);
                    hits[idx] = try ui_c.control(ctx.childId(base_id, idx + 1), menu_row, it.enabled);
                    if (it.enabled and (hits[idx].hovered or (hits[idx].focused and ui_c.focus_visible))) {
                        active_row = ctx.rect(5, py - pr.y, pr.w - 10, 28);
                    }
                    py += 28;
                }
                const hl = try ui_c.slidingHighlight(ctx.childId(base_id, std.math.maxInt(usize) - 4), active_row, ui_c.focus_visible);
                if (hl.alpha > 0.01 and !hl.r.isEmpty()) {
                    const hl_r = ctx.rect(pr.x + hl.r.x, pr.y + hl.r.y, hl.r.w, hl.r.h);
                    const hl_fill = theme.withAlpha(ui_c.palette.accent_surface, ui_c.palette.accent_surface[3] * hl.alpha);
                    const hl_rim = theme.withAlpha(ui_c.palette.accent, (if (ui_c.palette.dark) @as(f32, 0.26) else 0.22) * hl.alpha);
                    try ui_c.border(hl_r, 9, hl_fill, hl_rim, 1 / ui_c.scale);
                }
                py = pr.y + 5;
                for (item_list, 0..) |it, idx| {
                    const menu_row = ctx.rect(pr.x + 5, py, pr.w - 10, 28);
                    const hit = hits[idx];
                    const ink = if (it.enabled) ui_c.palette.text else ui_c.palette.text_subtle;
                    try ui_c.label(ctx.rect(menu_row.x + 8, menu_row.y, menu_row.w - 64, menu_row.h), it.label, 12.5, ink, false);
                    try ui_c.labelStyled(ctx.rect(menu_row.right() - 56, menu_row.y, 48, menu_row.h), it.shortcut, .{ .px = 11, .color = ui_c.palette.text_subtle, .align_x = .right });
                    if (hit.clicked and it.enabled) {
                        const prev_hash = std.hash.Wyhash.hash(0, editor_ptr.text());
                        switch (it.action) {
                            .cut => if (editor_ptr.hasSelection() and try writeClipboard(ui_c, editor_ptr.selectedText())) try editor_ptr.deleteForward(),
                            .copy => if (editor_ptr.hasSelection()) {
                                _ = try writeClipboard(ui_c, editor_ptr.selectedText());
                            },
                            .paste => if (try readClipboard(ui_c)) |s| {
                                defer ui_c.a.free(s);
                                try editor_ptr.paste(s);
                            },
                            .select_all => editor_ptr.selectAll(),
                            .undo => _ = try editor_ptr.undo(),
                            .redo => _ = try editor_ptr.redo(),
                        }
                        if (std.hash.Wyhash.hash(0, editor_ptr.text()) != prev_hash) changed_ptr.* = true;
                        open_ptr.* = false;
                        ui_c.requestFrame();
                    }
                    py += 28;
                }
            }
        };
        StateBox.editor_ptr = e;
        StateBox.open_ptr = &ctx_menu_open;
        StateBox.changed_ptr = &result.changed;
        StateBox.base_id = menu_id;
        StateBox.item_list = items;
        _ = try overlays.popover(c, menu_id, anchor, .{ .w = 188, .h = @as(f32, @floatFromInt(items.len)) * 28 + 10, .radius = 14, .kind = @import("glass.zig").OverlayKind.dropdown }, &ctx_menu_open, StateBox.paint);
        (try c.memory(id)).ctx_menu_open = ctx_menu_open;
    }
    return result;
}
pub fn textInput(c: *C, id: u64, r: ctx.Rect, e: *Editor, o: Options) !Result {
    return editor(c, id, r, e, o, false);
}
pub fn textArea(c: *C, id: u64, r: ctx.Rect, e: *Editor, o: Options) !Result {
    return editor(c, id, r, e, o, true);
}
