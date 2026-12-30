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
    pub const tree_ctx_menu = tree + 19;
    pub const delete_confirm = tree + 20;
    pub const delete_cancel = tree + 21;
    pub const preview_prev = tree + 22;
    pub const preview_next = tree + 23;
    pub const tree_refresh = tree + 24;
    pub const delete_modal = tree + 25;
    pub const unsaved_modal = tree + 26;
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

pub const SmoothScroll = ui.widgets.SmoothScroll;

const DigitFont = struct {
    sig: u64 = 0,
    ascent: f32 = 0,
    line_height: f32 = 0,
    digits: [10]ui.text.Glyph = undefined,
    space_adv: f32 = 0,
    plus: ui.text.Glyph = undefined,
    minus: ui.text.Glyph = undefined,

    fn ensure(self: *DigitFont, c: *C, px_dip: f32, mono: bool) !void {
        const px_q: i32 = @intFromFloat(@round(px_dip * c.scale * 16));
        const keys = c.text.fontKeys();
        const sig_data = extern struct { px_q: i32, mono: u32, k0: u16, k1: u16 }{
            .px_q = px_q,
            .mono = @intFromBool(mono),
            .k0 = keys[0],
            .k1 = keys[1],
        };
        const sig = std.hash.Wyhash.hash(0x64676674, std.mem.asBytes(&sig_data));
        if (self.sig == sig) return;
        const spec: ui.text.FontSpec = .{ .px = px_dip * c.scale, .mono = mono, .tnum = true };
        var sample = try c.text.shapeSingleLine("0", spec);
        defer sample.deinit();
        self.ascent = sample.ascent;
        self.line_height = sample.line_height;
        for (0..10) |d| {
            self.digits[d] = try c.text.glyph(@as(u21, '0') + @as(u21, @intCast(d)), spec);
        }
        self.space_adv = (try c.text.glyph(' ', spec)).advance;
        self.plus = try c.text.glyph('+', spec);
        self.minus = try c.text.glyph(0x2212, spec);
        self.sig = sig;
    }

    fn emitAscii(self: *DigitFont, c: *C, r: Rect, text: []const u8, px_dip: f32, mono: bool, align_x: enum { left, center, right }, color: Color) !void {
        if (text.len == 0 or r.isEmpty()) return;
        try self.ensure(c, px_dip, mono);
        var total_w: f32 = 0;
        var i: usize = 0;
        while (i < text.len) {
            const b = text[i];
            if (b >= '0' and b <= '9') {
                total_w += self.digits[b - '0'].advance;
                i += 1;
            } else if (b == ' ') {
                total_w += self.space_adv;
                i += 1;
            } else if (b == '+') {
                total_w += self.plus.advance;
                i += 1;
            } else if (i + 3 <= text.len and std.mem.eql(u8, text[i .. i + 3], "−")) {
                total_w += self.minus.advance;
                i += 3;
            } else {
                // Unexpected character: fall back cleanly to shaped label.
                return c.labelStyled(r, text, .{ .px = px_dip, .mono = mono, .align_x = switch (align_x) {
                    .left => .left,
                    .center => .center,
                    .right => .right,
                }, .color = color });
            }
        }
        const q = c.pixels(r);
        const slack = q[2] - total_w;
        const off: f32 = switch (align_x) {
            .left => 0,
            .center => slack * 0.5,
            .right => slack,
        };
        var pen_x = @round(q[0] + off);
        const baseline = @round(q[1] + (q[3] - self.line_height) * 0.5 + self.ascent);
        i = 0;
        while (i < text.len) {
            const b = text[i];
            var g: ?ui.text.Glyph = null;
            if (b >= '0' and b <= '9') {
                g = self.digits[b - '0'];
                i += 1;
            } else if (b == ' ') {
                pen_x += self.space_adv;
                i += 1;
            } else if (b == '+') {
                g = self.plus;
                i += 1;
            } else {
                g = self.minus;
                i += 3;
            }
            if (g) |gl| {
                const gr = gl.rect;
                if (gr[2] > 0 and gr[3] > 0) {
                    try c.scene.glyph(
                        .{ @round(pen_x + gl.bearing[0]), @round(baseline - gl.bearing[1]), n(gr[2]) * gl.scale, n(gr[3]) * gl.scale },
                        .{ n(gr[0]), n(gr[1]), n(gr[0] + gr[2]), n(gr[1] + gr[3]) },
                        color,
                        gl.is_color,
                    );
                }
                pen_x += gl.advance;
            }
        }
    }
};

const CachedCodeLine = struct {
    sig: u64,
    line: ui.text.ShapedLine,
    touched: u64,

    fn retainedBytes(self: CachedCodeLine) usize {
        return self.line.retainedBytes();
    }
    fn deinit(self: *CachedCodeLine, _: Allocator) void {
        self.line.deinit();
    }
};

const CachedDiffLine = struct {
    sig: u64,
    line: ui.text.ShapedLine,
    word_boxes: []const [2]f32 = &.{},
    touched: u64,

    fn retainedBytes(self: CachedDiffLine) usize {
        return self.line.retainedBytes() + std.mem.sliceAsBytes(self.word_boxes).len;
    }
    fn deinit(self: *CachedDiffLine, a: Allocator) void {
        self.line.deinit();
        if (self.word_boxes.len > 0) a.free(self.word_boxes);
    }
};

// Both panes emit their geometry before looking up the next line. Long
// generated lines can therefore evict even a line painted earlier this frame.
// One oversized current line is allowed so the caller can still draw it.
fn cacheLine(a: Allocator, cache: anytype, bytes: *usize, key: anytype, line: anytype) !void {
    if (cache.fetchRemove(key)) |gone| {
        var old = gone.value;
        bytes.* -= old.retainedBytes();
        old.deinit(a);
    }
    const need = line.retainedBytes();
    while (cache.count() != 0 and (cache.count() >= 256 or bytes.* + need > 1024 * 1024)) {
        var victim: @TypeOf(key) = undefined;
        var oldest: u64 = std.math.maxInt(u64);
        var it = cache.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.touched <= oldest) {
                oldest = kv.value_ptr.touched;
                victim = kv.key_ptr.*;
            }
        }
        var old = cache.fetchRemove(victim).?.value;
        bytes.* -= old.retainedBytes();
        old.deinit(a);
    }
    try cache.put(a, key, line);
    bytes.* += need;
}

pub const DiffView = struct {
    allocator: Allocator,
    raw: []const u8 = "",
    patch: ?rich.diff.Patch = null,
    // Both layouts index the same immutable rows. Context can have different
    // lexical state on either side (e.g. adding a multiline comment opener).
    // Small patches keep their tokens. Large ones keep two lexer states per
    // checkpoint and reuse the token buffers for the next visible line.
    syntax: []RowSyntax = &.{},
    tokenized: []bool = &.{},
    checkpoints: std.AutoHashMapUnmanaged(usize, LexState) = .empty,
    cursor: ?usize = null,
    carry: LexState = .{},
    tokens_before: std.ArrayList(rich.syntax.Token) = .empty,
    tokens_after: std.ArrayList(rich.syntax.Token) = .empty,
    counts: []const Delta = &.{},
    scroll: f32 = 0,
    scroll_anim: SmoothScroll = .{},
    painted_scroll: ?f32 = null,
    line_cache: std.AutoHashMapUnmanaged(u64, CachedDiffLine) = .empty,
    line_bytes: usize = 0,
    num_digits: DigitFont = .{},
    sign_digits: DigitFont = .{},
    const RowSyntax = struct { before: []const rich.syntax.Token = &.{}, after: []const rich.syntax.Token = &.{} };
    const LexState = struct { before: rich.syntax.LineState = .{}, after: rich.syntax.LineState = .{} };
    const checkpoint_stride = 64;
    const Delta = struct { added: usize = 0, removed: usize = 0 };

    pub fn init(a: Allocator) DiffView {
        return .{ .allocator = a };
    }
    fn clearLineCache(self: *DiffView) void {
        var it = self.line_cache.valueIterator();
        while (it.next()) |v| v.deinit(self.allocator);
        self.line_cache.clearRetainingCapacity();
        self.line_bytes = 0;
    }
    pub fn deinit(self: *DiffView) void {
        self.clearLineCache();
        self.line_cache.deinit(self.allocator);
        self.checkpoints.deinit(self.allocator);
        self.tokens_before.deinit(self.allocator);
        self.tokens_after.deinit(self.allocator);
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
    /// Parsing and intra-line matching happen once per incoming patch; syntax
    /// highlighting is deferred lazily per file until first painted.
    pub fn setPatch(self: *DiffView, bytes: []const u8) !void {
        const a = self.allocator;
        const owned = try a.dupe(u8, bytes);
        errdefer a.free(owned);
        var patch = try rich.diff.parseUnifiedDiff(a, owned);
        errdefer patch.deinit();
        const counts = try a.alloc(Delta, patch.files.len);
        errdefer a.free(counts);
        const arena = patch.arena.allocator();
        const small = patch.unified_rows.len <= 256 and bytes.len <= 64 * 1024;
        const syntax = try arena.alloc(RowSyntax, if (small) patch.unified_rows.len else 0);
        @memset(syntax, .{});
        const tokenized = try arena.alloc(bool, patch.files.len);
        @memset(tokenized, false);
        for (patch.files, counts) |file, *count| {
            count.* = .{};
            for (file.unified.start..file.unified.start + file.unified.len) |i| {
                switch (patch.unified_rows[i].kind) {
                    .add => count.added += 1,
                    .del => count.removed += 1,
                    else => {},
                }
            }
        }
        const saved_num_digits = self.num_digits;
        const saved_sign_digits = self.sign_digits;
        self.deinit();
        self.* = .{
            .allocator = a,
            .raw = owned,
            .patch = patch,
            .counts = counts,
            .syntax = syntax,
            .tokenized = tokenized,
            .num_digits = saved_num_digits,
            .sign_digits = saved_sign_digits,
        };
    }

    pub fn ensureFileSyntax(self: *DiffView, file_index: usize) !void {
        const patch = &(self.patch orelse return);
        if (file_index >= patch.files.len or self.tokenized[file_index]) return;
        const file = patch.files[file_index];
        const language = rich.syntax.normalizeLanguage(filePath(file));
        if (language != .plain and self.syntax.len != 0) {
            const arena = patch.arena.allocator();
            var state = LexState{};
            for (file.unified.start..file.unified.start + file.unified.len) |i| {
                const line = try self.scanLine(language, patch.unified_rows[i], &state);
                self.syntax[i].before = try arena.dupe(rich.syntax.Token, line.before);
                self.syntax[i].after = if (line.before.ptr == line.after.ptr and line.before.len == line.after.len)
                    self.syntax[i].before
                else
                    try arena.dupe(rich.syntax.Token, line.after);
            }
        }
        self.tokenized[file_index] = true;
    }

    fn scanLine(self: *DiffView, language: rich.syntax.Language, row: rich.diff.UnifiedRow, state: *LexState) !RowSyntax {
        if (row.kind == .hunk) {
            state.* = .{};
            return .{};
        }
        const shared = row.kind == .context and std.meta.eql(state.before, state.after);
        const old = &self.tokens_before;
        const new = &self.tokens_after;
        old.clearRetainingCapacity();
        new.clearRetainingCapacity();
        if (row.kind != .add) try rich.syntax.tokenizeLineInto(self.allocator, language, row.text, &state.before, old);
        if (shared) {
            state.after = state.before;
        } else if (row.kind != .del) {
            try rich.syntax.tokenizeLineInto(self.allocator, language, row.text, &state.after, new);
        }
        return .{ .before = old.items, .after = if (shared) old.items else new.items };
    }

    fn releaseLargeScratch(self: *DiffView) void {
        inline for (.{ &self.tokens_before, &self.tokens_after }) |buffer| {
            if (buffer.capacity > 4096) buffer.clearAndFree(self.allocator);
        }
    }

    // Consume immediately. For large patches the next lookup reuses these slices.
    fn rowSyntax(self: *DiffView, file_index: usize, index: usize) !RowSyntax {
        if (self.syntax.len != 0) return self.syntax[index];
        const patch = &self.patch.?;
        const file = patch.files[file_index];
        const language = rich.syntax.normalizeLanguage(filePath(file));
        if (language == .plain) return .{};
        const start = file.unified.start;
        var i = index - (index - start) % checkpoint_stride;
        var state = LexState{};
        while (i != start) : (i -= checkpoint_stride) {
            if (self.checkpoints.get(i)) |saved| {
                state = saved;
                break;
            }
        }
        if (self.cursor) |next| {
            if (next > i and next <= index) {
                i = next;
                state = self.carry;
            }
        }
        while (i <= index) : (i += 1) {
            if (i != start and (i - start) % checkpoint_stride == 0)
                try self.checkpoints.put(self.allocator, i, state);
            const line = try self.scanLine(language, patch.unified_rows[i], &state);
            if (i == index) {
                self.cursor = i + 1;
                self.carry = state;
                return line;
            }
        }
        unreachable;
    }
};

const Navigation = struct {
    detail: ?bool = null,
    start: f64 = 0,
    duration: f64 = 0,

    bounds: Rect = .{},
    pub fn isActive(nav: *const Navigation, now: f64, detail: bool) bool {
        if (nav.detail != detail) return nav.detail != null;
        return nav.duration > 0 and (now - nav.start) < nav.duration;
    }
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
    workspace_revision: u64 = 0,
    baseline: []const u8 = "",
    binary: bool = false,
    preview_page: ?struct { index: u64, count: u64, hex: bool } = null,
    ui_language: ws.Language = .en,
    language: rich.syntax.Language = .plain,
    // Entry i is the lexer state immediately after line i.
    states: std.ArrayList(rich.syntax.LineState) = .empty,
    editor_version: u64 = 1,
    code_lines: std.AutoHashMapUnmanaged(usize, CachedCodeLine) = .empty,
    code_line_bytes: usize = 0,
    gutter_digits: DigitFont = .{},
    tree_scroll: f32 = 0,
    tree_scroll_anim: SmoothScroll = .{},
    painted_tree_scroll: ?f32 = null,
    tree_cache_sig: u64 = 0,
    tree_visible: std.ArrayList(usize) = .empty,
    tree_has_children: std.ArrayList(bool) = .empty,
    tree_selected_row: ?usize = null,
    collapsed_version: u64 = 0,
    loaded_dirs_version: u64 = 0,
    code_scroll_anim: SmoothScroll = .{},
    painted_code_scroll: ?f32 = null,
    horizontal: f32 = 0,
    diff: DiffView,
    selected_change: usize = 0,
    file_list_visible: bool = false,
    change_detail: ?bool = null,
    changes_scroll: f32 = 0,
    changes_scroll_anim: SmoothScroll = .{},
    painted_changes_scroll: ?f32 = null,
    refreshing: bool = false,
    files_refreshing: bool = false,
    has_workspace: bool = true,
    refresh_changes: ?*const fn (?*anyopaque) void = null,
    diagrams: md_preview.DiagramPainter = .{},
    images: md_preview.ImageResolver = .{},
    files_nav: Navigation = .{},
    changes_nav: Navigation = .{},
    split: bool = false,
    markdown_preview: bool = false,
    md_cache: md_preview.Cache,
    md_scroll: f32 = 0,
    md_scroll_anim: SmoothScroll = .{},
    painted_md_scroll: ?f32 = null,
    md_content_h: f32 = 0,
    md_content_w: f32 = 0,
    save_ticket: ?u64 = null,
    switch_after_save: bool = false,
    pending_open_path: ?[]u8 = null,
    pending_first: usize = 0,
    pending_last: usize = 0,
    tree_ctx_open: bool = false,
    tree_ctx_anchor: Rect = .{},
    tree_ctx_opened_serial: u64 = 0,
    tree_ctx_path: ?[]u8 = null,
    tree_ctx_is_dir: bool = false,
    pending_delete_path: ?[]u8 = null,
    pending_delete_is_dir: bool = false,
    /// Relative workspace path highlighted & scrolled into view in the right-side file tree
    /// (e.g. when clicking a built artifact or binary link in chat).
    locate_target: ?[]u8 = null,
    locate_scroll_pending: bool = false,
    locate_flash_start: f64 = -1,
    /// Optional raw encoded image bytes supplied by host for image preview.
    image_bytes: []const u8 = "",
    image_owned: []u8 = &.{},
    image_tex_handle: u64 = 0,
    image_tex_w: u32 = 0,
    image_tex_h: u32 = 0,
    image_hash: u64 = 0,
    renderer: ?*ui.gpu.Renderer = null,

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
        self.switch_after_save = false;
        self.pending_first = 0;
        self.pending_last = 0;
    }
    pub fn setPendingOpen(self: *State, path: []const u8) !void {
        const copy = try self.allocator.dupe(u8, path);
        self.clearPendingOpen();
        self.pending_open_path = copy;
    }
    pub fn clearTreeCtx(self: *State) void {
        if (self.tree_ctx_path) |p| self.allocator.free(p);
        self.tree_ctx_path = null;
        self.tree_ctx_is_dir = false;
        self.tree_ctx_open = false;
    }
    pub fn setTreeCtxTarget(self: *State, path: ?[]const u8, is_dir: bool) !void {
        if (path) |raw| {
            const copy = try self.allocator.dupe(u8, raw);
            if (self.tree_ctx_path) |old| self.allocator.free(old);
            self.tree_ctx_path = copy;
            self.tree_ctx_is_dir = is_dir;
        } else {
            if (self.tree_ctx_path) |old| self.allocator.free(old);
            self.tree_ctx_path = null;
            self.tree_ctx_is_dir = false;
        }
    }
    pub fn clearPendingDelete(self: *State) void {
        if (self.pending_delete_path) |p| self.allocator.free(p);
        self.pending_delete_path = null;
        self.pending_delete_is_dir = false;
    }
    pub fn setPendingDelete(self: *State, path: []const u8, is_dir: bool) !void {
        const copy = try self.allocator.dupe(u8, path);
        self.clearPendingDelete();
        self.pending_delete_path = copy;
        self.pending_delete_is_dir = is_dir;
    }
    fn sameTreePath(a: []const u8, b: []const u8) bool {
        if (a.len != b.len) return false;
        const win = @import("builtin").os.tag == .windows;
        for (a, b) |ca, cb| {
            const na = if (ca == '\\') '/' else ca;
            const nb = if (cb == '\\') '/' else cb;
            if (win) {
                if (std.ascii.toLower(na) != std.ascii.toLower(nb)) return false;
            } else if (na != nb) return false;
        }
        return true;
    }
    pub fn clearLocate(self: *State) void {
        if (self.locate_target) |p| self.allocator.free(p);
        self.locate_target = null;
        self.locate_scroll_pending = false;
        self.locate_flash_start = -1;
    }
    /// Expand ancestor directories of `locate_target` so the target remains visible
    /// across async directory refreshes.
    pub fn ensureLocateAncestorsExpanded(self: *State) !void {
        const target = self.locate_target orelse return;
        if (std.mem.lastIndexOfScalar(u8, target, '/')) |slash| {
            if (slash > 0) try self.markDirBranchExpanded(target[0..slash]);
        }
    }
    /// Switch the files view to the file tree, clear any active filter, expand all
    /// ancestor folders of `raw_rel`, and scroll/highlight `raw_rel` once present.
    pub fn locateInTree(self: *State, raw_rel: []const u8) !void {
        var trimmed = std.mem.trim(u8, raw_rel, " \t\r\n");
        while (std.mem.startsWith(u8, trimmed, "./") or std.mem.startsWith(u8, trimmed, ".\\")) {
            trimmed = trimmed[2..];
        }
        trimmed = std.mem.trim(u8, trimmed, "/\\");
        if (trimmed.len == 0) {
            self.clearLocate();
            return;
        }
        const norm = try self.allocator.dupe(u8, trimmed);
        errdefer self.allocator.free(norm);
        for (norm) |*ch| {
            if (ch.* == '\\') ch.* = '/';
        }
        self.clearLocate();
        self.locate_target = norm;
        self.locate_scroll_pending = true;
        self.locate_flash_start = -1;
        self.file_list_visible = true;
        if (self.filter.text().len > 0) try self.filter.setText("");
        try self.ensureLocateAncestorsExpanded();
    }
    pub fn hasAnyExpandedDir(self: *const State) bool {
        var it = self.loaded_dirs.keyIterator();
        while (it.next()) |k| {
            if (!self.collapsed.contains(k.*)) return true;
        }
        return false;
    }
    pub fn collapseAllDirs(self: *State) !void {
        var changed = false;
        for (self.nodes) |node| {
            if (!node.Directory or node.Path.len == 0) continue;
            if (!self.collapsed.contains(node.Path) and (self.loaded_dirs.contains(node.Path) or self.hasLoadedChildren(node.Path))) {
                const dup = try self.allocator.dupe(u8, node.Path);
                errdefer self.allocator.free(dup);
                try self.collapsed.put(self.allocator, dup, {});
                changed = true;
            }
        }
        if (changed) self.collapsed_version +%= 1;
    }
    fn clearCodeLineCache(self: *State) void {
        var it = self.code_lines.valueIterator();
        while (it.next()) |v| v.line.deinit();
        self.code_lines.clearRetainingCapacity();
        self.code_line_bytes = 0;
    }
    pub fn deinit(self: *State) void {
        const a = self.allocator;
        self.dropImageTexture();
        self.clearPendingOpen();
        self.clearTreeCtx();
        self.clearPendingDelete();
        self.clearLocate();
        self.clearCodeLineCache();
        self.code_lines.deinit(a);
        self.tree_visible.deinit(a);
        self.tree_has_children.deinit(a);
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
        self.save_ticket = null;
        self.clearPendingOpen();
        self.clearLocate();
        if (self.image_owned.len > 0) a.free(self.image_owned);
        a.free(self.path);
        a.free(self.digest);
        a.free(self.baseline);
        self.path = name;
        self.file_list_visible = false;
        self.digest = digest;
        self.workspace_revision = file.WorkspaceRevision;
        self.baseline = baseline;
        self.editor = editor;
        self.binary = file.Binary;
        self.image_owned = owned_img;
        self.image_bytes = "";
        self.language = rich.syntax.normalizeLanguage(name);
        self.markdown_preview = !file.Binary and isMarkdownPath(name);
        self.md_scroll = 0;
        self.md_scroll_anim.reset(0);
        self.painted_md_scroll = null;
        self.md_content_h = 0;
        self.md_content_w = 0;
        self.code_scroll_anim.reset(0);
        self.painted_code_scroll = null;
        self.horizontal = 0;
        self.states.clearRetainingCapacity();
        self.clearCodeLineCache();
        self.editor_version +%= 1;
        self.tree_cache_sig = 0;
    }
    /// Reload the currently open document after an external disk change without
    /// clobbering scroll position or preview mode. Returns false when the file
    /// on disk has the exact same digest (no-op).
    pub fn reloadDocumentPreservingScroll(self: *State, file: protocol.File) !bool {
        if (!std.mem.eql(u8, self.path, file.Path)) {
            try self.loadDocument(file);
            return true;
        }
        if (self.binary == file.Binary and file.Digest.len > 0 and std.mem.eql(u8, self.digest, file.Digest)) {
            return false;
        }
        const saved_list_vis = self.file_list_visible;
        const saved_md_preview = self.markdown_preview;
        const saved_code_scroll = self.editor.scroll_y;
        const saved_md_scroll = self.md_scroll;
        try self.loadDocument(file);
        self.file_list_visible = saved_list_vis;
        if (!self.binary and isMarkdownPath(self.path)) self.markdown_preview = saved_md_preview;
        const max_code_scroll = @as(f32, @floatFromInt(self.editor.lineCount())) * row_h;
        self.editor.scroll_y = std.math.clamp(saved_code_scroll, 0, max_code_scroll);
        self.code_scroll_anim.reset(self.editor.scroll_y);
        self.md_scroll = @max(@as(f32, 0), saved_md_scroll);
        self.md_scroll_anim.reset(self.md_scroll);
        return true;
    }
    /// Reset tree nodes and all folder expand/loaded caches when switching workspace scope.
    pub fn resetTree(self: *State) void {
        self.clearTreeCtx();
        self.clearPendingDelete();
        self.nodes = &.{};
        var ckeys = self.collapsed.keyIterator();
        while (ckeys.next()) |key| self.allocator.free(key.*);
        self.collapsed.clearRetainingCapacity();
        var lkeys = self.loaded_dirs.keyIterator();
        while (lkeys.next()) |key| self.allocator.free(key.*);
        self.loaded_dirs.clearRetainingCapacity();
        self.collapsed_version +%= 1;
        self.loaded_dirs_version +%= 1;
        self.tree_cache_sig = 0;
        self.tree_scroll = 0;
        self.tree_scroll_anim.reset(0);
        self.painted_tree_scroll = null;
        self.files_refreshing = false;
    }
    fn hasCollapsedAncestor(self: *const State, path: []const u8) bool {
        for (path, 0..) |ch, i| {
            if ((ch == '/' or ch == '\\') and self.collapsed.contains(path[0..i])) return true;
        }
        return false;
    }
    pub fn isDirExpanded(self: *const State, dir: []const u8) bool {
        if (dir.len == 0) return true;
        if (!self.loaded_dirs.contains(dir)) return false;
        if (self.collapsed.contains(dir)) return false;
        return !self.hasCollapsedAncestor(dir);
    }
    /// Ensure `dir` and all of its ancestor folders are marked expanded/loaded.
    pub fn markDirBranchExpanded(self: *State, dir: []const u8) !void {
        var i: usize = 0;
        while (i <= dir.len) : (i += 1) {
            const at_sep = i < dir.len and (dir[i] == '/' or dir[i] == '\\');
            const at_end = i == dir.len;
            if (!at_sep and !at_end) continue;
            const prefix = dir[0..i];
            if (prefix.len == 0) continue;
            if (self.collapsed.fetchRemove(prefix)) |old| {
                self.allocator.free(old.key);
                self.collapsed_version +%= 1;
            }
            if (!self.loaded_dirs.contains(prefix)) {
                const dup = try self.allocator.dupe(u8, prefix);
                errdefer self.allocator.free(dup);
                try self.loaded_dirs.put(self.allocator, dup, {});
                self.loaded_dirs_version +%= 1;
            }
        }
    }
    /// Collect every currently visible expanded directory that exists in `nodes`,
    /// ordered shallow-to-deep so parents are refreshed before nested subdirectories.
    pub fn collectExpandedDirs(self: *const State, a: Allocator) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        errdefer out.deinit(a);
        for (self.nodes) |node| {
            if (!node.Directory or node.Path.len == 0) continue;
            if (self.isDirExpanded(node.Path)) {
                try out.append(a, try a.dupe(u8, node.Path));
            }
        }
        std.mem.sort([]const u8, out.items, {}, struct {
            fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
                const ld = std.mem.countScalar(u8, lhs, '/') + std.mem.countScalar(u8, lhs, '\\');
                const rd = std.mem.countScalar(u8, rhs, '/') + std.mem.countScalar(u8, rhs, '\\');
                if (ld != rd) return ld < rd;
                return std.ascii.lessThanIgnoreCase(lhs, rhs);
            }
        }.lessThan);
        return out.toOwnedSlice(a);
    }
    /// Remove stale paths from `loaded_dirs` and `collapsed` that are no longer
    /// directories in `live_nodes` (e.g., deleted folders or dir->file renames).
    pub fn pruneDirStates(self: *State, live_nodes: []const protocol.FileNode) void {
        if (self.loaded_dirs.count() == 0 and self.collapsed.count() == 0) return;
        var live_dirs: std.StringHashMapUnmanaged(void) = .empty;
        defer live_dirs.deinit(self.allocator);
        for (live_nodes) |node| {
            if (node.Directory and node.Path.len > 0) {
                live_dirs.put(self.allocator, node.Path, {}) catch return;
            }
        }
        var stale: std.ArrayList([]const u8) = .empty;
        defer stale.deinit(self.allocator);
        var lit = self.loaded_dirs.keyIterator();
        while (lit.next()) |k| {
            if (live_dirs.contains(k.*)) continue;
            if (self.locate_target) |target| {
                if (pathInSubtree(target, k.*)) continue;
            }
            stale.append(self.allocator, k.*) catch {};
        }
        for (stale.items) |k| {
            if (self.loaded_dirs.fetchRemove(k)) |old| {
                self.allocator.free(old.key);
                self.loaded_dirs_version +%= 1;
            }
        }
        stale.clearRetainingCapacity();
        var cit = self.collapsed.keyIterator();
        while (cit.next()) |k| {
            if (!live_dirs.contains(k.*)) stale.append(self.allocator, k.*) catch {};
        }
        for (stale.items) |k| {
            if (self.collapsed.fetchRemove(k)) |old| {
                self.allocator.free(old.key);
                self.collapsed_version +%= 1;
            }
        }
    }
    fn pathInSubtree(path: []const u8, dir: []const u8) bool {
        if (std.mem.eql(u8, path, dir)) return true;
        return path.len > dir.len and std.mem.startsWith(u8, path, dir) and (path[dir.len] == '/' or path[dir.len] == '\\');
    }
    /// Mark `dir` (and any cached subdirs inside it) as unloaded so the next
    /// expand fetches fresh entries from disk.
    pub fn invalidateDir(self: *State, dir: []const u8) bool {
        if (dir.len == 0 or self.loaded_dirs.count() == 0) return false;
        var stale: std.ArrayList([]const u8) = .empty;
        defer stale.deinit(self.allocator);
        var lit = self.loaded_dirs.keyIterator();
        while (lit.next()) |k| {
            if (pathInSubtree(k.*, dir)) stale.append(self.allocator, k.*) catch {};
        }
        var removed = false;
        for (stale.items) |k| {
            if (self.loaded_dirs.fetchRemove(k)) |old| {
                self.allocator.free(old.key);
                self.loaded_dirs_version +%= 1;
                removed = true;
            }
        }
        return removed;
    }
    /// Evict all currently collapsed (or ancestor-collapsed) entries from `loaded_dirs`
    /// and return their paths so the caller can strip their stale cached descendants.
    pub fn invalidateCollapsedDirs(self: *State, a: Allocator) ![]const []const u8 {
        var removed: std.ArrayList([]const u8) = .empty;
        errdefer removed.deinit(a);
        if (self.loaded_dirs.count() == 0) return removed.toOwnedSlice(a);
        var stale: std.ArrayList([]const u8) = .empty;
        defer stale.deinit(self.allocator);
        var lit = self.loaded_dirs.keyIterator();
        while (lit.next()) |k| {
            if (self.collapsed.contains(k.*) or self.hasCollapsedAncestor(k.*)) {
                try stale.append(self.allocator, k.*);
            }
        }
        for (stale.items) |k| {
            if (self.loaded_dirs.fetchRemove(k)) |old| {
                defer self.allocator.free(old.key);
                try removed.append(a, try a.dupe(u8, old.key));
                self.loaded_dirs_version +%= 1;
            }
        }
        return removed.toOwnedSlice(a);
    }
    pub fn revealLines(self: *State, first: usize, last: usize) void {
        if (first == 0 or self.binary) return;
        self.markdown_preview = false;
        const limit = self.editor.lineCount() - 1;
        const start = @min(first - 1, limit);
        const end = @min(@max(first, last) - 1, limit);
        self.editor.setSelection(self.editor.lineStart(start), self.editor.lineEnd(end));
        self.editor.scroll_y = n(start) * row_h;
    }
    pub fn dirty(self: *const State) bool {
        return !self.editor.eqlText(self.baseline);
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
        self.workspace_revision = saved.WorkspaceRevision;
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
        self.collapsed_version +%= 1;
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
    fn ensureTreeCache(self: *State, a: Allocator) !void {
        const filter_text = std.mem.trim(u8, self.filter.text(), " \t");
        var h = std.hash.Wyhash.init(0x74726565);
        const ptr_val: usize = @intFromPtr(self.nodes.ptr);
        const len_val: usize = self.nodes.len;
        h.update(std.mem.asBytes(&ptr_val));
        h.update(std.mem.asBytes(&len_val));
        if (len_val > 0) {
            h.update(self.nodes[0].Path);
            h.update(self.nodes[len_val - 1].Path);
        }
        h.update(filter_text);
        h.update(std.mem.asBytes(&self.collapsed_version));
        h.update(std.mem.asBytes(&self.loaded_dirs_version));
        h.update(self.path);
        h.update(self.locate_target orelse "");
        const sig = h.final();
        if (self.tree_cache_sig == sig and self.tree_has_children.items.len == self.nodes.len) return;

        self.tree_visible.clearRetainingCapacity();
        try self.tree_has_children.resize(self.allocator, self.nodes.len);
        @memset(self.tree_has_children.items, false);
        self.tree_selected_row = null;

        // Build parent-dir set in one O(N) pass so folder expand indicators never scan O(N^2).
        var parents: std.StringHashMapUnmanaged(void) = .empty;
        for (self.nodes) |node| {
            var pos = node.Path.len;
            while (pos > 0) {
                pos -= 1;
                if (node.Path[pos] == '/' or node.Path[pos] == '\\') {
                    try parents.put(a, node.Path[0..pos], {});
                    break;
                }
            }
        }
        const active_path = self.locate_target orelse self.path;
        for (self.nodes, 0..) |node, idx| {
            if (node.Directory) {
                self.tree_has_children.items[idx] = parents.contains(node.Path);
            }
            if (self.visible(node.Path)) {
                if (active_path.len > 0 and sameTreePath(node.Path, active_path)) {
                    self.tree_selected_row = self.tree_visible.items.len;
                }
                try self.tree_visible.append(self.allocator, idx);
            }
        }
        self.tree_cache_sig = sig;
    }
    fn visible(self: *const State, path: []const u8) bool {
        const p = self.filter.parts();
        if (p[0].len + p[1].len != 0) {
            var stack: [256]u8 = undefined;
            const raw: []const u8 = if (p[1].len == 0)
                p[0]
            else if (p[0].len + p[1].len <= stack.len) blk: {
                @memcpy(stack[0..p[0].len], p[0]);
                @memcpy(stack[p[0].len .. p[0].len + p[1].len], p[1]);
                break :blk stack[0 .. p[0].len + p[1].len];
            } else p[0];
            const query = std.mem.trim(u8, raw, " \t");
            if (query.len != 0) return std.ascii.findIgnoreCase(path, query) != null;
        }
        for (path, 0..) |ch, i| if ((ch == '/' or ch == '\\') and self.collapsed.contains(path[0..i])) return false;
        return true;
    }
    fn line(self: *const State, a: Allocator, i: usize) ![]const u8 {
        return self.editor.lineSlice(i, a);
    }
    fn checkpointBounded(self: *State, c: *C, row: usize) !rich.syntax.LineState {
        const max_lines_per_frame: usize = 8192;
        const target = @min(row, self.states.items.len + max_lines_per_frame);
        if (target > self.states.items.len) {
            try self.states.ensureTotalCapacity(self.allocator, target);
            var scratch: std.ArrayList(u8) = .empty;
            defer scratch.deinit(c.temp());
            var carry: rich.syntax.LineState = if (self.states.items.len == 0) .{} else self.states.items[self.states.items.len - 1];
            while (self.states.items.len < target) {
                const ln = try self.editor.lineSliceInto(self.states.items.len, &scratch, c.temp());
                rich.syntax.advanceLineState(self.language, ln, &carry);
                self.states.appendAssumeCapacity(carry);
            }
        }
        if (self.states.items.len < row) {
            c.requestFrame();
            return .{};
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
const Window = struct {
    first: usize,
    last: usize,
    offset: f32,
    scroll_px: i32 = 0,
    snapped: f32 = 0,
    active: bool = false,
};
fn visibleRowsSmooth(c: *C, r: Rect, id: u64, count: usize, height: f32, scroll: *f32, anim: *SmoothScroll) Window {
    if (height <= 0 or !std.math.isFinite(height)) return .{ .first = 0, .last = 0, .offset = 0 };
    const max_s = @max(@as(f32, 0), n(count) * height - @max(0, r.h));
    const active = anim.step(c, id, scroll, max_s);
    const scale_f64: f64 = @max(1.0, @as(f64, c.scale));
    const scroll_px_f = @round(@as(f64, scroll.*) * scale_f64);
    const snapped: f32 = @floatCast(scroll_px_f / scale_f64);
    const first: usize = @min(count, @as(usize, @intFromFloat(@max(0, @floor(snapped / height)))));
    const last: usize = @min(count, @as(usize, @intFromFloat(@max(0, @ceil((snapped + @max(0, r.h)) / height)))));
    return .{
        .first = first,
        .last = last,
        .offset = n(first) * height - snapped,
        .scroll_px = @intFromFloat(scroll_px_f),
        .snapped = snapped,
        .active = active,
    };
}

fn attachWorkspaceScrollBlit(c: *C, first_item: usize, end_item: usize, clip_r: Rect, scroll_y_px: i32, content_key: u64) void {
    c.attachScrollBlit(first_item, end_item, clip_r, scroll_y_px, content_key, false);
}

fn expandTabsCols(a: Allocator, bytes: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, bytes, '\t') == null) return bytes;
    var out: std.ArrayList(u8) = .empty;
    var col: usize = 0;
    for (bytes) |ch| {
        if (ch == '\t') {
            const spaces = 4 - (col % 4);
            try out.appendNTimes(a, ' ', spaces);
            col += spaces;
        } else {
            try out.append(a, ch);
            col += 1;
        }
    }
    return out.items;
}

fn buildSyntaxSpans(a: Allocator, c: *C, bytes: []const u8, tokens: []const rich.syntax.Token, spec: ui.text.FontSpec) ![]const ui.text.InlineSpan {
    const p = c.palette;
    var spans: std.ArrayList(ui.text.InlineSpan) = .empty;
    var cursor: usize = 0;
    for (tokens) |tok| {
        if (tok.start > cursor) {
            const seg = try expandTabsCols(a, bytes[cursor..tok.start]);
            if (seg.len > 0) try spans.append(a, .{ .text = seg, .spec = spec, .color = p.text });
        }
        const end = @min(bytes.len, tok.start + tok.len);
        if (end > tok.start) {
            const seg = try expandTabsCols(a, bytes[tok.start..end]);
            if (seg.len > 0) {
                const col = syntaxInk(p, tok.kind);
                if (spans.items.len > 0 and spans.items[spans.items.len - 1].color != null and std.meta.eql(spans.items[spans.items.len - 1].color.?, col) and @intFromPtr(spans.items[spans.items.len - 1].text.ptr) + spans.items[spans.items.len - 1].text.len == @intFromPtr(seg.ptr)) {
                    spans.items[spans.items.len - 1].text.len += seg.len;
                } else {
                    try spans.append(a, .{ .text = seg, .spec = spec, .color = col });
                }
            }
        }
        cursor = end;
    }
    if (cursor < bytes.len) {
        const seg = try expandTabsCols(a, bytes[cursor..]);
        if (seg.len > 0) try spans.append(a, .{ .text = seg, .spec = spec, .color = p.text });
    }
    return spans.items;
}

fn getCachedCodeLine(
    c: *C,
    state: *State,
    key: usize,
    sig: u64,
    bytes: []const u8,
    tokens: []const rich.syntax.Token,
    spec: ui.text.FontSpec,
) !ui.text.ShapedLine {
    const cache = &state.code_lines;
    if (cache.getPtr(key)) |existing| {
        if (existing.sig == sig) {
            existing.touched = c.serial;
            return existing.line;
        }
    }
    const spans = try buildSyntaxSpans(c.temp(), c, bytes, tokens, spec);
    var shaped = if (spans.len > 0) try c.text.shapeInline(spans) else try c.text.shapeSingleLine("", spec);
    errdefer shaped.deinit();
    try cacheLine(state.allocator, cache, &state.code_line_bytes, key, CachedCodeLine{ .sig = sig, .line = shaped, .touched = c.serial });
    return shaped;
}

fn copyTextToClipboard(c: *C, text: []const u8) void {
    if (c.clipboard) |cb| cb.write(cb.context, text) catch {} else if (c.window) |win| win.clipboardWrite(text) catch {};
}

const DeleteModalCtx = struct {
    s: *State,
    sink: Sink,
};

fn paintDeleteConfirmContent(c: *C, r: Rect) !void {
    const ctx: *DeleteModalCtx = @ptrCast(@alignCast(c.user_data.?));
    const s = ctx.s;
    const sink = ctx.sink;
    const target = s.pending_delete_path orelse return;
    const p = c.palette;
    const inner = r.inset(.all(20));
    const badge = rect(inner.x, inner.y, 28, 28);
    try c.border(badge, 8, ui.theme.withAlpha(p.danger, if (p.dark) 0.18 else 0.12), ui.theme.withAlpha(p.danger, 0.32), 1 / c.scale);
    try c.icon(.trash_2, rect(badge.x + 6.5, badge.y + 6.5, 15, 15), p.danger);
    const title = if (s.pending_delete_is_dir)
        tr(s.ui_language, "Delete folder?", "确认删除文件夹？")
    else
        tr(s.ui_language, "Delete file?", "确认删除文件？");
    try c.labelWeight(rect(badge.right() + 10, inner.y, @max(0, inner.right() - badge.right() - 10), 28), title, 15, w.numericWeight(640), p.text, false);
    const detail = try std.fmt.allocPrint(c.temp(), "{s} · {s}", .{
        basename(target),
        tr(s.ui_language, "This permanently removes it from disk.", "此操作将从磁盘中永久删除。"),
    });
    try c.labelStyled(rect(inner.x, inner.y + 38, inner.w, 36), detail, .{ .px = 12.5, .color = p.text_muted, .ellipsis = true });
    const actions_y = inner.bottom() - w.ControlMetrics.regular;
    const half_w = @max(0, (inner.w - 8) / 2);
    const cancel_r = rect(inner.x, actions_y, half_w, w.ControlMetrics.regular);
    const del_r = rect(inner.x + half_w + 8, actions_y, half_w, w.ControlMetrics.regular);
    if ((try w.button(c, ids.delete_cancel, cancel_r, .{ .variant = .secondary, .label = tr(s.ui_language, "Cancel", "取消") })).clicked) {
        s.clearPendingDelete();
        c.requestFrame();
    } else if ((try w.button(c, ids.delete_confirm, del_r, .{ .variant = .danger, .leading = .trash_2, .label = tr(s.ui_language, "Delete", "删除") })).clicked) {
        const path_copy = try c.temp().dupe(u8, target);
        s.clearPendingDelete();
        sink.emit(.{ .delete_file = path_copy });
        c.requestFrame();
    }
}

fn paintDeleteConfirmModal(c: *C, s: *State, sink: Sink) !void {
    var open = s.pending_delete_path != null;
    const mw = @min(@as(f32, 420), @max(260, c.viewport.w - 24));
    const mh: f32 = 166;
    const modal_r = rect(c.viewport.x + (c.viewport.w - mw) / 2, c.viewport.y + (c.viewport.h - mh) / 2, mw, mh);
    var ctx = DeleteModalCtx{ .s = s, .sink = sink };
    const old_ud = c.user_data;
    c.user_data = &ctx;
    defer c.user_data = old_ud;
    const res = try w.glassModal(c, c.viewport, modal_r, .{
        .id = ids.delete_modal,
        .open = &open,
        .radius = 14,
        .dialog_material = true,
        .content = paintDeleteConfirmContent,
    });
    if (res.dismissed or !open) {
        if (s.pending_delete_path != null) {
            s.clearPendingDelete();
            c.requestFrame();
        }
    }
}

fn paintTreeContextMenu(c: *C, s: *State, sink: Sink) !void {
    if (!s.tree_ctx_open and !w.popoverMounted(c, ids.tree_ctx_menu)) return;
    const opened_now = s.tree_ctx_opened_serial == c.serial;
    const Action = enum { refresh, collapse_all, copy_path, reveal, open_external, delete_item };
    var items_buf: [6]w.RichMenuItem = undefined;
    var acts_buf: [6]Action = undefined;
    var count: usize = 0;

    items_buf[count] = .{
        .label = tr(s.ui_language, "Refresh", "刷新"),
        .icon = .refresh,
        .enabled = s.has_workspace and !s.files_refreshing,
    };
    acts_buf[count] = .refresh;
    count += 1;

    if (s.tree_ctx_path) |_| {
        items_buf[count] = .{ .label = tr(s.ui_language, "Copy path", "复制路径"), .icon = .copy, .separator_before = true };
        acts_buf[count] = .copy_path;
        count += 1;

        items_buf[count] = .{ .label = tr(s.ui_language, "Reveal in folder", "在文件夹中显示"), .icon = .folder_open };
        acts_buf[count] = .reveal;
        count += 1;

        if (!s.tree_ctx_is_dir) {
            items_buf[count] = .{ .label = tr(s.ui_language, "Open externally", "使用外部应用打开"), .icon = .external_link };
            acts_buf[count] = .open_external;
            count += 1;
        }

        items_buf[count] = .{
            .label = if (s.tree_ctx_is_dir)
                tr(s.ui_language, "Delete folder", "删除文件夹")
            else
                tr(s.ui_language, "Delete", "删除"),
            .icon = .trash_2,
            .danger = true,
            .separator_before = true,
        };
        acts_buf[count] = .delete_item;
        count += 1;
    } else {
        items_buf[count] = .{
            .label = tr(s.ui_language, "Collapse all", "全部折叠"),
            .icon = .chevron_right,
            .enabled = s.hasAnyExpandedDir(),
            .separator_before = true,
        };
        acts_buf[count] = .collapse_all;
        count += 1;
    }

    const pick = try w.richContextMenu(c, ids.tree_ctx_menu, s.tree_ctx_anchor, items_buf[0..count], &s.tree_ctx_open, .{
        .min_width = 176,
        .opened_this_frame = opened_now,
    });
    if (pick.changed and pick.index < count) {
        switch (acts_buf[pick.index]) {
            .refresh => {
                sink.emit(.refresh_files);
                c.requestFrame();
            },
            .collapse_all => {
                try s.collapseAllDirs();
                c.requestFrame();
            },
            .copy_path => if (s.tree_ctx_path) |path| copyTextToClipboard(c, path),
            .reveal => if (s.tree_ctx_path) |path| {
                sink.emit(.{ .reveal_file = try c.temp().dupe(u8, path) });
            },
            .open_external => if (s.tree_ctx_path) |path| {
                sink.emit(.{ .open_external_file = try c.temp().dupe(u8, path) });
            },
            .delete_item => if (s.tree_ctx_path) |path| {
                const copy = try c.temp().dupe(u8, path);
                try s.setPendingDelete(copy, s.tree_ctx_is_dir);
                c.requestFrame();
            },
        }
    }
}

fn paintTree(c: *C, r: Rect, s: *State, sink: Sink, nav_settled: bool) !void {
    const p = c.palette;
    const inset = r.inset(.all(6));
    const refresh_size: f32 = w.ControlMetrics.compact;
    const refresh_gap: f32 = w.ControlMetrics.glass_gap;
    const show_refresh = inset.w >= refresh_size + refresh_gap + 40;
    const filter_w = if (show_refresh) @max(0, inset.w - refresh_size - refresh_gap) else inset.w;
    const filter_rect = rect(inset.x, inset.y, filter_w, refresh_size);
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
            s.tree_scroll_anim.reset(0);
            c.requestFrame();
        }
    }
    const refresh_first = c.scene.items.items.len;
    if (show_refresh) {
        const refresh_rect = rect(inset.right() - refresh_size, inset.y, refresh_size, refresh_size);
        if ((try w.iconButton(c, ids.tree_refresh, refresh_rect, .refresh, .{
            .tooltip = tr(s.ui_language, "Refresh", "刷新"),
            .disabled = !s.has_workspace or s.files_refreshing,
        })).clicked) {
            sink.emit(.refresh_files);
        }
    }
    if (result.changed) {
        s.tree_scroll = 0;
        s.tree_scroll_anim.reset(0);
    }
    const list_top = filter_rect.bottom() + 5;
    const progress_first = c.scene.items.items.len;
    if (s.files_refreshing) {
        // Use the existing gap. A transient refresh must not move the
        // scroll viewport or invalidate the whole retained tree layer.
        const bar = rect(r.x, list_top - 3, r.w, 2);
        try c.box(bar, 1, ui.theme.withAlpha(p.accent, if (p.dark) 0.14 else 0.08));
        if (c.paused()) {
            try c.box(rect(bar.x + bar.w * 0.33, bar.y, bar.w * 0.34, 2), 1, ui.theme.withAlpha(p.accent, 0.45));
        } else {
            const t: f32 = @floatCast(@mod(c.now, 1.4) / 1.4);
            const phase = t * t * (3 - 2 * t);
            const bw = @max(48, bar.w * 0.3);
            const x = bar.x - bw * 0.6 + phase * (bar.w + bw * 1.2);
            const segment = rect(x, bar.y, bw, 2).intersect(bar);
            if (segment.w > 0.5) {
                const q = c.pixels(segment);
                try c.scene.gradient(q, c.scale, false, .{ q[0], 0, q[0] + q[2], 0 }, &.{
                    .{ .at = 0, .color = ui.theme.withAlpha(p.accent, 0) },
                    .{ .at = 0.5, .color = ui.theme.withAlpha(p.accent, 0.55) },
                    .{ .at = 1, .color = ui.theme.withAlpha(p.accent, 0) },
                });
            }
            if (!bar.intersect(c.layer.clip).isEmpty()) c.animateAmbient();
        }
    }
    c.scene.markFileRefresh(refresh_first, progress_first);
    const list = rect(r.x, list_top, r.w, @max(0, r.bottom() - list_top));
    if (list.isEmpty()) {
        try paintTreeContextMenu(c, s, sink);
        try paintDeleteConfirmModal(c, s, sink);
        return;
    }
    {
        const scope = try Scope.begin(c, list, ids.tree);
        defer scope.end(c);
        try c.region(ids.tree, list, false, .default);
        if (c.contextClick(ids.tree)) |pt| {
            try s.setTreeCtxTarget(null, false);
            s.tree_ctx_anchor = rect(pt.x, pt.y, 1, 1);
            s.tree_ctx_open = true;
            s.tree_ctx_opened_serial = c.serial;
            c.requestFrame();
        }
        try s.ensureTreeCache(c.temp());
        const nodes = s.tree_visible.items;
        if (nodes.len == 0) {
            const empty_label = if (s.filter.text().len != 0)
                tr(s.ui_language, "No matching files", "没有匹配的文件")
            else if (s.files_refreshing)
                tr(s.ui_language, "Loading files…", "正在加载文件…")
            else
                tr(s.ui_language, "No files", "暂无文件");
            try c.label(list, empty_label, 12, p.text_subtle, true);
        } else {
            const row_pitch: f32 = 30;
            if (s.locate_target != null and s.locate_scroll_pending) {
                if (s.tree_selected_row) |row_i| {
                    const max_s = @max(@as(f32, 0), n(nodes.len) * row_pitch - @max(0, list.h));
                    const centered = std.math.clamp(n(row_i) * row_pitch - @max(0, list.h - row_pitch) * 0.5, 0, max_s);
                    s.tree_scroll = centered;
                    s.tree_scroll_anim.reset(centered);
                    s.locate_scroll_pending = false;
                    s.locate_flash_start = if (c.scheduler.reduce_motion or c.instant_transition or c.paused()) -1 else c.now;
                    c.requestFrame();
                }
            }
            var locate_pulse: f32 = 0;
            if (s.locate_target != null and s.locate_flash_start >= 0) {
                const elapsed = c.now - s.locate_flash_start;
                if (elapsed >= 0 and elapsed < 0.95 and !c.scheduler.reduce_motion and !c.paused()) {
                    const u: f32 = @floatCast(1.0 - elapsed / 0.95);
                    locate_pulse = u * u;
                    c.animate();
                } else {
                    s.locate_flash_start = -1;
                }
            }
            const range = visibleRowsSmooth(c, list, ids.tree, nodes.len, row_pitch, &s.tree_scroll, &s.tree_scroll_anim);
            const scroll_changed = s.painted_tree_scroll != null and s.painted_tree_scroll.? != range.snapped;
            s.painted_tree_scroll = range.snapped;
            const tree_scrub_id = w.childId(ids.tree, 902);
            var tree_scrub = ui.liquid.ScrubState{};
            if (!s.tree_ctx_open and s.pending_delete_path == null and c.layout.focus_trap == null) {
                var want_tree_scrub = c.pressed != null or ui.liquid.scrubActive(c, tree_scrub_id);
                if (!want_tree_scrub) {
                    for (c.events.items) |ev| {
                        switch (ev.input) {
                            .down, .move, .up, .blur => {
                                want_tree_scrub = true;
                                break;
                            },
                            else => {},
                        }
                    }
                }
                if (want_tree_scrub) {
                    var tree_items: std.ArrayList(ui.liquid.ScrubItem) = .empty;
                    for (nodes, 0..) |node_idx, row_i| {
                        const nd = s.nodes[node_idx];
                        if (nd.Directory) continue;
                        const rid = std.hash.Wyhash.hash(ids.tree, nd.Path);
                        try tree_items.append(c.temp(), .{
                            .id = rid,
                            .key = rid,
                            .index = row_i,
                            .doc_y = n(row_i) * row_pitch,
                            .h = row_pitch - 1,
                        });
                    }
                    const max_tree_scroll = @max(@as(f32, 0), n(nodes.len) * row_pitch - list.h);
                    tree_scrub = try ui.liquid.scrubList(c, tree_scrub_id, tree_items.items, .{
                        .viewport = list,
                        .scroll_y = range.snapped,
                        .max_scroll = max_tree_scroll,
                        .active_index = s.tree_selected_row,
                    });
                    if (tree_scrub.auto_scroll_dy != 0) {
                        s.tree_scroll = std.math.clamp(s.tree_scroll + tree_scrub.auto_scroll_dy, 0, max_tree_scroll);
                    }
                    if (tree_scrub.commit_index) |ci| {
                        if (ci < nodes.len) {
                            const nd = s.nodes[nodes[ci]];
                            if (!nd.Directory) {
                                s.tree_selected_row = ci;
                                s.clearLocate();
                                sink.emit(.{ .open_file = nd.Path });
                                c.requestFrame();
                            }
                        }
                    }
                }
            }
            const suppress_hover = (range.active and c.pressed == null) or tree_scrub.active();
            const tree_first = c.scene.items.items.len;
            const vis_slice = nodes[range.first..range.last];
            const active_path = s.locate_target orelse s.path;

            const IconTask = struct {
                path: []const u8,
                dir: bool,
                opened: bool,
                mark: Rect,
            };
            const icon_tasks = try c.temp().alloc(IconTask, vis_slice.len);
            var icon_count: usize = 0;
            var row_hovered: u64 = 0;
            var row_focused: u64 = 0;

            // Pass 1: hit regions, hover fills, folder chevrons, and filename labels (batched in mask atlas).
            for (vis_slice, 0..) |index, i| {
                const first = c.scene.items.items.len;
                defer if (ui.gpu.tracks_drawables) c.scene.markListRow(first, n(range.first + i) * row_pitch * c.scale);
                const node = s.nodes[index];
                const item = rect(list.x + 4, list.y + range.offset + n(i) * row_pitch, list.w - 8, row_pitch - 1);
                const row_id = std.hash.Wyhash.hash(ids.tree, node.Path);
                const cp_id = w.childId(row_id, 77);
                const hit = try c.control(row_id, item, true);
                const selected = active_path.len > 0 and State.sameTreePath(node.Path, active_path);
                const is_located = s.locate_target != null and State.sameTreePath(node.Path, s.locate_target.?);
                const ctx_target = s.tree_ctx_open and s.tree_ctx_path != null and std.mem.eql(u8, s.tree_ctx_path.?, node.Path);
                const row_hot = !suppress_hover and (hit.hovered or c.hovered == cp_id);
                if (row_hot) row_hovered = row_id;
                if (hit.focused) row_focused = row_id;
                if (ctx_target) {
                    try c.border(item, 8, ui.glass.glassHoverBg(p), ui.theme.withAlpha(p.accent, 0.45), 1);
                } else if (is_located and locate_pulse > 0.005) {
                    const fill_a: f32 = (if (p.dark) @as(f32, 0.22) else 0.16) * locate_pulse;
                    const edge_a: f32 = (if (p.dark) @as(f32, 0.68) else 0.52) * locate_pulse;
                    try c.border(item, 8, ui.theme.withAlpha(p.accent, fill_a), ui.theme.withAlpha(p.accent, edge_a), 1 / c.scale);
                } else if (!selected and row_hot) {
                    const hover_start = c.scene.items.items.len;
                    try c.box(item, 8, ui.glass.glassHoverBg(p));
                    c.scene.markFileOverlay(hover_start, false);
                }
                if (c.contextClick(row_id) orelse c.contextClick(cp_id)) |pt| {
                    try s.setTreeCtxTarget(node.Path, node.Directory);
                    s.tree_ctx_anchor = rect(pt.x, pt.y, 1, 1);
                    s.tree_ctx_open = true;
                    s.tree_ctx_opened_serial = c.serial;
                    c.requestFrame();
                }
                if (hit.clicked and !tree_scrub.consumed_click) {
                    if (node.Directory) {
                        if (!s.tree_has_children.items[index] and !s.loaded_dirs.contains(node.Path)) {
                            if (s.collapsed.fetchRemove(node.Path)) |old| {
                                s.allocator.free(old.key);
                                s.collapsed_version +%= 1;
                            }
                            const kdup = try s.allocator.dupe(u8, node.Path);
                            errdefer s.allocator.free(kdup);
                            try s.loaded_dirs.put(s.allocator, kdup, {});
                            s.loaded_dirs_version +%= 1;
                            sink.emit(.{ .open_dir = node.Path });
                        } else {
                            _ = try s.toggleFolder(node.Path);
                        }
                    } else {
                        s.clearLocate();
                        sink.emit(.{ .open_file = node.Path });
                    }
                    c.requestFrame();
                }
                const depth = std.mem.countScalar(u8, node.Path, '/') + std.mem.countScalar(u8, node.Path, '\\');
                const x = item.x + @min(item.w * 0.5, 4 + 12 * n(depth));
                const opened = node.Directory and !s.collapsed.contains(node.Path) and (s.tree_has_children.items[index] or s.loaded_dirs.contains(node.Path));
                if (node.Directory) try c.icon(if (opened) .chevron_down else .chevron_right, rect(x, item.y + 8.5, 12, 12), p.icon_muted);
                icon_tasks[icon_count] = .{ .path = node.Path, .dir = node.Directory, .opened = opened, .mark = rect(x + 14, item.y + 7, 15, 15) };
                icon_count += 1;
                const trail_w: f32 = if (row_hot) 26 else 4;
                try c.labelStyled(rect(x + 34, item.y, @max(0, item.right() - x - 34 - trail_w), item.h), if (node.Name.len > 0) node.Name else basename(node.Path), .{ .px = 12.5, .weight = if (node.Directory) w.numericWeight(520) else w.numericWeight(440), .color = p.text, .ellipsis = true });
                if (row_hot) {
                    const copy_start = c.scene.items.items.len;
                    const cpr = rect(item.right() - 24, item.y + 3.5, 22, 22);
                    const cph = try w.iconButton(c, cp_id, cpr, .copy, .{ .tooltip = tr(s.ui_language, "Copy path", "复制路径") });
                    c.scene.markFileOverlay(copy_start, true);
                    if (cph.clicked) copyTextToClipboard(c, node.Path);
                }
            }
            // Pass 2: file & folder color icons batched together (prevents alternating mask/color draw splits).
            for (icon_tasks[0..icon_count], 0..) |task, i| {
                const first = c.scene.items.items.len;
                defer if (ui.gpu.tracks_drawables) c.scene.markListRow(first, n(range.first + i) * row_pitch * c.scale);
                if (task.dir) {
                    try c.icons.drawFileIcon(c.scene, if (task.opened) .file_folder_open else .file_folder, task.mark, &c.palette, c.scale);
                } else {
                    try c.fileIcon(task.path, task.mark);
                }
            }
            var pill_animating = tree_scrub.active();
            const tree_has_bud = tree_scrub.bud_amount > 0.01 and tree_scrub.bud_index != null and !tree_scrub.dragging;
            if (tree_scrub.dragging) {
                const drag_key: u64 = if (tree_scrub.preview_index) |pi|
                    (if (pi < nodes.len) std.hash.Wyhash.hash(ids.tree, s.nodes[nodes[pi]].Path) else std.hash.Wyhash.hash(ids.tree, active_path))
                else
                    std.hash.Wyhash.hash(ids.tree, active_path);
                const target_pill = rect(4, tree_scrub.drag_doc_y.?, list.w - 8, @max(10, tree_scrub.drag_h));
                var pill_motion = try ui.liquid.travel(c, w.childId(ids.tree, 901), drag_key, target_pill, .{
                    .horizontal = false,
                    .squeeze = 0.06,
                    .held = true,
                    .dragging = true,
                    .list_pill = true,
                });
                pill_motion.rest_alpha = tree_scrub.rest_alpha;
                var pill = pill_motion.bounds;
                pill.x += list.x;
                pill.y += list.y - range.snapped;
                if (!pill.intersect(list).isEmpty()) {
                    const before_pill = c.scene.items.items.len;
                    try pill_motion.paint(c, pill, 7, 1);
                    const slice = c.scene.items.items[tree_first..];
                    std.mem.rotate(@TypeOf(slice[0]), slice, before_pill - tree_first);
                    _ = c.refraction.markInk(c.scene, c.scene.items.items.len);
                }
            } else if (s.tree_selected_row) |row_i| {
                const target_pill = rect(4, n(row_i) * row_pitch, list.w - 8, row_pitch - 1);
                const target_key = if (row_i < nodes.len) std.hash.Wyhash.hash(ids.tree, s.nodes[nodes[row_i]].Path) else std.hash.Wyhash.hash(ids.tree, active_path);
                var pill_motion = try ui.liquid.travel(c, w.childId(ids.tree, 901), target_key, target_pill, .{
                    .horizontal = false,
                    .squeeze = 0.06,
                    .keyboard = c.focus_visible,
                    .held = tree_scrub.held,
                    .dragging = false,
                    .list_pill = true,
                });
                pill_motion.rest_alpha = tree_scrub.rest_alpha;
                if (tree_has_bud) {
                    pill_motion.bud_bounds = rect(list.x + 4, list.y + tree_scrub.bud_doc_y - range.snapped, list.w - 8, tree_scrub.bud_h);
                    pill_motion.bud_amount = tree_scrub.bud_amount;
                }
                var pill = pill_motion.bounds;
                if (@abs(pill.y - target_pill.y) > 0.5 or @abs(pill.h - target_pill.h) > 0.5) pill_animating = true;
                pill.x += list.x;
                pill.y += list.y - range.snapped;
                if (!pill.intersect(list).isEmpty() or tree_has_bud) {
                    const before_pill = c.scene.items.items.len;
                    try pill_motion.paint(c, pill, 7, 1);
                    const slice = c.scene.items.items[tree_first..];
                    std.mem.rotate(@TypeOf(slice[0]), slice, before_pill - tree_first);
                    _ = c.refraction.markInk(c.scene, c.scene.items.items.len);
                }
            }
            const tree_end = c.scene.items.items.len;
            if ((range.active or scroll_changed) and nav_settled and !pill_animating and locate_pulse <= 0.005) {
                var kh = std.hash.Wyhash.init(0x7472626c);
                kh.update(std.mem.asBytes(&s.tree_cache_sig));
                kh.update(std.mem.asBytes(&c.scale));
                kh.update(std.mem.asBytes(&p.dark));
                kh.update(std.mem.asBytes(&p.preset));
                kh.update(std.mem.asBytes(&p.glass_level));
                kh.update(std.mem.asBytes(&row_hovered));
                kh.update(std.mem.asBytes(&row_focused));
                attachWorkspaceScrollBlit(c, tree_first, tree_end, list, range.scroll_px, kh.final());
            }
        }
    }
    try paintTreeContextMenu(c, s, sink);
    try paintDeleteConfirmModal(c, s, sink);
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
    if (s.preview_page == null and s.save_ticket == null and s.dirty()) sink.emit(.{ .save_file = .{ .path = s.path, .text = s.editor.text(), .digest = s.digest } });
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
    if (s.preview_page != null) switch (code) {
        .a, .c, .left, .right, .up, .down, .home, .end => {},
        else => return false,
    };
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
    var l = try shape(c, try s.line(c.temp(), target));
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
            .text => |bytes| if (s.preview_page == null and e.composition() == null) {
                had_interaction = true;
                try e.insertText(bytes);
                changed = true;
            },
            .preedit => |v| if (s.preview_page == null) {
                had_interaction = true;
                try e.imeUpdate(v.bytes, v.caret);
            },
            .commit => |bytes| if (s.preview_page == null) {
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
            s.clearCodeLineCache();
            s.editor_version +%= 1;
            follow = true;
        }
    };
    if (c.layout.focused != ids.editor) e.imeCancel();
    if (follow) {
        const i = e.offsetToLine(e.caret);
        const y = n(i) * row_h;
        e.scroll_y = std.math.clamp(e.scroll_y, @max(0, y + row_h - r.h), @max(y, y + row_h - r.h));
        var l = try shape(c, try s.line(c.temp(), i));
        defer l.deinit();
        const x = l.xForCaretIndex(0, e.caret - e.lineStart(i)) / c.scale;
        s.horizontal = std.math.clamp(s.horizontal, @max(0, x - @max(0, r.w - gutter - 3)), x);
    }
    return had_interaction;
}

fn hashCodeLineSig(ver: u64, carry: rich.syntax.LineState, scale_q: i32, theme: u32) u64 {
    var h = std.hash.Wyhash.init(0x636f6465);
    std.hash.autoHash(&h, ver);
    std.hash.autoHash(&h, scale_q);
    std.hash.autoHash(&h, theme);
    carry.hash(&h);
    return h.final();
}

fn codePane(c: *C, r: Rect, s: *State, sink: Sink, nav_settled: bool) !void {
    if (r.isEmpty()) return;
    const p = c.palette;
    const scope = try Scope.begin(c, r, ids.editor);
    defer scope.end(c);
    try c.region(ids.editor, r, true, .text);
    const had_interaction = try editorInput(c, r, s, sink);
    try c.box(r, 0, p.code_bg);
    const code = rect(r.x + gutter, r.y, r.w - gutter, r.h);
    const e = &s.editor;
    const editor_focused = c.layout.focused == ids.editor;
    const show_caret = s.preview_page == null and try c.caretBlink(ids.editor, editor_focused, e.caret, had_interaction, e.composition() != null);
    const rows = visibleRowsSmooth(c, r, ids.editor, e.lineCount(), row_h, &e.scroll_y, &s.code_scroll_anim);
    const scroll_changed = s.painted_code_scroll != null and s.painted_code_scroll.? != rows.snapped;
    s.painted_code_scroll = rows.snapped;
    const rows_first = c.scene.items.items.len;

    // Pass 1: emit all visible line numbers using cached glyph digits (zero HarfBuzz calls per frame).
    for (rows.first..rows.last) |i| {
        const y = r.y + rows.offset + n(i - rows.first) * row_h;
        var number: [24]u8 = undefined;
        try s.gutter_digits.emitAscii(c, rect(r.x, y, gutter - 8, row_h), try std.fmt.bufPrint(&number, "{d}", .{i + 1}), 11, false, .center, p.text_subtle);
    }

    // Pass 2: push code column clip ONCE for all visible code lines (collapses 43+ clips to 1).
    if (!code.isEmpty()) {
        const code_scope = try Scope.begin(c, code, ids.editor);
        defer code_scope.end(c);
        const x = (code.x - s.horizontal) * c.scale;
        const spec: ui.text.FontSpec = .{ .mono = true, .px = 13 * c.scale };
        const scale_q: i32 = @intFromFloat(@round(c.scale * 16));
        const theme_flags: u32 = (@as(u32, @intFromBool(p.dark)) << 0) | (@as(u32, @backingInt(p.preset)) << 1);
        const sel_range = e.selectionRange();
        const has_sel = e.hasSelection();
        const caret_line: ?usize = if (editor_focused) e.offsetToLine(e.caret) else null;
        var carry = try s.checkpointBounded(c, rows.first);
        for (rows.first..rows.last) |i| {
            const y = r.y + rows.offset + n(i - rows.first) * row_h;
            const bytes = try s.line(c.temp(), i);
            const start = e.lineStart(i);
            const line_has_sel = has_sel and sel_range.end > start and sel_range.start <= e.lineEnd(i);
            const line_has_caret = caret_line != null and caret_line.? == i;
            const carry_before = carry;
            if (!line_has_sel and !line_has_caret and i < s.states.items.len) {
                // Fast cached path: carry state after line i is already known and syntax line can be reused.
                carry = s.states.items[i];
                const line_sig = hashCodeLineSig(s.editor_version, carry_before, scale_q, theme_flags);
                if (s.code_lines.getPtr(i)) |existing| {
                    if (existing.sig == line_sig) {
                        existing.touched = c.serial;
                        const baseline = (y + row_h / 2) * c.scale + (existing.line.ascent - existing.line.descent) / 2;
                        try existing.line.emit(c.scene, x, baseline, p.text);
                        continue;
                    }
                }
                var tmp_carry = carry_before;
                const tokens = try rich.syntax.tokenizeLine(c.temp(), s.language, bytes, &tmp_carry);
                const shaped = try getCachedCodeLine(c, s, i, line_sig, bytes, tokens, spec);
                const baseline = (y + row_h / 2) * c.scale + (shaped.ascent - shaped.descent) / 2;
                try shaped.emit(c.scene, x, baseline, p.text);
                continue;
            }
            const tokens = try rich.syntax.tokenizeLine(c.temp(), s.language, bytes, &carry);
            if (i == s.states.items.len) try s.states.append(s.allocator, carry);
            if (!line_has_sel and !line_has_caret) {
                const line_sig = hashCodeLineSig(s.editor_version, carry_before, scale_q, theme_flags);
                const shaped = try getCachedCodeLine(c, s, i, line_sig, bytes, tokens, spec);
                const baseline = (y + row_h / 2) * c.scale + (shaped.ascent - shaped.descent) / 2;
                try shaped.emit(c.scene, x, baseline, p.text);
                continue;
            }
            var l = try shape(c, bytes);
            defer l.deinit();
            const top = (y + row_h / 2) * c.scale - l.line_height / 2;
            if (line_has_sel) {
                const left = l.xForCaretIndex(0, sel_range.start -| start);
                const right = l.xForCaretIndex(0, sel_range.end -| start);
                try c.scene.box(.{ x + left, y * c.scale, @max(c.scale, right - left), row_h * c.scale }, 0, p.selection_bg);
            }
            try coloredLine(c, l, x, top, tokens, code);
            if (line_has_caret) {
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
                if (show_caret and (e.composition() != null or !has_sel)) {
                    try c.scene.box(caret, 0, p.accent);
                }
            }
        }
    }
    const rows_end = c.scene.items.items.len;
    try c.box(rect(code.x - 6, r.y, 1, r.h), 0, p.code_border);
    if ((rows.active or scroll_changed) and nav_settled and !editor_focused and !e.hasSelection()) {
        var kh = std.hash.Wyhash.init(0x636f626c);
        kh.update(std.mem.asBytes(&s.editor_version));
        kh.update(std.mem.asBytes(&s.horizontal));
        kh.update(std.mem.asBytes(&c.scale));
        kh.update(std.mem.asBytes(&p.dark));
        kh.update(std.mem.asBytes(&p.preset));
        kh.update(std.mem.asBytes(&p.glass_level));
        attachWorkspaceScrollBlit(c, rows_first, rows_end, r, rows.scroll_px, kh.final());
    }
    const ed_mem = try c.memory(ids.editor);
    var ctx_open = ed_mem.ctx_menu_open;
    const ctx_x = ed_mem.ctx_menu_x;
    const ctx_y = ed_mem.ctx_menu_y;
    const opened_now = ed_mem.ctx_menu_opened_serial == c.serial;
    const menu_out = try w.paintEditContextMenu(c, w.childId(ids.editor, 0xCE71), rect(ctx_x, ctx_y, 1, 1), e, s.preview_page != null, &ctx_open, opened_now);
    if (menu_out.changed) {
        s.states.clearRetainingCapacity();
        s.clearCodeLineCache();
        s.editor_version +%= 1;
    }
    (try c.memory(ids.editor)).ctx_menu_open = ctx_open;
}

fn paintMarkdownPane(c: *C, r: Rect, s: *State, nav_settled: bool) !void {
    if (r.isEmpty()) return;
    const p = c.palette;
    try c.box(r, 0, p.canvas);
    const scope = try Scope.begin(c, r, ids.md_scroll);
    defer scope.end(c);
    try c.region(ids.md_scroll, r, false, .default);
    const area = r.inset(.{ .top = 20, .right = 24, .bottom = 36, .left = 24 });
    const doc = try s.md_cache.ensureForThemeVersioned(s.editor.text(), p.dark, s.editor_version);
    if (doc.blocks.len == 0) {
        s.md_scroll = 0;
        s.md_scroll_anim.reset(0);
        s.md_content_h = 0;
        s.md_content_w = area.w;
        try c.label(rect(area.x, area.y, area.w, 20), tr(s.ui_language, "Empty document", "空文档"), 12.5, p.text_subtle, false);
        return;
    }
    const known_max: ?f32 = if (s.md_content_h > 0 and @abs(s.md_content_w - area.w) < 0.5)
        @max(@as(f32, 0), s.md_content_h - area.h)
    else
        null;
    const md_active = s.md_scroll_anim.step(c, ids.md_scroll, &s.md_scroll, known_max);
    const scale_f64: f64 = @max(1.0, @as(f64, c.scale));
    const scroll_px_f = @round(@as(f64, s.md_scroll) * scale_f64);
    const painted_scroll: f32 = @floatCast(scroll_px_f / scale_f64);
    const scroll_changed = s.painted_md_scroll != null and s.painted_md_scroll.? != painted_scroll;
    s.painted_md_scroll = painted_scroll;
    const first_item = c.scene.items.items.len;
    const first_clip = c.scene.clips.items.len;
    const content_h = try s.md_cache.paintCachedClipped(c, area, r, area.y - painted_scroll, s.editor.text(), s.editor_version, s.ui_language, s.diagrams, s.images, s.path);
    const max_scroll = @max(0, content_h - area.h);
    s.md_content_h = content_h;
    s.md_content_w = area.w;
    var clamped_now = false;
    if (s.md_scroll > max_scroll) {
        const dy = (painted_scroll - max_scroll) * c.scale;
        if (@abs(dy) > 0.01) c.scene.applyPoseAndOpacity(first_item, first_clip, 0, dy, 1, 1, 0, 0, 1);
        s.md_scroll = max_scroll;
        s.md_scroll_anim.reset(max_scroll);
        clamped_now = true;
        c.requestFrame();
    }
    const md_end = c.scene.items.items.len;
    if ((md_active or scroll_changed) and nav_settled and !clamped_now) {
        var kh = std.hash.Wyhash.init(0x6d64626c);
        kh.update(std.mem.asBytes(&s.md_cache.layout_sig));
        kh.update(std.mem.asBytes(&c.scale));
        kh.update(std.mem.asBytes(&p.dark));
        kh.update(std.mem.asBytes(&p.preset));
        kh.update(std.mem.asBytes(&p.glass_level));
        attachWorkspaceScrollBlit(c, first_item, md_end, r, @intFromFloat(scroll_px_f), kh.final());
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
    var decoded = rich.image_decode.decodeToFit(s.allocator, raw, 1600, 1600, null) catch return;
    defer decoded.deinit(s.allocator);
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
    try c.divider(rect(bar.x, bar.y, bar.w, 1));
    var dim_buf: [64]u8 = undefined;
    const dim_str = if (s.image_tex_w > 0 and s.image_tex_h > 0)
        try std.fmt.bufPrint(&dim_buf, "{d} × {d} px", .{ s.image_tex_w, s.image_tex_h })
    else
        tr(s.ui_language, "Image file", "图片文件");
    try c.labelStyled(rect(bar.x + 12, bar.y, @max(0, bar.w - 252), bar.h), dim_str, .{ .px = 12, .color = p.text_muted, .tnum = true, .ellipsis = true });
    const open_r = rect(bar.right() - 128, bar.y + 7, 120, 28);
    if ((try w.button(c, ids.image_open_ext, open_r, .{ .variant = .primary, .leading = .external_link, .label = tr(s.ui_language, "Open", "外部打开") })).clicked)
        sink.emit(.{ .open_external_file = s.path });
    const rev_r = rect(open_r.x - 8 - 102, bar.y + 7, 102, 28);
    if ((try w.button(c, ids.image_reveal, rev_r, .{ .variant = .secondary, .leading = .folder_open, .label = tr(s.ui_language, "Reveal", "显示位置") })).clicked)
        sink.emit(.{ .reveal_file = s.path });
}

fn backButton(c: *C, bar: Rect, id: u64, lang: ws.Language) !bool {
    const width: f32 = if (lang == .zh_CN) 94 else 72;
    const bh: f32 = w.ControlMetrics.compact;
    return (try w.button(c, id, rect(bar.x + 6, bar.y + (bar.h - bh) * 0.5, width, bh), .{
        .variant = .ghost,
        .leading = .arrow_left,
        .label = tr(lang, "Back", "返回列表"),
    })).clicked;
}

fn paintBreadcrumbHeader(c: *C, bar: Rect, s: *State, sink: Sink, compact: bool) !void {
    const p = c.palette;
    try c.box(bar, 0, ui.theme.withAlpha(p.toolbar, ui.theme.glassTint(0.44, p.glass_level)));
    try c.divider(rect(bar.x, bar.bottom() - 1, bar.w, 1));
    var right_edge = bar.right() - 6;
    const icon_only = compact and bar.w < 480;
    const btn_y = bar.y + (bar.h - 26) / 2;
    if (!s.binary and s.preview_page == null) {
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
    if (!s.binary and isMarkdownPath(s.path) and (s.preview_page == null or !s.preview_page.?.hex)) {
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

    if (s.preview_page) |page| {
        const close = rect(bar.x + 6, btn_y, 26, 26);
        if ((try w.iconButton(c, ids.files_back, close, .arrow_left, .{ .tooltip = tr(s.ui_language, "Close preview", "关闭预览") })).clicked) {
            s.file_list_visible = true;
            c.requestFrame();
        }
        const kind = if (page.hex) tr(s.ui_language, "Hex", "十六进制") else tr(s.ui_language, "Read only", "只读");
        const tag_w: f32 = (try c.text.measure(kind, .{ .px = 11.5 * c.scale }, 0)).width / c.scale + 14;
        const tag = rect(close.right() + 4, bar.y + 10, tag_w, 20);
        try c.box(tag, 6, p.surface_hover);
        try c.label(tag, kind, 11.5, p.text_muted, true);
        const name = rect(tag.right() + 8, bar.y, @max(0, right_edge - tag.right() - 10), bar.h);
        if (!name.isEmpty()) {
            try c.labelWeight(name, basename(s.path), 13, .medium, p.text, false);
            if (c.layout.focus_trap == null and name.contains(c.pointer)) try w.tooltip(c, name, s.path);
        }
        return;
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
                try s.markDirBranchExpanded(prefix);
                sink.emit(.{ .open_dir = prefix });
                c.requestFrame();
            }
            x += seg_w + 1;
        }
        seg_idx += 1;
    }
}

fn paintUnsavedContent(c: *C, r: Rect) !void {
    const ctx: *DeleteModalCtx = @ptrCast(@alignCast(c.user_data.?));
    const s = ctx.s;
    const sink = ctx.sink;
    const target = s.pending_open_path orelse return;
    const p = c.palette;
    const inner = r.inset(.all(20));
    const badge = rect(inner.x, inner.y, 28, 28);
    try c.border(badge, 8, ui.theme.withAlpha(p.warning, if (p.dark) 0.18 else 0.12), ui.theme.withAlpha(p.warning, 0.34), 1 / c.scale);
    try c.icon(.alert_triangle, rect(badge.x + 6.5, badge.y + 6.5, 15, 15), p.warning);
    try c.labelWeight(rect(badge.right() + 10, inner.y, @max(0, inner.right() - badge.right() - 10), 28), tr(s.ui_language, "Unsaved changes", "存在未保存的更改"), 15, w.numericWeight(640), p.text, false);
    const msg = try std.fmt.allocPrint(c.temp(), "{s} {s}", .{
        tr(s.ui_language, "Save changes before leaving", "切换文件前是否保存当前更改："),
        basename(s.path),
    });
    try c.labelStyled(rect(inner.x, inner.y + 38, inner.w, 38), msg, .{ .px = 12.5, .color = p.text_muted, .ellipsis = true });
    const actions_y = inner.bottom() - w.ControlMetrics.regular;
    const col_w = @max(0, (inner.w - 16) / 3);
    const cancel_r = rect(inner.x, actions_y, col_w, w.ControlMetrics.regular);
    const discard_r = rect(cancel_r.right() + 8, actions_y, col_w, w.ControlMetrics.regular);
    const save_r = rect(discard_r.right() + 8, actions_y, @max(0, inner.right() - discard_r.right() - 8), w.ControlMetrics.regular);
    const cancel = (try w.button(c, ids.unsaved_cancel, cancel_r, .{ .variant = .secondary, .label = tr(s.ui_language, "Cancel", "取消") })).clicked;
    const saving = s.save_ticket != null;
    const discard = (try w.button(c, ids.unsaved_discard, discard_r, .{ .variant = .danger, .label = tr(s.ui_language, "Discard", "放弃"), .disabled = saving })).clicked;
    const label = if (saving) tr(s.ui_language, "Saving…", "保存中…") else tr(s.ui_language, "Save & Switch", "保存并切换");
    const save = (try w.button(c, ids.unsaved_save, save_r, .{ .variant = .primary, .label = label, .disabled = saving })).clicked;
    if (save and !saving) {
        sink.emit(.{ .save_file = .{ .path = s.path, .text = s.editor.text(), .digest = s.digest, .switch_after = true } });
        c.requestFrame();
    } else if (discard and !saving) {
        const action: ws.WorkspaceAction = .{ .discard_and_open = .{
            .path = try c.temp().dupe(u8, target),
            .line = @intCast(s.pending_first),
            .last = @intCast(s.pending_last),
        } };
        s.clearPendingOpen();
        sink.emit(action);
        c.requestFrame();
    } else if (cancel) {
        s.clearPendingOpen();
        c.requestFrame();
    }
}

fn paintUnsavedModal(c: *C, s: *State, sink: Sink) !void {
    const show_unsaved = s.pending_open_path != null and s.dirty();
    if (!show_unsaved and s.pending_open_path != null) s.clearPendingOpen();
    var open = show_unsaved;
    const mw = @min(@as(f32, 460), @max(280, c.viewport.w - 24));
    const mh: f32 = 172;
    const modal_r = rect(c.viewport.x + (c.viewport.w - mw) / 2, c.viewport.y + (c.viewport.h - mh) / 2, mw, mh);
    var ctx = DeleteModalCtx{ .s = s, .sink = sink };
    const old_ud = c.user_data;
    c.user_data = &ctx;
    defer c.user_data = old_ud;
    const res = try w.glassModal(c, c.viewport, modal_r, .{
        .id = ids.unsaved_modal,
        .open = &open,
        .radius = 14,
        .dialog_material = true,
        .content = paintUnsavedContent,
    });
    if (res.dismissed or !open) {
        if (s.pending_open_path != null) {
            s.clearPendingOpen();
            c.requestFrame();
        }
    }
}

fn pagePose(c: *C, bounds: Rect, first: usize, clips: usize, progress: f32, detail: bool) void {
    if (progress >= 1 or detail) return;
    const alpha = std.math.clamp(0.22 + 0.78 * (progress / 0.65), 0, 1);
    if (c.scheduler.reduce_motion) {
        c.scene.applyPoseAndOpacity(first, clips, 0, 0, 1, 1, 0, 0, alpha);
        return;
    }
    const sc: f32 = 0.976 + 0.024 * progress;
    c.scene.applyPoseAndOpacity(first, clips, 0, 0, sc, sc, (bounds.x + bounds.w * 0.5) * c.scale, (bounds.y + bounds.h * 0.46) * c.scale, alpha);
}
fn detailPose(c: *C, bounds: Rect, first: usize, clips: usize, progress: f32, header: bool) void {
    if (progress >= 1) return;
    const local_p = std.math.clamp(if (header) progress * 1.45 else (progress - 0.14) / 0.86, 0, 1);
    const alpha = std.math.clamp(local_p / 0.58, 0, 1);
    if (c.scheduler.reduce_motion) {
        c.scene.applyPoseAndOpacity(first, clips, 0, 0, 1, 1, 0, 0, alpha);
        return;
    }
    const sc: f32 = if (header) 0.985 + 0.015 * local_p else 0.972 + 0.028 * local_p;
    const dy: f32 = if (header) 0 else (1.0 - local_p) * 4.5 * c.scale;
    const px: f32 = (bounds.x + bounds.w * (if (header) @as(f32, 0.25) else 0.5)) * c.scale;
    const py: f32 = (bounds.y + bounds.h * (if (header) @as(f32, 0.5) else 0.44)) * c.scale;
    c.scene.applyPoseAndOpacity(first, clips, 0, dy, sc, sc, px, py, alpha);
}
pub fn paintFiles(c: *C, r: Rect, s: *State, sink: Sink) !void {
    if (r.isEmpty()) return;
    const p = c.palette;
    const detail = s.path.len != 0 and !s.file_list_visible;
    const progress = s.files_nav.sample(c, r, detail);
    const first = c.scene.items.items.len;
    const clips = c.scene.clips.items.len;
    defer pagePose(c, r, first, clips, progress, detail);
    const nav_settled = progress >= 1;
    const right = r;
    if (!detail) {
        try paintTree(c, r, s, sink, nav_settled);
        return;
    }
    const header_r = rect(right.x, right.y, right.w, 40);
    var body_top = header_r.bottom();
    var target_page: ?u64 = null;
    if (s.preview_page) |page| if (page.count > 1) {
        const row = rect(right.x, body_top, right.w, 32);
        const prev = rect(row.x + 6, row.y + 3, 26, 26);
        const next = rect(row.right() - 32, row.y + 3, 26, 26);
        if ((try w.iconButton(c, ids.preview_prev, prev, .chevron_left, .{ .disabled = page.index == 0, .tooltip = tr(s.ui_language, "Previous page", "上一页") })).clicked) target_page = page.index - 1;
        if ((try w.iconButton(c, ids.preview_next, next, .chevron_right, .{ .disabled = page.index + 1 == page.count, .tooltip = tr(s.ui_language, "Next page", "下一页") })).clicked) target_page = page.index + 1;
        try c.label(row.inset(.symmetric(34, 0)), try std.fmt.allocPrint(c.temp(), "{d} / {d}", .{ page.index + 1, page.count }), 12, p.text_muted, true);
        body_top = row.bottom();
    };
    try paintUnsavedModal(c, s, sink);
    const body = rect(right.x, body_top, right.w, @max(0, right.bottom() - body_top));
    const content_first = c.scene.items.items.len;
    const content_clips = c.scene.clips.items.len;
    if (s.preview_page == null and isImagePath(s.path)) {
        try paintImagePreview(c, body, s, sink);
    } else if (s.binary) {
        try c.label(body, tr(s.ui_language, "Binary file", "二进制文件"), 13, p.text_subtle, true);
    } else if (isMarkdownPath(s.path) and s.markdown_preview) {
        try paintMarkdownPane(c, body, s, nav_settled);
    } else {
        try codePane(c, body, s, sink, nav_settled);
    }
    detailPose(c, body, content_first, content_clips, progress, false);
    const header_first = c.scene.items.items.len;
    const header_clips = c.scene.clips.items.len;
    try paintBreadcrumbHeader(c, header_r, s, sink, true);
    detailPose(c, header_r, header_first, header_clips, progress, true);
    if (target_page) |index| sink.emit(.{ .preview_page = index });
}

fn filePath(file: rich.diff.File) []const u8 {
    return if (file.kind == .deleted or file.new_path.len == 0) file.old_path else file.new_path;
}
pub fn wordInk(p: ui.theme.Palette, kind: rich.diff.RowKind) Color {
    return ui.theme.withAlpha(if (kind == .add) p.diff_add else p.diff_del, if (p.dark) 0.30 else 0.24);
}
fn getCachedDiffLine(
    c: *C,
    view: *DiffView,
    key: u64,
    sig: u64,
    file_index: usize,
    row_idx: usize,
    before: bool,
    spec: ui.text.FontSpec,
) !*const CachedDiffLine {
    if (view.line_cache.getPtr(key)) |existing| {
        if (existing.sig == sig) {
            existing.touched = c.serial;
            return existing;
        }
    }
    const a = view.allocator;
    const row = view.patch.?.unified_rows[row_idx];
    const syntax = try view.rowSyntax(file_index, row_idx);
    const tokens = if (before) syntax.before else syntax.after;
    const spans = try buildSyntaxSpans(c.temp(), c, row.text, tokens, spec);
    var shaped = if (spans.len > 0) try c.text.shapeInline(spans) else try c.text.shapeSingleLine("", spec);
    errdefer shaped.deinit();
    var wboxes: std.ArrayList([2]f32) = .empty;
    errdefer wboxes.deinit(a);
    for (row.changes) |span| {
        const frags = try shaped.selectionRects(c.temp(), span.start, span.start + span.len);
        for (frags) |part| try wboxes.append(a, .{ part[0], part[2] });
    }
    const owned_boxes: []const [2]f32 = if (wboxes.items.len > 0) try wboxes.toOwnedSlice(a) else &.{};
    errdefer if (owned_boxes.len > 0) a.free(owned_boxes);
    try cacheLine(a, &view.line_cache, &view.line_bytes, key, CachedDiffLine{ .sig = sig, .line = shaped, .word_boxes = owned_boxes, .touched = c.serial });
    return view.line_cache.getPtr(key).?;
}

fn diffLine(c: *C, r: Rect, view: *DiffView, file_index: usize, row_idx: usize, mode: enum { unified, before, after }) !void {
    if (r.isEmpty()) return;
    const row = view.patch.?.unified_rows[row_idx];
    const p = c.palette;
    const change = row.kind == .add or row.kind == .del;
    const ink = if (row.kind == .add) p.diff_add else p.diff_del;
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
    try view.num_digits.emitAscii(c, rect(r.x + 2, r.y, number_width - 16, r.h), caption, 11, true, .right, if (change) ink else p.text_subtle);
    if (change) try view.sign_digits.emitAscii(c, rect(r.x + number_width - 13, r.y, 12, r.h), if (row.kind == .add) "+" else "−", 12, true, .center, ink);
    const x = (r.x + number_width) * c.scale;
    const before = mode == .before or row.kind == .del;
    if (row.changes.len == 0 or std.mem.indexOfScalar(u8, row.text, '\t') == null) {
        const spec: ui.text.FontSpec = .{ .mono = true, .px = 13 * c.scale };
        const scale_q: i32 = @intFromFloat(@round(c.scale * 16));
        const theme_flags: u32 = (@as(u32, @intFromBool(p.dark)) << 0) | (@as(u32, @backingInt(p.preset)) << 1);
        const cache_key: u64 = (@as(u64, row_idx) << 2) | @backingInt(mode);
        const sig_data = extern struct { scale_q: i32, theme: u32 }{ .scale_q = scale_q, .theme = theme_flags };
        const sig = std.hash.Wyhash.hash(0x64696666, std.mem.asBytes(&sig_data));
        const cached = try getCachedDiffLine(c, view, cache_key, sig, file_index, row_idx, before, spec);
        if (cached.word_boxes.len > 0) {
            const wcol = wordInk(p, row.kind);
            for (cached.word_boxes) |wb_part| {
                try c.scene.box(.{ x + wb_part[0], (r.y + 2) * c.scale, wb_part[1], (r.h - 4) * c.scale }, 2 * c.scale, wcol);
            }
        }
        const baseline = (r.y + r.h / 2) * c.scale + (cached.line.ascent - cached.line.descent) / 2;
        try cached.line.emit(c.scene, x, baseline, p.text);
        return;
    }
    var l = try shape(c, row.text);
    defer l.deinit();
    // parseUnifiedDiff paired the two sides and ran intraLineDiff; offsets
    // address original UTF-8 bytes even when glyphs occupy multiple columns.
    for (row.changes) |span| {
        const fragments = try l.selectionRects(c.temp(), span.start, span.start + span.len);
        for (fragments) |part| try c.scene.box(.{ x + part[0], (r.y + 2) * c.scale, part[2], (r.h - 4) * c.scale }, 2 * c.scale, wordInk(p, row.kind));
    }
    const syntax = try view.rowSyntax(file_index, row_idx);
    try coloredLine(c, l, x, (r.y + r.h / 2) * c.scale - l.line_height / 2, if (before) syntax.before else syntax.after, r);
}

pub fn paintDiff(c: *C, r: Rect, view: *DiffView, file_index: usize, split: bool, id: u64, lang: ws.Language) !void {
    if (r.isEmpty()) return;
    const p = c.palette;
    const scope = try Scope.begin(c, r, id);
    defer scope.end(c);
    try c.region(id, r, false, .default);
    try c.box(r, 0, p.code_bg);
    const patch = view.patch orelse return;
    if (file_index >= patch.files.len) return;
    const file = patch.files[file_index];
    if (file.binary or file.unified.len == 0) {
        try c.label(r, if (file.binary) tr(lang, "Binary file changed", "二进制文件已更改") else tr(lang, "No text changes", "没有文本更改"), 13, p.text_subtle, true);
        return;
    }
    defer view.releaseLargeScratch();
    try view.ensureFileSyntax(file_index);
    const span = if (split) file.split else file.unified;
    const rows = visibleRowsSmooth(c, r, id, span.len, row_h, &view.scroll, &view.scroll_anim);
    const scroll_changed = view.painted_scroll != null and view.painted_scroll.? != rows.snapped;
    view.painted_scroll = rows.snapped;
    const diff_first = c.scene.items.items.len;
    if (!split) {
        for (rows.first..rows.last) |i| {
            const row = rect(r.x, r.y + rows.offset + n(i - rows.first) * row_h, r.w, row_h);
            const idx = i + span.start;
            try diffLine(c, row, view, file_index, idx, .unified);
        }
    } else {
        const half = @floor(r.w * 0.5);
        {
            const left_col = rect(r.x, r.y, half, r.h);
            const lscope = try Scope.begin(c, left_col, id);
            defer lscope.end(c);
            for (rows.first..rows.last) |i| {
                const idx = i + span.start;
                if (patch.split_rows[idx].left) |left| {
                    const y = r.y + rows.offset + n(i - rows.first) * row_h;
                    try diffLine(c, rect(r.x, y, half, row_h), view, file_index, left, .before);
                }
            }
        }
        {
            const right_col = rect(r.x + half + 1, r.y, @max(0, r.w - half - 1), r.h);
            const rscope = try Scope.begin(c, right_col, id);
            defer rscope.end(c);
            for (rows.first..rows.last) |i| {
                const idx = i + span.start;
                if (patch.split_rows[idx].right) |right| {
                    const y = r.y + rows.offset + n(i - rows.first) * row_h;
                    try diffLine(c, rect(right_col.x, y, right_col.w, row_h), view, file_index, right, .after);
                }
            }
        }
        try c.divider(rect(r.x + half, r.y, 1, r.h));
    }
    const diff_end = c.scene.items.items.len;
    if (rows.active or scroll_changed) {
        var kh = std.hash.Wyhash.init(0x6466626c);
        const raw_ptr: usize = @intFromPtr(view.raw.ptr);
        const raw_len: usize = view.raw.len;
        kh.update(std.mem.asBytes(&raw_ptr));
        kh.update(std.mem.asBytes(&raw_len));
        kh.update(std.mem.asBytes(&file_index));
        kh.update(std.mem.asBytes(&split));
        kh.update(std.mem.asBytes(&c.scale));
        kh.update(std.mem.asBytes(&p.dark));
        kh.update(std.mem.asBytes(&p.preset));
        kh.update(std.mem.asBytes(&p.glass_level));
        attachWorkspaceScrollBlit(c, diff_first, diff_end, r, rows.scroll_px, kh.final());
    }
}

fn drawCount(c: *C, x: f32, y: f32, text: []const u8, ink: Color) !f32 {
    var layout = try c.text.layoutLines(c.temp(), text, .{ .px = 11 * c.scale, .tnum = true }, 0, .none, false);
    defer layout.deinit();
    const width = layout.metrics.width / c.scale + 10;
    try c.box(rect(x, y, width, 17), 6, ui.theme.withAlpha(ink, 0.13));
    try layout.emitGlyphs(c.scene, (x + 5) * c.scale, (y + 8.5) * c.scale - layout.line_height / 2, ink);
    return width + 4;
}

fn parsedChange(s: *const State, file: rich.diff.File, index: usize) protocol.Change {
    const delta = s.diff.counts[index];
    return .{
        .Path = filePath(file),
        .Status = switch (file.kind) {
            .modified => "M",
            .added => "A",
            .deleted => "D",
            .renamed => "R",
            .copied => "C",
        },
        .Added = @intCast(delta.added),
        .Removed = @intCast(delta.removed),
        .Binary = file.binary,
    };
}

fn changedEntries(c: *C, r: Rect, s: *State, sink: Sink, files: []const rich.diff.File, nav_settled: bool) !void {
    const lazy = s.changes.len > 0;
    const row_count = if (lazy) s.changes.len else files.len;
    const p = c.palette;
    const scope = try Scope.begin(c, r, ids.changes);
    defer scope.end(c);
    try c.region(ids.changes, r, false, .default);
    const rows = visibleRowsSmooth(c, r, ids.changes, row_count, 43, &s.changes_scroll, &s.changes_scroll_anim);
    const scroll_changed = s.painted_changes_scroll != null and s.painted_changes_scroll.? != rows.snapped;
    s.painted_changes_scroll = rows.snapped;
    const chg_scrub_id = w.childId(ids.changes, 902);
    var chg_scrub = ui.liquid.ScrubState{};
    if (row_count > 0 and c.layout.focus_trap == null) {
        var want_chg_scrub = c.pressed != null or ui.liquid.scrubActive(c, chg_scrub_id);
        if (!want_chg_scrub) {
            for (c.events.items) |ev| {
                switch (ev.input) {
                    .down, .move, .up, .blur => {
                        want_chg_scrub = true;
                        break;
                    },
                    else => {},
                }
            }
        }
        if (want_chg_scrub) {
            var chg_items: std.ArrayList(ui.liquid.ScrubItem) = .empty;
            for (0..row_count) |i| {
                const ch = if (lazy) s.changes[i] else parsedChange(s, files[i], i);
                try chg_items.append(c.temp(), .{
                    .id = std.hash.Wyhash.hash(ids.changes, ch.Path),
                    .key = i,
                    .index = i,
                    .doc_y = n(i) * 43,
                    .h = 42,
                });
            }
            const max_chg_scroll = @max(@as(f32, 0), n(row_count) * 43 - r.h);
            chg_scrub = try ui.liquid.scrubList(c, chg_scrub_id, chg_items.items, .{
                .viewport = r,
                .scroll_y = rows.snapped,
                .max_scroll = max_chg_scroll,
                .active_index = if (s.selected_change < row_count) s.selected_change else null,
            });
            if (chg_scrub.auto_scroll_dy != 0) {
                s.changes_scroll = std.math.clamp(s.changes_scroll + chg_scrub.auto_scroll_dy, 0, max_chg_scroll);
            }
            if (chg_scrub.commit_index) |ci| {
                if (ci < row_count) {
                    const ch = if (lazy) s.changes[ci] else parsedChange(s, files[ci], ci);
                    s.change_detail = true;
                    s.selected_change = ci;
                    s.diff.scroll = 0;
                    if (lazy) sink.emit(.{ .select_change = ch.Path });
                    c.requestFrame();
                }
            }
        }
    }
    const suppress_hover = (c.pressed == null and rows.active) or chg_scrub.active();
    const list_first = c.scene.items.items.len;
    var row_hovered: u64 = 0;
    var row_focused: u64 = 0;
    for (rows.first..rows.last) |i| {
        const ch = if (lazy) s.changes[i] else parsedChange(s, files[i], i);
        const path = ch.Path;
        const bounds = rect(r.x + 4, r.y + rows.offset + n(i - rows.first) * 43, r.w - 8, 42);
        const row_id = std.hash.Wyhash.hash(ids.changes, path);
        const hit = try c.control(row_id, bounds, true);
        if (hit.clicked and !chg_scrub.consumed_click) {
            s.change_detail = true;
            s.selected_change = i;
            s.diff.scroll = 0;
            if (lazy) sink.emit(.{ .select_change = path });
            c.requestFrame();
        }
        const hot = !suppress_hover and hit.hovered;
        if (hot) row_hovered = row_id;
        if (hit.focused and c.focus_visible) row_focused = row_id;
        if (i != s.selected_change and hot) try c.box(bounds, 8, ui.glass.glassHoverBg(p));
        const badge = rect(bounds.x + 4, bounds.y + 11, 19, 19);
        const status_str = if (ch.Status.len > 0) ch.Status[0..1] else "M";
        const tone: w.Tone = switch (status_str[0]) {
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
    var pill_animating = chg_scrub.active();
    const chg_has_bud = chg_scrub.bud_amount > 0.01 and chg_scrub.bud_index != null and !chg_scrub.dragging;
    if (chg_scrub.dragging) {
        const drag_key: u64 = chg_scrub.preview_index orelse s.selected_change;
        const target_pill = rect(4, chg_scrub.drag_doc_y.?, r.w - 8, @max(10, chg_scrub.drag_h));
        var pill_motion = try ui.liquid.travel(c, w.childId(ids.changes, 901), drag_key, target_pill, .{
            .horizontal = false,
            .squeeze = 0.06,
            .held = true,
            .dragging = true,
            .list_pill = true,
        });
        pill_motion.rest_alpha = chg_scrub.rest_alpha;
        var pill = pill_motion.bounds;
        pill.x += r.x;
        pill.y += r.y - rows.snapped;
        if (!pill.intersect(r).isEmpty()) {
            const before_pill = c.scene.items.items.len;
            try pill_motion.paint(c, pill, 8, 1);
            const slice = c.scene.items.items[list_first..];
            std.mem.rotate(@TypeOf(slice[0]), slice, before_pill - list_first);
            _ = c.refraction.markInk(c.scene, c.scene.items.items.len);
        }
    } else if (s.selected_change < row_count) {
        const target_pill = rect(4, n(s.selected_change) * 43, r.w - 8, 42);
        var pill_motion = try ui.liquid.travel(c, w.childId(ids.changes, 901), s.selected_change, target_pill, .{
            .horizontal = false,
            .squeeze = 0.06,
            .keyboard = c.focus_visible,
            .held = chg_scrub.held,
            .dragging = false,
            .list_pill = true,
        });
        pill_motion.rest_alpha = chg_scrub.rest_alpha;
        if (chg_has_bud) {
            pill_motion.bud_bounds = rect(r.x + 4, r.y + chg_scrub.bud_doc_y - rows.snapped, r.w - 8, chg_scrub.bud_h);
            pill_motion.bud_amount = chg_scrub.bud_amount;
        }
        var pill = pill_motion.bounds;
        if (@abs(pill.y - target_pill.y) > 0.5 or @abs(pill.h - target_pill.h) > 0.5) pill_animating = true;
        pill.x += r.x;
        pill.y += r.y - rows.snapped;
        if (!pill.intersect(r).isEmpty() or chg_has_bud) {
            const before_pill = c.scene.items.items.len;
            try pill_motion.paint(c, pill, 8, 1);
            const slice = c.scene.items.items[list_first..];
            std.mem.rotate(@TypeOf(slice[0]), slice, before_pill - list_first);
            _ = c.refraction.markInk(c.scene, c.scene.items.items.len);
        }
    }
    const list_end = c.scene.items.items.len;
    if ((rows.active or scroll_changed) and nav_settled and !pill_animating) {
        var kh = std.hash.Wyhash.init(if (lazy) 0x6368656e else 0x6368666c);
        const cptr: usize = if (lazy) @intFromPtr(s.changes.ptr) else @intFromPtr(files.ptr);
        kh.update(std.mem.asBytes(&cptr));
        kh.update(std.mem.asBytes(&row_count));
        kh.update(std.mem.asBytes(&s.selected_change));
        kh.update(std.mem.asBytes(&s.ui_language));
        kh.update(std.mem.asBytes(&r.w));
        kh.update(std.mem.asBytes(&c.scale));
        kh.update(std.mem.asBytes(&p.dark));
        kh.update(std.mem.asBytes(&p.preset));
        kh.update(std.mem.asBytes(&p.glass_level));
        kh.update(std.mem.asBytes(&row_hovered));
        kh.update(std.mem.asBytes(&row_focused));
        attachWorkspaceScrollBlit(c, list_first, list_end, r, rows.scroll_px, kh.final());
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
    defer pagePose(c, r, first, clips, progress, detail);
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
        const hw = (try c.text.measure(header, .{ .px = 12 * c.scale, .weight = w.numericWeight(540), .tnum = true }, 0)).width / c.scale;
        try c.labelStyled(rect(r.x + 12, r.y, hw + 2, 40), header, .{ .px = 12, .weight = w.numericWeight(540), .color = c.palette.text_muted, .tnum = true });
        const add = try std.fmt.allocPrint(c.temp(), "+{d}", .{added});
        const aw = (try c.text.measure(add, .{ .px = 11.5 * c.scale, .weight = w.numericWeight(560), .mono = true, .tnum = true }, 0)).width / c.scale;
        try c.labelStyled(rect(r.x + 20 + hw, r.y, aw + 1, 40), add, .{ .px = 11.5, .mono = true, .weight = w.numericWeight(560), .color = c.palette.diff_add, .tnum = true });
        try c.labelStyled(rect(r.x + 26 + hw + aw, r.y, 70, 40), try std.fmt.allocPrint(c.temp(), "-{d}", .{removed}), .{ .px = 11.5, .mono = true, .weight = w.numericWeight(560), .color = c.palette.diff_del, .tnum = true });
        if ((try w.iconButton(c, ids.changes + 100, rect(r.right() - 36, r.y + 6, 28, 28), .refresh, .{ .tooltip = tr(s.ui_language, "Refresh", "刷新"), .disabled = s.refresh_changes == null or s.refreshing })).clicked) if (s.refresh_changes) |refresh| refresh(sink.context);
        if (!s.refreshing) try c.divider(rect(r.x, r.y + 39, r.w, 1));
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
        const nav_settled = progress >= 1;
        try changedEntries(c, list, s, sink, files, nav_settled);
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
    const selector = try w.segmentedControl(c, ids.layout, rect(main.right() - selector_w - 6, main.y + 6, selector_w, 28), &.{ tr(s.ui_language, "Unified", "统一视图"), tr(s.ui_language, "Split", "分栏视图") }, @intFromBool(s.split));
    if (selector.changed) {
        s.split = selector.index == 1;
        s.diff.scroll = 0;
        sink.emit(.{ .toggle_diff_split = s.split });
    }
    try c.divider(rect(main.x, main.y + 39, main.w, 1));
    const body = rect(main.x, main.y + 40, main.w, @max(0, main.h - 40));
    const current_files = if (s.diff.patch) |patch| patch.files else &.{};
    const index = if (lazy) for (current_files, 0..) |f, i| {
        if (std.mem.eql(u8, filePath(f), path)) break i;
    } else null else s.selected_change;
    const body_first = c.scene.items.items.len;
    const body_clips = c.scene.clips.items.len;
    detailPose(c, rect(main.x, main.y, main.w, 40), first, clips, progress, true);
    defer detailPose(c, body, body_first, body_clips, progress, false);
    if (index) |i| {
        try paintDiff(c, body, &s.diff, i, s.split, ids.diff, s.ui_language);
    } else if (lazy and s.changes[s.selected_change].Binary) {
        try c.label(body, tr(s.ui_language, "Binary file changed", "二进制文件已更改"), 13, c.palette.text_subtle, true);
    } else {
        try c.label(body, tr(s.ui_language, "Loading diff…", "正在加载差异…"), 13, c.palette.text_subtle, true);
    }
}

test "file tree state tracks expanded dirs, prunes deleted folders, invalidates collapsed caches, and preserves scroll on reload" {
    const t = std.testing;
    var st = try State.init(t.allocator);
    defer st.deinit();

    const nodes = [_]protocol.FileNode{
        .{ .Name = "gui", .Path = "gui", .Directory = true },
        .{ .Name = "src", .Path = "gui/src", .Directory = true },
        .{ .Name = "main.zig", .Path = "gui/src/main.zig", .Directory = false },
        .{ .Name = "docs", .Path = "docs", .Directory = true },
        .{ .Name = "gone", .Path = "gone", .Directory = true },
    };
    st.nodes = &nodes;

    try st.markDirBranchExpanded("gui/src");
    try st.markDirBranchExpanded("docs");
    try st.markDirBranchExpanded("gone");
    try t.expect(st.isDirExpanded("gui"));
    try t.expect(st.isDirExpanded("gui/src"));
    try t.expect(st.isDirExpanded("docs"));

    // Shallow-to-deep order guarantees parents refresh before children.
    const expanded = try st.collectExpandedDirs(t.allocator);
    defer {
        for (expanded) |p| t.allocator.free(p);
        t.allocator.free(expanded);
    }
    try t.expectEqual(@as(usize, 4), expanded.len);
    try t.expectEqualStrings("docs", expanded[0]);
    try t.expectEqualStrings("gone", expanded[1]);
    try t.expectEqualStrings("gui", expanded[2]);
    try t.expectEqualStrings("gui/src", expanded[3]);

    // Collapsing "gui" hides "gui/src" and marks both for eviction on invalidation.
    _ = try st.toggleFolder("gui");
    try t.expect(!st.isDirExpanded("gui"));
    try t.expect(!st.isDirExpanded("gui/src"));
    const evicted = try st.invalidateCollapsedDirs(t.allocator);
    defer {
        for (evicted) |p| t.allocator.free(p);
        t.allocator.free(evicted);
    }
    try t.expectEqual(@as(usize, 2), evicted.len);
    try t.expect(!st.loaded_dirs.contains("gui"));
    try t.expect(!st.loaded_dirs.contains("gui/src"));
    try t.expect(st.loaded_dirs.contains("docs"));

    // Pruning against a tree without "gone" removes stale folder caches.
    st.pruneDirStates(nodes[0..4]);
    try t.expect(!st.loaded_dirs.contains("gone"));
    try t.expect(st.loaded_dirs.contains("docs"));

    // Reset clears both loaded_dirs and collapsed cleanly.
    st.resetTree();
    try t.expectEqual(@as(usize, 0), st.nodes.len);
    try t.expectEqual(@as(usize, 0), st.loaded_dirs.count());
    try t.expectEqual(@as(usize, 0), st.collapsed.count());

    // Document reload with identical digest is a no-op; changed digest preserves scroll.
    try st.loadDocument(.{ .Path = "a.zig", .Text = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n", .Digest = "d1" });
    st.editor.scroll_y = 84;
    try t.expect(!(try st.reloadDocumentPreservingScroll(.{ .Path = "a.zig", .Text = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n", .Digest = "d1" })));
    try t.expectEqual(@as(f32, 84), st.editor.scroll_y);
    try t.expect(try st.reloadDocumentPreservingScroll(.{ .Path = "a.zig", .Text = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n", .Digest = "d2" }));
    try t.expectEqual(@as(f32, 84), st.editor.scroll_y);
    try t.expectEqualStrings("d2", st.digest);
}

test "external preview can select and copy but ignores writing, IME, paste and save" {
    const t = std.testing;
    const tester = try ui.tester.Tester.init(t.allocator, 420, 560, false);
    defer tester.deinit();
    tester.ctx.scheduler.reduce_motion = true;
    var st = try State.init(t.allocator);
    defer st.deinit();
    try st.loadDocument(.{ .Path = "/tmp/README", .Text = "read only" });
    st.preview_page = .{ .index = 0, .count = 1, .hex = false };
    const Host = struct {
        fn dispatch(_: ?*anyopaque, _: ws.WorkspaceAction) void {
            @panic("preview emitted a workspace action");
        }
        fn paint(c: *C, r: Rect) !void {
            try paintFiles(c, r, @ptrCast(@alignCast(c.user_data.?)), .{ .dispatch = dispatch });
        }
    };
    tester.setView(Host.paint, &st);
    try tester.frame();
    for (tester.ctx.layout.regions.items) |region| try t.expect(region.id != ids.save);
    try tester.click(90, 50);
    try tester.frame();
    try tester.keyDown(.a, .{ .ctrl = true });
    try tester.keyDown(.c, .{ .ctrl = true });
    try tester.frame();
    try t.expectEqualStrings("read only", tester.clipboard.items);
    try tester.keyDown(.x, .{ .ctrl = true });
    try tester.keyDown(.delete, .{});
    try tester.keyDown(.enter, .{});
    try tester.textInput("write");
    try tester.imeUpdate("wo", 2);
    try tester.imeCommit("我");
    try tester.keyDown(.v, .{ .ctrl = true });
    try tester.keyDown(@fromBackingInt('S'), .{ .ctrl = true });
    try tester.frame();
    try t.expectEqualStrings("read only", st.editor.text());
    try t.expect(!st.dirty());
    try tester.click(18, 20);
    try tester.frame();
    try t.expect(st.file_list_visible);
}

test "file tree right-click menu supports refresh on blank space and red delete confirmation on files" {
    const t = std.testing;
    const tester = try ui.tester.Tester.init(t.allocator, 420, 560, false);
    defer tester.deinit();
    tester.ctx.palette = ui.theme.palette(.spring_missive, false);
    tester.ctx.scheduler.reduce_motion = true;

    var st = try State.init(t.allocator);
    defer st.deinit();
    st.ui_language = .zh_CN;
    const nodes = [_]protocol.FileNode{
        .{ .Name = "src", .Path = "src", .Directory = true },
        .{ .Name = "README.md", .Path = "README.md", .Directory = false },
    };
    st.nodes = &nodes;

    const Host = struct {
        s: *State,
        refreshes: usize = 0,
        deleted: ?[]u8 = null,
        a: Allocator,

        fn dispatch(ctx: ?*anyopaque, act: ws.WorkspaceAction) void {
            const h: *@This() = @ptrCast(@alignCast(ctx.?));
            switch (act) {
                .refresh_files => h.refreshes += 1,
                .delete_file => |p| {
                    if (h.deleted) |old| h.a.free(old);
                    h.deleted = h.a.dupe(u8, p) catch null;
                },
                else => {},
            }
        }
        fn paint(c: *C, r: Rect) !void {
            const h: *@This() = @ptrCast(@alignCast(c.user_data.?));
            try paintFiles(c, r, h.s, .{ .context = h, .dispatch = dispatch });
        }
        fn region(c: *C, key: u64) ?Rect {
            for (c.layout.regions.items) |rg| if (rg.id == key) return rg.rect.intersect(rg.clip);
            return null;
        }
    };
    var host = Host{ .s = &st, .a = t.allocator };
    defer if (host.deleted) |d| t.allocator.free(d);
    tester.setView(Host.paint, &host);
    try tester.frame();

    // 1. Right-click blank space below file rows -> Refresh item emits `.refresh_files`.
    try tester.ctx.feed(.{ .context = .{ .x = 180, .y = 320 } });
    try tester.frame();
    try t.expect(st.tree_ctx_open);
    try t.expect(st.tree_ctx_path == null);
    const refresh_item = Host.region(tester.ctx, w.childId(ids.tree_ctx_menu, 0)) orelse return error.MissingRefreshMenuItem;
    try tester.click(refresh_item.x + refresh_item.w / 2, refresh_item.y + refresh_item.h / 2);
    try tester.frame();
    try t.expectEqual(@as(usize, 1), host.refreshes);
    try t.expect(!st.tree_ctx_open);

    // 2. Right-click README.md row -> click red Delete item (index 4) -> confirm bar -> emits `.delete_file`.
    const readme_id = std.hash.Wyhash.hash(ids.tree, "README.md");
    const readme_r = Host.region(tester.ctx, readme_id) orelse return error.MissingReadmeRow;
    try tester.ctx.feed(.{ .context = .{ .x = readme_r.x + 40, .y = readme_r.y + readme_r.h / 2 } });
    try tester.frame();
    try t.expect(st.tree_ctx_open);
    try t.expectEqualStrings("README.md", st.tree_ctx_path.?);
    const del_item = Host.region(tester.ctx, w.childId(ids.tree_ctx_menu, 4)) orelse return error.MissingDeleteMenuItem;
    try tester.click(del_item.x + del_item.w / 2, del_item.y + del_item.h / 2);
    try tester.frame();
    try t.expect(!st.tree_ctx_open);
    try t.expect(st.pending_delete_path != null);
    try t.expectEqualStrings("README.md", st.pending_delete_path.?);

    // 3. Next painted frame shows the red confirm bar; clicking Delete emits `.delete_file = "README.md"`.
    try tester.frame();
    const confirm_btn = Host.region(tester.ctx, ids.delete_confirm) orelse return error.MissingDeleteConfirmButton;
    try tester.click(confirm_btn.x + confirm_btn.w / 2, confirm_btn.y + confirm_btn.h / 2);
    try tester.frame();
    try t.expect(st.pending_delete_path == null);
    try t.expect(host.deleted != null);
    try t.expectEqualStrings("README.md", host.deleted.?);
}

test "file tree toolbar refresh button emits refresh_files and disables without active workspace" {
    const t = std.testing;
    const tester = try ui.tester.Tester.init(t.allocator, 420, 560, false);
    defer tester.deinit();
    tester.ctx.palette = ui.theme.palette(.spring_missive, false);
    tester.ctx.scheduler.reduce_motion = true;

    var st = try State.init(t.allocator);
    defer st.deinit();
    st.ui_language = .zh_CN;
    st.has_workspace = true;
    const nodes = [_]protocol.FileNode{
        .{ .Name = "src", .Path = "src", .Directory = true },
        .{ .Name = "README.md", .Path = "README.md", .Directory = false },
    };
    st.nodes = &nodes;

    const Host = struct {
        s: *State,
        refreshes: usize = 0,

        fn dispatch(ctx: ?*anyopaque, act: ws.WorkspaceAction) void {
            const h: *@This() = @ptrCast(@alignCast(ctx.?));
            if (act == .refresh_files) h.refreshes += 1;
        }
        fn paint(c: *C, r: Rect) !void {
            const h: *@This() = @ptrCast(@alignCast(c.user_data.?));
            try paintFiles(c, r, h.s, .{ .context = h, .dispatch = dispatch });
        }
        fn region(c: *C, key: u64) ?Rect {
            for (c.layout.regions.items) |rg| if (rg.id == key) return rg.rect.intersect(rg.clip);
            return null;
        }
    };
    var host = Host{ .s = &st };
    tester.setView(Host.paint, &host);
    try tester.frame();

    const btn = Host.region(tester.ctx, ids.tree_refresh) orelse return error.MissingToolbarRefreshButton;
    try tester.click(btn.x + btn.w / 2, btn.y + btn.h / 2);
    try tester.frame();
    try t.expectEqual(@as(usize, 1), host.refreshes);

    const file = std.hash.Wyhash.hash(ids.tree, "README.md");
    const tree = Host.region(tester.ctx, ids.tree) orelse return error.MissingTree;
    const row = Host.region(tester.ctx, file) orelse return error.MissingFileRow;
    for ([_]bool{ true, false }) |refreshing| {
        st.files_refreshing = refreshing;
        try tester.frame();
        try t.expectEqual(tree, Host.region(tester.ctx, ids.tree).?);
        try t.expectEqual(row, Host.region(tester.ctx, file).?);
    }

    // Without an active workspace, clicking the toolbar refresh button must not emit `.refresh_files`.
    st.has_workspace = false;
    try tester.frame();
    try tester.click(btn.x + btn.w / 2, btn.y + btn.h / 2);
    try tester.frame();
    try t.expectEqual(@as(usize, 1), host.refreshes);
}

test "large split diff keeps before and after states across jumps and resets at hunks" {
    const t = std.testing;
    const a = t.allocator;
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(a);
    try raw.appendSlice(a, "--- a/test.c\n+++ b/test.c\n@@ -1,321 +1,321 @@\n-/*\n+int flag;\n");
    for (0..320) |_| try raw.appendSlice(a, " return 4;\n");
    try raw.appendSlice(a, "@@ -400 +400 @@\n return 5;\n");
    var view = DiffView.init(a);
    defer view.deinit();
    try view.setPatch(raw.items);
    try view.ensureFileSyntax(0);
    try t.expectEqual(0, view.syntax.len);
    for ([_]usize{ 319, 4, 63, 64, 65, 275, 110, 322 }) |i| {
        const line = try view.rowSyntax(0, i);
        try t.expect(line.before.len > 0 and line.after.len > 0);
        try t.expectEqual(.comment, line.before[0].kind);
        try t.expect(line.after[0].kind != .comment);
    }
    const reset = try view.rowSyntax(0, 324);
    try t.expect(reset.before[0].kind != .comment);
    try t.expectEqualSlices(rich.syntax.Token, reset.before, reset.after);
    try t.expectEqual(5, view.checkpoints.count());
}

test "DiffView setPatch defers syntax tokenization per file until requested" {
    const t = std.testing;
    var view = DiffView.init(t.allocator);
    defer view.deinit();
    const patch_bytes =
        \\diff --git a/a.zig b/a.zig
        \\--- a/a.zig
        \\+++ b/a.zig
        \\@@ -1,2 +1,2 @@
        \\-const a = 1;
        \\+const a = 2;
        \\ return a;
        \\diff --git a/b.rs b/b.rs
        \\--- a/b.rs
        \\+++ b/b.rs
        \\@@ -1,2 +1,2 @@
        \\-let b = 1;
        \\+let b = 2;
        \\ b
        \\
    ;
    try view.setPatch(patch_bytes);
    try t.expectEqual(@as(usize, 2), view.tokenized.len);
    try t.expect(!view.tokenized[0]);
    try t.expect(!view.tokenized[1]);
    try t.expectEqual(@as(usize, 1), view.counts[0].added);
    try t.expectEqual(@as(usize, 1), view.counts[0].removed);
    try t.expectEqual(@as(usize, 1), view.counts[1].added);
    try t.expectEqual(@as(usize, 1), view.counts[1].removed);

    try view.ensureFileSyntax(1);
    try t.expect(!view.tokenized[0]);
    try t.expect(view.tokenized[1]);
    const patch = view.patch.?;
    const file1 = patch.files[1];
    try t.expect(view.syntax[file1.unified.start + 1].before.len > 0);
}

test "locateInTree clears filter, expands ancestor dirs, scrolls to target, pulses, and settles to 0 FPS" {
    const t = std.testing;
    const tester = try ui.tester.Tester.init(t.allocator, 320, 180, false);
    defer tester.deinit();

    var st = try State.init(t.allocator);
    defer st.deinit();
    try st.filter.setText("nonmatching");
    const dist_k = try t.allocator.dupe(u8, "dist");
    try st.collapsed.put(t.allocator, dist_k, {});

    var node_list: std.ArrayList(protocol.FileNode) = .empty;
    defer node_list.deinit(t.allocator);
    const names = [_][]const u8{
        "a0.txt", "a1.txt", "a2.txt", "a3.txt", "a4.txt",
        "a5.txt", "a6.txt", "a7.txt", "a8.txt", "a9.txt",
    };
    for (names) |nm| try node_list.append(t.allocator, .{ .Name = nm, .Path = nm, .Directory = false });
    try node_list.append(t.allocator, .{ .Name = "dist", .Path = "dist", .Directory = true });
    try node_list.append(t.allocator, .{ .Name = "Kephal-Setup-windows-amd64.exe", .Path = "dist/Kephal-Setup-windows-amd64.exe", .Directory = false });
    st.nodes = node_list.items;

    try st.locateInTree("dist\\Kephal-Setup-windows-amd64.exe");
    try t.expect(st.file_list_visible);
    try t.expectEqualStrings("", st.filter.text());
    try t.expect(st.isDirExpanded("dist"));
    try t.expectEqualStrings("dist/Kephal-Setup-windows-amd64.exe", st.locate_target.?);

    const Host = struct {
        s: *State,
        fn paint(c: *C, r: Rect) !void {
            const h: *@This() = @ptrCast(@alignCast(c.user_data.?));
            try paintFiles(c, r, h.s, .{ .context = h, .dispatch = dispatch });
        }
        fn dispatch(_: ?*anyopaque, _: ws.WorkspaceAction) void {}
    };
    var host = Host{ .s = &st };
    tester.setView(Host.paint, &host);
    try tester.frame();
    try tester.advance(16);
    try t.expect(!st.locate_scroll_pending);
    try t.expectEqual(@as(?usize, 11), st.tree_selected_row);
    try t.expect(st.tree_scroll > 0);
    try t.expect(tester.ctx.animationRate() > 0);

    // Pulse settles cleanly back to 0 FPS.
    for (0..70) |_| try tester.advance(16);
    try t.expectEqual(@as(u32, 0), tester.ctx.animationRate());
    try t.expect(st.locate_flash_start < 0);
}
