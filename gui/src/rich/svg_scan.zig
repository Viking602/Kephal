//! Scan conversion on a supersampled pixel grid. Stroke outlines are built in
//! user space before the transform, preserving anisotropic scales and joins.
const std = @import("std");
const geom = @import("svg_path.zig");
const paint = @import("svg_paint.zig");
const P = geom.P;
const Matrix = geom.Matrix;
const Path = geom.Path;
const Color = paint.Color;
const Allocator = std.mem.Allocator;
pub const Surface = struct {
    pixels: []Color,
    w: usize,
    h: usize,
    x: i32 = 0,
    y: i32 = 0,
    pub fn init(a: Allocator, w: usize, h: usize, x: i32, y: i32) !Surface {
        const pixels = try a.alloc(Color, try std.math.mul(usize, w, h));
        @memset(pixels, paint.clear);
        return .{ .pixels = pixels, .w = w, .h = h, .x = x, .y = y };
    }
};
pub const Stroke = struct { width: f64 = 1, cap: enum { butt, round, square } = .butt, join: enum { miter, round, bevel } = .miter, miter: f64 = 4, dashes: []const u8 = "", offset: f64 = 0 };
const Edge = struct { a: P, b: P };
const Hit = struct {
    x: f64,
    winding: i32,
    fn less(_: void, a: Hit, b: Hit) bool {
        return a.x < b.x;
    }
};
pub const Edges = struct {
    alloc: Allocator,
    m: Matrix,
    list: std.ArrayList(Edge) = .empty,
    fn edge(e: *Edges, a: P, b: P) !void {
        const u = e.m.apply(a);
        const v = e.m.apply(b);
        if (u[1] != v[1]) try e.list.append(e.alloc, .{ .a = u, .b = v });
    }
    fn polygon(e: *Edges, pts: []const P, positive: bool) !void {
        if (pts.len < 3) return;
        var area: f64 = 0;
        var prev = pts[pts.len - 1];
        if (positive) for (pts) |p| {
            area += geom.cross(prev, p);
            prev = p;
        };
        for (pts) |p| {
            if (area < 0) try e.edge(p, prev) else try e.edge(prev, p);
            prev = p;
        }
    }
    pub fn fill(e: *Edges, p: Path) !void {
        for (0..p.contours.items.len) |i| try e.polygon(p.range(i), false);
    }
    fn disk(e: *Edges, c: P, r: f64) !void {
        const scale = r * e.m.magnitude();
        const n: usize = @intFromFloat(std.math.clamp(@ceil(std.math.pi / std.math.acos(std.math.clamp(1 - 0.18 / @max(1, scale), -1, 1))), 8, 1024));
        const start = c + P{ r, 0 };
        var prev = start;
        for (1..n) |i| {
            const t = 2 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n));
            const p = c + geom.times(P{ @cos(t), @sin(t) }, r);
            try e.edge(prev, p);
            prev = p;
        }
        try e.edge(prev, start);
    }
    fn joinAt(e: *Edges, p: P, u: P, v: P, s: Stroke) !void {
        const r = s.width / 2;
        const turn = geom.cross(u, v);
        if (@abs(turn) < 1e-10) {
            if (geom.dot(u, v) < 0 and s.join == .round) try e.disk(p, r);
            return;
        }
        if (s.join == .round) return e.disk(p, r);
        const sign: f64 = if (turn > 0) -1 else 1;
        const n1 = geom.times(P{ -u[1], u[0] }, r * sign);
        const n2 = geom.times(P{ -v[1], v[0] }, r * sign);
        if (s.join == .miter) {
            const miter = geom.times(n1 + n2, 1 / (1 + geom.dot(u, v)));
            if (geom.length(miter) <= s.miter * r) return e.polygon(&.{ p, p + n1, p + miter, p + n2 }, true);
        }
        try e.polygon(&.{ p, p + n1, p + n2 }, true);
    }
    fn outline(e: *Edges, pts: []const P, closed: bool, s: Stroke) !void {
        if (pts.len == 0) return;
        const r = s.width / 2;
        var prior: ?P = null;
        var first: P = undefined;
        var last = pts[0];
        for (0..pts.len - 1 + @intFromBool(closed)) |i| {
            const a = pts[i];
            const b = pts[(i + 1) % pts.len];
            const d = b - a;
            const len = geom.length(d);
            if (len < 1e-12) continue;
            const u = geom.times(d, 1 / len);
            const n = geom.times(P{ -u[1], u[0] }, r);
            try e.polygon(&.{ a + n, a - n, b - n, b + n }, true);
            if (prior) |prev| try e.joinAt(a, prev, u, s) else first = u;
            last = b;
            prior = u;
        }
        if (prior) |end| {
            if (closed) {
                try e.joinAt(last, end, first, s);
                return;
            }
            if (s.cap == .square) {
                for ([2]P{ pts[0], last }, [2]P{ -first, end }) |p, u| {
                    const n = geom.times(P{ -u[1], u[0] }, r);
                    const d = geom.times(u, r);
                    try e.polygon(&.{ p + n, p - n, p - n + d, p + n + d }, true);
                }
            }
        } else if (s.cap == .square and pts.len > 1) try e.polygon(&.{ last + P{ -r, -r }, last + P{ r, -r }, last + P{ r, r }, last + P{ -r, r } }, true);
        if (s.cap == .round and pts.len > 1) {
            try e.disk(pts[0], r);
            if (prior != null) try e.disk(last, r);
        }
    }
    pub fn stroke(e: *Edges, path: Path, s: Stroke) !void {
        if (s.width <= 0) return;
        var nums: geom.Numbers = .{ .s = s.dashes };
        var dash: std.ArrayList(f64) = .empty;
        var total: f64 = 0;
        while (nums.next()) |v| {
            if (v < 0) {
                total = 0;
                break;
            }
            try dash.append(e.alloc, v);
            total += v;
        }
        if (dash.items.len % 2 == 1) {
            const count = dash.items.len;
            try dash.ensureUnusedCapacity(e.alloc, count);
            dash.appendSliceAssumeCapacity(dash.items[0..count]);
            total *= 2;
        }
        for (path.contours.items, 0..) |c, i| {
            const pts = path.range(i);
            if (total <= 0 or pts.len < 2) {
                try e.outline(pts, c.closed, s);
                continue;
            }
            var phase = @mod(s.offset, total);
            var idx: usize = 0;
            while (phase >= dash.items[idx]) {
                phase -= dash.items[idx];
                idx = (idx + 1) % dash.items.len;
            }
            var left = dash.items[idx] - phase;
            var run: std.ArrayList(P) = .empty;
            for (0..pts.len - 1 + @intFromBool(c.closed)) |j| {
                const a = pts[j];
                const b = pts[(j + 1) % pts.len];
                const len = geom.length(b - a);
                var pos: f64 = 0;
                while (pos < len) {
                    if (left <= 1e-10) {
                        if (run.items.len > 0) {
                            try e.outline(run.items, false, s);
                            run.clearRetainingCapacity();
                        }
                        idx = (idx + 1) % dash.items.len;
                        left = dash.items[idx];
                        if (left == 0) continue;
                    }
                    const step = @min(len - pos, left);
                    if (idx % 2 == 0) {
                        if (run.items.len == 0) try run.append(e.alloc, a + geom.times(b - a, pos / len));
                        try run.append(e.alloc, a + geom.times(b - a, (pos + step) / len));
                    }
                    pos += step;
                    left -= step;
                }
            }
            try e.outline(run.items, false, s);
        }
    }
    fn bound(x: f64, size: usize) usize {
        return @intFromFloat(std.math.clamp(@ceil(x - 0.5), 0, @as(f64, @floatFromInt(size))));
    }
    pub fn draw(e: Edges, surf: Surface, brush: paint.Paint, opacity: u8, even: bool) !void {
        if (e.list.items.len == 0 or opacity == 0) return;
        const hits = try e.alloc.alloc(Hit, e.list.items.len);
        const ox: f64 = @floatFromInt(surf.x);
        const oy: f64 = @floatFromInt(surf.y);
        var ymin: f64 = std.math.inf(f64);
        var ymax = -ymin;
        for (e.list.items) |edge_| {
            ymin = @min(ymin, edge_.a[1], edge_.b[1]);
            ymax = @max(ymax, edge_.a[1], edge_.b[1]);
        }
        const solid = if (brush == .color) brush.sample(.{ 0, 0 }, opacity) else null;
        for (bound(ymin - oy, surf.h)..bound(ymax - oy, surf.h)) |row| {
            const y = oy + @as(f64, @floatFromInt(row)) + 0.5;
            var count: usize = 0;
            for (e.list.items) |ed| {
                if ((ed.a[1] > y) == (ed.b[1] > y)) continue;
                hits[count] = .{ .x = ed.a[0] + (y - ed.a[1]) * (ed.b[0] - ed.a[0]) / (ed.b[1] - ed.a[1]), .winding = if (ed.a[1] < ed.b[1]) 1 else -1 };
                count += 1;
            }
            std.mem.sortUnstable(Hit, hits[0..count], {}, Hit.less);
            var winding: i32 = 0;
            var left: usize = 0;
            for (hits[0..count]) |hit| {
                const right = bound(hit.x - ox, surf.w);
                if ((if (even) @mod(winding, 2) != 0 else winding != 0) and right > left) {
                    const span = surf.pixels[row * surf.w + left ..][0 .. right - left];
                    if (solid) |color| {
                        if (color[3] == 255) @memset(span, color) else for (span) |*dst| paint.blend(dst, color);
                    } else for (span, left..) |*dst, col| paint.blend(dst, brush.sample(.{ ox + @as(f64, @floatFromInt(col)) + 0.5, y }, opacity));
                }
                winding += hit.winding;
                left = right;
            }
        }
    }
};
