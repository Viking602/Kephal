//! Workspace file and patch panes. The host supplies tree nodes and responds
//! to open/save intents. Loaded documents and patches are owned by State.
const std = @import("std");
const ui = @import("ui");
const core = @import("core");
const rich = @import("rich");
const protocol = @import("app").protocol;
const ws = @import("mod.zig");
const tr = ws.tr;
const Sink = ws.ActionSink;
const w = ui.widgets;
const C = w.UiContext;
const Rect = w.Rect;
const rect = w.rect;
const Editor = core.editor_core.EditorCore;
const Allocator = std.mem.Allocator;
const Color = ui.theme.Color;
const row_h: f32 = 21;
const gutter: f32 = 46;

pub const ids = struct {
    pub const tree = 0x46494c450100;
    pub const filter = tree + 1;
    pub const editor = tree + 2;
    pub const save = tree + 3;
    pub const changes = tree + 4;
    pub const layout = tree + 5;
    pub const diff = tree + 6;
};

pub const DiffView = struct {
    allocator: Allocator,
    raw: []const u8 = "",
    patch: ?rich.diff.Patch = null,
    // Both layouts index the same immutable rows. Context can have different
    // lexical state on either side (e.g. adding a multiline comment opener).
    syntax: []const RowSyntax = &.{},
    counts: []const Delta = &.{},
    scroll: f32 = 0,
    const RowSyntax = struct { before: []const rich.syntax.Token = &.{}, after: []const rich.syntax.Token = &.{} };
    const Delta = struct { added: usize = 0, removed: usize = 0 };

    pub fn init(a: Allocator) DiffView {
        return .{ .allocator = a };
    }
    pub fn deinit(self: *DiffView) void {
        if (self.patch) |*patch| patch.deinit();
        self.allocator.free(self.raw);
        self.allocator.free(self.counts);
    }
    /// The caller owns the list. Path strings borrow this view's patch.
    pub fn fileNames(self: *const DiffView, a: Allocator) ![]const []const u8 {
        const patch = self.patch orelse return &.{};
        const names = try a.alloc([]const u8, patch.files.len);
        for (patch.files, names) |file, *name| name.* = filePath(file);
        return names;
    }
    /// Parsing and intra-line matching happen once per incoming patch.
    pub fn setPatch(self: *DiffView, bytes: []const u8) !void {
        const a = self.allocator;
        const owned = try a.dupe(u8, bytes);
        errdefer a.free(owned);
        var patch = try rich.diff.parseUnifiedDiff(a, owned);
        errdefer patch.deinit();
        const counts = try a.alloc(Delta, patch.files.len);
        errdefer a.free(counts);
        const arena = patch.arena.allocator();
        const syntax = try arena.alloc(RowSyntax, patch.unified_rows.len);
        var tokens: std.ArrayList(rich.syntax.Token) = .empty;
        defer tokens.deinit(a);
        for (patch.files, counts) |file, *count| {
            count.* = .{};
            const language = rich.syntax.normalizeLanguage(filePath(file));
            var before: rich.syntax.LineState = .{};
            var after: rich.syntax.LineState = .{};
            for (file.unified.start..file.unified.start + file.unified.len) |i| {
                const row = patch.unified_rows[i];
                syntax[i] = .{};
                if (row.kind == .hunk) {
                    before = .{};
                    after = .{};
                    continue;
                }
                const shared = row.kind == .context and std.meta.eql(before, after);
                if (row.kind != .add) {
                    tokens.clearRetainingCapacity();
                    try rich.syntax.tokenizeLineInto(a, language, row.text, &before, &tokens);
                    syntax[i].before = try arena.dupe(rich.syntax.Token, tokens.items);
                } else count.added += 1;
                if (shared) {
                    after = before;
                    syntax[i].after = syntax[i].before;
                } else if (row.kind != .del) {
                    tokens.clearRetainingCapacity();
                    try rich.syntax.tokenizeLineInto(a, language, row.text, &after, &tokens);
                    syntax[i].after = try arena.dupe(rich.syntax.Token, tokens.items);
                } else count.removed += 1;
            }
        }
        self.deinit();
        self.* = .{ .allocator = a, .raw = owned, .patch = patch, .counts = counts, .syntax = syntax };
    }
};

pub const State = struct {
    allocator: Allocator,
    /// Borrowed paths in tree order. Children refer to folders by path.
    nodes: []const protocol.FileNode = &.{},
    collapsed: std.StringHashMapUnmanaged(void) = .empty,
    filter: Editor,
    editor: Editor,
    path: []const u8 = "",
    digest: []const u8 = "",
    baseline: []const u8 = "",
    binary: bool = false,
    ui_language: ws.Language = .en,
    language: rich.syntax.Language = .plain,
    // Entry i is the lexer state immediately after line i.
    states: std.ArrayList(rich.syntax.LineState) = .empty,
    tree_scroll: f32 = 0,
    horizontal: f32 = 0,
    diff: DiffView,
    selected_change: usize = 0,
    changes_scroll: f32 = 0,
    split: bool = false,

    pub fn init(a: Allocator) !State {
        var filter = try Editor.init(a, .{ .multiline = false });
        errdefer filter.deinit();
        return .{ .allocator = a, .filter = filter, .editor = try Editor.init(a, .{}), .diff = .init(a) };
    }
    pub fn deinit(self: *State) void {
        const a = self.allocator;
        var keys = self.collapsed.keyIterator();
        while (keys.next()) |key| a.free(key.*);
        self.collapsed.deinit(a);
        self.editor.deinit();
        self.filter.deinit();
        self.diff.deinit();
        self.states.deinit(a);
        a.free(self.path);
        a.free(self.digest);
        a.free(self.baseline);
    }
    pub fn loadDocument(self: *State, file: protocol.File) !void {
        const a = self.allocator;
        const name = try a.dupe(u8, file.Path);
        errdefer a.free(name);
        const digest = try a.dupe(u8, file.Digest);
        errdefer a.free(digest);
        var editor = try Editor.init(a, .{});
        errdefer editor.deinit();
        if (!file.Binary) try editor.setText(file.Text);
        const baseline = try a.dupe(u8, editor.text());
        self.editor.deinit();
        a.free(self.path);
        a.free(self.digest);
        a.free(self.baseline);
        self.path = name;
        self.digest = digest;
        self.baseline = baseline;
        self.editor = editor;
        self.binary = file.Binary;
        self.language = rich.syntax.normalizeLanguage(name);
        self.horizontal = 0;
        self.states.clearRetainingCapacity();
    }
    pub fn revealLines(self: *State, first: usize, last: usize) void {
        if (first == 0 or self.binary) return;
        const limit = self.editor.lineCount() - 1;
        const start = @min(first - 1, limit);
        const end = @min(@max(first, last) - 1, limit);
        self.editor.setSelection(self.editor.lineStart(start), self.editor.lineEnd(end));
        self.editor.scroll_y = n(start) * row_h;
    }
    pub fn dirty(self: *const State) bool {
        return !std.mem.eql(u8, self.baseline, self.editor.text());
    }
    /// Use for a synchronous in-memory save. An asynchronous host should pass
    /// its acknowledged snapshot and digest to acceptSave instead.
    pub fn markSaved(self: *State) !void {
        const copy = try self.allocator.dupe(u8, self.editor.text());
        self.allocator.free(self.baseline);
        self.baseline = copy;
    }
    /// Advance the baseline for this document without losing edits made while
    /// a save was in flight. The echoed text is the LF text sent in save_file.
    pub fn acceptSave(self: *State, expected_digest: []const u8, saved: protocol.File) !bool {
        if (!std.mem.eql(u8, self.path, saved.Path) or !std.mem.eql(u8, self.digest, expected_digest)) return false;
        const baseline = try self.allocator.dupe(u8, saved.Text);
        errdefer self.allocator.free(baseline);
        const digest = try self.allocator.dupe(u8, saved.Digest);
        self.allocator.free(self.baseline);
        self.allocator.free(self.digest);
        self.baseline = baseline;
        self.digest = digest;
        return true;
    }
    fn toggleFolder(self: *State, path: []const u8) !void {
        if (self.collapsed.fetchRemove(path)) |old| {
            self.allocator.free(old.key);
        } else {
            const key = try self.allocator.dupe(u8, path);
            errdefer self.allocator.free(key);
            try self.collapsed.put(self.allocator, key, {});
        }
    }
    fn visible(self: *const State, path: []const u8) bool {
        const query = std.mem.trim(u8, self.filter.text(), " \t");
        if (query.len != 0) return std.ascii.findIgnoreCase(path, query) != null;
        for (path, 0..) |ch, i| if ((ch == '/' or ch == '\\') and self.collapsed.contains(path[0..i])) return false;
        return true;
    }
    fn line(self: *const State, i: usize) []const u8 {
        return self.editor.text()[self.editor.lineStart(i)..self.editor.lineEnd(i)];
    }
    fn checkpoint(self: *State, row: usize) !rich.syntax.LineState {
        var carry: rich.syntax.LineState = if (self.states.items.len == 0) .{} else self.states.items[self.states.items.len - 1];
        while (self.states.items.len < row) {
            const tokens = try rich.syntax.tokenizeLine(self.allocator, self.language, self.line(self.states.items.len), &carry);
            self.allocator.free(tokens);
            try self.states.append(self.allocator, carry);
        }
        return if (row == 0) .{} else self.states.items[row - 1];
    }
};

fn n(i: usize) f32 {
    return @floatFromInt(i);
}
fn basename(path: []const u8) []const u8 {
    return if (std.mem.findLastAny(u8, path, "/\\")) |i| path[i + 1 ..] else path;
}
fn railWidth(r: Rect) f32 {
    return @min(260, @round(r.w * 0.31));
}
const Scope = struct {
    wheel: ?u64,
    clip: Rect,
    fn begin(c: *C, r: Rect, wheel: ?u64) !Scope {
        const prior: Scope = .{ .wheel = c.layer.wheel, .clip = c.layer.clip };
        try c.scene.pushClip(c.pixels(r), 0);
        c.layer.wheel = wheel;
        c.layer.clip = prior.clip.intersect(r);
        return prior;
    }
    fn end(self: Scope, c: *C) void {
        c.layer.wheel = self.wheel;
        c.layer.clip = self.clip;
        c.scene.popClip() catch unreachable;
    }
};
const Window = struct { first: usize, last: usize, offset: f32 };
fn visibleRows(c: *C, r: Rect, id: u64, count: usize, height: f32, scroll: *f32) Window {
    for (c.events.items) |event| if (event.target == id and event.input == .scroll) {
        scroll.* += event.input.scroll.dy;
    };
    scroll.* = std.math.clamp(scroll.*, 0, @max(0, n(count) * height - r.h));
    const first: usize = @min(count, @as(usize, @intFromFloat(@floor(scroll.* / height))));
    const last: usize = @min(count, @as(usize, @intFromFloat(@ceil((scroll.* + r.h) / height))));
    return .{ .first = first, .last = last, .offset = n(first) * height - scroll.* };
}

fn paintTree(c: *C, r: Rect, s: *State, sink: Sink) !void {
    const p = c.palette;
    const inset = r.inset(.all(6));
    const filter_rect = rect(inset.x, inset.y, inset.w, 29);
    const result = try w.textInput(c, ids.filter, filter_rect, &s.filter, .{ .placeholder = tr(s.ui_language, "Filter files", "筛选文件") });
    if (result.changed) s.tree_scroll = 0;
    const list = rect(r.x, filter_rect.bottom() + 5, r.w, r.bottom() - filter_rect.bottom() - 5);
    if (list.isEmpty()) return;
    const scope = try Scope.begin(c, list, ids.tree);
    defer scope.end(c);
    try c.region(ids.tree, list, false, .default);
    var nodes: std.ArrayList(usize) = .empty;
    for (s.nodes, 0..) |node, idx| if (s.visible(node.Path)) {
        try nodes.append(c.temp(), idx);
    };
    if (nodes.items.len == 0) {
        try c.label(list, if (s.filter.text().len == 0) tr(s.ui_language, "No files", "暂无文件") else tr(s.ui_language, "No matching files", "没有匹配的文件"), 12, p.text_subtle, true);
        return;
    }
    const range = visibleRows(c, list, ids.tree, nodes.items.len, 29, &s.tree_scroll);
    for (nodes.items[range.first..range.last], 0..) |index, i| {
        const node = s.nodes[index];
        const item = rect(list.x + 4, list.y + range.offset + n(i) * 29, list.w - 8, 28);
        const hit = try c.control(std.hash.Wyhash.hash(ids.tree, node.Path), item, true);
        const selected = std.mem.eql(u8, node.Path, s.path);
        if (selected or hit.hovered) try c.box(item, 6, if (selected) p.sidebar_row_selected else p.sidebar_row_hover);
        if (hit.clicked) {
            if (node.Directory) try s.toggleFolder(node.Path) else sink.emit(.{ .open_file = node.Path });
            c.requestFrame();
        }
        const depth = std.mem.countScalar(u8, node.Path, '/') + std.mem.countScalar(u8, node.Path, '\\');
        const x = item.x + @min(item.w * 0.5, 3 + 12 * n(depth));
        const opened = !s.collapsed.contains(node.Path);
        if (node.Directory) try c.icon(if (opened) .chevron_down else .chevron_right, rect(x, item.y + 8, 12, 12), p.icon_muted);
        const mark = rect(x + 14, item.y + 6, 16, 16);
        if (node.Directory) try c.icons.drawFileIcon(c.scene, .file_folder, mark, p.dark, c.scale) else try c.fileIcon(node.Path, mark);
        try c.label(rect(x + 35, item.y, item.right() - x - 38, item.h), if (node.Name.len > 0) node.Name else basename(node.Path), 12, p.text, false);
    }
}

pub fn syntaxInk(p: ui.theme.Palette, kind: rich.syntax.TokenKind) Color {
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

// Keep byte indices from the original text while expanding tab stops in pixels.
fn shape(c: *C, bytes: []const u8) !ui.text.Layout {
    const spec: ui.text.FontSpec = .{ .mono = true, .px = 13 * c.scale };
    var l = try c.text.layoutLines(c.temp(), bytes, spec, 0, .none, false);
    errdefer l.deinit();
    if (std.mem.findScalar(u8, bytes, '\t') != null) {
        const step = 4 * (try c.text.glyph(' ', spec)).advance;
        var x: f32 = 0;
        for (l.cells.items) |*cell| {
            cell.x = x;
            if (cell.cp == '\t' and step > 0) {
                cell.g.advance = step - @mod(x, step);
                cell.g.rect[2] = 0;
            }
            x += cell.g.advance;
        }
        l.lines.items[0].width = x;
        l.metrics.width = x;
    }
    return l;
}

fn coloredLine(c: *C, l: ui.text.Layout, x: f32, top: f32, tokens: []const rich.syntax.Token, clip: Rect) !void {
    var token: usize = 0;
    for (l.cells.items) |cell| {
        if (cell.x + x > clip.right() * c.scale) break;
        if (cell.x + x + cell.g.advance < clip.x * c.scale) continue;
        // Shaped RTL runs visit byte offsets in descending order.
        while (token > 0 and cell.start < tokens[token - 1].start + tokens[token - 1].len) token -= 1;
        while (token < tokens.len and cell.start >= tokens[token].start + tokens[token].len) token += 1;
        const glyph = cell.g;
        const q = glyph.rect;
        if (q[2] == 0 or q[3] == 0) continue;
        const ink = if (token < tokens.len) syntaxInk(c.palette, tokens[token].kind) else c.palette.text;
        try c.scene.glyph(.{ @round(x + cell.x + glyph.bearing[0]), @round(top + l.metrics.ascent - glyph.bearing[1]), n(q[2]) * glyph.scale, n(q[3]) * glyph.scale }, .{ n(q[0]), n(q[1]), n(q[0] + q[2]), n(q[1] + q[3]) }, ink, glyph.is_color);
    }
}

fn requestSave(s: *State, sink: Sink) void {
    if (s.dirty()) sink.emit(.{ .save_file = .{ .path = s.path, .text = s.editor.text(), .digest = s.digest } });
}
fn clipboard(c: *C, e: *Editor, k: w.Key) !bool {
    if (k == .v) {
        const bytes = if (c.clipboard) |cb| try cb.read(cb.context, c.a) else if (c.window) |win| try win.clipboardRead(c.a) else return false;
        defer c.a.free(bytes);
        try e.paste(bytes);
        return true;
    }
    if (!e.hasSelection()) return false;
    if (c.clipboard) |cb| try cb.write(cb.context, e.selectedText()) else if (c.window) |win| try win.clipboardWrite(e.selectedText()) else return false;
    if (k == .x) try e.deleteForward();
    return k == .x;
}
fn editKey(c: *C, s: *State, code: w.Key, mods: w.Mods, sink: Sink) !bool {
    const e = &s.editor;
    if (e.composition() != null) {
        if (code == .escape) e.imeCancel();
        return false;
    }
    if (mods.ctrl) switch (code) {
        .a => e.selectAll(),
        .v, .c, .x => return clipboard(c, e, code),
        .z, .y => {
            const changed = if (mods.shift or code == .y) try e.redo() else try e.undo();
            if (changed) s.states.clearRetainingCapacity();
            return changed;
        },
        @fromBackingInt('S') => requestSave(s, sink),
        else => {},
    };
    switch (code) {
        .left => if (mods.ctrl) e.moveWordLeft(mods.shift) else e.moveLeft(mods.shift),
        .right => if (mods.ctrl) e.moveWordRight(mods.shift) else e.moveRight(mods.shift),
        .up => e.moveUp(mods.shift),
        .down => e.moveDown(mods.shift),
        .home => if (mods.ctrl) e.moveDocStart(mods.shift) else e.moveLineStart(mods.shift),
        .end => if (mods.ctrl) e.moveDocEnd(mods.shift) else e.moveLineEnd(mods.shift),
        .enter => try e.insertNewline(),
        .delete => try e.deleteForward(),
        .backspace => if (mods.ctrl) try e.deleteWordBack() else try e.backspace(),
        else => {},
    }
    return code == .enter or code == .delete or code == .backspace;
}
fn placeCaret(c: *C, s: *State, r: Rect, p: core.geometry.Vec2, extend: bool) !void {
    const e = &s.editor;
    const target: usize = @intFromFloat(std.math.clamp(@floor((p.y - r.y + e.scroll_y) / row_h), 0, n(e.lineCount() - 1)));
    var l = try shape(c, s.line(target));
    defer l.deinit();
    const offset = e.lineStart(target) + l.caretIndexForX(0, (p.x - r.x - gutter + s.horizontal) * c.scale);
    e.click(offset, 1, extend);
}
fn editorInput(c: *C, r: Rect, s: *State, sink: Sink) !void {
    const e = &s.editor;
    e.setTime(@intFromFloat(@max(0, c.now) * 1000));
    var follow = false;
    for (c.events.items) |event| if (event.target == ids.editor) {
        const affected = e.offsetToLine(e.selectionRange().start);
        var changed = false;
        switch (event.input) {
            .down => |point| try placeCaret(c, s, r, point, false),
            .move => |point| if (event.dragging) try placeCaret(c, s, r, point, true),
            .key => |key| {
                changed = try editKey(c, s, key.code, key.mods, sink);
                follow = true;
            },
            .text => |bytes| if (e.composition() == null) {
                try e.insertText(bytes);
                changed = true;
            },
            .preedit => |v| try e.imeUpdate(v.bytes, v.caret),
            .commit => |bytes| {
                try e.imeCommit(bytes);
                changed = true;
            },
            .cancel_ime, .blur => e.imeCancel(),
            else => {},
        }
        if (changed) {
            const from = @min(affected, e.offsetToLine(e.caret));
            s.states.shrinkRetainingCapacity(@min(s.states.items.len, from));
            follow = true;
        }
    };
    if (c.layout.focused != ids.editor) e.imeCancel();
    if (follow) {
        const i = e.offsetToLine(e.caret);
        const y = n(i) * row_h;
        e.scroll_y = std.math.clamp(e.scroll_y, @max(0, y + row_h - r.h), @max(y, y + row_h - r.h));
        var l = try shape(c, s.line(i));
        defer l.deinit();
        const x = l.xForCaretIndex(0, e.caret - e.lineStart(i)) / c.scale;
        s.horizontal = std.math.clamp(s.horizontal, @max(0, x - @max(0, r.w - gutter - 3)), x);
    }
}

fn codePane(c: *C, r: Rect, s: *State, sink: Sink) !void {
    if (r.isEmpty()) return;
    const p = c.palette;
    const scope = try Scope.begin(c, r, ids.editor);
    defer scope.end(c);
    try c.region(ids.editor, r, true, .text);
    try editorInput(c, r, s, sink);
    try c.box(r, 0, p.code_bg);
    const code = rect(r.x + gutter, r.y, r.w - gutter, r.h);
    try c.box(rect(code.x - 6, r.y, 1, r.h), 0, p.code_border);
    const e = &s.editor;
    const rows = visibleRows(c, r, ids.editor, e.lineCount(), row_h, &e.scroll_y);
    const x = (code.x - s.horizontal) * c.scale;
    var carry = try s.checkpoint(rows.first);
    for (rows.first..rows.last) |i| {
        const y = r.y + rows.offset + n(i - rows.first) * row_h;
        var number: [24]u8 = undefined;
        try c.label(rect(r.x, y, gutter - 8, row_h), try std.fmt.bufPrint(&number, "{d}", .{i + 1}), 11, p.text_subtle, true);
        if (code.isEmpty()) continue;
        const bytes = s.line(i);
        const tokens = try rich.syntax.tokenizeLine(c.temp(), s.language, bytes, &carry);
        if (i == s.states.items.len) try s.states.append(s.allocator, carry);
        var l = try shape(c, bytes);
        defer l.deinit();
        const top = (y + row_h / 2) * c.scale - l.line_height / 2;
        const code_scope = try Scope.begin(c, code, ids.editor);
        defer code_scope.end(c);
        const start = e.lineStart(i);
        const range = e.selectionRange();
        if (range.end > start and range.start <= e.lineEnd(i) and e.hasSelection()) {
            const left = l.xForCaretIndex(0, range.start -| start);
            const right = l.xForCaretIndex(0, range.end -| start);
            try c.scene.box(.{ x + left, y * c.scale, @max(c.scale, right - left), row_h * c.scale }, 0, ui.theme.withAlpha(p.accent_fill, 0.42));
        }
        try coloredLine(c, l, x, top, tokens, code);
        if (c.layout.focused == ids.editor and i == e.offsetToLine(e.caret)) {
            var cx = x + l.xForCaretIndex(0, e.caret - start);
            if (e.composition()) |pre| {
                var composed = try shape(c, pre.preedit);
                defer composed.deinit();
                cx = x + l.xForCaretIndex(0, pre.range.start -| start);
                try c.scene.box(.{ cx, y * c.scale, composed.metrics.width, row_h * c.scale }, 0, p.panel_opaque);
                try composed.emitGlyphs(c.scene, cx, top, p.text);
                try c.scene.box(.{ cx, (y + row_h - 2) * c.scale, composed.metrics.width, c.scale }, 0, p.accent);
                cx += composed.xForCaretIndex(0, pre.caret_utf8_offset);
            }
            const caret = ui.scene.Rect{ cx, top, @max(1, c.scale), l.line_height };
            try c.scene.box(caret, 0, p.accent);
            c.caret_screen_rect = caret;
        }
    }
}

pub fn paintFiles(c: *C, r: Rect, s: *State, sink: Sink) !void {
    if (r.isEmpty()) return;
    const p = c.palette;
    const left = rect(r.x, r.y, railWidth(r), r.h);
    const right = rect(left.right() + 1, r.y, r.w - left.w - 1, r.h);
    try c.box(left, 0, p.sidebar);
    try paintTree(c, left, s, sink);
    try c.box(rect(left.right(), r.y, 1, r.h), 0, p.border);
    if (s.path.len == 0) {
        try c.label(right, tr(s.ui_language, "Select a file", "选择一个文件"), 14, p.text_subtle, true);
        return;
    }
    const body = rect(right.x, right.y + 40, right.w, right.h - 40);
    if (s.binary) try c.label(body, tr(s.ui_language, "Binary file", "二进制文件"), 14, p.text_subtle, true) else try codePane(c, body, s, sink);
    try c.fileIcon(s.path, rect(right.x + 10, right.y + 12, 16, 16));
    const title = rect(right.x + 32, right.y, right.w - 112, 40);
    try c.label(title, s.path, 13, p.text, false);
    if (s.dirty()) try c.box(rect(title.right() + 2, right.y + 17, 6, 6), 3, p.warning);
    if (!s.binary) {
        const save = try w.button(c, ids.save, rect(right.right() - 61, right.y + 6, 54, 28), .{ .variant = .primary, .label = tr(s.ui_language, "Save", "保存"), .disabled = !s.dirty() });
        if (save.clicked) requestSave(s, sink);
    }
}

fn filePath(file: rich.diff.File) []const u8 {
    return if (file.kind == .deleted or file.new_path.len == 0) file.old_path else file.new_path;
}
pub fn wordInk(p: ui.theme.Palette, kind: rich.diff.RowKind) Color {
    return ui.theme.withAlpha(if (kind == .add) p.diff_add else p.diff_del, if (p.dark) 0.30 else 0.24);
}
fn diffLine(c: *C, r: Rect, row: rich.diff.UnifiedRow, syntax: DiffView.RowSyntax, mode: enum { unified, before, after }) !void {
    if (r.isEmpty()) return;
    const p = c.palette;
    const change = row.kind == .add or row.kind == .del;
    const ink = if (row.kind == .add) p.diff_add else p.diff_del;
    const scope = try Scope.begin(c, r, c.layer.wheel);
    defer scope.end(c);
    const number_width: f32 = if (mode == .unified) 76 else 39;
    if (change) {
        try c.box(r, 0, ui.theme.withAlpha(ink, if (p.dark) 0.14 else 0.11));
        try c.box(rect(r.x, r.y, number_width - 2, r.h), 0, ui.theme.withAlpha(ink, 0.18));
        try c.box(rect(r.x, r.y, 2, r.h), 0, ui.theme.withAlpha(ink, 0.72));
    }
    if (row.kind == .hunk) {
        try c.box(r, 0, ui.theme.withAlpha(p.info, if (p.dark) 0.12 else 0.08));
        try c.labelStyled(r.inset(.symmetric(7, 0)), row.text, .{ .px = 12, .mono = true, .color = ui.theme.mix(p.text_muted, p.info, 0.5) });
        return;
    }
    var numbers: [64]u8 = undefined;
    var old: [24]u8 = undefined;
    var new: [24]u8 = undefined;
    const old_num = if (row.old_line) |v| try std.fmt.bufPrint(&old, "{d}", .{v}) else "";
    const new_num = if (row.new_line) |v| try std.fmt.bufPrint(&new, "{d}", .{v}) else "";
    const caption = switch (mode) {
        .unified => try std.fmt.bufPrint(&numbers, "{s:>4} {s:>4}", .{ old_num, new_num }),
        .before => old_num,
        .after => new_num,
    };
    try c.label(rect(r.x, r.y, number_width - 12, r.h), caption, 11, if (change) ink else p.text_subtle, true);
    if (change) try c.label(rect(r.x + number_width - 13, r.y, 12, r.h), if (row.kind == .add) "+" else "−", 12, ink, true);
    const x = (r.x + number_width) * c.scale;
    var l = try shape(c, row.text);
    defer l.deinit();
    // parseUnifiedDiff paired the two sides and ran intraLineDiff; offsets
    // address original UTF-8 bytes even when glyphs occupy multiple columns.
    for (row.changes) |span| {
        const fragments = try l.selectionRects(c.temp(), span.start, span.start + span.len);
        for (fragments) |part| try c.scene.box(.{ x + part[0], (r.y + 2) * c.scale, part[2], (r.h - 4) * c.scale }, 2 * c.scale, wordInk(p, row.kind));
    }
    const tokens = if (mode == .before or row.kind == .del) syntax.before else syntax.after;
    try coloredLine(c, l, x, (r.y + r.h / 2) * c.scale - l.line_height / 2, tokens, r);
}

pub fn paintDiff(c: *C, r: Rect, view: *DiffView, file_index: usize, split: bool, id: u64, lang: ws.Language) !void {
    if (r.isEmpty()) return;
    const scope = try Scope.begin(c, r, id);
    defer scope.end(c);
    try c.region(id, r, false, .default);
    try c.box(r, 0, c.palette.code_bg);
    const patch = view.patch orelse return;
    if (file_index >= patch.files.len) return;
    const file = patch.files[file_index];
    if (file.binary or file.unified.len == 0) {
        try c.label(r, if (file.binary) tr(lang, "Binary file changed", "二进制文件已更改") else tr(lang, "No text changes", "没有文本更改"), 13, c.palette.text_subtle, true);
        return;
    }
    const span = if (split) file.split else file.unified;
    const rows = visibleRows(c, r, id, span.len, row_h, &view.scroll);
    for (rows.first..rows.last) |i| {
        const row = rect(r.x, r.y + rows.offset + n(i - rows.first) * row_h, r.w, row_h);
        const idx = i + span.start;
        if (!split) {
            try diffLine(c, row, patch.unified_rows[idx], view.syntax[idx], .unified);
        } else {
            const sides = patch.split_rows[idx];
            const half = @floor(r.w * 0.5);
            if (sides.left) |left| try diffLine(c, rect(r.x, row.y, half, row.h), patch.unified_rows[left], view.syntax[left], .before);
            if (sides.right) |right| try diffLine(c, rect(r.x + half + 1, row.y, r.w - half - 1, row.h), patch.unified_rows[right], view.syntax[right], .after);
        }
    }
    if (split) try c.box(rect(r.x + @floor(r.w * 0.5), r.y, 1, r.h), 0, c.palette.border_strong);
}

fn drawCount(c: *C, x: f32, y: f32, text: []const u8, ink: Color) !f32 {
    var layout = try c.text.layoutLines(c.temp(), text, .{ .px = 11 * c.scale, .tnum = true }, 0, .none, false);
    defer layout.deinit();
    try layout.emitGlyphs(c.scene, x * c.scale, (y + 8.5) * c.scale - layout.line_height / 2, ink);
    return layout.metrics.width / c.scale + 4;
}

fn changedFiles(c: *C, r: Rect, s: *State, files: []const rich.diff.File) !void {
    const p = c.palette;
    const scope = try Scope.begin(c, r, ids.changes);
    defer scope.end(c);
    try c.region(ids.changes, r, false, .default);
    const rows = visibleRows(c, r, ids.changes, files.len, 43, &s.changes_scroll);
    for (rows.first..rows.last) |i| {
        const file = files[i];
        const path = filePath(file);
        const bounds = rect(r.x + 4, r.y + rows.offset + n(i - rows.first) * 43, r.w - 8, 42);
        const hit = try c.control(std.hash.Wyhash.hash(ids.changes, path), bounds, true);
        if (hit.clicked and i != s.selected_change) {
            s.selected_change = i;
            s.diff.scroll = 0;
            c.requestFrame();
        }
        if (i == s.selected_change) try ui.glass.paintLiquidActivePill(c, bounds, 8, 1) else if (hit.hovered) try c.box(bounds, 8, p.sidebar_row_hover);
        const badge = rect(bounds.x + 4, bounds.y + 11, 19, 19);
        const status = switch (file.kind) {
            .modified => "M",
            .added => "A",
            .deleted => "D",
            .renamed => "R",
            .copied => "C",
        };
        try w.badge(c, badge, status, switch (file.kind) {
            .modified => .warning,
            .added => .success,
            .deleted => .danger,
            else => .info,
        });
        try c.fileIcon(path, rect(bounds.x + 28, bounds.y + 12, 16, 16));
        const name = basename(path);
        try c.label(rect(bounds.x + 50, bounds.y, bounds.w - 54, 22), name, 13, p.text, false);
        const delta = s.diff.counts[i];
        var count: [64]u8 = undefined;
        const added = try std.fmt.bufPrint(&count, "+{d}", .{delta.added});
        const x = bounds.x + 50;
        if (file.binary) {
            try c.label(rect(x, bounds.y + 21, bounds.w - 54, 17), tr(s.ui_language, "Binary", "二进制"), 11, p.text_subtle, false);
        } else {
            const count_w = try drawCount(c, x, bounds.y + 21, added, p.diff_add);
            const deleted = try std.fmt.bufPrint(&count, "−{d}", .{delta.removed});
            const del_w = try drawCount(c, x + count_w, bounds.y + 21, deleted, p.diff_del);
            const dir_end = path.len - name.len;
            if (dir_end > 1) try c.label(rect(x + count_w + del_w + 2, bounds.y + 21, bounds.right() - x - count_w - del_w - 6, 17), path[0 .. dir_end - 1], 11, p.text_subtle, false);
        }
    }
}

pub fn paintChanges(c: *C, r: Rect, s: *State, sink: Sink) !void {
    if (r.isEmpty()) return;
    const patch = s.diff.patch;
    if (patch == null or patch.?.files.len == 0) {
        try c.label(r, tr(s.ui_language, "Working tree clean", "工作区干净"), 14, c.palette.text_subtle, true);
        return;
    }
    const files = patch.?.files;
    s.selected_change = @min(s.selected_change, files.len - 1);
    const rail = rect(r.x, r.y, railWidth(r), r.h);
    const main = rect(rail.right() + 1, r.y, r.w - rail.w - 1, r.h);
    try c.box(rail, 0, c.palette.sidebar);
    try c.box(rect(rail.right(), r.y, 1, r.h), 0, c.palette.border);
    const header = try std.fmt.allocPrint(c.temp(), "{s} ({d})", .{ tr(s.ui_language, "Changed files", "已更改文件"), files.len });
    try c.labelWeight(rect(rail.x + 12, rail.y, rail.w - 16, 40), header, 13, .semibold, c.palette.text, false);
    try changedFiles(c, rect(rail.x, rail.y + 40, rail.w, rail.h - 40), s, files);
    const selector_w = @min(main.w, if (s.ui_language == .zh_CN) @as(f32, 162) else 142);
    const path = filePath(files[s.selected_change]);
    const title = rect(main.x + 9, main.y, main.w - selector_w - 20, 40);
    if (title.w >= 20) {
        try c.fileIcon(path, rect(title.x, title.y + 12, 16, 16));
        try c.label(title.inset(.{ .left = 22 }), path, 13, c.palette.text, false);
    }
    const selector = try w.segmentedControl(c, ids.layout, rect(main.right() - selector_w - 4, main.y + 6, selector_w, 28), &.{ tr(s.ui_language, "Unified", "统一视图"), tr(s.ui_language, "Split", "分栏视图") }, @intFromBool(s.split));
    if (selector.changed) {
        s.split = selector.index == 1;
        s.diff.scroll = 0;
        sink.emit(.{ .toggle_diff_split = s.split });
    }
    try paintDiff(c, rect(main.x, main.y + 40, main.w, main.h - 40), &s.diff, s.selected_change, s.split, ids.diff, s.ui_language);
}
