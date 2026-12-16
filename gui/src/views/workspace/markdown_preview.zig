//! Lightweight GPU-accelerated Markdown renderer for Workspace previews
//! (Markdown files in Files tab and PR descriptions/comments in GitHub tab).
const std = @import("std");
const ui = @import("ui");
const rich = @import("rich");
const md = rich.markdown;
const syntax = rich.syntax;
const tr = ws.tr;
const ws = @import("mod.zig");
const w = ui.widgets;
const C = w.UiContext;
const Rect = w.Rect;
const rect = w.rect;
const Color = ui.theme.Color;
const num = ui.scene.number;

pub const image_base_id: u64 = 0x57534d44494d4700;

pub const CachedParaLine = struct {
    line: ui.text.ShapedLine,
    y_off: f32,
    line_h: f32,
    code_boxes: []const [2]f32 = &.{},
};

pub const CachedParagraph = struct {
    lines: []CachedParaLine = &.{},
    height: f32 = 0,
    touched: u64 = 0,

    fn deinit(self: *CachedParagraph, a: std.mem.Allocator) void {
        for (self.lines) |*pl| {
            pl.line.deinit();
            if (pl.code_boxes.len > 0) a.free(pl.code_boxes);
        }
        if (self.lines.len > 0) a.free(self.lines);
        self.* = .{};
    }
};

pub const CachedCodeBlock = struct {
    lines: []?ui.text.ShapedLine = &.{},
    touched: u64 = 0,

    fn deinit(self: *CachedCodeBlock, a: std.mem.Allocator) void {
        for (self.lines) |*slot| {
            if (slot.*) |*sl| sl.deinit();
        }
        if (self.lines.len > 0) a.free(self.lines);
        self.* = .{};
    }
};

pub const Cache = struct {
    allocator: std.mem.Allocator,
    doc: ?md.Document = null,
    normalized: ?[]u8 = null,
    hash: u64 = 0,
    len: usize = 0,
    version: ?u64 = null,
    dark: bool = false,
    theme_dependent: bool = false,
    heights: std.ArrayList(f32) = .empty,
    layout_sig: u64 = 0,
    paragraphs: std.AutoHashMapUnmanaged(u64, CachedParagraph) = .empty,
    code_blocks: std.AutoHashMapUnmanaged(usize, CachedCodeBlock) = .empty,

    pub fn init(a: std.mem.Allocator) Cache {
        return .{ .allocator = a };
    }

    pub fn clearLayout(self: *Cache) void {
        var pit = self.paragraphs.valueIterator();
        while (pit.next()) |p| p.deinit(self.allocator);
        self.paragraphs.clearRetainingCapacity();
        var cit = self.code_blocks.valueIterator();
        while (cit.next()) |cb| cb.deinit(self.allocator);
        self.code_blocks.clearRetainingCapacity();
        self.heights.clearRetainingCapacity();
        self.layout_sig = 0;
    }

    pub fn deinit(self: *Cache) void {
        self.clearLayout();
        self.paragraphs.deinit(self.allocator);
        self.code_blocks.deinit(self.allocator);
        self.heights.deinit(self.allocator);
        if (self.doc) |*d| d.deinit();
        if (self.normalized) |n| self.allocator.free(n);
        self.doc = null;
        self.normalized = null;
        self.hash = 0;
        self.len = 0;
        self.version = null;
        self.dark = false;
        self.theme_dependent = false;
    }

    pub fn ensure(self: *Cache, source: []const u8) !*const md.Document {
        return self.ensureForTheme(source, self.dark);
    }

    pub fn ensureForTheme(self: *Cache, source: []const u8, dark: bool) !*const md.Document {
        return self.ensureForThemeVersioned(source, dark, null);
    }

    pub fn ensureForThemeVersioned(self: *Cache, source: []const u8, dark: bool, version: ?u64) !*const md.Document {
        if (version) |ver| {
            if (self.doc != null and self.version != null and self.version.? == ver and self.len == source.len and (!self.theme_dependent or self.dark == dark)) {
                return &self.doc.?;
            }
        }
        const h = std.hash.Wyhash.hash(0, source);
        if (self.doc != null and self.hash == h and self.len == source.len and (!self.theme_dependent or self.dark == dark)) {
            self.version = version;
            return &self.doc.?;
        }
        const owned = try preprocessHtmlAllocForTheme(self.allocator, source, dark);
        errdefer self.allocator.free(owned);
        var fresh = try md.parse(self.allocator, owned);
        errdefer fresh.deinit();
        self.clearLayout();
        if (self.doc) |*old| old.deinit();
        if (self.normalized) |old_n| self.allocator.free(old_n);
        self.doc = fresh;
        self.normalized = owned;
        self.hash = h;
        self.len = source.len;
        self.version = version;
        self.dark = dark;
        self.theme_dependent = std.ascii.findIgnoreCase(source, "<picture") != null;
        return &self.doc.?;
    }

    pub fn paintCached(
        self: *Cache,
        c: *C,
        area: Rect,
        top_y: f32,
        source: []const u8,
        version: ?u64,
        lang: ws.Language,
        diagrams: DiagramPainter,
        images: ImageResolver,
        doc_path: []const u8,
    ) !f32 {
        return self.paintCachedClipped(c, area, area, top_y, source, version, lang, diagrams, images, doc_path);
    }

    pub fn paintCachedClipped(
        self: *Cache,
        c: *C,
        area: Rect,
        cull: Rect,
        top_y: f32,
        source: []const u8,
        version: ?u64,
        lang: ws.Language,
        diagrams: DiagramPainter,
        images: ImageResolver,
        doc_path: []const u8,
    ) !f32 {
        const doc = try self.ensureForThemeVersioned(source, c.palette.dark, version);
        if (doc.blocks.len == 0) return 0;
        const wq: i32 = @intFromFloat(@round(area.w * 4));
        const sq: i32 = @intFromFloat(@round(c.scale * 16));
        const sig_data = extern struct {
            doc_hash: u64,
            doc_len: usize,
            wq: i32,
            sq: i32,
            flags: u32,
            _pad: u32 = 0,
        }{
            .doc_hash = self.hash,
            .doc_len = self.len,
            .wq = wq,
            .sq = sq,
            .flags = (@as(u32, @intFromBool(c.palette.dark)) << 0) | (@as(u32, @intFromEnum(c.palette.preset)) << 1),
        };
        const sig = std.hash.Wyhash.hash(0x6d646c61, std.mem.asBytes(&sig_data));
        if (self.layout_sig != sig or self.heights.items.len != doc.blocks.len) {
            self.clearLayout();
            try self.heights.resize(self.allocator, doc.blocks.len);
            @memset(self.heights.items, 0);
            self.layout_sig = sig;
        }
        return paintBlocks(c, area, cull, doc, top_y, lang, diagrams, images, doc_path, self.heights.items, self);
    }
};

fn extractHtmlAttr(tag: []const u8, attr: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i + attr.len + 2 <= tag.len) : (i += 1) {
        if (i > 0 and !std.ascii.isWhitespace(tag[i - 1])) continue;
        if (!std.ascii.eqlIgnoreCase(tag[i..][0..attr.len], attr)) continue;
        var j = i + attr.len;
        while (j < tag.len and std.ascii.isWhitespace(tag[j])) : (j += 1) {}
        if (j >= tag.len or tag[j] != '=') continue;
        j += 1;
        while (j < tag.len and std.ascii.isWhitespace(tag[j])) : (j += 1) {}
        if (j >= tag.len) return null;
        const quote = tag[j];
        if (quote == '"' or quote == '\'') {
            j += 1;
            const end = std.mem.indexOfScalarPos(u8, tag, j, quote) orelse return null;
            return tag[j..end];
        }
    }
    return null;
}

fn firstSrcsetUrl(srcset: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, srcset, " \t\r\n");
    const first_item = if (std.mem.indexOfScalar(u8, trimmed, ',')) |ci| trimmed[0..ci] else trimmed;
    const item = std.mem.trim(u8, first_item, " \t\r\n");
    const end = std.mem.indexOfAny(u8, item, " \t") orelse item.len;
    return item[0..end];
}

fn pickPictureImage(block: []const u8, dark: bool) struct { src: []const u8, alt: []const u8 } {
    var chosen: []const u8 = "";
    var fallback_src: []const u8 = "";
    var alt: []const u8 = "";
    var pos: usize = 0;
    while (pos < block.len) {
        const lt = std.mem.indexOfScalarPos(u8, block, pos, '<') orelse break;
        const gt = std.mem.indexOfScalarPos(u8, block, lt + 1, '>') orelse break;
        const tag = block[lt + 1 .. gt];
        const t = std.mem.trim(u8, tag, " \t\r\n");
        pos = gt + 1;
        if (std.ascii.startsWithIgnoreCase(t, "source")) {
            const media = extractHtmlAttr(tag, "media") orelse "";
            const srcset = extractHtmlAttr(tag, "srcset") orelse "";
            const url = firstSrcsetUrl(srcset);
            if (url.len == 0) continue;
            const wants_dark = std.ascii.findIgnoreCase(media, "prefers-color-scheme") != null and std.ascii.findIgnoreCase(media, "dark") != null;
            const wants_light = std.ascii.findIgnoreCase(media, "prefers-color-scheme") != null and std.ascii.findIgnoreCase(media, "light") != null;
            if ((dark and wants_dark) or (!dark and wants_light)) {
                chosen = url;
            } else if (media.len == 0 and chosen.len == 0) {
                chosen = url;
            }
        } else if (std.ascii.startsWithIgnoreCase(t, "img")) {
            if (extractHtmlAttr(tag, "src")) |s| fallback_src = s;
            if (extractHtmlAttr(tag, "alt")) |a_val| alt = a_val;
        }
    }
    return .{ .src = if (chosen.len > 0) chosen else fallback_src, .alt = alt };
}

/// Convert common GitHub README HTML tags (`<div>`, `<p>`, `<picture>`, `<img>`,
/// `<a>`, `<strong>`, `<em>`, `<code>`, `<br>`, `<h1..h6>`) into clean Markdown
/// outside fenced code blocks so workspace previews render cleanly without raw tags.
pub fn preprocessHtmlAlloc(a: std.mem.Allocator, src: []const u8) ![]u8 {
    return preprocessHtmlAllocForTheme(a, src, false);
}

pub fn preprocessHtmlAllocForTheme(a: std.mem.Allocator, src: []const u8, dark: bool) ![]u8 {
    if (std.mem.indexOfScalar(u8, src, '<') == null) return a.dupe(u8, src);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.ensureTotalCapacity(a, src.len);

    var i: usize = 0;
    var in_fence = false;
    var at_line_start = true;
    while (i < src.len) {
        if (at_line_start) {
            var lead = i;
            while (lead < src.len and (src[lead] == ' ' or src[lead] == '\t')) : (lead += 1) {}
            if (std.mem.startsWith(u8, src[lead..], "```") or std.mem.startsWith(u8, src[lead..], "~~~")) {
                in_fence = !in_fence;
                const nl = std.mem.indexOfScalarPos(u8, src, i, '\n') orelse src.len;
                const end = if (nl < src.len) nl + 1 else src.len;
                try out.appendSlice(a, src[i..end]);
                i = end;
                at_line_start = true;
                continue;
            }
        }
        if (in_fence) {
            const nl = std.mem.indexOfScalarPos(u8, src, i, '\n') orelse src.len;
            const end = if (nl < src.len) nl + 1 else src.len;
            try out.appendSlice(a, src[i..end]);
            i = end;
            at_line_start = true;
            continue;
        }
        if (src[i] == '<') {
            // HTML comment <!-- ... -->
            if (std.mem.startsWith(u8, src[i..], "<!--")) {
                if (std.mem.indexOfPos(u8, src, i + 4, "-->")) |ce| {
                    i = ce + 3;
                    continue;
                }
            }
            // <picture>...</picture> -> emit theme-matched Markdown image `![alt](src)`
            if (std.ascii.startsWithIgnoreCase(src[i..], "<picture")) {
                if (std.ascii.findIgnoreCase(src[i..], "</picture>")) |rel_pe| {
                    const pe = i + rel_pe;
                    const block = src[i .. pe + 10];
                    const picked = pickPictureImage(block, dark);
                    if (picked.src.len > 0) {
                        try out.appendSlice(a, "![");
                        try out.appendSlice(a, picked.alt);
                        try out.appendSlice(a, "](");
                        try out.appendSlice(a, picked.src);
                        try out.append(a, ')');
                    } else if (picked.alt.len > 0) {
                        try out.appendSlice(a, "**");
                        try out.appendSlice(a, picked.alt);
                        try out.appendSlice(a, "**");
                    }
                    i = pe + 10;
                    at_line_start = false;
                    continue;
                }
            }
            if (std.mem.indexOfScalarPos(u8, src, i + 1, '>')) |gt| {
                const raw_tag = src[i + 1 .. gt];
                const trimmed = std.mem.trim(u8, raw_tag, " \t\r\n");
                if (trimmed.len > 0 and (std.ascii.isAlphabetic(trimmed[0]) or trimmed[0] == '/')) {
                    const closing = trimmed[0] == '/';
                    const name_start: usize = if (closing) 1 else 0;
                    var name_end = name_start;
                    while (name_end < trimmed.len and (std.ascii.isAlphanumeric(trimmed[name_end]) or trimmed[name_end] == '-')) : (name_end += 1) {}
                    const tag_name = trimmed[name_start..name_end];

                    if (std.ascii.eqlIgnoreCase(tag_name, "br")) {
                        try out.appendSlice(a, "\n");
                        i = gt + 1;
                        at_line_start = true;
                        continue;
                    } else if (std.ascii.eqlIgnoreCase(tag_name, "hr")) {
                        try out.appendSlice(a, "\n\n---\n\n");
                        i = gt + 1;
                        at_line_start = true;
                        continue;
                    } else if (std.ascii.eqlIgnoreCase(tag_name, "div") or
                        std.ascii.eqlIgnoreCase(tag_name, "p") or
                        std.ascii.eqlIgnoreCase(tag_name, "center") or
                        std.ascii.eqlIgnoreCase(tag_name, "details") or
                        std.ascii.eqlIgnoreCase(tag_name, "section") or
                        std.ascii.eqlIgnoreCase(tag_name, "header") or
                        std.ascii.eqlIgnoreCase(tag_name, "table") or
                        std.ascii.eqlIgnoreCase(tag_name, "tr"))
                    {
                        if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(a, '\n');
                        if (closing) try out.append(a, '\n');
                        i = gt + 1;
                        at_line_start = true;
                        continue;
                    } else if (std.ascii.eqlIgnoreCase(tag_name, "summary")) {
                        try out.appendSlice(a, if (closing) "**\n\n" else "\n\n**");
                        i = gt + 1;
                        at_line_start = closing;
                        continue;
                    } else if (std.ascii.eqlIgnoreCase(tag_name, "strong") or std.ascii.eqlIgnoreCase(tag_name, "b")) {
                        try out.appendSlice(a, "**");
                        i = gt + 1;
                        at_line_start = false;
                        continue;
                    } else if (std.ascii.eqlIgnoreCase(tag_name, "em") or std.ascii.eqlIgnoreCase(tag_name, "i")) {
                        try out.append(a, '*');
                        i = gt + 1;
                        at_line_start = false;
                        continue;
                    } else if (std.ascii.eqlIgnoreCase(tag_name, "code") or std.ascii.eqlIgnoreCase(tag_name, "kbd")) {
                        try out.append(a, '`');
                        i = gt + 1;
                        at_line_start = false;
                        continue;
                    } else if (std.ascii.eqlIgnoreCase(tag_name, "img")) {
                        const img_src = extractHtmlAttr(raw_tag, "src") orelse "";
                        const img_alt = extractHtmlAttr(raw_tag, "alt") orelse "";
                        if (img_src.len > 0) {
                            try out.appendSlice(a, "![");
                            try out.appendSlice(a, img_alt);
                            try out.appendSlice(a, "](");
                            try out.appendSlice(a, img_src);
                            try out.appendSlice(a, ") ");
                        } else if (img_alt.len > 0) {
                            try out.append(a, '`');
                            try out.appendSlice(a, img_alt);
                            try out.appendSlice(a, "` ");
                        }
                        i = gt + 1;
                        at_line_start = false;
                        continue;
                    } else if (std.ascii.eqlIgnoreCase(tag_name, "a")) {
                        if (!closing) {
                            if (std.ascii.findIgnoreCase(src[gt + 1 ..], "</a>")) |rel_ae| {
                                const ae = gt + 1 + rel_ae;
                                const inner_raw = src[gt + 1 .. ae];
                                const href = extractHtmlAttr(raw_tag, "href") orelse "";
                                const inner_clean = try preprocessHtmlAllocForTheme(a, inner_raw, dark);
                                defer a.free(inner_clean);
                                const lbl = std.mem.trim(u8, inner_clean, " \t\r\n");
                                if (lbl.len > 0 and href.len > 0) {
                                    try out.append(a, '[');
                                    try out.appendSlice(a, lbl);
                                    try out.appendSlice(a, "](");
                                    try out.appendSlice(a, href);
                                    try out.append(a, ')');
                                } else if (lbl.len > 0) {
                                    try out.appendSlice(a, lbl);
                                }
                                i = ae + 4;
                                at_line_start = false;
                                continue;
                            }
                        }
                        i = gt + 1;
                        at_line_start = false;
                        continue;
                    } else if (tag_name.len == 2 and (tag_name[0] == 'h' or tag_name[0] == 'H') and tag_name[1] >= '1' and tag_name[1] <= '6') {
                        if (!closing) {
                            const lvl: usize = tag_name[1] - '0';
                            if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(a, '\n');
                            for (0..lvl) |_| try out.append(a, '#');
                            try out.append(a, ' ');
                        } else {
                            try out.appendSlice(a, "\n\n");
                        }
                        i = gt + 1;
                        at_line_start = closing;
                        continue;
                    } else if (std.ascii.eqlIgnoreCase(tag_name, "source") or std.ascii.eqlIgnoreCase(tag_name, "span") or std.ascii.eqlIgnoreCase(tag_name, "td") or std.ascii.eqlIgnoreCase(tag_name, "th") or std.ascii.eqlIgnoreCase(tag_name, "sub") or std.ascii.eqlIgnoreCase(tag_name, "sup")) {
                        if (std.ascii.eqlIgnoreCase(tag_name, "td") or std.ascii.eqlIgnoreCase(tag_name, "th")) {
                            if (closing) try out.appendSlice(a, "  ");
                        }
                        i = gt + 1;
                        at_line_start = false;
                        continue;
                    }
                }
            }
        }
        const ch = src[i];
        try out.append(a, ch);
        at_line_start = ch == '\n';
        i += 1;
    }
    return out.toOwnedSlice(a);
}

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
        .important => p.accent2,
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

const body_px: f32 = 13.5;
const leading: f32 = 1.68;

fn renderParagraph(c: *C, runs: []const ui.text.InlineSpan, area: Rect, top: f32, line_h: f32, clip: ?Rect) !f32 {
    if (runs.len == 0) return 0;
    var paragraph = try c.text.shapeInline(runs);
    defer paragraph.deinit();
    const stops = paragraph.data.stops;
    const cells = paragraph.data.cells;
    var first: usize = 0;
    var run_index: usize = 0;
    var run_start: usize = 0;
    var row_runs: std.ArrayList(ui.text.InlineSpan) = .empty;
    var y = top;
    while (first < stops.len) {
        var end = first;
        var legal = first;
        var width: f32 = 0;
        while (end < stops.len) {
            const stop = stops[end];
            const last = cells[stop.last];
            width += (last.x + last.g.advance - cells[stop.first].x) * (stop.right - stop.left);
            if (width > area.w * c.scale and end > first) break;
            end += 1;
            if (stop.legal) legal = end;
        }
        if (end < stops.len and legal > first) end = legal;
        if (clip) |visible| if (y + line_h > visible.y and y < visible.bottom()) {
            const lo = stops[first].from;
            const hi = stops[end - 1].to;
            while (run_start + runs[run_index].text.len <= lo) {
                run_start += runs[run_index].text.len;
                run_index += 1;
            }
            row_runs.clearRetainingCapacity();
            var start = run_start;
            for (runs[run_index..]) |run| {
                if (start >= hi) break;
                var part = run;
                part.text = run.text[lo -| start..@min(run.text.len, hi - start)];
                try row_runs.append(c.temp(), part);
                start += run.text.len;
            }
            var line = try c.text.shapeInline(row_runs.items);
            defer line.deinit();
            const baseline = (y + line_h * 0.5) * c.scale + (line.ascent - line.descent) * 0.5;
            var offset: usize = 0;
            for (row_runs.items) |run| {
                if (run.spec.mono) {
                    const spans = try line.selectionRects(c.temp(), offset, offset + run.text.len);
                    for (spans) |span| {
                        try c.box(rect(area.x + span[0] / c.scale - 1, y + 2, span[2] / c.scale + 2, line_h - 4), 4, c.palette.inline_code_bg);
                    }
                }
                offset += run.text.len;
            }
            try line.emit(c.scene, area.x * c.scale, baseline, c.palette.text);
        };
        first = end;
        y += line_h;
    }
    return y - top;
}

const PreviewImage = struct {
    url: []const u8,
    alt: []const u8,
    link: []const u8 = "",
    key: u64,
};

fn parseImageSpan(doc: *const md.Document, span: md.InlineSpan, key: u64) ?PreviewImage {
    if (span.kind == .image) {
        const url = doc.text(span.url orelse return null);
        if (url.len == 0) return null;
        return .{ .url = url, .alt = doc.text(span.text), .key = key };
    }
    if (span.kind == .link) {
        const alt_raw = doc.text(span.text);
        if (std.mem.startsWith(u8, alt_raw, "![") and std.mem.endsWith(u8, alt_raw, ")")) {
            const split = std.mem.indexOf(u8, alt_raw, "](") orelse return null;
            const img_url = alt_raw[split + 2 .. alt_raw.len - 1];
            if (img_url.len == 0) return null;
            return .{
                .url = img_url,
                .alt = alt_raw[2..split],
                .link = if (span.url) |u| doc.text(u) else "",
                .key = key,
            };
        }
    }
    return null;
}

fn emitCachedParagraph(c: *C, cp: *const CachedParagraph, area: Rect, top: f32, clip: ?Rect) !f32 {
    if (clip) |visible| {
        for (cp.lines) |pl| {
            const y = top + pl.y_off;
            if (y + pl.line_h <= visible.y or y >= visible.bottom()) continue;
            for (pl.code_boxes) |box| {
                try c.box(rect(area.x + box[0] - 1, y + 2, box[1] + 2, pl.line_h - 4), 4, c.palette.inline_code_bg);
            }
            const baseline = (y + pl.line_h * 0.5) * c.scale + (pl.line.ascent - pl.line.descent) * 0.5;
            try pl.line.emit(c.scene, area.x * c.scale, baseline, c.palette.text);
        }
    }
    return cp.height;
}

fn buildCachedParagraph(c: *C, cache: *Cache, para_key: u64, doc: *const md.Document, range: md.Range, area: Rect, px: f32, weight: ui.text.FontWeight, color: Color) !*const CachedParagraph {
    const a = cache.allocator;
    const max_cached_paras: usize = 256;
    while (cache.paragraphs.count() >= max_cached_paras and !cache.paragraphs.contains(para_key)) {
        var oldest_k: ?u64 = null;
        var oldest_t: u64 = std.math.maxInt(u64);
        var it = cache.paragraphs.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.touched != c.serial and kv.value_ptr.touched < oldest_t) {
                oldest_t = kv.value_ptr.touched;
                oldest_k = kv.key_ptr.*;
            }
        }
        const victim = oldest_k orelse break;
        if (cache.paragraphs.fetchRemove(victim)) |gone| {
            var old = gone.value;
            old.deinit(a);
        }
    }

    var out_lines: std.ArrayList(CachedParaLine) = .empty;
    errdefer {
        for (out_lines.items) |*pl| {
            pl.line.deinit();
            if (pl.code_boxes.len > 0) a.free(pl.code_boxes);
        }
        out_lines.deinit(a);
    }
    var runs: std.ArrayList(ui.text.InlineSpan) = .empty;
    var y_off: f32 = 0;
    const line_h = px * leading;

    const flushRuns = struct {
        fn run(ctx: *C, alloc: std.mem.Allocator, r_items: []const ui.text.InlineSpan, ar: Rect, lh: f32, y_cur: *f32, dest: *std.ArrayList(CachedParaLine)) !void {
            if (r_items.len == 0) return;
            var has_visible = false;
            for (r_items) |it| {
                if (std.mem.trim(u8, it.text, " \t\r\n").len > 0) {
                    has_visible = true;
                    break;
                }
            }
            if (!has_visible) return;
            var paragraph = try ctx.text.shapeInline(r_items);
            defer paragraph.deinit();
            const stops = paragraph.data.stops;
            const cells = paragraph.data.cells;
            var first: usize = 0;
            var run_index: usize = 0;
            var run_start: usize = 0;
            var row_runs: std.ArrayList(ui.text.InlineSpan) = .empty;
            while (first < stops.len) {
                var end = first;
                var legal = first;
                var width: f32 = 0;
                while (end < stops.len) {
                    const stop = stops[end];
                    const last = cells[stop.last];
                    width += (last.x + last.g.advance - cells[stop.first].x) * (stop.right - stop.left);
                    if (width > ar.w * ctx.scale and end > first) break;
                    end += 1;
                    if (stop.legal) legal = end;
                }
                if (end < stops.len and legal > first) end = legal;
                const lo = stops[first].from;
                const hi = stops[end - 1].to;
                while (run_start + r_items[run_index].text.len <= lo) {
                    run_start += r_items[run_index].text.len;
                    run_index += 1;
                }
                row_runs.clearRetainingCapacity();
                var start = run_start;
                for (r_items[run_index..]) |r_it| {
                    if (start >= hi) break;
                    var part = r_it;
                    part.text = r_it.text[lo -| start..@min(r_it.text.len, hi - start)];
                    try row_runs.append(ctx.temp(), part);
                    start += r_it.text.len;
                }
                var line = try ctx.text.shapeInline(row_runs.items);
                errdefer line.deinit();
                var boxes: std.ArrayList([2]f32) = .empty;
                errdefer boxes.deinit(alloc);
                var offset: usize = 0;
                for (row_runs.items) |r_it| {
                    if (r_it.spec.mono) {
                        const spans = try line.selectionRects(ctx.temp(), offset, offset + r_it.text.len);
                        for (spans) |span| {
                            try boxes.append(alloc, .{ span[0] / ctx.scale, span[2] / ctx.scale });
                        }
                    }
                    offset += r_it.text.len;
                }
                const owned_boxes: []const [2]f32 = if (boxes.items.len > 0) try boxes.toOwnedSlice(alloc) else &.{};
                errdefer if (owned_boxes.len > 0) alloc.free(owned_boxes);
                try dest.append(alloc, .{
                    .line = line,
                    .y_off = y_cur.*,
                    .line_h = lh,
                    .code_boxes = owned_boxes,
                });
                first = end;
                y_cur.* += lh;
            }
        }
    }.run;

    for (range.slice(doc.spans), 0..) |span, si| {
        if (parseImageSpan(doc, span, si) != null) continue;
        if (span.kind == .hard_break) {
            const before = y_off;
            try flushRuns(c, a, runs.items, area, line_h, &y_off, &out_lines);
            if (y_off == before) y_off += line_h;
            runs.clearRetainingCapacity();
            continue;
        }
        const bytes = if (span.kind == .soft_break) " " else doc.text(span.text);
        if (bytes.len == 0) continue;
        const code = span.kind == .code;
        try runs.append(c.temp(), .{
            .text = bytes,
            .spec = .{
                .px = (if (code) px * 0.875 else px) * c.scale,
                .weight = if (span.style.strong or span.kind == .strong) .bold else weight,
                .italic = span.style.emphasis or span.kind == .emphasis,
                .mono = code,
            },
            .color = if (span.url != null or span.kind == .link) c.palette.accent else if (code) c.palette.inline_code_fg else color,
        });
    }
    try flushRuns(c, a, runs.items, area, line_h, &y_off, &out_lines);
    const owned_lines = try out_lines.toOwnedSlice(a);
    errdefer {
        for (owned_lines) |*pl| {
            pl.line.deinit();
            if (pl.code_boxes.len > 0) a.free(pl.code_boxes);
        }
        a.free(owned_lines);
    }
    const slot = try cache.paragraphs.getOrPut(a, para_key);
    if (slot.found_existing) slot.value_ptr.deinit(a);
    slot.value_ptr.* = .{
        .lines = owned_lines,
        .height = y_off,
        .touched = c.serial,
    };
    return slot.value_ptr;
}

/// A null clip measures the same shaped runs used during painting.
fn renderSpansCached(c: *C, cache: ?*Cache, para_key: u64, doc: *const md.Document, range: md.Range, area: Rect, clip: ?Rect, px: f32, weight: ui.text.FontWeight, color: Color) !f32 {
    if (area.w <= 0) return 0;
    if (cache) |mc| {
        if (mc.paragraphs.getPtr(para_key)) |existing| {
            existing.touched = c.serial;
            return emitCachedParagraph(c, existing, area, area.y, clip);
        }
        const built = try buildCachedParagraph(c, mc, para_key, doc, range, area, px, weight, color);
        return emitCachedParagraph(c, built, area, area.y, clip);
    }
    return renderSpans(c, doc, range, area, clip, px, weight, color);
}

fn renderSpans(c: *C, doc: *const md.Document, range: md.Range, area: Rect, clip: ?Rect, px: f32, weight: ui.text.FontWeight, color: Color) !f32 {
    if (area.w <= 0) return 0;
    var runs: std.ArrayList(ui.text.InlineSpan) = .empty;
    var y = area.y;
    const line_h = px * leading;
    for (range.slice(doc.spans), 0..) |span, si| {
        if (parseImageSpan(doc, span, si) != null) continue;
        if (span.kind == .hard_break) {
            y += @max(line_h, try renderParagraph(c, runs.items, area, y, line_h, clip));
            runs.clearRetainingCapacity();
            continue;
        }
        const bytes = if (span.kind == .soft_break) " " else doc.text(span.text);
        if (bytes.len == 0) continue;
        const code = span.kind == .code;
        try runs.append(c.temp(), .{
            .text = bytes,
            .spec = .{
                .px = (if (code) px * 0.875 else px) * c.scale,
                .weight = if (span.style.strong or span.kind == .strong) .bold else weight,
                .italic = span.style.emphasis or span.kind == .emphasis,
                .mono = code,
            },
            .color = if (span.url != null or span.kind == .link) c.palette.accent else if (code) c.palette.inline_code_fg else color,
        });
    }
    var has_visible_text = false;
    for (runs.items) |run| {
        if (std.mem.trim(u8, run.text, " \t\r\n").len > 0) {
            has_visible_text = true;
            break;
        }
    }
    if (!has_visible_text) return y - area.y;
    return y - area.y + try renderParagraph(c, runs.items, area, y, line_h, clip);
}

fn paintImageRow(
    c: *C,
    area: Rect,
    top_y: f32,
    clip: ?Rect,
    images: []const PreviewImage,
    doc_path: []const u8,
    resolver: ImageResolver,
) !f32 {
    if (images.len == 0 or area.w <= 4) return 0;
    const multi = images.len > 1;
    var x = area.x;
    var y = top_y;
    var row_h: f32 = 0;

    for (images) |img| {
        const tex = if (resolver.resolve) |func| try func(resolver.context, c, doc_path, img.url) else null;
        var w_dip: f32 = 0;
        var h_dip: f32 = 0;
        var radius: f32 = 6;
        var draw_frame = false;

        if (tex) |t| {
            const ow = @max(@as(f32, 1), num(t.original_width));
            const oh = @max(@as(f32, 1), num(t.original_height));
            const is_badge = oh <= 36 and ow <= 360;
            const is_lockup = !is_badge and oh <= 72 and ow <= 480;
            if (is_badge) {
                const sc = @min(@as(f32, 1), @min(area.w, 320) / ow);
                w_dip = ow * sc;
                h_dip = oh * sc;
                radius = if (t.is_svg) 0 else 4;
            } else if (is_lockup) {
                const sc = @min(@as(f32, 1), area.w / ow);
                w_dip = ow * sc;
                h_dip = oh * sc;
                radius = 0;
            } else {
                const max_w = @min(area.w, if (multi) @as(f32, 260) else 480);
                const max_h: f32 = if (multi) 200 else 320;
                const sc = @min(@as(f32, 1), @min(max_w / ow, max_h / oh));
                w_dip = @max(24, ow * sc);
                h_dip = @max(24, oh * sc);
                radius = 8;
                draw_frame = true;
            }
        } else {
            const label = if (img.alt.len > 0) img.alt else std.fs.path.basename(img.url);
            const tw = (try c.text.measure(label, .{ .px = 11.5 * c.scale, .weight = .medium }, 0)).width / c.scale;
            w_dip = @min(area.w, tw + 30);
            h_dip = 24;
            radius = 6;
        }

        if (x > area.x and x + w_dip > area.right() + 0.5) {
            x = area.x;
            y += row_h + 8;
            row_h = 0;
        }
        const box = rect(x, y, w_dip, h_dip);
        if (clip) |vis| if (box.bottom() >= vis.y - 4 and box.y <= vis.bottom() + 4) {
            const hit = try c.control(img.key, box, true);
            if (tex) |t| {
                if (draw_frame) try c.box(box, radius, c.palette.surface_raised);
                const raw_q = c.pixels(box);
                const draw_q = if (!draw_frame)
                    ui.scene.Rect{ @round(raw_q[0]), @round(raw_q[1]), @round(raw_q[2]), @round(raw_q[3]) }
                else
                    raw_q;
                try c.scene.image(draw_q, radius * c.scale, t.handle, .{ 0, 0, 1, 1 }, t.handle);
                if (draw_frame) {
                    try c.border(box, radius, @splat(0), if (hit.hovered) c.palette.accent else c.palette.border_subtle, 1);
                    if (img.link.len == 0 and hit.hovered and box.w >= 34 and box.h >= 34) {
                        const zoom = rect(box.right() - 32, box.y + 6, 24, 24);
                        try c.box(zoom, 6, ui.theme.rgba(15, 23, 42, 0.72));
                        try c.icon(.maximize_2, zoom.inset(.all(6)), ui.theme.hex(0xffffff));
                    }
                }
                if (hit.clicked) {
                    if (img.link.len > 0) {
                        if (resolver.open_link) |open_fn| open_fn(resolver.context, img.link);
                    } else if (resolver.open_lightbox) |lb_fn| {
                        lb_fn(resolver.context, c, doc_path, img.url, img.alt, box, img.key);
                    }
                }
            } else {
                const label = if (img.alt.len > 0) img.alt else std.fs.path.basename(img.url);
                try c.border(box, radius, if (hit.hovered) c.palette.surface_hover else c.palette.surface, c.palette.border_subtle, 1);
                try c.icon(if (img.link.len > 0) .external_link else .image, rect(box.x + 8, box.y + 6, 12, 12), c.palette.icon_muted);
                try c.labelWeight(rect(box.x + 24, box.y, @max(0, box.w - 30), box.h), label, 11.5, .medium, c.palette.text_muted, false);
                if (hit.clicked and img.link.len > 0) {
                    if (resolver.open_link) |open_fn| open_fn(resolver.context, img.link);
                }
            }
        };
        x += w_dip + 8;
        row_h = @max(row_h, h_dip);
    }
    return (y - top_y) + row_h;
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

const Diagram = @import("mermaid_native.zig").Layout;
pub const DiagramCard = *const fn (?*anyopaque, *C, []const u8, Rect, u64) anyerror!?f32;
pub const DiagramPainter = struct { context: ?*anyopaque = null, paint: ?DiagramCard = null };
pub const ImageTex = struct {
    handle: u64,
    width: u32,
    height: u32,
    original_width: u32,
    original_height: u32,
    is_svg: bool = false,
};
pub const ImageResolver = struct {
    context: ?*anyopaque = null,
    resolve: ?*const fn (?*anyopaque, *C, []const u8, []const u8) anyerror!?ImageTex = null,
    open_lightbox: ?*const fn (?*anyopaque, *C, []const u8, []const u8, []const u8, Rect, u64) void = null,
    open_link: ?*const fn (?*anyopaque, []const u8) void = null,
};
const Zoom = struct {
    diagram: *const Diagram,
    open: bool,
    key: u64,
    lang: ws.Language,
    fn paint(c: *C, r: Rect) !void {
        const state: *Zoom = @ptrCast(@alignCast(c.user_data.?));
        try c.labelWeight(rect(r.x + 16, r.y + 8, r.w - 70, 28), "Mermaid", 15, .semibold, c.palette.text, false);
        if ((try w.iconButton(c, w.childId(state.key, 5), rect(r.right() - 38, r.y + 8, 28, 28), .x, .{ .tooltip = tr(state.lang, "Close", "关闭") })).clicked) state.open = false;
        try state.diagram.zoomed(c, r.inset(.{ .left = 16, .right = 16, .top = 44, .bottom = 16 }));
    }
};
/// Paint a parsed Markdown document starting at `top_y` within horizontal bounds
/// `[area.x, area.right()]`, culling blocks outside `[area.y, area.bottom()]`.
/// Returns total rendered height in DIPs.
pub fn paintDocument(c: *C, area: Rect, doc: *const md.Document, top_y: f32, lang: ws.Language) !f32 {
    return paintDocumentEx(c, area, doc, top_y, lang, .{}, .{}, "");
}
pub fn paintDocumentWithDiagrams(c: *C, area: Rect, doc: *const md.Document, top_y: f32, lang: ws.Language, diagrams: DiagramPainter) !f32 {
    return paintDocumentEx(c, area, doc, top_y, lang, diagrams, .{}, "");
}
pub fn paintDocumentEx(c: *C, area: Rect, doc: *const md.Document, top_y: f32, lang: ws.Language, diagrams: DiagramPainter, images: ImageResolver, doc_path: []const u8) !f32 {
    return paintBlocks(c, area, area, doc, top_y, lang, diagrams, images, doc_path, null, null);
}

/// A detail stays on screen through many scroll frames and background refreshes.
/// Own the parsed bytes so a replacement RPC arena never invalidates this view.
pub const Snippet = struct {
    cache: Cache,
    heights: std.ArrayList(f32) = .empty,
    width: f32 = 0,
    scale: f32 = 0,

    pub fn deinit(self: *Snippet) void {
        self.heights.deinit(self.cache.allocator);
        self.cache.deinit();
    }

    pub fn paint(self: *Snippet, c: *C, area: Rect, top: f32, source: []const u8, lang: ws.Language) !f32 {
        return self.paintWithImages(c, area, top, source, lang, .{});
    }

    pub fn paintWithImages(self: *Snippet, c: *C, area: Rect, top: f32, source: []const u8, lang: ws.Language, images: ImageResolver) !f32 {
        if (source.len == 0) return 0;
        return self.cache.paintCached(c, area, top, source, null, lang, .{}, images, "");
    }
};

fn buildCachedCodeBlock(c: *C, cache: *Cache, block_index: usize, syn_lang: syntax.Language, code: []const u8, line_count: usize) !*const CachedCodeBlock {
    const a = cache.allocator;
    const max_cached_code: usize = 64;
    while (cache.code_blocks.count() >= max_cached_code and !cache.code_blocks.contains(block_index)) {
        var oldest_k: ?usize = null;
        var oldest_t: u64 = std.math.maxInt(u64);
        var it = cache.code_blocks.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.touched != c.serial and kv.value_ptr.touched < oldest_t) {
                oldest_t = kv.value_ptr.touched;
                oldest_k = kv.key_ptr.*;
            }
        }
        const victim = oldest_k orelse break;
        if (cache.code_blocks.fetchRemove(victim)) |gone| {
            var old = gone.value;
            old.deinit(a);
        }
    }
    const p = c.palette;
    const spec = ui.text.FontSpec{ .mono = true, .px = 12 * c.scale };
    const out = try a.alloc(?ui.text.ShapedLine, line_count);
    @memset(out, null);
    errdefer {
        for (out) |*slot| if (slot.*) |*sl| sl.deinit();
        a.free(out);
    }
    var lines = std.mem.splitScalar(u8, code, '\n');
    var carry: syntax.LineState = .{};
    var spans_buf: std.ArrayList(ui.text.InlineSpan) = .empty;
    var li: usize = 0;
    while (lines.next()) |raw_line| : (li += 1) {
        if (li >= out.len) break;
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        const tokens = try syntax.tokenizeLine(c.temp(), syn_lang, line, &carry);
        if (line.len == 0) continue;
        spans_buf.clearRetainingCapacity();
        var cursor: usize = 0;
        for (tokens) |tok| {
            if (tok.start > cursor) {
                try spans_buf.append(c.temp(), .{ .text = line[cursor..tok.start], .spec = spec, .color = p.text });
            }
            const end = @min(line.len, tok.start + tok.len);
            if (end > tok.start) {
                const col = tokenColor(p, tok.kind);
                if (spans_buf.items.len > 0 and spans_buf.items[spans_buf.items.len - 1].color != null and std.meta.eql(spans_buf.items[spans_buf.items.len - 1].color.?, col) and @intFromPtr(spans_buf.items[spans_buf.items.len - 1].text.ptr) + spans_buf.items[spans_buf.items.len - 1].text.len == @intFromPtr(line.ptr) + tok.start) {
                    spans_buf.items[spans_buf.items.len - 1].text.len += end - tok.start;
                } else {
                    try spans_buf.append(c.temp(), .{ .text = line[tok.start..end], .spec = spec, .color = col });
                }
            }
            cursor = end;
        }
        if (cursor < line.len) {
            try spans_buf.append(c.temp(), .{ .text = line[cursor..], .spec = spec, .color = p.text });
        }
        if (spans_buf.items.len > 0) {
            out[li] = try c.text.shapeInline(spans_buf.items);
        }
    }
    const slot = try cache.code_blocks.getOrPut(a, block_index);
    if (slot.found_existing) slot.value_ptr.deinit(a);
    slot.value_ptr.* = .{ .lines = out, .touched = c.serial };
    return slot.value_ptr;
}

fn paintBlocks(c: *C, area: Rect, cull: Rect, doc: *const md.Document, top_y: f32, lang: ws.Language, diagrams: DiagramPainter, images: ImageResolver, doc_path: []const u8, block_heights: ?[]f32, cache: ?*Cache) !f32 {
    if (area.w <= 4) return 0;
    const p = c.palette;
    var y = top_y;
    for (doc.blocks, 0..) |block, block_index| {
        const start = y;
        if (block_heights) |sizes| {
            if (sizes[block_index] > 0 and (y + sizes[block_index] < cull.y - 2 or y > cull.bottom() + 2)) {
                y += sizes[block_index];
                continue;
            }
        }
        // Keep line baselines on the same physical pixel grid regardless of
        // scroll position. Interactive diagrams can change height on a click.
        defer if (block_heights) |sizes| {
            y = start + @round((y - start) * c.scale) / c.scale;
            if (!block.is_mermaid) sizes[block_index] = y - start;
        };
        switch (block.kind) {
            .frontmatter => {
                const raw = block.source.slice(doc.source);
                if (raw.len == 0) continue;
                var fm_layout = try c.text.layoutLines(c.temp(), raw, .{ .px = 11.5 * c.scale, .mono = true }, @max(1, (area.w - 20) * c.scale), .word, false);
                defer fm_layout.deinit();
                const h = fm_layout.metrics.height / c.scale;
                if (y + h + 12 >= cull.y and y <= cull.bottom()) {
                    try c.border(rect(area.x, y, area.w, h + 12), 8, p.surface, p.border_subtle, 1);
                    try fm_layout.emitGlyphs(c.scene, (area.x + 10) * c.scale, (y + 6) * c.scale, p.text_subtle);
                }
                y += h + 20;
            },
            .heading => {
                const sizes = [_]f32{ 18.225, 16.47, 14.985, 14.175, 13.5, 13.5 };
                const lvl = std.math.clamp(block.level, 1, 6);
                const px = sizes[lvl - 1];
                if (y > top_y) y += if (lvl <= 2) @as(f32, 10) else 7;
                const h = try renderSpansCached(c, cache, (@as(u64, block_index) << 16), doc, block.spans, rect(area.x, y, area.w, 0), cull, px, if (block.level == 1) w.numericWeight(650) else w.numericWeight(620), p.text);
                y += h + 8;
            },
            .paragraph => {
                var imgs: std.ArrayList(PreviewImage) = .empty;
                const block_key = w.childId(image_base_id, block_index);
                for (block.spans.slice(doc.spans), 0..) |span, si| {
                    if (parseImageSpan(doc, span, w.childId(block_key, si))) |img| {
                        try imgs.append(c.temp(), img);
                    }
                }
                const text_h = try renderSpansCached(c, cache, (@as(u64, block_index) << 16), doc, block.spans, rect(area.x, y, area.w, 0), cull, body_px, .regular, p.text);
                y += text_h;
                if (imgs.items.len > 0) {
                    if (text_h > 0) y += 6;
                    y += try paintImageRow(c, area, y, cull, imgs.items, doc_path, images);
                }
                if (text_h > 0 or imgs.items.len > 0) y += 8;
            },
            .blockquote, .alert => {
                const accent = if (block.alert) |a| alertColor(p, a) else p.border_strong;
                const inner_x = area.x + 14;
                const inner_w = @max(10, area.w - 20);
                const header_h: f32 = if (block.alert != null) 20 else 0;
                const inner = rect(inner_x, y + 6 + header_h, inner_w, 0);
                const ink = if (block.alert != null) p.text else p.text_muted;
                const bq_key = (@as(u64, block_index) << 16);
                const text_h = try renderSpansCached(c, cache, bq_key, doc, block.spans, inner, null, body_px, .regular, ink);
                const box_h = header_h + text_h + 12;
                if (y + box_h >= cull.y and y <= cull.bottom()) {
                    try c.box(rect(area.x, y, area.w, box_h), 7, ui.theme.withAlpha(accent, if (block.alert != null) 0.10 else 0.06));
                    try c.box(rect(area.x, y + 2, 3, box_h - 4), 1.5, accent);
                    if (block.alert) |a| {
                        try c.labelWeight(rect(inner_x, y + 4, inner_w, 18), alertLabel(lang, a), 11.5, .semibold, accent, false);
                    }
                    _ = try renderSpansCached(c, cache, bq_key, doc, block.spans, inner, cull, body_px, .regular, ink);
                }
                y += box_h + 8;
            },
            .list_item => {
                const indent = @min(area.w * 0.4, num(block.indent_depth) * 16);
                const bx = area.x + indent;
                const tx = bx + 20;
                const tw = @max(10, area.right() - tx);
                const h = try renderSpansCached(c, cache, (@as(u64, block_index) << 16), doc, block.spans, rect(tx, y, tw, 0), cull, body_px, .regular, p.text);
                if (y + h >= cull.y and y <= cull.bottom()) {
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
                y += @max(18, h) + 8;
            },
            .code_block => {
                const code = doc.text(block.raw_code);
                const lang_name = std.mem.trim(u8, doc.text(block.language), " \t\r\n");
                if (block.is_mermaid) {
                    const key = std.hash.Wyhash.hash(block.raw_code.range.start, code);
                    if (diagrams.paint) |paint| {
                        if (try paint(diagrams.context, c, code, rect(area.x, y, area.w, area.h), key)) |height| {
                            y += height + 8;
                            continue;
                        }
                    }
                    const source = (try c.memory(key)).flag;
                    var diagram: Diagram = undefined;
                    const supported = try diagram.prepare(c, code);
                    const header = rect(area.x, y, area.w, 33);
                    const copy = rect(header.right() - 32, y + 4, 26, 25);
                    const track_w: f32 = @min(106, @max(0, copy.x - header.x - 68));
                    const track = rect(copy.x - track_w - 6, y + 4, track_w, 24);
                    if (!header.intersect(cull).isEmpty()) {
                        try c.border(header, 8, p.surface, p.code_border, 1);
                        try c.labelWeight(header.inset(.{ .left = 10, .right = @min(header.w - 10, track_w + 46) }), "Mermaid", 12, .medium, p.text, false);
                        if (track_w >= 64) {
                            const seg_w = (track_w - 4) / 2;
                            for ([_][]const u8{ tr(lang, "Diagram", "图表"), tr(lang, "Code", "源码") }, 0..) |label, i| {
                                const segment = rect(track.x + 2 + num(i) * seg_w, track.y + 2, seg_w, 20);
                                const hit = try c.control(w.childId(key, i), segment, true);
                                if (source == (i == 1)) try ui.glass.paintLiquidActivePill(c, segment, 10, 1) else if (hit.hovered) try c.box(segment, 10, ui.glass.glassHoverBg(p));
                                try c.labelWeight(segment, label, 11, .medium, p.text, true);
                                if (hit.clicked) {
                                    (try c.memory(key)).flag = i == 1;
                                    c.requestFrame();
                                }
                            }
                        }
                        if ((try w.iconButton(c, w.childId(key, 2), copy, .copy, .{ .tooltip = tr(lang, "Copy code", "复制代码") })).clicked) {
                            if (c.clipboard) |cb| try cb.write(cb.context, code) else if (c.window) |win| try win.clipboardWrite(code);
                        }
                        if (supported and !source and track.x - header.x > 68 and (try w.iconButton(c, w.childId(key, 3), rect(track.x - 28, y + 4, 24, 24), .maximize_2, .{ .tooltip = tr(lang, "Zoom diagram", "放大图表") })).clicked) (try c.memory(w.childId(key, 4))).flag = true;
                    }
                    y += 33;
                    if (supported and !source) {
                        const plot = rect(area.x + 12, y + 7, @max(1, area.w - 24), diagram.height(@max(1, area.w - 24)));
                        try c.border(rect(area.x, y, area.w, plot.h + 15), 8, p.code_bg, p.code_border, 1);
                        try diagram.draw(c, plot);
                        const zoom_id = w.childId(key, 4);
                        var zoom = Zoom{ .diagram = &diagram, .open = (try c.memory(zoom_id)).flag, .key = key, .lang = lang };
                        const saved = c.user_data;
                        c.user_data = &zoom;
                        defer c.user_data = saved;
                        _ = try w.glassModal(c, c.viewport, c.viewport.inset(.all(28)), .{ .id = zoom_id, .open = &zoom.open, .content = Zoom.paint });
                        (try c.memory(zoom_id)).flag = zoom.open;
                        y += plot.h + 23;
                        continue;
                    }
                }
                const syn_lang = syntax.normalizeLanguage(lang_name);
                var line_count: usize = 1;
                for (code) |ch| if (ch == '\n') {
                    line_count += 1;
                };
                const line_h: f32 = 18;
                const header_h: f32 = if (!block.is_mermaid) 26 else 0;
                const box_h = header_h + num(line_count) * line_h + 12;
                if (y + box_h >= cull.y and y <= cull.bottom()) {
                    try c.border(rect(area.x, y, area.w, box_h), 8, p.code_bg, p.code_border, 1);
                    if (header_h > 0) {
                        const code_key = std.hash.Wyhash.hash(block.raw_code.range.start, code);
                        try c.box(rect(area.x + 1, y + 1, area.w - 2, header_h - 1), 7, p.surface);
                        try c.box(rect(area.x + 1, y + header_h, area.w - 2, 1), 0, p.code_border);
                        const hdr_lbl = if (lang_name.len > 0) lang_name else tr(lang, "Code", "代码");
                        try c.labelStyled(rect(area.x + 10, y, @max(0, area.w - 46), header_h), hdr_lbl, .{ .px = 11, .mono = true, .color = p.text_muted });
                        const cp_r = rect(area.right() - 28, y + 2, 22, 22);
                        if ((try w.iconButton(c, w.childId(code_key, 9), cp_r, .copy, .{ .tooltip = tr(lang, "Copy code", "复制代码") })).clicked) {
                            if (c.clipboard) |cb| cb.write(cb.context, code) catch {} else if (c.window) |win| win.clipboardWrite(code) catch {};
                        }
                    }
                    if (cache) |mc| {
                        const cb = blk: {
                            if (mc.code_blocks.getPtr(block_index)) |existing| {
                                existing.touched = c.serial;
                                break :blk existing;
                            }
                            break :blk try buildCachedCodeBlock(c, mc, block_index, syn_lang, code, line_count);
                        };
                        const max_code_w = @max(0, area.w - 18) * c.scale;
                        var any_overflow = false;
                        var ly = y + header_h + 6;
                        for (cb.lines) |maybe_line| {
                            if (ly + line_h >= cull.y and ly <= cull.bottom()) {
                                if (maybe_line) |sl| {
                                    if (sl.width > max_code_w) {
                                        any_overflow = true;
                                        break;
                                    }
                                }
                            }
                            ly += line_h;
                        }
                        if (any_overflow) try c.scene.pushClip(c.pixels(rect(area.x + 1, y + header_h, @max(0, area.w - 2), @max(0, box_h - header_h))), 0);
                        defer if (any_overflow) c.scene.popClip() catch unreachable;
                        ly = y + header_h + 6;
                        const ox = (area.x + 10) * c.scale;
                        for (cb.lines) |maybe_line| {
                            if (ly + line_h >= cull.y and ly <= cull.bottom()) {
                                if (maybe_line) |sl| {
                                    const baseline = (ly + line_h * 0.5) * c.scale + (sl.ascent - sl.descent) * 0.5;
                                    try sl.emit(c.scene, ox, baseline, p.text);
                                }
                            }
                            ly += line_h;
                        }
                    } else {
                        var lines = std.mem.splitScalar(u8, code, '\n');
                        var carry: syntax.LineState = .{};
                        var ly = y + header_h + 6;
                        const spec = ui.text.FontSpec{ .mono = true, .px = 12 * c.scale };
                        while (lines.next()) |raw_line| : (ly += line_h) {
                            const line = std.mem.trimEnd(u8, raw_line, "\r");
                            const tokens = try syntax.tokenizeLine(c.temp(), syn_lang, line, &carry);
                            if (ly + line_h < cull.y or ly > cull.bottom()) continue;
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
                }
                y += box_h + 8;
            },
            .table => {
                const cells = block.cells.slice(doc.table_cells);
                const col_count = @max(@as(usize, 1), block.alignments.len());
                const row_count = @max(@as(usize, 1), block.row_count);
                const col_w = area.w / num(col_count);
                const heights = try c.temp().alloc(f32, row_count);
                @memset(heights, 26);
                for (cells, 0..) |cell, ci| {
                    if (cell.row >= row_count or cell.column >= col_count) continue;
                    const h = try renderSpansCached(c, cache, (@as(u64, block_index) << 16) | @as(u64, @intCast(ci + 1)), doc, cell.spans, rect(0, 0, col_w - 12, 0), null, body_px, if (cell.header) .semibold else .regular, if (cell.header) p.text else p.text_muted);
                    heights[cell.row] = @max(heights[cell.row], h + 6);
                }
                const offsets = try c.temp().alloc(f32, row_count);
                var table_h: f32 = 0;
                for (heights, offsets) |h, *offset| {
                    offset.* = table_h;
                    table_h += h;
                }
                if (y + table_h >= cull.y and y <= cull.bottom()) {
                    try c.border(rect(area.x, y, area.w, table_h), 7, p.surface, p.border_subtle, 1);
                    try c.box(rect(area.x + 1, y + 1, area.w - 2, heights[0] - 1), 6, p.surface_raised);
                    for (offsets[1..]) |offset| try c.box(rect(area.x, y + offset, area.w, 1), 0, p.border_subtle);
                    for (1..col_count) |ci| try c.box(rect(area.x + num(ci) * col_w, y, 1, table_h), 0, p.border_subtle);
                    for (cells, 0..) |cell, ci| {
                        if (cell.row >= row_count or cell.column >= col_count) continue;
                        const cr = rect(area.x + num(cell.column) * col_w + 6, y + offsets[cell.row] + 3, col_w - 12, heights[cell.row] - 6);
                        _ = try renderSpansCached(c, cache, (@as(u64, block_index) << 16) | @as(u64, @intCast(ci + 1)), doc, cell.spans, cr, cull, body_px, if (cell.header) .semibold else .regular, if (cell.header) p.text else p.text_muted);
                    }
                }
                y += table_h + 10;
            },
            .thematic_break => {
                if (y + 8 >= cull.y and y <= cull.bottom()) {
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
    const normalized = try preprocessHtmlAlloc(c.temp(), source);
    var doc = try md.parse(c.temp(), normalized);
    defer doc.deinit();
    return paintDocument(c, area, &doc, top_y, lang);
}

test "preprocessHtmlAlloc converts GitHub README HTML tags to Markdown and preserves fenced code" {
    const a = std.testing.allocator;
    const input =
        \\<div align="center">
        \\<picture><source media="(prefers-color-scheme: dark)" srcset="dark.svg"><img alt="Kephal" src="light.svg"></picture>
        \\<p><strong>使用纯 Zig 构建的原生本地多 Agent 开发工作台。</strong></p>
        \\<p><a href="README.md">English</a> · <strong>简体中文</strong></p>
        \\</div>
        \\```html
        \\<div align="center">keep raw</div>
        \\```
    ;
    const out_light = try preprocessHtmlAllocForTheme(a, input, false);
    defer a.free(out_light);
    try std.testing.expect(std.mem.indexOf(u8, out_light, "![Kephal](light.svg)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_light, "**使用纯 Zig 构建的原生本地多 Agent 开发工作台。**") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_light, "[English](README.md) · **简体中文**") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_light, "<picture") == null);
    try std.testing.expect(std.mem.indexOf(u8, out_light, "<div align=\"center\">keep raw</div>") != null);

    const out_dark = try preprocessHtmlAllocForTheme(a, input, true);
    defer a.free(out_dark);
    try std.testing.expect(std.mem.indexOf(u8, out_dark, "![Kephal](dark.svg)") != null);
}
