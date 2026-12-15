//! SVG coordinate systems, number grammar and adaptive path flattening.
const std = @import("std");
const Allocator = std.mem.Allocator;
pub const P = @Vector(2, f64);
pub fn times(a: P, s: f64) P {
    return a * @as(P, @splat(s));
}
pub fn dot(a: P, b: P) f64 {
    return @reduce(.Add, a * b);
}
pub fn cross(a: P, b: P) f64 {
    return a[0] * b[1] - a[1] * b[0];
}
pub fn length(a: P) f64 {
    return @sqrt(dot(a, a));
}
pub const Matrix = struct {
    a: f64 = 1,
    b: f64 = 0,
    c: f64 = 0,
    d: f64 = 1,
    e: f64 = 0,
    f: f64 = 0,
    pub fn apply(m: Matrix, p: P) P {
        return .{ m.a * p[0] + m.c * p[1] + m.e, m.b * p[0] + m.d * p[1] + m.f };
    }
    pub fn mul(m: Matrix, n: Matrix) Matrix {
        const t = m.apply(.{ n.e, n.f });
        return .{ .a = m.a * n.a + m.c * n.b, .b = m.b * n.a + m.d * n.b, .c = m.a * n.c + m.c * n.d, .d = m.b * n.c + m.d * n.d, .e = t[0], .f = t[1] };
    }
    pub fn inverse(m: Matrix) ?Matrix {
        const det = m.a * m.d - m.b * m.c;
        if (det == 0 or !std.math.isFinite(det)) return null;
        return .{ .a = m.d / det, .b = -m.b / det, .c = -m.c / det, .d = m.a / det, .e = (m.c * m.f - m.d * m.e) / det, .f = (m.b * m.e - m.a * m.f) / det };
    }
    pub fn magnitude(m: Matrix) f64 {
        return @sqrt(m.a * m.a + m.b * m.b + m.c * m.c + m.d * m.d);
    }
};
pub const Numbers = struct {
    s: []const u8,
    pub fn skip(n: *Numbers) void {
        n.s = std.mem.trimStart(u8, n.s, " \n\r\t,");
    }
    pub fn next(n: *Numbers) ?f64 {
        n.skip();
        const s = n.s;
        var i: usize = 0;
        if (i < s.len and (s[i] == '-' or s[i] == '+')) i += 1;
        const start = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        var digits = i - start;
        if (i < s.len and s[i] == '.') {
            i += 1;
            const frac = i;
            while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
            digits += i - frac;
        }
        if (digits == 0) return null;
        if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
            var j = i + 1;
            if (j < s.len and (s[j] == '-' or s[j] == '+')) j += 1;
            const exponent = j;
            while (j < s.len and std.ascii.isDigit(s[j])) j += 1;
            if (j > exponent) i = j;
        }
        const value = std.fmt.parseFloat(f64, s[0..i]) catch return null;
        if (!std.math.isFinite(value) or @abs(value) > 1e20) return null;
        n.s = s[i..];
        return value;
    }
    fn number(n: *Numbers) !f64 {
        return n.next() orelse error.InvalidPath;
    }
    fn flag(n: *Numbers) !bool {
        n.skip();
        if (n.s.len == 0 or (n.s[0] != '0' and n.s[0] != '1')) return error.InvalidPath;
        const yes = n.s[0] == '1';
        n.s = n.s[1..];
        return yes;
    }
    fn pair(n: *Numbers) !P {
        const x = try n.number();
        return .{ x, try n.number() };
    }
};
pub fn transform(raw: []const u8) Matrix {
    var s = raw;
    var m: Matrix = .{};
    while (std.mem.findScalar(u8, s, '(')) |i| {
        const j = std.mem.findScalarPos(u8, s, i + 1, ')') orelse break;
        const name = std.mem.trim(u8, s[0..i], " ,\t\r\n");
        var n: Numbers = .{ .s = s[i + 1 .. j] };
        s = s[j + 1 ..];
        const x = n.next() orelse continue;
        const y = n.next();
        var part: Matrix = .{};
        const angle = x * std.math.pi / 180;
        if (eq(name, "translate")) {
            part.e = x;
            part.f = y orelse 0;
        } else if (eq(name, "scale")) {
            part.a = x;
            part.d = y orelse x;
        } else if (eq(name, "rotate")) {
            part = .{ .a = @cos(angle), .b = @sin(angle), .c = -@sin(angle), .d = @cos(angle) };
            if (y) |cx| {
                const cy = n.next() orelse 0;
                const p = part.apply(.{ cx, cy });
                part.e = cx - p[0];
                part.f = cy - p[1];
            }
        } else if (eq(name, "skewX")) part.c = @tan(angle) else if (eq(name, "skewY")) part.b = @tan(angle) else if (eq(name, "matrix")) part = .{ .a = x, .b = y orelse continue, .c = n.next() orelse continue, .d = n.next() orelse continue, .e = n.next() orelse continue, .f = n.next() orelse continue } else continue;
        m = m.mul(part);
    }
    return m;
}
pub fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
pub const Contour = struct { start: usize, closed: bool = false };
pub const Path = struct {
    alloc: Allocator,
    tolerance: f64,
    points: std.ArrayList(P) = .empty,
    contours: std.ArrayList(Contour) = .empty,
    pub fn move(p: *Path, v: P) !void {
        try p.contours.append(p.alloc, .{ .start = p.points.items.len });
        try p.line(v);
    }
    pub fn line(p: *Path, v: P) !void {
        try p.points.append(p.alloc, v);
    }
    pub fn close(p: *Path) void {
        if (p.contours.items.len > 0) p.contours.items[p.contours.items.len - 1].closed = true;
    }
    pub fn range(p: Path, i: usize) []const P {
        return p.points.items[p.contours.items[i].start..if (i + 1 < p.contours.items.len) p.contours.items[i + 1].start else p.points.items.len];
    }
    fn cubic(p: *Path, a: P, b: P, c: P, d: P, depth: usize) Allocator.Error!void {
        // Second differences bound the distance from the chord, including cusps.
        if (depth >= 16 or @max(length(a - times(b, 2) + c), length(b - times(c, 2) + d)) <= p.tolerance) return p.line(d);
        const ab = times(a + b, 0.5);
        const bc = times(b + c, 0.5);
        const cd = times(c + d, 0.5);
        const abc = times(ab + bc, 0.5);
        const bcd = times(bc + cd, 0.5);
        const mid = times(abc + bcd, 0.5);
        try p.cubic(a, ab, abc, mid, depth + 1);
        try p.cubic(mid, bcd, cd, d, depth + 1);
    }
    pub fn ellipseArc(p: *Path, center: P, radii: P, rotation: f64, start: f64, sweep: f64) !void {
        const r = @max(radii[0], radii[1]);
        const step = 2 * std.math.acos(std.math.clamp(1 - p.tolerance / @max(r, 1e-20), -1, 1));
        const count: usize = @intFromFloat(std.math.clamp(@ceil(@abs(sweep) / @max(step, 1e-6)), 1, 16384));
        for (0..count) |i| {
            const t = start + sweep * @as(f64, @floatFromInt(i + 1)) / @as(f64, @floatFromInt(count));
            const x = radii[0] * @cos(t);
            const y = radii[1] * @sin(t);
            try p.line(center + P{ x * @cos(rotation) - y * @sin(rotation), x * @sin(rotation) + y * @cos(rotation) });
        }
    }
    fn arc(p: *Path, a: P, end: P, radius: P, angle: f64, large: bool, sweep: bool) !void {
        if (@reduce(.And, a == end)) return;
        var r = @abs(radius);
        if (r[0] == 0 or r[1] == 0) return p.line(end);
        const phi = angle * std.math.pi / 180;
        const co = @cos(phi);
        const si = @sin(phi);
        const half = times(a - end, 0.5);
        const local = P{ co * half[0] + si * half[1], -si * half[0] + co * half[1] };
        const unit = local / r;
        const lambda = dot(unit, unit);
        if (lambda > 1) r = times(r, @sqrt(lambda));
        const q = local / r;
        const q2 = dot(q, q);
        const k = @sqrt(@max(0, (1 - q2) / q2)) * @as(f64, if (large == sweep) -1 else 1);
        const cp = times(P{ r[0] * q[1], -r[1] * q[0] }, k);
        const center = times(a + end, 0.5) + P{ co * cp[0] - si * cp[1], si * cp[0] + co * cp[1] };
        const v = (local - cp) / r;
        const w = (-local - cp) / r;
        var delta = std.math.atan2(cross(v, w), dot(v, w));
        if (sweep and delta < 0) delta += 2 * std.math.pi;
        if (!sweep and delta > 0) delta -= 2 * std.math.pi;
        try p.ellipseArc(center, r, phi, std.math.atan2(v[1], v[0]), delta);
        p.points.items[p.points.items.len - 1] = end;
    }
    pub fn parse(p: *Path, data: []const u8) !void {
        var n: Numbers = .{ .s = data };
        var op: u8 = 0;
        var previous: u8 = 0;
        var pos: P = .{ 0, 0 };
        var begin = pos;
        var control = pos;
        while (true) {
            n.skip();
            if (n.s.len == 0) break;
            if (std.ascii.isAlphabetic(n.s[0])) {
                op = n.s[0];
                n.s = n.s[1..];
            }
            const upper = std.ascii.toUpper(op);
            const origin: P = if (op != upper) pos else .{ 0, 0 };
            if (previous == 'Z' and upper != 'M' and upper != 'Z') try p.move(pos);
            switch (upper) {
                'M' => {
                    pos = origin + try n.pair();
                    try p.move(pos);
                    begin = pos;
                    op = if (op == 'm') 'l' else 'L';
                },
                'Z' => {
                    p.close();
                    pos = begin;
                    op = 0;
                },
                'L', 'H', 'V' => {
                    if (upper == 'L') pos = origin + try n.pair() else if (upper == 'H') pos[0] = origin[0] + try n.number() else pos[1] = origin[1] + try n.number();
                    try p.line(pos);
                },
                'C', 'S' => {
                    const c1 = if (upper == 'C') origin + try n.pair() else if (previous == 'C' or previous == 'S') times(pos, 2) - control else pos;
                    control = origin + try n.pair();
                    const end = origin + try n.pair();
                    try p.cubic(pos, c1, control, end, 0);
                    pos = end;
                },
                'Q', 'T' => {
                    control = if (upper == 'Q') origin + try n.pair() else if (previous == 'Q' or previous == 'T') times(pos, 2) - control else pos;
                    const end = origin + try n.pair();
                    try p.cubic(pos, pos + times(control - pos, 2.0 / 3.0), end + times(control - end, 2.0 / 3.0), end, 0);
                    pos = end;
                },
                'A' => {
                    const r = try n.pair();
                    const angle = try n.number();
                    const large = try n.flag();
                    const sweep = try n.flag();
                    const end = origin + try n.pair();
                    try p.arc(pos, end, r, angle, large, sweep);
                    pos = end;
                },
                else => return error.InvalidPath,
            }
            previous = upper;
        }
    }
};
