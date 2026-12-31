//! Release notes keep a compact Kit view across frames and palette changes.
const std = @import("std");
const ui = @import("ui");
const md = ui.static_markdown;
const m = @import("mod.zig");
const l = @import("controls.zig");
const w = ui.widgets;
const rect = w.rect;
const px = 12.5;
const leading = 1.55;

fn spans(p: *l.Pane, doc: *const md.Document, body: md.Text, x: f32, y: f32, width: f32, size: f32, bold: bool) !f32 {
    const c = p.f.c;
    const plain = [_]md.Run{.{ .end = body.bytes.len }};
    const src = if (body.runs.len > 0) body.runs else &plain;
    if (body.bytes.len == 0) return 0;
    const base = ui.text.FontSpec{ .px = size * c.scale, .weight = if (bold) .semibold else .regular };
    var borrowed = try c.text.layoutLinesReadOnly(c.temp(), body.bytes, base, @max(1, width) * c.scale, .word, false);
    defer borrowed.deinit();
    const layout = borrowed.get();
    const lh = size * leading;
    // A single plain line already has its final glyphs and metrics.
    if (body.runs.len == 0 and layout.lines.items.len == 1) {
        if (y + lh > p.view.y and y < p.view.bottom()) {
            const top = (y + lh / 2) * c.scale - (layout.metrics.ascent + layout.metrics.descent) / 2;
            try layout.emitGlyphs(c.scene, x * c.scale, top, c.palette.text);
        }
        return lh;
    }
    var si: usize = 0;
    for (layout.lines.items, 0..) |line, row| {
        const top = y + l.num(row) * lh;
        if (top + lh <= p.view.y or top >= p.view.bottom()) continue;
        while (si < src.len and src[si].end <= line.from) si += 1;
        var pieces: std.ArrayList(ui.text.InlineSpan) = .empty;
        var links: std.ArrayList(struct { lo: usize, hi: usize, id: u32 }) = .empty;
        var strikes: std.ArrayList(struct { lo: usize, hi: usize }) = .empty;
        var runs_len: usize = 0;
        for (src[si..], si..) |sp, i| {
            const start = if (i == 0) 0 else src[i - 1].end;
            if (start >= line.to) break;
            const text = body.bytes[@max(start, line.from)..@min(sp.end, line.to)];
            if (text.len == 0) continue;
            const link = sp.link_id != 0;
            const code = sp.code;
            try pieces.append(c.temp(), .{ .text = text, .spec = .{ .px = size * c.scale, .weight = if (bold or sp.strong) .semibold else .regular, .italic = sp.italic, .mono = code }, .color = if (link) c.palette.accent else if (code) c.palette.inline_code_fg else c.palette.text });
            if (link) try links.append(c.temp(), .{ .lo = runs_len, .hi = runs_len + text.len, .id = sp.link_id });
            if (sp.strike) try strikes.append(c.temp(), .{ .lo = runs_len, .hi = runs_len + text.len });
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
            const url = doc.linkUrl(link.id);
            const left = shaped.xForByteOffset(link.lo) / c.scale;
            const right = shaped.xForByteOffset(link.hi) / c.scale;
            const hit = try c.control(w.childId(w.childId(m.keyed(m.id("notes.link"), url), link.id), line.from + link.lo), rect(x + left, top, right - left, lh), true);
            if (hit.hovered) try c.box(rect(x + left, top + lh - 2, right - left, 1), 0, c.palette.accent);
            if (hit.clicked and (std.mem.startsWith(u8, url, "https://") or std.mem.startsWith(u8, url, "http://"))) try p.f.emit(.{ .open_url = url });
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
        const parsed = try md.Document.init(s.allocator, c.temp(), body);
        if (s.release_document) |*old| old.deinit();
        s.release_document = parsed;
        s.updater_notes_scroll.offset = 0;
    }
    const doc = &s.release_document.?;
    for (doc.rows) |row| {
        const r = pane.body;
        const start = pane.y;
        const quote_inset: f32 = if (row.quote == .none) 0 else 12;
        const indent: f32 = if (row.depth == 0) 0 else 18 + l.num(row.depth - 1) * 14;
        const inset = @min(r.w / 3, quote_inset + indent);
        const x = r.x + inset;
        const width = r.w - inset;
        if (row.marker.len > 0 and start + px * leading > inner.y and start < inner.bottom()) {
            try c.label(rect(x - 18, start, 18, px * leading), row.marker, px, c.palette.text_muted, false);
        }
        switch (row.content) {
            .code => |code| {
                var borrowed = try c.text.layoutLinesReadOnly(c.temp(), code, .{ .px = px * c.scale, .mono = true }, @max(1, width - 20) * c.scale, .word, false);
                defer borrowed.deinit();
                var laid = borrowed.get().*;
                laid.line_height = px * leading * c.scale;
                const cell = pane.spacedRow(l.num(laid.lines.items.len) * px * leading + 12, 7).inset(.{ .left = inset });
                if (!cell.intersect(inner).isEmpty()) {
                    try c.box(cell, 7, c.palette.code_bg);
                    try laid.emitGlyphs(c.scene, (cell.x + 10) * c.scale, (cell.y + 6) * c.scale, c.palette.text);
                }
            },
            .cells => |cells| {
                const cw = width / l.num(@max(1, cells.columns));
                var rh: f32 = px * leading + 8;
                for (cells.items, 0..) |cell, i| {
                    rh = @max(rh, 8 + try spans(&pane, doc, cell, x + l.num(i) * cw + 5, start + 4, cw - 10, px, cells.header));
                }
                try c.divider(rect(x, start + rh - 1, width, 1));
                pane.y += rh;
                if (cells.last) pane.y += 7;
            },
            .rule => try w.divider(c, pane.spacedRow(1, 8), false),
            .text => |t| {
                const size = if (t.heading > 0) @max(px, 17 - l.num(t.heading)) else px;
                pane.y += try spans(&pane, doc, t.body, x, start, width, size, t.heading > 0);
                pane.y += 6;
            },
        }
        if (row.quote != .none) {
            try c.box(rect(r.x, start, 3, @max(0, pane.y - start - 6)), 1.5, if (row.quote == .alert) c.palette.accent else c.palette.border_strong);
        }
    }
    try pane.finish();
}

test "a cached plain line emits the same glyphs as an unstyled inline run" {
    const t = std.testing;
    const c = try w.UiContext.init(t.allocator, null);
    defer c.deinit();
    var state = m.SettingsState.init(t.allocator);
    defer state.deinit();
    var frame = m.Frame{ .c = c, .s = &state };
    var scroll: m.Scroll = .{};
    for ([_]f32{ 1, 1.25, 2 }, 0..) |scale, i| {
        try c.beginFrame(900, 720, scale, @as(f64, @floatFromInt(i)) / 60);
        {
            var pane = try l.Pane.begin(&frame, c.viewport, 360, m.id("test.notes.glyphs"), &scroll);
            defer pane.restore();
            for ([_]m.Str{ "Open a project", "版本 1.2", "العربية 42" }, 0..) |label, index| {
                var doc = try md.Document.init(t.allocator, c.temp(), label);
                defer doc.deinit();
                const body = doc.rows[0].content.text.body;
                try t.expectEqual(0, body.runs.len);
                const first = c.scene.items.items.len;
                const height = try spans(&pane, &doc, body, 3.25, 20.5, 320, px, index == 1);
                const middle = c.scene.items.items.len;
                const run = md.Text{ .bytes = label, .runs = &.{.{ .end = label.len }} };
                try t.expectEqual(height, try spans(&pane, &doc, run, 3.25, 20.5, 320, px, index == 1));
                const items = c.scene.items.items;
                try t.expect(middle > first);
                try t.expectEqualDeep(items[first..middle], items[middle..]);
            }
            try pane.finish();
        }
        _ = try c.finishFrame(false);
    }
}
