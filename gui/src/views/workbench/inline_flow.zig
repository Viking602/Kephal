//! Line breaking uses the complete display string, including text on either side
//! of a style change. Offsets throughout are UTF-8 offsets into that string.
const std = @import("std");
const unicode = @import("unicode");
const b = @import("mod.zig");
const stream = @import("stream_pacer.zig");
const text = b.ui.text;
const selection = b.ui.selection;
const A = std.mem.Allocator;
const Shaped = text.ShapedLine;

// A rewrite (for example a file-citation directive) emits a single atomic
// display span. Unchanged bytes after it retain their original source offset.
pub const Rewrite = struct {
    start: usize,
    end: usize,
    original_start: usize,
    original_end: usize,

    fn original(edits: []const Rewrite, at: usize) usize {
        var prev: ?Rewrite = null;
        for (edits) |edit| {
            if (at < edit.start) break;
            if (at < edit.end) return edit.original_start;
            prev = edit;
        }
        return if (prev) |edit| edit.original_end + (at - edit.end) else at;
    }
};
pub const Projection = struct {
    pictures: std.ArrayList(Rewrite) = .empty,
    directives: std.ArrayList(Rewrite) = .empty,
    base: usize = 0,

    pub fn original(p: Projection, at: usize) usize {
        return p.base + Rewrite.original(p.pictures.items, Rewrite.original(p.directives.items, at - p.base));
    }
};

pub const Style = struct {
    size: f32 = 15,
    weight: b.w.FontWeight = .regular,
    italic: bool = false,
    mono: bool = false,
    tnum: bool = false,
    liga: bool = true,
    underline: bool = false,
    strike: bool = false,
    code: bool = false,
    file: ?[]const u8 = null,
    url: ?[]const u8 = null,
    preview_web: bool = false,
    control: u64 = 0,

    fn capsule(s: Style) bool {
        return s.code or s.file != null;
    }
    pub fn spec(s: Style, scale: f32) text.FontSpec {
        return .{ .px = s.size * scale, .weight = s.weight, .italic = s.italic, .mono = s.mono, .tnum = s.tnum, .liga = s.liga };
    }
};

// The frame arena holds the callback geometry. ShapedLine owns a reference
// outside that arena, even if the engine evicts the run before pointer input.
pub const FrameShapes = struct {
    serial: ?u64 = null,
    refs: std.ArrayList(Shaped) = .empty,
    flow_refs: std.ArrayList(*CachedFlow) = .empty,
    prose_refs: std.ArrayList(*ProseIndex) = .empty,
    streaming_refs: std.ArrayList(*StreamingFlow) = .empty,
    capture_arena: ?std.heap.ArenaAllocator = null,
    breaks: std.ArrayList(usize) = .empty,
    clusters: std.ArrayList(usize) = .empty,
    levels: std.ArrayList(u8) = .empty,

    pub fn begin(s: *FrameShapes, serial: u64) void {
        if (s.serial == serial) return;
        for (s.refs.items) |*line| line.deinit();
        s.refs.clearRetainingCapacity();
        for (s.flow_refs.items) |cf| cf.release();
        s.flow_refs.clearRetainingCapacity();
        for (s.prose_refs.items) |index| index.release();
        s.prose_refs.clearRetainingCapacity();
        for (s.streaming_refs.items) |sf| sf.release();
        s.streaming_refs.clearRetainingCapacity();
        s.serial = serial;
    }
    pub fn deinit(s: *FrameShapes, a: A) void {
        if (s.capture_arena) |arena| arena.deinit();
        s.breaks.deinit(a);
        s.clusters.deinit(a);
        s.levels.deinit(a);
        for (s.refs.items) |*line| line.deinit();
        s.refs.deinit(a);
        for (s.flow_refs.items) |cf| cf.release();
        s.flow_refs.deinit(a);
        for (s.prose_refs.items) |index| index.release();
        s.prose_refs.deinit(a);
        for (s.streaming_refs.items) |sf| sf.release();
        s.streaming_refs.deinit(a);
    }
};

pub const StreamingLayoutKey = struct {
    width_q: i32,
    line_q: i32,
    scale_q: u16,
    font_sig: u32,
    theme_sig: u64,
};

pub const CacheKey = struct {
    width_q: i32,
    line_q: i32,
    scale_q: u16,
    font_sig: u32,
    content_hash: u64,
    theme_sig: u64,
};

const cached_flow_align = @max(@alignOf(Row), @alignOf(Fragment));

fn visibleFragmentRange(rows: []const Row, bounds: b.R, line_h: f32, clip: b.R) struct { first: usize, end: usize } {
    if (rows.len == 0) return .{ .first = 0, .end = 0 };
    if (line_h <= 0) return .{ .first = rows[0].first, .end = rows[rows.len - 1].end };
    const vis_top = @max(bounds.y, clip.y);
    const vis_bot = @min(bounds.bottom(), clip.bottom());
    if (vis_bot <= vis_top) return .{ .first = 0, .end = 0 };
    const raw_first: usize = if (vis_top > bounds.y)
        @min(rows.len, @as(usize, @intFromFloat(@floor((vis_top - bounds.y) / line_h))))
    else
        0;
    const raw_last: usize = if (vis_bot > bounds.y)
        @min(rows.len, @as(usize, @intFromFloat(@ceil((vis_bot - bounds.y) / line_h))))
    else
        0;
    const first_row = raw_first -| 1;
    const last_row = @min(rows.len, raw_last + 1);
    if (first_row >= last_row) return .{ .first = 0, .end = 0 };
    return .{ .first = rows[first_row].first, .end = rows[last_row - 1].end };
}

fn sameFileRun(a: Fragment, b_frag: Fragment) bool {
    return a.run.style.file != null and b_frag.run.style.file != null and
        a.run.control_start == b_frag.run.control_start and
        a.run.style.control == b_frag.run.style.control;
}

fn filePillBounds(fragments: []const Fragment, idx: usize, origin_x: f32, origin_y: f32) struct { first: usize, end: usize, box: b.R } {
    var lo = idx;
    while (lo > 0 and sameFileRun(fragments[lo - 1], fragments[idx])) lo -= 1;
    var hi = idx + 1;
    while (hi < fragments.len and sameFileRun(fragments[hi], fragments[idx])) hi += 1;
    var left = fragments[lo].box.x + origin_x;
    var top = fragments[lo].box.y + origin_y;
    var right = left + fragments[lo].box.w;
    var bottom = top + fragments[lo].box.h;
    for (fragments[lo + 1 .. hi]) |frag| {
        const bx = frag.box.x + origin_x;
        const by = frag.box.y + origin_y;
        left = @min(left, bx);
        top = @min(top, by);
        right = @max(right, bx + frag.box.w);
        bottom = @max(bottom, by + frag.box.h);
    }
    return .{ .first = lo, .end = hi, .box = b.rect(left, top, right - left, bottom - top) };
}

/// A long block is one selectable object. Only the rows around the
/// viewport are shaped, with offsets relative to their slice of the source.
pub const SelectionWindow = struct {
    source: []const u8,
    start: usize,
    bounds: b.R,
    paragraph: ?*const ProseIndex = null,
};

pub const CachedFlow = struct {
    allocator: A,
    cache_node: std.DoublyLinkedList.Node = .{},
    cache_id: u64 = 0,
    cache_bytes: usize = 0,
    backing: []align(cached_flow_align) u8 = &.{},
    refs: usize = 1,
    key: CacheKey,
    touched: u64 = 0,
    bytes: []const u8 = "",
    rows: []const Row = &.{},
    fragments: []const Fragment = &.{},
    height: f32 = 0,
    first_baseline: f32 = 0,
    line: f32 = 0,

    pub fn retainedBytes(self: *const CachedFlow) usize {
        var bytes = @sizeOf(CachedFlow) + self.backing.len;
        for (self.fragments) |frag| bytes += frag.line.retainedBytes();
        return bytes;
    }

    pub fn retain(self: *CachedFlow) *CachedFlow {
        self.refs += 1;
        return self;
    }

    pub fn release(self: *CachedFlow) void {
        self.refs -= 1;
        if (self.refs == 0) {
            const a = self.allocator;
            for (self.fragments) |frag| {
                var owned = frag.line;
                owned.deinit();
            }
            if (self.backing.len > 0) a.free(self.backing);
            a.destroy(self);
        }
    }

    pub fn paint(self: *CachedFlow, f: *b.Frame, key: u64, selection_id: u64, area: b.R, draw: bool) !f32 {
        _ = key;
        if (!draw) return self.height;
        return self.paintWindow(f, selection_id, area, null);
    }

    pub fn paintWindow(self: *CachedFlow, f: *b.Frame, selection_id: u64, area: b.R, window: ?SelectionWindow) !f32 {
        const c = f.c;
        const bounds = b.rect(area.x, area.y, area.w, self.height);
        if (bounds.isEmpty() or self.rows.len == 0 or self.bytes.len == 0) return self.height;
        const offscreen = bounds.intersect(c.layer.clip).isEmpty();
        const sel_active = c.selection.needsOffscreenBlocks();
        if (offscreen and !sel_active) return self.height;
        // A reflow (resize, font or scale change) can invalidate all cached
        // heights during a drag. Only the visible and near-pointer blocks
        // need to keep their shaped fragments alive for the next event.
        if (offscreen and window == null and (bounds.bottom() < c.layer.clip.y - 48 or bounds.y > c.layer.clip.bottom() + 48)) {
            try c.selection.register(c.a, c.temp(), selection_id, bounds, self.bytes, .{});
            return self.height;
        }

        const refs = &f.s.timeline.shapes;
        refs.begin(c.serial);
        try refs.flow_refs.ensureUnusedCapacity(f.s.allocator, 1);
        refs.flow_refs.appendAssumeCapacity(self.retain());

        const geom = try c.temp().create(Geometry);
        geom.* = .{
            .fragments = self.fragments,
            .rows = self.rows,
            .bounds = bounds,
            .origin_x = area.x,
            .origin_y = area.y,
            .scale = c.scale,
            .height = self.line,
        };
        try geom.register(c, selection_id, self.bytes, window);
        if (offscreen) return self.height;

        const vis = visibleFragmentRange(self.rows, bounds, self.line, c.layer.clip);
        if (vis.first >= vis.end) {
            try c.paintSelectionFor(selection_id, c.palette.selection_bg);
            return self.height;
        }
        const visible_frags = self.fragments[vis.first..vis.end];
        var needs_clip = false;
        for (visible_frags) |frag| {
            const bx = frag.box.x + area.x;
            const by = frag.box.y + area.y;
            if (bx < bounds.x - 0.5 or bx + frag.box.w > bounds.right() + 0.5 or
                by < bounds.y - 0.5 or by + frag.box.h > bounds.bottom() + 0.5)
            {
                needs_clip = true;
                break;
            }
        }
        if (needs_clip) try c.scene.pushClip(c.pixels(bounds), 0);
        defer if (needs_clip) c.scene.popClip() catch unreachable;
        const text_context = c.contextClick(selection_id);
        const paragraph = if (window) |w| w.paragraph else null;
        const byte_base = if (paragraph != null) window.?.start else 0;
        for (visible_frags, vis.first..) |frag, gi| {
            const s = frag.run.style;
            if (s.file != null) {
                const grp = filePillBounds(self.fragments, gi, area.x, area.y);
                // Render one unified pill + single control for a wrapped file link.
                if (gi > grp.first and gi > vis.first) continue;
                const pill_box = grp.box;
                if (pill_box.intersect(c.layer.clip).isEmpty()) continue;
                var hit: b.w.Interaction = .{};
                if (s.url) |url| {
                    const link_id = b.w.childId(s.control, 0);
                    hit = try c.control(link_id, pill_box.intersect(bounds), true);
                    if (c.contextClick(link_id) != null) try f.setContextLink(url);
                    if (hit.clicked) {
                        if (s.preview_web) {
                            try f.emit(.{ .preview_local_web = url });
                        } else {
                            try f.emit(.{ .open_link = url });
                        }
                    }
                }
                try c.border(pill_box, 5, if (hit.hovered) c.palette.surface_hover else c.palette.surface, if (hit.focused and c.focus_visible) c.palette.focus else c.palette.border_subtle, 0.8);
                continue;
            }
            const box = b.rect(frag.box.x + area.x, frag.box.y + area.y, frag.box.w, frag.box.h);
            if (box.intersect(c.layer.clip).isEmpty()) continue;
            var hit: b.w.Interaction = .{};
            if (s.url) |url| {
                const link_id = b.w.childId(s.control, byte_base + frag.start - frag.run.control_start);
                hit = try c.control(link_id, box.intersect(bounds), true);
                if (c.contextClick(link_id) != null) try f.setContextLink(url);
                if (hit.clicked) {
                    try f.emit(.{ .open_link = url });
                }
            } else if (s.code and text_context != null and box.contains(text_context.?)) {
                const code = if (paragraph) |index| blk: {
                    const run = index.runs.items[index.runAt(byte_base + frag.start)];
                    break :blk index.bytes[run.start..run.end];
                } else self.bytes[frag.run.start..frag.run.end];
                const ext = std.fs.path.extension(code);
                if (std.mem.indexOfAny(u8, code, "/\\") != null or
                    std.ascii.startsWithIgnoreCase(code, "mailto:") or
                    (ext.len > 1 and std.ascii.isAlphabetic(ext[1]) and std.mem.indexOfAny(u8, code, " \t") == null))
                {
                    try f.setContextLink(code);
                }
            }
            if (s.code) {
                try c.border(box, 5, c.palette.inline_code_bg, c.palette.inline_code_border, 0.5);
            }
        }
        try c.paintSelectionFor(selection_id, c.palette.selection_bg);
        for (visible_frags) |frag| {
            const box = b.rect(frag.box.x + area.x, frag.box.y + area.y, frag.box.w, frag.box.h);
            if (box.intersect(c.layer.clip).isEmpty()) continue;
            const s = frag.run.style;
            const fx = frag.x + area.x;
            const fbase = frag.baseline + area.y;
            if (s.file) |path| {
                // Draw the file icon once on the first line of the pill, never on wrapped continuation lines.
                if (byte_base + frag.start == frag.run.control_start) {
                    try c.fileIcon(path, b.rect(box.x + 4, box.y + (box.h - 15) / 2, 15, 15));
                }
            }
            try frag.line.emit(c.scene, fx * c.scale, fbase * c.scale, frag.run.ink);
            if (s.underline) try c.box(b.rect(fx, fbase + 1.5, frag.line.width / c.scale, 1 / c.scale), 0, frag.run.ink);
            if (s.strike) try c.box(b.rect(fx, fbase - s.size * 0.30, frag.line.width / c.scale, 1 / c.scale), 0, frag.run.ink);
        }
        return self.height;
    }
};

const StreamingGeometry = struct {
    settled_fragments: []const Fragment,
    settled_rows: []const Row,
    tail_fragments: []const Fragment,
    tail_rows: []const Row,
    tail_byte_offset: usize,
    bounds: b.R,
    origin_x: f32,
    origin_y: f32,
    height: f32,
    scale: f32,

    fn hit(ctx: ?*const anyopaque, _: *const selection.Block, p: [2]f32) usize {
        const g: *const StreamingGeometry = @ptrCast(@alignCast(ctx.?));
        const total_rows = g.settled_rows.len + g.tail_rows.len;
        if (total_rows == 0) return 0;
        const idx: usize = @intFromFloat(std.math.clamp(@floor((p[1] - g.bounds.y) / g.height), 0, b.num(total_rows - 1)));
        const is_tail = idx >= g.settled_rows.len;
        const row = if (is_tail) g.tail_rows[idx - g.settled_rows.len] else g.settled_rows[idx];
        const frags = if (is_tail) g.tail_fragments else g.settled_fragments;
        const byte_bias: usize = if (is_tail) g.tail_byte_offset else 0;
        var closest: f32 = std.math.inf(f32);
        var offset = row.start + byte_bias;
        for (frags[row.first..row.end]) |frag| {
            const x = (p[0] - (frag.x + g.origin_x)) * g.scale;
            const distance = @max(0, -x, x - frag.line.width);
            if (distance < closest) {
                closest = distance;
                offset = frag.start + byte_bias + frag.sourceOffset(frag.line.byteOffsetAtX(x));
                if (distance == 0) break;
            }
        }
        return offset;
    }

    fn rects(ctx: ?*const anyopaque, a: A, _: *const selection.Block, range: [2]usize) A.Error![]const selection.Rect {
        const g: *const StreamingGeometry = @ptrCast(@alignCast(ctx.?));
        var out: std.ArrayList(selection.Rect) = .empty;
        errdefer out.deinit(a);
        const total_rows = g.settled_rows.len + g.tail_rows.len;
        for (0..total_rows) |i| {
            const is_tail = i >= g.settled_rows.len;
            const row = if (is_tail) g.tail_rows[i - g.settled_rows.len] else g.settled_rows[i];
            const frags = if (is_tail) g.tail_fragments else g.settled_fragments;
            const byte_bias: usize = if (is_tail) g.tail_byte_offset else 0;
            for (frags[row.first..row.end]) |frag| {
                const f_start = frag.start + byte_bias;
                const f_end = frag.end + byte_bias;
                const lo = @max(range[0], f_start);
                const hi = @min(range[1], f_end);
                if (lo >= hi) continue;
                const from = frag.shapedOffset(lo - f_start);
                const to = frag.shapedOffset(hi - f_start);
                const y = g.bounds.y + b.num(i) * g.height;
                const fx = frag.x + g.origin_x;
                if (!frag.run.mixed) {
                    const x1 = frag.line.xForByteOffset(from);
                    const x2 = frag.line.xForByteOffset(to);
                    const r = b.rect(fx + @min(x1, x2) / g.scale, y, @abs(x2 - x1) / g.scale, g.height).intersect(g.bounds);
                    if (!r.isEmpty()) try out.append(a, .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h });
                } else {
                    const pieces = try frag.line.selectionRects(a, from, to);
                    defer a.free(pieces);
                    for (pieces) |q| {
                        const r = b.rect(fx + q[0] / g.scale, y, q[2] / g.scale, g.height).intersect(g.bounds);
                        if (!r.isEmpty()) try out.append(a, .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h });
                    }
                }
            }
        }
        return out.toOwnedSlice(a);
    }
};

/// Append-only line-level layout cache for streaming code blocks so completed
/// `\n`-terminated lines are shaped and wrapped once, while subsequent deltas
/// only lay out newly completed lines plus the active trailing line.
pub const StreamingFlow = struct {
    allocator: A,
    refs: usize = 1,
    layout_arena: std.heap.ArenaAllocator,
    layout_key: ?StreamingLayoutKey = null,
    laid_lines: usize = 0,
    rows: std.ArrayList(Row) = .empty,
    fragments: std.ArrayList(Fragment) = .empty,
    height: f32 = 0,
    first_baseline: f32 = 0,
    line: f32 = 19,

    pub fn create(allocator: A, line: f32) !*StreamingFlow {
        const self = try allocator.create(StreamingFlow);
        self.* = .{
            .allocator = allocator,
            .layout_arena = std.heap.ArenaAllocator.init(allocator),
            .line = line,
        };
        return self;
    }

    pub fn retain(self: *StreamingFlow) *StreamingFlow {
        self.refs += 1;
        return self;
    }

    pub fn release(self: *StreamingFlow) void {
        self.refs -= 1;
        if (self.refs == 0) {
            self.releaseFragments();
            self.rows.deinit(self.allocator);
            self.fragments.deinit(self.allocator);
            self.layout_arena.deinit();
            self.allocator.destroy(self);
        }
    }

    fn releaseFragments(self: *StreamingFlow) void {
        for (self.fragments.items) |frag| {
            var owned = frag.line;
            owned.deinit();
        }
        self.fragments.clearRetainingCapacity();
    }

    pub fn resetLayout(self: *StreamingFlow, key: ?StreamingLayoutKey, line: f32) void {
        self.releaseFragments();
        self.rows.clearRetainingCapacity();
        _ = self.layout_arena.reset(.retain_capacity);
        self.layout_key = key;
        self.laid_lines = 0;
        self.height = 0;
        self.first_baseline = 0;
        self.line = line;
    }

    pub fn appendLineFlow(self: *StreamingFlow, line_flow: *const Flow, byte_offset: usize) !void {
        const base_frag = self.fragments.items.len;
        const arena_a = self.layout_arena.allocator();
        try self.fragments.ensureUnusedCapacity(self.allocator, line_flow.fragments.items.len);
        for (line_flow.fragments.items) |src| {
            var dst = src;
            dst.start += byte_offset;
            dst.end += byte_offset;
            dst.run.start += byte_offset;
            dst.run.end += byte_offset;
            dst.run.control_start += byte_offset;
            dst.run.source_start += byte_offset;
            dst.x -= line_flow.area.x;
            dst.box.x -= line_flow.area.x;
            dst.box.y = (dst.box.y - line_flow.area.y) + self.height;
            dst.baseline = (dst.baseline - line_flow.area.y) + self.height;
            if (src.tabbed) |tb| dst.tabbed = try arena_a.dupe(u8, tb);
            dst.line = src.line.retain();
            self.fragments.appendAssumeCapacity(dst);
        }
        try self.rows.ensureUnusedCapacity(self.allocator, line_flow.rows.items.len);
        for (line_flow.rows.items) |r| {
            self.rows.appendAssumeCapacity(.{
                .start = r.start + byte_offset,
                .first = r.first + base_frag,
                .end = r.end + base_frag,
            });
        }
        if (self.height == 0 and line_flow.height > 0) {
            self.first_baseline = line_flow.first_baseline - line_flow.area.y;
        }
        self.height += line_flow.height;
        self.laid_lines += 1;
    }

    /// Promote an incrementally laid-out streaming code block (plus its optional
    /// trailing unterminated line) directly into an immutable `CachedFlow` without
    /// re-tokenizing, re-shaping, or re-wrapping already-settled lines.
    pub fn toCached(
        self: *const StreamingFlow,
        allocator: A,
        full_bytes: []const u8,
        tail_flow: ?*const Flow,
        tail_byte_offset: usize,
        cache_key: CacheKey,
        touched: u64,
    ) !*CachedFlow {
        const cached_flow = try allocator.create(CachedFlow);
        errdefer allocator.destroy(cached_flow);

        const base_frags = self.fragments.items;
        const base_rows = self.rows.items;
        const tail_frags = if (tail_flow) |tf| tf.fragments.items else &.{};
        const tail_rows = if (tail_flow) |tf| tf.rows.items else &.{};
        const total_frags = base_frags.len + tail_frags.len;
        const total_rows = base_rows.len + tail_rows.len;

        const frag_off: usize = 0;
        const row_off = std.mem.alignForward(usize, frag_off + total_frags * @sizeOf(Fragment), @alignOf(Row));
        const bytes_off = row_off + total_rows * @sizeOf(Row);
        var str_off = bytes_off + full_bytes.len;
        for (base_frags) |src| {
            if (src.run.style.file) |p| str_off += p.len;
            if (src.run.style.url) |u| str_off += u.len;
        }
        for (tail_frags) |src| {
            if (src.run.style.file) |p| str_off += p.len;
            if (src.run.style.url) |u| str_off += u.len;
        }
        const backing: []align(cached_flow_align) u8 = if (str_off > 0)
            try allocator.alignedAlloc(u8, .fromByteUnits(cached_flow_align), str_off)
        else
            &.{};
        errdefer if (backing.len > 0) allocator.free(backing);

        const frags: []Fragment = if (total_frags > 0)
            @as([*]Fragment, @ptrCast(@alignCast(backing.ptr + frag_off)))[0..total_frags]
        else
            &.{};
        const rows: []Row = if (total_rows > 0)
            @as([*]Row, @ptrCast(@alignCast(backing.ptr + row_off)))[0..total_rows]
        else
            &.{};
        const bytes: []u8 = if (full_bytes.len > 0)
            backing[bytes_off..][0..full_bytes.len]
        else
            &.{};
        if (full_bytes.len > 0) @memcpy(bytes, full_bytes);
        if (base_rows.len > 0) @memcpy(rows[0..base_rows.len], base_rows);
        for (tail_rows, rows[base_rows.len..]) |r, *dst_r| {
            dst_r.* = .{
                .start = r.start + tail_byte_offset,
                .first = r.first + base_frags.len,
                .end = r.end + base_frags.len,
            };
        }

        var cursor = bytes_off + full_bytes.len;
        for (base_frags, frags[0..base_frags.len]) |src, *dst| {
            dst.* = src;
            if (src.run.style.file) |p| {
                const copy = backing[cursor..][0..p.len];
                @memcpy(copy, p);
                cursor += p.len;
                dst.run.style.file = copy;
            }
            if (src.run.style.url) |u| {
                const copy = backing[cursor..][0..u.len];
                @memcpy(copy, u);
                cursor += u.len;
                dst.run.style.url = copy;
            }
            dst.tabbed = if (src.tabbed != null) bytes[dst.start..dst.end] else null;
            dst.line = src.line.retain();
        }
        if (tail_flow) |tf| {
            for (tail_frags, frags[base_frags.len..]) |src, *dst| {
                dst.* = src;
                dst.start += tail_byte_offset;
                dst.end += tail_byte_offset;
                dst.run.start += tail_byte_offset;
                dst.run.end += tail_byte_offset;
                dst.run.control_start += tail_byte_offset;
                dst.run.source_start += tail_byte_offset;
                dst.x -= tf.area.x;
                dst.box.x -= tf.area.x;
                dst.box.y = (src.box.y - tf.area.y) + self.height;
                dst.baseline = (src.baseline - tf.area.y) + self.height;
                if (src.run.style.file) |p| {
                    const copy = backing[cursor..][0..p.len];
                    @memcpy(copy, p);
                    cursor += p.len;
                    dst.run.style.file = copy;
                }
                if (src.run.style.url) |u| {
                    const copy = backing[cursor..][0..u.len];
                    @memcpy(copy, u);
                    cursor += u.len;
                    dst.run.style.url = copy;
                }
                dst.tabbed = if (src.tabbed != null) bytes[dst.start..dst.end] else null;
                dst.line = src.line.retain();
            }
        }

        const tail_h: f32 = if (tail_flow) |tf| tf.height else 0;
        const first_baseline: f32 = if (base_rows.len > 0)
            self.first_baseline
        else if (tail_flow) |tf|
            tf.first_baseline - tf.area.y
        else
            0;
        cached_flow.* = .{
            .allocator = allocator,
            .backing = backing,
            .refs = 1,
            .key = cache_key,
            .touched = touched,
            .bytes = bytes,
            .rows = rows,
            .fragments = frags,
            .height = self.height + tail_h,
            .first_baseline = first_baseline,
            .line = self.line,
        };
        return cached_flow;
    }

    fn emitCodeFragment(
        f: *b.Frame,
        frag: Fragment,
        area: b.R,
        source_base: usize,
        reveal: ?*const stream.StreamReveal,
        projection: ?*const Projection,
    ) !void {
        const c = f.c;
        const box = b.rect(frag.box.x + area.x, frag.box.y + area.y, frag.box.w, frag.box.h);
        if (box.intersect(c.layer.clip).isEmpty()) return;
        const fx = frag.x + area.x;
        const fbase = frag.baseline + area.y;
        const first_glyph = c.scene.items.items.len;
        try frag.line.emit(c.scene, fx * c.scale, fbase * c.scale, frag.run.ink);
        if (reveal) |track| {
            const raw_end = source_base + frag.run.source_start + ((frag.end - 1) - frag.run.control_start);
            const orig_end = if (projection) |proj| proj.original(raw_end) else raw_end;
            if (orig_end >= track.settledPrefix()) {
                const emitted = c.scene.items.items[first_glyph..];
                if (emitted.len > 0) {
                    const infos = try c.temp().alloc(stream.GlyphInfo, emitted.len);
                    const sample_time = b.live_shimmer.indicatorTime(f, c.now);
                    const s = frag.run.style;
                    for (emitted, infos) |item, *info| {
                        const q = item.i.rect;
                        const center = q[0] + q[2] / 2 - fx * c.scale;
                        const caret = frag.line.byteOffsetAtX(center);
                        const edge = frag.line.xForByteOffset(caret);
                        const trailing = if (frag.run.level % 2 == 0) edge > center else edge < center;
                        const byte = @min(frag.end - 1, frag.start + (frag.sourceOffset(caret) -| @intFromBool(trailing)));
                        const raw_byte = source_base + frag.run.source_start + (byte - frag.run.control_start);
                        const src_byte = if (projection) |proj| proj.original(raw_byte) else raw_byte;
                        info.* = .{
                            .sample = track.sampleAt(sample_time, src_byte),
                            .byte_offset = src_byte,
                        };
                    }
                    try stream.applyGlyphsReveal(c, first_glyph, infos, f.s.stream_config.resolveEffect(.code), s.spec(c.scale), s.size);
                }
            }
        }
    }

    pub fn paintWithTail(
        self: *StreamingFlow,
        f: *b.Frame,
        selection_id: u64,
        area: b.R,
        full_bytes: []const u8,
        tail_flow: ?*const Flow,
        tail_byte_offset: usize,
        source_base: usize,
        reveal: ?*const stream.StreamReveal,
        projection: ?*const Projection,
    ) !void {
        const c = f.c;
        const tail_h: f32 = if (tail_flow) |tf| tf.height else 0;
        const total_h = self.height + tail_h;
        const bounds = b.rect(area.x, area.y, area.w, total_h);
        if (bounds.isEmpty() or full_bytes.len == 0) return;
        const tail_rows = if (tail_flow) |tf| tf.rows.items else &.{};
        const tail_frags = if (tail_flow) |tf| tf.fragments.items else &.{};
        if (self.rows.items.len + tail_rows.len == 0) return;

        const offscreen = bounds.intersect(c.layer.clip).isEmpty();
        const sel_active = c.selection.needsOffscreenBlocks();
        if (offscreen and !sel_active) return;
        if (offscreen and (bounds.bottom() < c.layer.clip.y - 48 or bounds.y > c.layer.clip.bottom() + 48)) {
            try c.selection.register(c.a, c.temp(), selection_id, bounds, full_bytes, .{});
            return;
        }

        const refs = &f.s.timeline.shapes;
        refs.begin(c.serial);
        try refs.streaming_refs.ensureUnusedCapacity(f.s.allocator, 1);
        refs.streaming_refs.appendAssumeCapacity(self.retain());

        const geom = try c.temp().create(StreamingGeometry);
        geom.* = .{
            .settled_fragments = self.fragments.items,
            .settled_rows = self.rows.items,
            .tail_fragments = tail_frags,
            .tail_rows = tail_rows,
            .tail_byte_offset = tail_byte_offset,
            .bounds = bounds,
            .origin_x = area.x,
            .origin_y = area.y,
            .height = self.line,
            .scale = c.scale,
        };
        try c.registerSelectable(selection_id, bounds, full_bytes, .{
            .ctx = geom,
            .hit = StreamingGeometry.hit,
            .rects = StreamingGeometry.rects,
        });
        if (offscreen) return;

        const settled_bounds = b.rect(area.x, area.y, area.w, self.height);
        const settled_vis = visibleFragmentRange(self.rows.items, settled_bounds, self.line, c.layer.clip);
        const tail_bounds = b.rect(area.x, area.y + self.height, area.w, tail_h);
        const tail_vis = visibleFragmentRange(tail_rows, tail_bounds, self.line, c.layer.clip);

        var needs_clip = false;
        for (self.fragments.items[settled_vis.first..settled_vis.end]) |frag| {
            const bx = frag.box.x + area.x;
            const by = frag.box.y + area.y;
            if (bx < bounds.x - 0.5 or bx + frag.box.w > bounds.right() + 0.5 or
                by < bounds.y - 0.5 or by + frag.box.h > bounds.bottom() + 0.5)
            {
                needs_clip = true;
                break;
            }
        }
        if (!needs_clip) {
            for (tail_frags[tail_vis.first..tail_vis.end]) |frag| {
                const bx = frag.box.x + area.x;
                const by = frag.box.y + area.y;
                if (bx < bounds.x - 0.5 or bx + frag.box.w > bounds.right() + 0.5 or
                    by < bounds.y - 0.5 or by + frag.box.h > bounds.bottom() + 0.5)
                {
                    needs_clip = true;
                    break;
                }
            }
        }
        if (needs_clip) try c.scene.pushClip(c.pixels(bounds), 0);
        defer if (needs_clip) c.scene.popClip() catch unreachable;

        try c.paintSelectionFor(selection_id, c.palette.selection_bg);
        for (self.fragments.items[settled_vis.first..settled_vis.end]) |frag| {
            try emitCodeFragment(f, frag, area, source_base, reveal, projection);
        }
        for (tail_frags[tail_vis.first..tail_vis.end]) |frag| {
            try emitCodeFragment(f, frag, area, source_base + tail_byte_offset, reveal, projection);
        }
    }
};

fn hasRtlBytes(bytes: []const u8) bool {
    var i: usize = 0;
    while (i < bytes.len) {
        const c0 = bytes[i];
        if (c0 < 0x80) {
            i += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(c0) catch {
            i += 1;
            continue;
        };
        if (i + n > bytes.len) break;
        const cp = std.unicode.utf8Decode(bytes[i..][0..n]) catch {
            i += 1;
            continue;
        };
        switch (cp) {
            0x0590...0x08FF,
            0x200E...0x200F,
            0x202A...0x202E,
            0x2066...0x2069,
            0xFB1D...0xFDFF,
            0xFE70...0xFEFF,
            0x10800...0x10FFF,
            0x1E800...0x1EEFF,
            => return true,
            else => {},
        }
        i += n;
    }
    return false;
}

fn hashRunsPrefix(runs: []const Run, byte_end: usize) u64 {
    var h = std.hash.Wyhash.init(0x72a45109e3);
    h.update(std.mem.asBytes(&byte_end));
    for (runs) |r| {
        if (r.start >= byte_end) break;
        const clamped_end = @min(r.end, byte_end);
        h.update(std.mem.asBytes(&r.start));
        h.update(std.mem.asBytes(&clamped_end));
        h.update(std.mem.asBytes(&r.control_start));
        h.update(std.mem.asBytes(&r.source_start));
        h.update(std.mem.asBytes(&r.ink));
        const s = r.style;
        h.update(std.mem.asBytes(&s.size));
        h.update(&.{
            @backingInt(s.weight),
            @intFromBool(s.italic),
            @intFromBool(s.mono),
            @intFromBool(s.tnum),
            @intFromBool(s.underline),
            @intFromBool(s.strike),
            @intFromBool(s.code),
            @intFromBool(s.preview_web),
        });
        h.update(std.mem.asBytes(&s.control));
        if (s.file) |fp| {
            h.update(&.{1});
            h.update(fp);
        } else h.update(&.{0});
        if (s.url) |u| {
            h.update(&.{1});
            h.update(u);
        } else h.update(&.{0});
    }
    return h.final();
}

fn cloneFragmentToArena(arena_a: A, src: Fragment) !Fragment {
    var dst = src;
    if (src.run.style.file) |fp| dst.run.style.file = try arena_a.dupe(u8, fp);
    if (src.run.style.url) |u| dst.run.style.url = try arena_a.dupe(u8, u);
    if (src.tabbed) |tb| dst.tabbed = try arena_a.dupe(u8, tb);
    dst.line = src.line.retain();
    return dst;
}

/// Incremental row-prefix + same-frame tail cache for actively streaming prose blocks.
/// Keeps all wrapped rows strictly before the last 2 active rows frozen across appends,
/// turning giant single-paragraph streams from O(N) twice/frame into O(1) tail-line work.
pub const StreamingProseCache = struct {
    allocator: A,
    frozen_arena: std.heap.ArenaAllocator,
    tail_arena: std.heap.ArenaAllocator,
    layout_key: ?StreamingLayoutKey = null,
    alignment: b.rich.markdown.Alignment = .unspecified,
    frozen_byte_end: usize = 0,
    frozen_bytes_sig: u64 = 0,
    frozen_runs_sig: u64 = 0,
    frozen_height: f32 = 0,
    frozen_first_baseline: f32 = 0,
    frozen_fragments: std.ArrayList(Fragment) = .empty,
    frozen_rows: std.ArrayList(Row) = .empty,
    tail_full_len: usize = 0,
    tail_bytes_sig: u64 = 0,
    tail_runs_sig: u64 = 0,
    tail_height: f32 = 0,
    tail_first_baseline: f32 = 0,
    tail_fragments: std.ArrayList(Fragment) = .empty,
    tail_rows: std.ArrayList(Row) = .empty,
    touched: u64 = 0,
    /// Diagnostic counter incremented whenever a row is newly laid out (not reused from cache).
    layout_rows_built: usize = 0,

    pub fn create(a: A) !*StreamingProseCache {
        const self = try a.create(StreamingProseCache);
        self.* = .{
            .allocator = a,
            .frozen_arena = std.heap.ArenaAllocator.init(a),
            .tail_arena = std.heap.ArenaAllocator.init(a),
        };
        return self;
    }

    fn releaseFrags(list: *std.ArrayList(Fragment)) void {
        for (list.items) |*fg| fg.line.deinit();
        list.clearRetainingCapacity();
    }

    pub fn clearTail(self: *StreamingProseCache) void {
        releaseFrags(&self.tail_fragments);
        self.tail_rows.clearRetainingCapacity();
        _ = self.tail_arena.reset(.retain_capacity);
        self.tail_full_len = 0;
        self.tail_bytes_sig = 0;
        self.tail_runs_sig = 0;
        self.tail_height = 0;
        self.tail_first_baseline = 0;
    }

    pub fn reset(self: *StreamingProseCache, lk: StreamingLayoutKey, alignment: b.rich.markdown.Alignment) void {
        self.clearTail();
        releaseFrags(&self.frozen_fragments);
        self.frozen_rows.clearRetainingCapacity();
        _ = self.frozen_arena.reset(.retain_capacity);
        self.layout_key = lk;
        self.alignment = alignment;
        self.frozen_byte_end = 0;
        self.frozen_bytes_sig = 0;
        self.frozen_runs_sig = 0;
        self.frozen_height = 0;
        self.frozen_first_baseline = 0;
    }

    pub fn destroy(self: *StreamingProseCache) void {
        self.clearTail();
        releaseFrags(&self.frozen_fragments);
        self.frozen_fragments.deinit(self.allocator);
        self.frozen_rows.deinit(self.allocator);
        self.tail_fragments.deinit(self.allocator);
        self.tail_rows.deinit(self.allocator);
        self.frozen_arena.deinit();
        self.tail_arena.deinit();
        self.allocator.destroy(self);
    }
};

const Run = struct {
    start: usize,
    end: usize,
    style: Style,
    ink: b.w.Color,
    control_start: usize,
    source_start: usize,
    level: u8 = 0,
    mixed: bool = false,
};
const Fragment = struct {
    start: usize,
    end: usize,
    line: Shaped,
    x: f32,
    box: b.R,
    baseline: f32 = 0,
    run: Run,
    before: f32,
    after: f32,
    tabbed: ?[]const u8,

    fn shapedOffset(f: Fragment, byte: usize) usize {
        const raw = f.tabbed orelse return byte;
        return byte + 3 * std.mem.count(u8, raw[0..byte], "\t");
    }
    fn sourceOffset(f: Fragment, byte: usize) usize {
        const raw = f.tabbed orelse return byte;
        var extra: usize = 0;
        for (raw, 0..) |ch, i| {
            if (ch != '\t') continue;
            const x = i + extra;
            if (byte < x) break;
            if (byte <= x + 4) return i + @intFromBool(byte >= x + 2);
            extra += 3;
        }
        return byte - extra;
    }
};
const Row = struct { start: usize, first: usize, end: usize };
const Geometry = struct {
    fragments: []const Fragment,
    rows: []const Row,
    bounds: b.R,
    origin_x: f32 = 0,
    origin_y: f32 = 0,
    height: f32,
    scale: f32,
    byte_base: usize = 0,

    fn register(g: *Geometry, c: *b.C, id: u64, bytes: []const u8, window: ?SelectionWindow) !void {
        const callbacks = selection.Callbacks{ .ctx = g, .hit = hit, .rects = rects };
        if (window) |w| {
            g.byte_base = w.start;
            // Indexed prose retains the immutable text until input routing
            // finishes, even if the cache replaces the index in this frame.
            if (w.paragraph) |index| return c.registerSelectableBorrowed(id, w.bounds, index.bytes, callbacks);
            // The source document may grow or be evicted before input routing.
            try c.registerSelectable(id, w.bounds, w.source, callbacks);
        } else {
            try c.registerSelectableBorrowed(id, g.bounds, bytes, callbacks);
        }
    }

    fn hit(ctx: ?*const anyopaque, _: *const selection.Block, p: [2]f32) usize {
        const g: *const Geometry = @ptrCast(@alignCast(ctx.?));
        const row = g.rows[@intFromFloat(std.math.clamp(@floor((p[1] - g.bounds.y) / g.height), 0, b.num(g.rows.len - 1)))];
        var closest: f32 = std.math.inf(f32);
        var offset = row.start;
        for (g.fragments[row.first..row.end]) |frag| {
            const x = (p[0] - (frag.x + g.origin_x)) * g.scale;
            const distance = @max(0, -x, x - frag.line.width);
            if (distance < closest) {
                closest = distance;
                offset = frag.start + frag.sourceOffset(frag.line.byteOffsetAtX(x));
                if (distance == 0) break;
            }
        }
        return g.byte_base + offset;
    }

    fn rects(ctx: ?*const anyopaque, a: A, _: *const selection.Block, whole: [2]usize) A.Error![]const selection.Rect {
        const g: *const Geometry = @ptrCast(@alignCast(ctx.?));
        const range = [2]usize{ whole[0] -| g.byte_base, whole[1] -| g.byte_base };
        var out: std.ArrayList(selection.Rect) = .empty;
        errdefer out.deinit(a);
        for (g.rows, 0..) |row, i| {
            for (g.fragments[row.first..row.end]) |frag| {
                const lo = @max(range[0], frag.start);
                const hi = @min(range[1], frag.end);
                if (lo >= hi) continue;
                const from = frag.shapedOffset(lo - frag.start);
                const to = frag.shapedOffset(hi - frag.start);
                const y = g.bounds.y + b.num(i) * g.height;
                const fx = frag.x + g.origin_x;
                if (!frag.run.mixed) {
                    const x1 = frag.line.xForByteOffset(from);
                    const x2 = frag.line.xForByteOffset(to);
                    try g.interval(&out, a, fx, y, @min(x1, x2), @abs(x2 - x1));
                } else {
                    // A bidirectional filename or code capsule is one object in
                    // the surrounding flow but can have disjoint inner ranges.
                    const pieces = try frag.line.selectionRects(a, from, to);
                    defer a.free(pieces);
                    for (pieces) |q| try g.interval(&out, a, fx, y, q[0], q[2]);
                }
            }
        }
        return out.toOwnedSlice(a);
    }
    fn interval(g: *const Geometry, out: *std.ArrayList(selection.Rect), a: A, x: f32, y: f32, left: f32, width: f32) !void {
        const r = b.rect(x + left / g.scale, y, width / g.scale, g.height).intersect(g.bounds);
        if (!r.isEmpty()) try out.append(a, .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h });
    }
};

/// Same legal breaks and emergency splitting as Flow.paragraph for a
/// printable, fixed-pitch ASCII line. A word may span several full rows.
pub fn asciiCodeRows(line: []const u8, columns: usize) usize {
    std.debug.assert(columns > 0);
    var rows: usize = 1;
    var at: usize = 0;
    var next: usize = 0;
    while (line.len - at > columns) {
        var last = at;
        while (next <= at + columns) {
            if (next > at) last = next;
            next = unicode.line.next(line, next).end;
        }
        at = if (last > at) last else at + columns;
        rows += 1;
    }
    return rows;
}

/// A large settled paragraph can contain thousands of wrapped rows. Keep
/// the break decisions and resolved bidi runs, without keeping a shaped
/// line, hit geometry and a glyph array for every row in the paragraph.
pub const ProseIndex = struct {
    const Line = struct { start: u32, end: u32, y: f32 };
    allocator: A,
    refs: usize = 1,
    touched: u64 = 0,
    key: CacheKey,
    bytes: []const u8 = &.{},
    targets: []u8 = &.{},
    runs: std.ArrayList(Run) = .empty,
    lines: std.ArrayList(Line) = .empty,
    height: f32 = 0,

    pub fn retainForFrame(index: *ProseIndex, f: *b.Frame) !void {
        const shapes = &f.s.timeline.shapes;
        shapes.begin(f.c.serial);
        try shapes.prose_refs.append(f.s.allocator, index);
        index.refs += 1;
    }

    pub fn release(index: *ProseIndex) void {
        index.refs -= 1;
        if (index.refs != 0) return;
        const a = index.allocator;
        a.free(index.bytes);
        a.free(index.targets);
        index.runs.deinit(a);
        index.lines.deinit(a);
        a.destroy(index);
    }

    pub fn retainedBytes(index: *const ProseIndex) usize {
        return @sizeOf(ProseIndex) + index.bytes.len + index.targets.len + index.runs.capacity * @sizeOf(Run) + index.lines.capacity * @sizeOf(Line);
    }

    pub fn build(flow: *Flow, key: CacheKey) !*ProseIndex {
        const a = flow.f.s.allocator;
        const index = try a.create(ProseIndex);
        index.* = .{ .allocator = a, .key = key, .touched = flow.f.c.serial };
        errdefer index.release();
        // Parsed Markdown can be evicted independently of the line index.
        // Own each link target once, before bidi splitting duplicates runs.
        var target_len: usize = 0;
        for (flow.runs.items) |r| {
            if (r.style.url) |url| target_len += url.len;
            if (r.style.file) |path| target_len += path.len;
        }
        index.targets = try a.alloc(u8, target_len);
        var rest = index.targets;
        for (flow.runs.items) |*r| {
            inline for (.{ &r.style.url, &r.style.file }) |slot| {
                if (slot.*) |src| {
                    @memcpy(rest[0..src.len], src);
                    slot.* = rest[0..src.len];
                    rest = rest[src.len..];
                }
            }
        }
        index.bytes = try a.dupe(u8, flow.bytes.items);
        flow.capture = false;
        flow.index = index;
        defer flow.index = null;
        try flow.layout(false);
        index.height = flow.height;
        return index;
    }

    pub fn rowAt(index: *const ProseIndex, y: f32) usize {
        var lo: usize = 0;
        var hi = index.lines.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (index.lines.items[mid].y <= y) lo = mid + 1 else hi = mid;
        }
        return lo -| 1;
    }

    fn runAt(index: *const ProseIndex, offset: usize) usize {
        var lo: usize = 0;
        var hi = index.runs.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (index.runs.items[mid].end <= offset) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    /// Never split a wrapped file pill's background across two pages.
    pub fn pageRange(index: *const ProseIndex, top: f32, bottom: f32) [2]usize {
        const lines = index.lines.items;
        var first = (index.rowAt(top) -| 1) / 16 * 16;
        var end = @min(lines.len, (index.rowAt(bottom) + 17) / 16 * 16);
        const left = index.runAt(lines[first].start);
        if (left < index.runs.items.len) {
            const r = index.runs.items[left];
            if (r.style.file != null) while (first > 0 and lines[first].start > r.start) {
                first -= 1;
            };
        }
        const right = index.runAt(lines[end - 1].end);
        if (right < index.runs.items.len) {
            const r = index.runs.items[right];
            if (r.style.file != null and r.start < lines[end - 1].end) while (end < lines.len and lines[end - 1].end < r.end) {
                end += 1;
            };
        }
        return .{ first, end };
    }

    /// Reuse the original paragraph's embedding levels even when the visible
    /// slice starts mid-run. Only offsets within the page are local.
    pub fn materialize(index: *const ProseIndex, flow: *Flow, first: usize, end: usize, prose: b.w.Color) !void {
        const lines = index.lines.items[first..end];
        const from = lines[0].start;
        const to = lines[lines.len - 1].end;
        try flow.bytes.appendSlice(flow.temp(), index.bytes[from..to]);
        for (index.runs.items[index.runAt(from)..]) |r| {
            if (r.start >= to) break;
            var part = r;
            part.start = r.start -| from;
            part.end = @min(r.end, to) - from;
            part.ink = if (part.style.code) flow.f.c.palette.inline_code_fg else if (part.style.file != null) flow.f.c.palette.text else if (part.style.url != null) flow.f.c.palette.info else prose;
            try flow.runs.append(flow.temp(), part);
        }
        for (lines) |line| {
            const at = line.start - from;
            while (flow.first_run < flow.runs.items.len and flow.runs.items[flow.first_run].end <= at) flow.first_run += 1;
            _ = try flow.width(at, line.end - from, true);
        }
        flow.alignFilePills(0);
    }
};

pub const Flow = struct {
    f: *b.Frame,
    key: u64,
    selection_id: u64,
    area: b.R,
    line: f32,
    draw: bool,
    capture: bool = false,
    scratch: ?A = null,
    alignment: b.rich.markdown.Alignment = .unspecified,
    bytes: std.ArrayList(u8) = .empty,
    runs: std.ArrayList(Run) = .empty,
    fragments: std.ArrayList(Fragment) = .empty,
    rows: std.ArrayList(Row) = .empty,
    index: ?*ProseIndex = null,
    measure: ?text.Engine.ProseMeasure = null,
    probes: ?*WidthProbes = null,

    reveal: ?*const stream.StreamReveal = null,
    stream_context: stream.Context = .prose,
    source_cursor: usize = 0,
    projection: ?*const Projection = null,
    first_run: usize = 0,
    height: f32 = 0,
    first_baseline: f32 = 0,

    const WidthProbes = struct {
        const Entry = struct { bytes: []const u8 = "", width: f32 = 0 };
        window: text.Engine.ProseMeasure.Window = .{},
        repeated: [128]Entry = @splat(.{}),
    };

    pub fn init(f: *b.Frame, key: u64, r: b.R, line: f32, draw: bool) Flow {
        return .{ .f = f, .key = key, .selection_id = b.keyId(key, "text"), .area = r, .line = line, .draw = draw };
    }

    // A cached flow copies all runs, URLs and geometry before returning.
    // Reuse one arena for those temporary inputs instead of leaving every
    // measured paragraph in the selection frame until the next paint.
    pub fn beginCapture(flow: *Flow) usize {
        std.debug.assert(!flow.draw and flow.scratch == null);
        const s = &flow.f.s.timeline.shapes;
        s.begin(flow.f.c.serial);
        if (s.capture_arena == null) s.capture_arena = .init(flow.f.s.allocator);
        flow.scratch = s.capture_arena.?.allocator();
        flow.capture = true;
        return s.refs.items.len;
    }

    pub fn endCapture(flow: *Flow, mark: usize) void {
        const s = &flow.f.s.timeline.shapes;
        for (s.refs.items[mark..]) |*line| line.deinit();
        s.refs.shrinkRetainingCapacity(mark);
        _ = s.capture_arena.?.reset(.{ .retain_with_limit = 64 * 1024 });
        flow.scratch = null;
    }

    fn temp(flow: *const Flow) A {
        return flow.scratch orelse flow.f.c.temp();
    }

    pub fn run(flow: *Flow, bytes: []const u8, style: Style, ink: b.w.Color) !void {
        if (bytes.len == 0) return;
        const a = flow.temp();
        const start = flow.bytes.items.len;
        try flow.bytes.appendSlice(a, bytes);
        try flow.runs.append(a, .{ .start = start, .end = flow.bytes.items.len, .style = style, .ink = ink, .control_start = start, .source_start = flow.source_cursor });
        flow.source_cursor += bytes.len;
    }

    // Measure whole shaped runs at their actual line edges. The committing pass
    // takes ownership of those same shapes and aligns them to one baseline.
    fn width(flow: *Flow, start: usize, end: usize, commit: bool) !f32 {
        const c = flow.f.c;
        const buf = flow.bytes.items;
        var x: f32 = 0;
        var ascent: f32 = 0;
        var descent: f32 = 0;
        const first = flow.fragments.items.len;
        for (flow.runs.items[flow.first_run..], flow.first_run..) |r, ri| {
            if (r.start >= end) break;
            const lo = @max(start, r.start);
            const hi = @min(end, r.end);
            if (lo >= hi) continue;
            const s = r.style;
            const raw = buf[lo..hi];
            if (!commit) if (flow.measure) |m| {
                const probes = flow.probes.?;
                const hit = &probes.repeated[std.hash.Wyhash.hash(0, raw) % probes.repeated.len];
                if (!std.mem.eql(u8, hit.bytes, raw)) hit.* = .{
                    .bytes = raw,
                    .width = (try m.rangeWidth(&c.text, &probes.window, buf[0..r.end], lo, hi)) / c.scale,
                };
                x += hit.width;
                continue;
            };
            const expanded = if (std.mem.indexOfScalar(u8, raw, '\t') != null) try std.mem.replaceOwned(u8, flow.temp(), raw, "\t", "    ") else null;
            defer if (expanded) |bytes| flow.temp().free(bytes);
            var shaped = try c.text.shapeSingleLine(expanded orelse raw, s.spec(c.scale));
            var retained = false;
            defer if (!retained) shaped.deinit();
            ascent = @max(ascent, shaped.ascent / c.scale);
            descent = @max(descent, shaped.descent / c.scale);
            const pill = s.capsule();
            const before: f32 = if (pill and lo > start and !whitespaceBefore(buf, lo)) 2 else 0;
            const after: f32 = if (pill and hi < end and !whitespaceAt(buf, hi) and !flow.runs.items[ri + 1].style.capsule()) 2 else 0;
            x += before;
            const pad: f32 = if (s.file != null) 21 else if (pill) 5 else 0;
            const w = pad + shaped.width / c.scale + @as(f32, if (pill) 5 else 0);
            if (commit and (flow.draw or flow.capture)) {
                const refs = &flow.f.s.timeline.shapes;
                refs.begin(c.serial);
                try refs.refs.append(flow.f.s.allocator, shaped);
                retained = true;
                const h = if (pill) @min(flow.line - 2, (if (s.file != null) s.size / 0.90 else s.size) + 6) else flow.line;
                try flow.fragments.append(flow.temp(), .{
                    .start = lo,
                    .end = hi,
                    .run = r,
                    .before = before,
                    .after = after,
                    .tabbed = if (expanded != null) raw else null,
                    .line = shaped,
                    .x = flow.area.x + x + pad,
                    .box = b.rect(flow.area.x + x, flow.area.y + flow.height + (flow.line - h) / 2, w, h),
                });
            }
            x += w + after;
        }
        if (commit) {
            const baseline = flow.area.y + flow.height + (flow.line - ascent - descent) / 2 + ascent;
            if (flow.height == 0) flow.first_baseline = baseline;
            const slack = @max(0, flow.area.w - x);
            const shift: f32 = switch (flow.alignment) {
                .center => slack / 2,
                .right => slack,
                else => 0,
            };
            const fragments = flow.fragments.items[first..];
            visualOrder(fragments, flow.area.x);
            for (fragments) |*frag| {
                frag.baseline = baseline;
                frag.x += shift;
                frag.box.x += shift;
            }
            if (flow.draw or flow.capture) try flow.rows.append(flow.temp(), .{ .start = start, .first = first, .end = flow.fragments.items.len });
            flow.height += flow.line;
        }
        return x;
    }

    // Return the number of consecutive candidate ends that fit. The estimate
    // only chooses the first probe. Actual shaped widths decide every break.
    fn fitting(flow: *Flow, start: usize, ends: []const usize, spaced: bool, previous: usize) !usize {
        if (ends.len == 0) return 0;
        var lo: usize = 0;
        var hi: usize = 1;
        bracket: {
            // Consecutive rows of a long paragraph usually hold a similar
            // number of words (or graphemes for an unbroken token).
            const guess = @min(previous, ends.len);
            if (guess > 0 and ends[guess - 1] - start <= 2048) {
                if (try flow.width(start, ends[guess - 1], false) <= flow.area.w) {
                    if (guess == ends.len or try flow.width(start, ends[guess], false) > flow.area.w) return guess;
                    lo = guess + 1;
                    if (lo == ends.len) return lo;
                    hi = lo + 1;
                } else {
                    if (guess == 1 or try flow.width(start, ends[guess - 2], false) <= flow.area.w) return guess - 1;
                    hi = guess - 1;
                    break :bracket;
                }
            }
            if (lo == 0 and ends.len <= 64 and ends[ends.len - 1] - start <= 2048) {
                const last = ends[ends.len - 1];
                const total = try flow.width(start, last, false);
                if (total <= flow.area.w) return ends.len;
                if (spaced and ends.len > 1 and flow.area.w > 0) {
                    // A short line of ASCII words often fits within one word
                    // of its proportional byte count. Check both sides before
                    // falling back to binary search over the remaining range.
                    const target = b.num(last - start) * (flow.area.w / total);
                    var probe: usize = 1;
                    while (probe < ends.len - 1 and b.num(ends[probe] - start) <= target) probe += 1;
                    if (try flow.width(start, ends[probe - 1], false) <= flow.area.w) {
                        if (probe + 1 == ends.len or try flow.width(start, ends[probe], false) > flow.area.w) return probe;
                        lo = probe + 1;
                        hi = ends.len;
                    } else {
                        if (probe == 1 or try flow.width(start, ends[probe - 2], false) <= flow.area.w) return probe - 1;
                        hi = probe - 1;
                    }
                    break :bracket;
                }
            }
            // Bracket the end of the line with exponential probes.
            while (try flow.width(start, ends[hi - 1], false) <= flow.area.w) {
                lo = hi;
                if (hi == ends.len) return hi;
                hi = @min(hi * 2, ends.len);
            }
        }
        while (hi > lo + 1) {
            const mid = lo + (hi - lo) / 2;
            if (try flow.width(start, ends[mid - 1], false) <= flow.area.w) lo = mid else hi = mid;
        }
        return lo;
    }

    fn placeRow(flow: *Flow, start: usize, end: usize) !void {
        if (flow.index) |index| {
            try index.lines.append(flow.f.s.allocator, .{ .start = @intCast(start), .end = @intCast(end), .y = flow.height });
            flow.height += flow.line;
        } else if (!flow.draw and !flow.capture and flow.height > 0) {
            flow.height += flow.line;
        } else {
            _ = try flow.width(start, end, true);
        }
    }

    fn paragraph(flow: *Flow, logical: []const Run, start: usize, end: usize) !void {
        flow.runs.clearRetainingCapacity();
        flow.first_run = 0;
        const a = flow.f.s.allocator;
        const scratch = &flow.f.s.timeline.shapes;
        const buf = flow.bytes.items[0..end];
        const printable = for (buf[start..end]) |ch| {
            if (ch < 32 or ch > 126) break false;
        } else true;
        const han = if (!printable and flow.index != null and end - start >= 2048 and logical.len == 1 and !logical[0].style.capsule())
            text.Engine.hanMeasure(logical[0].style.spec(flow.f.c.scale), buf[start..end])
        else
            null;
        const simple_ltr = printable or han != null;
        if (!simple_ltr) {
            try scratch.levels.resize(a, end - start);
            _ = unicode.bidi.levels(buf[start..], null, scratch.levels.items);
        }
        defer if (scratch.levels.capacity > 64 * 1024) scratch.levels.clearAndFree(a);
        const levels = scratch.levels.items;
        for (logical) |r| {
            if (r.start >= end) break;
            var from = @max(start, r.start);
            const limit = @min(end, r.end);
            while (from < limit) {
                var part = r;
                part.level = if (simple_ltr) 0 else levels[from - start];
                const different = if (simple_ltr) null else std.mem.findNone(u8, levels[from - start .. limit - start], &.{part.level});
                part.mixed = r.style.capsule() and different != null;
                part.start = from;
                part.end = if (part.mixed or different == null) limit else from + different.?;
                try flow.runs.append(flow.temp(), part);
                from = part.end;
            }
        }
        if (flow.index) |index| try index.runs.appendSlice(a, flow.runs.items);
        if (start == end) return flow.placeRow(start, end);
        const legal = &scratch.breaks;
        const emergency = &scratch.clusters;
        legal.clearRetainingCapacity();
        emergency.clearRetainingCapacity();
        defer if (legal.capacity > 8192) legal.clearAndFree(a);
        defer if (emergency.capacity > 8192) emergency.clearAndFree(a);
        const words = printable and for (flow.runs.items) |item| {
            if (item.style.capsule()) break false;
        } else true;
        var at = start;
        var next = unicode.line.next(buf, at).end;
        if (words) {
            // Every printable ASCII byte is a complete grapheme. Only store
            // legal breaks unless a token actually needs emergency wrapping.
            while (next < end) : (next = unicode.line.next(buf, next).end) try legal.append(a, next);
            try legal.append(a, end);
        } else {
            var clusters = try unicode.graphemes(buf[start..]);
            var ri = flow.first_run;
            while (clusters.next()) |cluster| {
                at += cluster.len;
                while (next < at) next = unicode.line.next(buf, next).end;
                while (flow.runs.items[ri].end < at) ri += 1;
                const r = flow.runs.items[ri];
                const object_edge = at == r.end and (r.style.capsule() or (ri + 1 < flow.runs.items.len and flow.runs.items[ri + 1].style.capsule()));
                if ((at == next and (!r.style.capsule() or at == r.end)) or
                    (object_edge and (at == end or (!gluedToPrevious(buf[at..]) and !whitespaceAt(buf, at)))))
                    try legal.append(a, at);
                if (at == end or !gluedToPrevious(buf[at..])) try emergency.append(a, at);
            }
        }
        const spaced = words and blk: {
            for (legal.items[0 .. legal.items.len - 1]) |stop| if (buf[stop - 1] != ' ') break :blk false;
            break :blk true;
        };
        if (flow.index != null and end - start >= 2048 and (words or (flow.runs.items.len == 1 and !flow.runs.items[0].style.capsule()))) {
            const spec = flow.runs.items[0].style.spec(flow.f.c.scale);
            const probe = if (!printable) (if (logical.len == 1) han else text.Engine.hanMeasure(spec, buf[start..end])) else for (flow.runs.items) |r| {
                if (!std.meta.eql(r.style.spec(flow.f.c.scale), spec)) break null;
            } else flow.f.c.text.asciiMeasure(spec);
            if (probe) |measure| {
                if (flow.probes == null) flow.probes = try flow.temp().create(WidthProbes);
                flow.probes.?.* = .{};
                flow.measure = measure;
                if (flow.runs.items.len == 1) flow.measure.?.beginBatch(&flow.f.c.text, a, end - start);
            }
        }
        defer {
            if (flow.measure) |*m| m.endBatch(a);
            flow.measure = null;
        }
        const para_first_frag = flow.fragments.items.len;
        at = start;
        var li: usize = 0;
        var ei: usize = 0;
        var last_words: usize = 0;
        var last_clusters: usize = 0;
        while (at < end) {
            while (flow.runs.items[flow.first_run].end <= at) flow.first_run += 1;
            if (words) {
                while (li < legal.items.len and legal.items[li] <= at) li += 1;
                // Do not shape the entire remainder of an unbroken log or
                // generated token again on every row. The emergency search
                // still considers all legal stops up to its measured end.
                const fits = if (li < legal.items.len and legal.items[li] - at > 2048)
                    0
                else
                    try flow.fitting(at, legal.items[li..], spaced, last_words);
                if (fits != 0) {
                    if (flow.index != null) last_words = fits;
                    li += fits;
                    const stop = legal.items[li - 1];
                    try flow.placeRow(at, stop);
                    at = stop;
                    continue;
                }
            }
            const fit = if (words) blk: {
                var count = @min(end - at, 256);
                while (true) {
                    try emergency.resize(a, count);
                    for (emergency.items, at + 1..) |*offset, n| offset.* = n;
                    const n = try flow.fitting(at, emergency.items, false, last_clusters);
                    if (n < count or count == end - at) break :blk n;
                    count = @min(end - at, count * 2);
                }
            } else blk: {
                while (emergency.items[ei] <= at) ei += 1;
                break :blk try flow.fitting(at, emergency.items[ei..], false, last_clusters);
            };
            if (flow.index != null) last_clusters = fit;
            const max_end = emergency.items[ei + (fit -| 1)];
            // Keep continuation rows of a wrapped file pill dedicated to that pill so
            // trailing prose begins cleanly below the unified pill rather than inside it.
            const first_r = flow.runs.items[flow.first_run];
            const line_cap = if (first_r.style.file != null and at > first_r.start)
                @min(max_end, first_r.end)
            else
                max_end;
            var stop = line_cap;
            while (li < legal.items.len and legal.items[li] <= line_cap) : (li += 1) {
                if (legal.items[li] > at) stop = legal.items[li];
            }
            try flow.placeRow(at, stop);
            at = stop;
        }
        flow.alignFilePills(para_first_frag);
    }

    fn alignFilePills(flow: *Flow, para_first_frag: usize) void {
        // Align multi-line wrapped file pills so every line shares one uniform pill box
        // and continuation lines stay left-aligned beneath the first line's text.
        const frags = flow.fragments.items[para_first_frag..];
        var fi: usize = 0;
        while (fi < frags.len) {
            if (frags[fi].run.style.file == null) {
                fi += 1;
                continue;
            }
            var fe = fi + 1;
            while (fe < frags.len and sameFileRun(frags[fi], frags[fe])) fe += 1;
            const starts_row = fi == 0 or frags[fi - 1].box.y + 0.5 < frags[fi].box.y;
            if (fe - fi > 1 and starts_row) {
                var max_w: f32 = 0;
                for (frags[fi..fe]) |fg| max_w = @max(max_w, fg.box.w);
                const slack = @max(0, flow.area.w - max_w);
                const shift: f32 = switch (flow.alignment) {
                    .center => slack / 2,
                    .right => slack,
                    else => 0,
                };
                for (frags[fi..fe]) |*fg| {
                    const text_dx = fg.x - fg.box.x;
                    fg.box.x = flow.area.x + shift;
                    fg.box.w = max_w;
                    fg.x = fg.box.x + text_dx;
                }
            }
            fi = fe;
        }
    }

    pub fn layout(flow: *Flow, omit_terminal_line: bool) !void {
        try flow.layoutFrom(0, omit_terminal_line);
    }

    /// The table index only needs row heights. For a single, short LTR
    /// span use the same shaped width (including pill padding) that decides
    /// the final line break, without building break and cluster arrays.
    pub fn measureCellHeight(flow: *Flow) !f32 {
        const bytes = flow.bytes.items;
        if (flow.runs.items.len == 1 and bytes.len <= 64) {
            for (bytes) |byte| {
                if (byte < 32 or byte > 126) break;
            } else {
                if (try flow.width(0, bytes.len, false) <= flow.area.w) return flow.line;
            }
        }
        try flow.layout(false);
        return flow.height;
    }

    fn layoutFrom(flow: *Flow, start_byte: usize, omit_terminal_line: bool) !void {
        const buf = flow.bytes.items;
        var logical = flow.runs.items;
        flow.runs = .empty;
        while (logical.len != 0 and logical[0].end <= start_byte) logical = logical[1..];
        var start: usize = start_byte;
        var it = (try std.unicode.Utf8View.init(buf[start_byte..])).iterator();
        while (it.nextCodepointSlice()) |cp| {
            switch (try std.unicode.utf8Decode(cp)) {
                10...13, 0x85, 0x2028, 0x2029 => {},
                else => continue,
            }
            const abs_end = start_byte + it.i - cp.len;
            try flow.paragraph(logical, start, abs_end);
            if (cp[0] == '\r' and start_byte + it.i < buf.len and buf[start_byte + it.i] == '\n') it.i += 1;
            start = start_byte + it.i;
            while (logical.len != 0 and logical[0].end <= start) logical = logical[1..];
        }
        if (start < buf.len or start == 0 or !omit_terminal_line) try flow.paragraph(logical, start, buf.len);
    }

    fn materializeFromStreamingCache(flow: *Flow, cache: *const StreamingProseCache, orig_area: b.R) !void {
        const total_h = cache.frozen_height + cache.tail_height;
        flow.height = total_h;
        flow.first_baseline = orig_area.y + (if (cache.frozen_rows.items.len > 0) cache.frozen_first_baseline else cache.tail_first_baseline);
        if (!flow.draw and !flow.capture) return;
        const c = flow.f.c;
        const a = flow.temp();
        const frozen_f = cache.frozen_fragments.items;
        const tail_f = cache.tail_fragments.items;
        const frozen_r = cache.frozen_rows.items;
        const tail_r = cache.tail_rows.items;
        flow.fragments.clearRetainingCapacity();
        flow.rows.clearRetainingCapacity();
        try flow.fragments.ensureTotalCapacity(a, frozen_f.len + tail_f.len);
        try flow.rows.ensureTotalCapacity(a, frozen_r.len + tail_r.len);
        const refs = &flow.f.s.timeline.shapes;
        refs.begin(c.serial);
        try refs.refs.ensureUnusedCapacity(flow.f.s.allocator, frozen_f.len + tail_f.len);
        for (frozen_f) |src| {
            var dst = src;
            dst.x += orig_area.x;
            dst.box.x += orig_area.x;
            dst.box.y += orig_area.y;
            dst.baseline += orig_area.y;
            dst.line = src.line.retain();
            refs.refs.appendAssumeCapacity(dst.line);
            flow.fragments.appendAssumeCapacity(dst);
        }
        for (tail_f) |src| {
            var dst = src;
            dst.x += orig_area.x;
            dst.box.x += orig_area.x;
            dst.box.y += orig_area.y;
            dst.baseline += orig_area.y;
            dst.line = src.line.retain();
            refs.refs.appendAssumeCapacity(dst.line);
            flow.fragments.appendAssumeCapacity(dst);
        }
        for (frozen_r) |r| flow.rows.appendAssumeCapacity(r);
        const f_off = frozen_f.len;
        for (tail_r) |r| {
            flow.rows.appendAssumeCapacity(.{
                .start = r.start,
                .first = r.first + f_off,
                .end = r.end + f_off,
            });
        }
    }

    fn findSafeSplitRow(rows: []const Row, frags: []const Fragment, buf: []const u8) usize {
        if (rows.len < 4) return 0;
        var split = rows.len - 2;
        while (split > 0) : (split -= 1) {
            const r = rows[split];
            const prev = rows[split - 1];
            if (r.start <= prev.start or r.start >= buf.len) continue;
            if (r.first >= r.end) continue;
            if (buf[r.start - 1] == '\r') continue;
            // Never split inside a multi-line wrapped file pill.
            if (r.first < frags.len and frags[r.first].run.style.file != null) continue;
            if (prev.end > prev.first and prev.end <= frags.len and frags[prev.end - 1].run.style.file != null) continue;
            return split;
        }
        return 0;
    }

    /// Layout an actively streaming prose block reusing frozen wrapped prefix rows and
    /// caching the tail across `measureLiveTail` (`draw=false`) and `row()` (`draw=true`).
    pub fn layoutWithStreamingCache(flow: *Flow, cache: *StreamingProseCache, lk: StreamingLayoutKey) !void {
        const buf = flow.bytes.items;
        const orig_runs = flow.runs.items;
        const orig_area = flow.area;
        const full_bytes_sig = std.hash.Wyhash.hash(0x57ea9a4a, buf);
        const full_runs_sig = hashRunsPrefix(orig_runs, buf.len);

        const same_lk = if (cache.layout_key) |prev_lk|
            std.meta.eql(prev_lk, lk) and cache.alignment == flow.alignment
        else
            false;

        // Fast path 1: exact same content & layout key (e.g. `row()` right after `measureLiveTail`).
        if (same_lk and cache.tail_full_len == buf.len and
            cache.tail_bytes_sig == full_bytes_sig and cache.tail_runs_sig == full_runs_sig and
            (cache.frozen_rows.items.len + cache.tail_rows.items.len > 0 or buf.len == 0))
        {
            flow.runs.clearRetainingCapacity();
            try flow.materializeFromStreamingCache(cache, orig_area);
            return;
        }

        // Fast path 2: append-only growth after frozen LTR prefix rows.
        const can_resume_frozen = same_lk and
            cache.frozen_byte_end > 0 and
            cache.frozen_byte_end < buf.len and
            cache.frozen_bytes_sig == std.hash.Wyhash.hash(0x57ea9a4a, buf[0..cache.frozen_byte_end]) and
            cache.frozen_runs_sig == hashRunsPrefix(orig_runs, cache.frozen_byte_end) and
            !hasRtlBytes(buf[cache.frozen_byte_end..]);

        if (!can_resume_frozen) {
            cache.reset(lk, flow.alignment);
        } else {
            cache.clearTail();
        }

        const start_byte = cache.frozen_byte_end;
        const prev_capture = flow.capture;
        flow.capture = true;
        flow.area = b.rect(0, 0, orig_area.w, 0);
        flow.height = cache.frozen_height;
        flow.first_baseline = 0;
        flow.fragments.clearRetainingCapacity();
        flow.rows.clearRetainingCapacity();
        defer {
            flow.capture = prev_capture;
            flow.area = orig_area;
        }

        try flow.layoutFrom(start_byte, false);
        cache.layout_rows_built += flow.rows.items.len;

        const new_rows = flow.rows.items;
        const new_frags = flow.fragments.items;
        var promote: usize = 0;
        if (!hasRtlBytes(buf[start_byte..]) and (start_byte > 0 or !hasRtlBytes(buf))) {
            promote = findSafeSplitRow(new_rows, new_frags, buf);
        }

        const promoted_frag_end: usize = if (promote > 0) new_rows[promote].first else 0;
        if (promote > 0) {
            const f_base = cache.frozen_fragments.items.len;
            const fa = cache.frozen_arena.allocator();
            try cache.frozen_fragments.ensureUnusedCapacity(cache.allocator, promoted_frag_end);
            for (new_frags[0..promoted_frag_end]) |src| {
                cache.frozen_fragments.appendAssumeCapacity(try cloneFragmentToArena(fa, src));
            }
            try cache.frozen_rows.ensureUnusedCapacity(cache.allocator, promote);
            for (new_rows[0..promote]) |r| {
                cache.frozen_rows.appendAssumeCapacity(.{
                    .start = r.start,
                    .first = r.first + f_base,
                    .end = r.end + f_base,
                });
            }
            if (cache.frozen_height == 0 and promoted_frag_end > 0) {
                cache.frozen_first_baseline = flow.first_baseline;
            }
            cache.frozen_height += @as(f32, @floatFromInt(promote)) * flow.line;
            cache.frozen_byte_end = new_rows[promote].start;
            cache.frozen_bytes_sig = std.hash.Wyhash.hash(0x57ea9a4a, buf[0..cache.frozen_byte_end]);
            cache.frozen_runs_sig = hashRunsPrefix(orig_runs, cache.frozen_byte_end);
        }

        const ta = cache.tail_arena.allocator();
        const tail_frags = new_frags[promoted_frag_end..];
        const tail_rows = new_rows[promote..];
        try cache.tail_fragments.ensureUnusedCapacity(cache.allocator, tail_frags.len);
        for (tail_frags) |src| {
            cache.tail_fragments.appendAssumeCapacity(try cloneFragmentToArena(ta, src));
        }
        try cache.tail_rows.ensureUnusedCapacity(cache.allocator, tail_rows.len);
        for (tail_rows) |r| {
            cache.tail_rows.appendAssumeCapacity(.{
                .start = r.start,
                .first = r.first - promoted_frag_end,
                .end = r.end - promoted_frag_end,
            });
        }
        cache.tail_full_len = buf.len;
        cache.tail_bytes_sig = full_bytes_sig;
        cache.tail_runs_sig = full_runs_sig;
        cache.tail_height = flow.height - cache.frozen_height;
        if (cache.frozen_rows.items.len == 0) {
            cache.tail_first_baseline = flow.first_baseline;
        }

        // Restore `orig_area` and populate `flow` for caller (paint / height).
        flow.area = orig_area;
        flow.capture = prev_capture;
        try flow.materializeFromStreamingCache(cache, orig_area);
    }

    fn sourceByte(flow: *const Flow, frag: Fragment, display_byte: usize) usize {
        const at = frag.run.source_start + (if (frag.run.style.file != null) 0 else display_byte - frag.run.control_start);
        return if (flow.projection) |p| p.original(at) else at;
    }

    fn fragmentEffect(flow: *const Flow, frag: Fragment) stream.Effect {
        const ctx: stream.Context = if (frag.run.style.code or frag.run.style.mono) .code else flow.stream_context;
        return flow.f.s.stream_config.resolveEffect(ctx);
    }

    fn fadeDecoration(flow: *Flow, frag: Fragment, first: usize) void {
        const track = flow.reveal orelse return;
        const c = flow.f.c;
        const sample = track.sampleAt(b.live_shimmer.indicatorTime(flow.f, c.now), flow.sourceByte(frag, frag.start));
        stream.applyDecorationReveal(c, first, c.scene.clips.items.len, sample, flow.fragmentEffect(frag));
    }

    pub fn toCached(flow: *const Flow, allocator: A, cache_key: CacheKey, touched: u64) !*CachedFlow {
        const self = try allocator.create(CachedFlow);
        errdefer allocator.destroy(self);
        const frag_off: usize = 0;
        const row_off = std.mem.alignForward(usize, frag_off + flow.fragments.items.len * @sizeOf(Fragment), @alignOf(Row));
        const bytes_off = row_off + flow.rows.items.len * @sizeOf(Row);
        var str_off = bytes_off + flow.bytes.items.len;
        for (flow.fragments.items) |src| {
            if (src.run.style.file) |p| str_off += p.len;
            if (src.run.style.url) |u| str_off += u.len;
        }
        const total = str_off;
        const backing: []align(cached_flow_align) u8 = if (total > 0)
            try allocator.alignedAlloc(u8, .fromByteUnits(cached_flow_align), total)
        else
            &.{};
        errdefer if (backing.len > 0) allocator.free(backing);
        const frags: []Fragment = if (flow.fragments.items.len > 0)
            @as([*]Fragment, @ptrCast(@alignCast(backing.ptr + frag_off)))[0..flow.fragments.items.len]
        else
            &.{};
        const rows: []Row = if (flow.rows.items.len > 0)
            @as([*]Row, @ptrCast(@alignCast(backing.ptr + row_off)))[0..flow.rows.items.len]
        else
            &.{};
        const bytes: []u8 = if (flow.bytes.items.len > 0)
            backing[bytes_off..][0..flow.bytes.items.len]
        else
            &.{};
        if (flow.rows.items.len > 0) @memcpy(rows, flow.rows.items);
        if (flow.bytes.items.len > 0) @memcpy(bytes, flow.bytes.items);
        var cursor = bytes_off + flow.bytes.items.len;
        for (flow.fragments.items, frags) |src, *dst| {
            dst.* = src;
            dst.x -= flow.area.x;
            dst.box.x -= flow.area.x;
            dst.box.y -= flow.area.y;
            dst.baseline -= flow.area.y;
            if (src.run.style.file) |p| {
                const copy = backing[cursor..][0..p.len];
                @memcpy(copy, p);
                cursor += p.len;
                dst.run.style.file = copy;
            }
            if (src.run.style.url) |u| {
                const copy = backing[cursor..][0..u.len];
                @memcpy(copy, u);
                cursor += u.len;
                dst.run.style.url = copy;
            }
            dst.tabbed = if (src.tabbed != null) bytes[src.start..src.end] else null;
            dst.line = src.line.retain();
        }
        self.* = .{
            .allocator = allocator,
            .backing = backing,
            .refs = 1,
            .key = cache_key,
            .touched = touched,
            .bytes = bytes,
            .rows = rows,
            .fragments = frags,
            .height = flow.height,
            .first_baseline = flow.first_baseline - flow.area.y,
            .line = flow.line,
        };
        return self;
    }

    pub fn paint(flow: *Flow) !void {
        return flow.paintWindow(null);
    }

    pub fn paintWindow(flow: *Flow, window: ?SelectionWindow) !void {
        if (!flow.draw) return;
        const c = flow.f.c;
        const bounds = b.rect(flow.area.x, flow.area.y, flow.area.w, flow.height);
        if (bounds.isEmpty() or flow.rows.items.len == 0 or flow.bytes.items.len == 0) return;
        const geom = try c.temp().create(Geometry);
        geom.* = .{ .fragments = flow.fragments.items, .rows = flow.rows.items, .bounds = bounds, .scale = c.scale, .height = flow.line };
        try geom.register(c, flow.selection_id, flow.bytes.items, window);
        if (bounds.intersect(c.layer.clip).isEmpty()) return;
        const vis = visibleFragmentRange(flow.rows.items, bounds, flow.line, c.layer.clip);
        if (vis.first >= vis.end) {
            try c.paintSelectionFor(flow.selection_id, c.palette.selection_bg);
            return;
        }
        const visible_frags = flow.fragments.items[vis.first..vis.end];
        var needs_clip = false;
        for (visible_frags) |frag| {
            if (frag.box.x < bounds.x - 0.5 or frag.box.right() > bounds.right() + 0.5 or
                frag.box.y < bounds.y - 0.5 or frag.box.bottom() > bounds.bottom() + 0.5)
            {
                needs_clip = true;
                break;
            }
        }
        if (needs_clip) try c.scene.pushClip(c.pixels(bounds), 0);
        defer if (needs_clip) c.scene.popClip() catch unreachable;
        const text_context = c.contextClick(flow.selection_id);
        for (visible_frags, vis.first..) |frag, gi| {
            const s = frag.run.style;
            if (s.file != null) {
                const grp = filePillBounds(flow.fragments.items, gi, 0, 0);
                // Render one unified pill + single control for a wrapped file link.
                if (gi > grp.first and gi > vis.first) continue;
                const pill_box = grp.box;
                if (pill_box.intersect(c.layer.clip).isEmpty()) continue;
                var hit: b.w.Interaction = .{};
                if (s.url) |url| {
                    const link_id = b.w.childId(s.control, 0);
                    hit = try c.control(link_id, pill_box.intersect(bounds), true);
                    if (c.contextClick(link_id) != null) try flow.f.setContextLink(url);
                    if (hit.clicked) {
                        if (s.preview_web) {
                            try flow.f.emit(.{ .preview_local_web = url });
                        } else {
                            try flow.f.emit(.{ .open_link = url });
                        }
                    }
                }
                const first = c.scene.items.items.len;
                try c.border(pill_box, 5, if (hit.hovered) c.palette.surface_hover else c.palette.surface, if (hit.focused and c.focus_visible) c.palette.focus else c.palette.border_subtle, 0.8);
                flow.fadeDecoration(flow.fragments.items[grp.first], first);
                continue;
            }
            const box = frag.box;
            if (box.intersect(c.layer.clip).isEmpty()) continue;
            var hit: b.w.Interaction = .{};
            if (s.url) |url| {
                const link_id = b.w.childId(s.control, frag.start - frag.run.control_start);
                hit = try c.control(link_id, box.intersect(bounds), true);
                if (c.contextClick(link_id) != null) try flow.f.setContextLink(url);
                if (hit.clicked) {
                    try flow.f.emit(.{ .open_link = url });
                }
            } else if (s.code and text_context != null and box.contains(text_context.?)) {
                // A wrapped inline path still refers to the whole code span.
                const code = flow.bytes.items[frag.run.start..frag.run.end];
                const ext = std.fs.path.extension(code);
                if (std.mem.indexOfAny(u8, code, "/\\") != null or
                    std.ascii.startsWithIgnoreCase(code, "mailto:") or
                    (ext.len > 1 and std.ascii.isAlphabetic(ext[1]) and std.mem.indexOfAny(u8, code, " \t") == null))
                {
                    try flow.f.setContextLink(code);
                }
            }
            const first = c.scene.items.items.len;
            if (s.code) {
                try c.border(box, 5, c.palette.inline_code_bg, c.palette.inline_code_border, 0.5);
                flow.fadeDecoration(frag, first);
            }
        }
        try c.paintSelectionFor(flow.selection_id, c.palette.selection_bg);
        for (visible_frags) |frag| {
            if (frag.box.intersect(c.layer.clip).isEmpty()) continue;
            const s = frag.run.style;
            if (s.file) |path| {
                // Draw the file icon once on the first line of the pill, never on wrapped continuation lines.
                if (frag.start == frag.run.control_start) {
                    const first = c.scene.items.items.len;
                    try c.fileIcon(path, b.rect(frag.box.x + 4, frag.box.y + (frag.box.h - 15) / 2, 15, 15));
                    flow.fadeDecoration(frag, first);
                }
            }
            const first_glyph = c.scene.items.items.len;
            try frag.line.emit(c.scene, frag.x * c.scale, frag.baseline * c.scale, frag.run.ink);
            if (flow.reveal) |track| {
                if (flow.sourceByte(frag, frag.end - 1) >= track.settledPrefix()) {
                    const emitted = c.scene.items.items[first_glyph..];
                    if (emitted.len > 0) {
                        const infos = try c.temp().alloc(stream.GlyphInfo, emitted.len);
                        const sample_time = b.live_shimmer.indicatorTime(flow.f, c.now);
                        for (emitted, infos) |item, *info| {
                            const q = item.i.rect;
                            const center = q[0] + q[2] / 2 - frag.x * c.scale;
                            const caret = frag.line.byteOffsetAtX(center);
                            // Hit testing returns the nearest caret, including the
                            // far edge. Sample the glyph on this side of that edge.
                            const edge = frag.line.xForByteOffset(caret);
                            const trailing = if (frag.run.level % 2 == 0) edge > center else edge < center;
                            const byte = @min(frag.end - 1, frag.start + (frag.sourceOffset(caret) -| @intFromBool(trailing)));
                            const src_byte = flow.sourceByte(frag, byte);
                            info.* = .{
                                .sample = track.sampleAt(sample_time, src_byte),
                                .byte_offset = src_byte,
                            };
                        }
                        try stream.applyGlyphsReveal(c, first_glyph, infos, flow.fragmentEffect(frag), s.spec(c.scale), s.size);
                    }
                }
            }
            const decoration = c.scene.items.items.len;
            if (s.underline) try c.box(b.rect(frag.x, frag.baseline + 1.5, frag.line.width / c.scale, 1 / c.scale), 0, frag.run.ink);
            if (s.strike) try c.box(b.rect(frag.x, frag.baseline - s.size * 0.30, frag.line.width / c.scale, 1 / c.scale), 0, frag.run.ink);
            if (s.underline or s.strike) flow.fadeDecoration(frag, decoration);
        }
    }
};

// UAX #9 L2 across style boundaries. Each shaped directional run already
// carries its own visual glyph order and grapheme carets.
fn visualOrder(fragments: []Fragment, left: f32) void {
    var level: u8 = 0;
    for (fragments) |frag| level = @max(level, frag.run.level);
    if (level == 0) return;
    while (level != 0) : (level -= 1) {
        var i: usize = 0;
        while (i < fragments.len) {
            const start = i;
            while (i < fragments.len and fragments[i].run.level >= level) i += 1;
            std.mem.reverse(Fragment, fragments[start..i]);
            if (i < fragments.len) i += 1;
        }
    }
    var x = left;
    for (fragments) |*frag| {
        const rtl = frag.run.level % 2 != 0;
        x += if (rtl) frag.after else frag.before;
        frag.x = x + (frag.x - frag.box.x);
        frag.box.x = x;
        x += frag.box.w + (if (rtl) frag.before else frag.after);
    }
}

fn whitespaceAt(buf: []const u8, at: usize) bool {
    if (at >= buf.len) return false;
    const len = std.unicode.utf8ByteSequenceLength(buf[at]) catch return false;
    if (at + len > buf.len) return false;
    const cp = std.unicode.utf8Decode(buf[at..][0..len]) catch return false;
    return unicode.isWhitespace(cp);
}

fn whitespaceBefore(buf: []const u8, end: usize) bool {
    if (end == 0 or end > buf.len) return false;
    var at = end - 1;
    while (at > 0 and buf[at] & 0xc0 == 0x80) at -= 1;
    return whitespaceAt(buf, at);
}

fn gluedToPrevious(bytes: []const u8) bool {
    if (bytes.len == 0) return false;
    const len = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return false;
    if (len > bytes.len) return false;
    const cp = std.unicode.utf8Decode(bytes[0..len]) catch return false;
    return switch (cp) {
        '，', '。', '：', '；', '！', '？', '）', '》', '】', '、', '」', '』', '〉', '〕', '］', '｝', '．' => true,
        else => false,
    };
}

test "prose wraps at the last exactly measured word across widths and style changes" {
    const t = std.testing;
    const a = t.allocator;
    const c = try b.C.init(a, null);
    defer c.deinit();
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    var store = try b.Store.init(a, "test");
    defer store.deinit();
    var frame = b.Frame{ .c = c, .s = &work, .store = &store, .snap = .{} };
    try c.beginFrame(1200, 640, 2, 1);
    const Input = struct {
        fn append(flow: *Flow, tail: []const u8) !void {
            const p = flow.f.c.palette;
            try flow.run("An illi WWW note with a sum", .{}, p.text);
            try flow.run("mary and ", .{ .weight = .semibold, .size = 17 }, p.text_muted);
            try flow.run("a link label", .{ .url = "https://example.org/", .underline = true }, p.info);
            try flow.run(tail, .{ .italic = true }, p.text);
        }
    };
    for ([_][]const u8{
        " and many small words to test both sides of the estimated wrap.",
        " (x+y) / a-b, foo.bar::baz! [42] 100% and 'quoted' terms.",
        "，另一行：字重、标点和链接。",
    }) |tail| {
        for ([_]f32{ 26, 63.5, 92, 139, 263, 410, 560, 900 }) |width| {
            const area = b.rect(0, 0, width, 0);
            var flow = Flow.init(&frame, 1, area, 22, false);
            const mark = flow.beginCapture();
            defer flow.endCapture(mark);
            try Input.append(&flow, tail);
            try flow.layout(false);
            // Derive reference breaks from the full text. The fast path only
            // retains emergency candidates for its last oversized word.
            const buf = flow.bytes.items;
            var stops: std.ArrayList(usize) = .empty;
            defer stops.deinit(a);
            var forced: std.ArrayList(usize) = .empty;
            defer forced.deinit(a);
            var it = try unicode.graphemes(buf);
            var offset: usize = 0;
            var next = unicode.line.next(buf, 0).end;
            while (it.next()) |cluster| {
                offset += cluster.len;
                while (next < offset) next = unicode.line.next(buf, next).end;
                if (offset == next) try stops.append(a, offset);
                if (!gluedToPrevious(buf[offset..])) try forced.append(a, offset);
            }
            flow.first_run = 0;
            for (flow.rows.items, 0..) |row, i| {
                var expected: usize = row.start;
                for (stops.items) |end| {
                    if (end > row.start and try flow.width(row.start, end, false) <= width) expected = end;
                }
                if (expected == row.start) {
                    for (forced.items) |end| {
                        if (end <= row.start) continue;
                        if (expected == row.start or try flow.width(row.start, end, false) <= width) expected = end;
                    }
                }
                const actual = if (i + 1 < flow.rows.items.len) flow.rows.items[i + 1].start else flow.bytes.items.len;
                try t.expectEqual(expected, actual);
            }
            var measure = Flow.init(&frame, 2, area, 22, false);
            try Input.append(&measure, tail);
            try measure.layout(false);
            try t.expectEqual(flow.height, measure.height);
            try t.expectEqual(flow.first_baseline, measure.first_baseline);
        }
    }
    _ = try c.finishFrame(false);
}

test "indexed paragraphs keep exact line boundaries across parallel windows and ligatures" {
    const t = std.testing;
    const a = t.allocator;
    const c = try b.C.init(a, null);
    defer c.deinit();
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    var store = try b.Store.init(a, "test");
    defer store.deinit();
    var frame = b.Frame{ .c = c, .s = &work, .store = &store, .snap = .{} };
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(a);
    for (0..1400) |i| {
        try source.print(a, "AVATAR {d} coffee office, W.A., ff ffi (alpha), interpolation + 937.65 and a long overflow token: ", .{i});
        if (i % 37 == 0) for (0..57) |_| try source.appendSlice(a, "WiffleAV");
    }
    try t.expect(source.items.len >= 128 * 1024);
    for ([_]f32{ 223.5, 547 }, 0..) |width, step| {
        try c.beginFrame(1280, 720, 2, b.num(step + 1));
        const area = b.rect(0, 0, width, 0);
        var full = Flow.init(&frame, 11, area, 20, false);
        const mark = full.beginCapture();
        defer full.endCapture(mark);
        try full.run(source.items, .{}, c.palette.text);
        try full.layout(false);
        var cheap = Flow.init(&frame, 11, area, 20, false);
        try cheap.run(source.items, .{}, c.palette.text);
        const index = try ProseIndex.build(&cheap, std.mem.zeroes(CacheKey));
        defer index.release();
        try t.expectEqual(full.height, index.height);
        try t.expectEqual(full.rows.items.len, index.lines.items.len);
        for (full.rows.items, index.lines.items, 0..) |row, line, i| {
            try t.expectEqual(row.start, line.start);
            const end = if (i + 1 < full.rows.items.len) full.rows.items[i + 1].start else source.items.len;
            try t.expectEqual(end, line.end);
        }
    }
}
