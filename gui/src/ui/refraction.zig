//! Small moving lenses and gooey metaball transitions. Reprojects the actual
//! rail, track, checkbox well, or atlas ink locally before layer transforms.
//! No window snapshot or full-screen readback; slots retire on the first
//! settled frame. Optical profiles match Liquid Glass UI (MIT, see
//! docs/liquid-glass-kit.md).
const std = @import("std");
const scene = @import("scene.zig");
const ctx = @import("widget_context.zig");
const liquid = @import("liquid.zig");
const C = ctx.UiContext;
const Color = ctx.Color;
const R = scene.gpu.Renderer;
const num = scene.number;
const V = @Vector(2, f32);
const RGB = @Vector(3, f32);
const Pixel = [4]u8;

fn v(x: f32, y: f32) V {
    return .{ x, y };
}
fn mul(p: V, k: f32) V {
    return p * @as(V, @splat(k));
}
fn dot2(a: V, b: V) f32 {
    return a[0] * b[0] + a[1] * b[1];
}
fn len2(a: V) f32 {
    return @sqrt(dot2(a, a));
}
fn rgb(a: Color) RGB {
    return .{ a[0], a[1], a[2] };
}
fn times(a: RGB, k: f32) RGB {
    return a * @as(RGB, @splat(k));
}
fn mix(a: RGB, b: RGB, k: f32) RGB {
    return a + times(b - a, k);
}
fn sat(x: f32) f32 {
    return std.math.clamp(x, 0, 1);
}
fn smooth(x: f32) f32 {
    const t = sat(x);
    return t * t * (3 - 2 * t);
}
fn smoothstep(a: f32, b: f32, x: f32) f32 {
    if (@abs(b - a) < 1e-6) return if (x >= b) 1 else 0;
    return smooth((x - a) / (b - a));
}
fn luma(col: RGB) f32 {
    return col[0] * 0.2126 + col[1] * 0.7152 + col[2] * 0.0722;
}
/// Reference sRGB gamma darkening (`pow(clamp(k, 0, 1), 1/2.2)` in `engine.ts`).
fn dim(k: f32) f32 {
    const c = sat(k);
    if (c <= 0) return 0;
    if (c >= 1) return 1;
    return std.math.pow(f32, c, 1.0 / 2.2);
}
fn pack(col: RGB, a: f32) Pixel {
    var p: Pixel = undefined;
    const ca = sat(a);
    inline for (0..3) |i| p[i] = @intFromFloat(sat(col[i]) * ca * 255 + 0.5);
    p[3] = @intFromFloat(ca * 255 + 0.5);
    return p;
}
fn unpack(p: Pixel) RGB {
    return times(.{ num(p[0]), num(p[1]), num(p[2]) }, 1.0 / 255.0);
}
fn unpackA(p: Pixel) f32 {
    return num(p[3]) / 255.0;
}

/// Smooth minimum (`melt` in `engine.ts`) for gooey metaball bridges & droplets.
pub fn melt(a: f32, b: f32, k: f32) f32 {
    const kk = @max(k, 1e-3);
    const h = sat(0.5 + 0.5 * (a - b) / kk);
    return a * (1 - h) + b * h - kk * h * (1 - h);
}

const Field = struct { n: V, depth: f32 };
const Shape = struct {
    half: V,
    radius: f32,
    fn sdf(s: Shape, p: V) f32 {
        const r = @min(s.radius, @min(s.half[0], s.half[1]));
        const q = @abs(p) - s.half + v(r, r);
        const out = @max(q, v(0, 0));
        return len2(out) + @min(@max(q[0], q[1]), 0) - r;
    }
    fn field(s: Shape, p: V) Field {
        const r = @min(s.radius, @min(s.half[0], s.half[1]));
        const q = @abs(p) - s.half + v(r, r);
        const dir = v(if (p[0] < 0) -1 else 1, if (p[1] < 0) -1 else 1);
        if (@max(q[0], q[1]) <= 0) return .{ .n = if (q[0] > q[1]) v(dir[0], 0) else v(0, dir[1]), .depth = r - @max(q[0], q[1]) };
        const delta = @max(q, v(0, 0));
        const len = @sqrt(@reduce(.Add, delta * delta));
        return .{ .n = mul(delta * dir, 1 / @max(0.0001, len)), .depth = r - len };
    }
};

fn heightAt(depth: f32, bevel: f32) f32 {
    const t = std.math.pow(f32, sat(depth / @max(bevel, 1e-3)), 1.0 / 1.4);
    const inv = 1 - t;
    return @sqrt(@max(0, 1 - inv * inv));
}

fn segDist(p: V, a: V, b: V) f32 {
    const pa = p - a;
    const ba = b - a;
    const h = sat(dot2(pa, ba) / @max(1e-5, dot2(ba, ba)));
    return len2(pa - mul(ba, h));
}

// Local pixel plane supporting both opaque RGB backdrops and premultiplied RGBA foreground ink.
const Plane = struct {
    buf: []Pixel,
    w: usize,
    h: usize,
    center: V,

    fn sample(s: Plane, p: V) RGB {
        const q = p + s.center - v(0.5, 0.5);
        const x = std.math.clamp(q[0], 0, num(s.w - 1) - 0.001);
        const y = std.math.clamp(q[1], 0, num(s.h - 1) - 0.001);
        const ix: usize = @intFromFloat(x);
        const iy: usize = @intFromFloat(y);
        const i = iy * s.w + ix;
        const dx = x - num(ix);
        return mix(mix(unpack(s.buf[i]), unpack(s.buf[i + 1]), dx), mix(unpack(s.buf[i + s.w]), unpack(s.buf[i + s.w + 1]), dx), y - num(iy));
    }

    fn sampleRGBA(s: Plane, p: V) struct { rgb: RGB, a: f32 } {
        const q = p + s.center - v(0.5, 0.5);
        const x = std.math.clamp(q[0], 0, num(s.w - 1) - 0.001);
        const y = std.math.clamp(q[1], 0, num(s.h - 1) - 0.001);
        const ix: usize = @intFromFloat(x);
        const iy: usize = @intFromFloat(y);
        const i = iy * s.w + ix;
        const dx = x - num(ix);
        const dy = y - num(iy);
        const c00 = unpack(s.buf[i]);
        const c10 = unpack(s.buf[i + 1]);
        const c01 = unpack(s.buf[i + s.w]);
        const c11 = unpack(s.buf[i + s.w + 1]);
        const a00 = unpackA(s.buf[i]);
        const a10 = unpackA(s.buf[i + 1]);
        const a01 = unpackA(s.buf[i + s.w]);
        const a11 = unpackA(s.buf[i + s.w + 1]);
        const a0 = a00 + (a10 - a00) * dx;
        const a1 = a01 + (a11 - a01) * dx;
        return .{
            .rgb = mix(mix(c00, c10, dx), mix(c01, c11, dx), dy),
            .a = a0 + (a1 - a0) * dy,
        };
    }

    fn inkAlpha(s: Plane, c: *C, list: *scene.Scene, start: usize, end: usize, origin: V) bool {
        var any = false;
        for (list.items.items[start..end]) |*it| {
            const i = &it.i;
            const colored = i.params[0] == 3;
            if ((!colored and i.params[0] != 2) or it.effect != 0 or i.params[3] <= 0) continue;
            const t = i.transform0;
            const u = i.transform1;
            if (t[1] != 0 or u[0] != 0 or t[0] <= 0 or u[1] <= 0) continue;
            const l = i.rect[0] * t[0] + t[2] - origin[0];
            const top = i.rect[1] * u[1] + u[2] - origin[1];
            const w = i.rect[2] * t[0];
            const h = i.rect[3] * u[1];
            if (l >= num(s.w) or top >= num(s.h) or l + w <= 0 or top + h <= 0 or w <= 0 or h <= 0) continue;
            const sheet = if (colored) &c.text.color else &c.text.mask;
            const uv = i.uv;
            if (uv[0] < 0 or uv[1] < 0 or uv[2] <= uv[0] or uv[3] <= uv[1] or uv[2] > num(sheet.width) or uv[3] > num(sheet.height) or sheet.pixels.len == 0) continue;
            var x0 = @max(0, @ceil(l - 0.5));
            var y0 = @max(0, @ceil(top - 0.5));
            var x1 = @min(num(s.w), @ceil(l + w - 0.5));
            var y1 = @min(num(s.h), @ceil(top + h - 0.5));
            if (it.clip < list.clips.items.len) {
                const b = list.clips.items[it.clip].bounds;
                x0 = @max(x0, num(b.left) - origin[0]);
                y0 = @max(y0, num(b.top) - origin[1]);
                x1 = @min(x1, num(b.right) - origin[0]);
                y1 = @min(y1, num(b.bottom) - origin[1]);
            }
            if (x0 >= x1 or y0 >= y1) continue;
            any = true;
            const stride: usize = if (colored) 4 else 1;
            const op = i.params[3] * i.color[3];
            for (@as(usize, @intFromFloat(y0))..@as(usize, @intFromFloat(y1))) |y| {
                const sy: usize = @intFromFloat(@min(uv[3] - 1, uv[1] + @max(0, num(y) + 0.5 - top) * (uv[3] - uv[1]) / h));
                for (@as(usize, @intFromFloat(x0))..@as(usize, @intFromFloat(x1))) |x| {
                    const sx: usize = @intFromFloat(@min(uv[2] - 1, uv[0] + @max(0, num(x) + 0.5 - l) * (uv[2] - uv[0]) / w));
                    const idx = (sy * sheet.width + sx) * stride;
                    const a = (num(sheet.pixels[idx + stride - 1]) / 255) * op;
                    if (a <= 0.001) continue;
                    const pixel = &s.buf[y * s.w + x];
                    const dst_rgb = unpack(pixel.*);
                    const dst_a = unpackA(pixel.*);
                    const src_pre = if (colored) times(unpack(sheet.pixels[idx..][0..4].*), op) else times(rgb(i.color), a);
                    const out_rgb = src_pre + times(dst_rgb, 1 - a);
                    const out_a = sat(a + dst_a * (1 - a));
                    // Store premultiplied RGBA directly.
                    pixel.* = .{
                        @intFromFloat(sat(out_rgb[0]) * 255 + 0.5),
                        @intFromFloat(sat(out_rgb[1]) * 255 + 0.5),
                        @intFromFloat(sat(out_rgb[2]) * 255 + 0.5),
                        @intFromFloat(out_a * 255 + 0.5),
                    };
                }
            }
        }
        return any;
    }
};

fn profile(depth: f32, band: f32) f32 {
    const x = sat(depth / @max(band, 1e-4));
    return 1 - @sqrt(x * (2 - x));
}

/// Dual-ray `tabLens` optics from `engine.ts`:
/// - `back` (track + ground) bends outward around the rim without magnification (`below * lift - inner`).
/// - `front` (premultiplied glyphs/icons) magnifies by `zoom` and curls inward (`material + content`).
/// - On dark glass, foreground ink takes luminance from the ground behind it (`0.62 * max(ground - 0.06, 0)`).
const Tab = struct {
    shape: Shape,
    plane: Plane, // opaque back plane (or combined fallback when front == null)
    front: ?Plane = null,
    size: f32,
    strength: f32,
    zoom: f32 = 1.13,
    dark: bool = false,

    fn seen(t: Tab, p: V, f: Field) RGB {
        if (f.depth <= 0) {
            if (t.front) |fr| {
                const bg = t.plane.sample(p);
                const fg = fr.sampleRGBA(p);
                return fg.rgb + times(bg, 1 - fg.a);
            }
            return t.plane.sample(p);
        }
        const st = t.strength;
        if (t.front) |fr| {
            // Exact dual-ray `tabSeen` from engine.ts (scaled to lens height `t.size`).
            const scale_k = t.size / 57.0;
            const inner = @min(60.0 * scale_k, 0.15 * t.size) * st * profile(f.depth, @min(0.10 * t.size, 20.0 * scale_k) * @max(st, 0.01));
            const below = 9.0 * scale_k * st * profile(f.depth + inner, 36.0 * scale_k);
            const ground = t.plane.sample(p + mul(f.n, below * st - inner));

            const material = 0.20 * t.size * st * profile(f.depth, 0.16 * t.size);
            const content = 17.5 * scale_k * st * profile(f.depth + material, 11.2 * scale_k);
            const cur_zoom = 1 + (t.zoom - 1) * st;
            const label = fr.sampleRGBA(mul(p - mul(f.n, material + content), 1 / @max(cur_zoom, 1e-3)));
            var lrgb = label.rgb;
            if (t.dark and label.a > 0.001) {
                const lift = times(@max(ground - @as(RGB, @splat(0.06)), @as(RGB, @splat(0))), label.a * 0.62);
                lrgb = @min(lrgb + lift, @as(RGB, @splat(label.a)));
            }
            return lrgb + times(ground, 1 - label.a);
        }
        // Single-plane compatibility mode (used by unit test & simple ink overlays).
        const skin = 0.20 * t.size * st * profile(f.depth, 0.18 * t.size);
        const pull = 0.29 * t.size * st * profile(f.depth + skin, 0.23 * t.size);
        return t.plane.sample(mul(p - mul(f.n, skin + pull), 1 / (1 + (t.zoom - 1) * st)));
    }
    fn tap(t: Tab, p: V) RGB {
        return t.seen(p, t.shape.field(p));
    }

    fn sample(t: Tab, p: V, f: Field) RGB {
        const mid = t.seen(p, f);
        const band = t.size * (14.0 / 57.0);
        if (f.depth >= band) return mid;
        const n = f.n;
        const way = mul(v(-0.258819 * n[0] + 0.965926 * n[1], 0.965926 * n[0] + 0.258819 * n[1]), t.size * t.strength / 57.0);
        const w1 = t.tap(p + way);
        const w2 = t.tap(p + mul(way, 2));
        const w3 = t.tap(p + mul(way, 3));
        const c1 = t.tap(p - way);
        const c2 = t.tap(p - mul(way, 2));
        const c3 = t.tap(p - mul(way, 3));
        return mix(mid, .{
            (w1[0] + 2 * w2[0] + 3 * w3[0]) / 6,
            (3 * mid[1] + 2 * (w1[1] + c1[1]) + w2[1] + c2[1]) / 9,
            (c1[2] + 2 * c2[2] + 3 * c3[2]) / 6,
        }, sat(1 - f.depth / band) * smooth(f.depth) * t.strength);
    }
};

pub const Track = struct {
    area: ctx.Rect,
    fill: ctx.Rect,
    idle: Color,
    active: Color,
    detent: ?f32 = null,
    /// Design refraction ratio (`26/120` for Switch, `37/120` for RangeSlider).
    refract_ratio: f32 = 37.0 / 120.0,
    /// Resting frost amount (1 = frosted white pill at rest, 0 = always clear glass).
    frost_at_rest: f32 = 1.0,
    cursor_dir: [2]f32 = .{ 0.707, -0.707 },
    cursor_mix: f32 = 0,
    light: liquid.LightSample = .{},
};

const Rail = struct {
    area: scene.Rect,
    fill: scene.Rect,
    ground: RGB,
    idle: RGB,
    active: RGB,
    detent: ?f32,
    scale: f32,
    refract_ratio: f32 = 37.0 / 120.0,

    fn cover(r: scene.Rect, p: V) f32 {
        if (r[2] <= 0 or r[3] <= 0) return 0;
        const half = v(r[2] * 0.5, r[3] * 0.5);
        const shape = Shape{ .half = half, .radius = @min(half[0], half[1]) };
        return sat(shape.field(p - v(r[0], r[1]) - half).depth + 0.5);
    }
    fn at(r: Rail, p: V) RGB {
        var col = mix(r.ground, r.idle, cover(r.area, p));
        if (r.detent) |tick| col = mix(col, r.active, 0.35 * cover(.{ tick - r.scale * 0.75, r.area[1] - 2.5 * r.scale, 1.5 * r.scale, r.area[3] + 5 * r.scale }, p));
        return mix(col, r.active, cover(r.fill, p));
    }
    fn sample(r: Rail, p: V, f: Field, size: f32, strength: f32) RGB {
        // Matches `engine.ts` bevelWidth=62, edgeBand=0.35 => 62*0.35/120 = 0.181 * size.
        const edge = 1 - smooth(f.depth / (size * 0.19));
        if (edge <= 0) return r.at(p);
        const bend = mul(f.n, size * (-r.refract_ratio) * strength * std.math.pow(f32, edge, 1.6));
        const disp = 0.12 * 0.35 * strength;
        return .{ r.at(p + mul(bend, 1 + disp))[0], r.at(p + bend)[1], r.at(p + mul(bend, 1 - disp))[2] };
    }
};

/// Checkbox overhanging clear glass cap (`controls/Checkbox.tsx`):
/// Refracts the recessed well, animated accent gradient fill, and progressively
/// drawn checkmark stroke underneath a crystal-clear glass dome.
const Cap = struct {
    well: scene.Rect,
    well_r: f32,
    ground: RGB,
    well_bg: RGB,
    well_border: RGB,
    accent0: RGB,
    accent1: RGB,
    fill_amount: f32,
    check_progress: f32,
    scale: f32,
    refract_ratio: f32 = 24.0 / 120.0,

    fn at(cap: Cap, p: V) RGB {
        const half = v(cap.well[2] * 0.5, cap.well[3] * 0.5);
        const wc = v(cap.well[0], cap.well[1]) + half;
        const lp = p - wc;
        const shape = Shape{ .half = half, .radius = cap.well_r };
        const d = shape.sdf(lp);
        const cov = sat(-d + 0.5);
        if (cov <= 0) return cap.ground;

        // Recessed well interior + crisp border hairline.
        var col = cap.well_bg;
        const border_cov = sat(1 - @abs(d + cap.scale * 0.75) / (cap.scale * 0.85));
        col = mix(col, cap.well_border, border_cov * (1 - cap.fill_amount));

        // Animated diagonal accent fill (`send_grad`).
        if (cap.fill_amount > 0.001) {
            const diag = sat(0.5 + (lp[0] + lp[1]) / @max(1, cap.well[2] + cap.well[3]));
            const acc = mix(cap.accent0, cap.accent1, diag);
            col = mix(col, acc, sat(cap.fill_amount));
        }

        // Progressive 2-segment stroke checkmark (`[-0.27, 0.02] -> [-0.08, 0.20] -> [0.29, -0.20]`).
        if (cap.check_progress > 0.02) {
            const side = @min(cap.well[2], cap.well[3]);
            const p0 = v(-0.27 * side, 0.02 * side);
            const p1 = v(-0.08 * side, 0.20 * side);
            const p2 = v(0.29 * side, -0.20 * side);
            const l1 = len2(p1 - p0);
            const l2 = len2(p2 - p1);
            const total = l1 + l2;
            const drawn = sat((cap.check_progress - 0.02) / 0.98) * total;
            var md: f32 = 1e6;
            if (drawn > 0) {
                const t1 = sat(drawn / @max(l1, 1e-4));
                const end1 = p0 + mul(p1 - p0, t1);
                md = @min(md, segDist(lp, p0, end1));
            }
            if (drawn > l1) {
                const t2 = sat((drawn - l1) / @max(l2, 1e-4));
                const end2 = p1 + mul(p2 - p1, t2);
                md = @min(md, segDist(lp, p1, end2));
            }
            const stroke_r = @max(0.85 * cap.scale, side * 0.072);
            const chk_cov = sat(stroke_r - md + 0.55) * sat(cap.fill_amount * 1.4);
            col = mix(col, @splat(1), chk_cov);
        }
        return mix(cap.ground, col, cov);
    }

    fn sample(cap: Cap, p: V, f: Field, size: f32, strength: f32) RGB {
        const edge = 1 - smooth(f.depth / (size * 0.24));
        if (edge <= 0) return cap.at(p);
        const bend = mul(f.n, size * (-cap.refract_ratio) * strength * std.math.pow(f32, edge, 1.6));
        const disp = 0.12 * 0.35 * strength;
        return .{ cap.at(p + mul(bend, 1 + disp))[0], cap.at(p + bend)[1], cap.at(p + mul(bend, 1 - disp))[2] };
    }
};

const ShadeOpts = struct {
    frost: f32 = 0,
    cursor_dir: V = .{ 0.707, -0.707 },
    cursor_mix: f32 = 0,
    light: liquid.LightSample = .{},
    dark: bool = false,
};

const Face = struct {
    area: scene.Rect,
    radius: f32,
    strength: f32,
    opacity: f32,
    opts: ShadeOpts = .{},

    /// Exact port of `engine.ts` lighting model:
    /// top reflection dimming, resting frost blend, 3-band inner shading,
    /// studio + cursor-aimed rim light + Fresnel, press GLOW & LIGHT, and warm bottom caustic.
    fn shade(face: Face, c: *C, dst: []Pixel, width: usize, origin: V, source: anytype) void {
        const half = mul(v(face.area[2], face.area[3]), 0.5);
        const shape = Shape{ .half = half, .radius = face.radius };
        const center = v(face.area[0], face.area[1]) + half;
        const is_rail = @TypeOf(source) == Rail;
        const is_cap = @TypeOf(source) == Cap;
        const is_tab = @TypeOf(source) == Tab;
        const size = 2 * @min(half[0], half[1]);
        const unit_k = @max(0.05, size / 120.0);
        const bevel = @max(2.0, size * (62.0 / 120.0) * (0.42 + 0.58 * face.strength));
        const clear = 1 - sat(face.opts.frost);
        const rim_k: f32 = (if (is_tab) @as(f32, 0.52) else 0.55) * (0.04 + 0.96 * clear);
        const inner_k: f32 = (if (is_tab) @as(f32, 0.065) else 0.10) * clear;
        const top_refl_k: f32 = (if (is_tab) @as(f32, 0.22) else 0.30) * clear;
        const caustic_k: f32 = (if (is_tab) @as(f32, 0.06) else 0.08) * clear;
        const fresnel_k: f32 = 0.34 * clear;
        const rim_w = @max(1.1 * c.scale, unit_k * 1.15);
        const light_dir = face.opts.cursor_dir;
        const lean_mix = sat(face.opts.cursor_mix) * 0.4;
        const has_glow = face.opts.light.glow_alpha > 0.002;
        const has_light = face.opts.light.light_alpha > 0.002;
        const g_pos = v(face.opts.light.glow_x * c.scale, face.opts.light.glow_y * c.scale);
        const g_rad = @max(1.0, face.opts.light.glow_radius * c.scale);
        const l_pos = v(face.opts.light.light_x * c.scale, face.opts.light.light_y * c.scale);
        const l_rad = @max(1.0, face.opts.light.light_radius * c.scale);

        for (dst, 0..) |*pixel, idx| {
            const q = origin + v(num(idx % width) + 0.5, num(idx / width) + 0.5);
            const p = q - center;
            const f = shape.field(p);
            if (f.depth <= -0.5) {
                pixel.* = @splat(0);
                continue;
            }
            var col = if (is_rail)
                source.sample(q, f, size, face.strength)
            else if (is_cap)
                source.sample(q, f, size, face.strength)
            else
                source.sample(p, f);

            const nx = std.math.clamp(p[0] / @max(half[0], 1), -1, 1);
            const ny = std.math.clamp(p[1] / @max(half[1], 1), -1, 1);
            const h = heightAt(f.depth, bevel);
            const depth_norm = sat(1 - h);

            // Top reflection dimming (`engine.ts:1901`).
            const top = (1 - smoothstep(-0.05, 0.75, ny)) * (1 - nx * 0.12) * top_refl_k * 0.6;
            if (top > 0.0005) {
                col = .{ col[0] * dim(1 - top), col[1] * dim(1 - top), col[2] * dim(1 - 0.72 * top) };
            }

            // Frosted resting pill blend (`engine.ts:1906`).
            if (face.opts.frost > 0.002) {
                const pill_white = mix(@splat(1.0), .{ 0.914, 0.922, 0.937 }, sat(ny * 0.5 + 0.5));
                col = mix(col, pill_white, sat(face.opts.frost));
            }

            // 3-band inner shading (`engine.ts:1940-1951`).
            const up = sat(-f.n[1]);
            const down = sat(f.n[1]);
            const right = sat(f.n[0]);
            const left = sat(-f.n[0]);
            if (inner_k > 0.001) {
                const inner_band = smoothstep(bevel * 0.19, bevel * 0.024, f.depth);
                const deep_band = smoothstep(bevel * 0.73, bevel * 0.13, f.depth);
                const hx = (bevel * 0.45 - f.depth) / @max(bevel * 0.26, 1e-3);
                const ring_band = @exp(-hx * hx);
                const shade_mul = dim(1 - inner_band * (up + left * 0.6 + right * 0.3 + down * 0.15) * inner_k * 2.2) *
                    dim(1 - deep_band * left * inner_k * 2.0) *
                    dim(1 - ring_band * (right * 0.9 + up * 0.5 + left * 0.4 + down * 0.3) * inner_k * 1.5);
                col = times(col, shade_mul);
            }

            // Dinggao dual-direction Fresnel rim (`dirA` crisp top-left pure white +
            // `dirB` luminous bottom-right sky/accent caustic) + studio cursor rim light.
            const rim_line = 1 - smoothstep(0, rim_w * 1.6, @abs(f.depth - rim_w * 1.8));
            const ly_norm = p[1] / @max(1, 30.0 * unit_k);
            const fall = @exp(-(ly_norm * ly_norm));
            const studio = right * right * fall * 0.9 + down * down * 0.2 + left * left * 0.55;
            const light_cos = dot2(f.n, light_dir);
            const facing = sat(light_cos);
            const away = sat(-light_cos);
            const aimed = facing * facing * 0.9 + away * away * 0.55;
            const rim_dir = studio + (aimed - studio) * lean_mix;
            const front = right + (facing - right) * lean_mix;
            const back = left + (away - left) * lean_mix;
            const eps = @max(0.75, 1.25 * unit_k);
            const dh = (heightAt(f.depth + eps, bevel) - h) / eps;
            const gmag = @abs(dh) * 42.0 * unit_k;
            const nz = 1.0 / @sqrt(1.0 + gmag * gmag);
            const fresnel = std.math.pow(f32, sat(1 - nz), 6.0);
            const rim_col: RGB = mix(@splat(1.0), @splat(0.74), back * 0.80);
            const rim_add = (rim_line * rim_dir * rim_k + fresnel * front * fresnel_k);
            col = col + times(rim_col, rim_add);

            // Dinggao crisp top-left key specular + bottom-right cyan/accent caustic rim (`motion-segmented-capsule`).
            const edge_t = sat(1 - f.depth / @max(bevel, 1e-3));
            const rim_band = edge_t * edge_t * edge_t;
            const dir_a = sat(dot2(f.n, v(-0.60, -0.80)));
            const dir_b = sat(dot2(f.n, v(0.60, 0.80)));
            const fres_a = std.math.pow(f32, dir_a, 1.45) * rim_band * clear;
            const fres_b = std.math.pow(f32, dir_b, 1.75) * rim_band * clear;
            if (fres_a > 0.002) col = mix(col, .{ 0.99, 0.995, 1.0 }, sat(fres_a * (if (face.opts.dark) @as(f32, 0.58) else 0.82)));
            if (fres_b > 0.002) {
                const caust_rgb = mix(rgb(c.palette.accent_fill), .{ 0.220, 0.741, 0.973 }, 0.42);
                col = col + times(caust_rgb, fres_b * (if (face.opts.dark) @as(f32, 0.42) else 0.48));
            }

            // Top/bottom crisp edge sheen (`faceFinish` accent for tab lens).
            if (is_tab) {
                const vert = @abs(f.n[1]);
                const sheen = vert * vert * vert;
                const lip = 1 - smooth(f.depth / @max(1.1, c.scale * 0.95));
                const shine_a = (0.14 * (1 - smooth(f.depth / (size * 0.18))) + 0.52 * lip) * sheen * (if (face.opts.dark) @as(f32, 0.54) else 0.82);
                col = mix(col, @splat(1.0), sat(shine_a * clear));
            }

            // Press GLOW (`engine.ts:2084`) & LIGHT (`engine.ts:2090`).
            if (has_glow) {
                const gd = (q - g_pos) / @as(V, @splat(g_rad));
                const g = face.opts.light.glow_alpha * @exp(-dot2(gd, gd));
                if (g > 0.002) {
                    const gl = @max(luma(col), 1e-4);
                    const lift = std.math.pow(f32, gl, 1.0 / (1.0 + g)) / gl;
                    col = times(col, @min(lift, 2.2));
                }
            }
            if (has_light) {
                const w_amt = face.opts.light.light_alpha * @max(0, 1 - len2(q - l_pos) / l_rad);
                if (w_amt > 0.001) col = mix(col, @splat(1.0), sat(w_amt));
            }

            // Subtle lower rim caustic (`apple-glass-calendar-lens` warm micro-bounce).
            if (caustic_k > 0.001 and down > 0.01) {
                const caust = smoothstep(0.72, 0.98, depth_norm) * down * caustic_k;
                col = col + times(.{ 1.0, 0.95, 0.90 }, caust);
            }

            pixel.* = pack(col, sat(f.depth + 0.5));
        }
    }
};

const Request = struct {
    target: *scene.Scene,
    start: usize,
    end: ?usize = null,
    clip: usize,
    face: Face,
    zoom: f32 = 1.13,
    track_bounds: ?ctx.Rect = null,
    track_radius: f32 = 0,
};
const Slot = struct {
    handle: u64 = 0,
    width: u32 = 0,
    height: u32 = 0,
    fn release(s: *Slot, r: *R) void {
        if (s.handle != 0) r.resources.drop(s.handle) catch {};
        s.* = .{};
    }
    fn upload(s: *Slot, r: *R, width: u32, height: u32, pixels: []const Pixel) !void {
        const w = std.mem.alignForward(u32, width, 32);
        const h = std.mem.alignForward(u32, height, 16);
        const same = s.width == w and s.height == h;
        if (r.cb == null) try r.begin();
        const fresh = try r.uploadImage(if (same) s.handle else 0, w, h, 2, .{ .x = 0, .y = 0, .w = width, .h = height }, std.mem.sliceAsBytes(pixels), width * 4);
        if (!same) s.release(r);
        s.* = .{ .handle = fresh, .width = w, .height = h };
    }
};

pub const Pass = struct {
    // At most eight simultaneous active lenses/bridges. Slots belong to this UI
    // context (never keyed by row) and retire on the first settled frame.
    slots: [8]Slot = @splat(.{}),
    pending: [8]Request = undefined,
    count: usize = 0,
    used: usize = 0,

    pub fn reset(self: *Pass) void {
        self.count = 0;
        self.used = 0;
    }
    pub fn trim(self: *Pass, r: *R) void {
        for (self.slots[self.used..]) |*slot| slot.release(r);
    }
    fn enabled(c: *C, area: ctx.Rect, lift: f32, opacity: f32) bool {
        return c.renderer != null and lift > 0.028 and opacity > 0.01 and !c.scheduler.reduce_motion and c.palette.glass_level > 0.005 and !ctx.theme.system_high_contrast and !area.intersect(c.layer.clip).isEmpty() and area.w * c.scale <= 1024 and area.h * c.scale <= 256 and area.w * area.h * c.scale * c.scale <= 98304;
    }
    pub fn labelLens(self: *Pass, c: *C, area: ctx.Rect, radius: f32, lift: f32, opacity: f32) void {
        self.labelLensEx(c, area, radius, lift, opacity, 1.13, null, 0, .{});
    }
    pub fn labelLensEx(self: *Pass, c: *C, area: ctx.Rect, radius: f32, lift: f32, opacity: f32, zoom: f32, track_bounds: ?ctx.Rect, track_radius: f32, glow: liquid.LightSample) void {
        if (!enabled(c, area, lift, opacity) or self.count >= self.pending.len) return;
        const cx = area.x + area.w * 0.5;
        const cy = area.y + area.h * 0.5;
        const dx = c.pointer.x - cx;
        const dy = c.pointer.y - cy;
        const dl = @sqrt(dx * dx + dy * dy);
        const has_ptr = c.pointer.x >= 0 and dl > 1;
        self.pending[self.count] = .{
            .target = c.scene,
            .start = c.scene.items.items.len,
            .clip = c.scene.active_clip,
            .zoom = zoom,
            .track_bounds = track_bounds,
            .track_radius = track_radius,
            .face = .{
                .area = c.pixels(area),
                .radius = radius * c.scale,
                .strength = sat(lift),
                .opacity = opacity,
                .opts = .{
                    .frost = 0,
                    .cursor_dir = if (has_ptr) .{ dx / dl, dy / dl } else .{ 0.707, -0.707 },
                    .cursor_mix = if (has_ptr) 0.8 else 0,
                    .light = glow,
                    .dark = c.palette.dark,
                },
            },
        };
        self.count += 1;
        c.island_image_pending = true;
    }
    // A segmented bar knows exactly where its foreground ends. Stop before
    // later workbench text, even if a popover overlaps this control.
    pub fn markInk(self: *Pass, list: *scene.Scene, first: usize) bool {
        if (self.count == 0) return false;
        const req = &self.pending[self.count - 1];
        if (req.target != list or first < req.start) return false;
        req.end = list.items.items.len;
        return true;
    }
    pub fn rail(self: *Pass, c: *C, area: ctx.Rect, lift: f32, opacity: f32, track: Track) !void {
        if (!enabled(c, area, lift, opacity)) return;
        const pc = sat(lift);
        const face = Face{
            .area = c.pixels(area),
            .radius = @min(area.w, area.h) * 0.5 * c.scale,
            .strength = pc,
            .opacity = opacity,
            .opts = .{
                .frost = track.frost_at_rest * (1 - pc),
                .cursor_dir = track.cursor_dir,
                .cursor_mix = track.cursor_mix,
                .light = track.light,
                .dark = c.palette.dark,
            },
        };
        c.island_image_pending = true;
        try self.render(c, c.scene, face, track, null, null, 0, 0, 1.13, null, 0);
    }
    /// Overhanging clear glass cap for active/hovered Checkbox (`controls/Checkbox.tsx`).
    pub fn cap(self: *Pass, c: *C, cap_area: ctx.Rect, well_area: ctx.Rect, well_radius: f32, fill_amount: f32, check_progress: f32, lift: f32, light: liquid.LightSample) !void {
        const strength = @max(0.55, sat(lift));
        if (!enabled(c, cap_area, strength, 1)) return;
        const cx = cap_area.x + cap_area.w * 0.5;
        const cy = cap_area.y + cap_area.h * 0.5;
        const dx = c.pointer.x - cx;
        const dy = c.pointer.y - cy;
        const dl = @sqrt(dx * dx + dy * dy);
        const has_ptr = c.pointer.x >= 0 and dl > 1;
        const face = Face{
            .area = c.pixels(cap_area),
            .radius = well_radius * 1.2 * c.scale,
            .strength = strength,
            .opacity = 1,
            .opts = .{
                .frost = 0,
                .cursor_dir = if (has_ptr) .{ dx / dl, dy / dl } else .{ 0.707, -0.707 },
                .cursor_mix = if (has_ptr) 0.7 else 0,
                .light = light,
                .dark = c.palette.dark,
            },
        };
        const pal = c.palette;
        const ground = if (pal.dark) rgb(pal.panel_opaque) else mix(rgb(pal.panel_opaque), rgb(ctx.theme.hex(0xe5e7ee)), 0.75);
        const cap_data = Cap{
            .well = c.pixels(well_area),
            .well_r = well_radius * c.scale,
            .ground = ground,
            .well_bg = if (pal.dark) mix(ground, @splat(0), 0.25) else mix(ground, @splat(0.86), 0.55),
            .well_border = mix(ground, rgb(pal.border_strong), pal.border_strong[3]),
            .accent0 = rgb(pal.send_grad[0]),
            .accent1 = rgb(pal.send_grad[1]),
            .fill_amount = sat(fill_amount),
            .check_progress = sat(check_progress),
            .scale = c.scale,
        };
        c.island_image_pending = true;
        try self.render(c, c.scene, face, null, cap_data, null, 0, 0, 1, null, 0);
    }

    /// Gooey metaball neck connecting a Select/Dropdown trigger to its live
    /// emerging popup panel (`melt(a, b, k)` + `blobSoft` thread thinning from `engine.ts`).
    /// Only painted while `bridge > 0.02`; retires immediately once snapped.
    pub fn gooeyNeck(self: *Pass, c: *C, trigger: ctx.Rect, panel: ctx.Rect, bridge: f32, trig_r: f32, panel_r: f32) !void {
        if (bridge <= 0.02 or c.renderer == null or c.scheduler.reduce_motion or c.palette.glass_level <= 0.005 or ctx.theme.system_high_contrast) return;
        if (self.used >= self.slots.len) return;
        const above = panel.y + panel.h * 0.5 < trigger.y + trigger.h * 0.5;
        const pad_y: f32 = 16;
        const gap_top = if (above) panel.bottom() - pad_y else trigger.bottom() - pad_y;
        const gap_bot = if (above) trigger.y + pad_y else panel.y + pad_y;
        const band_h = gap_bot - gap_top;
        if (band_h <= 2) return;
        const left = @min(trigger.x, panel.x) - 14;
        const right = @max(trigger.right(), panel.right()) + 14;
        const strip = ctx.rect(left, gap_top, right - left, band_h);
        if (strip.intersect(c.layer.clip).isEmpty()) return;
        const q = c.pixels(strip);
        const origin = v(@floor(q[0]), @floor(q[1]));
        const width: u32 = @intFromFloat(@ceil(q[0] + q[2]) - origin[0]);
        const height: u32 = @intFromFloat(@ceil(q[1] + q[3]) - origin[1]);
        if (width < 4 or height < 4 or width > 1024 or height > 256 or width * height > 98304) return;

        const pixels = try c.temp().alloc(Pixel, width * height);
        const tr_px = c.pixels(trigger);
        const pa_px = c.pixels(panel);
        const tr_half = v(tr_px[2] * 0.5, tr_px[3] * 0.5);
        const pa_half = v(pa_px[2] * 0.5, pa_px[3] * 0.5);
        const tr_c = v(tr_px[0], tr_px[1]) + tr_half;
        const pa_c = v(pa_px[0], pa_px[1]) + pa_half;
        const tr_shape = Shape{ .half = tr_half, .radius = @min(trig_r * c.scale, @min(tr_half[0], tr_half[1])) };
        const pa_shape = Shape{ .half = pa_half, .radius = @min(panel_r * c.scale, @min(pa_half[0], pa_half[1])) };
        const small = 1 - smoothstep(2.0, 2.4, trigger.w / @max(trigger.h, 1));
        const k_dip = (48.0 * (1 - small) + 15.0 * small) * sat(bridge);
        const k_base = @max(1.0, k_dip * c.scale);
        const neck_x = (tr_c[0] + pa_c[0]) * 0.5;
        const neck_span = @max(trigger.w * (0.20 + 0.42 * sat(bridge)), small * trigger.h * (0.60 + 0.60 * sat(bridge))) * c.scale;
        const pal = c.palette;
        const base_col: RGB = if (pal.dark) mix(rgb(pal.panel_opaque), @splat(1), 0.08) else mix(rgb(pal.panel_opaque), @splat(1), 0.78);
        const rim_col: RGB = if (pal.dark) @splat(0.92) else @splat(1.0);
        const hair_col: RGB = if (pal.dark) @splat(0.75) else .{ 0.06, 0.09, 0.14 };
        const fill_a: f32 = (if (pal.dark) @as(f32, 0.72) else 0.88) * sat(bridge * 1.8);
        const edge_feather = 5.0 * c.scale;

        for (pixels, 0..) |*px, idx| {
            const ix = num(idx % width) + 0.5;
            const iy = num(idx / width) + 0.5;
            const p = origin + v(ix, iy);
            const strip_fade = sat(@min(iy, num(height) - iy) / edge_feather) * sat(@min(ix, num(width) - ix) / edge_feather);
            const da = tr_shape.sdf(p - tr_c);
            const db = pa_shape.sdf(p - pa_c);
            const nn = (p[0] - neck_x) / @max(neck_span, 1);
            // Peaked neck falloff from `engine.ts:blobSoft`: thins cleanly into a glistening thread before snapping.
            const k = @max(0.5, k_base * @exp(0.2 - @sqrt(nn * nn + 0.04)));
            const d = melt(da, db, k);
            // Allow the molten neck to softly fuse across the facing hairline borders where both
            // bodies meet (`max(da, db)` small & inside the neck core), while tapering cleanly to 0
            // deeper inside the trigger/panel interiors so labels and rows stay 100% untouched.
            const rim_melt = (1 - smoothstep(0, 1.15, @abs(nn))) * (1 - smoothstep(1.0 * c.scale, 8.0 * c.scale, @max(da, db))) * sat(bridge * 2.2);
            const interior_depth = -@min(da, db);
            const outside_fade = sat((1.8 * c.scale - interior_depth) / (2.4 * c.scale));
            const bridge_mask = @max(outside_fade, rim_melt * sat((3.2 * c.scale - interior_depth) / (2.8 * c.scale))) * strip_fade;
            if (bridge_mask <= 0.001) {
                px.* = @splat(0);
                continue;
            }
            // Soft outer drop shadow along the concave neck silhouette (only outside both shapes).
            if (d >= 0.5) {
                const sh = (1 - smoothstep(0, 5.5 * c.scale, d)) * (if (pal.dark) @as(f32, 0.22) else 0.055) * sat(bridge) * outside_fade * strip_fade;
                px.* = if (sh > 0.002) pack(@splat(0), sh) else @splat(0);
                continue;
            }
            const cov = sat(-d + 0.5) * bridge_mask;
            const eps = @max(1.0, c.scale);
            const dx = melt(tr_shape.sdf(p + v(eps, 0) - tr_c), pa_shape.sdf(p + v(eps, 0) - pa_c), k) - d;
            const dy = melt(tr_shape.sdf(p + v(0, eps) - tr_c), pa_shape.sdf(p + v(0, eps) - pa_c), k) - d;
            const gl = @max(1e-4, @sqrt(dx * dx + dy * dy));
            const nx = dx / gl;
            const depth = @max(0, -d);
            // 1px outer hairline + curved inner bevel specular + subtle concave shading.
            const hair = (1 - smoothstep(0, 1.15 * c.scale, depth)) * (if (pal.dark) @as(f32, 0.20) else 0.10) * outside_fade;
            const bevel = (1 - smoothstep(0.6 * c.scale, 3.4 * c.scale, depth)) * (0.42 + 0.58 * @abs(nx)) * outside_fade;
            const inner_shade = (1 - smoothstep(2.0 * c.scale, 9.0 * c.scale, depth)) * 0.05 * @abs(nx);
            var col = times(base_col, 1 - inner_shade);
            col = mix(col, rim_col, sat(bevel * (if (pal.dark) @as(f32, 0.42) else 0.94)));
            col = mix(col, hair_col, hair);
            const alpha = cov * sat(fill_a + (1 - fill_a) * (bevel * 0.85 + hair));
            px.* = pack(col, alpha);
        }
        const slot = &self.slots[self.used];
        try slot.upload(c.renderer.?, width, height, pixels);
        self.used += 1;
        c.island_image_pending = true;
        try c.scene.image(.{ origin[0], origin[1], num(width), num(height) }, 0, slot.handle, .{ 0, 0, num(width) / num(slot.width), num(height) / num(slot.height) }, c.serial);
    }

    /// Gooey droplet pinch-off bridge for `searchClear` (`dropletOut`/`dropletIn`).
    /// Only painted while separating/merging (`0.04 < out < 0.94`); zero cost at rest.
    pub fn droplet(self: *Pass, c: *C, field_end_x: f32, center_y: f32, drop_cx: f32, drop_r: f32, out: f32, tint: Color) !void {
        if (out <= 0.04 or out >= 0.94 or c.renderer == null or c.scheduler.reduce_motion or c.palette.glass_level <= 0.005 or ctx.theme.system_high_contrast) return;
        if (self.used >= self.slots.len) return;
        const bridge = 4 * out * (1 - out);
        if (bridge <= 0.08) return;
        const left = @min(field_end_x, drop_cx - drop_r) - 6;
        const right = @max(field_end_x, drop_cx + drop_r) + 6;
        const top = center_y - drop_r - 5;
        const area = ctx.rect(left, top, right - left, 2 * (drop_r + 5));
        if (area.intersect(c.layer.clip).isEmpty()) return;
        const q = c.pixels(area);
        const origin = v(@floor(q[0]), @floor(q[1]));
        const width: u32 = @intFromFloat(@ceil(q[0] + q[2]) - origin[0]);
        const height: u32 = @intFromFloat(@ceil(q[1] + q[3]) - origin[1]);
        if (width < 4 or height < 4 or width > 512 or height > 128) return;

        const pixels = try c.temp().alloc(Pixel, width * height);
        const pill_half = v(drop_r * 1.4 * c.scale, drop_r * 0.9 * c.scale);
        const pill_c = v(field_end_x * c.scale - pill_half[0], center_y * c.scale);
        const pill_shape = Shape{ .half = pill_half, .radius = pill_half[1] };
        const dc = v(drop_cx * c.scale, center_y * c.scale);
        const dr = drop_r * c.scale;
        const k = @max(1.0, drop_r * 0.85 * c.scale * bridge);
        const base_col = rgb(tint);
        const pal = c.palette;
        const rim_col: RGB = if (pal.dark) @splat(0.9) else @splat(1.0);

        for (pixels, 0..) |*px, idx| {
            const p = origin + v(num(idx % width) + 0.5, num(idx / width) + 0.5);
            const da = pill_shape.sdf(p - pill_c);
            const db = len2(p - dc) - dr;
            if (da <= -0.5) {
                px.* = @splat(0);
                continue;
            }
            const d = melt(da, db, k);
            const cov = sat(-d + 0.5);
            if (cov <= 0.001) {
                px.* = @splat(0);
                continue;
            }
            const rim = 1 - smoothstep(0, 1.8 * c.scale, -d);
            const col = mix(base_col, rim_col, rim * (if (pal.dark) @as(f32, 0.45) else 0.82));
            px.* = pack(col, cov * sat(tint[3] * 1.2 + rim * 0.45) * bridge);
        }
        const slot = &self.slots[self.used];
        try slot.upload(c.renderer.?, width, height, pixels);
        self.used += 1;
        c.island_image_pending = true;
        try c.scene.image(.{ origin[0], origin[1], num(width), num(height) }, 0, slot.handle, .{ 0, 0, num(width) / num(slot.width), num(height) / num(slot.height) }, c.serial);
    }

    // Children have independent draw lists. Resolve only the current list, with
    // its own clip, before it is posed, appended or covered by another overlay.
    pub fn resolve(self: *Pass, c: *C, list: *scene.Scene) !void {
        for (self.pending[0..self.count]) |request| {
            if (request.target != list or request.start >= list.items.items.len) continue;
            const saved = list.active_clip;
            list.active_clip = request.clip;
            defer list.active_clip = saved;
            try self.render(c, list, request.face, null, null, null, request.start, @min(request.end orelse list.items.items.len, list.items.items.len), request.zoom, request.track_bounds, request.track_radius);
        }
    }

    fn render(self: *Pass, c: *C, list: *scene.Scene, face: Face, track: ?Track, cap_opt: ?Cap, _: ?void, start: usize, end: usize, zoom: f32, track_bounds: ?ctx.Rect, track_radius: f32) !void {
        if (self.used >= self.slots.len) return;
        const a = face.area;
        const origin = v(@floor(a[0]), @floor(a[1]));
        const width: u32 = @intFromFloat(@ceil(a[0] + a[2]) - origin[0]);
        const height: u32 = @intFromFloat(@ceil(a[1] + a[3]) - origin[1]);
        if (width < 3 or height < 3) return;
        const pixels = try c.temp().alloc(Pixel, width * height);
        const ground = if (c.palette.dark) rgb(c.palette.panel_opaque) else mix(rgb(c.palette.panel_opaque), rgb(ctx.theme.hex(0xe5e7ee)), 0.75);
        if (track) |t| {
            const rail_data = Rail{
                .area = c.pixels(t.area),
                .fill = c.pixels(t.fill),
                .idle = mix(ground, rgb(t.idle), t.idle[3]),
                .active = mix(ground, rgb(t.active), t.active[3]),
                .ground = ground,
                .scale = c.scale,
                .detent = if (t.detent) |x| x * c.scale else null,
                .refract_ratio = t.refract_ratio,
            };
            face.shade(c, pixels, width, origin, rail_data);
        } else if (cap_opt) |cap_data| {
            face.shade(c, pixels, width, origin, cap_data);
        } else {
            const half = mul(v(a[2], a[3]), 0.5);
            const size = @min(a[2], a[3]);
            const pad: usize = @intFromFloat(@ceil(size * 0.14) + 2);
            const w = width + 2 * pad;
            const h = height + 2 * pad;
            const plane_origin = origin - v(num(pad), num(pad));
            const center = v(a[0], a[1]) + half - plane_origin;
            const back = Plane{ .buf = try c.temp().alloc(Pixel, w * h), .w = w, .h = h, .center = center };
            const front = Plane{ .buf = try c.temp().alloc(Pixel, w * h), .w = w, .h = h, .center = center };
            @memset(front.buf, @splat(0));
            const any_ink = front.inkAlpha(c, list, start, end, plane_origin);
            if (!any_ink and track_bounds == null) return;

            // Paint the real recessed track & hairline rim into `back` so the track edge visibly refracts around the lens rim!
            const base = if (c.palette.dark) mix(ground, rgb(c.palette.text), 0.065) else mix(ground, @splat(1), 0.48);
            if (track_bounds) |tb| {
                const trk = @import("glass.zig").choiceTrackColors(c.palette);
                const tr_bg = mix(ground, rgb(trk.bg), trk.bg[3]);
                const tr_rim = mix(tr_bg, rgb(trk.rim), trk.rim[3]);
                const tb_px = c.pixels(tb);
                const tb_half = v(tb_px[2] * 0.5, tb_px[3] * 0.5);
                const tb_c = v(tb_px[0], tb_px[1]) + tb_half;
                const tb_shape = Shape{ .half = tb_half, .radius = track_radius * c.scale };
                for (back.buf, 0..) |*bp, bidx| {
                    const p = plane_origin + v(num(bidx % w) + 0.5, num(bidx / w) + 0.5);
                    const d = tb_shape.sdf(p - tb_c);
                    const inside = sat(-d + 0.5);
                    const rim_w = sat(1 - @abs(d + c.scale * 0.5) / @max(0.9, c.scale * 0.9));
                    var col = mix(base, tr_bg, inside);
                    col = mix(col, tr_rim, rim_w);
                    bp.* = pack(col, 1);
                }
            } else {
                @memset(back.buf, pack(base, 1));
            }
            const tab = Tab{
                .shape = .{ .half = half, .radius = face.radius },
                .plane = back,
                .front = front,
                .size = size,
                .strength = face.strength,
                .zoom = zoom,
                .dark = c.palette.dark,
            };
            face.shade(c, pixels, width, origin, tab);
        }
        const slot = &self.slots[self.used];
        try slot.upload(c.renderer.?, width, height, pixels);
        self.used += 1;
        try list.image(.{ origin[0], origin[1], num(width), num(height) }, 0, slot.handle, .{ 0, 0, num(width) / num(slot.width), num(height) / num(slot.height) }, c.serial);
        list.items.items[list.items.items.len - 1].i.params[3] = smooth(face.strength * 1.6) * sat(face.opacity);
    }
};

test "refraction lifts a real rail into the curved rim and leaves its middle straight" {
    const rail = Rail{ .area = .{ 0, 17, 180, 6 }, .fill = .{ 0, 17, 92, 6 }, .ground = @splat(1), .idle = @splat(0.8), .active = .{ 0, 0.35, 1 }, .scale = 1, .detent = null };
    const shape = Shape{ .half = .{ 40, 20 }, .radius = 20 };
    const center = v(80, 20);
    const p = v(-38.6, -6);
    try std.testing.expect(rail.at(center + p)[0] > 0.9);
    const lens = rail.sample(center + p, shape.field(p), 40, 1);
    try std.testing.expect(lens[0] < 0.25 and lens[2] > 0.9);
    try std.testing.expectEqual(rail.active, rail.sample(center, shape.field(v(0, 0)), 40, 1));
    try std.testing.expectEqual(rail.at(center + p), rail.sample(center + p, shape.field(p), 40, 0));
}

test "a monochrome stroke splits into spectral samples only near a raised tab rim" {
    var data: [96 * 56]Pixel = @splat(@splat(255));
    for (12..44) |y| for (13..31) |x| {
        if (y % 6 < 3) data[y * 96 + x] = .{ 0, 0, 0, 255 };
    };
    const tab = Tab{ .plane = .{ .buf = &data, .w = 96, .h = 56, .center = v(48, 28) }, .shape = .{ .half = v(40, 20), .radius = 20 }, .size = 40, .strength = 1 };
    var max_spread: f32 = 0;
    for (0..20) |row| for (0..12) |col| {
        const p = v(num(col) - 39.5, num(row) - 9.5);
        const field = tab.shape.field(p);
        if (field.depth < 0) continue;
        const pixel = tab.sample(p, field);
        max_spread = @max(max_spread, @abs(pixel[0] - pixel[2]));
        if (field.depth >= 10) try std.testing.expectEqual(pixel[0], pixel[2]);
    };
    try std.testing.expect(max_spread > 0.24);
    @memset(&data, @splat(255));
    const left = v(-38, 0);
    try std.testing.expectEqual(@as(RGB, @splat(1)), tab.sample(left, tab.shape.field(left)));
}

test "checkbox cap refracts recessed well and progressive checkmark stroke" {
    const cap_shape = Shape{ .half = v(12, 12), .radius = 5 };
    const cap_data = Cap{
        .well = .{ 4, 4, 16, 16 },
        .well_r = 4,
        .ground = @splat(0.95),
        .well_bg = @splat(0.85),
        .well_border = @splat(0.6),
        .accent0 = .{ 0.1, 0.45, 0.95 },
        .accent1 = .{ 0.15, 0.55, 1.0 },
        .fill_amount = 1,
        .check_progress = 1,
        .scale = 1,
    };
    const center = v(12, 12);
    // Center of checked box hits the white checkmark stroke or accent fill.
    const mid = cap_data.sample(center + v(-1.2, 2.8), cap_shape.field(v(-1.2, 2.8)), 24, 1);
    try std.testing.expect(mid[0] > 0.8 and mid[1] > 0.8 and mid[2] > 0.8);
    // Unchecked progress=0 draws pure accent fill with no white stroke.
    var no_check = cap_data;
    no_check.check_progress = 0;
    const mid_off = no_check.sample(center + v(-1.2, 2.8), cap_shape.field(v(-1.2, 2.8)), 24, 1);
    try std.testing.expect(mid_off[2] > mid_off[0] + 0.5);
}

test "native controls publish the ink and grip on separate textures, retire both at rest" {
    if (comptime !@hasDecl(R, "supports_ca_layers")) return error.SkipZigTest;
    const t = std.testing;
    const r = try R.open(null, 640, 260, 2);
    defer r.close();
    const c = try C.init(t.allocator, r);
    defer c.deinit();
    const ui = @import("widgets.zig");
    var handles: [2]u64 = @splat(0);
    var value: f32 = 0.32;
    for (0..35) |frame| {
        if (frame == 1) try c.feed(.{ .down = .{ .x = 140, .y = 95 } });
        if (frame == 7) try c.feed(.{ .up = .{ .x = 140, .y = 95 } });
        try c.beginFrame(640, 260, 2, num(frame) * 0.05);
        _ = try ui.tabs(c, 456, ctx.rect(12, 10, 296, 42), &.{ .{ .icon = .folder, .label = "Files" }, .{ .icon = .settings, .label = "Settings" }, .{ .icon = .terminal, .label = "Terminal" } }, if (frame == 0) 0 else 1, .horizontal);
        value = (try ui.slider(c, 457, ctx.rect(12, 80, 286, 30), value, .{ .show_value = false })).value;
        _ = try c.finishFrame(false);
        if (frame == 3) {
            try t.expectEqual(2, c.refraction.used);
            for (&handles, c.refraction.slots[0..2]) |*handle, slot| {
                handle.* = slot.handle;
                try t.expect(r.resources.textures.contains(slot.handle));
            }
            try t.expect(handles[0] != handles[1]);
        }
    }
    try t.expectEqual(0, c.refraction.used);
    for (handles) |handle| try t.expect(!r.resources.textures.contains(handle));
    try t.expect(!c.needsFrame());
}
