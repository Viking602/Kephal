//! Layout and paint share the same glyph advances so row heights stay valid
//! when a stream adds a fence, table row, or a word that wraps.
const std = @import("std");
const b = @import("mod.zig");
const inline_flow = @import("inline_flow.zig");
const Flow = inline_flow.Flow;
const Style = inline_flow.Style;
const md = b.rich.markdown;
const syntax = b.rich.syntax;
const mermaid = @import("mermaid_view.zig");
const alpha = b.ui.theme.withAlpha;

/// Optional lifetime for diagram choices across virtualized rows. A custom host can
/// install a one-shot wake callback (deadline in UiContext.now seconds).
pub const MarkdownState = struct {
    source_blocks: std.AutoHashMapUnmanaged(u64, void) = .empty,
    details_open: std.AutoHashMapUnmanaged(u64, bool) = .empty,
    mermaid_requested: std.AutoHashMapUnmanaged(u64, void) = .empty,
    streaming_key: ?u64 = null,
    wake_at: ?*const fn (*b.C, f64) void = null,

    pub fn deinit(self: *MarkdownState, allocator: std.mem.Allocator) void {
        self.source_blocks.deinit(allocator);
        self.details_open.deinit(allocator);
        self.mermaid_requested.deinit(allocator);
        self.* = .{};
    }
};
const rect = b.rect;
const Ink = b.w.Color;

pub fn isLocalWebPreviewPath(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    for ([_][]const u8{ ".html", ".htm", ".xhtml", ".svg" }) |cand| {
        if (std.ascii.eqlIgnoreCase(ext, cand)) return true;
    }
    return false;
}

pub fn isSafeImageUrl(raw: []const u8) bool {
    const url = std.mem.trim(u8, raw, " \t\r\n");
    if (url.len == 0) return false;
    if (std.ascii.startsWithIgnoreCase(url, "javascript:") or
        std.ascii.startsWithIgnoreCase(url, "vbscript:") or
        std.ascii.startsWithIgnoreCase(url, "data:") or
        std.ascii.startsWithIgnoreCase(url, "http://"))
        return false;
    if (std.ascii.startsWithIgnoreCase(url, "https://")) {
        const rest = url[8..];
        const host_end = std.mem.indexOfAny(u8, rest, "/:?#") orelse rest.len;
        const host = rest[0..host_end];
        if (host.len == 0 or std.mem.indexOfScalar(u8, rest[0..host_end], '@') != null) return false;
        if (std.ascii.eqlIgnoreCase(host, "localhost") or
            std.ascii.endsWithIgnoreCase(host, ".localhost") or
            std.ascii.endsWithIgnoreCase(host, ".local") or
            std.ascii.endsWithIgnoreCase(host, ".internal") or
            std.mem.startsWith(u8, host, "127.") or
            std.mem.startsWith(u8, host, "10.") or
            std.mem.startsWith(u8, host, "192.168.") or
            std.mem.startsWith(u8, host, "169.254.") or
            std.mem.startsWith(u8, host, "[::1]"))
            return false;
        return true;
    }
    const target = fileTarget(url) orelse return false;
    const ext = std.fs.path.extension(target);
    for ([_][]const u8{ ".png", ".jpg", ".jpeg", ".webp", ".gif", ".bmp", ".svg" }) |cand| {
        if (std.ascii.eqlIgnoreCase(ext, cand)) return true;
    }
    return false;
}

pub fn fileTarget(url: []const u8) ?[]const u8 {
    const scheme = std.ascii.startsWithIgnoreCase(url, "file://");
    const path = url[if (scheme) @as(usize, 7) else 0 .. std.mem.findAny(u8, url, "#?") orelse url.len];
    if (path.len == 0) return null;
    if (scheme) return path;
    if (std.mem.startsWith(u8, path, "//")) return null;
    if (std.mem.indexOfScalar(u8, path, ':')) |i| {
        if (!(i == 1 and std.ascii.isAlphabetic(path[0]) and path.len > 2 and (path[2] == '/' or path[2] == '\\'))) return null;
    }
    const extension = std.fs.path.extension(path);
    if (extension.len < 2) return null;
    for (extension[1..]) |ch| if (!std.ascii.isAlphanumeric(ch)) return null;
    return path;
}
fn fileLabel(c: *b.C, path: []const u8, label: []const u8) ![]const u8 {
    const encoded = if (std.mem.findLastAny(u8, path, "/\\")) |i| path[i + 1 ..] else path;
    const filename = if (std.mem.indexOfScalar(u8, encoded, '%') != null) blk: {
        const decoded = std.Uri.percentDecodeInPlace(try c.temp().dupe(u8, encoded));
        break :blk if (std.unicode.utf8ValidateSlice(decoded)) decoded else encoded;
    } else encoded;
    return if (std.mem.startsWith(u8, label, filename) and filename.len > 0) label else b.fallback(filename, label);
}

fn spans(flow: *Flow, doc: *const md.Document, range: md.Range, size: f32, weight: b.w.FontWeight, prose: Ink) !void {
    const c = flow.f.c;
    var prev_file: ?md.Text = null;
    for (range.slice(doc.spans), range.start..) |span, index| {
        const url = if (span.url) |ref| doc.text(ref) else null;
        const control = b.w.childId(flow.key, index);
        if (span.url) |ref| {
            if (fileTarget(url.?)) |path| {
                if (prev_file == null or !std.meta.eql(prev_file.?, ref)) {
                    const preview_web = isLocalWebPreviewPath(path);
                    try flow.run(try fileLabel(c, path, doc.text(span.text)), .{ .size = size * 0.90, .weight = .medium, .file = path, .url = url, .preview_web = preview_web, .control = control }, c.palette.text);
                }
                prev_file = ref;
                continue;
            }
        }
        prev_file = null;
        const code = span.kind == .code;
        const style = Style{
            .size = if (code) size * 0.875 else size,
            .weight = if (span.style.strong or span.kind == .strong) .semibold else weight,
            .italic = span.style.emphasis or span.kind == .emphasis,
            .strike = span.style.strikethrough or span.kind == .strikethrough,
            .mono = code,
            .tnum = code,
            .code = code,
            .underline = url != null,
            .url = url,
            .control = control,
        };
        const bytes = switch (span.kind) {
            .soft_break => " ",
            .hard_break => "\n",
            else => doc.text(span.text),
        };
        try flow.run(bytes, style, if (code) c.palette.inline_code_fg else if (url != null) c.palette.info else prose);
    }
}
pub fn tokenInk(c: *b.C, kind: syntax.TokenKind) Ink {
    return switch (kind) {
        .keyword, .diff_hunk => c.palette.accent2,
        .type_name, .func => c.palette.info,
        .string, .diff_add => c.palette.ok_text,
        .number, .property => c.palette.wait_accent,
        .comment => c.palette.text_subtle,
        .diff_del => c.palette.fail_accent,
        else => c.palette.text,
    };
}
fn mermaidLine(flow: *Flow, line: []const u8) !void {
    var i: usize = 0;
    while (i < line.len) {
        const start = i;
        const ch = line[i];
        i += 1;
        const kind: syntax.TokenKind = if (std.mem.startsWith(u8, line[start..], "%%")) k: {
            i = line.len;
            break :k .comment;
        } else if (ch == '"' or ch == '|') k: {
            while (i < line.len) {
                const end = line[i] == ch and line[i - 1] != '\\';
                i += 1;
                if (end) break;
            }
            break :k .string;
        } else if (std.mem.indexOfScalar(u8, "-=.><", ch) != null) k: {
            while (i < line.len and std.mem.indexOfScalar(u8, "-=.><", line[i]) != null) i += 1;
            break :k .keyword;
        } else if (std.ascii.isAlphanumeric(ch) or ch >= 128 or ch == '_') k: {
            while (i < line.len and (std.ascii.isAlphanumeric(line[i]) or line[i] >= 128 or line[i] == '_')) i += 1;
            const word = line[start..i];
            for ([_][]const u8{ "flowchart", "graph", "sequenceDiagram", "subgraph", "end", "participant", "actor", "as", "LR", "RL", "TD", "BT", "TB" }) |kw| if (b.same(word, kw)) break :k .keyword;
            break :k .type_name;
        } else .plain;
        try flow.run(line[start..i], .{ .mono = true, .tnum = true, .size = 12.5 }, tokenInk(flow.f.c, kind));
    }
}
fn codeBody(f: *b.Frame, key: u64, area: b.R, src: []const u8, lang: []const u8, draw: bool) !f32 {
    var flow = Flow.init(f, key, area, 19, draw);
    const style = Style{ .mono = true, .tnum = true, .size = 12.5 };
    var lines = std.mem.splitScalar(u8, src, '\n');
    var ls: syntax.LineState = .{};
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.ascii.eqlIgnoreCase(lang, "mermaid")) {
            try mermaidLine(&flow, line);
        } else {
            const tokens = try syntax.tokenizeLine(f.c.temp(), syntax.normalizeLanguage(lang), line, &ls);
            for (tokens) |token| try flow.run(line[token.start..][0..token.len], style, tokenInk(f.c, token.kind));
        }
        try flow.run(raw[line.len..], style, f.c.palette.text);
        if (lines.index != null) try flow.run("\n", style, f.c.palette.text);
    }
    try flow.layout(true);
    try flow.paint();
    return flow.height;
}
fn alertInk(c: *b.C, alert: md.Alert) Ink {
    return switch (alert) {
        .note => c.palette.info,
        .tip => c.palette.ok_text,
        .important => c.palette.accent2,
        .warning => c.palette.wait_accent,
        .caution => c.palette.fail_accent,
    };
}
fn table(f: *b.Frame, key: u64, doc: *const md.Document, block: md.Block, r: b.R, draw: bool, prose: Ink) !f32 {
    const c = f.c;
    const columns = @max(1, block.alignments.len());
    const width = r.w / b.num(columns);
    const cells = block.cells.slice(doc.table_cells);
    const heights = try c.temp().alloc(f32, block.row_count);
    @memset(heights, 32);
    for (cells) |cell| {
        var flow = Flow.init(f, key, rect(0, 0, @max(0, width - 16), 0), 13 * 1.64, false);
        try spans(&flow, doc, cell.spans, 13, if (cell.header) .semibold else .regular, prose);
        try flow.layout(false);
        heights[cell.row] = @max(heights[cell.row], flow.height + 10);
    }
    var total: f32 = 0;
    for (heights) |h| total += h;
    if (!draw or total == 0) return total;
    const outer = rect(r.x, r.y, r.w, total);
    try c.scene.pushClip(c.pixels(outer), 8 * c.scale);
    defer c.scene.popClip() catch unreachable;
    var y = r.y;
    var index: usize = 0;
    for (heights, 0..) |h, row| {
        const fill = if (row == 0) c.palette.surface_raised else if (row % 2 == 0) alpha(c.palette.text, 0.035) else c.palette.surface;
        try c.box(rect(r.x, y, r.w, h), 0, fill);
        if (row > 0) try c.box(rect(r.x, y, r.w, 0.7), 0, c.palette.border_subtle);
        while (index < cells.len and cells[index].row == row) : (index += 1) {
            const cell = cells[index];
            const col = rect(r.x + width * b.num(cell.column), y, width, h);
            if (cell.column > 0) try c.box(rect(col.x, y, 0.7, h), 0, c.palette.border_subtle);
            const inner = col.inset(.symmetric(8, 5));
            const weight: b.w.FontWeight = if (cell.header) .semibold else .regular;
            var flow = Flow.init(f, key, inner, 13 * 1.64, true);
            flow.alignment = block.alignments.slice(doc.alignments)[cell.column];
            flow.selection_id = b.w.childId(b.keyId(key, "cell"), index);
            // Only a column narrower than a single glyph needs its own mask.
            if (inner.w < 20) try c.scene.pushClip(c.pixels(col), 0);
            defer if (inner.w < 20) c.scene.popClip() catch unreachable;
            try spans(&flow, doc, cell.spans, 13, weight, prose);
            try flow.layout(false);
            try flow.paint();
        }
        y += h;
    }
    try c.border(outer, 8, .{ 0, 0, 0, 0 }, c.palette.border, 1);
    return total;
}

fn languageFile(lang: []const u8) ?[]const u8 {
    return switch (syntax.normalizeLanguage(lang)) {
        .plain => blk: {
            for ([_]struct { []const u8, []const u8 }{
                .{ "java", "code.java" },        .{ "kotlin", "code.kt" },     .{ "ruby", "code.rb" },
                .{ "swift", "code.swift" },      .{ "php", "code.php" },       .{ "graphql", "code.graphql" },
                .{ "vue", "code.vue" },          .{ "svelte", "code.svelte" }, .{ "scss", "code.scss" },
                .{ "dockerfile", "Dockerfile" },
            }) |entry| if (std.ascii.eqlIgnoreCase(lang, entry[0])) break :blk entry[1];
            break :blk null;
        },
        .zig => "code.zig",
        .go => "code.go",
        .javascript => "code.js",
        .typescript => "code.ts",
        .tsx => "code.tsx",
        .jsx => "code.jsx",
        .python => "code.py",
        .rust => "code.rs",
        .json => "code.json",
        .c => "code.c",
        .cpp => "code.cpp",
        .sh => "code.sh",
        .powershell => "code.ps1",
        .sql => "code.sql",
        .markdown => "code.md",
        .html => "code.html",
        .css => "code.css",
        .diff => "code.diff",
        .toml => "code.toml",
        .yaml => "code.yaml",
    };
}

const CopyTimer = struct {
    fn arm(c: *b.C, state: ?*MarkdownState, until: f64) !void {
        // Multiple copied blocks share the earliest wake. Its settle frame arms the next one.
        const timer = try c.memory(b.id("markdown.copy.timer"));
        const pending: f64 = @bitCast(timer.first);
        if (pending > c.now and pending <= until) return;
        timer.first = @bitCast(until);
        if (state) |s| if (s.wake_at) |wake| return wake(c, until);
        if (c.window) |w| {
            w.scheduleWakeAfterMs(@intFromFloat(@max(1.0, @ceil((until - c.now) * 1000) + 1)));
        }
    }
};
pub fn copyFeedback(c: *b.C, state: ?*MarkdownState, key: u64, clicked: bool) !bool {
    const feedback = try c.memory(key);
    if (clicked) feedback.first = @bitCast(c.now + 1.6);
    const until: f64 = @bitCast(feedback.first);
    if (c.now >= until) return false;
    try CopyTimer.arm(c, state, until);
    return true;
}
fn activated(c: *b.C, id: u64) bool {
    for (c.events.items) |event| if (event.target == id) switch (event.input) {
        .up => if (event.clicked) return true,
        .key => |k| if (k.code == .space or k.code == .enter) return true,
        else => {},
    };
    return false;
}
fn lookupMermaidBitmap(f: *b.Frame, hash: u64, dark: bool) ?[]const u8 {
    if (f.s.mermaid_bitmaps.get(hash)) |path| return path;
    if (f.s.mermaid_bitmap_lookup) |cb| return cb(f.s.mermaid_bitmap_ctx, hash, dark);
    return null;
}

fn codeCard(f: *b.Frame, key: u64, doc: *const md.Document, block: md.Block, area: b.R, draw: bool, state: ?*MarkdownState) !f32 {
    const c = f.c;
    const lang = doc.text(block.language);
    const src = doc.text(block.raw_code);
    const body = area.inset(.{ .left = 12, .right = 12, .top = 40 });
    const diagram_id = b.w.childId(key, b.id("diagram"));
    const source_id = b.w.childId(key, b.id("source"));
    const zoom_id = b.w.childId(key, b.id("zoom"));
    var source = false;
    if (block.is_mermaid) {
        const memory = try c.memory(source_id);
        source = if (state) |s| s.source_blocks.contains(key) else memory.index != 0;
        // Both passes project the routed click onto the same layout. Only paint commits it.
        if (activated(c, source_id)) source = true;
        if (activated(c, diagram_id)) source = false;
        if (draw) {
            if (state) |s| {
                if (source) try s.source_blocks.put(f.s.allocator, key, {}) else _ = s.source_blocks.remove(key);
            } else memory.index = @intFromBool(source);
        }
    }
    const is_streaming = !block.closed or (state != null and state.?.streaming_key != null);
    var layout: mermaid.Layout = undefined;
    const diagram = block.is_mermaid and !source and try layout.prepareStreaming(c, src, is_streaming);
    const mermaid_kind = if (block.is_mermaid) mermaid.detectDiagramKind(src) else mermaid.DiagramKind.unknown;
    const is_hybrid_candidate = block.is_mermaid and !source and !diagram and !mermaid_kind.isNative() and mermaid_kind != .unknown;
    const bmp_hash = if (is_hybrid_candidate) b.keyId(b.keyId(b.id("mermaid.bmp"), src), if (c.palette.dark) "dark" else "light") else 0;
    const bmp_path = if (is_hybrid_candidate) lookupMermaidBitmap(f, bmp_hash, c.palette.dark) else null;
    const bmp_tex = if (bmp_path) |bp| if (f.s.images) |*cache| try cache.get(c, bp, .full) else null else null;

    const bmp_h: f32 = if (bmp_tex) |tex| blk: {
        const aspect = b.num(tex.original_height) / @max(1, b.num(tex.original_width));
        break :blk std.math.clamp(body.w * aspect, 80, 420);
    } else 0;
    const hybrid_banner_h: f32 = if (is_hybrid_candidate and bmp_tex == null) 30 else 0;
    const body_h = if (diagram)
        layout.height(body.w)
    else if (bmp_tex != null)
        bmp_h
    else
        hybrid_banner_h + try codeBody(f, key, rect(body.x, body.y + hybrid_banner_h, body.w, body.h), src, lang, false);
    const h = 48 + body_h;
    if (!draw) return h;
    const card = rect(area.x, area.y, area.w, h);
    try c.border(card, 10, c.palette.code_bg, c.palette.code_border, 1);
    try c.scene.pushClip(c.pixels(card), 10 * c.scale);
    defer c.scene.popClip() catch unreachable;
    const header = rect(card.x + 1, card.y + 1, card.w - 2, 33);
    try c.box(header, 0, c.palette.surface);
    try c.box(rect(header.x, header.bottom(), header.w, 1), 0, c.palette.code_border);
    const compact = area.w < (if (block.is_mermaid) @as(f32, 310) else 160);
    const copy_w = if (compact) @as(f32, 30) else 82;
    const copy = rect(card.right() - copy_w - 6, card.y + 4, copy_w, 26);
    var controls_x = copy.x;
    if (block.is_mermaid) {
        const toggle = rect(@max(header.x, copy.x - 112), card.y + 5, @min(106, @max(0, copy.x - header.x - 6)), 24);
        controls_x = toggle.x;
        try c.border(toggle, 12, c.palette.code_bg, c.palette.border_subtle, 1);
        for ([_]u64{ diagram_id, source_id }, [_][]const u8{ f.s.tr("Diagram", "图表"), f.s.tr("Code", "源码") }, 0..) |id, title, i| {
            const w = (toggle.w - 4) / 2;
            const item = rect(toggle.x + 2 + b.num(i) * w, toggle.y + 2, w, 20);
            const v = try c.control(id, item, true);
            const selected = source == (i == 1);
            if (selected or v.hovered) try c.box(item, 10, if (selected) c.palette.surface_raised else c.palette.surface_hover);
            try c.labelWeight(item, title, 11, .semibold, if (selected) c.palette.text else c.palette.text_muted, true);
        }
        // Click-to-lightbox zoom button on rendered diagrams
        if ((diagram or bmp_tex != null) and controls_x - header.x > 110) {
            const zoom_r = rect(controls_x - 28, card.y + 5, 24, 24);
            controls_x = zoom_r.x;
            const zh = try b.w.iconButton(c, zoom_id, zoom_r, .maximize_2, .{ .tooltip = f.s.tr("Zoom diagram", "放大查看图表") });
            if (zh.clicked) {
                if (bmp_path) |bp| {
                    f.s.lightbox.openImage(bp, "Mermaid");
                } else {
                    f.s.lightbox.openMermaid(src, "Mermaid");
                }
                c.requestFrame();
            }
        }
    }
    if (controls_x - header.x > 26) {
        const icon = rect(card.x + 10, card.y + 9, 16, 16);
        if (languageFile(lang)) |file| try c.fileIcon(file, icon) else try c.icon(if (block.is_mermaid) .workflow_dag else .code, icon, c.palette.icon_muted);
        try c.labelStyled(rect(icon.right() + 7, header.y, controls_x - icon.right() - 12, header.h), if (block.is_mermaid) "Mermaid" else b.fallback(lang, f.s.tr("Code", "代码")), .{ .px = 12, .mono = true, .weight = .semibold, .color = c.palette.text_muted });
    }
    const copy_id = b.w.childId(key, b.id("copy"));
    const v = try c.control(copy_id, copy, true);
    if (v.clicked) try f.emit(.{ .copy_text = src });
    const copied = try copyFeedback(c, state, copy_id, v.clicked);
    if (v.hovered or (v.focused and c.focus_visible)) try c.box(copy, 7, c.palette.surface_hover);
    const ink = if (copied) c.palette.ok_text else c.palette.text_muted;
    try c.icon(if (copied) .check else .copy, rect(copy.x + 7, copy.y + 6, 14, 14), ink);
    if (!compact) try c.labelWeight(rect(copy.x + 27, copy.y, copy.w - 29, copy.h), if (copied) f.s.tr("Copied", "已复制") else f.s.tr("Copy", "复制"), 12, .medium, ink, false);

    if (diagram) {
        try layout.draw(c, body);
    } else if (bmp_tex) |tex| {
        const img_r = rect(body.x, body.y, body.w, bmp_h);
        const hit = try c.control(b.w.childId(key, b.id("mermaid.img")), img_r, true);
        try c.scene.image(c.pixels(img_r), 6 * c.scale, tex.handle, .{ 0, 0, 1, 1 }, tex.handle);
        if (hit.clicked) {
            if (bmp_path) |bp| f.s.lightbox.openImage(bp, "Mermaid");
            c.requestFrame();
        }
    } else {
        if (is_hybrid_candidate) {
            // Request desktop sidecar renderer once per hash
            const already = if (state) |s| s.mermaid_requested.contains(bmp_hash) else false;
            if (!already) {
                if (state) |s| try s.mermaid_requested.put(f.s.allocator, bmp_hash, {});
                try f.emit(.{ .request_mermaid_bitmap = .{ .hash = bmp_hash, .source = src, .dark = c.palette.dark } });
            }
            const banner = rect(body.x, body.y, body.w, 24);
            try c.border(banner, 6, alpha(c.palette.info, 0.09), alpha(c.palette.info, 0.25), 1);
            try c.icon(.sparkles, rect(banner.x + 7, banner.y + 5.5, 13, 13), c.palette.info);
            const msg = try std.fmt.allocPrint(c.temp(), "{s} · {s}", .{ mermaid_kind.label(), f.s.tr("Sidecar diagram renderer requested", "已请求侧车渲染器生成图表") });
            try c.label(rect(banner.x + 25, banner.y, @max(0, banner.w - 30), banner.h), msg, 11.5, c.palette.info, false);
        }
        _ = try codeBody(f, key, rect(body.x, body.y + hybrid_banner_h, body.w, body.h), src, lang, true);
    }
    return h;
}
fn callout(f: *b.Frame, key: u64, doc: *const md.Document, block: md.Block, area: b.R, draw: bool, size: f32, prose: Ink) !f32 {
    const c = f.c;
    const alert = block.alert.?;
    const ink = alertInk(c, alert);
    const title, const icon: b.w.IconId = switch (alert) {
        .note => .{ f.s.tr("Note", "提示"), .info },
        .tip => .{ f.s.tr("Tip", "技巧"), .sparkles },
        .important => .{ f.s.tr("Important", "重要"), .circle_alert },
        .warning => .{ f.s.tr("Warning", "警告"), .alert_triangle },
        .caution => .{ f.s.tr("Caution", "注意"), .shield_alert },
    };
    const body = area.inset(.{ .left = 17, .right = 14, .top = 35 });
    var flow = Flow.init(f, key, body, size * 1.64, draw);
    try spans(&flow, doc, block.spans, size, .regular, prose);
    try flow.layout(false);
    const h = if (block.spans.len() == 0) @as(f32, 37) else 35 + flow.height + 10;
    if (draw) {
        const card = rect(area.x, area.y, area.w, h);
        try c.border(card, 10, alpha(ink, 0.07), alpha(ink, 0.22), 1);
        try c.scene.pushClip(c.pixels(card), 10 * c.scale);
        defer c.scene.popClip() catch unreachable;
        try c.box(rect(area.x, area.y, 3.5, h), 0, ink);
        try c.icon(icon, rect(body.x, area.y + 10, 16, 16), ink);
        try c.labelWeight(rect(body.x + 23, area.y + 6, body.w - 23, 24), title, 14, .bold, ink, false);
        try flow.paint();
    }
    return h;
}
const Attributes = std.StringHashMapUnmanaged([]const u8);
fn attribute(attrs: Attributes, keys: []const []const u8) []const u8 {
    for (keys) |key| if (attrs.get(key)) |v| if (v.len != 0) return v;
    return "";
}
fn directiveChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_';
}
const Directive = struct { text: []const u8, len: usize };
fn directive(a: std.mem.Allocator, src: []const u8, streaming: bool) !?Directive {
    var i: usize = 0;
    while (i < src.len and src[i] == ':') i += 1;
    const colons = i;
    if (colons > 3) return null;
    while (i < src.len and directiveChar(src[i])) i += 1;
    const tag = src[colons..i];
    const partial = Directive{ .text = "", .len = src.len };
    if (!std.ascii.startsWithIgnoreCase(tag, "codex-") and !std.ascii.eqlIgnoreCase(tag, "file-citation")) {
        if (streaming and i == src.len and (std.ascii.startsWithIgnoreCase("codex-", tag) or std.ascii.startsWithIgnoreCase("file-citation", tag))) return partial;
        return null;
    }
    var label: []const u8 = "";
    if (i < src.len and src[i] == '[') {
        const close = std.mem.indexOfScalarPos(u8, src, i + 1, ']') orelse return if (streaming) partial else null;
        label = src[i + 1 .. close];
        i = close + 1;
    }
    if (i == src.len) return if (streaming) partial else null;
    if (src[i] != '{') return null;
    i += 1;
    var attrs: Attributes = .empty;
    while (i < src.len and i <= 2048) {
        if (src[i] == '}') break;
        if (!directiveChar(src[i])) {
            i += 1;
            continue;
        }
        const start = i;
        while (i < src.len and directiveChar(src[i])) i += 1;
        const key = src[start..i];
        while (i < src.len and std.ascii.isWhitespace(src[i])) i += 1;
        if (i == src.len or src[i] != '=') continue;
        i += 1;
        while (i < src.len and std.ascii.isWhitespace(src[i])) i += 1;
        if (i == src.len) break;
        const quote: u8 = if (src[i] == '\'' or src[i] == '"') src[i] else 0;
        if (quote != 0) i += 1;
        const begin = i;
        while (i < src.len and i <= 2048) : (i += 1) {
            if (quote == 0 and (src[i] == '}' or std.ascii.isWhitespace(src[i]))) break;
            if (quote != 0 and src[i] == quote) break;
            if (quote != 0 and src[i] == '\\' and i + 1 < src.len and (src[i + 1] == quote or src[i + 1] == '\\')) i += 1;
        }
        try attrs.put(a, try std.ascii.allocLowerString(a, key), src[begin..i]);
        if (quote != 0 and i < src.len) i += 1;
    }
    if (i >= src.len or src[i] != '}') return if (streaming and src.len <= 2048) partial else null;
    i += 1;
    if (colons == 3) {
        var lines = std.mem.splitScalar(u8, src[i..], '\n');
        if (std.mem.trim(u8, lines.next().?, " \t\r").len == 0) {
            const begin = lines.index orelse src.len - i;
            while (lines.next()) |line| {
                const end = (lines.index orelse (src.len - i + 1)) - 1;
                if (end - begin > 1024) break;
                if (b.same(std.mem.trim(u8, line, " \r\t"), ":::")) {
                    if (label.len == 0) label = std.mem.trim(u8, src[i + begin .. i + end - line.len], " \t\r\n");
                    i += end;
                    break;
                }
            }
        }
    }
    label = b.fallback(label, attribute(attrs, &.{ "label", "title", "name", "text" }));
    const target = attribute(attrs, &.{ "path", "file", "file_path", "filepath", "url", "href" });
    if (target.len == 0) {
        if (label.len == 0) {
            const cmd = attribute(attrs, &.{ "command", "cmd" });
            if (cmd.len == 0) return null;
            label = try std.fmt.allocPrint(a, "\x60{s}\x60", .{try std.mem.replaceOwned(u8, a, cmd, "\x60", "'")});
        }
        return .{ .text = label, .len = i };
    }
    const uri = std.mem.indexOf(u8, target, "://") != null;
    const path = try std.mem.replaceOwned(u8, a, target, "\\", "/");
    const base = if (std.mem.findLastAny(u8, path, "/")) |j| path[j + 1 ..] else path;
    label = b.fallback(label, base);
    const start = attribute(attrs, &.{ "line", "line_number", "lines", "line_range", "start_line", "line_start" });
    const end = attribute(attrs, &.{ "end_line", "line_end" });
    var frag: []const u8 = "";
    if (start.len > 0) {
        const lo = std.mem.trimStart(u8, start, "Ll");
        const hi = std.mem.trimStart(u8, end, "Ll");
        const range = if (hi.len > 0 and !b.same(lo, hi)) try std.fmt.allocPrint(a, "{s}-{s}", .{ lo, hi }) else lo;
        label = try std.fmt.allocPrint(a, "{s}:{s}", .{ label, range });
        frag = if (hi.len > 0 and !b.same(lo, hi)) try std.fmt.allocPrint(a, "#L{s}-L{s}", .{ lo, hi }) else try std.fmt.allocPrint(a, "#L{s}", .{lo});
    }
    const sheet = attribute(attrs, &.{ "sheet", "sheet_name" });
    const slide = attribute(attrs, &.{ "slide", "slide_number" });
    const page = attribute(attrs, &.{ "page", "page_number" });
    if (sheet.len > 0) label = try std.fmt.allocPrint(a, "{s} · {s}", .{ label, sheet });
    if (slide.len > 0) label = try std.fmt.allocPrint(a, "{s} · Slide {s}", .{ label, slide }) else if (page.len > 0) label = try std.fmt.allocPrint(a, "{s} · p.{s}", .{ label, page });
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.writeByte('[');
    for (label) |ch| {
        if (ch == '\\' or ch == '[' or ch == ']') try w.writeByte('\\');
        try w.writeByte(ch);
    }
    try w.writeAll("](");
    if (!uri and std.mem.startsWith(u8, path, "/")) try w.writeAll("file://") else if (!uri and path.len > 2 and path[1] == ':' and path[2] == '/') try w.writeAll("file:///");
    for (path) |ch| {
        if (std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, if (uri) "/:-._~%#?=&+" else "/:-._~", ch) != null) try w.writeByte(ch) else try w.print("%{X:0>2}", .{ch});
    }
    if (std.mem.indexOfScalar(u8, path, '#') == null) try w.writeAll(frag);
    try w.writeByte(')');
    return .{ .text = out.written(), .len = i };
}

fn extractHtmlAttr(tag: []const u8, attr: []const u8) []const u8 {
    var i: usize = 0;
    while (i + attr.len + 1 < tag.len) : (i += 1) {
        if (i > 0 and (std.ascii.isAlphanumeric(tag[i - 1]) or tag[i - 1] == '-' or tag[i - 1] == '_')) continue;
        if (!std.ascii.startsWithIgnoreCase(tag[i..], attr)) continue;
        var j = i + attr.len;
        while (j < tag.len and std.ascii.isWhitespace(tag[j])) j += 1;
        if (j >= tag.len or tag[j] != '=') continue;
        j += 1;
        while (j < tag.len and std.ascii.isWhitespace(tag[j])) j += 1;
        if (j >= tag.len) return "";
        const q = tag[j];
        if (q == '"' or q == '\'') {
            j += 1;
            const start = j;
            while (j < tag.len and tag[j] != q) j += 1;
            return tag[start..j];
        } else {
            const start = j;
            while (j < tag.len and !std.ascii.isWhitespace(tag[j]) and tag[j] != '>' and tag[j] != '/') j += 1;
            return tag[start..j];
        }
    }
    return "";
}

fn firstSrcsetUrl(srcset: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, srcset, " \t\r\n");
    const first_item = if (std.mem.indexOfScalar(u8, trimmed, ',')) |ci| trimmed[0..ci] else trimmed;
    const item = std.mem.trim(u8, first_item, " \t\r\n");
    const end = std.mem.indexOfAny(u8, item, " \t") orelse item.len;
    return item[0..end];
}

/// Rewrites `<picture>` (selecting dark/light `<source>` for `dark`) and `<img>` tags
/// outside fenced code blocks into standard Markdown `![alt](src)` image syntax.
pub fn normalizePictureHtml(a: std.mem.Allocator, src: []const u8, dark: bool) ![]const u8 {
    if (std.ascii.findIgnoreCase(src, "<picture") == null and std.ascii.findIgnoreCase(src, "<img") == null) return src;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    var in_fence = false;
    while (i < src.len) {
        // Track fenced code blocks line-by-line
        if (i == 0 or src[i - 1] == '\n') {
            const line_end = std.mem.indexOfScalarPos(u8, src, i, '\n') orelse src.len;
            const trimmed = std.mem.trimStart(u8, src[i..line_end], " \t");
            if (std.mem.startsWith(u8, trimmed, "```") or std.mem.startsWith(u8, trimmed, "~~~")) {
                in_fence = !in_fence;
                try out.appendSlice(a, src[i..@min(src.len, line_end + 1)]);
                i = @min(src.len, line_end + 1);
                continue;
            }
        }
        if (in_fence) {
            try out.append(a, src[i]);
            i += 1;
            continue;
        }
        if (src[i] == '`') {
            var n = i + 1;
            while (n < src.len and src[n] == '`') n += 1;
            if (std.mem.indexOfPos(u8, src, n, src[i..n])) |close| {
                const end = close + (n - i);
                try out.appendSlice(a, src[i..end]);
                i = end;
                continue;
            }
        }
        if (src[i] == '<' and std.ascii.startsWithIgnoreCase(src[i..], "<picture")) {
            if (std.ascii.findIgnoreCase(src[i..], "</picture>")) |rel_end| {
                const block = src[i .. i + rel_end + 10];
                var dark_src: []const u8 = "";
                var light_src: []const u8 = "";
                var fallback_src: []const u8 = "";
                var alt_text: []const u8 = "";
                var p: usize = 0;
                while (p < block.len) {
                    const lt = std.mem.indexOfScalarPos(u8, block, p, '<') orelse break;
                    const gt = std.mem.indexOfScalarPos(u8, block, lt + 1, '>') orelse break;
                    const tag = block[lt .. gt + 1];
                    if (std.ascii.startsWithIgnoreCase(tag, "<source")) {
                        const media = extractHtmlAttr(tag, "media");
                        const srcset = firstSrcsetUrl(extractHtmlAttr(tag, "srcset"));
                        if (srcset.len > 0) {
                            if (b.contains(media, "dark")) dark_src = srcset else if (b.contains(media, "light")) light_src = srcset;
                        }
                    } else if (std.ascii.startsWithIgnoreCase(tag, "<img")) {
                        fallback_src = extractHtmlAttr(tag, "src");
                        alt_text = extractHtmlAttr(tag, "alt");
                    }
                    p = gt + 1;
                }
                const chosen = if (dark) b.fallback(dark_src, fallback_src) else b.fallback(light_src, fallback_src);
                if (chosen.len > 0) {
                    try out.appendSlice(a, "![");
                    try out.appendSlice(a, alt_text);
                    try out.appendSlice(a, "](");
                    try out.appendSlice(a, chosen);
                    try out.append(a, ')');
                }
                i += rel_end + 10;
                continue;
            }
        }
        if (src[i] == '<' and std.ascii.startsWithIgnoreCase(src[i..], "<img")) {
            if (std.mem.indexOfScalarPos(u8, src, i + 4, '>')) |gt| {
                const tag = src[i .. gt + 1];
                const img_src = extractHtmlAttr(tag, "src");
                const alt_text = extractHtmlAttr(tag, "alt");
                if (img_src.len > 0) {
                    try out.appendSlice(a, "![");
                    try out.appendSlice(a, alt_text);
                    try out.appendSlice(a, "](");
                    try out.appendSlice(a, img_src);
                    try out.append(a, ')');
                    i = gt + 1;
                    continue;
                }
            }
        }
        try out.append(a, src[i]);
        i += 1;
    }
    return try out.toOwnedSlice(a);
}

pub const DetailsSegment = struct {
    is_details: bool = false,
    default_open: bool = false,
    summary: []const u8 = "",
    body: []const u8 = "",
};

/// Splits top-level `<details [open]><summary>...</summary>body</details>` blocks
/// outside fenced code blocks. Returns null if no `<details>` block is present.
pub fn splitDetailsSegments(a: std.mem.Allocator, src: []const u8) !?[]const DetailsSegment {
    if (std.ascii.findIgnoreCase(src, "<details") == null) return null;
    var segs: std.ArrayList(DetailsSegment) = .empty;
    errdefer segs.deinit(a);
    var cursor: usize = 0;
    var i: usize = 0;
    var in_fence = false;
    var found = false;

    while (i < src.len) {
        if (i == 0 or src[i - 1] == '\n') {
            const line_end = std.mem.indexOfScalarPos(u8, src, i, '\n') orelse src.len;
            const trimmed = std.mem.trimStart(u8, src[i..line_end], " \t");
            if (std.mem.startsWith(u8, trimmed, "```") or std.mem.startsWith(u8, trimmed, "~~~")) {
                in_fence = !in_fence;
                i = @min(src.len, line_end + 1);
                continue;
            }
        }
        if (in_fence) {
            i += 1;
            continue;
        }
        if (src[i] == '<' and std.ascii.startsWithIgnoreCase(src[i..], "<details")) {
            const open_gt = std.mem.indexOfScalarPos(u8, src, i + 8, '>') orelse {
                i += 1;
                continue;
            };
            const open_tag = src[i .. open_gt + 1];
            const close_rel = std.ascii.findIgnoreCase(src[open_gt + 1 ..], "</details>") orelse {
                i += 1;
                continue;
            };
            const inner_start = open_gt + 1;
            const inner_end = inner_start + close_rel;
            const prose_before = std.mem.trim(u8, src[cursor..i], " \t\r\n");
            if (prose_before.len > 0) try segs.append(a, .{ .is_details = false, .body = prose_before });

            const inner = src[inner_start..inner_end];
            var summary: []const u8 = "Details";
            var body = inner;
            if (std.ascii.findIgnoreCase(inner, "<summary")) |s_start| {
                if (std.mem.indexOfScalarPos(u8, inner, s_start + 8, '>')) |s_gt| {
                    if (std.ascii.findIgnoreCase(inner[s_gt + 1 ..], "</summary>")) |s_end_rel| {
                        summary = std.mem.trim(u8, inner[s_gt + 1 .. s_gt + 1 + s_end_rel], " \t\r\n");
                        const after = s_gt + 1 + s_end_rel + 10;
                        body = std.mem.trim(u8, inner[after..], " \t\r\n");
                    }
                }
            }
            const default_open = std.ascii.findIgnoreCase(open_tag, " open") != null;
            try segs.append(a, .{
                .is_details = true,
                .default_open = default_open,
                .summary = b.fallback(summary, "Details"),
                .body = std.mem.trim(u8, body, " \t\r\n"),
            });
            found = true;
            i = inner_end + 10;
            cursor = i;
            continue;
        }
        i += 1;
    }
    if (!found) {
        segs.deinit(a);
        return null;
    }
    const tail = std.mem.trim(u8, src[cursor..], " \t\r\n");
    if (tail.len > 0) try segs.append(a, .{ .is_details = false, .body = tail });
    return try segs.toOwnedSlice(a);
}

// Preserve the retained incremental document unless a visible rewrite is needed.
// The frame arena owns any projected document and URLs emitted from it.
fn displayDocument(f: *b.Frame, key: u64, doc: *const md.Document, state: ?*MarkdownState) !*const md.Document {
    const a = f.c.temp();
    var src = doc.source;
    const pic_norm = try normalizePictureHtml(a, src, f.c.palette.dark);
    const rewrote_html = !b.same(pic_norm, src);
    if (rewrote_html) src = pic_norm;

    const entries = f.store.timeline;
    const streaming_key = if (state) |s| s.streaming_key else null;
    const streaming = if (streaming_key) |active| active == key else f.run != null and entries.len > 0 and b.chat.entryKey(f.store.active_thread, entries[entries.len - 1]) == key;
    var limit = src.len;
    // A network chunk can end between the bytes of a scalar.
    if (limit > 0 and src[limit - 1] >= 128) {
        var lead = limit - 1;
        while (lead > 0 and src[lead] & 0xc0 == 0x80) lead -= 1;
        const len = std.unicode.utf8ByteSequenceLength(src[lead]) catch 1;
        if (len > limit - lead) limit = lead;
    }
    const has_directive = std.ascii.findIgnoreCase(src, ":codex-") != null or std.ascii.findIgnoreCase(src, ":file-citation") != null;
    if (!rewrote_html and !streaming and !has_directive and limit == src.len) return doc;

    const working_doc: *const md.Document = if (rewrote_html) blk: {
        const tmp = try a.create(md.Document);
        tmp.* = try md.parse(a, src[0..limit]);
        break :blk tmp;
    } else doc;
    if (!streaming and !has_directive and limit == src.len) return working_doc;

    var buf: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    var i: usize = 0;
    for (working_doc.blocks) |block| {
        const end = @min(limit, block.source.end);
        if (block.kind == .code_block or block.kind == .frontmatter) {
            i = @max(i, end);
            continue;
        }
        i = @max(i, block.source.start);
        while (i < end) {
            const ch = src[i];
            if (ch == '\\') {
                i += 2;
                continue;
            }
            if (ch == '\x60') {
                var n = i + 1;
                while (n < end and src[n] == ch) n += 1;
                if (std.mem.indexOfPos(u8, src[0..end], n, src[i..n])) |j| i = j + n - i else i = n;
                continue;
            }
            if (ch == ':' and (i == 0 or (!directiveChar(src[i - 1]) and src[i - 1] != '/' and src[i - 1] != ':'))) {
                if (try directive(a, src[i..limit], streaming)) |d| {
                    try buf.appendSlice(a, src[copied..i]);
                    try buf.appendSlice(a, d.text);
                    i += d.len;
                    copied = i;
                    continue;
                }
            }
            // Hold a partial destination / label at the live tail, including inside GFM cells.
            if (streaming and ch == '[' and end == limit) {
                const close = std.mem.indexOfScalarPos(u8, src[0..end], i + 1, ']');
                if (close == null or close.? + 1 == end or
                    (src[close.? + 1] == '(' and std.mem.indexOfScalarPos(u8, src[0..end], close.? + 2, ')') == null))
                {
                    limit = if (i > 0 and src[i - 1] == '!') i - 1 else i;
                    break;
                }
            }
            i += 1;
        }
    }
    if (copied == 0 and limit == src.len) return working_doc;
    const shown = if (copied != 0) blk: {
        try buf.appendSlice(a, src[copied..limit]);
        break :blk buf.items;
    } else src[0..limit];
    const projected = try a.create(md.Document);
    projected.* = try md.parse(a, shown);
    return projected;
}

pub fn paint(f: *b.Frame, key: u64, doc: *const md.Document, r: b.R, draw: bool) !f32 {
    return paintWithState(f, key, doc, r, draw, null);
}
fn listMarker(c: *b.C, block: md.Block, x: f32, baseline: f32, size: f32) !void {
    const mid = baseline - size * 0.32;
    if (block.task != .none) {
        const box = rect(x + 1, mid - 5.5, 11, 11);
        const checked = block.task == .checked;
        try c.border(box, 3, if (checked) c.palette.accent else c.palette.surface, c.palette.accent, 1 / c.scale);
        if (checked) try c.icon(.check, box, c.palette.surface);
    } else if (block.ordered) {
        const number = try std.fmt.allocPrint(c.temp(), "{d}.", .{block.number});
        var line = try c.text.shapeSingleLine(number, .{ .px = size * c.scale, .tnum = true });
        defer line.deinit();
        try line.emit(c.scene, (x + 18) * c.scale - line.width, baseline * c.scale, c.palette.text_muted);
    } else {
        const d: f32 = if (block.indent_depth == 0) 4.5 else 4;
        try c.box(rect(x + 4, mid - d / 2, d, d), d / 2, c.palette.accent);
    }
}

fn resolveLocalImagePath(f: *b.Frame, url: []const u8) !?[]const u8 {
    if (!isSafeImageUrl(url)) return null;
    if (std.ascii.startsWithIgnoreCase(url, "https://")) return null;
    const path = fileTarget(url) orelse return null;
    const root = b.fallback(f.thread.Worktree, f.project.Path);
    if (!std.fs.path.isAbsolute(path) and root.len > 0) {
        return try std.fs.path.join(f.c.temp(), &.{ root, path });
    }
    return path;
}

fn paintInlineImageBlock(f: *b.Frame, key: u64, url: []const u8, alt: []const u8, area: b.R, draw: bool) !f32 {
    const c = f.c;
    if (!isSafeImageUrl(url)) return 0;
    const local_path = try resolveLocalImagePath(f, url);
    if (local_path) |path| {
        if (f.s.images) |*cache| {
            if (try cache.get(c, path, .full)) |tex| {
                const max_w = @min(area.w, 520);
                const aspect = b.num(tex.original_height) / @max(1, b.num(tex.original_width));
                var iw = @min(max_w, b.num(tex.original_width));
                var ih = iw * aspect;
                if (ih > 320) {
                    ih = 320;
                    iw = ih / @max(0.01, aspect);
                }
                const box = rect(area.x, area.y, @max(48, iw), @max(48, ih));
                if (draw) {
                    const hit = try c.control(key, box, true);
                    try c.scene.image(c.pixels(box), 8 * c.scale, tex.handle, .{ 0, 0, 1, 1 }, tex.handle);
                    try c.border(box, 8, @splat(0), if (hit.hovered) c.palette.accent else c.palette.border_subtle, 1);
                    if (hit.hovered) {
                        const lens = rect(box.x + (box.w - 28) / 2, box.y + (box.h - 28) / 2, 28, 28);
                        try c.box(lens, 14, .{ 0, 0, 0, 0.56 });
                        try c.icon(.zoom_in, lens.inset(.all(6)), .{ 1, 1, 1, 1 });
                    }
                    if (hit.clicked) {
                        f.s.lightbox.openImage(path, alt);
                        c.requestFrame();
                    }
                }
                return box.h;
            }
        }
    }
    // Safe fallback pill for remote HTTPS images or uncached local images
    const label = b.fallback(alt, std.fs.path.basename(url));
    const pill_w = @min(area.w, 34 + try b.textWidth(c, label, 12.5, .medium));
    const pill = rect(area.x, area.y, pill_w, 28);
    if (draw) {
        const hit = try c.control(key, pill, true);
        try c.border(pill, 8, if (hit.hovered) c.palette.surface_hover else c.palette.surface, c.palette.border_subtle, 1);
        try c.icon(.image, rect(pill.x + 8, pill.y + 7, 14, 14), c.palette.accent);
        try c.labelWeight(rect(pill.x + 26, pill.y, @max(0, pill.w - 32), pill.h), label, 12.5, .medium, c.palette.text, false);
        if (hit.clicked) {
            if (local_path) |path| {
                f.s.lightbox.openImage(path, alt);
                c.requestFrame();
            } else {
                try f.emit(.{ .open_link = url });
            }
        }
    }
    return 28;
}

pub fn paintWithState(f: *b.Frame, key: u64, raw: *const md.Document, r: b.R, draw: bool, state: ?*MarkdownState) !f32 {
    return paintProse(f, key, raw, r, draw, state, f.s.chat_font_size, f.c.palette.text);
}

pub fn paintProse(f: *b.Frame, key: u64, raw: *const md.Document, r: b.R, draw: bool, state: ?*MarkdownState, base: f32, prose: Ink) !f32 {
    // Handle collapsible <details>/<summary> GFM blocks cleanly before normal block rendering.
    if (try splitDetailsSegments(f.c.temp(), raw.source)) |segs| {
        const c = f.c;
        const gap = base * 0.55;
        var y: f32 = 0;
        for (segs, 0..) |seg, si| {
            const skey = b.w.childId(b.keyId(key, "details.seg"), si);
            if (!seg.is_details) {
                const sub = try f.c.temp().create(md.Document);
                sub.* = try md.parse(f.c.temp(), seg.body);
                y += try paintBlocks(f, skey, sub, rect(r.x, r.y + y, r.w, 0), draw, state, base, prose);
            } else {
                const head_id = b.w.childId(skey, b.id("details"));
                const mem = try c.memory(head_id);
                var is_open = if (state) |s| s.details_open.get(head_id) orelse seg.default_open else if (mem.index == 0) seg.default_open else mem.index == 2;
                if (activated(c, head_id)) is_open = !is_open;
                if (draw) {
                    if (state) |s| {
                        try s.details_open.put(f.s.allocator, head_id, is_open);
                    } else mem.index = if (is_open) 2 else 1;
                }
                const header_h: f32 = 34;
                var body_h: f32 = 0;
                const sub_doc: ?*md.Document = if (is_open and seg.body.len > 0) blk: {
                    const sd = try c.temp().create(md.Document);
                    sd.* = try md.parse(c.temp(), seg.body);
                    body_h = try paintBlocks(f, b.keyId(skey, "body"), sd, rect(r.x + 14, r.y + y + header_h + 6, @max(1, r.w - 28), 0), false, state, base, prose);
                    break :blk sd;
                } else null;
                const total_h = header_h + (if (is_open and body_h > 0) body_h + 14 else 0);
                if (draw) {
                    const card = rect(r.x, r.y + y, r.w, total_h);
                    try c.border(card, 10, c.palette.surface, c.palette.border_subtle, 1);
                    const head_r = rect(card.x + 1, card.y + 1, card.w - 2, header_h - 1);
                    const hit = try c.control(head_id, head_r, true);
                    if (hit.hovered or hit.focused) try c.box(head_r, 9, c.palette.surface_hover);
                    try b.live_shimmer.paintChevron(c, rect(head_r.x + 10, head_r.y + 11, 12, 12), if (is_open) 1 else 0);
                    try c.labelWeight(rect(head_r.x + 28, head_r.y, @max(0, head_r.w - 38), head_r.h), seg.summary, 13, .semibold, c.palette.text, false);
                    if (is_open) {
                        if (sub_doc) |sd| {
                            try c.box(rect(card.x + 10, card.y + header_h, card.w - 20, 1), 0, c.palette.border_subtle);
                            _ = try paintBlocks(f, b.keyId(skey, "body"), sd, rect(r.x + 14, r.y + y + header_h + 6, @max(1, r.w - 28), 0), true, state, base, prose);
                        }
                    }
                }
                y += total_h + gap;
            }
        }
        return y;
    }
    return paintBlocks(f, key, raw, r, draw, state, base, prose);
}

fn paintBlocks(f: *b.Frame, key: u64, raw: *const md.Document, r: b.R, draw: bool, state: ?*MarkdownState, base: f32, prose: Ink) !f32 {
    const doc = try displayDocument(f, key, raw, state);
    const c = f.c;
    const gap = base * 0.55;
    var y: f32 = 0;
    for (doc.blocks, 0..) |block, i| {
        const block_key = b.w.childId(key, i);
        switch (block.kind) {
            .code_block => y += (try codeCard(f, block_key, doc, block, rect(r.x, r.y + y, r.w, 0), draw, state)) + gap,
            .alert => y += (try callout(f, block_key, doc, block, rect(r.x, r.y + y, r.w, 0), draw, base, prose)) + gap,
            .thematic_break => {
                if (draw) try c.box(rect(r.x, r.y + y + 7, r.w, 1), 0, c.palette.border);
                y += 16;
            },
            .table => {
                y += try table(f, block_key, doc, block, rect(r.x, r.y + y, r.w, 0), draw, prose);
                y += gap;
            },
            .frontmatter => {
                for (block.fields.slice(doc.fields), 0..) |field, j| {
                    var flow = Flow.init(f, b.w.childId(block_key, j), rect(r.x, r.y + y, r.w, 0), 20, draw);
                    try flow.run(doc.text(field.key), .{ .mono = true, .tnum = true, .size = 12.5 }, c.palette.accent);
                    try flow.run("  ", .{}, c.palette.text);
                    try flow.run(doc.text(field.value), .{ .size = 13 }, c.palette.text_muted);
                    try flow.layout(false);
                    try flow.paint();
                    y += flow.height;
                }
            },
            else => {
                // Check for standalone inline image paragraph (`![alt](path)` or normalized `<picture>`)
                const block_spans = block.spans.slice(doc.spans);
                if (block.kind == .paragraph and block_spans.len == 1 and block_spans[0].kind == .image) {
                    if (block_spans[0].url) |uref| {
                        const url = doc.text(uref);
                        const alt = doc.text(block_spans[0].text);
                        const ih = try paintInlineImageBlock(f, b.w.childId(block_key, 0), url, alt, rect(r.x, r.y + y, r.w, 0), draw);
                        if (ih > 0) {
                            y += ih + gap;
                            continue;
                        }
                    }
                }
                const heading = block.kind == .heading;
                const list = block.kind == .list_item;
                const level = std.math.clamp(block.level, 1, 6) - 1;
                const size = if (heading) base * ([_]f32{ 1.35, 1.22, 1.11, 1.05, 1, 1 })[level] else base;
                if (heading and i > 0) y += base * ([_]f32{ 0.95, 0.85, 0.72, 0.62, 0.55, 0.55 })[level];
                const depth = if (list) @min(b.num(block.indent_depth) * 18, r.w * 0.4) else 0;
                const gutter: f32 = if (list) (if (block.ordered and block.task == .none) @as(f32, 22) else 16) else if (block.kind == .blockquote) 15 else 0;
                const indent = depth + gutter;
                var flow = Flow.init(f, block_key, rect(r.x + indent, r.y + y, @max(0, r.w - indent), 0), size * 1.64, draw);
                try spans(&flow, doc, block.spans, size, if (heading) .semibold else .regular, prose);
                try flow.layout(false);
                if (draw and list) try listMarker(c, block, r.x + depth, flow.first_baseline, size);
                if (draw and block.kind == .blockquote) try c.box(rect(r.x, r.y + y, 3, flow.height), 1.5, c.palette.border_strong);
                try flow.paint();
                y += flow.height;
                y += if (heading) base * ([_]f32{ 0.45, 0.40, 0.34, 0.30, 0.28, 0.28 })[level] else if (list) base * 0.35 else gap;
            },
        }
    }
    return y;
}

test "narrow Markdown wraps CJK closers across styles and oversized capsules only at grapheme boundaries on RTX 5070" {
    const a = std.testing.allocator;
    const unicode = @import("unicode");
    const Test = struct {
        work: b.WorkbenchState,
        store: b.Store,
        doc: md.Document,
        width: f32 = 0,
        fn draw(c: *b.C, _: b.R) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            var frame = b.Frame{ .c = c, .s = &self.work, .store = &self.store, .snap = .{} };
            const r = rect(8, 8, self.width, 0);
            const measured = try paint(&frame, 72, &self.doc, r, false);
            try std.testing.expectEqual(measured, try paint(&frame, 72, &self.doc, r, true));
        }
    };
    var fixture = Test{
        .work = try b.WorkbenchState.init(a),
        .store = try b.Store.init(a, "test"),
        .doc = try md.parse(a, "甲乙**丙**，丁戊。**己**）庚：辛；壬！癸？甲》乙】丙、丁。\x60éééé👩‍💻éééééé\x60，结束。"),
    };
    defer fixture.work.deinit();
    defer fixture.store.deinit();
    defer fixture.doc.deinit();
    const t = try b.ui.tester.Tester.init(a, 300, 800, true);
    defer t.deinit();
    t.setView(Test.draw, &fixture);
    for ([_]f32{ 18, 35, 53, 76, 97 }, 0..) |width, i| {
        fixture.width = width;
        t.scale = if (i % 2 == 0) 1 else 1.5;
        try t.frame();
        try std.testing.expect(std.mem.sliceTo(&t.stats.adapter_name, 0).len > 0);
        const block = t.ctx.selection.state.blocks.items[0];
        const h = fixture.work.chat_font_size * 1.64;
        const n: usize = @intFromFloat(@round(block.rect.h / h));
        try std.testing.expect(n > 2);
        var clusters = try unicode.graphemes(block.text);
        var boundary: usize = 0;
        var prev: usize = 0;
        for (0..n) |row| {
            const start = block.callbacks.hit.?(block.callbacks.ctx, &block, .{ block.rect.x, block.rect.y + (b.num(row) + 0.5) * h });
            if (row == 0) try std.testing.expectEqual(0, start) else try std.testing.expect(start > prev);
            prev = start;
            while (boundary < start) boundary += clusters.next().?.len;
            try std.testing.expectEqual(boundary, start);
            for ([_][]const u8{ "，", "。", "：", "；", "！", "？", "）", "》", "】", "、" }) |closer| {
                try std.testing.expect(!std.mem.startsWith(u8, block.text[start..], closer));
            }
        }
    }
}
