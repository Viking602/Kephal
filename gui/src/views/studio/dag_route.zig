//! Edge routing for the DAG canvas. The canvas gives node boxes and port
//! points in world units. The router gives one flattened polyline per edge
//! and, when there is free space, a box for the edge label.
//!
//! - A forward edge with a free corridor is a smooth curve.
//! - Other edges leave through a short trunk next to the source, run in a
//!   horizontal channel above or below the nodes, and enter through a trunk
//!   next to the target. Each edge in a channel gets its own lane.
//! - Corners are rounded.
//! - A label goes on a free part of its path. When no free part exists, the
//!   canvas shows the label only on hover or selection, at Route.mid.
const std = @import("std");
const geometry = @import("core").geometry;
const Point = geometry.Vec2;
const Rect = geometry.Rect;

pub const label_h: f32 = 18;
pub const label_px: f32 = 11.5;
pub const label_max_w: f32 = 170;

const min_stub: f32 = 8;
const corner: f32 = 10;
const lane_gap: f32 = 12;
const clearance: f32 = 6;
const channel_gap: f32 = 24;

pub const End = struct {
    from: usize,
    to: usize,
    /// Output port of the source node.
    start: Point,
    /// Input port of the target node.
    end: Point,
    back: bool,
    /// Label width in world units. 0 means no label.
    label_w: f32 = 0,
};

pub const Route = struct {
    pts: []const Point,
    label: ?Rect = null,
    /// Half-length point of the path.
    mid: Point,
};

const Channel = struct {
    y: f32,
    /// +1: extra lanes go down. -1: extra lanes go up.
    dir: f32,
    exit_x: f32,
    entry_x: f32,
};

const Shape = union(enum) {
    curve,
    /// Horizontal, vertical at this x, horizontal.
    step: f32,
    channel: Channel,
};

pub fn routeAll(a: std.mem.Allocator, boxes: []const Rect, ends: []const End, force_ortho: bool) ![]Route {
    var bottom: f32 = -std.math.inf(f32);
    for (boxes) |b| bottom = @max(bottom, b.bottom());
    const shapes = try a.alloc(Shape, ends.len);
    defer a.free(shapes);
    for (ends, shapes) |e, *s| s.* = shapeOf(boxes, e, force_ortho);
    try assignLanes(a, boxes, ends, shapes, bottom + channel_gap);

    const routes = try a.alloc(Route, ends.len);
    var placed: std.ArrayList(Rect) = .empty;
    defer placed.deinit(a);
    for (ends, shapes, routes) |e, s, *r| {
        var buf: [6]Point = undefined;
        const pts = switch (s) {
            .curve => try flattenCurve(a, e),
            else => try rounded(a, corners(e, s, &buf)),
        };
        r.* = .{ .pts = pts, .mid = midpoint(pts) };
        if (e.label_w > 0) {
            r.label = placeLabel(boxes, placed.items, e, s);
            if (r.label) |l| try placed.append(a, l);
        }
    }
    return routes;
}

fn shapeOf(boxes: []const Rect, e: End, force_ortho: bool) Shape {
    if (!e.back and e.end.x - e.start.x >= 2 * min_stub) {
        if (!force_ortho and curveClear(boxes, e)) return .curve;
        const mx = (e.start.x + e.end.x) / 2;
        const step = [_]Point{ e.start, .{ .x = mx, .y = e.start.y }, .{ .x = mx, .y = e.end.y }, e.end };
        if (pathClear(boxes, e, &step)) return .{ .step = mx };
    }
    return .{ .channel = bestChannel(boxes, e) };
}

fn curveClear(boxes: []const Rect, e: End) bool {
    const hull = Rect{ .x = e.start.x, .y = @min(e.start.y, e.end.y) - 4, .w = e.end.x - e.start.x, .h = @abs(e.end.y - e.start.y) + 8 };
    for (boxes, 0..) |b, i| {
        if (i == e.from or i == e.to) continue;
        if (overlaps(hull, b)) return false;
    }
    return true;
}

fn overlaps(a: Rect, b: Rect) bool {
    return a.x < b.right() and b.x < a.right() and a.y < b.bottom() and b.y < a.bottom();
}

fn segRect(p: Point, q: Point) Rect {
    return .{ .x = @min(p.x, q.x), .y = @min(p.y, q.y), .w = @abs(q.x - p.x), .h = @abs(q.y - p.y) };
}

/// The path keeps a clearance from every node except its own two nodes,
/// and it does not go through its own nodes.
fn pathClear(boxes: []const Rect, e: End, pts: []const Point) bool {
    for (pts[0 .. pts.len - 1], pts[1..]) |p, q| {
        const seg = segRect(p, q);
        for (boxes, 0..) |b, i| {
            const keep_out = if (i == e.from or i == e.to) b else b.outset(.all(clearance));
            if (overlaps(seg, keep_out)) return false;
        }
    }
    return true;
}

/// Free horizontal space next to node i, capped at 120.
fn sideGap(boxes: []const Rect, i: usize, right_side: bool) f32 {
    const b = boxes[i];
    var gap: f32 = 120;
    for (boxes, 0..) |o, j| {
        if (j == i or o.y >= b.bottom() + 40 or o.bottom() <= b.y - 40) continue;
        const space = if (right_side) o.x - b.right() else b.x - o.right();
        if (space >= 0) gap = @min(gap, space);
    }
    return gap;
}

/// All edges that leave one node downward share one trunk. The upward trunk
/// is one column further out.
fn exitX(boxes: []const Rect, e: End, down: bool) f32 {
    const gap = sideGap(boxes, e.from, true);
    const lo = std.math.clamp(gap * 0.22, min_stub, 18);
    return e.start.x + if (down) lo else lo + std.math.clamp(gap * 0.5 - lo - 2, 0, 8);
}

/// All edges that enter one node share one trunk.
fn entryX(boxes: []const Rect, e: End) f32 {
    return e.end.x - std.math.clamp(sideGap(boxes, e.to, false) * 0.28, min_stub, 18);
}

fn channelAt(boxes: []const Rect, e: End, y: f32, dir: f32) Channel {
    return .{ .y = y, .dir = dir, .exit_x = exitX(boxes, e, y >= e.start.y), .entry_x = entryX(boxes, e) };
}

fn bestChannel(boxes: []const Rect, e: End) Channel {
    var top: f32 = @min(e.start.y, e.end.y);
    var bottom: f32 = @max(e.start.y, e.end.y);
    for (boxes) |b| {
        top = @min(top, b.y);
        bottom = @max(bottom, b.bottom());
    }
    var best = channelAt(boxes, e, bottom + channel_gap, 1);
    var best_cost = std.math.inf(f32);
    var buf: [6]Point = undefined;
    // Global channels first, then the channels next to each node.
    for (0..boxes.len + 1) |i| {
        const pair = if (i == 0)
            [2][2]f32{ .{ bottom + channel_gap, 1 }, .{ top - channel_gap, -1 } }
        else
            [2][2]f32{ .{ boxes[i - 1].bottom() + channel_gap, 1 }, .{ boxes[i - 1].y - channel_gap, -1 } };
        for (pair) |cand| {
            const ch = channelAt(boxes, e, cand[0], cand[1]);
            if (!pathClear(boxes, e, corners(e, .{ .channel = ch }, &buf))) continue;
            const cost = @abs(ch.y - e.start.y) + @abs(ch.y - e.end.y) + @abs(ch.entry_x - ch.exit_x);
            if (cost < best_cost) {
                best_cost = cost;
                best = ch;
            }
        }
    }
    return best;
}

const Taken = struct { base: f32, lane: usize, x0: f32, x1: f32 };

fn span(s: Shape) f32 {
    return @abs(s.channel.entry_x - s.channel.exit_x);
}

fn bySpan(shapes: []const Shape, l: usize, r: usize) bool {
    return span(shapes[l]) < span(shapes[r]);
}

fn laneOf(taken: []const Taken, base: f32, x0: f32, x1: f32) usize {
    var lane: usize = 0;
    while (true) : (lane += 1) {
        const busy = for (taken) |t| {
            if (t.base == base and t.lane == lane and x0 < t.x1 and t.x0 < x1) break true;
        } else false;
        if (!busy) return lane;
    }
}

/// Edges in one channel get separate lanes. Short spans take the lanes next
/// to the nodes, so that nested spans do not cross. An edge whose lane hits
/// a node moves to the channel below all nodes.
fn assignLanes(a: std.mem.Allocator, boxes: []const Rect, ends: []const End, shapes: []Shape, floor_y: f32) !void {
    var order: std.ArrayList(usize) = .empty;
    defer order.deinit(a);
    for (shapes, 0..) |s, i| if (s == .channel) try order.append(a, i);
    std.mem.sort(usize, order.items, @as([]const Shape, shapes), bySpan);
    var taken: std.ArrayList(Taken) = .empty;
    defer taken.deinit(a);
    var buf: [6]Point = undefined;
    for (order.items) |i| {
        var ch = shapes[i].channel;
        var base = ch.y;
        const x0 = @min(ch.exit_x, ch.entry_x) - 6;
        const x1 = @max(ch.exit_x, ch.entry_x) + 6;
        var lane = laneOf(taken.items, base, x0, x1);
        var moved = ch;
        moved.y = base + ch.dir * lane_gap * @as(f32, @floatFromInt(lane));
        if (lane > 0 and !pathClear(boxes, ends[i], corners(ends[i], .{ .channel = moved }, &buf))) {
            base = floor_y;
            ch = channelAt(boxes, ends[i], floor_y, 1);
            lane = laneOf(taken.items, base, x0, x1);
            moved = ch;
            moved.y = base + lane_gap * @as(f32, @floatFromInt(lane));
        }
        try taken.append(a, .{ .base = base, .lane = lane, .x0 = x0, .x1 = x1 });
        shapes[i] = .{ .channel = moved };
    }
}

fn corners(e: End, s: Shape, buf: *[6]Point) []const Point {
    switch (s) {
        .curve => {
            buf[0] = e.start;
            buf[1] = e.end;
            return buf[0..2];
        },
        .step => |mx| {
            buf[0..4].* = .{ e.start, .{ .x = mx, .y = e.start.y }, .{ .x = mx, .y = e.end.y }, e.end };
            return buf[0..4];
        },
        .channel => |ch| {
            buf.* = .{
                e.start,
                .{ .x = ch.exit_x, .y = e.start.y },
                .{ .x = ch.exit_x, .y = ch.y },
                .{ .x = ch.entry_x, .y = ch.y },
                .{ .x = ch.entry_x, .y = e.end.y },
                e.end,
            };
            return buf[0..6];
        },
    }
}

fn dist(p: Point, q: Point) f32 {
    const d = q.sub(p);
    return @sqrt(d.x * d.x + d.y * d.y);
}

fn toward(from: Point, to: Point, r: f32) Point {
    const len = dist(from, to);
    if (len < 0.001) return from;
    return .{ .x = from.x + (to.x - from.x) / len * r, .y = from.y + (to.y - from.y) / len * r };
}

fn handle(e: End) f32 {
    return std.math.clamp((e.end.x - e.start.x) * 0.5, min_stub, 160);
}

fn cubic(e: End, t: f32) Point {
    const h = handle(e);
    const b = Point{ .x = e.start.x + h, .y = e.start.y };
    const c = Point{ .x = e.end.x - h, .y = e.end.y };
    const u = 1 - t;
    return .{
        .x = u * u * u * e.start.x + 3 * u * u * t * b.x + 3 * u * t * t * c.x + t * t * t * e.end.x,
        .y = u * u * u * e.start.y + 3 * u * u * t * b.y + 3 * u * t * t * c.y + t * t * t * e.end.y,
    };
}

fn flattenCurve(a: std.mem.Allocator, e: End) ![]Point {
    const n: usize = @intFromFloat(std.math.clamp(@ceil((@abs(e.end.x - e.start.x) + @abs(e.end.y - e.start.y)) / 8), 12, 64));
    const pts = try a.alloc(Point, n + 1);
    for (pts, 0..) |*p, i| p.* = cubic(e, @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n)));
    return pts;
}

/// Drops repeated and collinear corners, then rounds each corner with a
/// quadratic arc.
fn rounded(a: std.mem.Allocator, raw: []const Point) ![]Point {
    var pts: [6]Point = undefined;
    var n: usize = 0;
    for (raw) |p| {
        if (n > 0 and dist(pts[n - 1], p) < 0.5) continue;
        if (n >= 2) {
            const u = pts[n - 1].sub(pts[n - 2]);
            const v = p.sub(pts[n - 1]);
            if (@abs(u.x * v.y - u.y * v.x) < 0.01 and u.x * v.x + u.y * v.y > 0) {
                pts[n - 1] = p;
                continue;
            }
        }
        pts[n] = p;
        n += 1;
    }
    var out: std.ArrayList(Point) = .empty;
    errdefer out.deinit(a);
    try out.append(a, pts[0]);
    if (n >= 3) for (1..n - 1) |i| {
        const at = pts[i];
        const r = @min(corner, @min(dist(pts[i - 1], at), dist(at, pts[i + 1])) * 0.5);
        const p0 = toward(at, pts[i - 1], r);
        const p1 = toward(at, pts[i + 1], r);
        for (0..7) |k| {
            const t = @as(f32, @floatFromInt(k)) / 6;
            const u = 1 - t;
            try out.append(a, .{ .x = u * u * p0.x + 2 * u * t * at.x + t * t * p1.x, .y = u * u * p0.y + 2 * u * t * at.y + t * t * p1.y });
        }
    };
    if (n >= 2) try out.append(a, pts[n - 1]);
    return out.toOwnedSlice(a);
}

fn midpoint(pts: []const Point) Point {
    var total: f32 = 0;
    for (pts[0 .. pts.len - 1], pts[1..]) |p, q| total += dist(p, q);
    var left = total / 2;
    for (pts[0 .. pts.len - 1], pts[1..]) |p, q| {
        const len = dist(p, q);
        if (left <= len) return toward(p, q, left);
        left -= len;
    }
    return pts[pts.len - 1];
}

fn labelFree(boxes: []const Rect, placed: []const Rect, r: Rect) bool {
    for (boxes) |b| if (overlaps(r, b.outset(.all(4)))) return false;
    for (placed) |p| if (overlaps(r, p.outset(.all(3)))) return false;
    return true;
}

fn placeLabel(boxes: []const Rect, placed: []const Rect, e: End, s: Shape) ?Rect {
    const w = e.label_w;
    const h = label_h;
    var x0: f32 = undefined;
    var x1: f32 = undefined;
    var y: f32 = undefined;
    switch (s) {
        .curve => {
            if (e.end.x - e.start.x < w + 16) return null;
            const at = cubic(e, 0.5);
            const r = Rect{ .x = at.x - w / 2, .y = at.y - h / 2, .w = w, .h = h };
            return if (labelFree(boxes, placed, r)) r else null;
        },
        .step => |mx| {
            // The longer of the two horizontal runs.
            if (mx - e.start.x >= e.end.x - mx) {
                x0 = e.start.x;
                x1 = mx;
                y = e.start.y;
            } else {
                x0 = mx;
                x1 = e.end.x;
                y = e.end.y;
            }
        },
        .channel => |ch| {
            x0 = @min(ch.exit_x, ch.entry_x);
            x1 = @max(ch.exit_x, ch.entry_x);
            y = ch.y;
        },
    }
    x0 += corner + 2;
    x1 -= corner + 2;
    if (x1 - x0 < w) return null;
    for ([_]f32{ 0.5, 0.3, 0.7, 0.15, 0.85, 0, 1 }) |f| {
        const cx = x0 + w / 2 + f * (x1 - x0 - w);
        const r = Rect{ .x = cx - w / 2, .y = y - h / 2, .w = w, .h = h };
        if (labelFree(boxes, placed, r)) return r;
    }
    return null;
}
