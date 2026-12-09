//! Lightweight GPU-accelerated Markdown renderer for Workspace previews
//! (Markdown files in Files tab and PR descriptions/comments in GitHub tab).
const std = @import("std");
const ui = @import("ui");
const rich = @import("rich");
const md = rich.markdown;
const syntax = rich.syntax;
const ws = @import("mod.zig");
const w = ui.widgets;
const C = w.UiContext;
const Rect = w.Rect;
const rect = w.rect;
const Color = ui.theme.Color;
const num = ui.scene.number;

pub const Cache = struct {
    allocator: std.mem.Allocator,
    doc: ?md.Document = null,
    hash: u64 = 0,
    len: usize = 0,

    pub fn init(a: std.mem.Allocator) Cache {
        return .{ .allocator = a };
    }

    pub fn deinit(self: *Cache) void {
        if (self.doc) |*d| d.deinit();
        self.doc = null;
        self.hash = 0;
        self.len = 0;
    }

    pub fn ensure(self: *Cache, source: []const u8) !*const md.Document {
        const h = std.hash.Wyhash.hash(0, source);
        if (self.doc != null and self.hash == h and self.len == source.len) {
            return &self.doc.?;
        }
        var fresh = try md.parse(self.allocator, source);
        errdefer fresh.deinit();
        if (self.doc) |*old| old.deinit();
        self.doc = fresh;
        self.hash = h;
        self.len = source.len;
        return &self.doc.?;
    }
};

fn tokenColor(p: ui.theme.Palette, kind: syntax.TokenKind) Color {
    return switch (kind) {
        .keyword, .diff_hunk => p.info,
        .string, .diff_add => p.success,
        .number => p.warning,
        .comment => p.text_subtle,
        .type_name, .property => p.accent2,
        .func => p.accent,
        .operator, .diff_del => p.danger,
        .punctuation => p.text_muted,
        .plain => p.text,
    };
}

fn alertColor(p: ui.theme.Palette, alert: md.Alert) Color {
    return switch (alert) {
        .note => p.info,
        .tip => p.success,
        .important => p.accent,
        .warning => p.warning,
        .caution => p.danger,
    };
}

fn alertLabel(lang: ws.Language, alert: md.Alert) []const u8 {
    return switch (alert) {
        .note => ws.tr(lang, "NOTE", "注意"),
        .tip => ws.tr(lang, "TIP", "提示"),
        .important => ws.tr(lang, "IMPORTANT", "重要"),
        .warning => ws.tr(lang, "WARNING", "警告"),
        .caution => ws.tr(lang, "CAUTION", "小心"),
    };
}

fn flattenSpans(a: std.mem.Allocator, doc: *const md.Document, range: md.Range) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (range.slice(doc.spans)) |span| {
        switch (span.kind) {
            .soft_break => try out.append(a, ' '),
            .hard_break => try out.append(a, '\n'),
            .code => {
                try out.append(a, '`');
                try out.appendSlice(a, doc.text(span.text));
                try out.append(a, '`');
            },
            else => try out.appendSlice(a, doc.text(span.text)),
        }
    }
    return out.items;
}

fn paintWrapped(c: *C, clip: Rect, x: f32, y: f32, max_w: f32, bytes: []const u8, spec: ui.text.FontSpec, color: Color) !f32 {
    if (bytes.len == 0 or max_w <= 2) return 0;
    var scaled = spec;
    scaled.px *= c.scale;
    var layout = try c.text.layoutLines(c.temp(), bytes, scaled, @max(1, max_w * c.scale), .word, false);
    defer layout.deinit();
    const h = layout.metrics.height / c.scale;
    if (y + h >= clip.y - 4 and y <= clip.bottom() + 4) {
        try layout.emitGlyphs(c.scene, x * c.scale, y * c.scale, color);
    }
    return h;
}

/// Paint a parsed Markdown document starting at `top_y` within horizontal bounds
/// `[area.x, area.right()]`, culling blocks outside `[area.y, area.bottom()]`.
/// Returns total rendered height in DIPs.
pub fn paintDocument(c: *C, area: Rect, doc: *const md.Document, top_y: f32, lang: ws.Language) !f32 {
    if (area.w <= 4) return 0;
    const p = c.palette;
    var y = top_y;
    for (doc.blocks) |block| {
        switch (block.kind) {
            .frontmatter => {
                const raw = block.source.slice(doc.source);
                if (raw.len == 0) continue;
                const h = try paintWrapped(c, area, area.x + 10, y + 6, area.w - 20, raw, .{ .px = 11.5, .mono = true }, p.text_subtle);
                if (y + h + 12 >= area.y and y <= area.bottom()) {
                    try c.border(rect(area.x, y, area.w, h + 12), 8, p.surface, p.border_subtle, 1);
                    _ = try paintWrapped(c, area, area.x + 10, y + 6, area.w - 20, raw, .{ .px = 11.5, .mono = true }, p.text_subtle);
                }
                y += h + 20;
            },
            .heading => {
                const text = try flattenSpans(c.temp(), doc, block.spans);
                const px: f32 = switch (block.level) {
                    1 => 21,
                    2 => 17.5,
                    3 => 15.5,
                    4 => 14,
                    else => 13,
                };
                if (y > top_y) y += if (block.level <= 2) @as(f32, 8) else 4;
                const h = try paintWrapped(c, area, area.x, y, area.w, text, .{ .px = px, .weight = if (block.level <= 2) .bold else .semibold }, p.text);
                y += h + 4;
                if (block.level <= 2 and y >= area.y and y <= area.bottom()) {
                    try c.box(rect(area.x, y, area.w, 1), 0, p.border_subtle);
                    y += 6;
                } else y += 2;
            },
            .paragraph => {
                const text = try flattenSpans(c.temp(), doc, block.spans);
                if (text.len == 0) continue;
                const has_only_code = block.spans.len() == 1 and doc.spans[block.spans.start].kind == .code;
                const h = try paintWrapped(c, area, area.x, y, area.w, text, .{ .px = 13, .mono = has_only_code }, if (has_only_code) p.inline_code_fg else p.text);
                y += h + 9;
            },
            .blockquote, .alert => {
                const accent = if (block.alert) |a| alertColor(p, a) else p.border_strong;
                const text = try flattenSpans(c.temp(), doc, block.spans);
                const inner_x = area.x + 14;
                const inner_w = @max(10, area.w - 20);
                const header_h: f32 = if (block.alert != null) 20 else 0;
                // Measure height first so background box draws behind text
                var layout = try c.text.layoutLines(c.temp(), text, .{ .px = 13 * c.scale }, @max(1, inner_w * c.scale), .word, false);
                defer layout.deinit();
                const text_h = layout.metrics.height / c.scale;
                const box_h = header_h + text_h + 12;
                if (y + box_h >= area.y and y <= area.bottom()) {
                    try c.box(rect(area.x, y, area.w, box_h), 7, ui.theme.withAlpha(accent, if (block.alert != null) 0.10 else 0.06));
                    try c.box(rect(area.x, y + 2, 3, box_h - 4), 1.5, accent);
                    if (block.alert) |a| {
                        try c.labelWeight(rect(inner_x, y + 4, inner_w, 18), alertLabel(lang, a), 11.5, .semibold, accent, false);
                    }
                    try layout.emitGlyphs(c.scene, inner_x * c.scale, (y + 6 + header_h) * c.scale, if (block.alert != null) p.text else p.text_muted);
                }
                y += box_h + 8;
            },
            .list_item => {
                const indent = @min(area.w * 0.4, num(block.indent_depth) * 16);
                const text = try flattenSpans(c.temp(), doc, block.spans);
                const bx = area.x + indent;
                const tx = bx + 20;
                const tw = @max(10, area.right() - tx);
                const h = try paintWrapped(c, area, tx, y, tw, text, .{ .px = 13 }, p.text);
                if (y + h >= area.y and y <= area.bottom()) {
                    switch (block.task) {
                        .checked => {
                            try c.border(rect(bx + 2, y + 3, 13, 13), 3, p.accent_fill, p.accent, 1);
                            try c.icon(.check, rect(bx + 4, y + 5, 9, 9), p.accent_fg);
                        },
                        .unchecked => {
                            try c.border(rect(bx + 2, y + 3, 13, 13), 3, p.surface, p.border_strong, 1);
                        },
                        .none => {
                            if (block.ordered) {
                                var nbuf: [16]u8 = undefined;
                                const marker = try std.fmt.bufPrint(&nbuf, "{d}.", .{block.number});
                                try c.label(rect(bx, y, 18, 18), marker, 12, p.text_muted, false);
                            } else {
                                try c.box(rect(bx + 6, y + 7, 5, 5), 2.5, p.accent);
                            }
                        },
                    }
                }
                y += @max(18, h) + 4;
            },
            .code_block => {
                const code = doc.text(block.raw_code);
                const lang_name = std.mem.trim(u8, doc.text(block.language), " \t\r\n");
                const syn_lang = syntax.normalizeLanguage(lang_name);
                var line_count: usize = 1;
                for (code) |ch| if (ch == '\n') {
                    line_count += 1;
                };
                const line_h: f32 = 18;
                const header_h: f32 = if (lang_name.len > 0) 24 else 0;
                const box_h = header_h + num(line_count) * line_h + 12;
                if (y + box_h >= area.y and y <= area.bottom()) {
                    try c.border(rect(area.x, y, area.w, box_h), 8, p.code_bg, p.code_border, 1);
                    if (header_h > 0) {
                        try c.box(rect(area.x + 1, y + 1, area.w - 2, header_h), 7, p.surface);
                        try c.labelStyled(rect(area.x + 10, y, area.w - 20, header_h), lang_name, .{ .px = 11, .mono = true, .color = p.text_muted });
                    }
                    var lines = std.mem.splitScalar(u8, code, '\n');
                    var carry: syntax.LineState = .{};
                    var ly = y + header_h + 6;
                    const spec = ui.text.FontSpec{ .mono = true, .px = 12 * c.scale };
                    while (lines.next()) |raw_line| : (ly += line_h) {
                        const line = std.mem.trimEnd(u8, raw_line, "\r");
                        const tokens = try syntax.tokenizeLine(c.temp(), syn_lang, line, &carry);
                        if (ly + line_h < area.y or ly > area.bottom()) continue;
                        var l = try c.text.layoutLines(c.temp(), line, spec, 0, .none, false);
                        defer l.deinit();
                        var tok_i: usize = 0;
                        const ox = (area.x + 10) * c.scale;
                        const top = (ly + line_h / 2) * c.scale - l.line_height / 2;
                        for (l.cells.items) |cell| {
                            if (ox + cell.x > (area.right() - 8) * c.scale) break;
                            while (tok_i > 0 and cell.start < tokens[tok_i - 1].start + tokens[tok_i - 1].len) tok_i -= 1;
                            while (tok_i < tokens.len and cell.start >= tokens[tok_i].start + tokens[tok_i].len) tok_i += 1;
                            const q = cell.g.rect;
                            if (q[2] == 0 or q[3] == 0) continue;
                            const ink = if (tok_i < tokens.len) tokenColor(p, tokens[tok_i].kind) else p.text;
                            try c.scene.glyph(
                                .{ @round(ox + cell.x + cell.g.bearing[0]), @round(top + l.metrics.ascent - cell.g.bearing[1]), num(q[2]) * cell.g.scale, num(q[3]) * cell.g.scale },
                                .{ num(q[0]), num(q[1]), num(q[0] + q[2]), num(q[1] + q[3]) },
                                ink,
                                cell.g.is_color,
                            );
                        }
                    }
                }
                y += box_h + 9;
            },
            .table => {
                const cells = block.cells.slice(doc.table_cells);
                const col_count = @max(@as(usize, 1), block.alignments.len());
                const row_count = @max(@as(usize, 1), block.row_count);
                const row_h: f32 = 26;
                const table_h = num(row_count) * row_h;
                if (y + table_h >= area.y and y <= area.bottom()) {
                    try c.border(rect(area.x, y, area.w, table_h), 7, p.surface, p.border_subtle, 1);
                    const col_w = area.w / num(col_count);
                    try c.box(rect(area.x + 1, y + 1, area.w - 2, row_h - 1), 6, p.surface_raised);
                    for (1..row_count) |ri| try c.box(rect(area.x, y + num(ri) * row_h, area.w, 1), 0, p.border_subtle);
                    for (1..col_count) |ci| try c.box(rect(area.x + num(ci) * col_w, y, 1, table_h), 0, p.border_subtle);
                    for (cells) |cell| {
                        if (cell.row >= row_count or cell.column >= col_count) continue;
                        const cr = rect(area.x + num(cell.column) * col_w + 6, y + num(cell.row) * row_h, col_w - 12, row_h);
                        const txt = if (cell.spans.len() > 0) try flattenSpans(c.temp(), doc, cell.spans) else doc.text(cell.text);
                        try c.labelWeight(cr, txt, 12, if (cell.header) .semibold else .regular, if (cell.header) p.text else p.text_muted, false);
                    }
                }
                y += table_h + 10;
            },
            .thematic_break => {
                if (y + 8 >= area.y and y <= area.bottom()) {
                    try c.box(rect(area.x, y + 4, area.w, 1), 0, p.border);
                }
                y += 12;
            },
        }
    }
    return y - top_y;
}

/// Convenience entry point for short Markdown bodies (PR descriptions, comments)
/// parsed in the frame arena without retaining persistent allocations.
pub fn paintSnippet(c: *C, area: Rect, top_y: f32, source: []const u8, lang: ws.Language) !f32 {
    if (source.len == 0) return 0;
    var doc = try md.parse(c.temp(), source);
    defer doc.deinit();
    return paintDocument(c, area, &doc, top_y, lang);
}
