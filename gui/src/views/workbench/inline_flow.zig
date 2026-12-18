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
    fn spec(s: Style, scale: f32) text.FontSpec {
        return .{ .px = s.size * scale, .weight = s.weight, .italic = s.italic, .mono = s.mono, .tnum = s.tnum };
    }
};

// The frame arena holds the callback geometry. ShapedLine owns a reference
// outside that arena, even if the engine evicts the run before pointer input.
pub const FrameShapes = struct {
    serial: ?u64 = null,
    refs: std.ArrayList(Shaped) = .empty,

    pub fn begin(s: *FrameShapes, serial: u64) void {
        if (s.serial == serial) return;
        for (s.refs.items) |*line| line.deinit();
        s.refs.clearRetainingCapacity();
        s.serial = serial;
    }
    pub fn deinit(s: *FrameShapes, a: A) void {
        for (s.refs.items) |*line| line.deinit();
        s.refs.deinit(a);
    }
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

pub const CachedFlow = struct {
    allocator: A,
    backing: []align(cached_flow_align) u8 = &.{},
    key: CacheKey,
    touched: u64 = 0,
    bytes: []const u8 = "",
    rows: []const Row = &.{},
    fragments: []const Fragment = &.{},
    height: f32 = 0,
    first_baseline: f32 = 0,
    line: f32 = 0,

    pub fn deinit(self: *CachedFlow) void {
        for (self.fragments) |frag| {
            var owned = frag.line;
            owned.deinit();
        }
        if (self.backing.len > 0) self.allocator.free(self.backing);
        self.* = undefined;
    }

    pub fn paint(self: *const CachedFlow, f: *b.Frame, key: u64, selection_id: u64, area: b.R, draw: bool) !f32 {
        if (!draw) return self.height;
        const c = f.c;
        const bounds = b.rect(area.x, area.y, area.w, self.height);
        if (bounds.isEmpty() or self.rows.len == 0 or self.bytes.len == 0) return self.height;
        const offscreen = bounds.intersect(c.layer.clip).isEmpty();
        const sel_active = c.selection.state.anchor != null or c.selection.state.dragging;
        if (offscreen and !sel_active) return self.height;

        const ta = c.temp();
        const frags = try ta.alloc(Fragment, self.fragments.len);
        const refs = &f.s.timeline.shapes;
        refs.begin(c.serial);
        try refs.refs.ensureUnusedCapacity(f.s.allocator, self.fragments.len);
        for (self.fragments, frags) |src, *dst| {
            dst.* = src;
            dst.x += area.x;
            dst.box.x += area.x;
            dst.box.y += area.y;
            dst.baseline += area.y;
            dst.line = src.line.retain();
            refs.refs.appendAssumeCapacity(dst.line);
        }
        var flow = Flow.init(f, key, area, self.line, true);
        flow.selection_id = selection_id;
        flow.height = self.height;
        flow.first_baseline = area.y + self.first_baseline;
        flow.bytes.items = @constCast(self.bytes);
        flow.bytes.capacity = self.bytes.len;
        flow.rows.items = @constCast(self.rows);
        flow.rows.capacity = self.rows.len;
        flow.fragments.items = frags;
        flow.fragments.capacity = frags.len;
        try flow.paint();
        return self.height;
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
    height: f32,
    scale: f32,

    fn hit(ctx: ?*const anyopaque, _: *const selection.Block, p: [2]f32) usize {
        const g: *const Geometry = @ptrCast(@alignCast(ctx.?));
        const row = g.rows[@intFromFloat(std.math.clamp(@floor((p[1] - g.bounds.y) / g.height), 0, b.num(g.rows.len - 1)))];
        var closest: f32 = std.math.inf(f32);
        var offset = row.start;
        for (g.fragments[row.first..row.end]) |frag| {
            const x = (p[0] - frag.x) * g.scale;
            const distance = @max(0, -x, x - frag.line.width);
            if (distance < closest) {
                closest = distance;
                offset = frag.start + frag.sourceOffset(frag.line.byteOffsetAtX(x));
                if (distance == 0) break;
            }
        }
        return offset;
    }

    fn rects(ctx: ?*const anyopaque, a: A, _: *const selection.Block, range: [2]usize) A.Error![]const selection.Rect {
        const g: *const Geometry = @ptrCast(@alignCast(ctx.?));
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
                if (!frag.run.mixed) {
                    const x1 = frag.line.xForByteOffset(from);
                    const x2 = frag.line.xForByteOffset(to);
                    try g.interval(&out, a, frag.x, y, @min(x1, x2), @abs(x2 - x1));
                } else {
                    // A bidirectional filename or code capsule is one object in
                    // the surrounding flow but can have disjoint inner ranges.
                    const pieces = try frag.line.selectionRects(a, from, to);
                    defer a.free(pieces);
                    for (pieces) |q| try g.interval(&out, a, frag.x, y, q[0], q[2]);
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

pub const Flow = struct {
    f: *b.Frame,
    key: u64,
    selection_id: u64,
    area: b.R,
    line: f32,
    draw: bool,
    capture: bool = false,
    alignment: b.rich.markdown.Alignment = .unspecified,
    bytes: std.ArrayList(u8) = .empty,
    runs: std.ArrayList(Run) = .empty,
    fragments: std.ArrayList(Fragment) = .empty,
    rows: std.ArrayList(Row) = .empty,
    reveal: ?*const stream.StreamReveal = null,
    stream_context: stream.Context = .prose,
    source_cursor: usize = 0,
    projection: ?*const Projection = null,
    first_run: usize = 0,
    height: f32 = 0,
    first_baseline: f32 = 0,

    pub fn init(f: *b.Frame, key: u64, r: b.R, line: f32, draw: bool) Flow {
        return .{ .f = f, .key = key, .selection_id = b.keyId(key, "text"), .area = r, .line = line, .draw = draw };
    }

    pub fn run(flow: *Flow, bytes: []const u8, style: Style, ink: b.w.Color) !void {
        if (bytes.len == 0) return;
        const a = flow.f.c.temp();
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
            const expanded = if (std.mem.indexOfScalar(u8, raw, '\t') != null) try std.mem.replaceOwned(u8, c.temp(), raw, "\t", "    ") else null;
            defer if (expanded) |bytes| c.temp().free(bytes);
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
                try flow.fragments.append(c.temp(), .{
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
            if (flow.draw or flow.capture) try flow.rows.append(c.temp(), .{ .start = start, .first = first, .end = flow.fragments.items.len });
            flow.height += flow.line;
        }
        return x;
    }

    // Exponential probing avoids shaping the whole remaining paragraph for each
    // narrow line. Return the number of consecutive candidate ends that fit.
    fn fitting(flow: *Flow, start: usize, ends: []const usize) !usize {
        if (ends.len == 0) return 0;
        if (ends.len <= 64 and try flow.width(start, ends[ends.len - 1], false) <= flow.area.w) return ends.len;
        var lo: usize = 0;
        var hi: usize = 1;
        while (try flow.width(start, ends[hi - 1], false) <= flow.area.w) {
            lo = hi;
            if (hi == ends.len) return hi;
            hi = @min(hi * 2, ends.len);
        }
        while (hi > lo + 1) {
            const mid = lo + (hi - lo) / 2;
            if (try flow.width(start, ends[mid - 1], false) <= flow.area.w) lo = mid else hi = mid;
        }
        return lo;
    }

    fn paragraph(flow: *Flow, logical: []const Run, start: usize, end: usize) !void {
        flow.runs.clearRetainingCapacity();
        flow.first_run = 0;
        const a = flow.f.c.temp();
        const buf = flow.bytes.items[0..end];
        const levels = try a.alloc(u8, end - start);
        defer a.free(levels);
        _ = unicode.bidi.levels(buf[start..], null, levels);
        for (logical) |r| {
            if (r.start >= end) break;
            var from = @max(start, r.start);
            const limit = @min(end, r.end);
            while (from < limit) {
                var part = r;
                part.level = levels[from - start];
                const different = std.mem.findNone(u8, levels[from - start .. limit - start], &.{part.level});
                part.mixed = r.style.capsule() and different != null;
                part.start = from;
                part.end = if (part.mixed or different == null) limit else from + different.?;
                try flow.runs.append(a, part);
                from = part.end;
            }
        }
        if (start == end) {
            _ = try flow.width(start, end, true);
            return;
        }
        var legal: std.ArrayList(usize) = .empty;
        var emergency: std.ArrayList(usize) = .empty;
        var clusters = try unicode.graphemes(buf[start..]);
        var at = start;
        var next = unicode.line.next(buf, at).end;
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
        at = start;
        var li: usize = 0;
        var ei: usize = 0;
        while (at < end) {
            while (flow.runs.items[flow.first_run].end <= at) flow.first_run += 1;
            while (emergency.items[ei] <= at) ei += 1;
            const fit = try flow.fitting(at, emergency.items[ei..]);
            const max_end = emergency.items[ei + (fit -| 1)];
            var stop = max_end;
            while (li < legal.items.len and legal.items[li] <= max_end) : (li += 1) {
                if (legal.items[li] > at) stop = legal.items[li];
            }
            _ = try flow.width(at, stop, true);
            at = stop;
        }
    }

    pub fn layout(flow: *Flow, omit_terminal_line: bool) !void {
        const buf = flow.bytes.items;
        var logical = flow.runs.items;
        flow.runs = .empty;
        var start: usize = 0;
        var it = (try std.unicode.Utf8View.init(buf)).iterator();
        while (it.nextCodepointSlice()) |cp| {
            switch (try std.unicode.utf8Decode(cp)) {
                10...13, 0x85, 0x2028, 0x2029 => {},
                else => continue,
            }
            try flow.paragraph(logical, start, it.i - cp.len);
            if (cp[0] == '\r' and it.i < buf.len and buf[it.i] == '\n') it.i += 1;
            start = it.i;
            while (logical.len != 0 and logical[0].end <= start) logical = logical[1..];
        }
        if (start < buf.len or start == 0 or !omit_terminal_line) try flow.paragraph(logical, start, buf.len);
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

    pub fn toCached(flow: *const Flow, allocator: A, cache_key: CacheKey, touched: u64) !CachedFlow {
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
        return .{
            .allocator = allocator,
            .backing = backing,
            .key = cache_key,
            .touched = touched,
            .bytes = bytes,
            .rows = rows,
            .fragments = frags,
            .height = flow.height,
            .first_baseline = flow.first_baseline - flow.area.y,
            .line = flow.line,
        };
    }

    pub fn paint(flow: *Flow) !void {
        if (!flow.draw) return;
        const c = flow.f.c;
        const bounds = b.rect(flow.area.x, flow.area.y, flow.area.w, flow.height);
        if (bounds.isEmpty() or flow.rows.items.len == 0 or flow.bytes.items.len == 0) return;
        const geom = try c.temp().create(Geometry);
        geom.* = .{ .fragments = flow.fragments.items, .rows = flow.rows.items, .bounds = bounds, .scale = c.scale, .height = flow.line };
        try c.registerSelectable(flow.selection_id, bounds, flow.bytes.items, .{ .ctx = geom, .hit = Geometry.hit, .rects = Geometry.rects });
        if (bounds.intersect(c.layer.clip).isEmpty()) return;
        var needs_clip = false;
        for (flow.fragments.items) |frag| {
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
        for (flow.fragments.items) |frag| {
            const s = frag.run.style;
            const box = frag.box;
            if (box.intersect(c.layer.clip).isEmpty()) continue;
            var hit: b.w.Interaction = .{};
            if (s.url) |url| {
                const link_id = b.w.childId(s.control, frag.start - frag.run.control_start);
                hit = try c.control(link_id, box.intersect(bounds), true);
                if (c.contextClick(link_id) != null) flow.f.context_link = url;
                if (hit.clicked) {
                    if (s.preview_web and s.file != null) {
                        try flow.f.emit(.{ .preview_local_web = url });
                    } else {
                        try flow.f.emit(.{ .open_link = url });
                    }
                }
            } else if (s.code and text_context != null and box.contains(text_context.?)) {
                // A wrapped inline path still refers to the whole code span.
                const code = flow.bytes.items[frag.run.start..frag.run.end];
                const ext = std.fs.path.extension(code);
                if (std.mem.indexOfAny(u8, code, "/\\") != null or
                    std.ascii.startsWithIgnoreCase(code, "mailto:") or
                    (ext.len > 1 and std.ascii.isAlphabetic(ext[1]) and std.mem.indexOfAny(u8, code, " \t") == null))
                {
                    flow.f.context_link = code;
                }
            }
            const first = c.scene.items.items.len;
            if (s.file != null) {
                try c.border(box, 5, if (hit.hovered) c.palette.surface_hover else c.palette.surface, if (hit.focused and c.focus_visible) c.palette.focus else c.palette.border_subtle, 0.8);
            } else if (s.code) {
                try c.border(box, 5, c.palette.inline_code_bg, c.palette.inline_code_border, 0.5);
            }
            if (s.capsule()) flow.fadeDecoration(frag, first);
        }
        try c.paintSelectionFor(flow.selection_id, c.palette.selection_bg);
        for (flow.fragments.items) |frag| {
            if (frag.box.intersect(c.layer.clip).isEmpty()) continue;
            const s = frag.run.style;
            if (s.file) |path| {
                const first = c.scene.items.items.len;
                try c.fileIcon(path, b.rect(frag.box.x + 4, frag.box.y + (frag.box.h - 15) / 2, 15, 15));
                flow.fadeDecoration(frag, first);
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
