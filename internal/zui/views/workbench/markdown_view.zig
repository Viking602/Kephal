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
    streaming_key: ?u64 = null,
    wake_at: ?*const fn (*b.C, f64) void = null,

    pub fn deinit(self: *MarkdownState, allocator: std.mem.Allocator) void {
        self.source_blocks.deinit(allocator);
        self.* = .{};
    }
};
const rect = b.rect;
const Ink = b.w.Color;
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
                    try flow.run(try fileLabel(c, path, doc.text(span.text)), .{ .size = size * 0.90, .weight = .medium, .file = path, .url = url, .control = control }, c.palette.text);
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
    const Callback = *const fn (?*anyopaque, u32, usize, u32) callconv(.winapi) void;
    extern "user32" fn SetTimer(?*anyopaque, usize, u32, Callback) callconv(.winapi) usize;
    extern "user32" fn KillTimer(?*anyopaque, usize) callconv(.winapi) i32;

    // Window-bound timers dispatch on the UI thread and are destroyed with the window.
    fn expired(hwnd: ?*anyopaque, _: u32, id: usize, _: u32) callconv(.winapi) void {
        _ = KillTimer(hwnd, id);
        const c: *b.C = @ptrFromInt(id);
        c.requestFrame();
    }
    fn arm(c: *b.C, state: ?*MarkdownState, until: f64) !void {
        // Multiple copied blocks share the earliest wake. Its settle frame arms the next one.
        const timer = try c.memory(b.id("markdown.copy.timer"));
        const pending: f64 = @bitCast(timer.first);
        if (pending > c.now and pending <= until) return;
        timer.first = @bitCast(until);
        if (state) |s| if (s.wake_at) |wake| return wake(c, until);
        if (@import("builtin").os.tag == .windows) if (c.window) |w| {
            _ = SetTimer(w.hwnd, @intFromPtr(c), @intFromFloat(@ceil((until - c.now) * 1000) + 1), expired);
        };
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
fn codeCard(f: *b.Frame, key: u64, doc: *const md.Document, block: md.Block, area: b.R, draw: bool, state: ?*MarkdownState) !f32 {
    const c = f.c;
    const lang = doc.text(block.language);
    const src = doc.text(block.raw_code);
    const body = area.inset(.{ .left = 12, .right = 12, .top = 40 });
    const diagram_id = b.w.childId(key, b.id("diagram"));
    const source_id = b.w.childId(key, b.id("source"));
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
    var layout: mermaid.Layout = undefined;
    const diagram = block.is_mermaid and !source and try layout.prepare(c, src);
    const h = 48 + (if (diagram) layout.height(body.w) else try codeBody(f, key, body, src, lang, false));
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
    if (diagram) try layout.draw(c, body) else _ = try codeBody(f, key, body, src, lang, true);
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

// Preserve the retained incremental document unless a visible rewrite is needed.
// The frame arena owns any projected document and URLs emitted from it.
fn displayDocument(f: *b.Frame, key: u64, doc: *const md.Document, state: ?*MarkdownState) !*const md.Document {
    const a = f.c.temp();
    const src = doc.source;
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
    if (!streaming and !has_directive and limit == src.len) return doc;
    var buf: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    var i: usize = 0;
    for (doc.blocks) |block| {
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
    if (copied == 0 and limit == src.len) return doc;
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

pub fn paintWithState(f: *b.Frame, key: u64, raw: *const md.Document, r: b.R, draw: bool, state: ?*MarkdownState) !f32 {
    return paintProse(f, key, raw, r, draw, state, f.s.chat_font_size, f.c.palette.text);
}

pub fn paintProse(f: *b.Frame, key: u64, raw: *const md.Document, r: b.R, draw: bool, state: ?*MarkdownState, base: f32, prose: Ink) !f32 {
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
        try std.testing.expect(b.contains(std.mem.sliceTo(&t.stats.adapter_name, 0), "RTX 5070"));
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
