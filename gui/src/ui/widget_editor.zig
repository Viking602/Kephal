const std = @import("std");
const core = @import("core");
const ctx = @import("widget_context.zig");
const fonts = @import("text.zig");
const draw = @import("scene.zig");
const overlays = @import("widget_overlays.zig");
const theme = ctx.theme;
const IconId = @import("icon_renderer.zig").IconId;
const Editor = core.editor_core.EditorCore;
const C = ctx.UiContext;
pub const InlineToken = struct {
    /// Byte range `[start, end)` in the underlying document string.
    start: usize,
    end: usize,
    /// Display text rendered in place of `source[start..end]`.
    label: []const u8,
    /// Optional leading icon rendered inline before `label`.
    icon: ?IconId = null,
    /// Tint color for both the icon and label text.
    color: theme.Color,
    /// Optional opaque payload (e.g. referenced thread ID) for read-only click actions.
    payload: []const u8 = "",
};

pub const MappedToken = struct {
    raw_start: usize,
    raw_end: usize,
    disp_start: usize,
    disp_label: usize,
    disp_end: usize,
    icon_lead_px: f32,
    icon_size_px: f32,
    token: InlineToken,
};

pub const TokenProjection = struct {
    mapped: []const MappedToken = &.{},
    font_px_scaled: f32 = 14,

    pub fn isEmpty(p: TokenProjection) bool {
        return p.mapped.len == 0;
    }

    pub fn rawToDisp(p: TokenProjection, raw_off: usize) usize {
        var raw_cur: usize = 0;
        var disp_cur: usize = 0;
        for (p.mapped) |m| {
            if (raw_off <= m.raw_start) return disp_cur + (raw_off - raw_cur);
            if (raw_off < m.raw_end) {
                return if (raw_off - m.raw_start < m.raw_end - raw_off) m.disp_start else m.disp_end;
            }
            raw_cur = m.raw_end;
            disp_cur = m.disp_end;
        }
        return disp_cur + (raw_off - raw_cur);
    }

    pub fn dispToRawAt(p: TokenProjection, layout: fonts.Layout, row: usize, x_px: f32, disp_off: usize) usize {
        var raw_cur: usize = 0;
        var disp_cur: usize = 0;
        for (p.mapped) |m| {
            if (disp_off <= m.disp_start) return raw_cur + (disp_off - disp_cur);
            if (disp_off < m.disp_end) {
                if (row < layout.lines.items.len) {
                    const line = layout.lines.items[row];
                    const lo = @max(m.disp_start, line.from);
                    const hi = @min(m.disp_end, line.to);
                    if (hi > lo) {
                        const left_x = layout.xForCaretIndex(row, lo);
                        const right_x = layout.xForCaretIndex(row, hi);
                        return if (x_px < (left_x + right_x) * 0.5) m.raw_start else m.raw_end;
                    }
                }
                return if (disp_off - m.disp_start < m.disp_end - disp_off) m.raw_start else m.raw_end;
            }
            raw_cur = m.raw_end;
            disp_cur = m.disp_end;
        }
        return raw_cur + (disp_off - disp_cur);
    }

    pub fn tokenAtVisual(p: TokenProjection, layout: fonts.Layout, row: usize, x_px: f32) ?MappedToken {
        if (row >= layout.lines.items.len) return null;
        const line = layout.lines.items[row];
        for (p.mapped) |m| {
            const lo = @max(m.disp_start, line.from);
            const hi = @min(m.disp_end, line.to);
            if (hi <= lo) continue;
            const left_x = layout.xForCaretIndex(row, lo) + if (lo == m.disp_start) m.icon_lead_px else 0;
            const right_x = layout.xForCaretIndex(row, hi);
            if (x_px >= left_x and x_px <= right_x) return m;
        }
        return null;
    }
};

pub const ProjectedLayout = struct {
    layout: fonts.Layout,
    proj: TokenProjection,
};

/// Build a wrapped text layout where each `InlineToken` replaces `source[t.start..t.end]`
/// with an optional leading icon placeholder plus its styled display label.
pub fn layoutProjectedTokens(
    c: *C,
    layout_alloc: std.mem.Allocator,
    source: []const u8,
    tokens: []const InlineToken,
    font: fonts.FontSpec,
    max_width_px: f32,
    wrap: fonts.Wrap,
) !ProjectedLayout {
    var base_spec = font;
    base_spec.px *= c.scale;
    if (tokens.len == 0) {
        return .{
            .layout = try c.text.layoutLines(layout_alloc, source, base_spec, max_width_px, wrap, false),
            .proj = .{ .font_px_scaled = base_spec.px },
        };
    }

    const ta = c.temp();
    var spans: std.ArrayList(fonts.InlineSpan) = .empty;
    var mapped: std.ArrayList(MappedToken) = .empty;
    const icon_size_px = @max(@round(8 * c.scale), @round(base_spec.px * 1.04));
    const icon_gap_px = @max(@round(2.5 * c.scale), @round(base_spec.px * 0.30));
    var title_spec = base_spec;
    if (title_spec.weight == .regular) title_spec.weight = .medium;

    var raw_cur: usize = 0;
    var disp_cur: usize = 0;
    for (tokens) |t| {
        if (t.start < raw_cur or t.start >= t.end or t.end > source.len or t.label.len == 0) continue;
        if (t.start > raw_cur) {
            const plain = source[raw_cur..t.start];
            try spans.append(ta, .{ .text = plain, .spec = base_spec });
            disp_cur += plain.len;
        }
        const need_lead = t.start > 0 and switch (source[t.start - 1]) {
            ' ', '\t', '\n', '\r' => false,
            else => true,
        };
        const icon_lead_px: f32 = if (need_lead) @round(base_spec.px * 0.26) else 0;
        const disp_start = disp_cur;
        if (t.icon != null) {
            try spans.append(ta, .{
                .text = "\u{FFFC}",
                .spec = base_spec,
                .color = t.color,
                .placeholder_advance = icon_lead_px + icon_size_px + icon_gap_px,
                .no_break = true,
                .keep_trailing = true,
                .break_before = true,
            });
            disp_cur += "\u{FFFC}".len;
        }
        const disp_label = disp_cur;
        try spans.append(ta, .{
            .text = t.label,
            .spec = title_spec,
            .color = t.color,
            .no_break = true,
            .keep_trailing = false,
            .break_before = t.icon == null,
        });
        disp_cur += t.label.len;
        try mapped.append(ta, .{
            .raw_start = t.start,
            .raw_end = t.end,
            .disp_start = disp_start,
            .disp_label = disp_label,
            .disp_end = disp_cur,
            .icon_lead_px = icon_lead_px,
            .icon_size_px = icon_size_px,
            .token = t,
        });
        raw_cur = t.end;
    }
    if (mapped.items.len == 0) {
        return .{
            .layout = try c.text.layoutLines(layout_alloc, source, base_spec, max_width_px, wrap, false),
            .proj = .{ .font_px_scaled = base_spec.px },
        };
    }
    if (raw_cur < source.len) {
        try spans.append(ta, .{ .text = source[raw_cur..], .spec = base_spec });
    }
    const layout = try c.text.layoutInlineLines(layout_alloc, spans.items, base_spec, max_width_px, wrap);
    return .{
        .layout = layout,
        .proj = .{ .mapped = mapped.items, .font_px_scaled = base_spec.px },
    };
}

pub fn paintProjectedTokenIcons(
    c: *C,
    layout: fonts.Layout,
    proj: TokenProjection,
    origin_x_px: f32,
    origin_y_px: f32,
    alpha: f32,
) !void {
    if (proj.mapped.len == 0) return;
    for (proj.mapped) |m| {
        const icon_id = m.token.icon orelse continue;
        for (layout.lines.items, 0..) |line, j| {
            if (m.disp_start < line.from or m.disp_start >= line.to) continue;
            for (layout.cells.items[line.first..line.end]) |cell| {
                if (cell.start != m.disp_start) continue;
                const baseline = @round(origin_y_px + layout.metrics.ascent + draw.number(j) * layout.line_height);
                const icon_x = @round(origin_x_px) + cell.x + m.icon_lead_px;
                const icon_y = @round(baseline - proj.font_px_scaled * 0.36 - m.icon_size_px * 0.5);
                const ink = if (alpha < 0.999) theme.withAlpha(m.token.color, m.token.color[3] * alpha) else m.token.color;
                try c.icon(icon_id, .{
                    .x = icon_x / c.scale,
                    .y = icon_y / c.scale,
                    .w = m.icon_size_px / c.scale,
                    .h = m.icon_size_px / c.scale,
                }, ink);
                break;
            }
            break;
        }
    }
}

pub fn projectedTokenRects(
    c: *C,
    layout: fonts.Layout,
    m: MappedToken,
    origin_x_px: f32,
    origin_y_px: f32,
) ![]const ctx.Rect {
    var out: std.ArrayList(ctx.Rect) = .empty;
    for (layout.lines.items, 0..) |line, j| {
        const lo = @max(m.disp_start, line.from);
        const hi = @min(m.disp_end, line.to);
        if (hi <= lo) continue;
        const left_px = layout.xForCaretIndex(j, lo) + if (lo == m.disp_start) m.icon_lead_px else 0;
        const right_px = layout.xForCaretIndex(j, hi);
        if (right_px <= left_px) continue;
        const line_top = origin_y_px + draw.number(j) * layout.line_height;
        try out.append(c.temp(), .{
            .x = (@round(origin_x_px) + left_px) / c.scale,
            .y = line_top / c.scale,
            .w = (right_px - left_px) / c.scale,
            .h = layout.line_height / c.scale,
        });
    }
    return out.items;
}

pub const Options = struct {
    placeholder: []const u8 = "",
    placeholder_color: ?theme.Color = null,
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
    /// Optional paste interceptor run before reading plain text from the clipboard.
    /// Returning true consumes the paste (e.g. attaching copied files or images).
    before_paste: ?*const fn (*C) anyerror!bool = null,
    /// Optional display text for a paste. The returned slice only needs to
    /// survive the current edit, so a caller can use the UI frame allocator.
    paste_text: ?*const fn (*C, []const u8) anyerror![]const u8 = null,
    /// Optional inline atomic token extractor (e.g. cross-session references).
    /// Returned slice is allocated on `c.temp()` and sorted by non-overlapping `[start, end)`.
    inline_tokens: ?*const fn (*C, []const u8) anyerror![]const InlineToken = null,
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
    return theme.withAlpha(base, theme.glassTint(base_alpha, @import("glass.zig").overlayPalette(pal).glass_level));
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
fn extractTokens(c: *C, source: []const u8, o: Options, exclude: ?[2]usize) ![]const InlineToken {
    if (o.password) return &.{};
    const getter = o.inline_tokens orelse return &.{};
    const raw = try getter(c, source);
    if (raw.len == 0) return &.{};
    const ex = exclude orelse return raw;
    var filtered: std.ArrayList(InlineToken) = .empty;
    for (raw) |t| {
        if (t.end > ex[0] and t.start < ex[1]) continue;
        try filtered.append(c.temp(), t);
    }
    return filtered.items;
}
fn tokenBefore(tokens: []const InlineToken, off: usize) ?InlineToken {
    for (tokens) |t| {
        if (t.start < off and off <= t.end) return t;
    }
    return null;
}
fn tokenAfter(tokens: []const InlineToken, off: usize) ?InlineToken {
    for (tokens) |t| {
        if (t.start <= off and off < t.end) return t;
    }
    return null;
}
fn tokenInterior(tokens: []const InlineToken, off: usize) ?InlineToken {
    for (tokens) |t| {
        if (t.start < off and off < t.end) return t;
    }
    return null;
}
fn expandSelectionToTokens(e: *Editor, tokens: []const InlineToken) void {
    if (tokens.len == 0 or !e.hasSelection()) return;
    const range = e.selectionRange();
    var s = range.start;
    var end = range.end;
    if (tokenInterior(tokens, s)) |t| s = t.start;
    if (tokenInterior(tokens, end)) |t| end = t.end;
    if (s != range.start or end != range.end) {
        if (e.anchor <= e.caret) e.setSelection(s, end) else e.setSelection(end, s);
    }
}
fn projectedEditorLayout(c: *C, s: []const u8, o: Options, width: f32, multi: bool, exclude: ?[2]usize) !ProjectedLayout {
    const tokens = try extractTokens(c, s, o, exclude);
    var pl = try layoutProjectedTokens(c, c.temp(), s, tokens, o.font, if (multi) @max(1, width) else 0, if (multi) .word else .none);
    if (stableMetrics(c, o.font)) |m| {
        pl.layout.metrics.ascent = m.ascent;
        pl.layout.metrics.descent = m.descent;
        pl.layout.line_height = m.line_height;
        pl.layout.metrics.height = m.line_height * draw.number(pl.layout.lines.items.len);
    } else |_| {}
    return pl;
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
    const p = e.parts();
    const document = if (p[1].len == 0)
        p[0]
    else
        std.mem.concat(c.temp(), u8, &.{ p[0], p[1] }) catch p[0];
    const display = if (composition) |comp|
        std.mem.concat(c.temp(), u8, &.{ document[0..comp.range.start], comp.preedit, document[comp.range.end..] }) catch document
    else
        document;
    const exclude: ?[2]usize = if (composition) |comp| .{ comp.range.start, comp.range.start + comp.preedit.len } else null;
    var pl = projectedEditorLayout(c, display, o, @max(1, inner_width_dip) * c.scale, true, exclude) catch return .{ .lines = 1, .line_height = @ceil(o.font.px * 1.4) };
    defer pl.layout.deinit();
    return .{ .lines = pl.layout.lines.items.len, .line_height = @max(1, pl.layout.line_height / c.scale) };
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
    var pl = try projectedEditorLayout(c, shown, o, q[2], multi, null);
    defer pl.layout.deinit();
    const l = pl.layout;
    const y = p.y * c.scale - originY(q, l, multi, e.scroll_y * c.scale);
    const row: usize = @intFromFloat(std.math.clamp(@floor(y / l.line_height), 0, draw.number(l.lines.items.len - 1)));
    const click_x = p.x * c.scale - q[0] + hscroll * c.scale;
    if (!o.password and !pl.proj.isEmpty() and clicks == 2 and !extend) {
        if (pl.proj.tokenAtVisual(l, row, click_x)) |m| {
            e.setSelection(m.raw_start, m.raw_end);
            return;
        }
    }
    const at_shown = l.caretIndexForX(row, click_x);
    const at = if (o.password)
        maskedToRealByte(raw, at_shown)
    else if (!pl.proj.isEmpty())
        pl.proj.dispToRawAt(l, row, click_x, at_shown)
    else
        at_shown;
    e.click(at, clicks, extend);
    if (!o.password and !pl.proj.isEmpty()) {
        const tokens = try extractTokens(c, raw, o, null);
        if (clicks == 2 and !extend) {
            expandSelectionToTokens(e, tokens);
        } else if (tokenInterior(tokens, e.caret)) |t| {
            const snapped = if (e.caret - t.start < t.end - e.caret) t.start else t.end;
            e.setSelection(if (extend) e.anchor else snapped, snapped);
        }
    }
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
    if (o.before_paste) |hook| {
        if (try hook(c)) return true;
    }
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
    const tokens = try extractTokens(c, e.text(), o, null);
    switch (k) {
        .left => if (is_mac and mods.super)
            e.moveLineStart(mods.shift)
        else if (tokens.len > 0 and !mods.shift and e.hasSelection()) {
            e.moveLeft(false);
            if (tokenInterior(tokens, e.caret)) |t| e.setSelection(t.start, t.start);
        } else if (tokens.len > 0 and tokenBefore(tokens, e.caret) != null) {
            const t = tokenBefore(tokens, e.caret).?;
            e.setSelection(if (mods.shift) e.anchor else t.start, t.start);
        } else if (word_mod) {
            e.moveWordLeft(mods.shift);
            if (tokenInterior(tokens, e.caret)) |t| e.setSelection(if (mods.shift) e.anchor else t.start, t.start);
        } else {
            e.moveLeft(mods.shift);
            if (tokenInterior(tokens, e.caret)) |t| e.setSelection(if (mods.shift) e.anchor else t.start, t.start);
        },
        .right => if (is_mac and mods.super)
            e.moveLineEnd(mods.shift)
        else if (tokens.len > 0 and !mods.shift and e.hasSelection()) {
            e.moveRight(false);
            if (tokenInterior(tokens, e.caret)) |t| e.setSelection(t.end, t.end);
        } else if (tokens.len > 0 and tokenAfter(tokens, e.caret) != null) {
            const t = tokenAfter(tokens, e.caret).?;
            e.setSelection(if (mods.shift) e.anchor else t.end, t.end);
        } else if (word_mod) {
            e.moveWordRight(mods.shift);
            if (tokenInterior(tokens, e.caret)) |t| e.setSelection(if (mods.shift) e.anchor else t.end, t.end);
        } else {
            e.moveRight(mods.shift);
            if (tokenInterior(tokens, e.caret)) |t| e.setSelection(if (mods.shift) e.anchor else t.end, t.end);
        },
        .home => if (mods.primary()) e.moveDocStart(mods.shift) else e.moveLineStart(mods.shift),
        .end => if (mods.primary()) e.moveDocEnd(mods.shift) else e.moveLineEnd(mods.shift),
        .up, .down => {
            if (is_mac and mods.super) {
                if (k == .up) e.moveDocStart(mods.shift) else e.moveDocEnd(mods.shift);
                return;
            }
            var pl = try projectedEditorLayout(c, e.text(), o, width, multi, null);
            defer pl.layout.deinit();
            const l = pl.layout;
            const disp_caret = pl.proj.rawToDisp(e.caret);
            const from = rowFor(l, disp_caret);
            const to = if (k == .up) from -| 1 else @min(from + 1, l.lines.items.len - 1);
            const target_x = l.xForCaretIndex(from, disp_caret);
            const disp_at = l.caretIndexForX(to, target_x);
            const at = if (!pl.proj.isEmpty()) pl.proj.dispToRawAt(l, to, target_x, disp_at) else disp_at;
            e.setSelection(if (mods.shift) e.anchor else at, at);
        },
        .enter => if (!multi) {
            result.submitted = true;
        } else if (!o.read_only) try e.insertNewline(),
        .backspace => if (!o.read_only) {
            if (e.hasSelection()) {
                expandSelectionToTokens(e, tokens);
                try e.backspace();
            } else if (tokenBefore(tokens, e.caret)) |t| {
                e.setSelection(t.start, t.end);
                try e.deleteForward();
            } else if (word_mod and tokens.len > 0) {
                e.moveWordLeft(true);
                expandSelectionToTokens(e, tokens);
                if (e.hasSelection()) try e.deleteForward();
            } else if (word_mod) {
                try e.deleteWordBack();
            } else {
                try e.backspace();
            }
        },
        .delete => if (!o.read_only) {
            if (e.hasSelection()) {
                expandSelectionToTokens(e, tokens);
                try e.deleteForward();
            } else if (tokenAfter(tokens, e.caret)) |t| {
                e.setSelection(t.start, t.end);
                try e.deleteForward();
            } else if (word_mod and tokens.len > 0) {
                e.moveWordRight(true);
                expandSelectionToTokens(e, tokens);
                if (e.hasSelection()) try e.deleteForward();
            } else if (word_mod) {
                try e.deleteWordForward();
            } else {
                try e.deleteForward();
            }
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
    picked: bool = false,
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

    const is_mac = @import("builtin").os.tag == .macos;
    if (!read_only) {
        items_buf[count] = .{ .label = if (zh) "撤销" else "Undo", .icon = .undo_2, .shortcut = if (is_mac) "⌘Z" else "Ctrl+Z", .enabled = e.canUndo() };
        actions_buf[count] = .undo;
        count += 1;

        items_buf[count] = .{ .label = if (zh) "剪切" else "Cut", .icon = .scissors, .shortcut = if (is_mac) "⌘X" else "Ctrl+X", .enabled = has_sel, .separator_before = true };
        actions_buf[count] = .cut;
        count += 1;

        items_buf[count] = .{ .label = if (zh) "复制" else "Copy", .icon = .copy, .shortcut = if (is_mac) "⌘C" else "Ctrl+C", .enabled = has_sel };
        actions_buf[count] = .copy;
        count += 1;

        items_buf[count] = .{ .label = if (zh) "粘贴" else "Paste", .icon = .clipboard, .shortcut = if (is_mac) "⌘V" else "Ctrl+V", .enabled = true };
        actions_buf[count] = .paste;
        count += 1;

        items_buf[count] = .{ .label = if (zh) "全选" else "Select all", .icon = .list_checks, .shortcut = if (is_mac) "⌘A" else "Ctrl+A", .enabled = has_text };
        actions_buf[count] = .select_all;
        count += 1;

        items_buf[count] = .{ .label = if (zh) "删除" else "Delete", .icon = .trash_2, .danger = true, .enabled = has_sel, .separator_before = true };
        actions_buf[count] = .delete;
        count += 1;
    } else {
        items_buf[count] = .{ .label = if (zh) "复制" else "Copy", .icon = .copy, .shortcut = if (is_mac) "⌘C" else "Ctrl+C", .enabled = has_sel };
        actions_buf[count] = .copy;
        count += 1;

        items_buf[count] = .{ .label = if (zh) "全选" else "Select all", .icon = .list_checks, .shortcut = if (is_mac) "⌘A" else "Ctrl+A", .enabled = has_text, .separator_before = true };
        actions_buf[count] = .select_all;
        count += 1;
    }

    const pick = try overlays.richContextMenu(c, menu_id, anchor, items_buf[0..count], open, .{
        .min_width = 188,
        .opened_this_frame = opened_this_frame,
    });
    if (pick.changed and pick.index < count) {
        outcome.picked = true;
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
    const pad_x: f32 = if (o.borderless) 8 else if (multi) 10 else 12;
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
            .scroll => if (multi) {
                wheel_scrolled = true;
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
    // Exact `INPUT_SHAKE` from `glass-input.tsx`: 200ms 5-step shake [0, -2, 2, -2, 2, 0] px on invalid transition,
    // plus subtle press `LIGHT` on pointer down.
    const liquid_mod = @import("liquid.zig");
    const fx_key = ctx.childId(id, 0x54a5);
    var shake_dx: f32 = 0;
    var down_inside = false;
    var down_at = ctx.Point{ .x = r.x + r.w * 0.5, .y = r.y + r.h * 0.5 };
    for (c.events.items) |ev| {
        if (ev.target == id and ev.input == .down) {
            down_inside = true;
            down_at = ev.input.down;
            break;
        }
    }
    var field_light: liquid_mod.LightSample = .{};
    if (!o.borderless and (o.invalid or down_inside or c.pressed == id or c.fxGet(fx_key) != null)) {
        const slot = try c.fx(fx_key, .{ .input = .{} });
        const inf = &slot.payload.input;
        const shake_trigger = o.invalid and !inf.was_invalid and c.serial > 1 and !c.scheduler.reduce_motion and !c.instant_transition;
        const dt = slot.stepDelta(c.now, down_inside or shake_trigger);
        if (shake_trigger) inf.shake_start = c.now;
        inf.was_invalid = o.invalid;
        if (down_inside) inf.light.triggerPress(r, down_at, c.now, false, false);
        const l_act = inf.light.step(c.pressed == id, c.now, dt, c.scheduler.reduce_motion);
        field_light = inf.light.sample(r, c.palette.dark);
        const elapsed = c.now - inf.shake_start;
        const shaking = elapsed >= 0 and elapsed < 0.20 and !c.scheduler.reduce_motion;
        slot.active = shaking or l_act;
        if (shaking) {
            const keys = [_]f32{ 0, -2, 2, -2, 2, 0 };
            const pos_f = @as(f32, @floatCast(elapsed / 0.20)) * 5.0;
            const seg: usize = @min(4, @as(usize, @intFromFloat(@floor(pos_f))));
            const frac = std.math.clamp(pos_f - @as(f32, @floatFromInt(seg)), 0, 1);
            const ease_in = frac * frac;
            shake_dx = keys[seg] + (keys[seg + 1] - keys[seg]) * ease_in;
            c.animateVelocity(240);
        } else if (l_act) {
            c.animateVelocity(160);
        } else if (!o.invalid and c.pressed != id and inf.light.isIdle()) {
            c.removeFx(fx_key);
        }
    }
    const field_first = c.scene.items.items.len;
    const field_clip = c.scene.clips.items.len;
    defer if (@abs(shake_dx) > 0.01) {
        c.scene.applyPoseAndOpacity(field_first, field_clip, shake_dx * c.scale, 0, 1, 1, 0, 0, 1);
    };
    if (!o.borderless) {
        const hovered = !o.read_only and (c.hovered == id or (o.trailing_inset > 0 and r.contains(c.pointer) and c.layer.clip.contains(c.pointer)));
        const focused_ring = !o.read_only and result.focused;
        const light = try c.tweenInteractive(ctx.childId(id, 0xF1ED), if (focused_ring) 1 else 0, 0.16, .easeOutCubic);
        const fill = theme.mix(glassFieldFill(c.palette, hovered), glassFieldFill(c.palette, true), light);
        const edge = theme.mix(glassFieldBorder(c.palette, hovered, false, o.invalid), glassFieldBorder(c.palette, hovered, true, o.invalid), light);
        const radius: f32 = if (multi) 12 else r.h * 0.5;
        if (light > 0.001) {
            const ring_col = theme.withAlpha(if (o.invalid) c.palette.danger else c.palette.accent, 0.14 * light);
            try c.border(r.inset(.all(-1.5)), radius + 1.5, @splat(0), ring_col, 1.5);
        }
        try c.border(r, radius, fill, edge, 1 / c.scale);
        if (!o.invalid and c.palette.glass_level > 0.005 and !theme.system_high_contrast and r.w > 10 and r.h > 10) {
            const inner = r.inset(.all(0.75));
            const inner_rad = @max(1, @min(radius - 0.75, inner.h * 0.5));
            const lvl = @min(1, c.palette.glass_level / 0.6);
            try c.border(inner, inner_rad, @splat(0), theme.withAlpha(theme.hex(0xffffff), lvl * (if (c.palette.dark) @as(f32, 0.12) else 0.64)), 1 / c.scale);
            if (hovered or light > 0.01) {
                try @import("glass.zig").paintControlLens(c, r, radius, 0.16 + 0.22 * light, 0, 0);
            }
        }
        if (field_light.active()) try @import("glass.zig").paintPressLight(c, r, radius, field_light);
    }
    if (clip.isEmpty()) return result;
    try c.scene.pushClip(q, 0);
    defer c.scene.popClip() catch unreachable;
    const composition = e.composition();
    const document = e.text();
    const raw_display = if (composition) |p| try std.mem.concat(c.temp(), u8, &.{ document[0..p.range.start], p.preedit, document[p.range.end..] }) else document;
    const display = if (o.password) try maskTextAlloc(c.temp(), raw_display) else raw_display;
    const preedit_exclude: ?[2]usize = if (composition) |p| .{ p.range.start, p.range.start + p.preedit.len } else null;
    var pl = try projectedEditorLayout(c, display, o, q[2], multi, preedit_exclude);
    defer pl.layout.deinit();
    const l = pl.layout;
    const raw_caret = if (composition) |p| p.range.start + p.caret_utf8_offset else e.caret;
    const caret = if (o.password) realToMaskedByte(raw_display, raw_caret) else pl.proj.rawToDisp(raw_caret);
    const row = rowFor(l, caret);
    const cx = l.xForCaretIndex(row, caret);
    const cy = draw.number(row) * l.line_height;
    const caret_w = @max(1, @round(1.5 * c.scale));
    var painted_scroll_y: f32 = 0;
    if (multi) {
        const content_h = draw.number(l.lines.items.len) * l.line_height / c.scale;
        const max_scroll = if (o.auto_grow_lines > 0 and l.lines.items.len <= o.auto_grow_lines)
            0
        else
            @max(0, content_h - q[3] / c.scale);
        if (!wheel_scrolled and (had_interaction or result.changed)) {
            const view_h = q[3] / c.scale;
            e.scroll_y = if (max_scroll == 0) 0 else @import("core").virtual_list.reveal(
                e.scroll_y,
                cy / c.scale,
                @min(view_h, l.line_height / c.scale),
                view_h,
                content_h,
            );
        }
        const sres = try c.smoothScroll(id, &e.scroll_y, max_scroll, .{});
        painted_scroll_y = sres.snapped;
        (try c.memory(id)).scroll_x = 0;
    } else {
        const mem = try c.memory(id);
        mem.scroll_x = std.math.clamp(mem.scroll_x, @max(0, (cx - @max(0, q[2] - caret_w)) / c.scale), cx / c.scale);
        e.scroll_y = 0;
    }
    const x = q[0] - (try c.memory(id)).scroll_x * c.scale;
    const y = originY(q, l, multi, painted_scroll_y * c.scale);
    if (!pl.proj.isEmpty() and c.hovered == id and !e.hasSelection()) {
        const py = c.pointer.y * c.scale - y;
        if (py >= 0 and py < draw.number(l.lines.items.len) * l.line_height) {
            const hrow: usize = @intFromFloat(std.math.clamp(@floor(py / l.line_height), 0, draw.number(l.lines.items.len - 1)));
            const hx = c.pointer.x * c.scale - x;
            if (pl.proj.tokenAtVisual(l, hrow, hx)) |hovered_tok| {
                const tint = theme.withAlpha(hovered_tok.token.color, if (c.palette.dark) 0.14 else 0.08);
                for (try projectedTokenRects(c, l, hovered_tok, x, y)) |tr| {
                    try c.box(tr.inset(.{ .left = -3, .right = -3, .top = 0, .bottom = 0 }), 5, tint);
                }
            }
        }
    }
    if (composition == null and e.hasSelection()) {
        const range = e.selectionRange();
        const sel_start = if (o.password) realToMaskedByte(raw_display, range.start) else pl.proj.rawToDisp(range.start);
        const sel_end = if (o.password) realToMaskedByte(raw_display, range.end) else pl.proj.rawToDisp(range.end);
        try marks(c, l, sel_start, sel_end, x, y, false);
    }
    var caret_y = y + cy;
    var caret_h = l.line_height;
    if (display.len == 0 and o.placeholder.len > 0) {
        var placeholder = try textLayout(c, o.placeholder, o, q[2], multi);
        defer placeholder.deinit();
        const py = originY(q, placeholder, multi, 0);
        try placeholder.emitGlyphs(c.scene, x, py, o.placeholder_color orelse c.palette.text_subtle);
        caret_y = py;
        caret_h = @max(l.line_height, placeholder.line_height);
    } else {
        try l.emitGlyphs(c.scene, x, y, c.palette.text);
        try paintProjectedTokenIcons(c, l, pl.proj, x, y, 1);
    }
    if (composition) |p| {
        const pre_start = if (o.password) realToMaskedByte(raw_display, p.range.start) else pl.proj.rawToDisp(p.range.start);
        const pre_end = if (o.password) realToMaskedByte(raw_display, p.range.start + p.preedit.len) else pl.proj.rawToDisp(p.range.start + p.preedit.len);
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
    if (menu_outcome.picked) {
        _ = c.layout.setFocus(id);
        result.focused = true;
    }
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

test "invalid textInput runs 200ms INPUT_SHAKE and settles cleanly to 0 FPS" {
    const t = std.testing;
    const c = try C.init(t.allocator, null);
    defer c.deinit();
    var ed = try Editor.init(t.allocator, .{});
    defer ed.deinit();
    const box = ctx.rect(20, 20, 180, 32);

    try c.beginFrame(320, 120, 1, 1.0);
    _ = try textInput(c, 8801, box, &ed, .{ .invalid = false });
    _ = try c.finishFrame(false);

    // Transitioning invalid false -> true starts the 200ms horizontal shake.
    try c.beginFrame(320, 120, 1, 1.05);
    _ = try textInput(c, 8801, box, &ed, .{ .invalid = true });
    _ = try c.finishFrame(false);

    var saw_shake = false;
    for (1..10) |i| {
        try c.beginFrame(320, 120, 1, 1.05 + @as(f64, @floatFromInt(i)) * 0.02);
        _ = try textInput(c, 8801, box, &ed, .{ .invalid = true });
        for (c.scene.items.items) |it| {
            if (it.i.transform0[3] != 0 and @abs(it.i.transform0[2]) > 0.2) saw_shake = true;
        }
        _ = try c.finishFrame(false);
    }
    try t.expect(saw_shake);

    // Past 200ms, shake completes and requests 0 FPS.
    try c.beginFrame(320, 120, 1, 1.35);
    _ = try textInput(c, 8801, box, &ed, .{ .invalid = true });
    try t.expectEqual(@as(u32, 0), c.animationRate());
    _ = try c.finishFrame(false);
}
