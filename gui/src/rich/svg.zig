//! Pure Zig SVG icon renderer. Coordinates remain in user space through path
//! subdivision and stroke expansion. Compositing uses premultiplied RGBA on
//! a 4 × 4 sample grid, including offscreen groups, masks, and filter inputs.
const std = @import("std");
const geom = @import("svg_path.zig");
const xml = @import("svg_xml.zig");
const paint = @import("svg_paint.zig");
const scan = @import("svg_scan.zig");
const P = geom.P;
const Matrix = geom.Matrix;
const Path = geom.Path;
const Node = xml.Node;
const Surface = scan.Surface;
const eq = geom.eq;
const Allocator = std.mem.Allocator;
pub const Color = paint.Color;
const aa = 4;
const Style = struct {
    ink: Color,
    fill: []const u8 = "black",
    stroke: []const u8 = "none",
    fill_opacity: f64 = 1,
    stroke_opacity: f64 = 1,
    even: bool = false,
    clip_even: bool = false,
    pen: scan.Stroke = .{},
    fn inherit(parent: Style, n: Node, doc: xml.Document) Style {
        var s = parent;
        if (n.prop("color")) |v| s.ink = paint.solid(v, s.ink, doc, 0);
        if (n.prop("fill")) |v| s.fill = v;
        if (n.prop("stroke")) |v| s.stroke = v;
        if (n.prop("fill-opacity")) |v| s.fill_opacity = paint.measure(v, 1, 1);
        if (n.prop("stroke-opacity")) |v| s.stroke_opacity = paint.measure(v, 1, 1);
        if (n.prop("fill-rule")) |v| s.even = eq(v, "evenodd");
        if (n.prop("clip-rule")) |v| s.clip_even = eq(v, "evenodd");
        if (n.prop("stroke-width")) |v| s.pen.width = paint.number(v, 1);
        if (n.prop("stroke-linecap")) |v| s.pen.cap = std.meta.stringToEnum(@TypeOf(s.pen.cap), v) orelse .butt;
        if (n.prop("stroke-linejoin")) |v| s.pen.join = std.meta.stringToEnum(@TypeOf(s.pen.join), v) orelse .miter;
        if (n.prop("stroke-miterlimit")) |v| s.pen.miter = paint.number(v, 4);
        if (n.prop("stroke-dasharray")) |v| s.pen.dashes = v;
        if (n.prop("stroke-dashoffset")) |v| s.pen.offset = paint.number(v, 0);
        return s;
    }
};
fn value(n: Node, key: []const u8, ref: f64) f64 {
    return paint.measure(n.attr(key) orelse "", ref, 0);
}
fn shape(a: Allocator, n: Node, m: Matrix, v: P) !Path {
    var p: Path = .{ .alloc = a, .tolerance = 0.20 / @max(1e-15, m.magnitude()) };
    const tag = n.name;
    if (eq(tag, "path")) try p.parse(n.attr("d") orelse "") else if (eq(tag, "polygon") or eq(tag, "polyline")) {
        var nums: geom.Numbers = .{ .s = n.attr("points") orelse "" };
        while (nums.next()) |x| {
            const y = nums.next() orelse return error.InvalidPath;
            if (p.points.items.len == 0) try p.move(.{ x, y }) else try p.line(.{ x, y });
        }
        if (eq(tag, "polygon")) p.close();
    } else if (eq(tag, "line")) {
        try p.move(.{ value(n, "x1", v[0]), value(n, "y1", v[1]) });
        try p.line(.{ value(n, "x2", v[0]), value(n, "y2", v[1]) });
    } else if (eq(tag, "rect")) {
        const x = value(n, "x", v[0]);
        const y = value(n, "y", v[1]);
        const w = value(n, "width", v[0]);
        const h = value(n, "height", v[1]);
        if (w <= 0 or h <= 0) return p;
        const rx0 = paint.measure(n.attr("rx") orelse n.attr("ry") orelse "", v[0], 0);
        const ry0 = paint.measure(n.attr("ry") orelse n.attr("rx") orelse "", v[1], 0);
        const rx = std.math.clamp(rx0, 0, w / 2);
        const ry = std.math.clamp(ry0, 0, h / 2);
        if (rx == 0 or ry == 0) {
            try p.move(.{ x, y });
            try p.line(.{ x + w, y });
            try p.line(.{ x + w, y + h });
            try p.line(.{ x, y + h });
        } else {
            const q = std.math.pi / 2.0;
            try p.move(.{ x + rx, y });
            const centers = [4]P{ .{ x + w - rx, y + ry }, .{ x + w - rx, y + h - ry }, .{ x + rx, y + h - ry }, .{ x + rx, y + ry } };
            const starts = [4]P{ .{ x + w - rx, y }, .{ x + w, y + h - ry }, .{ x + rx, y + h }, .{ x, y + ry } };
            for (centers, starts, 0..) |c, start, i| {
                try p.line(start);
                try p.ellipseArc(c, .{ rx, ry }, 0, (@as(f64, @floatFromInt(i)) - 1) * q, q);
            }
        }
        p.close();
    } else if (eq(tag, "circle") or eq(tag, "ellipse")) {
        const c = P{ value(n, "cx", v[0]), value(n, "cy", v[1]) };
        const r: P = if (eq(tag, "circle")) @splat(value(n, "r", geom.length(v) / @sqrt(2.0))) else .{ value(n, "rx", v[0]), value(n, "ry", v[1]) };
        if (r[0] > 0 and r[1] > 0) {
            try p.move(c + P{ r[0], 0 });
            try p.ellipseArc(c, r, 0, 0, 2 * std.math.pi);
            p.close();
        }
    }
    return p;
}
const Bounds = struct {
    lo: P = @splat(std.math.inf(f64)),
    hi: P = @splat(-std.math.inf(f64)),
    fn include(b: *Bounds, p: P) void {
        b.lo = @min(b.lo, p);
        b.hi = @max(b.hi, p);
    }
    fn matrix(b: Bounds) Matrix {
        return .{ .a = b.hi[0] - b.lo[0], .d = b.hi[1] - b.lo[1], .e = b.lo[0], .f = b.lo[1] };
    }
};
const Renderer = struct {
    a: Allocator,
    doc: xml.Document,
    v: P,
    ink: Color,
    fn bounds(r: Renderer, a: Allocator, i: usize, m: Matrix, b: *Bounds, depth: usize) anyerror!void {
        if (depth > 128) return error.SvgNesting;
        const n = r.doc.nodes.items[i];
        if (eq(n.name, "g") or eq(n.name, "svg")) {
            var j = i + 1;
            while (j < n.end) : (j = r.doc.nodes.items[j].end)
                try r.bounds(a, j, m.mul(geom.transform(r.doc.nodes.items[j].attr("transform") orelse "")), b, depth + 1);
        } else {
            const p = try shape(a, n, m, r.v);
            for (p.points.items) |point| b.include(m.apply(point));
        }
    }
    fn content(r: Renderer, i: usize, m: Matrix, s: Style, dst: Surface, clip: bool, depth: usize) anyerror!void {
        const n = r.doc.nodes.items[i];
        if (eq(n.name, "g") or eq(n.name, "svg") or eq(n.name, "clipPath") or eq(n.name, "mask")) {
            var j = i + 1;
            while (j < n.end) : (j = r.doc.nodes.items[j].end) try r.render(j, m, s, dst, clip, false, depth + 1);
            return;
        }
        var scratch = std.heap.ArenaAllocator.init(r.a);
        defer scratch.deinit();
        const a = scratch.allocator();
        const path = try shape(a, n, m, r.v);
        if (path.points.items.len == 0) return;
        var b: Bounds = .{};
        for (path.points.items) |p| b.include(p);
        var edges: scan.Edges = .{ .alloc = a, .m = m };
        if (clip or !eq(s.fill, "none")) {
            try edges.fill(path);
            const brush = if (clip) paint.Paint{ .color = .{ 255, 255, 255, 255 } } else try paint.resolve(a, r.doc, s.fill, s.ink, m, b.lo, b.hi, r.v);
            try edges.draw(dst, brush, if (clip) 255 else paint.byte(s.fill_opacity * 255), if (clip) s.clip_even else s.even);
        }
        if (!clip and !eq(s.stroke, "none") and s.pen.width > 0) {
            edges.list.clearRetainingCapacity();
            try edges.stroke(path, s.pen);
            try edges.draw(dst, try paint.resolve(a, r.doc, s.stroke, s.ink, m, b.lo, b.hi, r.v), paint.byte(s.stroke_opacity * 255), false);
        }
    }
    fn referenceStyle(r: Renderer, i: usize, depth: usize) !Style {
        if (depth > 128) return error.SvgNesting;
        const n = r.doc.nodes.items[i];
        const parent: Style = if (n.parent) |j| try r.referenceStyle(j, depth + 1) else .{ .ink = r.ink };
        return parent.inherit(n, r.doc);
    }
    fn render(r: Renderer, i: usize, parent: Matrix, inherited: Style, dst: Surface, clip: bool, reference: bool, depth: usize) anyerror!void {
        if (depth > 128) return error.SvgNesting;
        const n = r.doc.nodes.items[i];
        if (!reference and (eq(n.name, "defs") or eq(n.name, "clipPath") or eq(n.name, "mask") or eq(n.name, "filter") or eq(n.name, "title") or eq(n.name, "style") or eq(n.name, "linearGradient") or eq(n.name, "radialGradient"))) return;
        if (eq(n.prop("display") orelse "", "none")) return;
        const m = parent.mul(geom.transform(n.attr("transform") orelse ""));
        if (m.inverse() == null) return;
        const s = if (reference) try r.referenceStyle(i, 0) else inherited.inherit(n, r.doc);
        const opacity = if (clip) 255 else paint.byte(255 * paint.measure(n.prop("opacity") orelse "1", 1, 1));
        const clip_id = r.doc.ref(n.prop("clip-path") orelse "");
        const mask_id = r.doc.ref(n.prop("mask") orelse "");
        const filter = n.prop("filter") orelse "";
        const filter_id = r.doc.ref(filter);
        const gray = if (std.mem.startsWith(u8, filter, "grayscale(") and std.mem.endsWith(u8, filter, ")")) std.math.clamp(paint.measure(filter[10 .. filter.len - 1], 1, 1), 0, 1) else 0;
        const mode = std.meta.stringToEnum(BlendMode, n.prop("mix-blend-mode") orelse "") orelse .normal;
        if (opacity == 255 and clip_id == null and mask_id == null and filter_id == null and gray == 0 and mode == .normal) return r.content(i, m, s, dst, clip, depth);
        if (opacity == 0) return;
        const sigma = if (filter_id) |id| r.deviation(id, m) else P{ 0, 0 };
        // A Gaussian receives contributions from geometry outside the viewport.
        const padx: usize = @intFromFloat(@ceil(sigma[0] * 3));
        const pady: usize = @intFromFloat(@ceil(sigma[1] * 3));
        const layer = try Surface.init(r.a, dst.w + 2 * padx, dst.h + 2 * pady, dst.x - @as(i32, @intCast(padx)), dst.y - @as(i32, @intCast(pady)));
        defer r.a.free(layer.pixels);
        try r.content(i, m, s, layer, clip, depth);
        if (filter_id) |id| {
            const filter_node = r.doc.nodes.items[id];
            try filterPrimitives(r.a, r.doc.nodes.items[id + 1 .. filter_node.end], layer, m);
            const region = try r.effectRegion(i, filter_node, m, "filterUnits");
            for (layer.pixels, 0..) |*color, j| if (!region.contains(samplePoint(layer, j))) {
                color.* = paint.clear;
            };
        }
        for ([2]?usize{ clip_id, mask_id }, 0..) |ref, k| {
            const id = ref orelse continue;
            const node = r.doc.nodes.items[id];
            const mask = try Surface.init(r.a, dst.w, dst.h, dst.x, dst.y);
            defer r.a.free(mask.pixels);
            var unit = m;
            const bbox = eq(node.attr(if (k == 0) "clipPathUnits" else "maskContentUnits") orelse "", "objectBoundingBox");
            var scratch = std.heap.ArenaAllocator.init(r.a);
            defer scratch.deinit();
            var b: Bounds = .{};
            if (bbox) {
                try r.bounds(scratch.allocator(), i, .{}, &b, 0);
                if (!std.math.isFinite(b.lo[0])) return;
            }
            if (bbox) unit = unit.mul(b.matrix());
            try r.render(id, unit, s, mask, k == 0, true, depth + 1);
            const alpha_only = k == 0 or eq(node.prop("mask-type") orelse "", "alpha");
            const region = if (k == 1) try r.effectRegion(i, node, m, "maskUnits") else null;
            for (mask.pixels, 0..) |col, j| {
                var alpha: u8 = if (alpha_only) col[3] else luminance(col);
                if (region) |rect| if (!rect.contains(samplePoint(mask, j))) {
                    alpha = 0;
                };
                const index = (pady + j / dst.w) * layer.w + padx + j % dst.w;
                layer.pixels[index] = paint.scale(layer.pixels[index], alpha);
            }
        }
        for (dst.pixels, 0..) |*col, j| {
            var src = paint.scale(layer.pixels[(pady + j / dst.w) * layer.w + padx + j % dst.w], opacity);
            if (gray > 0) {
                const y: f64 = @floatFromInt(luminance(src));
                for (0..3) |k| src[k] = paint.byte((1 - gray) * @as(f64, @floatFromInt(src[k])) + gray * y);
            }
            composite(col, src, mode);
        }
    }
    fn effectRegion(r: Renderer, target: usize, n: Node, m: Matrix, units_key: []const u8) !Region {
        var mat = m;
        var ref = r.v;
        if (!eq(n.attr(units_key) orelse "", "userSpaceOnUse")) {
            var arena = std.heap.ArenaAllocator.init(r.a);
            defer arena.deinit();
            var b: Bounds = .{};
            try r.bounds(arena.allocator(), target, .{}, &b, 0);
            if (!std.math.isFinite(b.lo[0])) return .{};
            mat = mat.mul(b.matrix());
            ref = .{ 1, 1 };
        }
        const origin = P{ paint.measure(n.attr("x") orelse "-10%", ref[0], 0), paint.measure(n.attr("y") orelse "-10%", ref[1], 0) };
        return .{ .inverse = mat.inverse(), .lo = origin, .hi = origin + P{ paint.measure(n.attr("width") orelse "120%", ref[0], 0), paint.measure(n.attr("height") orelse "120%", ref[1], 0) } };
    }
    fn deviation(r: Renderer, id: usize, m: Matrix) P {
        const n = r.doc.nodes.items[id];
        for (r.doc.nodes.items[id + 1 .. n.end]) |child| if (eq(child.name, "feGaussianBlur")) {
            return blurSigma(child, m);
        };
        return .{ 0, 0 };
    }
};
const Region = struct {
    inverse: ?Matrix = null,
    lo: P = .{ 0, 0 },
    hi: P = .{ 0, 0 },
    fn contains(r: Region, p: P) bool {
        const m = r.inverse orelse return false;
        const q = m.apply(p);
        return @reduce(.And, (q >= r.lo)) and @reduce(.And, (q < r.hi));
    }
};
fn samplePoint(s: Surface, i: usize) P {
    return .{ @as(f64, @floatFromInt(s.x)) + @as(f64, @floatFromInt(i % s.w)) + 0.5, @as(f64, @floatFromInt(s.y)) + @as(f64, @floatFromInt(i / s.w)) + 0.5 };
}
fn luminance(c: Color) u8 {
    return @intCast((@as(u32, c[0]) * 2126 + @as(u32, c[1]) * 7152 + @as(u32, c[2]) * 722 + 5000) / 10000);
}
const BlendMode = enum { normal, screen, overlay };
fn composite(dst: *Color, src: Color, mode: BlendMode) void {
    if (mode == .normal or dst[3] == 0) {
        paint.blend(dst, src);
        return;
    }
    if (src[3] == 0) return;
    const a = @as(f64, @floatFromInt(src[3])) / 255;
    const b = @as(f64, @floatFromInt(dst[3])) / 255;
    for (0..3) |i| {
        const x = @as(f64, @floatFromInt(src[i])) / 255 / a;
        const y = @as(f64, @floatFromInt(dst[i])) / 255 / b;
        const mixed = if (mode == .screen) x + y - x * y else if (y <= 0.5) 2 * x * y else 1 - 2 * (1 - x) * (1 - y);
        dst[i] = paint.byte(255 * (a * (1 - b) * x + b * (1 - a) * y + a * b * mixed));
    }
    dst[3] = paint.byte(255 * (a + b - a * b));
}
fn boxPass(src: []const Color, dst: []Color, lines: usize, count: usize, line_step: usize, step: usize, radius: usize) void {
    if (radius == 0) {
        @memcpy(dst, src);
        return;
    }
    const win: u32 = @intCast(2 * radius + 1);
    for (0..lines) |line| {
        const start = line * line_step;
        var sum = [4]u32{ 0, 0, 0, 0 };
        for (0..@min(count, radius + 1)) |i| for (0..4) |c| {
            sum[c] += src[start + i * step][c];
        };
        for (0..count) |i| {
            for (0..4) |c| {
                dst[start + i * step][c] = @intCast((sum[c] + win / 2) / win);
                if (i >= radius) sum[c] -= src[start + (i - radius) * step][c];
                if (i + radius + 1 < count) sum[c] += src[start + (i + radius + 1) * step][c];
            }
        }
    }
}
fn boxRadius(sigma: f64, pass: usize) usize {
    const ideal = @sqrt(4 * sigma * sigma + 1);
    var lower: usize = @intFromFloat(@floor(ideal));
    if (lower % 2 == 0) lower -= 1;
    const w: f64 = @floatFromInt(lower);
    const small = @round((12 * sigma * sigma - 3 * w * w - 12 * w - 9) / (-4 * w - 4));
    return lower / 2 + @intFromBool(@as(f64, @floatFromInt(pass)) >= small);
}
fn filterPrimitives(a: Allocator, nodes: []const Node, layer: Surface, m: Matrix) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    var results: std.StringHashMapUnmanaged([]const Color) = .empty;
    try results.put(temp, "SourceGraphic", layer.pixels);
    var previous: []const Color = layer.pixels;
    for (nodes) |n| {
        const input_name = n.attr("in") orelse "";
        if (eq(input_name, "SourceAlpha") and !results.contains("SourceAlpha")) {
            const alpha = try temp.alloc(Color, layer.pixels.len);
            for (alpha, layer.pixels) |*c, p| c.* = .{ 0, 0, 0, p[3] };
            try results.put(temp, "SourceAlpha", alpha);
        }
        const input = results.get(input_name) orelse previous;
        const other = results.get(n.attr("in2") orelse "") orelse layer.pixels;
        const out = try temp.alloc(Color, input.len);
        if (eq(n.name, "feGaussianBlur")) {
            const tmp = try temp.alloc(Color, input.len);
            const sigma = blurSigma(n, m);
            for (0..3) |pass| {
                boxPass(if (pass == 0) input else out, tmp, layer.h, layer.w, layer.w, 1, boxRadius(sigma[0], pass));
                boxPass(tmp, out, layer.w, layer.h, 1, layer.w, boxRadius(sigma[1], pass));
            }
        } else if (eq(n.name, "feFlood")) {
            var c = paint.solid(n.prop("flood-color") orelse "black", paint.black, .{}, 0);
            c[3] = paint.mul8(c[3], paint.byte(255 * paint.measure(n.prop("flood-opacity") orelse "1", 1, 1)));
            for (0..3) |k| c[k] = paint.mul8(c[k], c[3]);
            @memset(out, c);
        } else if (eq(n.name, "feColorMatrix")) {
            var nums: geom.Numbers = .{ .s = n.attr("values") orelse "" };
            var mat: [20]f64 = undefined;
            for (&mat) |*v| v.* = nums.next() orelse return error.InvalidFilter;
            for (out, input) |*dst, c| {
                const alpha: f64 = @floatFromInt(c[3]);
                const f = if (alpha > 0) 1 / alpha else 0;
                const channels = [5]f64{ @as(f64, @floatFromInt(c[0])) * f, @as(f64, @floatFromInt(c[1])) * f, @as(f64, @floatFromInt(c[2])) * f, alpha / 255, 1 };
                for (0..4) |row| {
                    var v: f64 = 0;
                    for (channels, 0..) |component, k| v += mat[row * 5 + k] * component;
                    dst[row] = paint.byte(255 * v);
                }
                for (0..3) |k| dst[k] = paint.mul8(dst[k], dst[3]);
            }
        } else if (eq(n.name, "feComposite") and eq(n.attr("operator") orelse "", "arithmetic")) {
            const k1 = value(n, "k1", 1);
            const k2 = value(n, "k2", 1);
            const k3 = value(n, "k3", 1);
            const k4 = value(n, "k4", 1);
            for (out, input, other) |*dst, c, b| {
                for (0..4) |k| {
                    const x: f64 = @floatFromInt(c[k]);
                    const y: f64 = @floatFromInt(b[k]);
                    dst[k] = paint.byte(k1 * x * y / 255 + k2 * x + k3 * y + k4 * 255);
                }
                for (0..3) |k| dst[k] = @min(dst[k], dst[3]);
            }
        } else if (eq(n.name, "feBlend")) {
            const mode = std.meta.stringToEnum(BlendMode, n.attr("mode") orelse "") orelse .normal;
            for (out, input, other) |*dst, c, b| {
                dst.* = b;
                composite(dst, c, mode);
            }
        } else if (eq(n.name, "feOffset")) {
            @memset(out, paint.clear);
            const offset = m.apply(.{ value(n, "dx", 1), value(n, "dy", 1) }) - P{ m.e, m.f };
            const dx: isize = @intFromFloat(std.math.clamp(@round(offset[0]), -1e8, 1e8));
            const dy: isize = @intFromFloat(std.math.clamp(@round(offset[1]), -1e8, 1e8));
            for (out, 0..) |*c, i| {
                const x = @as(isize, @intCast(i % layer.w)) - dx;
                const y = @as(isize, @intCast(i / layer.w)) - dy;
                if (x >= 0 and y >= 0 and x < layer.w and y < layer.h) c.* = input[@as(usize, @intCast(y)) * layer.w + @as(usize, @intCast(x))];
            }
        } else continue;
        if (n.attr("result")) |key| try results.put(temp, key, out);
        previous = out;
    }
    if (previous.ptr != layer.pixels.ptr) @memcpy(layer.pixels, previous);
}
fn blurSigma(n: Node, m: Matrix) P {
    var nums: geom.Numbers = .{ .s = n.attr("stdDeviation") orelse "" };
    const sx = nums.next() orelse 0;
    const sy = nums.next() orelse sx;
    return @min(@as(P, @splat(128)), P{ geom.length(.{ m.a * sx, m.c * sy }), geom.length(.{ m.b * sx, m.d * sy }) });
}
/// Caller owns the row-major, tightly packed premultiplied RGBA result.
pub fn rasterizeRgba(a: Allocator, data: []const u8, w: u16, h: u16, ink_rgba: Color, dark: bool) ![]u8 {
    if (w == 0 or h == 0) return error.InvalidSize;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const doc = try xml.Document.parse(arena.allocator(), data, dark);
    const root = doc.nodes.items[0];
    var origin: P = .{ 0, 0 };
    var size: P = .{ paint.number(root.attr("width") orelse "", 24), paint.number(root.attr("height") orelse "", 24) };
    if (root.attr("viewBox")) |box| {
        var nums: geom.Numbers = .{ .s = box };
        inline for (0..2) |i| origin[i] = nums.next() orelse return error.InvalidViewBox;
        inline for (0..2) |i| size[i] = nums.next() orelse return error.InvalidViewBox;
    }
    if (size[0] <= 0 or size[1] <= 0) return error.InvalidViewBox;
    const sw = @as(usize, w) * aa;
    const sh = @as(usize, h) * aa;
    const grid = P{ @floatFromInt(sw), @floatFromInt(sh) };
    const fit = @min(grid[0] / size[0], grid[1] / size[1]);
    const pad = geom.times(grid - geom.times(size, fit), 0.5);
    const m: Matrix = .{ .a = fit, .d = fit, .e = pad[0] - origin[0] * fit, .f = pad[1] - origin[1] * fit };
    const surface = try Surface.init(a, sw, sh, 0, 0);
    defer a.free(surface.pixels);
    const renderer: Renderer = .{ .a = a, .doc = doc, .v = size, .ink = ink_rgba };
    try renderer.render(0, m, .{ .ink = ink_rgba }, surface, false, false, 0);
    const out = try a.alloc(u8, @as(usize, w) * h * 4);
    const left: usize = @intFromFloat(@max(0, @ceil(pad[0] - 0.5)));
    const top: usize = @intFromFloat(@max(0, @ceil(pad[1] - 0.5)));
    const right: usize = @intFromFloat(@ceil(grid[0] - pad[0] - 0.5));
    const bottom: usize = @intFromFloat(@ceil(grid[1] - pad[1] - 0.5));
    for (0..h) |y| for (0..w) |x| {
        var sum = [4]u16{ 0, 0, 0, 0 };
        for (0..aa) |dy| {
            const row = y * aa + dy;
            if (row < top or row >= bottom) continue;
            for (0..aa) |dx| {
                const col = x * aa + dx;
                if (col < left or col >= right) continue;
                for (surface.pixels[row * sw + col], 0..) |v, k| sum[k] += v;
            }
        }
        for (0..4) |k| out[(y * w + x) * 4 + k] = @intCast((sum[k] + aa * aa / 2) / (aa * aa));
    };
    return out;
}
pub const rasterize = rasterizeRgba;
pub fn alphaFromRgba(a: Allocator, rgba: []const u8) ![]u8 {
    const out = try a.alloc(u8, rgba.len / 4);
    for (out, 0..) |*v, i| v.* = rgba[i * 4 + 3];
    return out;
}
pub fn rasterizeAlphaMask(a: Allocator, data: []const u8, w: u16, h: u16) ![]u8 {
    const rgba = try rasterizeRgba(a, data, w, h, .{ 255, 255, 255, 255 }, false);
    defer a.free(rgba);
    return alphaFromRgba(a, rgba);
}
