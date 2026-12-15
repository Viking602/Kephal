//! Release notes use the same Markdown parser as the timeline.
const std = @import("std");
const ui = @import("ui");
const md = @import("rich").markdown;
const m = @import("mod.zig");
const l = @import("controls.zig");
const w = ui.widgets;
const rect = w.rect;
const px = 12.5;
const leading = 1.55;

fn spans(p: *l.Pane, doc: *const md.Document, range: md.Range, x: f32, y: f32, width: f32, size: f32, bold: bool) !f32 {
    const c = p.f.c;
    const src = range.slice(doc.spans);
    var bytes: std.ArrayList(u8) = .empty;
    const ends = try c.temp().alloc(usize, src.len);
    for (src, ends) |span, *end| {
        try bytes.appendSlice(c.temp(), switch (span.kind) {
            .hard_break => "\n",
            .soft_break => " ",
            else => doc.text(span.text),
        });
        end.* = bytes.items.len;
    }
    if (bytes.items.len == 0) return 0;
    const base = ui.text.FontSpec{ .px = size * c.scale, .weight = if (bold) .semibold else .regular };
    var layout = try c.text.layoutLines(c.temp(), bytes.items, base, @max(1, width) * c.scale, .word, false);
    defer layout.deinit();
    const lh = size * leading;
    var si: usize = 0;
    for (layout.lines.items, 0..) |line, row| {
        const top = y + l.num(row) * lh;
        if (top + lh <= p.view.y or top >= p.view.bottom()) continue;
        while (si < ends.len and ends[si] <= line.from) si += 1;
        var pieces: std.ArrayList(ui.text.InlineSpan) = .empty;
        var links: std.ArrayList(struct { lo: usize, hi: usize, url: m.Str }) = .empty;
        var strikes: std.ArrayList(struct { lo: usize, hi: usize }) = .empty;
        var runs_len: usize = 0;
        for (src[si..], si..) |sp, i| {
            const start = if (i == 0) 0 else ends[i - 1];
            if (start >= line.to) break;
            const text = bytes.items[@max(start, line.from)..@min(ends[i], line.to)];
            if (text.len == 0) continue;
            const link = sp.url != null;
            const code = sp.kind == .code;
            try pieces.append(c.temp(), .{ .text = text, .spec = .{ .px = size * c.scale, .weight = if (bold or sp.style.strong or sp.kind == .strong) .semibold else .regular, .italic = sp.style.emphasis or sp.kind == .emphasis, .mono = code }, .color = if (link) c.palette.accent else if (code) c.palette.inline_code_fg else c.palette.text });
            if (sp.url) |url| try links.append(c.temp(), .{ .lo = runs_len, .hi = runs_len + text.len, .url = doc.text(url) });
            if (sp.style.strikethrough or sp.kind == .strikethrough) try strikes.append(c.temp(), .{ .lo = runs_len, .hi = runs_len + text.len });
            runs_len += text.len;
        }
        if (pieces.items.len == 0) continue;
        var shaped = try c.text.shapeInline(pieces.items);
        defer shaped.deinit();
        const baseline = (top + lh / 2) * c.scale + (shaped.ascent - shaped.descent) / 2;
        try shaped.emit(c.scene, x * c.scale, baseline, c.palette.text);
        for (strikes.items) |stroke| {
            const left = shaped.xForByteOffset(stroke.lo) / c.scale;
            const right = shaped.xForByteOffset(stroke.hi) / c.scale;
            try c.box(rect(x + left, baseline / c.scale - size * 0.30, right - left, 1), 0, c.palette.text_muted);
        }
        for (links.items) |link| {
            const left = shaped.xForByteOffset(link.lo) / c.scale;
            const right = shaped.xForByteOffset(link.hi) / c.scale;
            const hit = try c.control(w.childId(w.childId(m.keyed(m.id("notes.link"), link.url), range.start), line.from + link.lo), rect(x + left, top, right - left, lh), true);
            if (hit.hovered) try c.box(rect(x + left, top + lh - 2, right - left, 1), 0, c.palette.accent);
            if (hit.clicked and (std.mem.startsWith(u8, link.url, "https://") or std.mem.startsWith(u8, link.url, "http://"))) try p.f.emit(.{ .open_url = link.url });
        }
    }
    return l.num(layout.lines.items.len) * lh;
}
pub fn paint(p: *l.Pane, body: m.Str) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const box = p.row(176);
    if (box.intersect(p.view).isEmpty()) return;
    try c.border(box, 10, c.palette.surface, c.palette.border_subtle, 1 / c.scale);
    const inner = box.inset(.all(10));
    var pane = try l.Pane.begin(f, inner, inner.w, m.id("updater.notes.pane"), &s.updater_notes_scroll);
    defer pane.restore();
    if (s.release_document == null or !m.equal(s.release_document.?.source, body)) {
        const parsed = try md.parse(s.allocator, body);
        if (s.release_document) |*old| old.deinit();
        s.release_document = parsed;
        s.updater_notes_scroll.offset = 0;
    }
    const doc = &s.release_document.?;
    for (doc.blocks) |block| {
        const r = pane.body;
        switch (block.kind) {
            .code_block, .frontmatter => {
                const code = if (block.kind == .code_block) doc.text(block.raw_code) else block.source.slice(doc.source);
                var laid = try c.text.layoutLines(c.temp(), code, .{ .px = px * c.scale, .mono = true }, @max(1, r.w - 20) * c.scale, .word, false);
                defer laid.deinit();
                laid.line_height = px * leading * c.scale;
                const cell = pane.spacedRow(l.num(laid.lines.items.len) * px * leading + 12, 7);
                if (!cell.intersect(inner).isEmpty()) {
                    try c.box(cell, 7, c.palette.code_bg);
                    try laid.emitGlyphs(c.scene, (cell.x + 10) * c.scale, (cell.y + 6) * c.scale, c.palette.text);
                }
            },
            .table => {
                const cols = @max(1, block.alignments.len());
                const cw = r.w / l.num(cols);
                const cells = block.cells.slice(doc.table_cells);
                var pos: usize = 0;
                for (0..block.row_count) |i| {
                    var rh: f32 = px * leading + 8;
                    while (pos < cells.len and cells[pos].row == i) : (pos += 1) {
                        const cell = cells[pos];
                        rh = @max(rh, 8 + try spans(&pane, doc, cell.spans, r.x + l.num(cell.column) * cw + 5, pane.y + 4, cw - 10, px, cell.header));
                    }
                    try c.box(rect(r.x, pane.y + rh - 1, r.w, 1), 0, c.palette.border_subtle);
                    pane.y += rh;
                }
                pane.y += 7;
            },
            .thematic_break => {
                try w.divider(c, pane.spacedRow(1, 8), false);
            },
            else => {
                var inset: f32 = 0;
                const heading = block.kind == .heading;
                const start = pane.y;
                const size = if (heading) @max(px, 17 - l.num(block.level)) else px;
                if (block.kind == .list_item) {
                    inset = @min(r.w / 3, 18 + l.num(block.indent_depth) * 14);
                    const marker = if (block.task == .checked) "☑" else if (block.task == .unchecked) "☐" else if (block.ordered) try f.fmt("{d}.", .{block.number}) else "•";
                    try c.label(rect(r.x + inset - 18, start, 18, px * leading), marker, px, c.palette.text_muted, false);
                } else if (block.kind == .blockquote or block.kind == .alert) inset = 12;
                const h = try spans(&pane, doc, block.spans, r.x + inset, start, r.w - inset, size, heading);
                if (block.kind == .blockquote or block.kind == .alert) try c.box(rect(r.x, start, 3, h), 1.5, if (block.kind == .alert) c.palette.accent else c.palette.border_strong);
                pane.y += h + 6;
            },
        }
    }
    try pane.finish();
}
