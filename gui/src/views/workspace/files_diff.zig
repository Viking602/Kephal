//! Workspace file and patch panes. The host supplies tree nodes and responds
//! to open/save intents. Loaded documents and patches are owned by State.
const std = @import("std");
const ui = @import("ui");
const core = @import("core");
const rich = @import("rich");
const protocol = @import("app").protocol;
const ws = @import("mod.zig");
const md_preview = @import("markdown_preview.zig");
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
    pub const md_toggle = tree + 7;
    pub const reveal = tree + 8;
    pub const open_external = tree + 9;
    pub const breadcrumb = tree + 10;
    pub const md_scroll = tree + 11;
    pub const unsaved_save = tree + 12;
    pub const unsaved_discard = tree + 13;
    pub const unsaved_cancel = tree + 14;
    pub const image_open_ext = tree + 15;
    pub const image_reveal = tree + 16;
    pub const files_back = tree + 17;
    pub const changes_back = tree + 18;
};

pub fn isMarkdownPath(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    return std.ascii.eqlIgnoreCase(ext, ".md") or std.ascii.eqlIgnoreCase(ext, ".markdown") or std.ascii.eqlIgnoreCase(ext, ".mdx");
}

pub fn isImagePath(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    inline for (.{ ".png", ".jpg", ".jpeg", ".webp", ".gif", ".bmp", ".ico", ".svg" }) |cand| {
        if (std.ascii.eqlIgnoreCase(ext, cand)) return true;
    }
    return false;
}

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

const Navigation = struct {
    detail: ?bool = null,
    start: f64 = 0,
    duration: f64 = 0,

    bounds: Rect = .{},
    fn sample(nav: *Navigation, c: *C, r: Rect, detail: bool) f32 {
        if (nav.bounds.w != r.w or nav.bounds.h != r.h) {
            nav.detail = null;
            nav.duration = 0;
        }
        nav.bounds = r;
        if (nav.detail != detail) {
            nav.duration = if (nav.detail == null) 0 else if (c.focus_visible) 0.200 else 0.280;
            nav.detail = detail;
            nav.start = c.now;
        }
        if (c.paused() or c.instant_transition) nav.duration = 0;
        if (nav.duration == 0) return 1;
        const t = std.math.clamp((c.now - nav.start) / nav.duration, 0, 1);
        if (t >= 1) return 1;
        c.animate();
        return @floatCast(core.motion.Easing.sample(.softEase, t));
    }
};

pub const State = struct {
    allocator: Allocator,
    /// Borrowed paths in tree order. Children refer to folders by path.
    nodes: []const protocol.FileNode = &.{},
    /// Lazy changed-file list from `changes` RPC; diffs are loaded on demand per selection.
    changes: []const protocol.Change = &.{},
    collapsed: std.StringHashMapUnmanaged(void) = .empty,
    loaded_dirs: std.StringHashMapUnmanaged(void) = .empty,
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
    file_list_visible: bool = false,
    change_detail: ?bool = null,
    changes_scroll: f32 = 0,
    refreshing: bool = false,
    refresh_changes: ?*const fn (?*anyopaque) void = null,
    diagrams: md_preview.DiagramPainter = .{},
    images: md_preview.ImageResolver = .{},
    files_nav: Navigation = .{},
    changes_nav: Navigation = .{},
    split: bool = false,
    markdown_preview: bool = false,
    md_cache: md_preview.Cache,
    md_scroll: f32 = 0,
    md_content_h: f32 = 0,
    md_content_w: f32 = 0,
    pending_open_path: ?[]u8 = null,
    /// Optional raw encoded image bytes supplied by host for image preview.
    image_bytes: []const u8 = "",
    image_owned: []u8 = &.{},
    image_tex_handle: u64 = 0,
    image_tex_w: u32 = 0,
    image_tex_h: u32 = 0,
    image_hash: u64 = 0,
    renderer: ?*ui.vk_renderer.Renderer = null,

    pub fn init(a: Allocator) !State {
        var filter = try Editor.init(a, .{ .multiline = false });
        errdefer filter.deinit();
        return .{ .allocator = a, .filter = filter, .editor = try Editor.init(a, .{}), .diff = .init(a), .md_cache = .init(a) };
    }
    fn dropImageTexture(self: *State) void {
        if (self.renderer) |r| if (self.image_tex_handle != 0) r.resources.drop(self.image_tex_handle) catch {};
        self.image_tex_handle = 0;
        self.image_tex_w = 0;
        self.image_tex_h = 0;
        self.image_hash = 0;
    }
    pub fn clearPendingOpen(self: *State) void {
        if (self.pending_open_path) |p| self.allocator.free(p);
        self.pending_open_path = null;
    }
    pub fn setPendingOpen(self: *State, path: []const u8) !void {
        const copy = try self.allocator.dupe(u8, path);
        self.clearPendingOpen();
        self.pending_open_path = copy;
    }
    pub fn deinit(self: *State) void {
        const a = self.allocator;
        self.dropImageTexture();
        self.clearPendingOpen();
        self.md_cache.deinit();
        if (self.image_owned.len > 0) a.free(self.image_owned);
        var keys = self.collapsed.keyIterator();
        while (keys.next()) |key| a.free(key.*);
        self.collapsed.deinit(a);
        var lkeys = self.loaded_dirs.keyIterator();
        while (lkeys.next()) |key| a.free(key.*);
        self.loaded_dirs.deinit(a);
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
        errdefer a.free(baseline);
        const owned_img: []u8 = if (file.Binary and isImagePath(file.Path) and file.Text.len > 0) try a.dupe(u8, file.Text) else &.{};
        errdefer if (owned_img.len > 0) a.free(owned_img);
        self.editor.deinit();
        self.dropImageTexture();
        self.clearPendingOpen();
        if (self.image_owned.len > 0) a.free(self.image_owned);
        a.free(self.path);
        a.free(self.digest);
        a.free(self.baseline);
        self.path = name;
        self.file_list_visible = false;
        self.digest = digest;
        self.baseline = baseline;
        self.editor = editor;
        self.binary = file.Binary;
        self.image_owned = owned_img;
        self.image_bytes = "";
        self.language = rich.syntax.normalizeLanguage(name);
        self.markdown_preview = !file.Binary and isMarkdownPath(name);
        self.md_scroll = 0;
        self.md_content_h = 0;
        self.md_content_w = 0;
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
    fn hasLoadedChildren(self: *const State, dir: []const u8) bool {
        for (self.nodes) |node| {
            if (node.Path.len > dir.len and std.mem.startsWith(u8, node.Path, dir) and (node.Path[dir.len] == '/' or node.Path[dir.len] == '\\')) {
                return true;
            }
        }
        return false;
    }
    fn toggleFolder(self: *State, path: []const u8) !bool {
        if (self.collapsed.fetchRemove(path)) |old| {
            self.allocator.free(old.key);
            return true; // now expanded
        } else {
            const key = try self.allocator.dupe(u8, path);
            errdefer self.allocator.free(key);
            try self.collapsed.put(self.allocator, key, {});
            return false; // now collapsed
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
    if (height <= 0 or !std.math.isFinite(height)) return .{ .first = 0, .last = 0, .offset = 0 };
    for (c.events.items) |event| if (event.target == id and event.input == .scroll) {
        scroll.* += event.input.scroll.dy;
    };
    scroll.* = std.math.clamp(scroll.*, 0, @max(0, n(count) * height - @max(0, r.h)));
    const first: usize = @min(count, @as(usize, @intFromFloat(@max(0, @floor(scroll.* / height)))));
    const last: usize = @min(count, @as(usize, @intFromFloat(@max(0, @ceil((scroll.* + @max(0, r.h)) / height)))));
    return .{ .first = first, .last = last, .offset = n(first) * height - scroll.* };
}

fn paintTree(c: *C, r: Rect, s: *State, sink: Sink) !void {
    const p = c.palette;
    const inset = r.inset(.all(6));
    const filter_rect = rect(inset.x, inset.y, inset.w, 28);
    const has_q = s.filter.text().len > 0;
    const result = try w.textInput(c, ids.filter, filter_rect, &s.filter, .{
        .placeholder = tr(s.ui_language, "Filter files…", "筛选文件…"),
        .font = .{ .px = 12.5 },
        .leading_inset = 20,
        .trailing_inset = if (has_q) 22 else 0,
    });
    try c.icon(.search, rect(filter_rect.x + 9, filter_rect.y + 7.5, 13, 13), p.icon_muted);
    if (has_q) {
        const clr = rect(filter_rect.right() - 23, filter_rect.y + 5, 18, 18);
        const ch = try c.control(ids.filter + 101, clr, true);
        if (ch.hovered) try c.box(clr, 9, ui.glass.glassHoverBg(p));
        try c.icon(.x, clr.inset(.all(4)), if (ch.hovered) p.text else p.text_muted);
        if (ch.clicked) {
            try s.filter.setText("");
            s.tree_scroll = 0;
            c.requestFrame();
        }
    }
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
    const row_pitch: f32 = 30;
    const range = visibleRows(c, list, ids.tree, nodes.items.len, row_pitch, &s.tree_scroll);
    const tree_first = c.scene.items.items.len;
    for (nodes.items[range.first..range.last], 0..) |index, i| {
        const node = s.nodes[index];
        const item = rect(list.x + 4, list.y + range.offset + n(i) * row_pitch, list.w - 8, row_pitch - 1);
        const row_id = std.hash.Wyhash.hash(ids.tree, node.Path);
        const cp_id = w.childId(row_id, 77);
        const hit = try c.control(row_id, item, true);
        const selected = std.mem.eql(u8, node.Path, s.path);
        const row_hot = hit.hovered or c.hovered == cp_id;
        if (!selected and row_hot) try c.box(item, 7, ui.glass.glassHoverBg(p));
        if (hit.clicked) {
            if (node.Directory) {
                if (!s.hasLoadedChildren(node.Path) and !s.loaded_dirs.contains(node.Path)) {
                    if (s.collapsed.fetchRemove(node.Path)) |old| s.allocator.free(old.key);
                    const kdup = try s.allocator.dupe(u8, node.Path);
                    errdefer s.allocator.free(kdup);
                    try s.loaded_dirs.put(s.allocator, kdup, {});
                    sink.emit(.{ .open_dir = node.Path });
                } else {
                    _ = try s.toggleFolder(node.Path);
                }
            } else {
                if (selected) {
                    s.file_list_visible = false;
                } else if (s.dirty() and !selected) {
                    s.file_list_visible = false;
                    try s.setPendingOpen(node.Path);
                } else {
                    s.clearPendingOpen();
                    sink.emit(.{ .open_file = node.Path });
                }
            }
            c.requestFrame();
        }
        const depth = std.mem.countScalar(u8, node.Path, '/') + std.mem.countScalar(u8, node.Path, '\\');
        const x = item.x + @min(item.w * 0.5, 4 + 12 * n(depth));
        const opened = !s.collapsed.contains(node.Path) and (s.hasLoadedChildren(node.Path) or s.loaded_dirs.contains(node.Path));
        if (node.Directory) try c.icon(if (opened) .chevron_down else .chevron_right, rect(x, item.y + 8.5, 12, 12), p.icon_muted);
        const mark = rect(x + 14, item.y + 7, 15, 15);
        if (node.Directory) {
            try c.icons.drawFileIcon(c.scene, if (opened) .file_folder_open else .file_folder, mark, &c.palette, c.scale);
        } else try c.fileIcon(node.Path, mark);
        const trail_w: f32 = if (row_hot) 26 else 4;
        try c.labelStyled(rect(x + 34, item.y, @max(0, item.right() - x - 34 - trail_w), item.h), if (node.Name.len > 0) node.Name else basename(node.Path), .{ .px = 12.5, .weight = if (node.Directory) w.numericWeight(520) else w.numericWeight(440), .color = p.text, .ellipsis = true });
        if (row_hot) {
            const cpr = rect(item.right() - 24, item.y + 3.5, 22, 22);
            const cph = try w.iconButton(c, cp_id, cpr, .copy, .{ .tooltip = tr(s.ui_language, "Copy path", "复制路径") });
            if (cph.clicked) {
                if (c.clipboard) |cb| cb.write(cb.context, node.Path) catch {} else if (c.window) |win| win.clipboardWrite(node.Path) catch {};
            }
        }
    }
    if (s.path.len > 0) {
        for (nodes.items, 0..) |node_idx, row_i| {
            if (std.mem.eql(u8, s.nodes[node_idx].Path, s.path)) {
                var pill = try c.elasticPillFor(w.childId(ids.tree, 901), std.hash.Wyhash.hash(ids.tree, s.path), rect(4, n(row_i) * row_pitch, list.w - 8, row_pitch - 1), false, 0.06, c.focus_visible);
                pill.x += list.x;
                pill.y += list.y - s.tree_scroll;
                if (!pill.intersect(list).isEmpty()) {
                    const before_pill = c.scene.items.items.len;
                    try ui.glass.paintLiquidActivePill(c, pill, 7, 1);
                    const slice = c.scene.items.items[tree_first..];
                    std.mem.rotate(@TypeOf(slice[0]), slice, before_pill - tree_first);
                }
                break;
            }
        }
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
        const bytes = (if (c.clipboard) |cb| cb.read(cb.context, c.a) else if (c.window) |win| win.clipboardRead(c.a) else return false) catch return false;
        defer c.a.free(bytes);
        if (bytes.len == 0) return false;
        try e.paste(bytes);
        return true;
    }
    if (!e.hasSelection()) return false;
    (if (c.clipboard) |cb| cb.write(cb.context, e.selectedText()) else if (c.window) |win| win.clipboardWrite(e.selectedText()) else return false) catch return false;
    if (k == .x) try e.deleteForward();
    return k == .x;
}
fn editKey(c: *C, s: *State, code: w.Key, mods: w.Mods, sink: Sink) !bool {
    const e = &s.editor;
    if (e.composition() != null) {
        if (code == .escape) e.imeCancel();
        return false;
    }
    if (mods.primary()) switch (code) {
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
    const is_mac = @import("builtin").os.tag == .macos;
    const word_mod = if (is_mac) mods.alt or mods.ctrl else mods.ctrl;
    switch (code) {
        .left => if (is_mac and mods.super) e.moveLineStart(mods.shift) else if (word_mod) e.moveWordLeft(mods.shift) else e.moveLeft(mods.shift),
        .right => if (is_mac and mods.super) e.moveLineEnd(mods.shift) else if (word_mod) e.moveWordRight(mods.shift) else e.moveRight(mods.shift),
        .up => e.moveUp(mods.shift),
        .down => e.moveDown(mods.shift),
        .home => if (mods.primary()) e.moveDocStart(mods.shift) else e.moveLineStart(mods.shift),
        .end => if (mods.primary()) e.moveDocEnd(mods.shift) else e.moveLineEnd(mods.shift),
        .enter => try e.insertNewline(),
        .delete => try e.deleteForward(),
        .backspace => if (word_mod) try e.deleteWordBack() else try e.backspace(),
        else => {},
    }
    return code == .enter or code == .delete or code == .backspace;
}
fn placeCaret(c: *C, s: *State, r: Rect, p: core.geometry.Vec2, clicks: usize, extend: bool) !void {
    const e = &s.editor;
    const target: usize = @intFromFloat(std.math.clamp(@floor((p.y - r.y + e.scroll_y) / row_h), 0, n(e.lineCount() - 1)));
    var l = try shape(c, s.line(target));
    defer l.deinit();
    const offset = e.lineStart(target) + l.caretIndexForX(0, (p.x - r.x - gutter + s.horizontal) * c.scale);
    e.click(offset, clicks, extend);
}
fn editorInput(c: *C, r: Rect, s: *State, sink: Sink) !bool {
    const e = &s.editor;
    e.setTime(@intFromFloat(@max(0, c.now) * 1000));
    const mem = try c.memory(ids.editor);
    var follow = false;
    var had_interaction = false;
    for (c.events.items) |event| if (event.target == ids.editor) {
        const affected = e.offsetToLine(e.selectionRange().start);
        var changed = false;
        switch (event.input) {
            .down => |point| {
                had_interaction = true;
                mem.ctx_menu_open = false;
                const now_ms: u64 = @as(u64, @intFromFloat(@max(0, c.now) * 1000)) + 1;
                const repeat = mem.last_click_ms != 0 and now_ms > mem.last_click_ms and (now_ms - mem.last_click_ms) < 400 and @abs(point.x - mem.last_click_x) <= 6 and @abs(point.y - mem.last_click_y) <= 6;
                mem.click_count = if (repeat) (mem.click_count % 3) + 1 else 1;
                mem.last_click_ms = now_ms;
                mem.last_click_x = point.x;
                mem.last_click_y = point.y;
                try placeCaret(c, s, r, point, mem.click_count, mem.click_count == 1 and c.shift_down);
            },
            .context => |point| {
                _ = c.layout.setFocus(ids.editor);
                mem.ctx_menu_open = true;
                mem.ctx_menu_x = point.x;
                mem.ctx_menu_y = point.y;
                mem.ctx_menu_opened_serial = c.serial;
                c.requestFrame();
            },
            .move => |point| if (event.dragging) {
                had_interaction = true;
                try placeCaret(c, s, r, point, 1, true);
            },
            .key => |key| {
                had_interaction = true;
                if (key.code == .context_menu or (key.code == .f10 and key.mods.shift and !key.mods.ctrl and !key.mods.alt and !key.mods.super)) {
                    mem.ctx_menu_open = true;
                    mem.ctx_menu_x = r.x + @min(r.w * 0.5, gutter + 40);
                    mem.ctx_menu_y = r.y + 32;
                    mem.ctx_menu_opened_serial = c.serial;
                    c.requestFrame();
                    continue;
                }
                if (key.code == .escape) mem.ctx_menu_open = false;
                changed = try editKey(c, s, key.code, key.mods, sink);
                follow = true;
            },
            .text => |bytes| if (e.composition() == null) {
                had_interaction = true;
                try e.insertText(bytes);
                changed = true;
            },
            .preedit => |v| {
                had_interaction = true;
                try e.imeUpdate(v.bytes, v.caret);
            },
            .commit => |bytes| {
                had_interaction = true;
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
    return had_interaction;
}

fn codePane(c: *C, r: Rect, s: *State, sink: Sink) !void {
    if (r.isEmpty()) return;
    const p = c.palette;
    const scope = try Scope.begin(c, r, ids.editor);
    defer scope.end(c);
    try c.region(ids.editor, r, true, .text);
    const had_interaction = try editorInput(c, r, s, sink);
    try c.box(r, 0, p.code_bg);
    const code = rect(r.x + gutter, r.y, r.w - gutter, r.h);
    try c.box(rect(code.x - 6, r.y, 1, r.h), 0, p.code_border);
    const e = &s.editor;
    const editor_focused = c.layout.focused == ids.editor;
    const show_caret = try c.caretBlink(ids.editor, editor_focused, e.caret, had_interaction, e.composition() != null);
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
            try c.scene.box(.{ x + left, y * c.scale, @max(c.scale, right - left), row_h * c.scale }, 0, p.selection_bg);
        }
        try coloredLine(c, l, x, top, tokens, code);
        if (editor_focused and i == e.offsetToLine(e.caret)) {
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
            const caret = ui.scene.Rect{ cx, top, @max(1, @round(1.5 * c.scale)), l.line_height };
            c.setImeCaret(ids.editor, caret, .{ .multiline = true });
            if (show_caret and (e.composition() != null or !e.hasSelection())) {
                try c.scene.box(caret, 0, p.accent);
            }
        }
    }
    const ed_mem = try c.memory(ids.editor);
    var ctx_open = ed_mem.ctx_menu_open;
    const ctx_x = ed_mem.ctx_menu_x;
    const ctx_y = ed_mem.ctx_menu_y;
    const opened_now = ed_mem.ctx_menu_opened_serial == c.serial;
    const menu_out = try w.paintEditContextMenu(c, w.childId(ids.editor, 0xCE71), rect(ctx_x, ctx_y, 1, 1), e, false, &ctx_open, opened_now);
    if (menu_out.changed) s.states.clearRetainingCapacity();
    (try c.memory(ids.editor)).ctx_menu_open = ctx_open;
}

fn paintMarkdownPane(c: *C, r: Rect, s: *State) !void {
    if (r.isEmpty()) return;
    const p = c.palette;
    try c.box(r, 0, p.canvas);
    const scope = try Scope.begin(c, r, ids.md_scroll);
    defer scope.end(c);
    try c.region(ids.md_scroll, r, false, .default);
    const area = r.inset(.{ .top = 20, .right = 24, .bottom = 36, .left = 24 });
    const doc = try s.md_cache.ensureForTheme(s.editor.text(), p.dark);
    if (doc.blocks.len == 0) {
        s.md_scroll = 0;
        s.md_content_h = 0;
        s.md_content_w = area.w;
        try c.label(rect(area.x, area.y, area.w, 20), tr(s.ui_language, "Empty document", "空文档"), 12.5, p.text_subtle, false);
        return;
    }
    var scroll_delta: f32 = 0;
    for (c.events.items) |ev| if (ev.target == ids.md_scroll and ev.input == .scroll) {
        scroll_delta += ev.input.scroll.dy;
    };
    if (s.md_content_h > 0 and @abs(s.md_content_w - area.w) < 0.5) {
        const known_max = @max(0, s.md_content_h - area.h);
        s.md_scroll = std.math.clamp(s.md_scroll + scroll_delta, 0, known_max);
    } else {
        s.md_scroll = @max(0, s.md_scroll + scroll_delta);
    }
    const painted_scroll = s.md_scroll;
    const first_item = c.scene.items.items.len;
    const first_clip = c.scene.clips.items.len;
    const content_h = try md_preview.paintDocumentEx(c, area, doc, area.y - painted_scroll, s.ui_language, s.diagrams, s.images, s.path);
    const max_scroll = @max(0, content_h - area.h);
    s.md_content_h = content_h;
    s.md_content_w = area.w;
    if (s.md_scroll > max_scroll) {
        const dy = (painted_scroll - max_scroll) * c.scale;
        if (@abs(dy) > 0.01) c.scene.applyPoseAndOpacity(first_item, first_clip, 0, dy, 1, 1, 0, 0, 1);
        s.md_scroll = max_scroll;
        c.requestFrame();
    }
    if (max_scroll > 0.5 and area.h > 0) {
        const thumb = @min(area.h, @max(20, area.h * area.h / content_h));
        const top = (s.md_scroll / max_scroll) * (area.h - thumb);
        try c.box(rect(r.right() - 4, area.y + top, 3, thumb), 1.5, ui.theme.withAlpha(p.text_subtle, 0.5));
    }
}

fn ensureImageTexture(c: *C, s: *State, raw: []const u8) !void {
    const gpu = c.renderer orelse return;
    s.renderer = gpu;
    const hash = std.hash.Wyhash.hash(0, raw);
    if (s.image_hash == hash and s.image_tex_handle != 0) return;
    var decoded = rich.image_decode.decode(s.allocator, raw) catch return;
    defer decoded.deinit(s.allocator);
    try rich.image_decode.downscaleToFit(s.allocator, &decoded, 1600, 1600);
    if (gpu.cb == null) try gpu.begin();
    const reuse = s.image_tex_handle != 0 and s.image_tex_w == decoded.width and s.image_tex_h == decoded.height;
    const handle = try gpu.uploadImage(if (reuse) s.image_tex_handle else 0, decoded.width, decoded.height, 2, .{ .x = 0, .y = 0, .w = decoded.width, .h = decoded.height }, decoded.pixels, @as(usize, decoded.width) * 4);
    if (!reuse and s.image_tex_handle != 0) gpu.resources.drop(s.image_tex_handle) catch {};
    s.image_tex_handle = handle;
    s.image_tex_w = decoded.width;
    s.image_tex_h = decoded.height;
    s.image_hash = hash;
}

fn paintImagePreview(c: *C, r: Rect, s: *State, sink: Sink) !void {
    if (r.isEmpty()) return;
    const p = c.palette;
    try c.box(r, 0, p.code_bg);
    const raw = if (s.image_bytes.len > 0) s.image_bytes else s.image_owned;
    if (raw.len > 0) try ensureImageTexture(c, s, raw);
    const footer_h: f32 = 42;
    const stage = rect(r.x, r.y, r.w, @max(0, r.h - footer_h)).inset(.all(14));
    if (s.image_tex_handle != 0 and s.image_tex_w > 0 and s.image_tex_h > 0 and !stage.isEmpty()) {
        const iw = n(s.image_tex_w);
        const ih = n(s.image_tex_h);
        const scale = @min(1.0, @min(stage.w / iw, stage.h / ih));
        const dw = @max(1, @round(iw * scale));
        const dh = @max(1, @round(ih * scale));
        const dest = rect(stage.x + (stage.w - dw) / 2, stage.y + (stage.h - dh) / 2, dw, dh);
        try c.border(dest.outset(.all(2)), 8, p.surface, p.border_strong, 1);
        try c.scene.image(c.pixels(dest), 6 * c.scale, s.image_tex_handle, .{ 0, 0, 1, 1 }, s.image_hash);
    } else {
        const card_w = @min(340, @max(160, stage.w));
        const card_h = @min(168, @max(110, stage.h));
        const card = rect(stage.x + (stage.w - card_w) / 2, stage.y + (stage.h - card_h) / 2, card_w, card_h);
        try c.border(card, 12, p.panel_opaque, p.border_subtle, 1);
        const badge_r = rect(card.x + (card.w - 40) / 2, card.y + 18, 40, 40);
        try c.border(badge_r, 10, p.accent_surface, p.border_subtle, 1);
        try c.icon(.image, badge_r.inset(.all(10)), p.accent);
        try c.labelWeight(rect(card.x + 12, badge_r.bottom() + 8, card.w - 24, 24), basename(s.path), 14, .semibold, p.text, true);
        const ext = std.fs.path.extension(s.path);
        const fmt_label = if (ext.len > 1) ext[1..] else "IMG";
        const sub = try std.fmt.allocPrint(c.temp(), "{s} · {s}", .{ tr(s.ui_language, "Image preview", "图片预览"), fmt_label });
        try c.label(rect(card.x + 12, badge_r.bottom() + 34, card.w - 24, 20), sub, 12, p.text_muted, true);
    }
    const bar = rect(r.x, r.bottom() - footer_h, r.w, footer_h);
    try c.box(bar, 0, p.surface);
    try c.box(rect(bar.x, bar.y, bar.w, 1), 0, p.border_subtle);
    var dim_buf: [64]u8 = undefined;
    const dim_str = if (s.image_tex_w > 0 and s.image_tex_h > 0)
        try std.fmt.bufPrint(&dim_buf, "{d} × {d} px", .{ s.image_tex_w, s.image_tex_h })
    else
        tr(s.ui_language, "Image file", "图片文件");
    try c.label(rect(bar.x + 12, bar.y, @max(0, bar.w - 250), bar.h), dim_str, 12, p.text_muted, false);
    const open_r = rect(bar.right() - 128, bar.y + 7, 120, 28);
    if ((try w.button(c, ids.image_open_ext, open_r, .{ .variant = .primary, .leading = .external_link, .label = tr(s.ui_language, "Open", "外部打开") })).clicked)
        sink.emit(.{ .open_external_file = s.path });
    const rev_r = rect(open_r.x - 108, bar.y + 7, 102, 28);
    if ((try w.button(c, ids.image_reveal, rev_r, .{ .variant = .secondary, .leading = .folder_open, .label = tr(s.ui_language, "Reveal", "显示位置") })).clicked)
        sink.emit(.{ .reveal_file = s.path });
}

fn backButton(c: *C, bar: Rect, id: u64, lang: ws.Language) !bool {
    const width: f32 = if (lang == .zh_CN) 94 else 72;
    return (try w.button(c, id, rect(bar.x + 4, bar.y + 5, width, bar.h - 10), .{
        .variant = .ghost,
        .leading = .arrow_left,
        .label = tr(lang, "Back", "返回列表"),
    })).clicked;
}

fn paintBreadcrumbHeader(c: *C, bar: Rect, s: *State, sink: Sink, compact: bool) !void {
    const p = c.palette;
    try c.box(bar, 0, ui.theme.withAlpha(p.toolbar, ui.theme.glassTint(0.44, p.glass_level)));
    try c.box(rect(bar.x, bar.bottom() - 1, bar.w, 1), 0, ui.theme.withAlpha(ui.glass.liquidGlassBorder(p), 0.6));
    var right_edge = bar.right() - 6;
    const icon_only = compact and bar.w < 480;
    const btn_y = bar.y + (bar.h - 26) / 2;
    if (!s.binary) {
        const save_w: f32 = if (icon_only) 26 else 56;
        const save_r = rect(right_edge - save_w, btn_y, save_w, 26);
        const save_label = tr(s.ui_language, "Save", "保存");
        const save = if (icon_only)
            try w.iconButton(c, ids.save, save_r, .save, .{ .disabled = !s.dirty(), .tooltip = save_label })
        else
            try w.button(c, ids.save, save_r, .{ .variant = .primary, .label = save_label, .disabled = !s.dirty() });
        if (save.clicked) requestSave(s, sink);
        right_edge = save_r.x - 4;
    }
    const ext_r = rect(right_edge - 26, btn_y, 26, 26);
    if ((try w.iconButton(c, ids.open_external, ext_r, .external_link, .{ .tooltip = tr(s.ui_language, "Open externally", "使用外部应用打开") })).clicked) {
        sink.emit(.{ .open_external_file = s.path });
    }
    right_edge = ext_r.x - 2;
    const rev_r = rect(right_edge - 26, btn_y, 26, 26);
    if ((try w.iconButton(c, ids.reveal, rev_r, .folder_open, .{ .tooltip = tr(s.ui_language, "Reveal in folder", "在文件夹中显示") })).clicked) {
        sink.emit(.{ .reveal_file = s.path });
    }
    right_edge = rev_r.x - 4;
    if (!s.binary and isMarkdownPath(s.path)) {
        const toggle_w: f32 = if (icon_only) 26 else if (s.ui_language == .zh_CN) 72 else 82;
        const toggle_r = rect(right_edge - toggle_w, btn_y, toggle_w, 26);
        const toggle_label = if (s.markdown_preview) tr(s.ui_language, "Source", "源码") else tr(s.ui_language, "Preview", "预览");
        const toggle_icon: w.IconId = if (s.markdown_preview) .code else .eye;
        const toggle = if (icon_only)
            try w.iconButton(c, ids.md_toggle, toggle_r, toggle_icon, .{ .tooltip = toggle_label })
        else
            try w.button(c, ids.md_toggle, toggle_r, .{ .variant = .secondary, .leading = toggle_icon, .label = toggle_label });
        if (toggle.clicked) {
            s.markdown_preview = !s.markdown_preview;
            c.requestFrame();
        }
        right_edge = toggle_r.x - 6;
    }

    var crumb_left = bar.x + 8;
    if (compact) {
        if (try backButton(c, bar, ids.files_back, s.ui_language)) {
            s.file_list_visible = true;
            s.clearPendingOpen();
            c.requestFrame();
        }
        crumb_left = bar.x + if (s.ui_language == .zh_CN) @as(f32, 104) else 82;
    }
    const crumb_area = rect(crumb_left, bar.y, @max(0, right_edge - crumb_left - 2), bar.h);
    if (crumb_area.isEmpty()) return;
    const scope = try Scope.begin(c, crumb_area, null);
    defer scope.end(c);
    var x = crumb_area.x;
    var seg_start: usize = 0;
    var seg_idx: usize = 0;
    var i: usize = 0;
    while (i <= s.path.len) : (i += 1) {
        const at_sep = i < s.path.len and (s.path[i] == '/' or s.path[i] == '\\');
        const at_end = i == s.path.len;
        if (!at_sep and !at_end) continue;
        const seg = s.path[seg_start..i];
        const prefix = s.path[0..i];
        seg_start = i + 1;
        if (seg.len == 0) continue;
        if (seg_idx > 0) {
            try c.icon(.chevron_right, rect(x, bar.y + 14, 12, 12), p.text_subtle);
            x += 13;
        }
        if (at_end) {
            try c.fileIcon(s.path, rect(x, bar.y + 12, 16, 16));
            x += 20;
            const label_w = @min(crumb_area.right() - x - (if (s.dirty()) @as(f32, 14) else 0), 10 + (try c.text.measure(seg, .{ .px = 13 * c.scale, .weight = .medium }, 0)).width / c.scale);
            try c.labelWeight(rect(x, bar.y, @max(0, label_w), bar.h), seg, 13, .medium, p.text, false);
            x += label_w;
            if (s.dirty() and x + 8 <= crumb_area.right()) {
                try c.box(rect(x + 2, bar.y + 17, 6, 6), 3, p.warning);
            }
        } else {
            const seg_w = @min(130, 12 + (try c.text.measure(seg, .{ .px = 12 * c.scale }, 0)).width / c.scale);
            if (x + seg_w > crumb_area.right() - 40) {
                try c.label(rect(x, bar.y, 16, bar.h), "…", 12, p.text_subtle, true);
                x += 16;
                seg_idx += 1;
                continue;
            }
            const seg_r = rect(x, bar.y + 7, seg_w, 26);
            const hit = try c.control(w.childId(ids.breadcrumb, seg_idx), seg_r, true);
            if (hit.hovered) try c.box(seg_r, 6, ui.glass.glassHoverBg(p));
            try c.label(seg_r.inset(.symmetric(4, 0)), seg, 12, if (hit.hovered) p.text else p.text_muted, true);
            if (hit.clicked) {
                s.file_list_visible = true;
                sink.emit(.{ .open_dir = prefix });
                c.requestFrame();
            }
            x += seg_w + 1;
        }
        seg_idx += 1;
    }
}

fn paintUnsavedBar(c: *C, bar: Rect, s: *State, sink: Sink) !void {
    const target = s.pending_open_path orelse return;
    const p = c.palette;
    try c.box(bar, 0, p.warning_surface);
    try c.box(rect(bar.x, bar.bottom() - 1, bar.w, 1), 0, ui.theme.withAlpha(p.warning, 0.35));
    try c.icon(.alert_triangle, rect(bar.x + 10, bar.y + 11, 16, 16), p.warning);
    const msg = try std.fmt.allocPrint(c.temp(), "{s} {s}", .{
        tr(s.ui_language, "Unsaved changes in", "有未保存的更改:"),
        basename(s.path),
    });
    const cancel_w: f32 = if (s.ui_language == .zh_CN) 56 else 64;
    const discard_w: f32 = if (s.ui_language == .zh_CN) 64 else 72;
    const save_w: f32 = if (s.ui_language == .zh_CN) 96 else 110;
    const cancel_r = rect(bar.right() - cancel_w - 6, bar.y + 5, cancel_w, 28);
    const discard_r = rect(cancel_r.x - discard_w - 4, bar.y + 5, discard_w, 28);
    const save_r = rect(discard_r.x - save_w - 4, bar.y + 5, save_w, 28);
    try c.label(rect(bar.x + 32, bar.y, @max(0, save_r.x - bar.x - 38), bar.h), msg, 12, p.text, false);
    if ((try w.button(c, ids.unsaved_save, save_r, .{ .variant = .primary, .label = tr(s.ui_language, "Save & Switch", "保存并切换") })).clicked) {
        requestSave(s, sink);
        const path_copy = try c.temp().dupe(u8, target);
        s.clearPendingOpen();
        sink.emit(.{ .open_file = path_copy });
        c.requestFrame();
    } else if ((try w.button(c, ids.unsaved_discard, discard_r, .{ .variant = .danger, .label = tr(s.ui_language, "Discard", "放弃") })).clicked) {
        const path_copy = try c.temp().dupe(u8, target);
        s.clearPendingOpen();
        sink.emit(.{ .open_file = path_copy });
        c.requestFrame();
    } else if ((try w.button(c, ids.unsaved_cancel, cancel_r, .{ .variant = .ghost, .label = tr(s.ui_language, "Cancel", "取消") })).clicked) {
        s.clearPendingOpen();
        c.requestFrame();
    }
}

fn pagePose(c: *C, first: usize, clips: usize, progress: f32, detail: bool) void {
    if (progress >= 1 or detail) return;
    const alpha = 0.22 + 0.78 * progress;
    c.scene.applyPoseAndOpacity(first, clips, 0, 0, 1, 1, 0, 0, alpha);
}
fn detailPose(c: *C, first: usize, clips: usize, progress: f32, header: bool) void {
    if (progress >= 1) return;
    const dx = (1 - progress) * (if (header) @as(f32, -10) else 10) * c.scale;
    const alpha = std.math.clamp(if (header) progress * 1.65 else (progress - 0.45) / 0.55, 0, 1);
    c.scene.applyPoseAndOpacity(first, clips, dx, 0, 1, 1, 0, 0, alpha);
}
pub fn paintFiles(c: *C, r: Rect, s: *State, sink: Sink) !void {
    if (r.isEmpty()) return;
    const p = c.palette;
    const detail = s.path.len != 0 and !s.file_list_visible;
    const progress = s.files_nav.sample(c, r, detail);
    const first = c.scene.items.items.len;
    const clips = c.scene.clips.items.len;
    defer pagePose(c, first, clips, progress, detail);
    const right = r;
    if (!detail) {
        try paintTree(c, r, s, sink);
        return;
    }
    const header_r = rect(right.x, right.y, right.w, 40);
    var body_top = header_r.bottom();
    const show_unsaved = s.pending_open_path != null and s.dirty();
    if (!show_unsaved and s.pending_open_path != null) s.clearPendingOpen();
    if (show_unsaved) {
        const warn_r = rect(right.x, body_top, right.w, 38);
        try paintUnsavedBar(c, warn_r, s, sink);
        body_top = warn_r.bottom();
    }
    const body = rect(right.x, body_top, right.w, @max(0, right.bottom() - body_top));
    const content_first = c.scene.items.items.len;
    const content_clips = c.scene.clips.items.len;
    if (isImagePath(s.path)) {
        try paintImagePreview(c, body, s, sink);
    } else if (s.binary) {
        try c.label(body, tr(s.ui_language, "Binary file", "二进制文件"), 13, p.text_subtle, true);
    } else if (isMarkdownPath(s.path) and s.markdown_preview) {
        try paintMarkdownPane(c, body, s);
    } else {
        try codePane(c, body, s, sink);
    }
    detailPose(c, content_first, content_clips, progress, false);
    const header_first = c.scene.items.items.len;
    const header_clips = c.scene.clips.items.len;
    try paintBreadcrumbHeader(c, header_r, s, sink, true);
    detailPose(c, header_first, header_clips, progress, true);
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
    const number_width: f32 = if (mode == .unified) 76 else 44;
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
    try c.labelStyled(rect(r.x + 2, r.y, number_width - 16, r.h), caption, .{ .px = 11, .mono = true, .align_x = .right, .color = if (change) ink else p.text_subtle });
    if (change) try c.labelStyled(rect(r.x + number_width - 13, r.y, 12, r.h), if (row.kind == .add) "+" else "−", .{ .px = 12, .mono = true, .align_x = .center, .color = ink });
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
    const width = layout.metrics.width / c.scale + 10;
    try c.box(rect(x, y, width, 17), 6, ui.theme.withAlpha(ink, 0.13));
    try layout.emitGlyphs(c.scene, (x + 5) * c.scale, (y + 8.5) * c.scale - layout.line_height / 2, ink);
    return width + 4;
}

fn changedFiles(c: *C, r: Rect, s: *State, files: []const rich.diff.File) !void {
    const p = c.palette;
    const scope = try Scope.begin(c, r, ids.changes);
    defer scope.end(c);
    try c.region(ids.changes, r, false, .default);
    const rows = visibleRows(c, r, ids.changes, files.len, 43, &s.changes_scroll);
    const list_first = c.scene.items.items.len;
    for (rows.first..rows.last) |i| {
        const file = files[i];
        const path = filePath(file);
        const bounds = rect(r.x + 4, r.y + rows.offset + n(i - rows.first) * 43, r.w - 8, 42);
        const hit = try c.control(std.hash.Wyhash.hash(ids.changes, path), bounds, true);
        if (hit.clicked) {
            s.change_detail = true;
            s.selected_change = i;
            s.diff.scroll = 0;
            c.requestFrame();
        }
        if (i != s.selected_change and hit.hovered) try c.box(bounds, 7, ui.glass.glassHoverBg(p));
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
        try c.labelWeight(rect(bounds.x + 50, bounds.y, bounds.w - 54, 22), name, 12.5, .medium, p.text, false);
        const delta = s.diff.counts[i];
        var count: [64]u8 = undefined;
        const added = try std.fmt.bufPrint(&count, "+{d}", .{delta.added});
        const x = bounds.x + 50;
        if (file.binary) {
            try c.label(rect(x, bounds.y + 21, bounds.w - 54, 17), tr(s.ui_language, "Binary", "二进制"), 11, p.text_subtle, false);
        } else {
            var cx = x;
            if (delta.added > 0) cx += try drawCount(c, cx, bounds.y + 21, added, p.diff_add);
            if (delta.removed > 0) {
                const deleted = try std.fmt.bufPrint(&count, "-{d}", .{delta.removed});
                cx += try drawCount(c, cx, bounds.y + 21, deleted, p.diff_del);
            }
            const dir_end = path.len - name.len;
            if (dir_end > 1) try c.label(rect(cx + 2, bounds.y + 21, @max(0, bounds.right() - cx - 6), 17), path[0 .. dir_end - 1], 11, p.text_subtle, false);
        }
    }
    if (s.selected_change < files.len) {
        var pill = try c.elasticPillFor(w.childId(ids.changes, 901), s.selected_change, rect(4, n(s.selected_change) * 43, r.w - 8, 42), false, 0.06, c.focus_visible);
        pill.x += r.x;
        pill.y += r.y - s.changes_scroll;
        if (!pill.intersect(r).isEmpty()) {
            const before_pill = c.scene.items.items.len;
            try ui.glass.paintLiquidActivePill(c, pill, 8, 1);
            const slice = c.scene.items.items[list_first..];
            std.mem.rotate(@TypeOf(slice[0]), slice, before_pill - list_first);
        }
    }
}

fn changedEntries(c: *C, r: Rect, s: *State, sink: Sink) !void {
    const p = c.palette;
    const scope = try Scope.begin(c, r, ids.changes);
    defer scope.end(c);
    try c.region(ids.changes, r, false, .default);
    const rows = visibleRows(c, r, ids.changes, s.changes.len, 43, &s.changes_scroll);
    const list_first = c.scene.items.items.len;
    for (rows.first..rows.last) |i| {
        const ch = s.changes[i];
        const path = ch.Path;
        const bounds = rect(r.x + 4, r.y + rows.offset + n(i - rows.first) * 43, r.w - 8, 42);
        const hit = try c.control(std.hash.Wyhash.hash(ids.changes, path), bounds, true);
        if (hit.clicked) {
            s.change_detail = true;
            s.selected_change = i;
            s.diff.scroll = 0;
            sink.emit(.{ .select_change = path });
            c.requestFrame();
        }
        if (i != s.selected_change and hit.hovered) try c.box(bounds, 7, ui.glass.glassHoverBg(p));
        const badge = rect(bounds.x + 4, bounds.y + 11, 19, 19);
        const st = if (ch.Status.len > 0) ch.Status[0] else 'M';
        const status_str = if (ch.Status.len > 0) ch.Status[0..1] else "M";
        const tone: w.Tone = switch (st) {
            'A', '?' => .success,
            'D' => .danger,
            'R', 'C' => .info,
            else => .warning,
        };
        try w.badge(c, badge, status_str, tone);
        try c.fileIcon(path, rect(bounds.x + 28, bounds.y + 12, 16, 16));
        const name = basename(path);
        try c.labelWeight(rect(bounds.x + 50, bounds.y, bounds.w - 54, 22), name, 12.5, .medium, p.text, false);
        var count: [64]u8 = undefined;
        const x = bounds.x + 50;
        if (ch.Binary) {
            try c.label(rect(x, bounds.y + 21, bounds.w - 54, 17), tr(s.ui_language, "Binary", "二进制"), 11, p.text_subtle, false);
        } else {
            var cx = x;
            if (ch.Added > 0) {
                const added = try std.fmt.bufPrint(&count, "+{d}", .{ch.Added});
                cx += try drawCount(c, cx, bounds.y + 21, added, p.diff_add);
            }
            if (ch.Removed > 0) {
                const deleted = try std.fmt.bufPrint(&count, "-{d}", .{ch.Removed});
                cx += try drawCount(c, cx, bounds.y + 21, deleted, p.diff_del);
            }
            const dir_end = path.len - name.len;
            if (dir_end > 1) try c.label(rect(cx + 2, bounds.y + 21, @max(0, bounds.right() - cx - 6), 17), path[0 .. dir_end - 1], 11, p.text_subtle, false);
        }
    }
    if (s.selected_change < s.changes.len) {
        var pill = try c.elasticPillFor(w.childId(ids.changes, 901), s.selected_change, rect(4, n(s.selected_change) * 43, r.w - 8, 42), false, 0.06, c.focus_visible);
        pill.x += r.x;
        pill.y += r.y - s.changes_scroll;
        if (!pill.intersect(r).isEmpty()) {
            const before_pill = c.scene.items.items.len;
            try ui.glass.paintLiquidActivePill(c, pill, 8, 1);
            const slice = c.scene.items.items[list_first..];
            std.mem.rotate(@TypeOf(slice[0]), slice, before_pill - list_first);
        }
    }
}

pub fn paintChanges(c: *C, r: Rect, s: *State, sink: Sink) !void {
    if (r.isEmpty()) return;
    const files: []const rich.diff.File = if (s.diff.patch) |patch| patch.files else &.{};
    const lazy = s.changes.len > 0;
    const count = if (lazy) s.changes.len else files.len;
    if (count == 0) {
        s.change_detail = null;
        const empty = try w.emptyState(c, r, .git_branch, tr(s.ui_language, "Working tree clean", "工作区干净"), tr(s.ui_language, "Modified files in this session will appear here.", "此会话中修改的文件将显示在这里。"), if (s.refresh_changes != null) tr(s.ui_language, "Refresh", "刷新") else "");
        if (empty.clicked) if (s.refresh_changes) |refresh| refresh(sink.context);
        return;
    }
    s.selected_change = @min(s.selected_change, count - 1);
    const detail = s.change_detail orelse (!lazy and files.len != 0);
    const progress = s.changes_nav.sample(c, r, detail);
    const first = c.scene.items.items.len;
    const clips = c.scene.clips.items.len;
    defer pagePose(c, first, clips, progress, detail);
    const main = r;
    if (!detail) {
        var added: i64 = 0;
        var removed: i64 = 0;
        if (lazy) {
            for (s.changes) |ch| {
                added += ch.Added;
                removed += ch.Removed;
            }
        } else {
            for (s.diff.counts) |ch| {
                added += @intCast(ch.added);
                removed += @intCast(ch.removed);
            }
        }
        const header = try std.fmt.allocPrint(c.temp(), "{d} {s}", .{ count, tr(s.ui_language, "changed files", "个已更改文件") });
        const hw = (try c.text.measure(header, .{ .px = 12 * c.scale, .weight = w.numericWeight(540) }, 0)).width / c.scale;
        try c.labelWeight(rect(r.x + 12, r.y, hw + 2, 40), header, 12, w.numericWeight(540), c.palette.text_muted, false);
        const add = try std.fmt.allocPrint(c.temp(), "+{d}", .{added});
        const aw = (try c.text.measure(add, .{ .px = 11.5 * c.scale, .weight = w.numericWeight(560), .mono = true }, 0)).width / c.scale;
        try c.labelStyled(rect(r.x + 20 + hw, r.y, aw + 1, 40), add, .{ .px = 11.5, .mono = true, .weight = w.numericWeight(560), .color = c.palette.diff_add });
        try c.labelStyled(rect(r.x + 26 + hw + aw, r.y, 70, 40), try std.fmt.allocPrint(c.temp(), "-{d}", .{removed}), .{ .px = 11.5, .mono = true, .weight = w.numericWeight(560), .color = c.palette.diff_del });
        if ((try w.iconButton(c, ids.changes + 100, rect(r.right() - 36, r.y + 7, 26, 26), .refresh, .{ .tooltip = tr(s.ui_language, "Refresh", "刷新"), .disabled = s.refresh_changes == null or s.refreshing })).clicked) if (s.refresh_changes) |refresh| refresh(sink.context);
        if (s.refreshing) {
            const bar = rect(r.x, r.y + 40, r.w, 2);
            try c.box(bar, 1, ui.theme.withAlpha(c.palette.accent, if (c.palette.dark) 0.14 else 0.08));
            if (c.paused()) {
                try c.box(rect(bar.x + bar.w * 0.33, bar.y, bar.w * 0.34, 2), 1, ui.theme.withAlpha(c.palette.accent, 0.45));
            } else {
                const t: f32 = @floatCast(@mod(c.now, 1.4) / 1.4);
                const phase = t * t * (3 - 2 * t);
                const bw = @max(48, bar.w * 0.3);
                const x = bar.x - bw * 0.6 + phase * (bar.w + bw * 1.2);
                const segment = rect(x, bar.y, bw, 2).intersect(bar);
                if (segment.w > 0.5) {
                    const q = c.pixels(segment);
                    try c.scene.gradient(q, c.scale, false, .{ q[0], 0, q[0] + q[2], 0 }, &.{ .{ .at = 0, .color = ui.theme.withAlpha(c.palette.accent, 0) }, .{ .at = 0.5, .color = ui.theme.withAlpha(c.palette.accent, 0.55) }, .{ .at = 1, .color = ui.theme.withAlpha(c.palette.accent, 0) } });
                }
                if (!bar.intersect(c.layer.clip).isEmpty()) c.animateAmbient();
            }
        }
        const list = r.inset(.{ .top = if (s.refreshing) @as(f32, 42) else 40 });
        if (lazy) try changedEntries(c, list, s, sink) else try changedFiles(c, list, s, files);
        return;
    }
    const selector_w = @min(main.w * 0.43, if (s.ui_language == .zh_CN) @as(f32, 162) else 142);
    const path = if (lazy) s.changes[s.selected_change].Path else filePath(files[s.selected_change]);
    if (try backButton(c, rect(main.x, main.y, main.w, 40), ids.changes_back, s.ui_language)) {
        s.change_detail = false;
        c.requestFrame();
    }
    const title_x = main.x + if (s.ui_language == .zh_CN) @as(f32, 104) else 82;
    const title = rect(title_x, main.y, main.right() - selector_w - title_x - 10, 40);
    if (title.w >= 18) {
        try c.fileIcon(path, rect(title.x, title.y + 12, 16, 16));
        try c.labelWeight(title.inset(.{ .left = 22 }), basename(path), 12.5, .medium, c.palette.text, false);
    }
    const selector = try w.segmentedControl(c, ids.layout, rect(main.right() - selector_w - 4, main.y + 6, selector_w, 28), &.{ tr(s.ui_language, "Unified", "统一视图"), tr(s.ui_language, "Split", "分栏视图") }, @intFromBool(s.split));
    if (selector.changed) {
        s.split = selector.index == 1;
        s.diff.scroll = 0;
        sink.emit(.{ .toggle_diff_split = s.split });
    }
    const body = rect(main.x, main.y + 40, main.w, @max(0, main.h - 40));
    const current_files = if (s.diff.patch) |patch| patch.files else &.{};
    const index = if (lazy) for (current_files, 0..) |f, i| {
        if (std.mem.eql(u8, filePath(f), path)) break i;
    } else null else s.selected_change;
    const body_first = c.scene.items.items.len;
    const body_clips = c.scene.clips.items.len;
    detailPose(c, first, clips, progress, true);
    defer detailPose(c, body_first, body_clips, progress, false);
    if (index) |i| {
        try paintDiff(c, body, &s.diff, i, s.split, ids.diff, s.ui_language);
    } else if (lazy and s.changes[s.selected_change].Binary) {
        try c.label(body, tr(s.ui_language, "Binary file changed", "二进制文件已更改"), 13, c.palette.text_subtle, true);
    } else {
        try c.label(body, tr(s.ui_language, "Loading diff…", "正在加载差异…"), 13, c.palette.text_subtle, true);
    }
}
