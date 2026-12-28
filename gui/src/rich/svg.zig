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
const ScratchSlot = struct {
    buf: std.ArrayList(Color) = .empty,
    in_use: bool = false,
};
const ScratchPool = struct {
    a: Allocator,
    slots: [4]ScratchSlot = @splat(.{}),
    col_sums: std.ArrayList(V4) = .empty,
    fn deinit(p: *ScratchPool) void {
        for (&p.slots) |*s| s.buf.deinit(p.a);
        p.col_sums.deinit(p.a);
    }
    const Lease = struct {
        pixels: []Color,
        slot: ?*ScratchSlot = null,
        fn release(l: Lease, a: Allocator) void {
            if (l.slot) |s| s.in_use = false else a.free(l.pixels);
        }
    };
    fn acquire(p: *ScratchPool, count: usize, zero: bool) !Lease {
        for (&p.slots) |*s| {
            if (!s.in_use) {
                if (s.buf.items.len < count) try s.buf.resize(p.a, count);
                s.in_use = true;
                const slice = s.buf.items[0..count];
                if (zero) @memset(slice, paint.clear);
                return .{ .pixels = slice, .slot = s };
            }
        }
        const slice = try p.a.alloc(Color, count);
        if (zero) @memset(slice, paint.clear);
        return .{ .pixels = slice, .slot = null };
    }
    fn acquireColSums(p: *ScratchPool, count: usize) ![]V4 {
        if (p.col_sums.items.len < count) try p.col_sums.resize(p.a, count);
        return p.col_sums.items[0..count];
    }
};
const Renderer = struct {
    a: Allocator,
    doc: xml.Document,
    v: P,
    ink: Color,
    pool: *ScratchPool,
    dark: bool = false,
    fn bounds(r: Renderer, a: Allocator, i: usize, m: Matrix, b: *Bounds, depth: usize) anyerror!void {
        if (depth > 128) return error.SvgNesting;
        const n = r.doc.nodes.items[i];
        if (eq(n.name, "g") or eq(n.name, "svg")) {
            var j = i + 1;
            while (j < n.end) : (j = r.doc.nodes.items[j].end)
                try r.bounds(a, j, m.mul(geom.transform(r.doc.nodes.items[j].attr("transform") orelse "")), b, depth + 1);
        } else if (eq(n.name, "image")) {
            const x = value(n, "x", r.v[0]);
            const y = value(n, "y", r.v[1]);
            const w = value(n, "width", r.v[0]);
            const h = value(n, "height", r.v[1]);
            if (w > 0 and h > 0) {
                b.include(m.apply(.{ x, y }));
                b.include(m.apply(.{ x + w, y }));
                b.include(m.apply(.{ x + w, y + h }));
                b.include(m.apply(.{ x, y + h }));
            }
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
        if (eq(n.name, "image")) {
            try r.renderEmbeddedImage(n, m, s, dst, clip, depth);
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
    fn renderEmbeddedImage(r: Renderer, n: Node, m: Matrix, s: Style, dst: Surface, clip: bool, depth: usize) anyerror!void {
        if (depth >= 120) return;
        const href = std.mem.trim(u8, n.attr("href") orelse n.attr("xlink:href") orelse return, " \t\r\n");
        const ix = value(n, "x", r.v[0]);
        const iy = value(n, "y", r.v[1]);
        const iw = value(n, "width", r.v[0]);
        const ih = value(n, "height", r.v[1]);
        if (iw <= 0 or ih <= 0) return;
        var scratch = std.heap.ArenaAllocator.init(r.a);
        defer scratch.deinit();
        const a = scratch.allocator();
        const sub_svg = decodeEmbeddedSvgDataUri(a, href) orelse return;
        const sub_doc = xml.Document.parse(a, sub_svg, r.dark) catch return;
        if (sub_doc.nodes.items.len == 0) return;
        const sub_root = sub_doc.nodes.items[0];
        var sub_origin: P = .{ 0, 0 };
        var sub_size: P = .{ paint.number(sub_root.attr("width") orelse "", iw), paint.number(sub_root.attr("height") orelse "", ih) };
        if (sub_root.attr("viewBox")) |box| {
            var nums: geom.Numbers = .{ .s = box };
            inline for (0..2) |k| sub_origin[k] = nums.next() orelse return;
            inline for (0..2) |k| sub_size[k] = nums.next() orelse return;
        }
        if (sub_size[0] <= 0 or sub_size[1] <= 0) return;
        const sub_fit = @min(iw / sub_size[0], ih / sub_size[1]);
        const sub_px = ix + (iw - sub_size[0] * sub_fit) * 0.5;
        const sub_py = iy + (ih - sub_size[1] * sub_fit) * 0.5;
        const sub_local: Matrix = .{
            .a = sub_fit,
            .d = sub_fit,
            .e = sub_px - sub_origin[0] * sub_fit,
            .f = sub_py - sub_origin[1] * sub_fit,
        };
        const sub_r: Renderer = .{
            .a = r.a,
            .doc = sub_doc,
            .v = sub_size,
            .ink = s.ink,
            .pool = r.pool,
            .dark = r.dark,
        };
        try sub_r.render(0, m.mul(sub_local), .{ .ink = s.ink }, dst, clip, false, depth + 1);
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
        const lw = dst.w + 2 * padx;
        const lh = dst.h + 2 * pady;
        const layer_lease = try r.pool.acquire(lw * lh, true);
        defer layer_lease.release(r.a);
        const layer = Surface{
            .w = lw,
            .h = lh,
            .x = dst.x - @as(i32, @intCast(padx)),
            .y = dst.y - @as(i32, @intCast(pady)),
            .pixels = layer_lease.pixels,
        };
        try r.content(i, m, s, layer, clip, depth);
        if (filter_id) |id| {
            const filter_node = r.doc.nodes.items[id];
            const crop = CropRect{ .x0 = padx, .y0 = pady, .x1 = padx + dst.w, .y1 = pady + dst.h };
            try filterPrimitives(r.a, r.pool, r.doc.nodes.items[id + 1 .. filter_node.end], layer, m, crop);
            const region = try r.effectRegion(i, filter_node, m, "filterUnits");
            clipLayerToRegion(layer, region, crop);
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
        for (0..dst.h) |dy| {
            const src_row = layer.pixels[(pady + dy) * layer.w + padx ..][0..dst.w];
            const dst_row = dst.pixels[dy * dst.w ..][0..dst.w];
            for (dst_row, src_row) |*col, raw| {
                if (raw[3] == 0) continue;
                var src = if (opacity == 255) raw else paint.scale(raw, opacity);
                if (gray > 0) {
                    const y: f64 = @floatFromInt(luminance(src));
                    for (0..3) |k| src[k] = paint.byte((1 - gray) * @as(f64, @floatFromInt(src[k])) + gray * y);
                }
                composite(col, src, mode);
            }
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
const CropRect = struct { x0: usize, y0: usize, x1: usize, y1: usize };
fn clipLayerToRegion(layer: Surface, region: Region, crop: CropRect) void {
    const m = region.inverse orelse {
        for (crop.y0..crop.y1) |ly| @memset(layer.pixels[ly * layer.w + crop.x0 ..][0 .. crop.x1 - crop.x0], paint.clear);
        return;
    };
    if (m.b == 0 and m.c == 0 and m.a > 0 and m.d > 0) {
        // Axis-aligned positive-scale inverse: compute exact pixel interval once.
        const sx0: f64 = @floatFromInt(layer.x);
        const sy0: f64 = @floatFromInt(layer.y);
        const fx0 = (region.lo[0] - m.e) / m.a - sx0 - 0.5;
        const fx1 = (region.hi[0] - m.e) / m.a - sx0 - 0.5;
        const fy0 = (region.lo[1] - m.f) / m.d - sy0 - 0.5;
        const fy1 = (region.hi[1] - m.f) / m.d - sy0 - 0.5;
        var ix0: usize = crop.x0;
        if (fx0 > @as(f64, @floatFromInt(crop.x0))) {
            ix0 = @min(crop.x1, @as(usize, @intFromFloat(@ceil(fx0))));
        }
        var ix1: usize = crop.x1;
        if (fx1 < @as(f64, @floatFromInt(crop.x1))) {
            const c = @ceil(fx1);
            ix1 = if (c <= 0) 0 else @min(crop.x1, @as(usize, @intFromFloat(c)));
        }
        var iy0: usize = crop.y0;
        if (fy0 > @as(f64, @floatFromInt(crop.y0))) {
            iy0 = @min(crop.y1, @as(usize, @intFromFloat(@ceil(fy0))));
        }
        var iy1: usize = crop.y1;
        if (fy1 < @as(f64, @floatFromInt(crop.y1))) {
            const c = @ceil(fy1);
            iy1 = if (c <= 0) 0 else @min(crop.y1, @as(usize, @intFromFloat(c)));
        }
        if (ix0 >= ix1 or iy0 >= iy1) {
            for (crop.y0..crop.y1) |ly| @memset(layer.pixels[ly * layer.w + crop.x0 ..][0 .. crop.x1 - crop.x0], paint.clear);
            return;
        }
        for (crop.y0..iy0) |ly| @memset(layer.pixels[ly * layer.w + crop.x0 ..][0 .. crop.x1 - crop.x0], paint.clear);
        for (iy1..crop.y1) |ly| @memset(layer.pixels[ly * layer.w + crop.x0 ..][0 .. crop.x1 - crop.x0], paint.clear);
        for (iy0..iy1) |ly| {
            const row = layer.pixels[ly * layer.w ..];
            if (ix0 > crop.x0) @memset(row[crop.x0..ix0], paint.clear);
            if (ix1 < crop.x1) @memset(row[ix1..crop.x1], paint.clear);
            // Boundary pixels where floating-point rounding might sit on exact lo/hi.
            const py: f64 = @as(f64, @floatFromInt(layer.y + @as(i32, @intCast(ly)))) + 0.5;
            if (ly == iy0 or ly + 1 == iy1) {
                for (ix0..ix1) |lx| if (row[lx][3] != 0) {
                    const px: f64 = @as(f64, @floatFromInt(layer.x + @as(i32, @intCast(lx)))) + 0.5;
                    if (!region.contains(.{ px, py })) row[lx] = paint.clear;
                };
            } else {
                for ([2]usize{ ix0, ix1 - 1 }) |lx| if (row[lx][3] != 0) {
                    const px: f64 = @as(f64, @floatFromInt(layer.x + @as(i32, @intCast(lx)))) + 0.5;
                    if (!region.contains(.{ px, py })) row[lx] = paint.clear;
                };
            }
        }
        return;
    }
    for (crop.y0..crop.y1) |ly| {
        const py: f64 = @as(f64, @floatFromInt(layer.y + @as(i32, @intCast(ly)))) + 0.5;
        const row = layer.pixels[ly * layer.w ..];
        for (crop.x0..crop.x1) |lx| if (row[lx][3] != 0) {
            const px: f64 = @as(f64, @floatFromInt(layer.x + @as(i32, @intCast(lx)))) + 0.5;
            if (!region.contains(.{ px, py })) row[lx] = paint.clear;
        };
    }
}
const V4 = @Vector(4, u32);
const V4u64 = @Vector(4, u64);
inline fn colorToV4(c: Color) V4 {
    return .{ c[0], c[1], c[2], c[3] };
}
inline fn divColor(sum: V4, half: V4, mul: V4u64, win: u32, fast: bool) Color {
    // Evaluate the checked `<4 x i32>` add before branching so LLVM keeps the
    // overflow check in the same basic block instead of hoisting a cross-block
    // `<4 x i1>` bitcast that miscompiles on AArch64 in ReleaseSafe.
    const rounded = sum + half;
    if (fast) {
        const q = (@as(V4u64, rounded) * mul) >> @splat(32);
        return .{ @intCast(q[0]), @intCast(q[1]), @intCast(q[2]), @intCast(q[3]) };
    }
    const wv: V4 = @splat(win);
    const q = rounded / wv;
    return .{ @intCast(q[0]), @intCast(q[1]), @intCast(q[2]), @intCast(q[3]) };
}
fn activeRowBounds(pixels: []const Color, w: usize, h: usize) [2]usize {
    var y0: usize = h;
    var y1: usize = 0;
    for (0..h) |y| {
        const row = pixels[y * w ..][0..w];
        var any = false;
        for (row) |px| {
            if (px[3] != 0) {
                any = true;
                break;
            }
        }
        if (any) {
            if (y0 == h) y0 = y;
            y1 = y + 1;
        }
    }
    return .{ y0, y1 };
}
fn boxPassH(src: []const Color, dst: []Color, w: usize, radius: usize, y0: usize, y1: usize) void {
    if (y0 >= y1) return;
    if (radius == 0) {
        @memcpy(dst[y0 * w .. y1 * w], src[y0 * w .. y1 * w]);
        return;
    }
    const win: u32 = @intCast(2 * radius + 1);
    const half: V4 = @splat(win / 2);
    const fast = win <= 4088;
    const mul: V4u64 = @splat(if (fast) ((@as(u64, 1) << 32) + win - 1) / win else 0);
    for (y0..y1) |y| {
        const srow = src[y * w ..][0..w];
        const drow = dst[y * w ..][0..w];
        var sum: V4 = @splat(0);
        for (0..@min(w, radius + 1)) |i| sum += colorToV4(srow[i]);
        if (2 * radius + 1 < w) {
            const mid_end = w - radius - 1;
            for (0..radius) |i| {
                drow[i] = divColor(sum, half, mul, win, fast);
                sum += colorToV4(srow[i + radius + 1]);
            }
            for (radius..mid_end) |i| {
                drow[i] = divColor(sum, half, mul, win, fast);
                sum = sum - colorToV4(srow[i - radius]) + colorToV4(srow[i + radius + 1]);
            }
            for (mid_end..w) |i| {
                drow[i] = divColor(sum, half, mul, win, fast);
                sum -= colorToV4(srow[i - radius]);
            }
        } else {
            for (0..w) |i| {
                drow[i] = divColor(sum, half, mul, win, fast);
                if (i >= radius) sum -= colorToV4(srow[i - radius]);
                if (i + radius + 1 < w) sum += colorToV4(srow[i + radius + 1]);
            }
        }
    }
}
fn boxPassV(
    src: []const Color,
    dst: []Color,
    col_sums: []V4,
    w: usize,
    h: usize,
    radius: usize,
    src_y0: usize,
    src_y1: usize,
    x0: usize,
    x1: usize,
    out_y0_limit: usize,
    out_y1_limit: usize,
) [2]usize {
    const out_y0 = @max(out_y0_limit, src_y0 -| radius);
    const out_y1 = @min(out_y1_limit, @min(h, src_y1 + radius));
    if (src_y0 >= src_y1 or out_y0 >= out_y1 or x0 >= x1) {
        return .{ h, 0 };
    }
    const span = x1 - x0;
    if (radius == 0) {
        for (out_y0..out_y1) |y| {
            @memcpy(dst[y * w + x0 ..][0..span], src[y * w + x0 ..][0..span]);
        }
        return .{ out_y0, out_y1 };
    }
    const win: u32 = @intCast(2 * radius + 1);
    const half: V4 = @splat(win / 2);
    const fast = win <= 4088;
    const mul: V4u64 = @splat(if (fast) ((@as(u64, 1) << 32) + win - 1) / win else 0);
    const sums = col_sums[0..span];
    @memset(sums, @splat(0));
    const init_lo = @max(out_y0 -| radius, src_y0);
    const init_hi = @min(@min(h, out_y0 + radius + 1), src_y1);
    for (init_lo..init_hi) |k| {
        const srow = src[k * w + x0 ..][0..span];
        for (sums, srow) |*s, px| s.* += colorToV4(px);
    }
    for (out_y0..out_y1) |y| {
        const drow = dst[y * w + x0 ..][0..span];
        for (drow, sums) |*d, s| d.* = divColor(s, half, mul, win, fast);
        const sub_ok = y >= radius and y - radius >= src_y0 and y - radius < src_y1;
        const add_ok = y + radius + 1 < h and y + radius + 1 >= src_y0 and y + radius + 1 < src_y1;
        if (sub_ok and add_ok) {
            const sub_row = src[(y - radius) * w + x0 ..][0..span];
            const add_row = src[(y + radius + 1) * w + x0 ..][0..span];
            for (sums, sub_row, add_row) |*s, sp, ap| s.* = s.* - colorToV4(sp) + colorToV4(ap);
        } else if (sub_ok) {
            const sub_row = src[(y - radius) * w + x0 ..][0..span];
            for (sums, sub_row) |*s, sp| s.* -= colorToV4(sp);
        } else if (add_ok) {
            const add_row = src[(y + radius + 1) * w + x0 ..][0..span];
            for (sums, add_row) |*s, ap| s.* += colorToV4(ap);
        }
    }
    return .{ out_y0, out_y1 };
}
fn boxRadius(sigma: f64, pass: usize) usize {
    const ideal = @sqrt(4 * sigma * sigma + 1);
    var lower: usize = @intFromFloat(@floor(ideal));
    if (lower % 2 == 0) lower -= 1;
    const w: f64 = @floatFromInt(lower);
    const small = @round((12 * sigma * sigma - 3 * w * w - 12 * w - 9) / (-4 * w - 4));
    return lower / 2 + @intFromBool(@as(f64, @floatFromInt(pass)) >= small);
}
const FilterBuf = struct { pixels: []const Color = &.{}, zero: bool = false };
fn filterPrimitives(a: Allocator, pool: *ScratchPool, nodes: []const Node, layer: Surface, m: Matrix, crop: CropRect) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    var results: std.StringHashMapUnmanaged(FilterBuf) = .empty;
    const src_buf = FilterBuf{ .pixels = layer.pixels };
    try results.put(temp, "SourceGraphic", src_buf);
    var previous: FilterBuf = src_buf;
    var active_rows_known = false;
    var active_y0: usize = 0;
    var active_y1: usize = layer.h;
    var last_output_cropped = false;
    for (nodes, 0..) |n, node_idx| {
        const is_last = node_idx + 1 == nodes.len;
        const input_name = n.attr("in") orelse "";
        if (eq(input_name, "SourceAlpha") and !results.contains("SourceAlpha")) {
            const alpha = try temp.alloc(Color, layer.pixels.len);
            for (alpha, layer.pixels) |*c, p| c.* = .{ 0, 0, 0, p[3] };
            try results.put(temp, "SourceAlpha", .{ .pixels = alpha });
        }
        const input = results.get(input_name) orelse previous;
        const other = results.get(n.attr("in2") orelse "") orelse src_buf;
        var next_buf: FilterBuf = undefined;
        if (eq(n.name, "feGaussianBlur")) {
            if (input.zero) {
                next_buf = .{ .zero = true };
            } else {
                const tmp_lease = try pool.acquire(input.pixels.len, false);
                defer tmp_lease.release(a);
                const tmp = tmp_lease.pixels;
                // When this blur is the final primitive, write straight back into a pooled
                // scratch buffer and copy the cropped output to layer.pixels on exit;
                // intermediate blurs own their output in `temp` so later references stay valid.
                const out_lease: ?ScratchPool.Lease = if (is_last) try pool.acquire(input.pixels.len, false) else null;
                defer if (out_lease) |ol| ol.release(a);
                const out = if (out_lease) |ol| ol.pixels else try temp.alloc(Color, input.pixels.len);
                const col_sums = try pool.acquireColSums(layer.w);
                const sigma = blurSigma(n, m);
                var ry0: usize = 0;
                var ry1: usize = layer.h;
                if (active_rows_known and input.pixels.ptr == previous.pixels.ptr) {
                    ry0 = active_y0;
                    ry1 = active_y1;
                } else {
                    const bounds = activeRowBounds(input.pixels, layer.w, layer.h);
                    ry0 = bounds[0];
                    ry1 = bounds[1];
                }
                if (ry0 >= ry1) {
                    next_buf = .{ .zero = true };
                } else {
                    for (0..3) |pass| {
                        const rx = boxRadius(sigma[0], pass);
                        const ry = boxRadius(sigma[1], pass);
                        const src_slice = if (pass == 0) input.pixels else out;
                        const final_crop = is_last and pass == 2;
                        const hy0 = if (final_crop) @max(ry0, crop.y0 -| ry) else ry0;
                        const hy1 = if (final_crop) @min(ry1, @min(layer.h, crop.y1 + ry)) else ry1;
                        boxPassH(src_slice, tmp, layer.w, rx, hy0, hy1);
                        const vx0 = if (final_crop) crop.x0 else 0;
                        const vx1 = if (final_crop) crop.x1 else layer.w;
                        const vy0 = if (final_crop) crop.y0 else 0;
                        const vy1 = if (final_crop) crop.y1 else layer.h;
                        const next_rows = boxPassV(tmp, out, col_sums, layer.w, layer.h, ry, hy0, hy1, vx0, vx1, vy0, vy1);
                        ry0 = next_rows[0];
                        ry1 = next_rows[1];
                    }
                    if (is_last) {
                        // A small or fully clipped blur can produce no rows
                        // ({h, 0}). Split the crop into three ordered spans.
                        const copy_lo = std.math.clamp(ry0, crop.y0, crop.y1);
                        const copy_hi = std.math.clamp(ry1, copy_lo, crop.y1);
                        for (crop.y0..copy_lo) |y| @memset(layer.pixels[y * layer.w + crop.x0 ..][0 .. crop.x1 - crop.x0], paint.clear);
                        for (copy_lo..copy_hi) |y| {
                            @memcpy(layer.pixels[y * layer.w + crop.x0 ..][0 .. crop.x1 - crop.x0], out[y * layer.w + crop.x0 ..][0 .. crop.x1 - crop.x0]);
                        }
                        for (copy_hi..crop.y1) |y| @memset(layer.pixels[y * layer.w + crop.x0 ..][0 .. crop.x1 - crop.x0], paint.clear);
                        last_output_cropped = true;
                        next_buf = .{ .pixels = layer.pixels };
                    } else {
                        if (ry0 > 0) @memset(out[0 .. @min(ry0, layer.h) * layer.w], paint.clear);
                        if (ry1 < layer.h) @memset(out[ry1 * layer.w ..], paint.clear);
                        next_buf = .{ .pixels = out };
                    }
                    active_rows_known = true;
                    active_y0 = ry0;
                    active_y1 = ry1;
                }
            }
        } else if (eq(n.name, "feFlood")) {
            var c = paint.solid(n.prop("flood-color") orelse "black", paint.black, .{}, 0);
            c[3] = paint.mul8(c[3], paint.byte(255 * paint.measure(n.prop("flood-opacity") orelse "1", 1, 1)));
            for (0..3) |k| c[k] = paint.mul8(c[k], c[3]);
            if (c[3] == 0) {
                next_buf = .{ .zero = true };
            } else {
                const out = try temp.alloc(Color, layer.pixels.len);
                @memset(out, c);
                active_rows_known = false;
                next_buf = .{ .pixels = out };
            }
        } else if (eq(n.name, "feColorMatrix")) {
            var nums: geom.Numbers = .{ .s = n.attr("values") orelse "" };
            var mat: [20]f64 = undefined;
            for (&mat) |*v| v.* = nums.next() orelse return error.InvalidFilter;
            const out = try temp.alloc(Color, layer.pixels.len);
            if (input.zero) {
                var c = Color{ paint.byte(255 * mat[4]), paint.byte(255 * mat[9]), paint.byte(255 * mat[14]), paint.byte(255 * mat[19]) };
                for (0..3) |k| c[k] = paint.mul8(c[k], c[3]);
                @memset(out, c);
            } else {
                for (out, input.pixels) |*dst, c| {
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
            }
            active_rows_known = false;
            next_buf = .{ .pixels = out };
        } else if (eq(n.name, "feComposite") and eq(n.attr("operator") orelse "", "arithmetic")) {
            const k1 = value(n, "k1", 1);
            const k2 = value(n, "k2", 1);
            const k3 = value(n, "k3", 1);
            const k4 = value(n, "k4", 1);
            const out = try temp.alloc(Color, layer.pixels.len);
            for (out, 0..) |*dst, j| {
                const c = if (input.zero) paint.clear else input.pixels[j];
                const b = if (other.zero) paint.clear else other.pixels[j];
                for (0..4) |k| {
                    const x: f64 = @floatFromInt(c[k]);
                    const y: f64 = @floatFromInt(b[k]);
                    dst[k] = paint.byte(k1 * x * y / 255 + k2 * x + k3 * y + k4 * 255);
                }
                for (0..3) |k| dst[k] = @min(dst[k], dst[3]);
            }
            active_rows_known = false;
            next_buf = .{ .pixels = out };
        } else if (eq(n.name, "feBlend")) {
            const mode = std.meta.stringToEnum(BlendMode, n.attr("mode") orelse "") orelse .normal;
            if (other.zero) {
                next_buf = input;
            } else if (input.zero) {
                next_buf = other;
            } else {
                const out = try temp.alloc(Color, layer.pixels.len);
                for (out, input.pixels, other.pixels) |*dst, c, b| {
                    dst.* = b;
                    composite(dst, c, mode);
                }
                active_rows_known = false;
                next_buf = .{ .pixels = out };
            }
        } else if (eq(n.name, "feOffset")) {
            if (input.zero) {
                next_buf = .{ .zero = true };
            } else {
                const out = try temp.alloc(Color, layer.pixels.len);
                @memset(out, paint.clear);
                const offset = m.apply(.{ value(n, "dx", 1), value(n, "dy", 1) }) - P{ m.e, m.f };
                const dx: isize = @intFromFloat(std.math.clamp(@round(offset[0]), -1e8, 1e8));
                const dy: isize = @intFromFloat(std.math.clamp(@round(offset[1]), -1e8, 1e8));
                for (out, 0..) |*c, i| {
                    const x = @as(isize, @intCast(i % layer.w)) - dx;
                    const y = @as(isize, @intCast(i / layer.w)) - dy;
                    if (x >= 0 and y >= 0 and x < layer.w and y < layer.h) c.* = input.pixels[@as(usize, @intCast(y)) * layer.w + @as(usize, @intCast(x))];
                }
                active_rows_known = false;
                next_buf = .{ .pixels = out };
            }
        } else continue;
        if (n.attr("result")) |key| try results.put(temp, key, next_buf);
        previous = next_buf;
    }
    if (previous.zero) {
        for (crop.y0..crop.y1) |y| @memset(layer.pixels[y * layer.w + crop.x0 ..][0 .. crop.x1 - crop.x0], paint.clear);
    } else if (previous.pixels.ptr != layer.pixels.ptr) {
        if (last_output_cropped) {
            for (crop.y0..crop.y1) |y| {
                @memcpy(layer.pixels[y * layer.w + crop.x0 ..][0 .. crop.x1 - crop.x0], previous.pixels[y * layer.w + crop.x0 ..][0 .. crop.x1 - crop.x0]);
            }
        } else {
            @memcpy(layer.pixels, previous.pixels);
        }
    }
}
fn blurSigma(n: Node, m: Matrix) P {
    var nums: geom.Numbers = .{ .s = n.attr("stdDeviation") orelse "" };
    const sx = nums.next() orelse 0;
    const sy = nums.next() orelse sx;
    return @min(@as(P, @splat(128)), P{ geom.length(.{ m.a * sx, m.c * sy }), geom.length(.{ m.b * sx, m.d * sy }) });
}
/// Caller owns the row-major, tightly packed premultiplied RGBA result.
pub fn rasterizeRgba(a: Allocator, data: []const u8, w: u16, h: u16, ink_rgba: Color, dark: bool) ![]u8 {
    return rasterizeRgbaBanded(a, data, w, h, ink_rgba, dark, h);
}

/// Limit supersampled scratch to a strip of output rows. Use on filter-free
/// icons: filters such as offsets can depend on pixels outside the strip.
pub fn rasterizeRgbaBanded(a: Allocator, data: []const u8, w: u16, h: u16, ink_rgba: Color, dark: bool, rows: u16) ![]u8 {
    if (w == 0 or h == 0 or rows == 0) return error.InvalidSize;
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
    var pool = ScratchPool{ .a = a };
    defer pool.deinit();
    const renderer: Renderer = .{ .a = a, .doc = doc, .v = size, .ink = ink_rgba, .pool = &pool, .dark = dark };
    const out = try a.alloc(u8, @as(usize, w) * h * 4);
    errdefer a.free(out);
    const left: usize = @intFromFloat(@max(0, @ceil(pad[0] - 0.5)));
    const top: usize = @intFromFloat(@max(0, @ceil(pad[1] - 0.5)));
    const right: usize = @intFromFloat(@ceil(grid[0] - pad[0] - 0.5));
    const bottom: usize = @intFromFloat(@ceil(grid[1] - pad[1] - 0.5));
    var first: usize = 0;
    while (first < h) : (first += rows) {
        const end = @min(first + rows, h);
        // Keep paths, gradients and clips in the original sample coordinates.
        const surface = try Surface.init(a, sw, (end - first) * aa, 0, @intCast(first * aa));
        defer a.free(surface.pixels);
        try renderer.render(0, m, .{ .ink = ink_rgba }, surface, false, false, 0);
        for (first..end) |y| for (0..w) |x| {
            var sum = [4]u16{ 0, 0, 0, 0 };
            for (0..aa) |dy| {
                const row = y * aa + dy;
                if (row < top or row >= bottom) continue;
                const offset = (row - first * aa) * sw;
                for (0..aa) |dx| {
                    const col = x * aa + dx;
                    if (col < left or col >= right) continue;
                    for (surface.pixels[offset + col], 0..) |v, k| sum[k] += v;
                }
            }
            for (0..4) |k| out[(y * w + x) * 4 + k] = @intCast((sum[k] + aa * aa / 2) / (aa * aa));
        };
    }
    return out;
}

test "banded supersampling preserves a clipped gradient across partial strips and viewBox padding" {
    const a = std.testing.allocator;
    const data =
        \\<svg viewBox="-1 -1 12 12"><defs>
        \\<linearGradient id="g" x1="0" y1="0" x2="1" y2="1"><stop stop-color="#376"/><stop offset="1" stop-color="#fa0"/></linearGradient>
        \\<clipPath id="c"><circle cx="5" cy="5" r="5"/></clipPath></defs>
        \\<g clip-path="url(#c)"><rect width="10" height="10" fill="url(#g)"/><path d="M0 1L10 9" stroke="#fff"/></g></svg>
    ;
    const ink = Color{ 0, 0, 0, 255 };
    const whole = try rasterizeRgba(a, data, 49, 61, ink, false);
    defer a.free(whole);
    const strips = try rasterizeRgbaBanded(a, data, 49, 61, ink, false, 8);
    defer a.free(strips);
    try std.testing.expect(whole[(30 * 49 + 24) * 4 + 3] > 0);
    try std.testing.expectEqualSlices(u8, whole, strips);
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

fn decodeEmbeddedSvgDataUri(a: Allocator, href: []const u8) ?[]const u8 {
    if (!std.ascii.startsWithIgnoreCase(href, "data:image/svg+xml")) return null;
    const comma = std.mem.indexOfScalar(u8, href, ',') orelse return null;
    const meta = href[0..comma];
    const payload = href[comma + 1 ..];
    if (payload.len == 0 or payload.len > 256 * 1024) return null;
    if (std.ascii.findIgnoreCase(meta, ";base64") != null) {
        var clean: std.ArrayList(u8) = .empty;
        for (payload) |ch| {
            if (!std.ascii.isWhitespace(ch)) clean.append(a, ch) catch return null;
        }
        const dec_len = std.base64.standard.Decoder.calcSizeForSlice(clean.items) catch return null;
        const out = a.alloc(u8, dec_len) catch return null;
        std.base64.standard.Decoder.decode(out, clean.items) catch return null;
        return out;
    }
    // Percent-decoded / raw UTF-8 SVG payload.
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < payload.len) {
        if (payload[i] == '%' and i + 2 < payload.len) {
            if (std.fmt.parseInt(u8, payload[i + 1 .. i + 3], 16)) |byte| {
                out.append(a, byte) catch return null;
                i += 3;
                continue;
            } else |_| {}
        }
        out.append(a, payload[i]) catch return null;
        i += 1;
    }
    return out.items;
}

pub const TextAnchor = enum { start, middle, end };

pub const TextRun = struct {
    text: []u8,
    font_family: []u8 = &.{},
    x: f32,
    y: f32,
    px: f32,
    text_length: f32 = 0,
    blur_sigma: f32 = 0,
    bold: bool = false,
    anchor: TextAnchor = .start,
    color: Color = .{ 0, 0, 0, 255 },
};

/// Apply a separable 1D Gaussian blur in-place to a tightly packed premultiplied RGBA buffer.
/// Used to composite `<text filter="url(#blur)">` soft shadows (e.g. shields.io badges).
pub fn blurPremulRgba(a: Allocator, pixels: []u8, w: u32, h: u32, sigma: f32) void {
    if (w == 0 or h == 0 or !std.math.isFinite(sigma) or sigma <= 0.1) return;
    const clamped = @min(sigma, 24.0);
    const radius: usize = @intFromFloat(@max(@as(f32, 1.0), @ceil(clamped * 2.5)));
    if (radius == 0 or radius > 64) return;
    var weights: [129]f32 = undefined;
    const klen = radius * 2 + 1;
    var wsum: f32 = 0;
    const inv2s2 = 1.0 / (2.0 * clamped * clamped);
    for (0..klen) |k| {
        const d: f32 = @as(f32, @floatFromInt(k)) - @as(f32, @floatFromInt(radius));
        const wt = @exp(-(d * d) * inv2s2);
        weights[k] = wt;
        wsum += wt;
    }
    if (wsum <= 0) return;
    for (0..klen) |k| weights[k] /= wsum;

    const total = @as(usize, w) * h * 4;
    if (pixels.len < total) return;
    const tmp = a.alloc(u8, total) catch return;
    defer a.free(tmp);

    const wu: usize = w;
    const hu: usize = h;
    const irad: isize = @intCast(radius);
    const iw: isize = @intCast(wu);
    const ih: isize = @intCast(hu);

    // Horizontal pass: pixels -> tmp (zero-padded outside image edges so badge edges never bleed).
    for (0..hu) |y| {
        const row = y * wu;
        for (0..wu) |x| {
            var acc = [4]f32{ 0, 0, 0, 0 };
            const ix: isize = @intCast(x);
            for (0..klen) |k| {
                const sx = ix + @as(isize, @intCast(k)) - irad;
                if (sx < 0 or sx >= iw) continue;
                const off = (row + @as(usize, @intCast(sx))) * 4;
                const wt = weights[k];
                inline for (0..4) |c| acc[c] += @as(f32, @floatFromInt(pixels[off + c])) * wt;
            }
            const dst_off = (row + x) * 4;
            inline for (0..4) |c| tmp[dst_off + c] = @intFromFloat(std.math.clamp(@round(acc[c]), 0, 255));
        }
    }

    // Vertical pass: tmp -> pixels.
    for (0..hu) |y| {
        const iy: isize = @intCast(y);
        for (0..wu) |x| {
            var acc = [4]f32{ 0, 0, 0, 0 };
            for (0..klen) |k| {
                const sy = iy + @as(isize, @intCast(k)) - irad;
                if (sy < 0 or sy >= ih) continue;
                const off = (@as(usize, @intCast(sy)) * wu + x) * 4;
                const wt = weights[k];
                inline for (0..4) |c| acc[c] += @as(f32, @floatFromInt(tmp[off + c])) * wt;
            }
            const dst_off = (y * wu + x) * 4;
            inline for (0..4) |c| pixels[dst_off + c] = @intFromFloat(std.math.clamp(@round(acc[c]), 0, 255));
        }
    }
}

pub fn freeTextRuns(a: Allocator, runs: []const TextRun) void {
    for (runs) |r| {
        a.free(r.text);
        if (r.font_family.len > 0) a.free(r.font_family);
    }
    if (runs.len > 0) a.free(runs);
}

fn findXmlAttr(tag: []const u8, name: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i + name.len + 2 <= tag.len) : (i += 1) {
        if (i > 0 and !std.ascii.isWhitespace(tag[i - 1])) continue;
        if (!std.ascii.eqlIgnoreCase(tag[i..][0..name.len], name)) continue;
        var j = i + name.len;
        while (j < tag.len and std.ascii.isWhitespace(tag[j])) : (j += 1) {}
        if (j >= tag.len or tag[j] != '=') continue;
        j += 1;
        while (j < tag.len and std.ascii.isWhitespace(tag[j])) : (j += 1) {}
        if (j >= tag.len) return null;
        const q = tag[j];
        if (q == '"' or q == '\'') {
            j += 1;
            const end = std.mem.indexOfScalarPos(u8, tag, j, q) orelse return null;
            return tag[j..end];
        }
    }
    return null;
}

fn unescapeXmlText(a: Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '<') {
            // Skip nested <tspan ...> / </tspan> tags while keeping their text.
            if (std.mem.indexOfScalarPos(u8, raw, i + 1, '>')) |gt| {
                i = gt + 1;
                continue;
            }
        }
        if (raw[i] == '&') {
            if (std.mem.indexOfScalarPos(u8, raw, i + 1, ';')) |semi| {
                const ent = raw[i + 1 .. semi];
                if (std.mem.eql(u8, ent, "amp")) {
                    try out.append(a, '&');
                    i = semi + 1;
                    continue;
                } else if (std.mem.eql(u8, ent, "lt")) {
                    try out.append(a, '<');
                    i = semi + 1;
                    continue;
                } else if (std.mem.eql(u8, ent, "gt")) {
                    try out.append(a, '>');
                    i = semi + 1;
                    continue;
                } else if (std.mem.eql(u8, ent, "quot")) {
                    try out.append(a, '"');
                    i = semi + 1;
                    continue;
                } else if (std.mem.eql(u8, ent, "apos")) {
                    try out.append(a, '\'');
                    i = semi + 1;
                    continue;
                } else if (ent.len >= 2 and ent[0] == '#') {
                    const cp_opt = if (ent[1] == 'x' or ent[1] == 'X')
                        std.fmt.parseInt(u21, ent[2..], 16) catch null
                    else
                        std.fmt.parseInt(u21, ent[1..], 10) catch null;
                    if (cp_opt) |cp| {
                        var ubuf: [4]u8 = undefined;
                        if (std.unicode.utf8Encode(cp, &ubuf)) |n| {
                            try out.appendSlice(a, ubuf[0..n]);
                            i = semi + 1;
                            continue;
                        } else |_| {}
                    }
                }
            }
        }
        try out.append(a, raw[i]);
        i += 1;
    }
    const trimmed = std.mem.trim(u8, out.items, " \t\r\n");
    if (trimmed.len == out.items.len) return out.toOwnedSlice(a);
    const copy = try a.dupe(u8, trimmed);
    out.deinit(a);
    return copy;
}

fn parseBoldWeight(raw: []const u8) bool {
    const t = std.mem.trim(u8, raw, " \t");
    if (std.ascii.eqlIgnoreCase(t, "bold") or std.ascii.eqlIgnoreCase(t, "bolder")) return true;
    const n = std.fmt.parseInt(u32, t, 10) catch return false;
    return n >= 600;
}

/// Extract `<text>` elements from `data` (including nested `data:image/svg+xml` `<image>`
/// payloads) mapped into destination `(w, h)` pixel coordinates matching `rasterizeRgba`.
/// Enables crisp text rendering in brand lockups and shields.io SVG badges across all platforms.
pub fn extractTextRuns(a: Allocator, data: []const u8, w: u16, h: u16, ink_rgba: Color, dark: bool) ![]TextRun {
    if (w == 0 or h == 0) return &.{};
    if (std.ascii.findIgnoreCase(data, "<text") == null and std.ascii.findIgnoreCase(data, "<image") == null) return &.{};
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const doc = try xml.Document.parse(ar, data, dark);
    if (doc.nodes.items.len == 0) return &.{};
    const root = doc.nodes.items[0];
    var origin: P = .{ 0, 0 };
    var size: P = .{ paint.number(root.attr("width") orelse "", 24), paint.number(root.attr("height") orelse "", 24) };
    if (root.attr("viewBox")) |box| {
        var nums: geom.Numbers = .{ .s = box };
        inline for (0..2) |i| origin[i] = nums.next() orelse return &.{};
        inline for (0..2) |i| size[i] = nums.next() orelse return &.{};
    }
    if (size[0] <= 0 or size[1] <= 0) return &.{};
    const grid = P{ @floatFromInt(w), @floatFromInt(h) };
    const fit = @min(grid[0] / size[0], grid[1] / size[1]);
    const pad = geom.times(grid - geom.times(size, fit), 0.5);
    const root_m: Matrix = .{ .a = fit, .d = fit, .e = pad[0] - origin[0] * fit, .f = pad[1] - origin[1] * fit };

    var runs: std.ArrayList(TextRun) = .empty;
    errdefer {
        for (runs.items) |r| {
            a.free(r.text);
            if (r.font_family.len > 0) a.free(r.font_family);
        }
        runs.deinit(a);
    }
    try extractTextRunsInto(a, ar, data, doc, root_m, size, ink_rgba, dark, &runs, 0);
    return runs.toOwnedSlice(a);
}

fn extractTextRunsInto(
    a: Allocator,
    ar: Allocator,
    data: []const u8,
    doc: xml.Document,
    root_m: Matrix,
    view_size: P,
    ink_rgba: Color,
    dark: bool,
    runs: *std.ArrayList(TextRun),
    embed_depth: usize,
) anyerror!void {
    if (embed_depth > 12) return;
    const TextState = struct {
        m: Matrix,
        fill: []const u8 = "black",
        font_family: []const u8 = "",
        opacity: f64 = 1,
        font_size: f64 = 16,
        bold: bool = false,
        anchor: TextAnchor = .start,
        filter_id: ?usize = null,
        unsupported_filter: bool = false,
    };
    var stack: [32]TextState = undefined;
    var depth: usize = 1;
    stack[0] = .{ .m = root_m };
    if (doc.nodes.items.len > 0) {
        const root = doc.nodes.items[0];
        if (root.prop("fill")) |f| stack[0].fill = f;
        if (root.prop("font-family")) |ff| stack[0].font_family = ff;
        if (root.prop("font-size")) |fs| stack[0].font_size = paint.number(fs, stack[0].font_size);
        if (root.prop("font-weight")) |fw| stack[0].bold = parseBoldWeight(fw);
        if (root.prop("text-anchor")) |ta| {
            if (std.ascii.eqlIgnoreCase(ta, "middle")) stack[0].anchor = .middle else if (std.ascii.eqlIgnoreCase(ta, "end")) stack[0].anchor = .end else stack[0].anchor = .start;
        }
    }

    var i: usize = 0;
    while (i < data.len) {
        const lt = std.mem.indexOfScalarPos(u8, data, i, '<') orelse break;
        if (std.mem.startsWith(u8, data[lt..], "<!--")) {
            i = (std.mem.indexOfPos(u8, data, lt + 4, "-->") orelse break) + 3;
            continue;
        }
        const gt = std.mem.indexOfScalarPos(u8, data, lt + 1, '>') orelse break;
        const raw_tag = data[lt + 1 .. gt];
        const t = std.mem.trim(u8, raw_tag, " \t\r\n");
        if (t.len == 0 or t[0] == '?' or t[0] == '!') {
            i = gt + 1;
            continue;
        }
        const closing = t[0] == '/';
        const self_closing = t[t.len - 1] == '/';
        const ns: usize = if (closing) 1 else 0;
        var ne = ns;
        while (ne < t.len and (std.ascii.isAlphanumeric(t[ne]) or t[ne] == '-' or t[ne] == ':')) : (ne += 1) {}
        const tag = t[ns..ne];

        if (closing) {
            if (std.ascii.eqlIgnoreCase(tag, "g") or std.ascii.eqlIgnoreCase(tag, "svg")) {
                if (depth > 1) depth -= 1;
            }
            i = gt + 1;
            continue;
        }

        const is_g = std.ascii.eqlIgnoreCase(tag, "g");
        const is_text = std.ascii.eqlIgnoreCase(tag, "text");
        const is_image = std.ascii.eqlIgnoreCase(tag, "image");
        if (!is_g and !is_text and !is_image) {
            i = gt + 1;
            continue;
        }

        var st = stack[depth - 1];
        if (findXmlAttr(raw_tag, "transform")) |tr| st.m = st.m.mul(geom.transform(tr));
        if (findXmlAttr(raw_tag, "fill")) |f| st.fill = f;
        if (findXmlAttr(raw_tag, "font-family")) |ff| st.font_family = ff;
        if (findXmlAttr(raw_tag, "opacity")) |op| st.opacity *= std.math.clamp(paint.measure(op, 1, 1), 0, 1);
        if (findXmlAttr(raw_tag, "fill-opacity")) |op| st.opacity *= std.math.clamp(paint.measure(op, 1, 1), 0, 1);
        if (findXmlAttr(raw_tag, "font-size")) |fs| st.font_size = paint.number(fs, st.font_size);
        if (findXmlAttr(raw_tag, "font-weight")) |fw| st.bold = parseBoldWeight(fw);
        if (findXmlAttr(raw_tag, "text-anchor")) |ta| {
            if (std.ascii.eqlIgnoreCase(ta, "middle")) st.anchor = .middle else if (std.ascii.eqlIgnoreCase(ta, "end")) st.anchor = .end else st.anchor = .start;
        }
        if (findXmlAttr(raw_tag, "filter")) |flt| {
            const tf = std.mem.trim(u8, flt, " \t\r\n");
            if (tf.len == 0 or std.ascii.eqlIgnoreCase(tf, "none")) {
                st.filter_id = null;
                st.unsupported_filter = false;
            } else if (doc.ref(tf)) |fid| {
                const fnode = doc.nodes.items[fid];
                var has_blur = false;
                for (doc.nodes.items[fid + 1 .. fnode.end]) |child| {
                    if (eq(child.name, "feGaussianBlur")) {
                        has_blur = true;
                        break;
                    }
                }
                if (has_blur) {
                    st.filter_id = fid;
                    st.unsupported_filter = false;
                } else {
                    st.filter_id = null;
                    st.unsupported_filter = true;
                }
            } else {
                st.filter_id = null;
                st.unsupported_filter = true;
            }
        }

        if (is_g) {
            if (!self_closing and depth < stack.len) {
                stack[depth] = st;
                depth += 1;
            }
            i = gt + 1;
            continue;
        }

        if (is_image) {
            i = gt + 1;
            if (st.opacity <= 0.01 or st.unsupported_filter or st.filter_id != null) continue;
            const href = std.mem.trim(u8, findXmlAttr(raw_tag, "href") orelse findXmlAttr(raw_tag, "xlink:href") orelse continue, " \t\r\n");
            const sub_svg = decodeEmbeddedSvgDataUri(ar, href) orelse continue;
            if (std.ascii.findIgnoreCase(sub_svg, "<text") == null and std.ascii.findIgnoreCase(sub_svg, "<image") == null) continue;
            const ix = if (findXmlAttr(raw_tag, "x")) |xv| paint.measure(xv, view_size[0], 0) else 0;
            const iy = if (findXmlAttr(raw_tag, "y")) |yv| paint.measure(yv, view_size[1], 0) else 0;
            const iw = if (findXmlAttr(raw_tag, "width")) |wv| paint.measure(wv, view_size[0], 0) else 0;
            const ih = if (findXmlAttr(raw_tag, "height")) |hv| paint.measure(hv, view_size[1], 0) else 0;
            if (iw <= 0 or ih <= 0) continue;
            const sub_doc = xml.Document.parse(ar, sub_svg, dark) catch continue;
            if (sub_doc.nodes.items.len == 0) continue;
            const sub_root = sub_doc.nodes.items[0];
            var sub_origin: P = .{ 0, 0 };
            var sub_size: P = .{ paint.number(sub_root.attr("width") orelse "", iw), paint.number(sub_root.attr("height") orelse "", ih) };
            if (sub_root.attr("viewBox")) |box| {
                var nums: geom.Numbers = .{ .s = box };
                var parsed_box: [4]f64 = undefined;
                var ok = true;
                for (0..4) |k| {
                    if (nums.next()) |v| parsed_box[k] = v else {
                        ok = false;
                        break;
                    }
                }
                if (ok) {
                    sub_origin = .{ parsed_box[0], parsed_box[1] };
                    sub_size = .{ parsed_box[2], parsed_box[3] };
                }
            }
            if (sub_size[0] <= 0 or sub_size[1] <= 0) continue;
            const sub_fit = @min(iw / sub_size[0], ih / sub_size[1]);
            const sub_px = ix + (iw - sub_size[0] * sub_fit) * 0.5;
            const sub_py = iy + (ih - sub_size[1] * sub_fit) * 0.5;
            const sub_local: Matrix = .{
                .a = sub_fit,
                .d = sub_fit,
                .e = sub_px - sub_origin[0] * sub_fit,
                .f = sub_py - sub_origin[1] * sub_fit,
            };
            try extractTextRunsInto(a, ar, sub_svg, sub_doc, st.m.mul(sub_local), sub_size, ink_rgba, dark, runs, embed_depth + 1);
            continue;
        }

        // <text ...>...</text>
        if (self_closing) {
            i = gt + 1;
            continue;
        }
        const close_rel = std.ascii.findIgnoreCase(data[gt + 1 ..], "</text>") orelse {
            i = gt + 1;
            continue;
        };
        const inner = data[gt + 1 .. gt + 1 + close_rel];
        i = gt + 1 + close_rel + 7;

        if (st.opacity <= 0.01 or std.ascii.eqlIgnoreCase(st.fill, "none") or st.unsupported_filter) continue;
        // Resolve Gaussian blur sigma if this run references a `<filter>` with `<feGaussianBlur>`.
        var blur_sigma: f32 = 0;
        if (st.filter_id) |fid| {
            const fnode = doc.nodes.items[fid];
            for (doc.nodes.items[fid + 1 .. fnode.end]) |child| {
                if (eq(child.name, "feGaussianBlur")) {
                    const s = blurSigma(child, st.m);
                    if (std.math.isFinite(s[0]) and std.math.isFinite(s[1])) {
                        blur_sigma = @floatCast(@min(@as(f64, 24.0), @max(s[0], s[1])));
                    }
                    break;
                }
            }
        }
        const ux = if (findXmlAttr(raw_tag, "x")) |xv| paint.number(xv, 0) else 0;
        const uy = if (findXmlAttr(raw_tag, "y")) |yv| paint.number(yv, 0) else 0;
        const pos = st.m.apply(.{ ux, uy });
        const scale_x = @sqrt(st.m.a * st.m.a + st.m.b * st.m.b);
        const scale_y = @sqrt(st.m.c * st.m.c + st.m.d * st.m.d);
        const px: f32 = @floatCast(st.font_size * scale_y);
        if (!std.math.isFinite(px) or px < 3.0) continue;
        const text_length: f32 = if (findXmlAttr(raw_tag, "textLength")) |tlv| blk: {
            const raw_tl = paint.number(tlv, 0);
            break :blk if (raw_tl > 0) @floatCast(raw_tl * scale_x) else 0;
        } else 0;

        const decoded = try unescapeXmlText(a, inner);
        if (decoded.len == 0) {
            a.free(decoded);
            continue;
        }
        var col = paint.solid(st.fill, ink_rgba, doc, 0);
        // `paint.solid` returns straight RGBA; apply opacity and premultiply.
        col[3] = paint.mul8(col[3], paint.byte(255.0 * st.opacity));
        for (0..3) |k| col[k] = paint.mul8(col[k], col[3]);
        if (col[3] == 0) {
            a.free(decoded);
            continue;
        }
        const fam_copy: []u8 = if (st.font_family.len > 0) try a.dupe(u8, st.font_family) else &.{};
        errdefer if (fam_copy.len > 0) a.free(fam_copy);
        try runs.append(a, .{
            .text = decoded,
            .font_family = fam_copy,
            .x = @floatCast(pos[0]),
            .y = @floatCast(pos[1]),
            .px = px,
            .text_length = text_length,
            .blur_sigma = blur_sigma,
            .bold = st.bold,
            .anchor = st.anchor,
            .color = col,
        });
    }
}

test "a Gaussian blur fully outside the crop clears the output in both directions" {
    const a = std.testing.allocator;
    // The padding includes the rectangle, but the three box passes do not
    // reach the viewport. There are no output rows in the last pass.
    inline for (.{ "-1.5", "5.25" }) |y| {
        const source =
            \\<svg viewBox="0 0 4 4"><defs><filter id="b" filterUnits="userSpaceOnUse" x="-2" y="-2" width="8" height="8">
            \\<feGaussianBlur stdDeviation="0.5"/></filter></defs>
        ++ "<rect width=\"4\" height=\"0.25\" y=\"" ++ y ++ "\" filter=\"url(#b)\"/></svg>";
        const pixels = try rasterizeRgba(a, source, 4, 4, paint.black, false);
        defer a.free(pixels);
        try std.testing.expect(std.mem.allEqual(u8, pixels, 0));
    }
}

test "a Gaussian blur rounds box sums safely for fast and fallback window sizes" {
    const a = std.testing.allocator;
    // Exercises `boxPassH`/`boxPassV` with radius 1 (`win = 3`) on a 1x1 target
    // where `sum` starts at zero and `half` is `{1, 1, 1, 1}`.
    const source =
        \\<svg viewBox="0 0 24 24"><defs><filter id="b" filterUnits="userSpaceOnUse" x="-4" y="-4" width="32" height="32">
        \\<feFlood flood-opacity="0" result="bg"/><feBlend in="SourceGraphic" in2="bg" result="shape"/>
        \\<feGaussianBlur stdDeviation="5.4"/></filter></defs>
        \\<g filter="url(#b)"><rect x="8" y="8" width="8" height="8" fill="#4285F4"/></g></svg>
    ;
    const pixels = try rasterizeRgba(a, source, 1, 1, paint.black, false);
    defer a.free(pixels);
    try std.testing.expectEqual(@as(usize, 4), pixels.len);
    try std.testing.expect(pixels[3] > 0);

    // Cover `divColor` directly across both `fast` and fallback paths with
    // runtime-selected windows so ReleaseSafe builds exercise the branch.
    const Case = struct { win: u32, sum: V4, expected: Color };
    var cases = [_]Case{
        .{ .win = 3, .sum = @splat(0), .expected = .{ 0, 0, 0, 0 } },
        .{ .win = 3, .sum = @splat(3 * 255), .expected = .{ 255, 255, 255, 255 } },
        .{ .win = 4089, .sum = @splat(0), .expected = .{ 0, 0, 0, 0 } },
        .{ .win = 4089, .sum = @splat(4089 * 255), .expected = .{ 255, 255, 255, 255 } },
    };
    const vcases: *volatile [cases.len]Case = &cases;
    for (0..cases.len) |idx| {
        const c = vcases.*[idx];
        const half: V4 = @splat(c.win / 2);
        const fast = c.win <= 4088;
        const mul: V4u64 = @splat(if (fast) ((@as(u64, 1) << 32) + c.win - 1) / c.win else 0);
        try std.testing.expectEqual(c.expected, divColor(c.sum, half, mul, c.win, fast));
    }
}

test "extractTextRuns parses lockup and shields.io SVG text with transform, anchor and premultiplied opacity" {
    const a = std.testing.allocator;
    const lockup =
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 260 56" width="260" height="56">
        \\  <text x="118" y="38" font-size="30" font-weight="700" fill="#242A35">Kephal</text>
        \\</svg>
    ;
    const runs1 = try extractTextRuns(a, lockup, 520, 112, .{ 255, 255, 255, 255 }, false);
    defer freeTextRuns(a, runs1);
    try std.testing.expectEqual(@as(usize, 1), runs1.len);
    try std.testing.expectEqualStrings("Kephal", runs1[0].text);
    try std.testing.expectApproxEqAbs(@as(f32, 236), runs1[0].x, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 76), runs1[0].y, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 60), runs1[0].px, 0.5);
    try std.testing.expect(runs1[0].bold);
    try std.testing.expectEqual(TextAnchor.start, runs1[0].anchor);
    try std.testing.expectEqual([4]u8{ 0x24, 0x2A, 0x35, 255 }, runs1[0].color);

    const badge =
        \\<svg xmlns="http://www.w3.org/2000/svg" width="84" height="20">
        \\  <g fill="#fff" text-anchor="middle" font-size="110">
        \\    <text x="265" y="150" fill="#010101" fill-opacity=".3" transform="scale(.1)">License</text>
        \\    <text x="265" y="140" transform="scale(.1)" fill="#fff">License</text>
        \\  </g>
        \\</svg>
    ;
    const runs2 = try extractTextRuns(a, badge, 168, 40, .{ 0, 0, 0, 255 }, true);
    defer freeTextRuns(a, runs2);
    try std.testing.expectEqual(@as(usize, 2), runs2.len);
    try std.testing.expectEqualStrings("License", runs2[0].text);
    try std.testing.expectEqual(TextAnchor.middle, runs2[0].anchor);
    try std.testing.expectApproxEqAbs(@as(f32, 53), runs2[0].x, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 30), runs2[0].y, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 22), runs2[0].px, 0.5);
    try std.testing.expect(runs2[0].color[3] >= 70 and runs2[0].color[3] <= 80);
    try std.testing.expectEqual([4]u8{ 255, 255, 255, 255 }, runs2[1].color);

    // Real shields.io Zig badge with embedded base64 SVG logo, filtered blur shadow, and textLength.
    const zig_badge =
        \\<svg xmlns="http://www.w3.org/2000/svg" width="89" height="20">
        \\  <filter id="blur"><feGaussianBlur stdDeviation="16"/></filter>
        \\  <g><rect width="44" height="20" fill="#555"/><rect x="44" width="45" height="20" fill="#f7a41d"/></g>
        \\  <g fill="#fff" text-anchor="middle" font-size="110">
        \\    <image x="5" y="3" width="14" height="14" href="data:image/svg+xml;base64,PHN2ZyBmaWxsPSJ3aGl0ZSIgdmlld0JveD0iMCAwIDI0IDI0IiB4bWxucz0iaHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmciPjxwYXRoIGQ9Im0yMy41MyAxLjAyLTcuNjg2IDMuNDVoLTcuMDZsLTIuOTggMy40NTJoNy4xNzNMLjQ3IDIyLjk4bDcuNjgxLTMuNjA3aDcuMDY1di0uMDAybDIuOTc4LTMuNDUtNy4xNDgtLjAwMSAxMi40ODItMTQuOXpNMCA0LjQ3djE0LjkwMWgxLjg4M2wyLjk4LTMuNDVIMy40NTF2LThoLjk0MmwyLjgyNC0zLjQ1SDB6bTIyLjExNyAwLTIuOTggMy42MDhoMS40MTJ2Ny44NDRoLS45NDJsLTIuOTggMy40NUgyNFY0LjQ3aC0xLjg4M3oiLz48L3N2Zz4="/>
        \\    <g transform="scale(.1)">
        \\      <g aria-hidden="true" fill="#010101">
        \\        <text x="315" y="150" fill-opacity=".8" filter="url(#blur)" textLength="170">Zig</text>
        \\        <text x="315" y="150" fill-opacity=".3" textLength="170">Zig</text>
        \\      </g>
        \\      <text x="315" y="140" textLength="170">Zig</text>
        \\    </g>
        \\  </g>
        \\</svg>
    ;
    // Rasterize at 3x (267x60) and confirm bright white Zig logo pixels are rendered inside [x:15..57, y:9..51].
    const rgba = try rasterizeRgba(a, zig_badge, 267, 60, .{ 255, 255, 255, 255 }, false);
    defer a.free(rgba);
    var logo_white_px: usize = 0;
    for (9..51) |py| {
        for (15..57) |px| {
            const off = (py * 267 + px) * 4;
            if (rgba[off] > 200 and rgba[off + 1] > 200 and rgba[off + 2] > 200) logo_white_px += 1;
        }
    }
    try std.testing.expect(logo_white_px > 200);

    // Blurred halo shadow (sigma = 16 * 0.1 * 3 = 4.8px), crisp 30% drop shadow, and white label.
    const runs3 = try extractTextRuns(a, zig_badge, 267, 60, .{ 255, 255, 255, 255 }, false);
    defer freeTextRuns(a, runs3);
    try std.testing.expectEqual(@as(usize, 3), runs3.len);
    try std.testing.expectEqualStrings("Zig", runs3[0].text);
    try std.testing.expectApproxEqAbs(@as(f32, 4.8), runs3[0].blur_sigma, 0.1);
    try std.testing.expectEqual(@as(f32, 0), runs3[1].blur_sigma);
    try std.testing.expectApproxEqAbs(@as(f32, 51), runs3[1].text_length, 0.5);
    try std.testing.expectEqual([4]u8{ 255, 255, 255, 255 }, runs3[2].color);

    // Embedded SVG <image> containing <text> also extracts text runs mapped into the parent canvas.
    const nested_text_svg =
        \\<svg xmlns="http://www.w3.org/2000/svg" width="40" height="20">
        \\  <image x="10" y="0" width="20" height="20" href="data:image/svg+xml,%3Csvg%20xmlns%3D%22http%3A%2F%2Fwww.w3.org%2F2000%2Fsvg%22%20viewBox%3D%220%200%2020%2020%22%3E%3Ctext%20x%3D%2210%22%20y%3D%2214%22%20font-size%3D%2210%22%20fill%3D%22%23fff%22%3EHi%3C%2Ftext%3E%3C%2Fsvg%3E"/>
        \\</svg>
    ;
    const runs4 = try extractTextRuns(a, nested_text_svg, 80, 40, .{ 255, 255, 255, 255 }, false);
    defer freeTextRuns(a, runs4);
    try std.testing.expectEqual(@as(usize, 1), runs4.len);
    try std.testing.expectEqualStrings("Hi", runs4[0].text);
    try std.testing.expectApproxEqAbs(@as(f32, 40), runs4[0].x, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 28), runs4[0].y, 0.5);
}
