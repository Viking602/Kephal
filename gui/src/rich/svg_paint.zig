//! SVG colors and gradient sampling in the paint server's coordinate system.
const std = @import("std");
const geom = @import("svg_path.zig");
const xml = @import("svg_xml.zig");
const P = geom.P;
const Matrix = geom.Matrix;
const eq = geom.eq;
pub const Color = [4]u8;
pub const clear: Color = .{ 0, 0, 0, 0 };
pub const black: Color = .{ 0, 0, 0, 255 };
pub fn number(raw: []const u8, fallback: f64) f64 {
    var n: geom.Numbers = .{ .s = raw };
    return n.next() orelse fallback;
}
pub fn measure(raw: []const u8, reference: f64, fallback: f64) f64 {
    const s = xml.trim(raw);
    return if (std.mem.endsWith(u8, s, "%")) number(s, 0) * reference / 100 else number(s, fallback);
}
pub fn byte(n: f64) u8 {
    return @intFromFloat(@round(std.math.clamp(n, 0, 255)));
}
pub fn scale(c: Color, alpha: u8) Color {
    var out: Color = undefined;
    for (0..4) |i| out[i] = mul8(c[i], alpha);
    return out;
}
pub fn mul8(a: u8, b: u8) u8 {
    return @intCast((@as(u32, a) * b + 127) / 255);
}
pub fn blend(dst: *Color, src: Color) void {
    const d = scale(dst.*, 255 - src[3]);
    for (0..4) |i| dst[i] = src[i] +| d[i];
}
pub fn solid(raw: []const u8, ink: Color, doc: xml.Document, depth: usize) Color {
    if (depth > 12) return clear;
    const s = xml.trim(raw);
    if (s.len == 0 or eq(s, "none") or eq(s, "transparent")) return clear;
    if (std.ascii.eqlIgnoreCase(s, "currentColor")) return ink;
    if (std.mem.startsWith(u8, s, "var(") and s[s.len - 1] == ')') {
        var parts = std.mem.splitScalar(u8, s[4 .. s.len - 1], ',');
        return solid(doc.variables.get(xml.trim(parts.next().?)) orelse parts.rest(), ink, doc, depth + 1);
    }
    if (s[0] == '#') {
        const short = s.len == 4 or s.len == 5;
        if (!short and s.len != 7 and s.len != 9) return clear;
        var color: Color = .{ 0, 0, 0, 255 };
        const step: usize = if (short) 1 else 2;
        for (0..(s.len - 1) / step) |i| {
            const start = 1 + i * step;
            const v = std.fmt.parseInt(u8, s[start .. start + step], 16) catch return clear;
            color[i] = if (short) v * 17 else v;
        }
        return color;
    }
    if (std.mem.startsWith(u8, s, "rgb")) {
        const start = std.mem.findScalar(u8, s, '(') orelse return clear;
        var iter = std.mem.tokenizeAny(u8, s[start + 1 ..], " ,/\t\r\n)");
        var color: Color = .{ 0, 0, 0, 255 };
        for (0..4) |i| {
            const val = iter.next() orelse break;
            color[i] = byte(if (i == 3) measure(val, 1, 1) * 255 else measure(val, 255, 0));
        }
        return color;
    }
    const names = .{ .{ "gold", 0xffd700 }, .{ "white", 0xffffff }, .{ "red", 0xff0000 }, .{ "blue", 0x0000ff }, .{ "green", 0x008000 }, .{ "lime", 0x00ff00 }, .{ "yellow", 0xffff00 }, .{ "gray", 0x808080 }, .{ "grey", 0x808080 }, .{ "orange", 0xffa500 }, .{ "purple", 0x800080 }, .{ "cyan", 0x00ffff }, .{ "magenta", 0xff00ff } };
    inline for (names) |e| if (std.ascii.eqlIgnoreCase(s, e[0])) return .{ @truncate(e[1] >> 16), @truncate(e[1] >> 8), @truncate(e[1]), 255 };
    return black;
}
const Stop = struct { offset: f64, color: Color };
const Spread = enum { pad, repeat, reflect };
pub const Gradient = struct {
    inverse: Matrix,
    center: P,
    vector: P,
    radius: ?f64,
    spread: Spread,
    stops: []const Stop,
    fn sample(g: Gradient, where: P) Color {
        const p = g.inverse.apply(where);
        var t: f64 = 1;
        if (g.radius) |r| {
            // Solve the intersection of the focal ray and the outer circle.
            const ray = p - g.vector;
            const fc = g.vector - g.center;
            const a = geom.dot(ray, ray);
            const b = geom.dot(fc, ray);
            const c = geom.dot(fc, fc) - r * r;
            const denom = @sqrt(@max(0, b * b - a * c)) - b;
            t = if (r <= 0) 1 else if (a == 0) 0 else if (denom > 0) a / denom else 1;
        } else {
            const len = geom.dot(g.vector, g.vector);
            if (len > 0) t = geom.dot(p - g.center, g.vector) / len;
        }
        switch (g.spread) {
            .pad => {},
            .repeat => t = @mod(t, 1),
            .reflect => t = 1 - @abs(@mod(t, 2) - 1),
        }
        var previous = g.stops[0];
        for (g.stops[1..]) |next| {
            if (t < next.offset) {
                const f = std.math.clamp((t - previous.offset) / @max(1e-20, next.offset - previous.offset), 0, 1);
                var c: Color = undefined;
                for (0..4) |i| c[i] = byte(@as(f64, @floatFromInt(previous.color[i])) * (1 - f) + @as(f64, @floatFromInt(next.color[i])) * f);
                return c;
            }
            previous = next;
        }
        return previous.color;
    }
};
pub const Paint = union(enum) {
    color: Color,
    gradient: Gradient,
    pub fn sample(p: Paint, where: P, alpha: u8) Color {
        var c = switch (p) {
            .color => |c| c,
            .gradient => |g| g.sample(where),
        };
        c[3] = mul8(c[3], alpha);
        for (0..3) |i| c[i] = mul8(c[i], c[3]);
        return c;
    }
};
pub fn resolve(a: std.mem.Allocator, doc: xml.Document, raw: []const u8, ink: Color, m: Matrix, lo: P, hi: P, viewport: P) !Paint {
    const id = doc.ref(raw) orelse return .{ .color = solid(raw, ink, doc, 0) };
    const n = doc.nodes.items[id];
    const radial = eq(n.name, "radialGradient");
    if (!radial and !eq(n.name, "linearGradient")) return .{ .color = clear };
    const user = eq(n.attr("gradientUnits") orelse "", "userSpaceOnUse");
    var xform = m;
    var ref: P = .{ 1, 1 };
    if (user) ref = viewport else xform = xform.mul(.{ .a = hi[0] - lo[0], .d = hi[1] - lo[1], .e = lo[0], .f = lo[1] });
    xform = xform.mul(geom.transform(n.attr("gradientTransform") orelse ""));
    const inverse = xform.inverse() orelse return .{ .color = clear };
    var stops: std.ArrayList(Stop) = .empty;
    var child = id + 1;
    var last: f64 = 0;
    while (child < n.end) : (child = doc.nodes.items[child].end) {
        const s = doc.nodes.items[child];
        if (!eq(s.name, "stop")) continue;
        var color = solid(s.prop("stop-color") orelse "black", ink, doc, 0);
        color[3] = mul8(color[3], byte(255 * measure(s.prop("stop-opacity") orelse "1", 1, 1)));
        last = std.math.clamp(measure(s.attr("offset") orelse "0", 1, 0), last, 1);
        try stops.append(a, .{ .offset = last, .color = color });
    }
    if (stops.items.len == 0) return .{ .color = clear };
    const spread = n.attr("spreadMethod") orelse "";
    var g: Gradient = .{ .inverse = inverse, .center = undefined, .vector = undefined, .radius = null, .spread = std.meta.stringToEnum(Spread, spread) orelse .pad, .stops = stops.items };
    if (radial) {
        g.center = .{ measure(n.attr("cx") orelse "50%", ref[0], 0), measure(n.attr("cy") orelse "50%", ref[1], 0) };
        const r = measure(n.attr("r") orelse "50%", geom.length(ref) / @sqrt(2.0), 0);
        g.radius = r;
        g.vector = .{ measure(n.attr("fx") orelse "", ref[0], g.center[0]), measure(n.attr("fy") orelse "", ref[1], g.center[1]) };
        const diff = g.vector - g.center;
        const dist = geom.length(diff);
        if (dist >= r and dist > 0) g.vector = g.center + geom.times(diff, 0.999999 * r / dist);
    } else {
        g.center = .{ measure(n.attr("x1") orelse "0", ref[0], 0), measure(n.attr("y1") orelse "0", ref[1], 0) };
        g.vector = P{ measure(n.attr("x2") orelse "100%", ref[0], 0), measure(n.attr("y2") orelse "0", ref[1], 0) } - g.center;
    }
    return .{ .gradient = g };
}
