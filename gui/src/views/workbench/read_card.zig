//! Syntax-highlighted code preview card for `.read` tool inspections.
//! Follows Kephal's `design.md` code card tokens, concentric radius, tabular
//! line-number gutter, and bounded virtual scrolling.
const std = @import("std");
const b = @import("mod.zig");
const stream = @import("stream_pacer.zig");
const syntax = b.rich.syntax;
const A = std.mem.Allocator;
const rect = b.rect;

pub const ReadCardInfo = struct {
    path: []const u8 = "",
    start_line: usize = 0,
    end_line: usize = 0,
    exit_code: ?i64 = null,
    live: bool = false,
};

pub const CodeLine = struct {
    number: usize,
    text: []const u8,
};

pub const ParsedCode = struct {
    lines: []const CodeLine,
    copy_text: []const u8,
    first_line: usize,
    last_line: usize,
    max_line_num: usize,
    truncated: bool,
};

const PrefixKind = enum {
    claude_arrow, // "   10→code"
    tab_num, // "    10\tcode"
    pipe_num, // "00001| code"
    colon_num, // "10: code"
};

const PrefixMatch = struct {
    number: usize,
    rest: []const u8,
    zero_padded_5: bool = false,
};

fn matchPrefix(line: []const u8, kind: PrefixKind) ?PrefixMatch {
    var i: usize = 0;
    if (kind != .colon_num) {
        while (i < line.len and line[i] == ' ') i += 1;
    }
    const digit_start = i;
    while (i < line.len and std.ascii.isDigit(line[i])) i += 1;
    const digit_len = i - digit_start;
    if (digit_len == 0 or digit_len > 7) return null;
    const num = std.fmt.parseInt(usize, line[digit_start..i], 10) catch return null;
    if (num == 0) return null;
    const rest = line[i..];
    return switch (kind) {
        .claude_arrow => if (std.mem.startsWith(u8, rest, "\xe2\x86\x92"))
            .{ .number = num, .rest = rest[3..] }
        else
            null,
        .tab_num => if (rest.len > 0 and rest[0] == '\t')
            .{ .number = num, .rest = rest[1..] }
        else
            null,
        .pipe_num => if (rest.len > 0 and rest[0] == '|')
            .{
                .number = num,
                .rest = if (rest.len > 1 and rest[1] == ' ') rest[2..] else rest[1..],
                .zero_padded_5 = digit_len == 5 and line[digit_start] == '0',
            }
        else
            null,
        .colon_num => if (std.mem.startsWith(u8, rest, ": "))
            .{ .number = num, .rest = rest[2..] }
        else
            null,
    };
}

fn detectPrefixKind(raw_lines: []const []const u8) ?PrefixKind {
    var non_empty: usize = 0;
    for (raw_lines) |l| {
        if (l.len > 0) non_empty += 1;
    }
    if (non_empty == 0) return null;
    for ([_]PrefixKind{ .claude_arrow, .tab_num, .pipe_num, .colon_num }) |kind| {
        var matched: usize = 0;
        var prev_num: usize = 0;
        var all_consecutive = true;
        var has_zero_padded = false;
        var ok = true;
        for (raw_lines) |l| {
            if (l.len == 0) continue;
            const m = matchPrefix(l, kind) orelse {
                ok = false;
                break;
            };
            if (matched > 0) {
                if (m.number <= prev_num) {
                    ok = false;
                    break;
                }
                if (m.number != prev_num + 1) all_consecutive = false;
            }
            if (m.zero_padded_5) has_zero_padded = true;
            prev_num = m.number;
            matched += 1;
        }
        if (!ok or matched == 0) continue;
        // Require stronger evidence for generic punctuation delimiters so real
        // code/JSON/YAML lines are never stripped by mistake.
        if (kind == .colon_num and (matched < 2 or !all_consecutive)) continue;
        if (kind == .pipe_num and matched < 2 and !has_zero_padded) continue;
        return kind;
    }
    return null;
}

/// Splits read output into numbered code lines, stripping consistent runtime
/// line-number prefixes (Claude `→`/`\t`, OpenCode `00001|`, AGY `N: `) when
/// present so syntax highlighting and Copy work on pure source code.
pub fn parseLines(a: A, raw_in: []const u8, default_start: usize, truncated_in: bool) !ParsedCode {
    var truncated = truncated_in;
    var text = raw_in;
    if (text.len > 0 and text[text.len - 1] == '\n') {
        text = text[0 .. text.len - 1];
        if (text.len > 0 and text[text.len - 1] == '\r') text = text[0 .. text.len - 1];
    }
    if (text.len == 0) {
        return .{
            .lines = &.{},
            .copy_text = "",
            .first_line = default_start,
            .last_line = default_start,
            .max_line_num = @max(1, default_start),
            .truncated = truncated,
        };
    }

    var raw_list: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        try raw_list.append(a, std.mem.trimEnd(u8, line, "\r"));
    }

    // Strip a trailing standalone horizontal-ellipsis marker ("…") emitted by
    // legacy truncated previews and surface it via the card footer instead.
    if (raw_list.items.len > 1 and std.mem.eql(u8, std.mem.trim(u8, raw_list.items[raw_list.items.len - 1], " \t"), "…")) {
        _ = raw_list.pop();
        truncated = true;
    }

    const prefix_kind = detectPrefixKind(raw_list.items);
    const out = try a.alloc(CodeLine, raw_list.items.len);
    const base_start = @max(@as(usize, 1), default_start);
    var last_num: usize = base_start;
    var max_num: usize = base_start;

    if (prefix_kind) |kind| {
        var clean_parts: std.ArrayList([]const u8) = .empty;
        for (raw_list.items, 0..) |l, i| {
            if (matchPrefix(l, kind)) |m| {
                out[i] = .{ .number = m.number, .text = m.rest };
                last_num = m.number;
            } else {
                const n = if (i == 0) base_start else last_num +| 1;
                out[i] = .{ .number = n, .text = l };
                last_num = n;
            }
            if (out[i].number > max_num) max_num = out[i].number;
            try clean_parts.append(a, out[i].text);
        }
        const copy_clean = try std.mem.join(a, "\n", clean_parts.items);
        return .{
            .lines = out,
            .copy_text = copy_clean,
            .first_line = out[0].number,
            .last_line = out[out.len - 1].number,
            .max_line_num = max_num,
            .truncated = truncated,
        };
    }

    for (raw_list.items, 0..) |l, i| {
        const n = base_start +| i;
        out[i] = .{ .number = n, .text = l };
        if (n > max_num) max_num = n;
    }
    return .{
        .lines = out,
        .copy_text = text,
        .first_line = out[0].number,
        .last_line = out[out.len - 1].number,
        .max_line_num = max_num,
        .truncated = truncated,
    };
}

/// Strips a trailing ` L2910-L2974` or ` L2910` range suffix from a display target.
pub fn stripRangeSuffix(target: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, target, " \t\r\n");
    const space = std.mem.lastIndexOfScalar(u8, trimmed, ' ') orelse return trimmed;
    const tail = trimmed[space + 1 ..];
    if (tail.len >= 2 and tail[0] == 'L' and std.ascii.isDigit(tail[1])) {
        return std.mem.trimEnd(u8, trimmed[0..space], " \t");
    }
    return trimmed;
}

pub fn languageLabel(lang: syntax.Language, path: []const u8) []const u8 {
    return switch (lang) {
        .zig => "zig",
        .go => "go",
        .typescript => "ts",
        .javascript => "js",
        .tsx => "tsx",
        .jsx => "jsx",
        .python => "py",
        .rust => "rs",
        .c => "c",
        .cpp => "cpp",
        .json => "json",
        .yaml => "yaml",
        .toml => "toml",
        .sql => "sql",
        .sh => "sh",
        .powershell => "ps1",
        .html => "html",
        .css => "css",
        .diff => "diff",
        .markdown => "md",
        .plain => blk: {
            const name = stripRangeSuffix(path);
            const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse break :blk "";
            const ext = name[dot + 1 ..];
            if (ext.len == 0 or ext.len > 8) break :blk "";
            for (ext) |ch| if (!std.ascii.isAlphanumeric(ch)) break :blk "";
            break :blk ext;
        },
    };
}

fn expandTabs(a: A, line: []const u8) ![]const u8 {
    const tab_count = std.mem.count(u8, line, "\t");
    if (tab_count == 0) return line;
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(a, line.len + tab_count * 3);
    var col: usize = 0;
    for (line) |ch| {
        if (ch == '\t') {
            const spaces = 4 - (col % 4);
            for (0..spaces) |_| try out.append(a, ' ');
            col += spaces;
        } else {
            try out.append(a, ch);
            col += 1;
        }
    }
    return out.items;
}

fn buildMergedSpans(
    a: A,
    c: *b.C,
    lang: syntax.Language,
    line: []const u8,
    state: *syntax.LineState,
    spec: b.ui.text.FontSpec,
) ![]b.ui.text.InlineSpan {
    const tokens = try syntax.tokenizeLine(a, lang, line, state);
    if (tokens.len == 0) return &.{};
    var spans: std.ArrayList(b.ui.text.InlineSpan) = .empty;
    try spans.ensureTotalCapacity(a, tokens.len);
    for (tokens) |tok| {
        if (tok.len == 0) continue;
        const color = c.palette.codeInk(tok.kind);
        if (spans.items.len > 0) {
            const prev = &spans.items[spans.items.len - 1];
            const prev_end = @intFromPtr(prev.text.ptr) - @intFromPtr(line.ptr) + prev.text.len;
            if (prev_end == tok.start and std.meta.eql(prev.color, color)) {
                prev.text = line[prev_end - prev.text.len .. tok.start + tok.len];
                continue;
            }
        }
        try spans.append(a, .{
            .text = line[tok.start..][0..tok.len],
            .spec = spec,
            .color = color,
        });
    }
    return spans.items;
}

fn isPureAscii(s: []const u8) bool {
    for (s) |ch| if (ch >= 0x80) return false;
    return true;
}

fn scaleAlpha(col: b.w.Color, factor: f32) b.w.Color {
    return b.ui.theme.withAlpha(col, col[3] * factor);
}

fn countDigits(n: usize) usize {
    var v = n;
    var d: usize = 1;
    while (v >= 10) : (v /= 10) d += 1;
    return d;
}

const RowPainter = struct {
    lines: []const CodeLine,
    states: []const syntax.LineState,
    row_heights: []const f32,
    lang: syntax.Language,
    gutter_w: f32,
    code_offset: f32,
    code_w: f32,
    base_row_h: f32,
    char_w: f32,
    code_spec: b.ui.text.FontSpec,
    num_spec: b.ui.text.FontSpec,

    fn paintVirtualRow(c: *b.C, i: usize, r: b.R) !void {
        const self: *const RowPainter = @ptrCast(@alignCast(c.user_data.?));
        try self.draw(c, i, r);
    }

    fn draw(self: *const RowPainter, c: *b.C, i: usize, rr: b.R) !void {
        if (rr.intersect(c.layer.clip).isEmpty()) return;
        const line = self.lines[i];
        const a = c.temp();

        const num_str = try std.fmt.allocPrint(a, "{d}", .{line.number});
        var num_shaped = try c.text.shapeSingleLine(num_str, self.num_spec);
        defer num_shaped.deinit();
        const num_ink = b.ui.theme.withAlpha(c.palette.text_subtle, c.palette.text_subtle[3] * 0.80);

        if (line.text.len == 0) {
            const num_baseline = (rr.y + self.base_row_h / 2) * c.scale + (num_shaped.ascent - num_shaped.descent) / 2;
            try c.scene.pushClip(c.pixels(rect(rr.x + 2, rr.y, @max(0, self.gutter_w - 6), rr.h)), 0);
            try num_shaped.emit(c.scene, (rr.x + self.gutter_w - 9) * c.scale - num_shaped.width, num_baseline, num_ink);
            try c.scene.popClip();
            return;
        }
        const expanded = try expandTabs(a, line.text);
        var st = self.states[i];
        const spans = try buildMergedSpans(a, c, self.lang, expanded, &st, self.code_spec);
        if (spans.len == 0) {
            const num_baseline = (rr.y + self.base_row_h / 2) * c.scale + (num_shaped.ascent - num_shaped.descent) / 2;
            try c.scene.pushClip(c.pixels(rect(rr.x + 2, rr.y, @max(0, self.gutter_w - 6), rr.h)), 0);
            try num_shaped.emit(c.scene, (rr.x + self.gutter_w - 9) * c.scale - num_shaped.width, num_baseline, num_ink);
            try c.scene.popClip();
            return;
        }

        const code_x = rr.x + self.code_offset;
        const fits_single = isPureAscii(expanded) and @as(f32, @floatFromInt(expanded.len)) * self.char_w <= self.code_w - 1.5;
        if (fits_single) {
            var shaped = try c.text.shapeInline(spans);
            defer shaped.deinit();
            const baseline = (rr.y + self.base_row_h / 2) * c.scale + (shaped.ascent - shaped.descent) / 2;
            try c.scene.pushClip(c.pixels(rect(rr.x + 2, rr.y, @max(0, self.gutter_w - 6), rr.h)), 0);
            try num_shaped.emit(c.scene, (rr.x + self.gutter_w - 9) * c.scale - num_shaped.width, baseline, num_ink);
            try c.scene.popClip();
            try c.scene.pushClip(c.pixels(rect(code_x - 1, rr.y, self.code_w + 4, rr.h)), 0);
            try shaped.emit(c.scene, code_x * c.scale, baseline, c.palette.text);
            try c.scene.popClip();
            return;
        }

        var layout = try c.text.layoutInlineLines(a, spans, self.code_spec, @max(24, self.code_w) * c.scale, .word);
        defer layout.deinit();
        const text_h = layout.metrics.height / c.scale;
        const top_y = rr.y + @max(0, (rr.h - text_h) / 2);
        const first_baseline = top_y * c.scale + layout.metrics.ascent;
        try c.scene.pushClip(c.pixels(rect(rr.x + 2, rr.y, @max(0, self.gutter_w - 6), rr.h)), 0);
        try num_shaped.emit(c.scene, (rr.x + self.gutter_w - 9) * c.scale - num_shaped.width, first_baseline, num_ink);
        try c.scene.popClip();
        try c.scene.pushClip(c.pixels(rect(code_x - 1, rr.y, self.code_w + 4, rr.h)), 0);
        try layout.emitGlyphs(c.scene, code_x * c.scale, top_y * c.scale, c.palette.text);
        try c.scene.popClip();
    }
};

/// Paints a `design.md`-compliant syntax-highlighted code card for a `.read`
/// tool step and returns its total height in logical DIP.
pub fn paintReadCode(
    f: *b.Frame,
    key: u64,
    r: b.R,
    info: ReadCardInfo,
    raw_text: []const u8,
    truncated_in: bool,
    reveal: ?*const stream.StreamReveal,
) !f32 {
    const c = f.c;
    const a = c.temp();
    const light_spring = !c.palette.dark and c.palette.preset == .spring_missive;
    const header_h: f32 = if (light_spring) 30 else 32;
    const radius: f32 = if (light_spring) 11 else 10;
    const base_row_h: f32 = 20;
    const body_pad_y: f32 = 6;
    const max_body_h: f32 = 320;

    const clean_path = stripRangeSuffix(info.path);
    const lang = syntax.normalizeLanguage(clean_path);
    const parsed = try parseLines(a, raw_text, info.start_line, truncated_in);
    const footer_h: f32 = if (parsed.truncated and parsed.lines.len > 0) 24 else 0;

    // Empty / live waiting state.
    if (parsed.lines.len == 0) {
        const body_h: f32 = 34;
        const total_h = 1 + header_h + 1 + body_h + 1;
        const frame = rect(r.x, r.y, r.w, total_h);
        try paintCardChrome(f, key, frame, header_h, radius, light_spring, clean_path, lang, info, parsed);
        try c.scene.pushClip(c.pixels(frame.inset(.all(1))), (radius - 1) * c.scale);
        defer c.scene.popClip() catch unreachable;
        const body_y = frame.y + 1 + header_h + 1;
        if (info.live and f.s.stream_config.wait_figure) {
            try stream.paintWaitFigure(c, rect(frame.x + 12, body_y + 8, 18, 18), f.s.stream_config.resolveEffect(.code), !c.scheduler.reduce_motion, 1.0);
        } else {
            const msg = if (info.live) f.s.tr("Reading…", "正在读取…") else f.s.tr("No output", "无输出");
            try c.labelStyled(rect(frame.x + 12, body_y, @max(0, frame.w - 24), body_h), msg, .{ .px = 12, .color = c.palette.text_subtle });
        }
        return total_h;
    }

    const code_spec = b.ui.text.FontSpec{ .px = 12.5 * c.scale, .mono = true };
    const num_spec = b.ui.text.FontSpec{ .px = 11.5 * c.scale, .mono = true, .tnum = true, .liga = false };

    // Dynamic tabular gutter width so 4- or 5-digit line ranges (e.g. L2910-L2974) never clip.
    var sample_buf: [8]u8 = @splat('8');
    const digits = @min(sample_buf.len, countDigits(parsed.max_line_num));
    const digit_metrics = try c.text.measure(sample_buf[0..digits], num_spec, 0);
    const gutter_w: f32 = @max(36, @ceil(digit_metrics.width / c.scale) + 18);
    const code_offset: f32 = gutter_w + 11;
    const inner_w = @max(40, r.w - 2);
    const char_metrics = try c.text.measure("M", code_spec, 0);
    const char_w: f32 = @max(5.5, char_metrics.width / c.scale);

    // Pre-compute incremental syntax carry state before each line so virtual
    // scrolling jumps straight to any row with exact multi-line comment/string state.
    const states = try a.alloc(syntax.LineState, parsed.lines.len);
    const row_heights = try a.alloc(f32, parsed.lines.len);
    var carry: syntax.LineState = .{};
    var code_w: f32 = @max(32, inner_w - code_offset - 10);

    var total_rows_h: f32 = 0;
    for (parsed.lines, 0..) |line, i| {
        states[i] = carry;
        const expanded = try expandTabs(a, line.text);
        _ = try syntax.tokenizeLine(a, lang, expanded, &carry);
        if (expanded.len == 0 or (isPureAscii(expanded) and @as(f32, @floatFromInt(expanded.len)) * char_w <= code_w - 1.5)) {
            row_heights[i] = base_row_h;
        } else {
            var st_copy = states[i];
            const spans = try buildMergedSpans(a, c, lang, expanded, &st_copy, code_spec);
            var layout = try c.text.layoutInlineLines(a, spans, code_spec, @max(24, code_w) * c.scale, .word);
            defer layout.deinit();
            row_heights[i] = @max(base_row_h, @ceil(layout.metrics.height / c.scale) + 2);
        }
        total_rows_h += row_heights[i];
    }

    const needs_scroll = total_rows_h + body_pad_y * 2 > max_body_h;
    if (needs_scroll) {
        // Reserve `design.md` §5.3 scrollbarGutter (12 DIP) so the floating thumb never overlaps code.
        code_w = @max(32, inner_w - code_offset - 14);
        total_rows_h = 0;
        for (parsed.lines, 0..) |line, i| {
            const expanded = try expandTabs(a, line.text);
            if (expanded.len == 0 or (isPureAscii(expanded) and @as(f32, @floatFromInt(expanded.len)) * char_w <= code_w - 1.5)) {
                row_heights[i] = base_row_h;
            } else {
                var st_copy = states[i];
                const spans = try buildMergedSpans(a, c, lang, expanded, &st_copy, code_spec);
                var layout = try c.text.layoutInlineLines(a, spans, code_spec, @max(24, code_w) * c.scale, .word);
                defer layout.deinit();
                row_heights[i] = @max(base_row_h, @ceil(layout.metrics.height / c.scale) + 2);
            }
            total_rows_h += row_heights[i];
        }
    }

    const body_h: f32 = if (needs_scroll) max_body_h else total_rows_h + body_pad_y * 2;
    const total_h: f32 = 1 + header_h + 1 + body_h + footer_h + 1;
    const frame = rect(r.x, r.y, r.w, total_h);

    try paintCardChrome(f, key, frame, header_h, radius, light_spring, clean_path, lang, info, parsed);

    // Concentric inner clip (`radius - 1`) per `design.md` §5.1.
    const inner = frame.inset(.all(1));
    try c.scene.pushClip(c.pixels(inner), (radius - 1) * c.scale);
    defer c.scene.popClip() catch unreachable;

    const body_rect = rect(inner.x, inner.y + header_h + 1, inner.w, body_h);
    // Subtle gutter tint + vertical hairline separating line numbers from code.
    const gutter_bg = if (light_spring)
        b.ui.theme.withAlpha(c.palette.bg2, 0.55)
    else
        scaleAlpha(c.palette.surface, if (c.palette.dark) 0.65 else 0.55);
    const gutter_rim = scaleAlpha(c.palette.code_border, if (c.palette.dark) 0.85 else 0.72);
    try c.box(rect(body_rect.x, body_rect.y, gutter_w, body_rect.h), 0, gutter_bg);
    try c.box(rect(body_rect.x + gutter_w, body_rect.y, 1, body_rect.h), 0, gutter_rim);

    var painter = RowPainter{
        .lines = parsed.lines,
        .states = states,
        .row_heights = row_heights,
        .lang = lang,
        .gutter_w = gutter_w,
        .code_offset = code_offset,
        .code_w = code_w,
        .base_row_h = base_row_h,
        .char_w = char_w,
        .code_spec = code_spec,
        .num_spec = num_spec,
    };

    const viewport = rect(body_rect.x, body_rect.y + body_pad_y, body_rect.w, @max(0, body_rect.h - body_pad_y * 2));
    if (needs_scroll) {
        const scroll_key = b.keyId(key, "read.scroll");
        const slot = try f.s.timeline.diff_lists.getOrPut(f.s.allocator, scroll_key);
        if (!slot.found_existing) {
            slot.value_ptr.* = .init(f.s.allocator);
            slot.value_ptr.setEstimatedHeight(base_row_h);
        }
        try slot.value_ptr.setItemCount(parsed.lines.len);
        for (row_heights, 0..) |rh, i| slot.value_ptr.updateItemHeight(i, rh);
        const prev_user = c.user_data;
        c.user_data = &painter;
        defer c.user_data = prev_user;
        try b.w.virtualListView(c, scroll_key, viewport, slot.value_ptr, parsed.lines.len, RowPainter.paintVirtualRow);
    } else {
        var y = viewport.y;
        const first_glyph = c.scene.items.items.len;
        for (parsed.lines, 0..) |_, i| {
            const rh = row_heights[i];
            try painter.draw(c, i, rect(viewport.x, y, viewport.w, rh));
            y += rh;
        }
        if (reveal) |track| {
            // Preserve streaming fade-in during live tool output while keeping syntax colors.
            var flat = try c.text.layoutLines(a, parsed.copy_text, code_spec, @max(24, code_w) * c.scale, .word, false);
            defer flat.deinit();
            try stream.applyLayoutReveal(c, &flat, first_glyph, track, f.s.stream_config.resolveEffect(.code), code_spec, 12.5);
        }
    }

    if (footer_h > 0) {
        const footer_y = body_rect.bottom();
        try c.box(rect(inner.x, footer_y, inner.w, 1), 0, c.palette.border_subtle);
        try c.box(rect(inner.x, footer_y + 1, inner.w, footer_h - 1), 0, scaleAlpha(c.palette.surface, 0.72));
        const msg = if (f.s.language == .en)
            try std.fmt.allocPrint(a, "Showing first {d} lines · truncated", .{parsed.lines.len})
        else
            try std.fmt.allocPrint(a, "已展示前 {d} 行 · 后续内容已截断", .{parsed.lines.len});
        try drawTnumCentered(c, rect(inner.x + 12, footer_y + 1, @max(0, inner.w - 24), footer_h - 1), msg, 11, .regular, false, c.palette.text_subtle, false);
    }

    return total_h;
}

fn drawTnumCentered(c: *b.C, r: b.R, text: []const u8, px: f32, weight: b.w.FontWeight, mono: bool, ink: b.w.Color, center: bool) !void {
    var line = try c.text.shapeSingleLine(text, .{ .px = px * c.scale, .weight = weight, .mono = mono, .tnum = true });
    defer line.deinit();
    const x = if (center) r.x + @max(0, (r.w - line.width / c.scale) / 2) else r.x;
    const baseline = (r.y + r.h / 2) * c.scale + (line.ascent - line.descent) / 2;
    try c.scene.pushClip(c.pixels(r), 0);
    try line.emit(c.scene, x * c.scale, baseline, ink);
    try c.scene.popClip();
}

fn paintCardChrome(
    f: *b.Frame,
    key: u64,
    frame: b.R,
    header_h: f32,
    radius: f32,
    light_spring: bool,
    clean_path: []const u8,
    lang: syntax.Language,
    info: ReadCardInfo,
    parsed: ParsedCode,
) !void {
    const c = f.c;
    const a = c.temp();
    if (light_spring) {
        const q = c.pixels(frame);
        try c.scene.shadow(
            .{ q[0], q[1] + 3 * c.scale, q[2], q[3] },
            radius * c.scale,
            b.ui.theme.rgba(36, 42, 53, 0.04),
            5 * c.scale,
            q,
            false,
        );
    }
    const card_bg = if (light_spring)
        b.ui.theme.withAlpha(c.palette.panel_opaque, 0.92)
    else
        c.palette.code_bg;
    try c.border(frame, radius, card_bg, c.palette.code_border, 1);

    const inner = frame.inset(.all(1));
    try c.scene.pushClip(c.pixels(inner), (radius - 1) * c.scale);
    defer c.scene.popClip() catch unreachable;

    const header = rect(inner.x, inner.y, inner.w, header_h);
    if (light_spring) {
        const qh = c.pixels(header);
        try c.scene.linearOklab(qh, 0, .{ qh[0], qh[1], qh[0] + qh[2], qh[1] }, &.{
            .{ .at = 0, .color = b.ui.theme.hex(0xF8F6F0) },
            .{ .at = 1, .color = b.ui.theme.hex(0xF1FAF8) },
        });
    } else {
        try c.box(header, 0, c.palette.surface);
    }
    try c.box(rect(header.x, header.bottom(), header.w, 1), 0, if (light_spring) b.ui.theme.hex(0xECE8DD) else c.palette.code_border);

    // Right-to-left controls so nothing collides with the filename.
    var right = header.right() - 8;
    if (parsed.copy_text.len > 0) {
        const copy_id = b.keyId(key, "read.copy");
        const copy_r = rect(right - 22, header.y + (header.h - 22) / 2, 22, 22);
        const hit = try c.control(copy_id, copy_r, true);
        if (hit.clicked) try f.emit(.{ .copy_text = parsed.copy_text });
        const copied = try b.markdown_view.copyFeedback(c, &f.s.timeline.markdown, copy_id, hit.clicked);
        if (hit.hovered or (hit.focused and c.focus_visible)) {
            try c.box(copy_r, 6, if (light_spring) b.ui.theme.hex(0xEEEBE0) else c.palette.surface_hover);
        }
        const ink = if (copied) c.palette.ok_text else c.palette.text_muted;
        try c.icon(if (copied) .check else .copy, rect(copy_r.x + 5, copy_r.y + 5, 12, 12), ink);
        if (hit.hovered) {
            try b.w.tooltip(c, copy_r, if (copied) f.s.tr("Copied", "已复制") else f.s.tr("Copy", "复制"));
        }
        right = copy_r.x - 6;
    }

    // Surface non-zero exit codes as a crisp danger pill; never show "Exit 0" on file reads.
    if (info.exit_code) |code| if (code != 0) {
        const err_label = try std.fmt.allocPrint(a, "{s} {d}", .{ f.s.tr("Exit", "退出码"), code });
        const ew = @ceil((try c.text.measure(err_label, .{ .px = 11 * c.scale, .mono = true, .tnum = true, .weight = .medium }, 0)).width / c.scale) + 12;
        if (right - header.x > ew + 80) {
            const pill = rect(right - ew, header.y + (header.h - 18) / 2, ew, 18);
            try c.border(pill, 6, c.palette.danger_surface, b.ui.theme.withAlpha(c.palette.fail_accent, 0.30), 1);
            try drawTnumCentered(c, pill, err_label, 11, .medium, true, c.palette.fail_accent, true);
            right = pill.x - 6;
        }
    };

    const lang_tag = languageLabel(lang, clean_path);
    if (lang_tag.len > 0 and right - header.x > 160) {
        const lw = @ceil((try c.text.measure(lang_tag, .{ .px = 11 * c.scale, .mono = true, .weight = .medium }, 0)).width / c.scale) + 6;
        const lang_r = rect(right - lw, header.y, lw, header.h);
        try c.labelStyled(lang_r, lang_tag, .{ .px = 11, .mono = true, .weight = .medium, .color = c.palette.text_subtle, .align_x = .center });
        right = lang_r.x - 4;
    }

    // Left: language file icon + filename + line range chip.
    const icon_r = rect(header.x + 10, header.y + (header.h - 14) / 2, 14, 14);
    if (clean_path.len > 0) {
        try c.fileIcon(clean_path, icon_r);
    } else {
        try c.icon(.file_text, icon_r, c.palette.icon_muted);
    }

    const range_text: []const u8 = if (parsed.lines.len == 0) "" else blk: {
        const has_explicit_range = info.start_line > 0 or info.end_line > 0 or parsed.first_line > 1;
        if (has_explicit_range) {
            const last = if (parsed.truncated and info.end_line > parsed.last_line) info.end_line else parsed.last_line;
            break :blk if (last > parsed.first_line)
                try std.fmt.allocPrint(a, "L{d}-L{d}", .{ parsed.first_line, last })
            else
                try std.fmt.allocPrint(a, "L{d}", .{parsed.first_line});
        }
        break :blk if (f.s.language == .en)
            try std.fmt.allocPrint(a, "{d} line{s}", .{ parsed.lines.len, if (parsed.lines.len == 1) "" else "s" })
        else
            try std.fmt.allocPrint(a, "{d} 行", .{parsed.lines.len});
    };

    var range_w: f32 = 0;
    if (range_text.len > 0) {
        range_w = @ceil((try c.text.measure(range_text, .{ .px = 10.5 * c.scale, .mono = true, .tnum = true, .weight = .medium }, 0)).width / c.scale) + 12;
    }

    const name = b.fallback(clean_path, f.s.tr("File", "文件"));
    const name_x = icon_r.right() + 7;
    const avail_left = @max(0, right - name_x);
    const show_range = range_w > 0 and avail_left >= range_w + 64;
    const name_max_w = if (show_range) @max(0, avail_left - range_w - 8) else avail_left;
    const name_measured = 2 + try b.textWidth(c, name, 12, b.weight(520));
    const name_w = @min(name_max_w, name_measured);

    try c.labelStyled(rect(name_x, header.y, name_w, header.h), name, .{
        .px = 12,
        .weight = b.weight(520),
        .color = c.palette.text_muted,
    });

    if (show_range) {
        const pill = rect(name_x + name_w + 7, header.y + (header.h - 18) / 2, range_w, 18);
        try c.border(pill, 6, c.palette.inline_code_bg, c.palette.inline_code_border, 0.75);
        try drawTnumCentered(c, pill, range_text, 10.5, .medium, true, c.palette.inline_code_fg, true);
    }
}
