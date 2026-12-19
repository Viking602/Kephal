//! Caller-owned node trees can be retained or rebuilt for each frame. Layout
//! measures border-box sizes, then places children in logical pixel coordinates.
const std = @import("std");
const geo = @import("geometry.zig");
const Size = geo.Size;
const Rect = geo.Rect;
const Edges = geo.Edges;
const inf = std.math.inf(f32);

pub const Direction = enum { row, column };
pub const Align = enum { start, center, end, stretch };
pub const Justify = enum { start, center, end, space_between, space_around, space_evenly };
pub const CursorKind = enum { default, pointer, text, crosshair, grab, grabbing, resize_horizontal, resize_vertical, forbidden };

pub const Flex = struct {
    direction: Direction = .row,
    gap: f32 = 0,
    align_items: Align = .stretch,
    justify_content: Justify = .start,
    wrap: bool = false,
};
pub const Stack = struct { align_x: Align = .stretch, align_y: Align = .stretch };
pub const Columns = union(enum) {
    /// Equal-width tracks with a fixed column count.
    fixed: usize,
    /// Fit as many tracks as possible at this minimum width, sharing spare space.
    auto: f32,
};
pub const Grid = struct { columns: Columns = .{ .fixed = 1 }, gap: f32 = 0, align_items: Align = .stretch };
pub const Layout = union(enum) { leaf, flex: Flex, stack: Stack, grid: Grid };
pub const Offsets = struct {
    top: ?f32 = null,
    right: ?f32 = null,
    bottom: ?f32 = null,
    left: ?f32 = null,

    fn edges(o: Offsets) Edges {
        return .{ .top = o.top orelse 0, .right = o.right orelse 0, .bottom = o.bottom orelse 0, .left = o.left orelse 0 };
    }
};

pub const Style = struct {
    layout: Layout = .leaf,
    width: ?f32 = null,
    height: ?f32 = null,
    min_w: f32 = 0,
    min_h: f32 = 0,
    max_w: f32 = inf,
    max_h: f32 = inf,
    /// Border-box width / height, used when either dimension is automatic.
    aspect_ratio: ?f32 = null,
    padding: Edges = .{},
    margin: Edges = .{},
    flex_grow: f32 = 0,
    flex_shrink: f32 = 1,
    flex_basis: ?f32 = null,
    align_self: ?Align = null,
    stack_align: ?Stack = null,
    position: enum { flow, absolute } = .flow,
    /// Also usable on in-flow stack children as edge insets.
    offsets: Offsets = .{},
    clip_children: bool = false,
    z_index: i32 = 0,
};

/// Receives the available content-box dimensions. Infinity means unconstrained.
/// Returns the intrinsic content size for that proposal (e.g. wrapped text).
pub const MeasureFn = *const fn (context: ?*anyopaque, available: Size) Size;

const Forced = struct { w: ?f32 = null, h: ?f32 = null };
const MeasureKey = struct { available: Size, forced: Forced };
const Measurement = struct { key: MeasureKey, size: Size };
pub const Node = struct {
    /// Supply unique IDs for nodes that participate in hit testing or focus.
    id: ?u64 = null,
    style: Style = .{},
    children: []Node = &.{},
    intrinsic: Size = .{},
    measure: ?MeasureFn = null,
    context: ?*anyopaque = null,
    opaque_hit: bool = true,
    cursor: CursorKind = .default,
    focusable: bool = false,
    rect: Rect = .{},
    clip: Rect = .{},

    // Scratch lives in the node so line breaking needs no per-line allocation.
    // Flex commonly asks for natural, flexed, and stretched sizes in turn.
    // Keep those results across both passes, and invalidate them on layout.
    measurements: [4]Measurement = undefined,
    measurement_count: u8 = 0,
    replace_measurement: u8 = 0,
    basis: f32 = 0,
    main: f32 = 0,
    frozen: bool = false,
    document_index: usize = 0,
    subtree_end: usize = 0,
};

fn clamped(value: f32, minimum: f32, maximum: f32) f32 {
    return @max(0, minimum, @min(maximum, value));
}

fn constrain(s: Style, size: Size) Size {
    return .{ .w = clamped(size.w, s.min_w, s.max_w), .h = clamped(size.h, s.min_h, s.max_h) };
}

fn getSize(d: Direction, main: f32, cross: f32) Size {
    return if (d == .row) .{ .w = main, .h = cross } else .{ .w = cross, .h = main };
}

fn mainOf(d: Direction, size: Size) f32 {
    return if (d == .row) size.w else size.h;
}

fn crossOf(d: Direction, size: Size) f32 {
    return if (d == .row) size.h else size.w;
}

fn margins(d: Direction, e: Edges) [4]f32 {
    return if (d == .row) .{ e.left, e.right, e.top, e.bottom } else .{ e.top, e.bottom, e.left, e.right };
}

fn countFloat(n: usize) f32 {
    return @floatFromInt(n);
}

fn offset(alignment: Align, free: f32) f32 {
    return switch (alignment) {
        .start, .stretch => 0,
        .center => free / 2,
        .end => free,
    };
}

fn subtract(size: Size, e: Edges) Size {
    return .{ .w = @max(0, size.w - e.horizontalSum()), .h = @max(0, size.h - e.verticalSum()) };
}

fn measuredSize(n: *Node, available: Size, forced: Forced) Size {
    const key = MeasureKey{ .available = available, .forced = forced };
    for (n.measurements[0..n.measurement_count]) |previous| {
        if (std.meta.eql(previous.key, key)) return previous.size;
    }
    const s = n.style;
    var w = forced.w orelse s.width;
    var h = forced.h orelse s.height;
    if (w) |v| w = clamped(v, s.min_w, s.max_w);
    if (h) |v| h = clamped(v, s.min_h, s.max_h);
    if (s.aspect_ratio) |r| {
        if (r > 0 and std.math.isFinite(r)) {
            if (w != null and h == null) h = clamped(w.? / r, s.min_h, s.max_h);
            if (h != null and w == null) w = clamped(h.? * r, s.min_w, s.max_w);
        }
    }
    const box = constrain(s, .{ .w = w orelse available.w, .h = h orelse available.h });
    const content = subtract(box, s.padding);
    var result = box;
    if (w == null or h == null) {
        const natural = flow(n, content, .{ .w = if (w != null) content.w else null, .h = if (h != null) content.h else null }, false);
        result = constrain(s, .{
            .w = w orelse @min(box.w, natural.w + s.padding.horizontalSum()),
            .h = h orelse @min(box.h, natural.h + s.padding.verticalSum()),
        });
        if (s.aspect_ratio) |r| {
            if (w == null and h == null and r > 0 and std.math.isFinite(r)) {
                const natural_w = @max(result.w, result.h * r);
                result = constrain(s, .{ .w = @min(natural_w, box.w, box.h * r), .h = @min(natural_w / r, box.h, box.w / r) });
            }
        }
    }
    n.measurements[n.replace_measurement] = .{ .key = key, .size = result };
    n.measurement_count = @min(n.measurements.len, n.measurement_count + 1);
    n.replace_measurement = @intCast((n.replace_measurement + 1) % n.measurements.len);
    return result;
}

fn flow(n: *Node, content: Size, definite: Forced, place_children: bool) Size {
    return switch (n.style.layout) {
        .leaf => if (n.measure) |measure| measure(n.context, content) else n.intrinsic,
        .flex => |f| flexFlow(n, f, content, definite, place_children),
        .stack => |s| stackFlow(n, s, content, definite, place_children),
        .grid => |g| gridFlow(n, g, content, place_children),
    };
}

fn sizeAlong(d: Direction, main: ?f32, cross: ?f32) Forced {
    return if (d == .row) .{ .w = main, .h = cross } else .{ .w = cross, .h = main };
}

fn limitMain(d: Direction, s: Style, value: f32) f32 {
    return if (d == .row) clamped(value, s.min_w, s.max_w) else clamped(value, s.min_h, s.max_h);
}

fn crossAuto(d: Direction, s: Style) bool {
    return if (d == .row) s.height == null else s.width == null;
}

fn weight(child: *const Node, growing: bool) f32 {
    return if (growing) @max(0, child.style.flex_grow) else @max(0, child.style.flex_shrink) * child.basis;
}

/// Freeze children at a min/max constraint, then redistribute the unused
/// portion of their share among the remaining flexible children.
fn distribute(line: []Node, d: Direction, free_space: f32) void {
    const growing = free_space > 0;
    var free = free_space;
    while (@abs(free) > 0.0001) {
        var weights: f32 = 0;
        for (line) |*child| {
            if (child.style.position == .flow and !child.frozen) weights += weight(child, growing);
        }
        if (weights == 0) break;
        var held = false;
        var used: f32 = 0;
        for (line) |*child| {
            if (child.style.position == .absolute or child.frozen) continue;
            const proposed = child.main + free * (weight(child, growing) / weights);
            const actual = limitMain(d, child.style, proposed);
            if (actual != proposed) {
                child.frozen = true;
                held = true;
            }
            used += actual - child.main;
            child.main = actual;
        }
        if (!held) break;
        free -= used;
    }
}

fn spacing(justify: Justify, extra: f32, count: usize) [2]f32 {
    const n = countFloat(count);
    const positive = @max(0, extra);
    return switch (justify) {
        .start => .{ 0, 0 },
        .center => .{ extra / 2, 0 },
        .end => .{ extra, 0 },
        .space_between => .{ 0, if (count > 1) positive / (n - 1) else 0 },
        .space_around => .{ positive / (2 * n), positive / n },
        .space_evenly => .{ positive / (n + 1), positive / (n + 1) },
    };
}

fn put(n: *Node, parent: *const Node, x: f32, y: f32, size: Size) void {
    n.rect = .{ .x = parent.rect.x + parent.style.padding.left + x, .y = parent.rect.y + parent.style.padding.top + y, .w = size.w, .h = size.h };
}

fn flexFlow(n: *Node, f: Flex, content: Size, definite: Forced, place_children: bool) Size {
    const d = f.direction;
    const main_limit = mainOf(d, content);
    const cross_limit = crossOf(d, content);
    const main_fixed = if (d == .row) definite.w else definite.h;
    const cross_fixed = if (d == .row) definite.h else definite.w;
    const gap = @max(0, f.gap);

    for (n.children) |*child| {
        if (child.style.position == .absolute) continue;
        const m = margins(d, child.style.margin);
        const cross_room = @max(0, cross_limit - m[2] - m[3]);
        const alignment = child.style.align_self orelse f.align_items;
        const stretch = alignment == .stretch and !f.wrap and cross_fixed != null and crossAuto(d, child.style);
        const natural = measuredSize(child, getSize(d, inf, cross_room), sizeAlong(d, child.style.flex_basis, if (stretch) cross_room else null));
        child.basis = limitMain(d, child.style, child.style.flex_basis orelse mainOf(d, natural));
        child.main = child.basis;
        child.frozen = false;
    }
    var widest: f32 = 0;
    var across: f32 = 0;
    var begin: usize = 0;
    while (begin < n.children.len) {
        var end = begin;
        var count: usize = 0;
        var occupied: f32 = 0;
        while (end < n.children.len) : (end += 1) {
            const child = &n.children[end];
            if (child.style.position == .absolute) continue;
            const m = margins(d, child.style.margin);
            const outer = m[0] + child.main + m[1] + (if (count > 0) gap else 0);
            if (f.wrap and count > 0 and occupied + outer > main_limit) break;
            occupied += outer;
            count += 1;
        }
        if (count == 0) break;
        const line = n.children[begin..end];
        const target = main_fixed orelse @min(main_limit, occupied);
        distribute(line, d, target - occupied);

        var line_cross: f32 = if (!f.wrap) cross_fixed orelse 0 else 0;
        var used = gap * countFloat(count - 1);
        for (line) |*child| {
            if (child.style.position == .absolute) continue;
            const m = margins(d, child.style.margin);
            const room = @max(0, cross_limit - m[2] - m[3]);
            const alignment = child.style.align_self orelse f.align_items;
            const stretch = !f.wrap and cross_fixed != null and alignment == .stretch and crossAuto(d, child.style);
            const size = measuredSize(child, getSize(d, child.main, room), sizeAlong(d, child.main, if (stretch) room else null));
            if (f.wrap or cross_fixed == null) line_cross = @max(line_cross, crossOf(d, size) + m[2] + m[3]);
            used += m[0] + child.main + m[1];
        }
        widest = @max(widest, used);
        if (place_children) {
            const space = spacing(f.justify_content, target - used, count);
            var pos = space[0];
            for (line) |*child| {
                if (child.style.position == .absolute) continue;
                const m = margins(d, child.style.margin);
                const alignment = child.style.align_self orelse f.align_items;
                const room = @max(0, line_cross - m[2] - m[3]);
                const stretch = alignment == .stretch and crossAuto(d, child.style);
                const size = measuredSize(child, getSize(d, child.main, room), sizeAlong(d, child.main, if (stretch) room else null));
                const main_pos = pos + m[0];
                const cross_pos = across + m[2] + offset(alignment, room - crossOf(d, size));
                const xy = getSize(d, main_pos, cross_pos);
                put(child, n, xy.w, xy.h, size);
                pos = main_pos + child.main + m[1] + gap + space[1];
            }
        }
        across += line_cross;
        begin = end;
        if (begin < n.children.len) across += gap;
    }
    return getSize(d, widest, across);
}

fn stackMargins(s: Style) Edges {
    const e = s.offsets.edges();
    return .{
        .left = e.left + s.margin.left,
        .right = e.right + s.margin.right,
        .top = e.top + s.margin.top,
        .bottom = e.bottom + s.margin.bottom,
    };
}

fn stackFlow(n: *Node, stack: Stack, content: Size, definite: Forced, place_children: bool) Size {
    var natural = Size{};
    for (n.children) |*child| {
        if (child.style.position == .absolute) continue;
        const alignment = child.style.stack_align orelse stack;
        const e = stackMargins(child.style);
        const room = subtract(content, e);
        const size = measuredSize(child, room, .{
            .w = if (alignment.align_x == .stretch and definite.w != null and child.style.width == null) room.w else null,
            .h = if (alignment.align_y == .stretch and definite.h != null and child.style.height == null) room.h else null,
        });
        natural.w = @max(natural.w, size.w + e.horizontalSum());
        natural.h = @max(natural.h, size.h + e.verticalSum());
        if (place_children) put(child, n, e.left + offset(alignment.align_x, room.w - size.w), e.top + offset(alignment.align_y, room.h - size.h), size);
    }
    return natural;
}

fn gridFlow(n: *Node, g: Grid, content: Size, place_children: bool) Size {
    var count: usize = 0;
    var widest: f32 = 0;
    const finite_width = std.math.isFinite(content.w);
    for (n.children) |*child| {
        if (child.style.position == .absolute) continue;
        count += 1;
        if (!finite_width) {
            const child_size = measuredSize(child, .{ .w = inf, .h = inf }, .{});
            widest = @max(widest, child_size.w + child.style.margin.horizontalSum());
        }
    }
    if (count == 0) return .{};
    const gap = @max(0, g.gap);
    const cols: usize = switch (g.columns) {
        .fixed => |c| @max(c, 1),
        .auto => |minimum| if (finite_width)
            @intFromFloat(@min(countFloat(count), @max(1, @floor((content.w + gap) / @max(1, minimum + gap)))))
        else
            1,
    };
    const gaps = gap * countFloat(cols - 1);
    const width = if (finite_width) content.w else countFloat(cols) * widest + gaps;
    const track = @max(0, (width - gaps) / countFloat(cols));
    var y: f32 = 0;
    var begin: usize = 0;
    var placed_count: usize = 0;
    while (placed_count < count) {
        var end = begin;
        var col: usize = 0;
        var row_h: f32 = 0;
        while (end < n.children.len and col < cols) : (end += 1) {
            const child = &n.children[end];
            if (child.style.position == .absolute) continue;
            const m = child.style.margin;
            const room = @max(0, track - m.horizontalSum());
            const size = measuredSize(child, .{ .w = room, .h = inf }, .{ .w = if (child.style.width == null) room else null });
            row_h = @max(row_h, m.verticalSum() + size.h);
            col += 1;
        }
        placed_count += col;
        if (place_children) {
            col = 0;
            for (n.children[begin..end]) |*child| {
                if (child.style.position == .absolute) continue;
                const m = child.style.margin;
                const alignment = child.style.align_self orelse g.align_items;
                const room_w = @max(0, track - m.horizontalSum());
                const room_h = @max(0, row_h - m.verticalSum());
                const stretch = alignment == .stretch and child.style.height == null;
                const size = measuredSize(child, .{ .w = room_w, .h = inf }, .{
                    .w = if (child.style.width == null) room_w else null,
                    .h = if (stretch) room_h else null,
                });
                put(child, n, countFloat(col) * (track + gap) + m.left, y + m.top + offset(alignment, room_h - size.h), size);
                col += 1;
            }
        }
        y += row_h + (if (placed_count < count) gap else 0);
        begin = end;
    }
    return .{ .w = width, .h = y };
}

fn placeAbsolute(parent: *Node, child: *Node, content: Size) void {
    const s = child.style;
    const e = stackMargins(s);
    const o = s.offsets;
    const room = subtract(content, e);
    const size = measuredSize(child, room, .{
        .w = if (o.left != null and o.right != null and s.width == null) room.w else null,
        .h = if (o.top != null and o.bottom != null and s.height == null) room.h else null,
    });
    const x = if (o.left == null and o.right != null) content.w - e.right - size.w else e.left;
    const y = if (o.top == null and o.bottom != null) content.h - e.bottom - size.h else e.top;
    put(child, parent, x, y, size);
}

fn prepare(n: *Node, next: *usize) void {
    n.measurement_count = 0;
    n.replace_measurement = 0;
    n.document_index = next.*;
    next.* += 1;
    for (n.children) |*child| prepare(child, next);
    n.subtree_end = next.*;
}

fn arrange(n: *Node, inherited_clip: Rect) void {
    n.clip = inherited_clip;
    const content = subtract(n.rect.size(), n.style.padding);
    if (n.style.layout != .leaf) _ = flow(n, content, .{ .w = content.w, .h = content.h }, true);
    const children_clip = if (n.style.clip_children) inherited_clip.intersect(n.rect) else inherited_clip;
    for (n.children) |*child| {
        if (child.style.position == .absolute) {
            placeAbsolute(n, child, content);
        } else if (n.style.layout == .leaf) {
            // Leaf widgets may still carry absolute decorations.
            std.debug.assert(child.style.position == .absolute);
        }
        arrange(child, children_clip);
    }
}

pub const HitRegion = struct {
    id: u64,
    rect: Rect,
    clip: Rect,
    z_index: i32 = 0,
    opaque_hit: bool = true,
    cursor: CursorKind = .default,
    focusable: bool = false,
    selectable: bool = false,
    layer_tag: u16 = 0,
    document_index: usize = 0,
    subtree_end: usize = 0,

    fn matches(r: HitRegion, x: f32, y: f32) bool {
        const p = geo.Vec2{ .x = x, .y = y };
        return r.rect.contains(p) and r.clip.contains(p);
    }
};

pub const Engine = struct {
    allocator: std.mem.Allocator,
    regions: std.ArrayList(HitRegion) = .empty,
    order: std.ArrayList(usize) = .empty,
    focused: ?u64 = null,
    focus_trap: ?u64 = null,
    restore_focus: ?u64 = null,

    pub fn init(allocator: std.mem.Allocator) Engine {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Engine) void {
        self.order.deinit(self.allocator);
        self.regions.deinit(self.allocator);
        self.* = undefined;
    }

    /// The viewport is a tight constraint on the root. To measure an intrinsic
    /// root, call measureRoot and supply a viewport of that size.
    pub fn layout(self: *Engine, root: *Node, viewport: Rect) !void {
        var nodes: usize = 0;
        prepare(root, &nodes);
        try self.regions.ensureTotalCapacity(self.allocator, nodes);
        try self.order.ensureTotalCapacity(self.allocator, nodes);
        self.regions.clearRetainingCapacity();
        _ = measuredSize(root, viewport.size(), .{});
        root.rect = viewport;
        arrange(root, viewport);
        self.paintOrder(root);
        if (self.focused) |id| {
            if (!self.canFocus(id)) self.focused = null;
        }
        if (self.focus_trap != null and self.focused == null) _ = self.focusNext(false);
    }

    fn behind(children: []Node, a: usize, b: usize) bool {
        const za = children[a].style.z_index;
        const zb = children[b].style.z_index;
        return za < zb or (za == zb and a < b);
    }

    fn paintOrder(self: *Engine, n: *Node) void {
        if (n.id) |id| self.regions.appendAssumeCapacity(.{
            .id = id,
            .rect = n.rect,
            .clip = n.clip,
            .z_index = n.style.z_index,
            .opaque_hit = n.opaque_hit,
            .cursor = n.cursor,
            .focusable = n.focusable,
            .document_index = n.document_index,
            .subtree_end = n.subtree_end,
        });
        var sorted = true;
        for (1..@max(1, n.children.len)) |i| {
            if (n.children[i].style.z_index < n.children[i - 1].style.z_index) {
                sorted = false;
                break;
            }
        }
        if (sorted) {
            for (n.children) |*child| self.paintOrder(child);
            return;
        }
        const start = self.order.items.len;
        for (0..n.children.len) |i| self.order.appendAssumeCapacity(i);
        const indices = self.order.items[start..];
        std.mem.sortUnstable(usize, indices, n.children, behind);
        for (indices) |i| self.paintOrder(&n.children[i]);
        self.order.shrinkRetainingCapacity(start);
    }

    pub fn hitRegions(self: *const Engine) []const HitRegion {
        return self.regions.items;
    }

    /// Returns the foremost region that accepts pointer hits.
    /// Interactive controls in the same layer win over overlapping read-only
    /// selectable text without requiring O(N^2) insertion reordering at paint time.
    pub fn hitTest(self: *const Engine, x: f32, y: f32) ?HitRegion {
        var matched_selectable: ?HitRegion = null;
        var i = self.regions.items.len;
        while (i > 0) {
            i -= 1;
            const region = self.regions.items[i];
            if (!region.opaque_hit) continue;
            if (matched_selectable) |sel| {
                if (region.layer_tag != sel.layer_tag) return sel;
                if (!region.selectable and region.cursor != .default and region.matches(x, y)) return region;
                continue;
            }
            if (region.matches(x, y)) {
                if (!region.selectable) return region;
                matched_selectable = region;
            }
        }
        return matched_selectable;
    }

    /// Writes all overlapping regions front-to-back, including pass-through
    /// regions. Returns the total number of matches even when output is short.
    pub fn hitTestAll(self: *const Engine, x: f32, y: f32, output: []HitRegion) usize {
        var i = self.regions.items.len;
        var count: usize = 0;
        while (i > 0) {
            i -= 1;
            const region = self.regions.items[i];
            if (region.matches(x, y)) {
                if (count < output.len) output[count] = region;
                count += 1;
            }
        }
        return count;
    }

    fn regionFor(self: *const Engine, id: u64) ?HitRegion {
        for (self.regions.items) |r| if (r.id == id) return r;
        return null;
    }

    fn within(r: HitRegion, trap: HitRegion) bool {
        return r.document_index >= trap.document_index and r.document_index < trap.subtree_end;
    }

    fn canFocus(self: *const Engine, id: u64) bool {
        const r = self.regionFor(id) orelse return false;
        if (!r.focusable) return false;
        if (self.focus_trap) |t| return within(r, self.regionFor(t) orelse return false);
        return true;
    }

    pub fn setFocus(self: *Engine, id: u64) bool {
        if (!self.canFocus(id)) return false;
        self.focused = id;
        return true;
    }

    /// Opening a trap moves focus into its subtree. Closing restores the
    /// pre-modal focus when that control still exists.
    pub fn setFocusTrap(self: *Engine, id: ?u64) void {
        if (id == self.focus_trap) return;
        if (self.focus_trap == null) self.restore_focus = self.focused;
        self.focus_trap = id;
        if (id == null) {
            self.focused = null;
            if (self.restore_focus) |saved| _ = self.setFocus(saved);
            self.restore_focus = null;
        } else {
            if (self.focused) |focused| if (self.canFocus(focused)) return;
            self.focused = null;
            _ = self.focusNext(false);
        }
    }

    /// Tab in document order, wrapping within the active modal subtree.
    /// Set backwards for Shift+Tab. Stacking order does not affect traversal.
    pub fn focusNext(self: *Engine, backwards: bool) ?u64 {
        const trap = if (self.focus_trap) |id| self.regionFor(id) orelse return null else null;
        const current = if (self.focused) |id| self.regionFor(id) else null;
        var edge: ?HitRegion = null;
        var next: ?HitRegion = null;
        for (self.regions.items) |r| {
            if (!r.focusable) continue;
            if (trap) |t| if (!within(r, t)) continue;
            if (earlier(r, edge, backwards)) edge = r;
            if (current) |c| {
                if (if (backwards) r.document_index >= c.document_index else r.document_index <= c.document_index) continue;
            }
            if (earlier(r, next, backwards)) next = r;
        }
        self.focused = if (next orelse edge) |r| r.id else null;
        return self.focused;
    }

    fn earlier(r: HitRegion, other: ?HitRegion, backwards: bool) bool {
        const o = other orelse return true;
        return if (backwards) r.document_index > o.document_index else r.document_index < o.document_index;
    }
};

pub fn measureRoot(root: *Node, available: Size) Size {
    var nodes: usize = 0;
    prepare(root, &nodes);
    return measuredSize(root, available, .{});
}

fn expectRect(actual: Rect, x: f32, y: f32, w: f32, h: f32) !void {
    const expect = std.testing.expectApproxEqAbs;
    try expect(x, actual.x, 0.001);
    try expect(y, actual.y, 0.001);
    try expect(w, actual.w, 0.001);
    try expect(h, actual.h, 0.001);
}

test "flex growth redistributes max constraints, padding, margins, and gap" {
    var children = [_]Node{
        .{ .style = .{ .flex_basis = 20, .flex_grow = 1, .max_w = 30, .margin = .{ .left = 4 } } },
        .{ .style = .{ .flex_basis = 30, .flex_grow = 2, .height = 12, .align_self = .end } },
    };
    var root = Node{ .style = .{ .layout = .{ .flex = .{ .gap = 6 } }, .padding = Edges.all(5) }, .children = &children };
    var engine = Engine.init(std.testing.allocator);
    defer engine.deinit();
    try engine.layout(&root, .{ .x = 8, .y = 10, .w = 130, .h = 60 });
    try expectRect(children[0].rect, 17, 15, 30, 50);
    try expectRect(children[1].rect, 53, 53, 80, 12);
}

test "flex shrink weights scale by basis and redistribute after a minimum" {
    var children = [_]Node{
        .{ .style = .{ .height = 60, .min_h = 50, .width = 20 } },
        .{ .style = .{ .height = 120, .width = 30 } },
    };
    var root = Node{ .style = .{ .layout = .{ .flex = .{ .direction = .column, .align_items = .center, .gap = 10 } } }, .children = &children };
    var engine = Engine.init(std.testing.allocator);
    defer engine.deinit();
    try engine.layout(&root, .{ .w = 100, .h = 100 });
    try expectRect(children[0].rect, 40, 0, 20, 50);
    try expectRect(children[1].rect, 35, 60, 30, 40);
    children[0].style.min_h = 0;
    try engine.layout(&root, .{ .w = 100, .h = 100 });
    try expectRect(children[0].rect, 40, 0, 20, 30);
    try expectRect(children[1].rect, 35, 40, 30, 60);
}

test "flex row wrapping measures chip lines and aligns items per line" {
    var children = [_]Node{
        .{ .style = .{ .width = 42, .height = 16 } },
        .{ .style = .{ .width = 48, .height = 20 } },
        .{ .style = .{ .width = 60, .height = 12 } },
    };
    var root = Node{ .style = .{ .layout = .{ .flex = .{ .wrap = true, .gap = 8, .align_items = .center, .justify_content = .space_between } } }, .children = &children };
    const natural = measureRoot(&root, .{ .w = 100, .h = inf });
    try std.testing.expectEqual(@as(f32, 40), natural.h);
    var engine = Engine.init(std.testing.allocator);
    defer engine.deinit();
    try engine.layout(&root, .{ .w = 100, .h = 80 });
    try expectRect(children[0].rect, 0, 2, 42, 16);
    try expectRect(children[1].rect, 52, 0, 48, 20);
    try expectRect(children[2].rect, 0, 28, 60, 12);
}

test "all main-axis justification modes" {
    var children: [2]Node = @splat(.{ .style = .{ .width = 10 } });
    var root = Node{ .style = .{ .layout = .{ .flex = .{} } }, .children = &children };
    var engine = Engine.init(std.testing.allocator);
    defer engine.deinit();
    const modes = [_]Justify{ .start, .center, .end, .space_between, .space_around, .space_evenly };
    const starts = [_][2]f32{ .{ 0, 10 }, .{ 30, 40 }, .{ 60, 70 }, .{ 0, 70 }, .{ 15, 55 }, .{ 20, 50 } };
    for (modes, starts) |mode, expected| {
        root.style.layout.flex.justify_content = mode;
        try engine.layout(&root, .{ .w = 80, .h = 10 });
        try std.testing.expectEqual(expected[0], children[0].rect.x);
        try std.testing.expectEqual(expected[1], children[1].rect.x);
    }
}

const WrappingText = struct {
    calls: usize = 0,
    natural_width: f32 = 100,
    fn measure(ptr: ?*anyopaque, available: Size) Size {
        const text: *WrappingText = @ptrCast(@alignCast(ptr.?));
        text.calls += 1;
        const width = @max(1, @min(available.w, text.natural_width));
        return .{ .w = width, .h = 10 * @ceil(text.natural_width / width) };
    }
};

test "wrapped intrinsic callback receives the final flex width, including inside a column" {
    var text = WrappingText{};
    var inline_items = [_]Node{
        .{ .style = .{ .width = 20, .flex_shrink = 0 } },
        .{ .measure = WrappingText.measure, .context = &text },
    };
    var column_items = [_]Node{
        .{ .style = .{ .layout = .{ .flex = .{} } }, .children = &inline_items },
        .{ .style = .{ .height = 8 } },
    };
    var root = Node{ .style = .{ .layout = .{ .flex = .{ .direction = .column } } }, .children = &column_items };
    var engine = Engine.init(std.testing.allocator);
    defer engine.deinit();
    try engine.layout(&root, .{ .w = 70, .h = 200 });
    try expectRect(inline_items[1].rect, 20, 0, 50, 20);
    try expectRect(column_items[1].rect, 0, 20, 70, 8);
}

test "nested natural flex measurements reuse leaf proposals" {
    var text = WrappingText{};
    var nodes: [13]Node = @splat(.{ .style = .{ .layout = .{ .flex = .{ .align_items = .start } } } });
    nodes[12] = .{ .measure = WrappingText.measure, .context = &text };
    for (nodes[0..12], 0..) |*n, i| n.children = nodes[i + 1 .. i + 2];
    var engine = Engine.init(std.testing.allocator);
    defer engine.deinit();
    try engine.layout(&nodes[0], .{ .w = 70, .h = 50 });
    try expectRect(nodes[12].rect, 0, 0, 70, 20);
    try std.testing.expect(text.calls < 100);
}

test "stack overlays, per-child insets, opposing absolute edges and aspect ratio" {
    var children = [_]Node{
        .{ .style = .{ .offsets = .{ .left = 3, .right = 7, .top = 6, .bottom = 9 } } },
        .{ .style = .{ .width = 40, .aspect_ratio = 2, .stack_align = .{ .align_x = .center, .align_y = .end } } },
        .{ .style = .{ .position = .absolute, .height = 7, .offsets = .{ .right = 8, .left = 12, .bottom = 2 } } },
    };
    var root = Node{ .style = .{ .layout = .{ .stack = .{} }, .padding = Edges.all(10) }, .children = &children };
    var engine = Engine.init(std.testing.allocator);
    defer engine.deinit();
    try engine.layout(&root, .{ .x = 20, .y = 30, .w = 160, .h = 100 });
    try expectRect(children[0].rect, 33, 46, 130, 65);
    try expectRect(children[1].rect, 80, 100, 40, 20);
    try expectRect(children[2].rect, 42, 111, 120, 7);
}

test "fixed and auto-fit grids wrap to rows with independently measured heights" {
    var children = [_]Node{
        .{ .intrinsic = .{ .h = 20 } },
        .{ .intrinsic = .{ .h = 36 } },
        .{ .style = .{ .position = .absolute, .width = 10, .height = 8, .offsets = .{ .right = 4 } } },
        .{ .intrinsic = .{ .h = 10 } },
    };
    var root = Node{ .style = .{ .layout = .{ .grid = .{ .columns = .{ .fixed = 2 }, .gap = 8 } } }, .children = &children };
    var engine = Engine.init(std.testing.allocator);
    defer engine.deinit();
    try engine.layout(&root, .{ .w = 200, .h = 150 });
    try expectRect(children[0].rect, 0, 0, 96, 36);
    try expectRect(children[1].rect, 104, 0, 96, 36);
    try expectRect(children[2].rect, 186, 0, 10, 8);
    try expectRect(children[3].rect, 0, 44, 96, 10);
    root.style.layout.grid.columns = .{ .auto = 80 };
    try engine.layout(&root, .{ .w = 256, .h = 150 });
    try expectRect(children[3].rect, 176, 0, 80, 36);
    try engine.layout(&root, .{ .w = 100, .h = 150 });
    try expectRect(children[3].rect, 0, 72, 100, 10);
}

test "hit testing respects clips, sibling stacking contexts, pass-through overlays and stable ties" {
    var descendants = [_]Node{
        .{ .id = 3, .style = .{ .width = 100, .height = 75, .z_index = 100 } },
    };
    var children = [_]Node{
        .{ .id = 4, .style = .{ .z_index = 2 }, .opaque_hit = false },
        .{ .id = 1, .style = .{ .width = 50, .height = 60, .layout = .{ .stack = .{} }, .clip_children = true }, .children = &descendants },
        .{ .id = 2, .style = .{ .width = 20, .height = 60 }, .cursor = .pointer },
    };
    var root = Node{ .style = .{ .layout = .{ .stack = .{} } }, .children = &children };
    var engine = Engine.init(std.testing.allocator);
    defer engine.deinit();
    try engine.layout(&root, .{ .w = 100, .h = 70 });
    try std.testing.expectEqual(@as(u64, 2), engine.hitTest(10, 20).?.id);
    try std.testing.expectEqual(CursorKind.pointer, engine.hitTest(10, 20).?.cursor);
    try std.testing.expectEqual(@as(u64, 3), engine.hitTest(20, 20).?.id);
    try std.testing.expect(engine.hitTest(55, 20) == null);
    var hits: [3]HitRegion = undefined;
    try std.testing.expectEqual(@as(usize, 4), engine.hitTestAll(10, 20, &hits));
    try std.testing.expectEqual(@as(u64, 4), hits[0].id);
    try std.testing.expectEqual(@as(u64, 2), hits[1].id);
    try std.testing.expectEqual(@as(u64, 3), hits[2].id);
}

test "focus trap moves into modal, traverses document order both ways, and restores opener" {
    var controls = [_]Node{
        .{ .id = 3, .focusable = true, .style = .{ .z_index = 5 } },
        .{ .id = 4, .focusable = true },
    };
    var children = [_]Node{
        .{ .id = 1, .focusable = true },
        .{ .id = 2, .style = .{ .layout = .{ .stack = .{} } }, .children = &controls },
        .{ .id = 5, .focusable = true },
    };
    var root = Node{ .style = .{ .layout = .{ .stack = .{} } }, .children = &children };
    var engine = Engine.init(std.testing.allocator);
    defer engine.deinit();
    try engine.layout(&root, .{ .w = 100, .h = 100 });
    try std.testing.expectEqual(@as(?u64, 1), engine.focusNext(false));
    engine.setFocusTrap(2);
    try std.testing.expectEqual(@as(?u64, 3), engine.focused);
    try std.testing.expectEqual(@as(?u64, 4), engine.focusNext(true));
    try std.testing.expectEqual(@as(?u64, 3), engine.focusNext(false));
    try std.testing.expect(!engine.setFocus(5));
    engine.setFocusTrap(null);
    try std.testing.expectEqual(@as(?u64, 1), engine.focused);
    try std.testing.expectEqual(@as(?u64, 5), engine.focusNext(true));
}
