//! Complete, pure-Zig NEON/SIMD CPU rasterizer for 100% of Kephal's DrawList ABI.
//! Thread-safe across disjoint target tiles so frames parallelize cleanly on Apple Silicon
//! P-cores via libdispatch.
const std = @import("std");
const draw = @import("draw_types.zig");
const surface = @import("ca_surface.zig");

pub const Box = draw.Scissor;
pub const List = draw.DrawList;
pub const Batch = draw.DrawBatch;
pub const Instance = draw.Instance;
pub const Backdrop = draw.Backdrop;
pub const FilterPass = draw.FilterPass;
pub const SampleRegion = draw.SampleRegion;
pub const Pixel = surface.Pixel;
pub const Image = surface.Image;
pub const Color = @Vector(4, f32);
pub const Rect = [4]f32;

pub const Blend = enum(u8) { over, hole, copy };

pub const TextureFormat = enum(u8) { r8 = 0, rg8 = 1, rgba8 = 2, bgra8 = 3 };

/// Lightweight read-only view of a locked `TileGrid`, enabling zero-copy direct tile
/// reads in `paintImage` and NEON 4x4 block downsampling in `computeBackdropBlurFast`.
pub const TileSource = struct {
    pub const Kind = enum(u8) { empty = 0, solid = 1, surface = 2 };
    pub const Entry = struct {
        kind: Kind = .empty,
        coarse: bool = false,
        solid: Pixel = .{ 0, 0, 0, 0 },
        im: Image = .{ .base = undefined, .stride = 0, .w = 0, .h = 0 },
    };

    w: u32 = 0,
    h: u32 = 0,
    cols: u32 = 0,
    tile_size: u32 = 256,
    entries: []const Entry = &.{},

    pub inline fn empty(self: TileSource) bool {
        return self.w == 0 or self.h == 0 or self.entries.len == 0;
    }

    pub inline fn entryAt(self: TileSource, col: u32, row: u32) *const Entry {
        return &self.entries[@as(usize, row) * self.cols + col];
    }

    pub inline fn readPixel(self: TileSource, x: u32, y: u32) Pixel {
        if (self.empty()) return .{ 0, 0, 0, 0 };
        const cx = @min(x, self.w - 1);
        const cy = @min(y, self.h - 1);
        const col = cx / self.tile_size;
        const row = cy / self.tile_size;
        const e = self.entryAt(col, row);
        return switch (e.kind) {
            .empty => .{ 0, 0, 0, 0 },
            .solid => e.solid,
            .surface => blk: {
                if (e.im.w == 0 or e.im.h == 0) break :blk .{ 0, 0, 0, 0 };
                const lx = cx - col * self.tile_size;
                const ly = cy - row * self.tile_size;
                if (!e.coarse) break :blk e.im.row(ly)[lx];
                const tw = @min(self.tile_size, self.w - col * self.tile_size);
                const th = @min(self.tile_size, self.h - row * self.tile_size);
                break :blk sampleCoarseEntry(e.im, lx, ly, tw, th);
            },
        };
    }

    inline fn sampleCoarseEntry(im: Image, lx: u32, ly: u32, tw: u32, th: u32) Pixel {
        const u = (num(lx) + 0.5) * num(im.w) / num(tw) - 0.5;
        const v = (num(ly) + 0.5) * num(im.h) / num(th) - 0.5;
        const fx = std.math.clamp(u, 0, num(im.w - 1));
        const fy = std.math.clamp(v, 0, num(im.h - 1));
        const x0: u32 = @intFromFloat(fx);
        const y0: u32 = @intFromFloat(fy);
        const x1 = @min(x0 + 1, im.w - 1);
        const y1 = @min(y0 + 1, im.h - 1);
        const dx = splat(fx - num(x0));
        const dy = splat(fy - num(y0));
        const p00: Color = @floatFromInt(im.row(y0)[x0]);
        const p10: Color = @floatFromInt(im.row(y0)[x1]);
        const p01: Color = @floatFromInt(im.row(y1)[x0]);
        const p11: Color = @floatFromInt(im.row(y1)[x1]);
        const top = p00 + (p10 - p00) * dx;
        const bot = p01 + (p11 - p01) * dx;
        return pixel(top + (bot - top) * dy);
    }
};

/// Read-only view of any CPU-accessible texture, canvas, or locked tile grid.
pub const TextureView = struct {
    data: []const u8 = &.{},
    w: u32 = 0,
    h: u32 = 0,
    stride: usize = 0, // bytes per row
    format: TextureFormat = .bgra8,
    tile_src: ?TileSource = null,

    pub fn empty(self: TextureView) bool {
        if (self.tile_src) |ts| return ts.empty();
        return self.data.len == 0 or self.w == 0 or self.h == 0;
    }

    pub inline fn pixelAt(self: TextureView, x: u32, y: u32) Color {
        if (self.tile_src) |ts| {
            const p = ts.readPixel(x, y);
            return Color{ num(p[0]), num(p[1]), num(p[2]), num(p[3]) } * splat(1.0 / 255.0);
        }
        const cx = @min(x, self.w - 1);
        const cy = @min(y, self.h - 1);
        const off = @as(usize, cy) * self.stride;
        return switch (self.format) {
            .bgra8 => blk: {
                const p = self.data[off + @as(usize, cx) * 4 ..][0..4];
                break :blk Color{ num(p[0]), num(p[1]), num(p[2]), num(p[3]) } * splat(1.0 / 255.0);
            },
            .rgba8 => blk: {
                const p = self.data[off + @as(usize, cx) * 4 ..][0..4];
                break :blk Color{ num(p[2]), num(p[1]), num(p[0]), num(p[3]) } * splat(1.0 / 255.0);
            },
            .r8 => blk: {
                const v = num(self.data[off + cx]) * (1.0 / 255.0);
                break :blk Color{ v, v, v, v };
            },
            .rg8 => blk: {
                const p = self.data[off + @as(usize, cx) * 2 ..][0..2];
                break :blk Color{ num(p[0]) * (1.0 / 255.0), num(p[1]) * (1.0 / 255.0), 0, 1 };
            },
        };
    }

    pub inline fn rawPixelBGRA(self: TextureView, x: u32, y: u32) Pixel {
        if (self.tile_src) |ts| return ts.readPixel(x, y);
        const cx = @min(x, self.w - 1);
        const cy = @min(y, self.h - 1);
        const off = @as(usize, cy) * self.stride;
        return switch (self.format) {
            .bgra8 => self.data[off + @as(usize, cx) * 4 ..][0..4].*,
            .rgba8 => blk: {
                const p = self.data[off + @as(usize, cx) * 4 ..][0..4];
                break :blk .{ p[2], p[1], p[0], p[3] };
            },
            .r8 => blk: {
                const v = self.data[off + cx];
                break :blk .{ v, v, v, v };
            },
            .rg8 => blk: {
                const p = self.data[off + @as(usize, cx) * 2 ..][0..2];
                break :blk .{ p[0], p[1], 0, 255 };
            },
        };
    }

    pub inline fn alphaAt(self: TextureView, x: u32, y: u32) f32 {
        const cx = @min(x, self.w - 1);
        const cy = @min(y, self.h - 1);
        const off = @as(usize, cy) * self.stride;
        return switch (self.format) {
            .r8 => num(self.data[off + cx]) * (1.0 / 255.0),
            .bgra8, .rgba8 => num(self.data[off + @as(usize, cx) * 4 + 3]) * (1.0 / 255.0),
            .rg8 => 1.0,
        };
    }

    pub fn sampleBilinear(self: TextureView, u: f32, v: f32) Color {
        if (self.empty()) return @splat(0);
        const sx = std.math.clamp(u * num(self.w) - 0.5, 0, num(self.w - 1));
        const sy = std.math.clamp(v * num(self.h) - 0.5, 0, num(self.h - 1));
        const x0: u32 = @intFromFloat(sx);
        const y0: u32 = @intFromFloat(sy);
        const x1 = @min(x0 + 1, self.w - 1);
        const y1 = @min(y0 + 1, self.h - 1);
        const dx = splat(sx - num(x0));
        const dy = splat(sy - num(y0));
        const top = self.pixelAt(x0, y0) * (splat(1) - dx) + self.pixelAt(x1, y0) * dx;
        const bot = self.pixelAt(x0, y1) * (splat(1) - dx) + self.pixelAt(x1, y1) * dx;
        return top + (bot - top) * dy;
    }

    pub fn sampleAlphaBilinear(self: TextureView, u: f32, v: f32) f32 {
        if (self.empty()) return 1.0;
        if (u < 0 or u > 1 or v < 0 or v > 1) return 0.0;
        const sx = std.math.clamp(u * num(self.w) - 0.5, 0, num(self.w - 1));
        const sy = std.math.clamp(v * num(self.h) - 0.5, 0, num(self.h - 1));
        const x0: u32 = @intFromFloat(sx);
        const y0: u32 = @intFromFloat(sy);
        const x1 = @min(x0 + 1, self.w - 1);
        const y1 = @min(y0 + 1, self.h - 1);
        const dx = sx - num(x0);
        const dy = sy - num(y0);
        const top = self.alphaAt(x0, y0) * (1 - dx) + self.alphaAt(x1, y0) * dx;
        const bot = self.alphaAt(x0, y1) * (1 - dx) + self.alphaAt(x1, y1) * dx;
        return top + (bot - top) * dy;
    }

    pub fn sampleClamped(self: TextureView, u_in: f32, v_in: f32, uv_bounds: Rect, crisp: bool, du: f32, dv: f32) Color {
        if (self.empty()) return @splat(0);
        const fw = num(self.w);
        const fh = num(self.h);
        const min_u = @min(uv_bounds[0], uv_bounds[2]);
        const min_v = @min(uv_bounds[1], uv_bounds[3]);
        const max_u = @max(uv_bounds[0], uv_bounds[2]);
        const max_v = @max(uv_bounds[1], uv_bounds[3]);
        var u = u_in;
        var v = v_in;
        if (crisp) {
            const tx = u * fw - 0.5;
            const ty = v * fh - 0.5;
            const fx = @floor(tx);
            const fy = @floor(ty);
            const sx = std.math.clamp(((tx - fx) - 0.5) / std.math.clamp(du * fw, 1e-5, 1.0) + 0.5, 0.0, 1.0);
            const sy = std.math.clamp(((ty - fy) - 0.5) / std.math.clamp(dv * fh, 1e-5, 1.0) + 0.5, 0.0, 1.0);
            u = (fx + sx + 0.5) / fw;
            v = (fy + sy + 0.5) / fh;
        }
        const hx = 0.5 / fw;
        const hy = 0.5 / fh;
        const lo_u = @min(min_u + hx, max_u);
        const hi_u = @max(max_u - hx, lo_u);
        const lo_v = @min(min_v + hy, max_v);
        const hi_v = @max(max_v - hy, lo_v);
        return self.sampleBilinear(std.math.clamp(u, lo_u, hi_u), std.math.clamp(v, lo_v, hi_v));
    }
};

/// Callback context for resolving renderer-owned handles and backdrop samples.
pub const Resolver = struct {
    ctx: *const anyopaque,
    texture: *const fn (*const anyopaque, u64) TextureView,
    backdrop: *const fn (*const anyopaque, usize) TextureView,
    /// Optional direct read from the renderer's base tile grid / scroll ring
    /// when sampling a live backdrop without materializing a full-screen copy.
    backdrop_pixel: ?*const fn (*const anyopaque, i32, i32) Pixel = null,

    pub inline fn getTexture(self: Resolver, handle: u64) TextureView {
        if (handle == 0) return .{};
        return self.texture(self.ctx, handle);
    }
    pub inline fn getBackdrop(self: Resolver, batch_index: usize) TextureView {
        return self.backdrop(self.ctx, batch_index);
    }
};

/// Render destination in DrawList coordinates. `(ox, oy)` is the top-left world
/// coordinate corresponding to `im.base[0]`, enabling zero-copy tile rendering.
pub const Target = struct {
    im: Image,
    ox: i32 = 0,
    oy: i32 = 0,

    pub inline fn bounds(t: Target) Box {
        return .{
            .left = t.ox,
            .top = t.oy,
            .right = t.ox + @as(i32, @intCast(t.im.w)),
            .bottom = t.oy + @as(i32, @intCast(t.im.h)),
        };
    }

    pub inline fn rowSlice(t: Target, world_y: i32) []Pixel {
        const ly: usize = @intCast(world_y - t.oy);
        return t.im.base[ly * t.im.stride ..][0..t.im.w];
    }

    pub inline fn pixelPtr(t: Target, world_x: i32, world_y: i32) *Pixel {
        const ly: usize = @intCast(world_y - t.oy);
        const lx: usize = @intCast(world_x - t.ox);
        return &t.im.base[ly * t.im.stride + lx];
    }

    pub fn clear(t: Target, area: Box, p: Pixel) void {
        const hit = area.intersect(t.bounds());
        if (hit.empty()) return;
        const l: usize = @intCast(hit.left - t.ox);
        const r: usize = @intCast(hit.right - t.ox);
        var y = hit.top;
        while (y < hit.bottom) : (y += 1) {
            @memset(t.rowSlice(y)[l..r], p);
        }
    }
};

pub inline fn num(v: anytype) f32 {
    return @floatFromInt(v);
}
pub inline fn splat(x: f32) Color {
    return @splat(x);
}
pub inline fn unit(x: f32) f32 {
    return @min(1.0, @max(0.0, x));
}
pub inline fn pixel(c: Color) Pixel {
    return @intFromFloat(@min(splat(255), @max(splat(0), c + splat(0.5))));
}
pub inline fn pixelFromUnit(c: Color) Pixel {
    return pixel(c * splat(255));
}
/// Convert straight RGBA [0..1] to premultiplied BGRA [0..1].
pub inline fn premul(c: Rect) Color {
    return Color{ c[2], c[1], c[0], 1.0 } * splat(c[3]);
}
pub inline fn clearPixel(rgba: Rect) Pixel {
    return pixel(Color{ rgba[2], rgba[1], rgba[0], rgba[3] } * splat(255));
}

pub inline fn blendPixel(dst: *Pixel, ink: Color, comptime mode: Blend) void {
    switch (mode) {
        .over => {
            if (ink[3] <= 0) return;
            if (ink[3] >= 0.9999) {
                dst.* = pixel(ink * splat(255));
                return;
            }
            const bg: Color = @floatFromInt(dst.*);
            dst.* = pixel(ink * splat(255) + bg * splat(1.0 - ink[3]));
        },
        .hole => {
            if (ink[3] <= 0) return;
            if (ink[3] >= 0.9999) {
                dst.* = @splat(0);
                return;
            }
            const bg: Color = @floatFromInt(dst.*);
            dst.* = pixel(bg * splat(1.0 - ink[3]));
        },
        .copy => {
            dst.* = pixel(ink * splat(255));
        },
    }
}

fn blendRun(line: []Pixel, ink: Color, comptime mode: Blend) void {
    switch (mode) {
        .copy => {
            @memset(line, pixel(ink * splat(255)));
            return;
        },
        .hole => {
            if (ink[3] <= 0) return;
            if (ink[3] >= 0.9999) {
                @memset(line, @splat(0));
                return;
            }
            const Wide = @Vector(16, f32);
            const Byte = @Vector(16, u8);
            const inv: Wide = @splat(1.0 - ink[3]);
            var pos: usize = 0;
            while (pos + 4 <= line.len) : (pos += 4) {
                const dst = line[pos..][0..4];
                const bg: Wide = @floatFromInt(@as(Byte, @bitCast(dst.*)));
                const out = bg * inv + @as(Wide, @splat(0.5));
                dst.* = @bitCast(@as(Byte, @intFromFloat(@min(@as(Wide, @splat(255)), @max(@as(Wide, @splat(0)), out)))));
            }
            for (line[pos..]) |*dst| blendPixel(dst, ink, .hole);
            return;
        },
        .over => {
            if (ink[3] <= 0) return;
            const color = ink * splat(255);
            if (ink[3] >= 0.9999) {
                @memset(line, pixel(color));
                return;
            }
            const Wide = @Vector(16, f32);
            const Byte = @Vector(16, u8);
            const fg: Wide = @bitCast([4]Color{ color, color, color, color });
            const inv: Wide = @splat(1.0 - ink[3]);
            var pos: usize = 0;
            while (pos + 4 <= line.len) : (pos += 4) {
                const dst = line[pos..][0..4];
                const bg: Wide = @floatFromInt(@as(Byte, @bitCast(dst.*)));
                const out = fg + bg * inv + @as(Wide, @splat(0.5));
                dst.* = @bitCast(@as(Byte, @intFromFloat(@min(@as(Wide, @splat(255)), @max(@as(Wide, @splat(0)), out)))));
            }
            for (line[pos..]) |*dst| blendPixel(dst, ink, .over);
        },
    }
}

// ── Exact Corner & Continuous Squircle Geometry ────

const ContCorner = struct { r: f32, e: f32, eff: f32, cx: f32, cy: f32 };

fn contCorner(r: f32, rh: f32, rv: f32, w: f32, h: f32) ContCorner {
    const e = 1.5286649465560913 * r;
    const cx = std.math.clamp((1.5286649465560913 - w / @max(r + rh, 1e-6)) / 0.5286650061607361, 0.0, 1.0);
    const cy = std.math.clamp((1.5286649465560913 - h / @max(r + rv, 1e-6)) / 0.5286650061607361, 0.0, 1.0);
    return .{ .r = r, .e = e, .eff = e + (r - e) * @max(cx, cy), .cx = cx, .cy = cy };
}

fn contDist(c: ContCorner, u: f32, v: f32) f32 {
    const ax = @max(0.0, 1.0 - u / c.e);
    const ay = @max(0.0, 1.0 - v / c.e);
    const l = @sqrt(ax * ax + ay * ay);
    const hi = @max(ax, ay);
    const rho = if (hi > 0.0) @min(@min(ax, ay) / hi, 1.0) else 0.0;
    const p = ((((-0.926054 * rho + 3.15601) * rho - 3.64122) * rho + 1.26803) * rho) + 0.268531;
    const f1 = (l + 1.0) - (1.0 / (1.0 - rho * rho * @min(l, 1.0) * p));
    const sx = @max(0.0, ax * 1.5286649465560913 - 0.5286650061607361);
    const sy = @max(0.0, ay * 1.5286649465560913 - 0.5286650061607361);
    const f2 = @sqrt(sx * sx + sy * sy) * 0.6541659832000732 + 0.34583398699760437;
    const s: f32 = if (ay > ax) 1.0 else -1.0;
    const w = std.math.clamp((0.5 - s) + s * rho, 0.0, 1.0);
    const fx = f1 + (f2 - f1) * c.cx;
    const fy = f1 + (f2 - f1) * c.cy;
    return @min(@max(c.eff - u, c.eff - v), 0.0) + c.e * ((fx + (fy - fx) * w) - 1.0);
}

fn contValue(px: f32, py: f32, q: Rect, cs: [4]ContCorner, curved: *bool) f32 {
    const dx0 = px - q[0];
    const dy0 = py - q[1];
    const dx1 = q[0] + q[2] - px;
    const dy1 = q[1] + q[3] - py;
    const us = [4]f32{ dx0, dx1, dx1, dx0 };
    const vs = [4]f32{ dy0, dy0, dy1, dy1 };
    var val = @max(@max(-dx0, -dy0), @max(-dx1, -dy1));
    curved.* = false;
    for (0..4) |idx| {
        if (cs[idx].r > 0.0 and us[idx] < cs[idx].e and vs[idx] < cs[idx].e) {
            val = @max(val, contDist(cs[idx], us[idx], vs[idx]));
            curved.* = true;
        }
    }
    return val;
}

fn contCornersFor(q: Rect, r_abs: Rect) [4]ContCorner {
    return .{
        contCorner(r_abs[0], r_abs[1], r_abs[3], q[2], q[3]),
        contCorner(r_abs[1], r_abs[0], r_abs[2], q[2], q[3]),
        contCorner(r_abs[2], r_abs[3], r_abs[1], q[2], q[3]),
        contCorner(r_abs[3], r_abs[2], r_abs[0], q[2], q[3]),
    };
}

inline fn cornerRadius(x: f32, y: f32, q: Rect, radii: Rect) f32 {
    const right = x - q[0] >= q[2] * 0.5;
    if (y - q[1] < q[3] * 0.5) return if (right) radii[1] else radii[0];
    return if (right) radii[2] else radii[3];
}

inline fn sdRoundRect(x: f32, y: f32, q: Rect, radii: Rect) f32 {
    const hw = q[2] * 0.5;
    const hh = q[3] * 0.5;
    const r = cornerRadius(x, y, q, radii);
    const ax = @abs(x - q[0] - hw) - hw + r;
    const ay = @abs(y - q[1] - hh) - hh + r;
    return (if (ax > 0 and ay > 0) @sqrt(ax * ax + ay * ay) else @max(ax, ay)) - r;
}

inline fn areaCoverage(x: f32, y: f32, q: Rect) f32 {
    const w = @min(q[0] + q[2], x + 0.5) - @max(q[0], x - 0.5);
    const h = @min(q[1] + q[3], y + 0.5) - @max(q[1], y - 0.5);
    return unit(w) * unit(h);
}

inline fn hasContinuousCorners(r: Rect) bool {
    return r[0] < 0 or r[1] < 0 or r[2] < 0 or r[3] < 0;
}

/// Safe inset distance beyond which a rectangle's corners (standard circular or Apple
/// continuous squircle) have zero influence and coverage reduces to axis-aligned edges.
inline fn cornerMargin(r: Rect) f32 {
    const m = maxAbs4(r);
    if (m <= 0.0) return 1.0;
    return if (hasContinuousCorners(r)) m * 1.528665 + 1.0 else m + 1.0;
}

/// Precomputed corner parameters for a rectangle so `contCornersFor` is never
/// recomputed per pixel.
const PreRect = struct {
    continuous: bool = false,
    cs: [4]ContCorner = undefined,

    inline fn init(q: Rect, radii: Rect) PreRect {
        if (!hasContinuousCorners(radii)) return .{ .continuous = false };
        const r_abs = Rect{ @abs(radii[0]), @abs(radii[1]), @abs(radii[2]), @abs(radii[3]) };
        return .{ .continuous = true, .cs = contCornersFor(q, r_abs) };
    }

    inline fn coverage(self: PreRect, x: f32, y: f32, q: Rect, radii: Rect) f32 {
        if (!self.continuous) {
            const r = cornerRadius(x, y, q, radii);
            if (r <= 0.0) return areaCoverage(x, y, q);
            return unit(0.5 - sdRoundRect(x, y, q, radii));
        }
        var curved = false;
        const d = contValue(x, y, q, self.cs, &curved);
        if (!curved) return areaCoverage(x, y, q);
        if (@abs(d) > 2.0) return if (d < 0.0) 1.0 else 0.0;
        var ign = false;
        const dx = contValue(x + 0.0625, y, q, self.cs, &ign);
        const dy = contValue(x, y + 0.0625, q, self.cs, &ign);
        return unit(0.5 - (d * 0.0625) / @max(@abs(dx - d) + @abs(dy - d), 1e-6));
    }
};

/// Returns `[safe_left, safe_right]` within `[left, right]` where `clipOpacity(i, x, y)`
/// is guaranteed equal to `i.params[3]` (clip coverage == 1.0). Works for both standard
/// rounded clips and Apple continuous squircle clips.
inline fn clipRowSafeSpan(i: *const Instance, y: f32, left: i32, right: i32) ?[2]i32 {
    const mode = i.transform1[3];
    if (mode > 2.5) return .{ left, right };
    if (mode >= 0.5) return null; // clip_mask texture
    const cl = i.clip;
    if (y < cl[1] + 0.5 or y > cl[1] + cl[3] - 0.5) return null;
    const cm = cornerMargin(i.clip_radii);
    const xm = if (y >= cl[1] + cm and y <= cl[1] + cl[3] - cm) @as(f32, 1.0) else cm;
    const sl: i32 = @intFromFloat(@max(num(left), @ceil(cl[0] + xm)));
    const sr: i32 = @intFromFloat(@min(num(right), @floor(cl[0] + cl[2] - xm)));
    if (sl >= sr) return null;
    return .{ sl, sr };
}

fn localSdf(x: f32, y: f32, q: Rect, radii: Rect) f32 {
    if (!hasContinuousCorners(radii)) return sdRoundRect(x, y, q, radii);
    const r_abs = Rect{ @abs(radii[0]), @abs(radii[1]), @abs(radii[2]), @abs(radii[3]) };
    const cs = contCornersFor(q, r_abs);
    var curved = false;
    return contValue(x, y, q, cs, &curved);
}

pub fn rectCoverage(x: f32, y: f32, q: Rect, radii: Rect) f32 {
    return PreRect.init(q, radii).coverage(x, y, q, radii);
}

// ── Inverse Transform Frame (affine & perspective) ──────────────────────────

const Frame = struct {
    transformed: bool = false,
    persp: bool = false,
    r0: [3]f32 = .{ 1, 0, 0 },
    r1: [3]f32 = .{ 0, 1, 0 },
    r2: [3]f32 = .{ 0, 0, 1 },
    c0: [3]f32 = .{ 1, 0, 0 },
    c1: [3]f32 = .{ 0, 1, 0 },
    c2: [3]f32 = .{ 0, 0, 1 },

    fn cross(a: [3]f32, b: [3]f32) [3]f32 {
        return .{
            a[1] * b[2] - a[2] * b[1],
            a[2] * b[0] - a[0] * b[2],
            a[0] * b[1] - a[1] * b[0],
        };
    }

    fn init(i: *const Instance) Frame {
        if (i.transform0[3] < 0.5) return .{};
        const r0 = [3]f32{ i.transform0[0], i.transform0[1], i.transform0[2] };
        const r1 = [3]f32{ i.transform1[0], i.transform1[1], i.transform1[2] };
        const r2 = [3]f32{ i.transform2[0], i.transform2[1], 1.0 - 2.0 * i.transform2[2] };
        return .{
            .transformed = true,
            .persp = (i.transform2[0] != 0.0 or i.transform2[1] != 0.0),
            .r0 = r0,
            .r1 = r1,
            .r2 = r2,
            .c0 = cross(r1, r2),
            .c1 = cross(r2, r0),
            .c2 = cross(r0, r1),
        };
    }

    inline fn toLocal(f: Frame, wx: f32, wy: f32) [2]f32 {
        if (!f.transformed) return .{ wx, wy };
        const x = f.c0[0] * wx + f.c1[0] * wy + f.c2[0];
        const y = f.c0[1] * wx + f.c1[1] * wy + f.c2[1];
        const z = f.c0[2] * wx + f.c1[2] * wy + f.c2[2];
        if (@abs(z) < 1e-12) return .{ 1e9, 1e9 };
        return .{ x / z, y / z };
    }

    inline fn toWorld(f: Frame, lx: f32, ly: f32) [2]f32 {
        if (!f.transformed) return .{ lx, ly };
        const wx = f.r0[0] * lx + f.r0[1] * ly + f.r0[2];
        const wy = f.r1[0] * lx + f.r1[1] * ly + f.r1[2];
        const wz = f.r2[0] * lx + f.r2[1] * ly + f.r2[2];
        if (@abs(wz) < 1e-12) return .{ wx, wy };
        return .{ wx / wz, wy / wz };
    }

    fn worldBounds(f: Frame, q: Rect, margin: f32, clip: Box) Box {
        if (!f.transformed) return bounds(q, margin, clip);
        const xs = [2]f32{ q[0] - margin, q[0] + q[2] + margin };
        const ys = [2]f32{ q[1] - margin, q[1] + q[3] + margin };
        var min_x: f32 = std.math.inf(f32);
        var min_y: f32 = std.math.inf(f32);
        var max_x: f32 = -std.math.inf(f32);
        var max_y: f32 = -std.math.inf(f32);
        for (xs) |lx| for (ys) |ly| {
            const w = f.toWorld(lx, ly);
            min_x = @min(min_x, w[0]);
            min_y = @min(min_y, w[1]);
            max_x = @max(max_x, w[0]);
            max_y = @max(max_y, w[1]);
        };
        if (!std.math.isFinite(min_x) or !std.math.isFinite(max_x)) return clip;
        return clip.intersect(.{
            .left = @intFromFloat(@floor(min_x) - 1),
            .top = @intFromFloat(@floor(min_y) - 1),
            .right = @intFromFloat(@ceil(max_x) + 1),
            .bottom = @intFromFloat(@ceil(max_y) + 1),
        });
    }

    fn localCoverage(f: Frame, wx: f32, wy: f32, q: Rect, radii: Rect) f32 {
        if (!f.transformed) return rectCoverage(wx, wy, q, radii);
        const p = f.toLocal(wx, wy);
        const px = f.toLocal(wx + 0.5, wy);
        const py = f.toLocal(wx, wy + 0.5);
        const dx = [2]f32{ (px[0] - p[0]) * 2.0, (px[1] - p[1]) * 2.0 };
        const dy = [2]f32{ (py[0] - p[0]) * 2.0, (py[1] - p[1]) * 2.0 };
        const reach = @max(@abs(dx[0]) + @abs(dx[1]), @abs(dy[0]) + @abs(dy[1])) * 1.5;
        const d = localSdf(p[0], p[1], q, radii);
        if (d < -reach) return 1.0;
        if (d > reach) return 0.0;
        var sum: u32 = 0;
        for (0..4) |sy| for (0..4) |sx| {
            const ox = (@as(f32, @floatFromInt(sx)) + 0.5) * 0.25 - 0.5;
            const oy = (@as(f32, @floatFromInt(sy)) + 0.5) * 0.25 - 0.5;
            const lp = if (f.persp) f.toLocal(wx + ox, wy + oy) else [2]f32{ p[0] + dx[0] * ox + dy[0] * oy, p[1] + dx[1] * ox + dy[1] * oy };
            sum += @intFromBool(localSdf(lp[0], lp[1], q, radii) <= 0.0);
        };
        return num(sum) * (1.0 / 16.0);
    }
};

inline fn bounds(q: Rect, margin: f32, clip: Box) Box {
    return clip.intersect(.{
        .left = @intFromFloat(@floor(q[0] - margin)),
        .top = @intFromFloat(@floor(q[1] - margin)),
        .right = @intFromFloat(@ceil(q[0] + q[2] + margin)),
        .bottom = @intFromFloat(@ceil(q[1] + q[3] + margin)),
    });
}

inline fn centers(q: Rect, clip: Box) Box {
    return clip.intersect(.{
        .left = @intFromFloat(@ceil(q[0] - 0.5)),
        .top = @intFromFloat(@ceil(q[1] - 0.5)),
        .right = @intFromFloat(@ceil(q[0] + q[2] - 0.5)),
        .bottom = @intFromFloat(@ceil(q[1] + q[3] - 0.5)),
    });
}

inline fn clipOpacity(i: *const Instance, wx: f32, wy: f32, fr: Frame, clip_tex: TextureView) f32 {
    const mode = i.transform1[3];
    if (mode > 2.5) return i.params[3];
    if (mode < 0.5) return i.params[3] * rectCoverage(wx, wy, i.clip, i.clip_radii);
    if (mode > 1.5) {
        const local_cov = fr.localCoverage(wx, wy, i.clip, @splat(0));
        const u = (wx - i.clip_radii[0]) / @max(i.clip_radii[2], 1e-6);
        const v = (wy - i.clip_radii[1]) / @max(i.clip_radii[3], 1e-6);
        return i.params[3] * local_cov * clip_tex.sampleAlphaBilinear(u, v);
    }
    const u = (wx - i.clip[0]) / @max(i.clip[2], 1e-6);
    const v = (wy - i.clip[1]) / @max(i.clip[3], 1e-6);
    return i.params[3] * clip_tex.sampleAlphaBilinear(u, v);
}

// ── sRGB / Oklab Gradients (all modes 0..9) ─────────────────────────────────

const Stop = extern struct { color: Rect, at: f32, spare: [3]f32 };

fn stopsFor(list: *const List, i: *const Instance) []align(1) const Stop {
    const first = i.color2[0];
    const len = i.color2[1];
    if (!(len >= 1 and first >= 0 and first + len <= num(list.stop_float_count / 8))) return &.{};
    const stops: [*]align(1) const Stop = @ptrCast(list.stops orelse return &.{});
    return stops[@intFromFloat(first)..][0..@intFromFloat(len)];
}

const srgb_table = blk: {
    @setEvalBranchQuota(20000);
    var table: [2049]f32 = undefined;
    for (&table, 0..) |*v, j| {
        const x = num(j) / (table.len - 1);
        v.* = if (x <= 0.0031308) x * 12.92 else 1.055 * @exp2(@log2(x) * (1.0 / 2.4)) - 0.055;
    }
    break :blk table;
};

inline fn linearToSrgb(linear: f32) f32 {
    const n = srgb_table.len - 1;
    const x = unit(linear) * n;
    const j: usize = @min(n - 1, @as(usize, @intFromFloat(x)));
    return srgb_table[j] + (srgb_table[j + 1] - srgb_table[j]) * (x - num(j));
}

fn srgbToLinear(c: f32) f32 {
    const a = @abs(c);
    const v = if (a <= 0.04045) a / 12.92 else std.math.pow(f32, (a + 0.055) / 1.055, 2.4);
    return std.math.copysign(v, c);
}

fn srgbToOklab(rgb: [3]f32) [3]f32 {
    const r = srgbToLinear(rgb[0]);
    const g = srgbToLinear(rgb[1]);
    const b = srgbToLinear(rgb[2]);
    const l = std.math.cbrt(0.41222147 * r + 0.53633254 * g + 0.05144599 * b);
    const m = std.math.cbrt(0.21190350 * r + 0.68069955 * g + 0.10739696 * b);
    const s = std.math.cbrt(0.08830246 * r + 0.28171884 * g + 0.62997870 * b);
    return .{
        0.21045426 * l + 0.79361779 * m - 0.00407205 * s,
        1.97799850 * l - 2.42859221 * m + 0.45059371 * s,
        0.02590404 * l + 0.78277177 * m - 0.80867577 * s,
    };
}

fn oklabToPremulBGRA(lab: [3]f32, alpha: f32) Color {
    if (alpha <= 0) return @splat(0);
    const l_ = lab[0] + 0.39633778 * lab[1] + 0.21580376 * lab[2];
    const m_ = lab[0] - 0.10556135 * lab[1] - 0.06385417 * lab[2];
    const s_ = lab[0] - 0.08948418 * lab[1] - 1.29148555 * lab[2];
    const l = l_ * l_ * l_;
    const m = m_ * m_ * m_;
    const s = s_ * s_ * s_;
    const r = linearToSrgb(4.0767417 * l - 3.3077116 * m + 0.23096994 * s);
    const g = linearToSrgb(-1.2684380 * l + 2.6097574 * m - 0.34131938 * s);
    const b = linearToSrgb(-0.00419609 * l - 0.70341861 * m + 1.7076147 * s);
    return premul(.{ r, g, b, alpha });
}

inline fn mixOklab(a: Stop, b: Stop, comptime n: usize, u: @Vector(n, f32)) [n]Color {
    const V = @Vector(n, f32);
    const wa = @as(V, @splat(a.color[3])) * (@as(V, @splat(1)) - u);
    const wb = @as(V, @splat(b.color[3])) * u;
    const alpha = wa + wb;
    const weight = @select(f32, alpha > @as(V, @splat(0)), alpha, @as(V, @splat(1)));
    var lab: [3]V = undefined;
    inline for (0..3) |k| lab[k] = (@as(V, @splat(a.spare[k])) * wa + @as(V, @splat(b.spare[k])) * wb) / weight;
    const roots = [3]V{
        lab[0] + @as(V, @splat(0.39633778)) * lab[1] + @as(V, @splat(0.21580376)) * lab[2],
        lab[0] - @as(V, @splat(0.10556135)) * lab[1] - @as(V, @splat(0.06385417)) * lab[2],
        lab[0] - @as(V, @splat(0.08948418)) * lab[1] - @as(V, @splat(1.29148555)) * lab[2],
    };
    var lms: [3]V = undefined;
    inline for (0..3) |k| lms[k] = roots[k] * roots[k] * roots[k];
    const rgb = [3]V{
        @as(V, @splat(4.0767417)) * lms[0] - @as(V, @splat(3.3077116)) * lms[1] + @as(V, @splat(0.23096994)) * lms[2],
        @as(V, @splat(-1.2684380)) * lms[0] + @as(V, @splat(2.6097574)) * lms[1] - @as(V, @splat(0.34131938)) * lms[2],
        @as(V, @splat(-0.00419609)) * lms[0] - @as(V, @splat(0.70341861)) * lms[1] + @as(V, @splat(1.7076147)) * lms[2],
    };
    var out: [n]Color = undefined;
    inline for (0..n) |j| out[j] = if (alpha[j] <= 0) @splat(0) else premul(.{ linearToSrgb(rgb[0][j]), linearToSrgb(rgb[1][j]), linearToSrgb(rgb[2][j]), alpha[j] });
    return out;
}

fn evalStops(stops: []align(1) const Stop, pos: f32, is_oklab: bool) Color {
    if (stops.len == 0) return @splat(0);
    var prev = stops[0];
    if (pos <= prev.at) return premul(prev.color);
    const last = stops[stops.len - 1];
    if (pos >= last.at) return premul(last.color);
    for (stops[1..]) |next| {
        if (pos < next.at) {
            const u = unit((pos - prev.at) / @max(next.at - prev.at, 1e-6));
            if (is_oklab) return mixOklab(prev, next, 1, .{u})[0];
            return premul(prev.color) * splat(1.0 - u) + premul(next.color) * splat(u);
        }
        prev = next;
    }
    return premul(last.color);
}

/// Precomputed Oklab endpoints for 2-stop Oklab linear gradients (`mode == 2`),
/// avoiding 6x `cbrt` + `pow` calls per pixel.
const PreOklab2 = struct {
    la: [3]f32 = .{ 0, 0, 0 },
    lb: [3]f32 = .{ 0, 0, 0 },
    active: bool = false,

    inline fn init(i: *const Instance) PreOklab2 {
        const m = i.params[2];
        if (m >= 1.5 and m < 2.5) {
            return .{
                .la = srgbToOklab(.{ i.color[0], i.color[1], i.color[2] }),
                .lb = srgbToOklab(.{ i.color2[0], i.color2[1], i.color2[2] }),
                .active = true,
            };
        }
        return .{};
    }
};

fn evalPaintPre(i: *const Instance, stops: []align(1) const Stop, pre_ok2: PreOklab2, x: f32, y: f32) Color {
    const mode = i.params[2];
    if (mode < 0.5) return premul(i.color);
    if (mode > 3.5) {
        const g = i.grad;
        const pos: f32 = if (mode < 5.5) blk: {
            const dx = g[2] - g[0];
            const dy = g[3] - g[1];
            break :blk ((x - g[0]) * dx + (y - g[1]) * dy) / @max(1e-4, dx * dx + dy * dy);
        } else if (mode < 7.5) blk: {
            const ang = (std.math.atan2(x - g[0], -(y - g[1])) - g[2]) * (1.0 / (2.0 * std.math.pi));
            break :blk ang - @floor(ang);
        } else blk: {
            const dx = x - g[0];
            const dy = y - g[1];
            break :blk @sqrt(dx * dx + dy * dy) / @max(g[2], 1e-4);
        };
        const is_oklab = (mode > 4.5 and mode < 5.5) or (mode > 6.5 and mode < 7.5) or mode > 8.5;
        return evalStops(stops, pos, is_oklab);
    }
    if (mode < 2.5) {
        const g = i.grad;
        const dx = g[2] - g[0];
        const dy = g[3] - g[1];
        const u = unit(((x - g[0]) * dx + (y - g[1]) * dy) / @max(1e-4, dx * dx + dy * dy));
        if (mode < 1.5) return premul(i.color) * splat(1.0 - u) + premul(i.color2) * splat(u);
        const alpha = i.color[3] * (1.0 - u) + i.color2[3] * u;
        if (alpha <= 0) return @splat(0);
        const la = if (pre_ok2.active) pre_ok2.la else srgbToOklab(.{ i.color[0], i.color[1], i.color[2] });
        const lb = if (pre_ok2.active) pre_ok2.lb else srgbToOklab(.{ i.color2[0], i.color2[1], i.color2[2] });
        const wa = i.color[3] * (1.0 - u);
        const wb = i.color2[3] * u;
        return oklabToPremulBGRA(.{
            (la[0] * wa + lb[0] * wb) / alpha,
            (la[1] * wa + lb[1] * wb) / alpha,
            (la[2] * wa + lb[2] * wb) / alpha,
        }, alpha);
    }
    // Mode 3: repeating stripe
    const g = i.grad;
    const proj = (x - i.rect[0]) * g[0] + (y - i.rect[1]) * g[1];
    const m = proj - g[3] * @floor(proj / @max(g[3], 1e-6));
    const d = @min(@max(-m, m - g[2]), g[3] - m);
    const cov = unit(0.5 - d);
    return premul(i.color) * splat(cov) + premul(i.color2) * splat(1.0 - cov);
}

fn evalPaint(i: *const Instance, stops: []align(1) const Stop, x: f32, y: f32) Color {
    return evalPaintPre(i, stops, .{}, x, y);
}

// Dashed border coverage along the rounded perimeter
fn dashCoverage(x: f32, y: f32, q: Rect, widths: Rect) f32 {
    const lx = x - q[0];
    const ly = y - q[1];
    const d0: f32 = if (widths[0] > 0) ly / widths[0] else 1e9;
    const d1: f32 = if (widths[1] > 0) (q[2] - lx) / widths[1] else 1e9;
    const d2: f32 = if (widths[2] > 0) (q[3] - ly) / widths[2] else 1e9;
    const d3: f32 = if (widths[3] > 0) lx / widths[3] else 1e9;
    var along: f32 = undefined;
    var span: f32 = undefined;
    var thick: f32 = undefined;
    if (d0 <= d1 and d0 <= d2 and d0 <= d3) {
        along = lx;
        span = q[2];
        thick = widths[0];
    } else if (d1 <= d2 and d1 <= d3) {
        along = ly;
        span = q[3];
        thick = widths[1];
    } else if (d2 <= d3) {
        along = q[2] - lx;
        span = q[2];
        thick = widths[2];
    } else {
        along = q[3] - ly;
        span = q[3];
        thick = widths[3];
    }
    var n = @max(1.0, @floor((span / (3.0 * thick) + 1.0) * 0.5 + 0.5));
    const six = 6.0 * thick;
    if (n * six <= span) n += 1.0;
    if ((n - 1.0) * six > span) n -= 1.0;
    const seg = span / (2.0 * n - 1.0);
    const idx = @floor(along / seg);
    const local = along - idx * seg;
    const edge = @min(local, seg - local);
    const signed_d = if (idx - 2.0 * @floor(idx * 0.5) < 0.5) -edge else edge;
    return unit(0.5 - signed_d);
}

// ── Box / Rounded Rect / Gradient / Border Rasterizer ───────────────────────

inline fn maxAbs4(r: Rect) f32 {
    return @max(@abs(r[0]), @abs(r[1]), @abs(r[2]), @abs(r[3]));
}

inline fn clipOpacityPre(i: *const Instance, wx: f32, wy: f32, fr: Frame, pre_clip: PreRect, clip_tex: TextureView) f32 {
    const mode = i.transform1[3];
    if (mode > 2.5) return i.params[3];
    if (mode < 0.5) return i.params[3] * pre_clip.coverage(wx, wy, i.clip, i.clip_radii);
    if (mode > 1.5) {
        const local_cov = fr.localCoverage(wx, wy, i.clip, @splat(0));
        const u = (wx - i.clip_radii[0]) / @max(i.clip_radii[2], 1e-6);
        const v = (wy - i.clip_radii[1]) / @max(i.clip_radii[3], 1e-6);
        return i.params[3] * local_cov * clip_tex.sampleAlphaBilinear(u, v);
    }
    const u = (wx - i.clip[0]) / @max(i.clip[2], 1e-6);
    const v = (wy - i.clip[1]) / @max(i.clip[3], 1e-6);
    return i.params[3] * clip_tex.sampleAlphaBilinear(u, v);
}

fn paintBox(t: Target, i: *const Instance, clip: Box, stops: []align(1) const Stop, clip_tex: TextureView, comptime blend: Blend) void {
    const fr = Frame.init(i);
    const hit = fr.worldBounds(i.rect, 1.0, clip);
    if (hit.empty()) return;
    const widths = i.uv;
    const has_border = widths[0] > 0 or widths[1] > 0 or widths[2] > 0 or widths[3] > 0;
    const grad_border = i.params[1] > 1.5;
    const dashed = (i.params[1] - (if (grad_border) @as(f32, 2.0) else 0.0)) > 0.5;
    const inner_rect = Rect{
        i.rect[0] + widths[3],
        i.rect[1] + widths[0],
        i.rect[2] - widths[1] - widths[3],
        i.rect[3] - widths[2] - widths[0],
    };
    const pre_outer = PreRect.init(i.rect, i.radii);
    const pre_inner = if (has_border and inner_rect[2] > 0 and inner_rect[3] > 0) PreRect.init(inner_rect, i.inner) else PreRect{};
    const pre_clip = if (i.transform1[3] < 0.5) PreRect.init(i.clip, i.clip_radii) else PreRect{};
    const pre_ok2 = PreOklab2.init(i);

    // Axis-aligned fast paths (supports standard rounded rects AND Apple continuous squircles!)
    const simple_clip = i.transform1[3] > 2.5 or i.transform1[3] < 0.5;
    if (!fr.transformed and simple_clip) {
        const mode = i.params[2];
        const is_hollow = has_border and inner_rect[2] > 2.0 and inner_rect[3] > 2.0 and (mode < 0.5 or grad_border) and i.color[3] <= 0.0;
        const is_flat_or_vgrad = !grad_border and (mode < 0.5 or ((mode == 1 or mode == 2 or mode == 4 or mode == 5) and i.grad[0] == i.grad[2]));
        const is_hgrad = !grad_border and !has_border and !dashed and (mode == 1 or mode == 2 or mode == 4 or mode == 5) and i.grad[1] == i.grad[3];

        if (is_hgrad) {
            paintHorizontalGrad(t, i, hit, stops, pre_ok2, pre_outer, pre_clip, blend);
            return;
        }

        if (is_hollow or is_flat_or_vgrad) {
            const outer_m = cornerMargin(i.radii);
            const inner_m = if (has_border) cornerMargin(i.inner) else 0.0;
            const body_rect = if (has_border) inner_rect else i.rect;
            const body_ok = body_rect[2] > 2.0 and body_rect[3] > 2.0;
            if (body_ok) {
                const top_straight = @max(i.rect[1] + outer_m, if (has_border) inner_rect[1] + inner_m else -1e9);
                const bot_straight = @min(i.rect[1] + i.rect[3] - outer_m, if (has_border) inner_rect[1] + inner_rect[3] - inner_m else 1e9);
                const y_in_lo = body_rect[1] + 1.0;
                const y_in_hi = body_rect[1] + body_rect[3] - 1.0;
                const x_straight_l = @ceil(body_rect[0] + 1.0);
                const x_straight_r = @floor(body_rect[0] + body_rect[2] - 1.0);
                const x_corner_l = @ceil(@max(i.rect[0] + outer_m, if (has_border) inner_rect[0] + inner_m else -1e9));
                const x_corner_r = @floor(@min(i.rect[0] + i.rect[2] - outer_m, if (has_border) inner_rect[0] + inner_rect[2] - inner_m else 1e9));
                const solid_fill: ?Color = if (!is_hollow and mode < 0.5) premul(i.color) * splat(i.params[3]) else null;

                var row = hit.top;
                while (row < hit.bottom) : (row += 1) {
                    const line = t.rowSlice(row);
                    const y = num(row) + 0.5;
                    var span_l: i32 = hit.right;
                    var span_r: i32 = hit.left;
                    if (y >= y_in_lo and y <= y_in_hi) {
                        const row_l = if (y >= top_straight and y <= bot_straight) x_straight_l else x_corner_l;
                        const row_r = if (y >= top_straight and y <= bot_straight) x_straight_r else x_corner_r;
                        if (row_r - row_l >= 8) {
                            const base_l: i32 = @intFromFloat(@max(num(hit.left), row_l));
                            const base_r: i32 = @intFromFloat(@min(num(hit.right), row_r));
                            if (base_r > base_l) {
                                if (clipRowSafeSpan(i, y, base_l, base_r)) |cs| {
                                    span_l = cs[0];
                                    span_r = cs[1];
                                }
                            }
                        }
                    }
                    if (span_r > span_l) {
                        var col = hit.left;
                        while (col < span_l) : (col += 1) {
                            const c = evalBoxPixelPre(i, stops, pre_ok2, num(col) + 0.5, y, fr, has_border, grad_border, dashed, inner_rect, pre_outer, pre_inner, pre_clip, clip_tex);
                            blendPixel(&line[@intCast(col - t.ox)], c, blend);
                        }
                        if (is_hollow) {
                            if (blend == .copy) @memset(line[@intCast(span_l - t.ox)..@intCast(span_r - t.ox)], @splat(0));
                        } else {
                            const fill = solid_fill orelse (evalPaintPre(i, stops, pre_ok2, num(span_l) + 0.5, y) * splat(i.params[3]));
                            blendRun(line[@intCast(span_l - t.ox)..@intCast(span_r - t.ox)], fill, blend);
                        }
                        col = span_r;
                        while (col < hit.right) : (col += 1) {
                            const c = evalBoxPixelPre(i, stops, pre_ok2, num(col) + 0.5, y, fr, has_border, grad_border, dashed, inner_rect, pre_outer, pre_inner, pre_clip, clip_tex);
                            blendPixel(&line[@intCast(col - t.ox)], c, blend);
                        }
                    } else {
                        var col = hit.left;
                        while (col < hit.right) : (col += 1) {
                            const c = evalBoxPixelPre(i, stops, pre_ok2, num(col) + 0.5, y, fr, has_border, grad_border, dashed, inner_rect, pre_outer, pre_inner, pre_clip, clip_tex);
                            blendPixel(&line[@intCast(col - t.ox)], c, blend);
                        }
                    }
                }
                return;
            }
        }
    }

    // General path (radial/conic/diagonal gradients, affine/perspective transforms, clip_mask)
    var row = hit.top;
    while (row < hit.bottom) : (row += 1) {
        const line = t.rowSlice(row);
        const wy = num(row) + 0.5;
        var col = hit.left;
        while (col < hit.right) : (col += 1) {
            const c = evalBoxPixelPre(i, stops, pre_ok2, num(col) + 0.5, wy, fr, has_border, grad_border, dashed, inner_rect, pre_outer, pre_inner, pre_clip, clip_tex);
            blendPixel(&line[@intCast(col - t.ox)], c, blend);
        }
    }
}

fn paintHorizontalGrad(t: Target, i: *const Instance, hit: Box, stops: []align(1) const Stop, pre_ok2: PreOklab2, pre_outer: PreRect, pre_clip: PreRect, comptime blend: Blend) void {
    var colors: [256]Color = undefined;
    const outer_m = cornerMargin(i.radii);
    const y_in_lo = i.rect[1] + 1.0;
    const y_in_hi = i.rect[1] + i.rect[3] - 1.0;
    const top_straight = i.rect[1] + outer_m;
    const bot_straight = i.rect[1] + i.rect[3] - outer_m;
    const x_straight_l = @ceil(i.rect[0] + 1.0);
    const x_straight_r = @floor(i.rect[0] + i.rect[2] - 1.0);
    const x_corner_l = @ceil(i.rect[0] + outer_m);
    const x_corner_r = @floor(i.rect[0] + i.rect[2] - outer_m);
    const op_scale = splat(i.params[3]);

    var left = hit.left;
    while (left < hit.right) {
        const count: usize = @intCast(@min(@as(i32, colors.len), hit.right - left));
        const chunk_r = left + @as(i32, @intCast(count));
        for (0..count) |k| colors[k] = evalPaintPre(i, stops, pre_ok2, num(left + @as(i32, @intCast(k))) + 0.5, 0) * op_scale;
        var row = hit.top;
        while (row < hit.bottom) : (row += 1) {
            const line = t.rowSlice(row);
            const y = num(row) + 0.5;
            var sl = chunk_r;
            var sr = left;
            if (y >= y_in_lo and y <= y_in_hi) {
                const rl = if (y >= top_straight and y <= bot_straight) x_straight_l else x_corner_l;
                const rr = if (y >= top_straight and y <= bot_straight) x_straight_r else x_corner_r;
                if (rr > rl) {
                    const bl: i32 = @intFromFloat(@max(num(left), rl));
                    const br: i32 = @intFromFloat(@min(num(chunk_r), rr));
                    if (br > bl) if (clipRowSafeSpan(i, y, bl, br)) |cs| {
                        sl = cs[0];
                        sr = cs[1];
                    };
                }
            }
            var col = left;
            while (col < chunk_r) : (col += 1) {
                if (col >= sl and col < sr) {
                    blendPixel(&line[@intCast(col - t.ox)], colors[@intCast(col - left)], blend);
                    continue;
                }
                const x = num(col) + 0.5;
                const cov = pre_outer.coverage(x, y, i.rect, i.radii);
                if (cov <= 0) continue;
                const clip_cov = if (i.transform1[3] < 0.5) pre_clip.coverage(x, y, i.clip, i.clip_radii) else 1.0;
                blendPixel(&line[@intCast(col - t.ox)], colors[@intCast(col - left)] * splat(cov * clip_cov), blend);
            }
        }
        left = chunk_r;
    }
}

inline fn evalBoxPixelPre(
    i: *const Instance,
    stops: []align(1) const Stop,
    pre_ok2: PreOklab2,
    wx: f32,
    wy: f32,
    fr: Frame,
    has_border: bool,
    grad_border: bool,
    dashed: bool,
    inner_rect: Rect,
    pre_outer: PreRect,
    pre_inner: PreRect,
    pre_clip: PreRect,
    clip_tex: TextureView,
) Color {
    const outer = if (!fr.transformed) pre_outer.coverage(wx, wy, i.rect, i.radii) else fr.localCoverage(wx, wy, i.rect, i.radii);
    if (outer <= 0.0) return @splat(0);
    const lp = fr.toLocal(wx, wy);
    const paint = evalPaintPre(i, stops, pre_ok2, lp[0], lp[1]);
    var col = (if (grad_border) premul(i.color) else paint) * splat(outer);
    if (has_border) {
        const inside = if (inner_rect[2] > 0 and inner_rect[3] > 0)
            (if (!fr.transformed) pre_inner.coverage(wx, wy, inner_rect, i.inner) else fr.localCoverage(wx, wy, inner_rect, i.inner))
        else
            0.0;
        var bcov = unit(outer - inside);
        if (bcov > 0.0) {
            if (dashed) bcov *= dashCoverage(lp[0], lp[1], i.rect, i.uv);
            const bcol = if (grad_border) paint * premul(i.border) else premul(i.border);
            const stroke = bcol * splat(bcov);
            col = stroke + col * splat(1.0 - stroke[3]);
        }
    }
    const op = clipOpacityPre(i, wx, wy, fr, pre_clip, clip_tex);
    return col * splat(op);
}

// ── Drop Shadow & Inner Shadow ────────────────

inline fn erf4(x: Color) Color {
    const v = @abs(x);
    const sq1 = splat(1) + (splat(0.278393) + (splat(0.230389) + splat(0.078108) * v * v) * v) * v;
    const sq2 = sq1 * sq1;
    const out = splat(1) - splat(1) / (sq2 * sq2);
    return @select(f32, x < splat(0), -out, out);
}

fn shadowSpan(i: *const Instance, hit: Box) ?[3]i32 {
    if (i.transform0[3] >= 0.5 or i.transform1[3] == 1 or i.transform1[3] == 2) return null;
    const q = i.rect;
    const pad = cornerMargin(i.radii) + 10.0 * i.params[2];
    const inner = cornerMargin(i.inner);
    var l = @max(num(hit.left), @ceil(q[0] + pad), @ceil(i.uv[0] + inner));
    var r = @min(num(hit.right), @floor(q[0] + q[2] - pad), @floor(i.uv[0] + i.uv[2] - inner));
    if (i.transform1[3] < 0.5) {
        const cm = cornerMargin(i.clip_radii);
        l = @max(l, @ceil(i.clip[0] + cm));
        r = @min(r, @floor(i.clip[0] + i.clip[2] - cm));
    }
    if (r - l < 16) return null;
    const mid = std.math.clamp(@ceil(i.uv[0] + 0.5 * i.uv[2] - 0.5), l, r);
    return .{ @intFromFloat(l), @intFromFloat(mid), @intFromFloat(r) };
}

fn evalBlurredRect(lx: f32, ly: f32, q: Rect, sigma: f32, radii: Rect) f32 {
    const rad = maxAbs4(radii);
    const hw = q[2] * 0.5;
    const hh = q[3] * 0.5;
    const inv = 0.70710678 / sigma;
    const dx = lx - (q[0] + hw);
    const dy = ly - (q[1] + hh);
    const low = std.math.clamp(-3.0 * sigma, dy - hh, dy + hh);
    const high = std.math.clamp(3.0 * sigma, dy - hh, dy + hh);
    const step = (high - low) * 0.25;
    var widths: Color = undefined;
    var weights: Color = undefined;
    inline for (0..4) |k| {
        const v = low + step * (num(k) + 0.5);
        const corner = @min(hh - rad - @abs(dy - v), 0.0);
        widths[k] = hw - rad + @sqrt(@max(0.0, rad * rad - corner * corner));
        weights[k] = 0.5 * step * @exp(-0.5 * v * v / (sigma * sigma)) / (2.50662827 * sigma);
    }
    const samples = weights * (erf4((splat(dx) + widths) * splat(inv)) - erf4((splat(dx) - widths) * splat(inv)));
    return unit(samples[0] + samples[1] + samples[2] + samples[3]);
}

fn paintShadow(t: Target, i: *const Instance, clip: Box, clip_tex: TextureView, comptime blend: Blend) void {
    const fr = Frame.init(i);
    const sigma = i.params[2];
    const is_inner = i.params[1] > 0.5;
    const hit = fr.worldBounds(i.rect, if (is_inner) 1.0 else (3.0 * sigma + 1.0), clip);
    if (hit.empty()) return;
    const pre_outer = if (!fr.transformed) PreRect.init(i.rect, i.radii) else PreRect{};
    const has_cutout = i.uv[2] > 0 and i.uv[3] > 0;
    const pre_cut = if (!fr.transformed and has_cutout) PreRect.init(i.uv, i.inner) else PreRect{};
    const pre_clip = if (i.transform1[3] < 0.5) PreRect.init(i.clip, i.clip_radii) else PreRect{};

    if (is_inner) {
        var row = hit.top;
        while (row < hit.bottom) : (row += 1) {
            const line = t.rowSlice(row);
            const wy = num(row) + 0.5;
            var col = hit.left;
            while (col < hit.right) : (col += 1) {
                const wx = num(col) + 0.5;
                const outer = if (!fr.transformed) pre_outer.coverage(wx, wy, i.rect, i.radii) else fr.localCoverage(wx, wy, i.rect, i.radii);
                if (outer <= 0.0) continue;
                const lp = fr.toLocal(wx, wy);
                const hole = if (!has_cutout) 0.0 else if (sigma > 0.0) evalBlurredRect(lp[0], lp[1], i.uv, sigma, i.inner) else if (!fr.transformed) pre_cut.coverage(wx, wy, i.uv, i.inner) else fr.localCoverage(wx, wy, i.uv, i.inner);
                const cov = outer * (1.0 - hole) * clipOpacityPre(i, wx, wy, fr, pre_clip, clip_tex);
                if (cov > 0.0) blendPixel(&line[@intCast(col - t.ox)], premul(i.color) * splat(cov), blend);
            }
        }
        return;
    }

    const q = i.rect;
    const rad = maxAbs4(i.radii);
    const half_h = q[3] * 0.5;
    const inv = if (sigma > 0.0) 0.70710678 / sigma else 0.0;
    const span = if (sigma > 0.0 and has_cutout) shadowSpan(i, hit) else null;
    const base_col = premul(i.color);
    const cut_m = if (has_cutout) cornerMargin(i.inner) else 0.0;

    var row = hit.top;
    while (row < hit.bottom) : (row += 1) {
        const line = t.rowSlice(row);
        const wy = num(row) + 0.5;
        if (!fr.transformed and sigma > 0.0) {
            // Fast O(1) skip for the opaque cutout interior (mask == 0 => shadow output is 0).
            var skip_l: i32 = hit.right;
            var skip_r: i32 = hit.left;
            if (has_cutout and wy >= i.uv[1] + 1.0 and wy <= i.uv[1] + i.uv[3] - 1.0) {
                const xm = if (wy >= i.uv[1] + cut_m and wy <= i.uv[1] + i.uv[3] - cut_m) @as(f32, 1.0) else cut_m;
                const cl: i32 = @intFromFloat(@max(num(hit.left), @ceil(i.uv[0] + xm)));
                const cr: i32 = @intFromFloat(@min(num(hit.right), @floor(i.uv[0] + i.uv[2] - xm)));
                if (cr > cl) {
                    skip_l = cl;
                    skip_r = cr;
                }
            }
            if (skip_l <= hit.left and skip_r >= hit.right) {
                if (blend == .copy) @memset(line[@intCast(hit.left - t.ox)..@intCast(hit.right - t.ox)], @splat(0));
                continue;
            }
            const dy = wy - (q[1] + half_h);
            const low = std.math.clamp(-3.0 * sigma, dy - half_h, dy + half_h);
            const high = std.math.clamp(3.0 * sigma, dy - half_h, dy + half_h);
            const step = (high - low) * 0.25;
            var widths: Color = undefined;
            var weights: Color = undefined;
            inline for (0..4) |k| {
                const v = low + step * (num(k) + 0.5);
                const corner = @min(half_h - rad - @abs(dy - v), 0.0);
                widths[k] = q[2] * 0.5 - rad + @sqrt(@max(0.0, rad * rad - corner * corner));
                weights[k] = 0.5 * step * @exp(-0.5 * v * v / (sigma * sigma)) / (2.50662827 * sigma);
            }
            const evalAt = struct {
                inline fn f(inst: *const Instance, wx: f32, y: f32, w: Color, wt: Color, inv_s: f32, cut: bool, bcol: Color, pcut: PreRect, pclip: PreRect, ctex: TextureView, frm: Frame) Color {
                    const mask = if (cut) 1.0 - pcut.coverage(wx, y, inst.uv, inst.inner) else 1.0;
                    if (mask <= 0.0) return @splat(0);
                    const dx = wx - inst.rect[0] - inst.rect[2] * 0.5;
                    const s = wt * (erf4((splat(dx) + w) * splat(inv_s)) - erf4((splat(dx) - w) * splat(inv_s)));
                    const cov = unit(s[0] + s[1] + s[2] + s[3]) * mask * clipOpacityPre(inst, wx, y, frm, pclip, ctex);
                    return bcol * splat(cov);
                }
            }.f;
            if (skip_r > skip_l) {
                var col = hit.left;
                while (col < skip_l) : (col += 1) {
                    blendPixel(&line[@intCast(col - t.ox)], evalAt(i, num(col) + 0.5, wy, widths, weights, inv, has_cutout, base_col, pre_cut, pre_clip, clip_tex, fr), blend);
                }
                if (blend == .copy) @memset(line[@intCast(skip_l - t.ox)..@intCast(skip_r - t.ox)], @splat(0));
                col = skip_r;
                while (col < hit.right) : (col += 1) {
                    blendPixel(&line[@intCast(col - t.ox)], evalAt(i, num(col) + 0.5, wy, widths, weights, inv, has_cutout, base_col, pre_cut, pre_clip, clip_tex, fr), blend);
                }
            } else if (span) |center| {
                var col = hit.left;
                while (col < center[0]) : (col += 1) {
                    blendPixel(&line[@intCast(col - t.ox)], evalAt(i, num(col) + 0.5, wy, widths, weights, inv, has_cutout, base_col, pre_cut, pre_clip, clip_tex, fr), blend);
                }
                inline for (0..2) |n| {
                    if (center[n + 1] > center[n]) {
                        const c = evalAt(i, num(center[n]) + 0.5, wy, widths, weights, inv, has_cutout, base_col, pre_cut, pre_clip, clip_tex, fr);
                        blendRun(line[@intCast(center[n] - t.ox)..@intCast(center[n + 1] - t.ox)], c, blend);
                    }
                }
                col = center[2];
                while (col < hit.right) : (col += 1) {
                    blendPixel(&line[@intCast(col - t.ox)], evalAt(i, num(col) + 0.5, wy, widths, weights, inv, has_cutout, base_col, pre_cut, pre_clip, clip_tex, fr), blend);
                }
            } else {
                var col = hit.left;
                while (col < hit.right) : (col += 1) {
                    blendPixel(&line[@intCast(col - t.ox)], evalAt(i, num(col) + 0.5, wy, widths, weights, inv, has_cutout, base_col, pre_cut, pre_clip, clip_tex, fr), blend);
                }
            }
        } else {
            var col = hit.left;
            while (col < hit.right) : (col += 1) {
                const wx = num(col) + 0.5;
                const lp = fr.toLocal(wx, wy);
                var cov = if (sigma > 0.0) evalBlurredRect(lp[0], lp[1], q, sigma, i.radii) else fr.localCoverage(wx, wy, q, i.radii);
                if (cov <= 0.0) continue;
                if (has_cutout) cov *= 1.0 - (if (!fr.transformed) pre_cut.coverage(wx, wy, i.uv, i.inner) else fr.localCoverage(wx, wy, i.uv, i.inner));
                cov *= clipOpacityPre(i, wx, wy, fr, pre_clip, clip_tex);
                if (cov > 0.0) blendPixel(&line[@intCast(col - t.ox)], base_col * splat(cov), blend);
            }
        }
    }
}

// ── Alpha-Mask & Color Glyphs ───────────────────────────────────────────────

const GlyphInk = struct {
    k: f32,
    slope: f32,
    bias: f32,
    color: Color,

    fn init(i: *const Instance) GlyphInk {
        const c = i.color;
        const l = 0.25 * c[0] + 0.5 * c[1] + 0.25 * c[2];
        return .{
            .k = unit(3.0 - 4.0 * (c[0] * 0.30 + c[1] * 0.59 + c[2] * 0.11)) * i.inner[0] + i.inner[1],
            .slope = i.radii[0] * l + i.radii[1],
            .bias = i.radii[2] * l + i.radii[3],
            .color = premul(c) * splat(i.params[3]),
        };
    }

    inline fn curve(g: GlyphInk, a: f32) f32 {
        const v = a * (g.k + 1.0) / (g.k * a + 1.0);
        return unit(v + v * (1.0 - v) * (g.slope * v + g.bias));
    }

    inline fn at(g: GlyphInk, a: f32) Color {
        return g.color * splat(g.curve(a));
    }
};

const GlyphTable = struct {
    ink: ?GlyphInk = null,
    entries: [256]Color = undefined,
    pre255: [256]Color = undefined,
    inv_a: [256]f32 = undefined,

    fn fill(t: *GlyphTable, g: GlyphInk) void {
        if (t.ink) |last| {
            if (last.k == g.k and last.slope == g.slope and last.bias == g.bias and @reduce(.And, last.color == g.color)) return;
        }
        t.ink = g;
        for (0..256) |idx| {
            const c = g.at(num(idx) * (1.0 / 255.0));
            t.entries[idx] = c;
            t.pre255[idx] = c * splat(255.0);
            t.inv_a[idx] = 1.0 - c[3];
        }
    }
};

fn fastGlyph(t: Target, i: *const Instance, mask: TextureView, hit: Box, g: GlyphInk, table: *GlyphTable, comptime blend: Blend) bool {
    if (mask.format != .r8 or i.params[2] >= 0.5 or i.transform1[3] == 1 or i.transform1[3] == 2) return false;
    const q = i.rect;
    const uv = i.uv;
    for (q) |v| if (v != @floor(v)) return false;
    // On a non-power-of-two atlas, subtracting normalized UVs can turn an
    // integral span into e.g. 1.99997 texels. Round-trip both endpoints
    // through the same division as the draw list to verify exact 1:1 sampling.
    const w = num(mask.w);
    const h = num(mask.h);
    const x0 = @round(uv[0] * w);
    const y0 = @round(uv[1] * h);
    if (x0 / w != uv[0] or y0 / h != uv[1] or
        (x0 + q[2]) / w != uv[2] or (y0 + q[3]) / h != uv[3]) return false;
    if (i.transform1[3] < 0.5) {
        const cl = i.clip;
        if (num(hit.left) < cl[0] + 0.5 or num(hit.top) < cl[1] + 0.5 or
            num(hit.right) > cl[0] + cl[2] - 0.5 or num(hit.bottom) > cl[1] + cl[3] - 0.5) return false;
        const cm = cornerMargin(i.clip_radii);
        if (cm > 1.0) {
            const x_in = num(hit.left) >= cl[0] + cm and num(hit.right) <= cl[0] + cl[2] - cm;
            const y_in = num(hit.top) >= cl[1] + cm and num(hit.bottom) <= cl[1] + cl[3] - cm;
            if (!x_in and !y_in) return false;
        }
    }
    const left = x0 + num(hit.left) - q[0];
    const top = y0 + num(hit.top) - q[1];
    if (left < 0 or top < 0 or left != @floor(left) or top != @floor(top) or left + num(hit.right - hit.left) > w or top + num(hit.bottom - hit.top) > h) return false;
    table.fill(g);
    const sx: usize = @intFromFloat(left);
    var sy: usize = @intFromFloat(top);
    const dl: usize = @intCast(hit.left - t.ox);
    const dr: usize = @intCast(hit.right - t.ox);
    var row = hit.top;
    while (row < hit.bottom) : ({
        row += 1;
        sy += 1;
    }) {
        const dst_line = t.rowSlice(row)[dl..dr];
        const src_line = mask.data[sy * mask.stride + sx ..][0..dst_line.len];
        if (blend == .over) {
            for (dst_line, src_line) |*dst, a| {
                if (a == 0) continue;
                const inv = table.inv_a[a];
                if (inv <= 0.0001) {
                    dst.* = pixel(table.pre255[a]);
                } else {
                    const bg: Color = @floatFromInt(dst.*);
                    dst.* = pixel(table.pre255[a] + bg * splat(inv));
                }
            }
        } else {
            for (dst_line, src_line) |*dst, a| {
                if (a != 0) blendPixel(dst, table.entries[a], blend);
            }
        }
    }
    return true;
}

fn paintGlyph(t: Target, i: *const Instance, mask: TextureView, clip: Box, stops: []align(1) const Stop, clip_tex: TextureView, table: *GlyphTable, comptime blend: Blend) void {
    if (mask.empty()) return;
    const fr = Frame.init(i);
    const hit = fr.worldBounds(i.rect, if (fr.transformed) 1.0 else 0.0, clip);
    if (hit.empty()) return;
    const g = GlyphInk.init(i);
    if (!fr.transformed and fastGlyph(t, i, mask, hit, g, table, blend)) return;
    const q = i.rect;
    const uv = i.uv;
    const has_grad = i.params[2] >= 0.5;
    const fw = num(mask.w);
    const fh = num(mask.h);
    const hx = 0.5 / fw;
    const hy = 0.5 / fh;
    const pre_clip = if (i.transform1[3] < 0.5) PreRect.init(i.clip, i.clip_radii) else PreRect{};
    const pre_ok2 = if (has_grad) PreOklab2.init(i) else PreOklab2{};

    var row = hit.top;
    while (row < hit.bottom) : (row += 1) {
        const line = t.rowSlice(row);
        const wy = num(row) + 0.5;
        var col = hit.left;
        while (col < hit.right) : (col += 1) {
            const wx = num(col) + 0.5;
            const op = clipOpacityPre(i, wx, wy, fr, pre_clip, clip_tex);
            if (op <= 0.0) continue;
            const lp = fr.toLocal(wx, wy);
            const cov = if (fr.transformed) fr.localCoverage(wx, wy, q, @splat(0)) else areaCoverage(lp[0], lp[1], q);
            if (cov <= 0.0) continue;
            var u = uv[0] + (lp[0] - q[0]) / q[2] * (uv[2] - uv[0]);
            var v = uv[1] + (lp[1] - q[1]) / q[3] * (uv[3] - uv[1]);
            if (fr.transformed) {
                u = std.math.clamp(u, uv[0] + hx, uv[2] - hx);
                v = std.math.clamp(v, uv[1] + hy, uv[3] - hy);
            }
            const raw_a = mask.sampleAlphaBilinear(u, v);
            if (raw_a <= 0.0) continue;
            if (!has_grad) {
                const ink = g.at(raw_a) * splat(cov * (op / @max(i.params[3], 1e-6)));
                blendPixel(&line[@intCast(col - t.ox)], ink, blend);
            } else {
                const gc = evalPaintPre(i, stops, pre_ok2, lp[0], lp[1]);
                const inv_a = if (gc[3] > 0) 1.0 / gc[3] else 0.0;
                const r = gc[2] * inv_a;
                const gr = gc[1] * inv_a;
                const b = gc[0] * inv_a;
                const l = 0.25 * r + 0.5 * gr + 0.25 * b;
                const k = unit(3.0 - 4.0 * (r * 0.30 + gr * 0.59 + b * 0.11)) * i.inner[0] + i.inner[1];
                const val = raw_a * (k + 1.0) / (k * raw_a + 1.0);
                const ca = unit(val + val * (1.0 - val) * ((i.radii[0] * l + i.radii[1]) * val + (i.radii[2] * l + i.radii[3])));
                blendPixel(&line[@intCast(col - t.ox)], gc * splat(ca * cov * op), blend);
            }
        }
    }
}

fn paintColorGlyph(t: Target, i: *const Instance, color_tex: TextureView, clip: Box, clip_tex: TextureView, comptime blend: Blend) void {
    if (color_tex.empty()) return;
    const fr = Frame.init(i);
    const hit = if (fr.transformed) fr.worldBounds(i.rect, 1.0, clip) else centers(i.rect, clip);
    if (hit.empty()) return;
    const q = i.rect;
    const uv = i.uv;
    const fw = num(color_tex.w);
    const fh = num(color_tex.h);
    const hx = 0.5 / fw;
    const hy = 0.5 / fh;

    var row = hit.top;
    while (row < hit.bottom) : (row += 1) {
        const line = t.rowSlice(row);
        const wy = num(row) + 0.5;
        var col = hit.left;
        while (col < hit.right) : (col += 1) {
            const wx = num(col) + 0.5;
            const op = clipOpacity(i, wx, wy, fr, clip_tex);
            if (op <= 0.0) continue;
            const lp = fr.toLocal(wx, wy);
            const cov = if (fr.transformed) fr.localCoverage(wx, wy, q, @splat(0)) else 1.0;
            if (cov <= 0.0) continue;
            var u = uv[0] + (lp[0] - q[0]) / q[2] * (uv[2] - uv[0]);
            var v = uv[1] + (lp[1] - q[1]) / q[3] * (uv[3] - uv[1]);
            if (fr.transformed) {
                u = std.math.clamp(u, uv[0] + hx, uv[2] - hx);
                v = std.math.clamp(v, uv[1] + hy, uv[3] - hy);
            }
            const texel = color_tex.sampleBilinear(u, v);
            blendPixel(&line[@intCast(col - t.ox)], texel * splat(i.color[3] * cov * op), blend);
        }
    }
}

/// Fast 4-pixel-wide premultiplied BGRA8 alpha-over slice compositor.
fn blendBgraSlice(dst: []Pixel, src: []const Pixel, comptime blend: Blend) void {
    if (blend == .copy) {
        @memcpy(dst, src);
        return;
    }
    var k: usize = 0;
    if (blend == .over) {
        while (k + 4 <= dst.len) : (k += 4) {
            const s0 = src[k];
            const s1 = src[k + 1];
            const s2 = src[k + 2];
            const s3 = src[k + 3];
            const a_or = s0[3] | s1[3] | s2[3] | s3[3];
            if (a_or == 0) continue;
            const a_and = s0[3] & s1[3] & s2[3] & s3[3];
            if (a_and == 255) {
                dst[k..][0..4].* = src[k..][0..4].*;
                continue;
            }
            inline for (0..4) |j| {
                const sp = src[k + j];
                if (sp[3] == 255) {
                    dst[k + j] = sp;
                } else if (sp[3] != 0) {
                    const fg: Color = @floatFromInt(sp);
                    const bg: Color = @floatFromInt(dst[k + j]);
                    const inv = splat(1.0 - num(sp[3]) * (1.0 / 255.0));
                    dst[k + j] = pixel(fg + bg * inv);
                }
            }
        }
    }
    while (k < dst.len) : (k += 1) {
        const sp = src[k];
        if (sp[3] == 255 and blend == .over) {
            dst[k] = sp;
        } else if (sp[3] != 0) {
            blendPixel(&dst[k], @as(Color, @floatFromInt(sp)) * splat(1.0 / 255.0), blend);
        }
    }
}

/// Blit a horizontal 1:1 span directly from a locked `TileSource` (scroll ring) with zero intermediate copy.
fn blitTileSourceRow(dst: []Pixel, ts: TileSource, sx_start: u32, sy: u32, comptime blend: Blend) void {
    const cy = @min(sy, ts.h - 1);
    const tile_row = cy / ts.tile_size;
    const ly = cy - tile_row * ts.tile_size;
    var off: usize = 0;
    while (off < dst.len) {
        const sx = @min(sx_start + @as(u32, @intCast(off)), ts.w - 1);
        const col = sx / ts.tile_size;
        const lx = sx - col * ts.tile_size;
        const tw = @min(ts.tile_size, ts.w - col * ts.tile_size);
        const run: usize = @min(dst.len - off, @as(usize, tw - lx));
        const e = ts.entryAt(col, tile_row);
        const out = dst[off..][0..run];
        switch (e.kind) {
            .empty => {
                if (blend == .copy) @memset(out, .{ 0, 0, 0, 0 });
            },
            .solid => {
                if (e.solid[3] == 0) {
                    if (blend == .copy) @memset(out, .{ 0, 0, 0, 0 });
                } else if (blend == .copy or (blend == .over and e.solid[3] == 255)) {
                    @memset(out, e.solid);
                } else {
                    blendRun(out, @as(Color, @floatFromInt(e.solid)) * splat(1.0 / 255.0), blend);
                }
            },
            .surface => {
                if (!e.coarse and e.im.w > 0 and e.im.h > 0) {
                    blendBgraSlice(out, e.im.row(ly)[lx..][0..run], blend);
                } else if (e.im.w > 0 and e.im.h > 0) {
                    const th = @min(ts.tile_size, ts.h - tile_row * ts.tile_size);
                    for (0..run) |j| {
                        const sp = TileSource.sampleCoarseEntry(e.im, lx + @as(u32, @intCast(j)), ly, tw, th);
                        if (blend == .copy or (blend == .over and sp[3] == 255)) {
                            out[j] = sp;
                        } else if (sp[3] != 0) {
                            blendPixel(&out[j], @as(Color, @floatFromInt(sp)) * splat(1.0 / 255.0), blend);
                        }
                    }
                }
            },
        }
        off += run;
    }
}

// ── Image / Texture Quad (all formats, arbitrary size, UV, grayscale, NV12) ─

fn paintImage(t: Target, i: *const Instance, img: TextureView, chroma: TextureView, clip: Box, clip_tex: TextureView, comptime blend: Blend) void {
    if (img.empty()) return;
    const fr = Frame.init(i);
    const hit = fr.worldBounds(i.rect, 0.5, clip);
    if (hit.empty()) return;
    const q = i.rect;
    const uv = i.uv;
    const du = @abs(uv[2] - uv[0]) / @max(q[2], 1.0);
    const dv = @abs(uv[3] - uv[1]) / @max(q[3], 1.0);
    const crisp = i.params[2] > 0.5;
    const tint = premul(i.color);
    const mode = i.params[1];
    const pre_outer = if (!fr.transformed) PreRect.init(q, i.radii) else PreRect{};
    const pre_clip = if (i.transform1[3] < 0.5) PreRect.init(i.clip, i.clip_radii) else PreRect{};

    // Fast path: 1:1 axis-aligned integer BGRA8 copy / blend (supports scroll ring TileSource,
    // flat canvases, rounded corners AND Apple continuous squircle clips!).
    const simple_clip = i.transform1[3] > 2.5 or i.transform1[3] < 0.5;
    if (!fr.transformed and mode < 0.5 and !crisp and (img.format == .bgra8 or img.tile_src != null) and simple_clip and
        std.meta.eql(i.color, Rect{ 1, 1, 1, 1 }) and i.params[3] >= 0.9999 and
        q[0] == @floor(q[0]) and q[1] == @floor(q[1]) and
        @abs((uv[2] - uv[0]) * num(img.w) - q[2]) < 0.001 and @abs((uv[3] - uv[1]) * num(img.h) - q[3]) < 0.001)
    {
        const u0_px = uv[0] * num(img.w);
        const v0_px = uv[1] * num(img.h);
        if (u0_px == @floor(u0_px) and v0_px == @floor(v0_px) and u0_px >= 0 and v0_px >= 0) {
            const sx0: i32 = @intFromFloat(u0_px);
            const sy0: i32 = @intFromFloat(v0_px);
            const qx: i32 = @intFromFloat(q[0]);
            const qy: i32 = @intFromFloat(q[1]);
            const exact = hit.intersect(.{ .left = qx, .top = qy, .right = qx + @as(i32, @intFromFloat(q[2])), .bottom = qy + @as(i32, @intFromFloat(q[3])) });
            if (!exact.empty()) {
                const has_r = maxAbs4(i.radii) > 0.0;
                const outer_m = if (has_r) cornerMargin(i.radii) else 0.0;
                var row = exact.top;
                while (row < exact.bottom) : (row += 1) {
                    const line = t.rowSlice(row);
                    const wy = num(row) + 0.5;
                    const sy: u32 = @intCast(std.math.clamp(sy0 + (row - qy), 0, @as(i32, @intCast(img.h)) - 1));

                    // Determine interior safe span where both outer rect and clip have coverage == 1.0.
                    var span_l: i32 = exact.left;
                    var span_r: i32 = exact.right;
                    if (has_r) {
                        const xm = if (wy >= q[1] + outer_m and wy <= q[1] + q[3] - outer_m) @as(f32, 0.0) else outer_m;
                        span_l = @max(span_l, @as(i32, @intFromFloat(@ceil(q[0] + xm))));
                        span_r = @min(span_r, @as(i32, @intFromFloat(@floor(q[0] + q[2] - xm))));
                    }
                    if (span_r > span_l) {
                        if (clipRowSafeSpan(i, wy, span_l, span_r)) |cs| {
                            span_l = cs[0];
                            span_r = cs[1];
                        } else {
                            span_l = exact.right;
                            span_r = exact.left;
                        }
                    }

                    // Left edge (if clipped / rounded corner)
                    var col = exact.left;
                    const left_end = if (span_r > span_l) span_l else exact.right;
                    while (col < left_end) : (col += 1) {
                        const wx = num(col) + 0.5;
                        const cov = if (has_r) pre_outer.coverage(wx, wy, q, i.radii) else 1.0;
                        if (cov <= 0.0) continue;
                        const op = if (i.transform1[3] < 0.5) pre_clip.coverage(wx, wy, i.clip, i.clip_radii) else 1.0;
                        const a = cov * op;
                        if (a <= 0.0) continue;
                        const sx: u32 = @intCast(std.math.clamp(sx0 + (col - qx), 0, @as(i32, @intCast(img.w)) - 1));
                        const sp = img.rawPixelBGRA(sx, sy);
                        if (a >= 0.9999 and sp[3] == 255 and (blend == .over or blend == .copy)) {
                            line[@intCast(col - t.ox)] = sp;
                        } else if (sp[3] != 0 or blend == .copy) {
                            blendPixel(&line[@intCast(col - t.ox)], @as(Color, @floatFromInt(sp)) * splat(a * (1.0 / 255.0)), blend);
                        }
                    }

                    // Middle interior fast span (99%+ of pixels!)
                    if (span_r > span_l) {
                        const count: usize = @intCast(span_r - span_l);
                        const dl: usize = @intCast(span_l - t.ox);
                        const sx_u: u32 = @intCast(std.math.clamp(sx0 + (span_l - qx), 0, @as(i32, @intCast(img.w)) - 1));
                        if (img.tile_src) |ts| {
                            blitTileSourceRow(line[dl..][0..count], ts, sx_u, sy, blend);
                        } else if (sx_u + count <= img.w) {
                            const src_pixels: [*]const Pixel = @ptrCast(@alignCast(img.data.ptr + @as(usize, sy) * img.stride + @as(usize, sx_u) * 4));
                            blendBgraSlice(line[dl..][0..count], src_pixels[0..count], blend);
                        } else {
                            for (0..count) |j| {
                                const sx: u32 = @intCast(std.math.clamp(sx0 + (span_l + @as(i32, @intCast(j)) - qx), 0, @as(i32, @intCast(img.w)) - 1));
                                const sp = img.rawPixelBGRA(sx, sy);
                                if (blend == .copy or (blend == .over and sp[3] == 255)) {
                                    line[dl + j] = sp;
                                } else if (sp[3] != 0) {
                                    blendPixel(&line[dl + j], @as(Color, @floatFromInt(sp)) * splat(1.0 / 255.0), blend);
                                }
                            }
                        }

                        // Right edge
                        col = span_r;
                        while (col < exact.right) : (col += 1) {
                            const wx = num(col) + 0.5;
                            const cov = if (has_r) pre_outer.coverage(wx, wy, q, i.radii) else 1.0;
                            if (cov <= 0.0) continue;
                            const op = if (i.transform1[3] < 0.5) pre_clip.coverage(wx, wy, i.clip, i.clip_radii) else 1.0;
                            const a = cov * op;
                            if (a <= 0.0) continue;
                            const sx: u32 = @intCast(std.math.clamp(sx0 + (col - qx), 0, @as(i32, @intCast(img.w)) - 1));
                            const sp = img.rawPixelBGRA(sx, sy);
                            if (a >= 0.9999 and sp[3] == 255 and (blend == .over or blend == .copy)) {
                                line[@intCast(col - t.ox)] = sp;
                            } else if (sp[3] != 0 or blend == .copy) {
                                blendPixel(&line[@intCast(col - t.ox)], @as(Color, @floatFromInt(sp)) * splat(a * (1.0 / 255.0)), blend);
                            }
                        }
                    }
                }
                return;
            }
        }
    }

    var row = hit.top;
    while (row < hit.bottom) : (row += 1) {
        const line = t.rowSlice(row);
        const wy = num(row) + 0.5;
        var col = hit.left;
        while (col < hit.right) : (col += 1) {
            const wx = num(col) + 0.5;
            const cov = if (!fr.transformed) pre_outer.coverage(wx, wy, q, i.radii) else fr.localCoverage(wx, wy, q, i.radii);
            if (cov <= 0.0) continue;
            const op = clipOpacityPre(i, wx, wy, fr, pre_clip, clip_tex);
            if (op <= 0.0) continue;
            const lp = fr.toLocal(wx, wy);
            const u = uv[0] + (lp[0] - q[0]) / q[2] * (uv[2] - uv[0]);
            const v = uv[1] + (lp[1] - q[1]) / q[3] * (uv[3] - uv[1]);
            var sample = img.sampleClamped(u, v, uv, crisp, du, dv);
            if (mode > 1.5 and !chroma.empty()) {
                // NV12 YUV
                const cs_mode = mode - 2.0;
                const gray = cs_mode > 7.5;
                const yuv_sel = cs_mode - (if (gray) @as(f32, 8.0) else 0.0);
                const full_range = yuv_sel > 2.5;
                const std_sel = yuv_sel - (if (full_range) @as(f32, 3.0) else 0.0);
                const kr: f32 = if (std_sel < 0.5) 0.299 else if (std_sel < 1.5) 0.2126 else 0.2627;
                const kb: f32 = if (std_sel < 0.5) 0.114 else if (std_sel < 1.5) 0.0722 else 0.0593;
                const sx_ratio = num(img.w) / (num(chroma.w) * 2.0);
                const sy_ratio = num(img.h) / (num(chroma.h) * 2.0);
                const uv_c = chroma.sampleClamped(u * sx_ratio, v * sy_ratio, .{ uv[0] * sx_ratio, uv[1] * sy_ratio, uv[2] * sx_ratio, uv[3] * sy_ratio }, crisp, du * sx_ratio, dv * sy_ratio);
                var yv = sample[0];
                var cb = uv_c[0] - 0.50196081;
                var cr = uv_c[1] - 0.50196081;
                if (!full_range) {
                    yv = (yv - 0.0627451) * 1.1643835;
                    cb *= 1.1383928;
                    cr *= 1.1383928;
                }
                const r = unit(yv + 2.0 * (1.0 - kr) * cr);
                const b = unit(yv + 2.0 * (1.0 - kb) * cb);
                const g = unit((yv - kr * r - kb * b) / (1.0 - kr - kb));
                if (gray) {
                    const lum = 0.2126 * r + 0.7152 * g + 0.0722 * b;
                    sample = .{ lum, lum, lum, 1.0 };
                } else {
                    sample = .{ b, g, r, 1.0 };
                }
            } else if (mode > 0.5) {
                const lum = 0.0722 * sample[0] + 0.7152 * sample[1] + 0.2126 * sample[2];
                sample = .{ lum, lum, lum, sample[3] };
            }
            const out = Color{ sample[0] * tint[0], sample[1] * tint[1], sample[2] * tint[2], sample[3] * tint[3] } * splat(cov * op);
            blendPixel(&line[@intCast(col - t.ox)], out, blend);
        }
    }
}

// ── Separable Q15 Gaussian Blur & Box Downsample ─

pub const GaussianKernel = struct {
    radius: usize,
    weights: [33]u32 = undefined,

    pub fn init(radius_i32: i32, sigma: f32) GaussianKernel {
        const radius: usize = @intCast(std.math.clamp(radius_i32, 0, 32));
        var k = GaussianKernel{ .radius = radius };
        if (radius == 0 or sigma <= 0) {
            k.weights[0] = 32768;
            return k;
        }
        var values: [33]f32 = undefined;
        var sum: f32 = 1.0;
        for (1..radius + 1) |j| {
            values[j] = @exp(-0.5 * num(j * j) / (sigma * sigma));
            sum += 2.0 * values[j];
        }
        k.weights[0] = 32768;
        for (1..radius + 1) |j| {
            k.weights[j] = @intFromFloat(@round(32768.0 * values[j] / sum));
            k.weights[0] -|= 2 * k.weights[j];
        }
        return k;
    }

    pub fn pass(k: *const GaussianKernel, src: Image, dst: Image, area: Box, comptime horizontal: bool) void {
        const hit = area.intersect(Box.full(dst.w, dst.h));
        if (hit.empty()) return;
        const x0: usize = @intCast(hit.left);
        const x1: usize = @intCast(hit.right);
        const y0: usize = @intCast(hit.top);
        const y1: usize = @intCast(hit.bottom);
        const rows_n = y1 - y0;
        const StripCtx = struct {
            k: *const GaussianKernel,
            src: Image,
            dst: Image,
            x0: usize,
            x1: usize,
            y0: usize,
            y1: usize,
            strip: usize,
        };
        const runRange = struct {
            fn work(raw: ?*anyopaque, idx: usize) callconv(.c) void {
                const c: *const StripCtx = @ptrCast(@alignCast(raw.?));
                const sy0 = c.y0 + idx * c.strip;
                const sy1 = @min(c.y1, sy0 + c.strip);
                for (sy0..sy1) |y| {
                    const line = c.dst.row(y);
                    var x = c.x0;
                    while (x < c.x1) {
                        if (x + 4 <= c.x1 and (!horizontal or (x >= c.k.radius and x + 4 + c.k.radius <= c.src.w))) {
                            c.k.group(4, c.src, line, x, y, horizontal);
                            x += 4;
                        } else {
                            c.k.group(1, c.src, line, x, y, horizontal);
                            x += 1;
                        }
                    }
                }
            }
        }.work;
        if (rows_n >= 16 and (x1 - x0) * rows_n >= 4096) {
            const strip: usize = @max(4, (rows_n + 7) / 8);
            const chunks = (rows_n + strip - 1) / strip;
            var sctx = StripCtx{ .k = k, .src = src, .dst = dst, .x0 = x0, .x1 = x1, .y0 = y0, .y1 = y1, .strip = strip };
            surface.dispatchParallel(chunks, &sctx, runRange);
        } else {
            var sctx = StripCtx{ .k = k, .src = src, .dst = dst, .x0 = x0, .x1 = x1, .y0 = y0, .y1 = y1, .strip = rows_n };
            runRange(&sctx, 0);
        }
    }

    inline fn group(k: *const GaussianKernel, comptime n: usize, src: Image, line: []Pixel, x: usize, y: usize, comptime hor: bool) void {
        const V = @Vector(n * 4, u32);
        const B = @Vector(n * 4, u8);
        const base: B = @bitCast(src.row(y)[x..][0..n].*);
        var sum = @as(V, @intCast(base)) * @as(V, @splat(k.weights[0]));
        for (1..k.radius + 1) |j| {
            const a = if (hor) src.row(y)[x -| j..] else src.row(y -| j)[x..];
            const b = if (hor) src.row(y)[@min(src.w - 1, x + j)..] else src.row(@min(src.h - 1, y + j))[x..];
            const lo: B = @bitCast(a[0..n].*);
            const hi: B = @bitCast(b[0..n].*);
            sum += (@as(V, @intCast(lo)) + @as(V, @intCast(hi))) * @as(V, @splat(k.weights[j]));
        }
        const res: B = @intCast((sum + @as(V, @splat(16384))) >> @splat(15));
        line[x..][0..n].* = @bitCast(res);
    }
};

/// Downsample and blur a backdrop rectangle from `readPixel` into `out` (sized `bk.width × bk.height`).
/// Uses Accelerate `vImageTentConvolve_ARGB8888` for large radii (> 32) and exact Q15 SIMD Gaussian otherwise.
pub fn computeBackdropBlur(
    scratch: std.mem.Allocator,
    read_ctx: *const anyopaque,
    read_pixel: *const fn (*const anyopaque, i32, i32) Pixel,
    out: Image,
    bk: *const Backdrop,
    region: SampleRegion,
) !void {
    if (region.output.empty() or bk.width == 0 or bk.height == 0) return;
    const total = @as(usize, bk.width) * bk.height;
    const down = @max(1, bk.down.down);
    const ox = bk.down.origin[0];
    const oy = bk.down.origin[1];
    const lim_x = bk.down.limit[0];
    const lim_y = bk.down.limit[1];

    const down_buf = if (bk.has_blur == 0) out else blk: {
        const mem = try scratch.alloc(Pixel, total);
        break :blk Image{ .base = mem.ptr, .stride = bk.width, .w = bk.width, .h = bk.height };
    };
    defer if (bk.has_blur != 0) scratch.free(down_buf.base[0..total]);

    // Step 1: Box downsample (parallelized over rows when large)
    const down_hit = region.down.intersect(Box.full(bk.width, bk.height));
    if (!down_hit.empty()) {
        const DownCtx = struct {
            ctx: *const anyopaque,
            read: *const fn (*const anyopaque, i32, i32) Pixel,
            dst: Image,
            hit: Box,
            ox: i32,
            oy: i32,
            lim_x: i32,
            lim_y: i32,
            down: i32,
        };
        var dctx = DownCtx{ .ctx = read_ctx, .read = read_pixel, .dst = down_buf, .hit = down_hit, .ox = ox, .oy = oy, .lim_x = lim_x, .lim_y = lim_y, .down = down };
        const rows_n: usize = @intCast(down_hit.bottom - down_hit.top);
        const runRow = struct {
            fn work(ptr: ?*anyopaque, idx: usize) callconv(.c) void {
                const c: *const DownCtx = @ptrCast(@alignCast(ptr.?));
                const dy: i32 = c.hit.top + @as(i32, @intCast(idx));
                const line = c.dst.row(@intCast(dy));
                const sy0 = c.oy + dy * c.down;
                const inv: f32 = 1.0 / num(c.down * c.down);
                var dx = c.hit.left;
                while (dx < c.hit.right) : (dx += 1) {
                    const sx0 = c.ox + dx * c.down;
                    var sum: @Vector(4, u32) = @splat(0);
                    var j: i32 = 0;
                    while (j < c.down) : (j += 1) {
                        const py = std.math.clamp(sy0 + j, 0, c.lim_y);
                        var k: i32 = 0;
                        while (k < c.down) : (k += 1) {
                            const px = std.math.clamp(sx0 + k, 0, c.lim_x);
                            sum += @intCast(c.read(c.ctx, px, py));
                        }
                    }
                    line[@intCast(dx)] = pixel(@as(Color, @floatFromInt(sum)) * splat(inv));
                }
            }
        }.work;
        if (rows_n >= 16 and @as(usize, @intCast(down_hit.right - down_hit.left)) * rows_n >= 4096) {
            surface.dispatchParallel(rows_n, &dctx, runRow);
        } else {
            for (0..rows_n) |idx| runRow(&dctx, idx);
        }
    }

    if (bk.has_blur == 0) return;

    // Step 2: Separable Gaussian blur
    const full_down = down_hit.left == 0 and down_hit.top == 0 and down_hit.right == bk.width and down_hit.bottom == bk.height;
    if (full_down and (bk.blur_h.radius > 32 or bk.blur_v.radius > 32)) {
        // Accelerate vImage Tent/Box cascade for huge blur radii
        const kw: u32 = @intCast(@max(3, (@as(u32, @intCast(bk.blur_h.radius)) * 2 + 1) | 1));
        const kh: u32 = @intCast(@max(3, (@as(u32, @intCast(bk.blur_v.radius)) * 2 + 1) | 1));
        var vsrc = surface.vImage_Buffer{ .data = @ptrCast(down_buf.base), .height = bk.height, .width = bk.width, .rowBytes = down_buf.stride * 4 };
        var vdst = surface.vImage_Buffer{ .data = @ptrCast(out.base), .height = bk.height, .width = bk.width, .rowBytes = out.stride * 4 };
        const tmp_size = surface.vImageTentConvolve_ARGB8888(&vsrc, &vdst, null, 0, 0, kh, kw, null, surface.kvImageEdgeExtend | surface.kvImageGetTempBufferSize);
        if (tmp_size > 0) {
            const tmp = try scratch.alloc(u8, @intCast(tmp_size));
            defer scratch.free(tmp);
            _ = surface.vImageTentConvolve_ARGB8888(&vsrc, &vdst, tmp.ptr, 0, 0, kh, kw, null, surface.kvImageEdgeExtend);
            return;
        }
    }

    const mid_mem = try scratch.alloc(Pixel, total);
    defer scratch.free(mid_mem);
    const mid = Image{ .base = mid_mem.ptr, .stride = bk.width, .w = bk.width, .h = bk.height };
    const kh = GaussianKernel.init(bk.blur_h.radius, bk.blur_h.sigma);
    const kv = GaussianKernel.init(bk.blur_v.radius, bk.blur_v.sigma);
    kh.pass(down_buf, mid, region.horizontal, true);
    kv.pass(mid, out, region.output, false);
}

/// Fast NEON 4x4 block average from a contiguous non-coarse tile image.
inline fn block4x4Image(im: Image, lx: usize, ly: usize) Color {
    const Wide = @Vector(16, u16);
    var sum: Wide = @splat(0);
    inline for (0..4) |dy| {
        const vals: @Vector(16, u8) = @bitCast(im.row(ly + dy)[lx..][0..4].*);
        sum += @intCast(vals);
    }
    const pairs = @shuffle(u16, sum, undefined, @Vector(8, i32){ 0, 1, 2, 3, 4, 5, 6, 7 }) +
        @shuffle(u16, sum, undefined, @Vector(8, i32){ 8, 9, 10, 11, 12, 13, 14, 15 });
    const total = @shuffle(u16, pairs, undefined, @Vector(4, i32){ 0, 1, 2, 3 }) +
        @shuffle(u16, pairs, undefined, @Vector(4, i32){ 4, 5, 6, 7 });
    return @as(Color, @floatFromInt(total)) * splat(1.0 / 16.0);
}

inline fn tileSourceBlock4(ts: TileSource, x: u32, y: u32) ?Color {
    if (ts.empty() or x + 4 > ts.w or y + 4 > ts.h) return null;
    const col = x / ts.tile_size;
    const row = y / ts.tile_size;
    const lx = x - col * ts.tile_size;
    const ly = y - row * ts.tile_size;
    if (lx + 4 > ts.tile_size or ly + 4 > ts.tile_size) return null;
    const e = ts.entryAt(col, row);
    return switch (e.kind) {
        .empty => @as(Color, @splat(0)),
        .solid => @floatFromInt(e.solid),
        .surface => if (!e.coarse and e.im.w >= lx + 4 and e.im.h >= ly + 4) block4x4Image(e.im, lx, ly) else null,
    };
}

pub const BackdropStack = struct {
    base: TileSource,
    fg: ?TileSource = null,
    scroll: ?TileSource = null,
    scroll_view: Box = std.mem.zeroes(Box),
    scroll_ring_y: u32 = 0,
    scroll_ring_h: u32 = 0,
    scroll_uniform: bool = false,
    scroll_shell_box: Box = std.mem.zeroes(Box),
    scroll_shell_radius: f32 = 0,
    has_shell: bool = false,
    has_underlay: bool = false,
    underlay_box: Box = std.mem.zeroes(Box),
    has_extra_layers: bool = false,
    fallback_ctx: *const anyopaque,
    fallback_read: *const fn (*const anyopaque, i32, i32) Pixel,

    inline fn shellCovers4(self: *const BackdropStack, x: i32, y: i32) bool {
        if (!self.has_shell) return true;
        const dx: f32 = @floatFromInt(@min(x - self.scroll_shell_box.left, self.scroll_shell_box.right - x - 4));
        const dy: f32 = @floatFromInt(@min(y - self.scroll_shell_box.top, self.scroll_shell_box.bottom - y - 4));
        return @max(dx, dy) >= self.scroll_shell_radius;
    }

    inline fn sample4(self: *const BackdropStack, sx: i32, sy: i32, lim_x: i32, lim_y: i32) Pixel {
        if (!self.has_extra_layers and sx >= 0 and sy >= 0 and sx + 3 <= lim_x and sy + 3 <= lim_y) {
            const hits_underlay = self.has_underlay and
                sx + 4 > self.underlay_box.left and sx < self.underlay_box.right and
                sy + 4 > self.underlay_box.top and sy < self.underlay_box.bottom;
            if (!hits_underlay) {
                const ux: u32 = @intCast(sx);
                const uy: u32 = @intCast(sy);
                if (self.scroll) |sc| {
                    const sv = self.scroll_view;
                    if (sx + 4 <= sv.left or sx >= sv.right or sy + 4 <= sv.top or sy >= sv.bottom) {
                        if (self.fg == null) {
                            if (tileSourceBlock4(self.base, ux, uy)) |bc| return pixel(bc);
                        }
                    } else if (sx >= sv.left and sx + 4 <= sv.right and sy >= sv.top and sy + 4 <= sv.bottom and self.shellCovers4(sx, sy)) {
                        const rel_y: u32 = @intCast(sy - sv.top);
                        const ry: u32 = (self.scroll_ring_y + rel_y) % self.scroll_ring_h;
                        if (ry + 4 <= self.scroll_ring_h) {
                            if (tileSourceBlock4(sc, @intCast(sx - sv.left), ry)) |ink| {
                                if (self.scroll_uniform or ink[3] >= 254.99) return pixel(ink);
                                if (tileSourceBlock4(self.base, ux, uy)) |bc| {
                                    return pixel(ink + bc * splat(1.0 - ink[3] * (1.0 / 255.0)));
                                }
                            }
                        }
                    }
                } else if (self.fg) |fg| {
                    if (tileSourceBlock4(fg, ux, uy)) |fc| {
                        if (fc[3] >= 254.99) return pixel(fc);
                        if (tileSourceBlock4(self.base, ux, uy)) |bc| {
                            if (fc[3] <= 0.0) return pixel(bc);
                            return pixel(fc + bc * splat(1.0 - fc[3] * (1.0 / 255.0)));
                        }
                    }
                } else {
                    if (tileSourceBlock4(self.base, ux, uy)) |bc| return pixel(bc);
                }
            }
        }
        var sum: @Vector(4, u32) = @splat(0);
        inline for (0..4) |j| {
            const py = std.math.clamp(sy + @as(i32, @intCast(j)), 0, lim_y);
            inline for (0..4) |k| {
                const px = std.math.clamp(sx + @as(i32, @intCast(k)), 0, lim_x);
                sum += @intCast(self.fallback_read(self.fallback_ctx, px, py));
            }
        }
        return pixel(@as(Color, @floatFromInt(sum)) * splat(1.0 / 16.0));
    }
};

/// Fast tile-direct backdrop downsample + parallel Gaussian blur using a caller-owned
/// reusable scratch buffer (zero per-pass `malloc`/`free`, O(1) solid tile reads, NEON 4x4).
pub fn computeBackdropBlurFast(
    alloc_mem: std.mem.Allocator,
    scratch_buf: *std.ArrayList(Pixel),
    stack: *const BackdropStack,
    out: Image,
    bk: *const Backdrop,
    region: SampleRegion,
) !void {
    if (region.output.empty() or bk.width == 0 or bk.height == 0) return;
    const total = @as(usize, bk.width) * bk.height;
    const down = @max(1, bk.down.down);
    const ox = bk.down.origin[0];
    const oy = bk.down.origin[1];
    const lim_x = bk.down.limit[0];
    const lim_y = bk.down.limit[1];

    const need_scratch = if (bk.has_blur == 0) 0 else 2 * total;
    if (need_scratch > scratch_buf.items.len) {
        try scratch_buf.resize(alloc_mem, need_scratch);
    }
    const down_buf = if (bk.has_blur == 0) out else Image{
        .base = scratch_buf.items.ptr,
        .stride = bk.width,
        .w = bk.width,
        .h = bk.height,
    };

    const down_hit = region.down.intersect(Box.full(bk.width, bk.height));
    if (!down_hit.empty()) {
        const rows_n: usize = @intCast(down_hit.bottom - down_hit.top);
        const strip: usize = if (rows_n >= 16 and @as(usize, @intCast(down_hit.right - down_hit.left)) * rows_n >= 4096)
            @max(4, (rows_n + 7) / 8)
        else
            rows_n;
        const chunks = (rows_n + strip - 1) / strip;
        const DownCtx = struct {
            stack: *const BackdropStack,
            dst: Image,
            hit: Box,
            ox: i32,
            oy: i32,
            lim_x: i32,
            lim_y: i32,
            down: i32,
            strip: usize,
        };
        var dctx = DownCtx{
            .stack = stack,
            .dst = down_buf,
            .hit = down_hit,
            .ox = ox,
            .oy = oy,
            .lim_x = lim_x,
            .lim_y = lim_y,
            .down = down,
            .strip = strip,
        };
        const runStrip = struct {
            fn work(ptr: ?*anyopaque, idx: usize) callconv(.c) void {
                const c: *const DownCtx = @ptrCast(@alignCast(ptr.?));
                const r0 = c.hit.top + @as(i32, @intCast(idx * c.strip));
                const r1 = @min(c.hit.bottom, r0 + @as(i32, @intCast(c.strip)));
                if (c.down == 4) {
                    var dy = r0;
                    while (dy < r1) : (dy += 1) {
                        const line = c.dst.row(@intCast(dy));
                        const sy0 = c.oy + dy * 4;
                        var dx = c.hit.left;
                        while (dx < c.hit.right) : (dx += 1) {
                            line[@intCast(dx)] = c.stack.sample4(c.ox + dx * 4, sy0, c.lim_x, c.lim_y);
                        }
                    }
                } else {
                    const inv: f32 = 1.0 / num(c.down * c.down);
                    var dy = r0;
                    while (dy < r1) : (dy += 1) {
                        const line = c.dst.row(@intCast(dy));
                        const sy0 = c.oy + dy * c.down;
                        var dx = c.hit.left;
                        while (dx < c.hit.right) : (dx += 1) {
                            const sx0 = c.ox + dx * c.down;
                            var sum: @Vector(4, u32) = @splat(0);
                            var j: i32 = 0;
                            while (j < c.down) : (j += 1) {
                                const py = std.math.clamp(sy0 + j, 0, c.lim_y);
                                var k: i32 = 0;
                                while (k < c.down) : (k += 1) {
                                    const px = std.math.clamp(sx0 + k, 0, c.lim_x);
                                    sum += @intCast(c.stack.fallback_read(c.stack.fallback_ctx, px, py));
                                }
                            }
                            line[@intCast(dx)] = pixel(@as(Color, @floatFromInt(sum)) * splat(inv));
                        }
                    }
                }
            }
        }.work;
        if (chunks > 1) {
            surface.dispatchParallel(chunks, &dctx, runStrip);
        } else {
            runStrip(&dctx, 0);
        }
    }

    if (bk.has_blur == 0) return;

    const full_down = down_hit.left == 0 and down_hit.top == 0 and down_hit.right == bk.width and down_hit.bottom == bk.height;
    if (full_down and (bk.blur_h.radius > 32 or bk.blur_v.radius > 32)) {
        const kw: u32 = @intCast(@max(3, (@as(u32, @intCast(bk.blur_h.radius)) * 2 + 1) | 1));
        const kh: u32 = @intCast(@max(3, (@as(u32, @intCast(bk.blur_v.radius)) * 2 + 1) | 1));
        var vsrc = surface.vImage_Buffer{ .data = @ptrCast(down_buf.base), .height = bk.height, .width = bk.width, .rowBytes = down_buf.stride * 4 };
        var vdst = surface.vImage_Buffer{ .data = @ptrCast(out.base), .height = bk.height, .width = bk.width, .rowBytes = out.stride * 4 };
        const tmp_size = surface.vImageTentConvolve_ARGB8888(&vsrc, &vdst, null, 0, 0, kh, kw, null, surface.kvImageEdgeExtend | surface.kvImageGetTempBufferSize);
        if (tmp_size > 0) {
            const tmp = try alloc_mem.alloc(u8, @intCast(tmp_size));
            defer alloc_mem.free(tmp);
            _ = surface.vImageTentConvolve_ARGB8888(&vsrc, &vdst, tmp.ptr, 0, 0, kh, kw, null, surface.kvImageEdgeExtend);
            return;
        }
    }

    const mid = Image{ .base = scratch_buf.items.ptr + total, .stride = bk.width, .w = bk.width, .h = bk.height };
    const kh = GaussianKernel.init(bk.blur_h.radius, bk.blur_h.sigma);
    const kv = GaussianKernel.init(bk.blur_v.radius, bk.blur_v.sigma);
    kh.pass(down_buf, mid, region.horizontal, true);
    kv.pass(mid, out, region.output, false);
}

// ── Effect 1: Liquid Glass ─────────

const GlassTone = struct {
    gain: f32,
    offset: Color,
    low: Color,
    high: Color,
    offset255: Color,
    low255: Color,
    high255: Color,
    slope: f32,
    curve: bool,
    interpolate: bool,
    lut: [1025]f32 = undefined,
    lut255: [1025]f32 = undefined,

    fn init(i: *const Instance) GlassTone {
        const c = i.color;
        const tone = i.color2;
        const tint = 1.0 - c[3];
        const range = (tone[1] - tone[0]) * tint;
        const gain = range * tone[3];
        const low = Color{ c[2], c[1], c[0], 0 } * splat(c[3]);
        const offset = low + splat(tone[0] * tint);
        const high = low + splat(tint);
        var t = GlassTone{
            .gain = gain,
            .offset = offset,
            .low = low,
            .high = high,
            .offset255 = offset * splat(255.0),
            .low255 = low * splat(255.0),
            .high255 = high * splat(255.0),
            .slope = range - gain,
            .curve = tone[2] != 1.0,
            .interpolate = tone[2] >= 1.0 and tone[2] <= 2.0 and @abs(range) <= 1.0,
        };
        if (t.curve) for (0..t.lut.len) |j| {
            const l = num(j) * (1.0 / 1024.0);
            const inv = 1.0 - l;
            const p = if (tone[2] == 2.0) inv * inv else std.math.pow(f32, inv, tone[2]);
            const v = range * (1.0 - p) - gain * l;
            t.lut[j] = v;
            t.lut255[j] = v * 255.0;
        };
        return t;
    }

    inline fn apply(t: *const GlassTone, col: Color) Color {
        const l = col[0] * 0.0722 + col[1] * 0.7152 + col[2] * 0.2126;
        const corr = if (!t.curve) l * t.slope else blk: {
            const x = std.math.clamp(l * 1024.0, 0.0, 1024.0);
            const idx: usize = @min(1023, @as(usize, @intFromFloat(x)));
            break :blk t.lut[idx] + (t.lut[idx + 1] - t.lut[idx]) * (x - num(idx));
        };
        const v = col * splat(t.gain) + t.offset + splat(corr);
        return @min(t.high, @max(t.low, v));
    }

    /// Operates directly on [0..255] premultiplied BGRA channels.
    inline fn apply255Unclamped(t: *const GlassTone, col255: Color) Color {
        const l = col255[0] * 0.0722 + col255[1] * 0.7152 + col255[2] * 0.2126;
        const corr = if (!t.curve) l * t.slope else blk: {
            const x = std.math.clamp(l * (1024.0 / 255.0), 0.0, 1024.0);
            const idx: usize = @min(1023, @as(usize, @intFromFloat(x)));
            break :blk t.lut255[idx] + (t.lut255[idx + 1] - t.lut255[idx]) * (x - num(idx));
        };
        return @mulAdd(Color, col255, splat(t.gain), t.offset255) + splat(corr);
    }

    // The background sample is already filtered at the chosen blur tier.
    // Mix in the same color space for the byte and normalized scanlines.
    inline fn applyFrostedEdge(rgb: Color, raw: Color, edge_prof: f32, bleed: f32) Color {
        if (edge_prof <= 0.001 or bleed <= 0) return rgb;
        const k = bleed * edge_prof;
        return rgb * splat(1.0 - k) + raw * splat(k);
    }

    inline fn finish255(t: *const GlassTone, v255: Color, rim_w: f32, light255: f32, alpha: f32, dst: *Pixel, comptime blend: Blend) void {
        t.finish255Edge(v255, v255, 0.0, 0.0, rim_w, light255, alpha, dst, blend);
    }

    inline fn finish255Edge(t: *const GlassTone, v255: Color, raw255: Color, edge_prof: f32, bleed: f32, rim_w: f32, light255: f32, alpha: f32, dst: *Pixel, comptime blend: Blend) void {
        var rgb = applyFrostedEdge(@min(t.high255, @max(t.low255, v255)), raw255, edge_prof, bleed);
        if (rim_w > 0.0) {
            rgb = rgb * splat(1.0 - rim_w) + splat(light255 * rim_w);
        }
        if (alpha >= 0.9999) {
            const px = pixel(Color{ rgb[0], rgb[1], rgb[2], 255.0 });
            switch (blend) {
                .over, .copy => dst.* = px,
                .hole => dst.* = @splat(0),
            }
            return;
        }
        const out = Color{ rgb[0] * alpha, rgb[1] * alpha, rgb[2] * alpha, alpha * 255.0 };
        switch (blend) {
            .over => {
                const bg: Color = @floatFromInt(dst.*);
                dst.* = pixel(out + bg * splat(1.0 - alpha));
            },
            .hole => {
                const bg: Color = @floatFromInt(dst.*);
                dst.* = pixel(bg * splat(1.0 - alpha));
            },
            .copy => dst.* = pixel(out),
        }
    }
};

/// Fast pre-resolved vertical scanline into a flat BGRA8 blurred backdrop texture.
const LensScanline = struct {
    top: [*]const Pixel,
    bot: [*]const Pixel,
    max_col: u32,
    max_u: f32,
    weight: f32,

    inline fn init(lens: TextureView, sample_y: f32, uv1: f32, inv_down: f32, lim_u: f32, lim_v: f32) LensScanline {
        const max_v = @min(@max(0.0, lim_v - 0.5), num(lens.h - 1));
        const sy = std.math.clamp((sample_y - uv1) * inv_down - 0.5, 0.0, max_v);
        const r0: usize = @intFromFloat(sy);
        const r1 = @min(r0 + 1, lens.h - 1);
        const max_u = @min(@max(0.0, lim_u - 0.5), num(lens.w - 1));
        return .{
            .top = @ptrCast(@alignCast(lens.data.ptr + r0 * lens.stride)),
            .bot = @ptrCast(@alignCast(lens.data.ptr + r1 * lens.stride)),
            .max_col = @min(lens.w - 1, @as(u32, @intFromFloat(@ceil(max_u)))),
            .max_u = max_u,
            .weight = sy - num(r0),
        };
    }

    inline fn at255(sl: LensScanline, col: usize) Color {
        const c = @min(col, sl.max_col);
        const a: Color = @floatFromInt(sl.top[c]);
        const b: Color = @floatFromInt(sl.bot[c]);
        return a + (b - a) * splat(sl.weight);
    }

    inline fn sample255(sl: LensScanline, sample_x: f32, uv0: f32, inv_down: f32) Color {
        const sx = std.math.clamp((sample_x - uv0) * inv_down - 0.5, 0.0, sl.max_u);
        const c0: usize = @intFromFloat(sx);
        const c1 = @min(c0 + 1, sl.max_col);
        const a = sl.at255(c0);
        if (c0 == c1) return a;
        return a + (sl.at255(c1) - a) * splat(sx - num(c0));
    }
};

fn snellOffset(t: f32, bezel: f32) f32 {
    if (bezel <= 0.0 or t >= bezel) return 0.0;
    const u = 1.0 - @max(t, 0.0) / bezel;
    const u_sq = u * u;
    const v = 1.0 - u_sq * u_sq;
    const a = @sqrt(v * @sqrt(v));
    const b = u_sq * u;
    const sin = b / @sqrt(a * a + b * b);
    const st = sin * (2.0 / 3.0);
    const ct = @sqrt(1.0 - st * st);
    return ((b * ct - a * st) / (a * ct + b * st)) * 0.89442718;
}

fn domeOffset(t: f32, bezel: f32) f32 {
    if (bezel <= 0.0 or t >= bezel) return 0.0;
    const x = std.math.clamp(t / bezel, 0.0, 1.0);
    return 1.0 - @sqrt(x * (2.0 - x));
}

inline fn dispersionOffset(i: *const Instance, dist_in: f32) f32 {
    if (i.border[3] <= 0) return 0;
    return i.inner[1] * i.border[3] * domeOffset(dist_in, i.inner[0] * 0.5);
}

inline fn combineDispersedBgra(c0: Color, c1: Color, c2: Color, c3: Color, c4: Color) Color {
    // BGRA channel order: [0]=B (shallowest), [1]=G (mid), [2]=R (deepest), [3]=A.
    return Color{
        0.45 * c3[0] + 0.55 * c4[0],
        0.25 * c1[1] + 0.50 * c2[1] + 0.25 * c3[1],
        0.55 * c0[2] + 0.45 * c1[2],
        c2[3],
    };
}

fn paintGlass(t: Target, i: *const Instance, lens: TextureView, clip: Box, clip_tex: TextureView, comptime blend: Blend) void {
    if (lens.empty()) return;
    const fr = Frame.init(i);
    const hit = fr.worldBounds(i.rect, 1.0, clip);
    if (hit.empty()) return;
    const q = i.rect;
    const r_abs = Rect{ @abs(i.radii[0]), @abs(i.radii[1]), @abs(i.radii[2]), @abs(i.radii[3]) };
    const tone = GlassTone.init(i);
    const down = @max(1.0, i.params[2]);
    const inv_down = 1.0 / down;
    const inv_lw = 1.0 / num(lens.w);
    const inv_lh = 1.0 / num(lens.h);
    const lim_u = @max(0.5, i.uv[2] - 0.5);
    const lim_v = @max(0.5, i.uv[3] - 0.5);
    const pre_outer = if (!fr.transformed) PreRect.init(q, i.radii) else PreRect{};
    const pre_clip = if (i.transform1[3] < 0.5) PreRect.init(i.clip, i.clip_radii) else PreRect{};

    // Ultra-fast scanline interior path for axis-aligned BGRA8 backdrop lenses
    // Four output pixels per blur tap with flat-run memset and once-per-row Snell/rim/vertical lerp.
    const simple_clip = i.transform1[3] > 2.5 or i.transform1[3] < 0.5;
    if (!fr.transformed and simple_clip and lens.format == .bgra8 and lens.tile_src == null) {
        const margin = @max(cornerMargin(i.radii), i.inner[0], 3.0 * i.inner[3]) + 1.0;
        const inner_l_f = @ceil(q[0] + margin);
        const inner_r_f = @floor(q[0] + q[2] - margin);
        const is_down4 = down == 4.0 and i.uv[0] == @floor(i.uv[0]);
        const uv0_i: i32 = if (is_down4) @intFromFloat(i.uv[0]) else 0;

        const shadeEdge = struct {
            inline fn f(
                inst: *const Instance,
                lns: TextureView,
                tn: *const GlassTone,
                pout: PreRect,
                pclip: PreRect,
                r_a: Rect,
                wx: f32,
                wy: f32,
                inv_d: f32,
                lu: f32,
                lv: f32,
                dst: *Pixel,
            ) void {
                const cov = pout.coverage(wx, wy, inst.rect, inst.radii);
                if (cov <= 0.0) return;
                const op = if (inst.transform1[3] < 0.5) inst.params[3] * pclip.coverage(wx, wy, inst.clip, inst.clip_radii) else inst.params[3];
                const alpha = cov * op;
                if (alpha <= 0.0) return;
                const rq = inst.rect;
                const d = sdRoundRect(wx, wy, rq, r_a);
                const dist_in = @max(-d, 0.0);
                const crystal = inst.border[2] > 0.5;
                const in_refract = dist_in < inst.inner[0] and inst.inner[0] > 0.0 and inst.inner[1] > 0.0;
                const in_rim = inst.inner[2] > 0.0 and inst.inner[3] > 0.0 and dist_in < 3.0 * inst.inner[3];
                var base_disp: f32 = 0.0;
                var edge_prof: f32 = 0.0;
                var nx: f32 = 0.0;
                var ny: f32 = 0.0;
                if (in_refract or in_rim) {
                    const hw = rq[2] * 0.5;
                    const hh = rq[3] * 0.5;
                    const dx = wx - rq[0] - hw;
                    const dy = wy - rq[1] - hh;
                    const cr = cornerRadius(wx, wy, rq, r_a);
                    const rad = @min(cr, @min(hw, hh));
                    const ax = @abs(dx) - (hw - rad);
                    const ay = @abs(dy) - (hh - rad);
                    if (ax > 0.0 and ay > 0.0) {
                        const l = @sqrt(ax * ax + ay * ay);
                        nx = std.math.copysign(ax / l, dx);
                        ny = std.math.copysign(ay / l, dy);
                    } else if (ax > ay) {
                        nx = std.math.copysign(@as(f32, 1.0), dx);
                    } else {
                        ny = std.math.copysign(@as(f32, 1.0), dy);
                    }
                    if (in_refract) {
                        edge_prof = if (crystal) domeOffset(dist_in, inst.inner[0]) else snellOffset(dist_in, inst.inner[0]);
                        base_disp = inst.inner[1] * edge_prof;
                    }
                }
                const delta = dispersionOffset(inst, dist_in);
                const raw255 = if (delta > 0.0001) blk: {
                    const d0 = base_disp + delta;
                    const d1 = base_disp + 0.5 * delta;
                    const d3 = base_disp - 0.5 * delta;
                    const d4 = base_disp - delta;
                    const c0 = LensScanline.init(lns, wy - ny * d0, inst.uv[1], inv_d, lu, lv).sample255(wx - nx * d0, inst.uv[0], inv_d);
                    const c1 = LensScanline.init(lns, wy - ny * d1, inst.uv[1], inv_d, lu, lv).sample255(wx - nx * d1, inst.uv[0], inv_d);
                    const c2 = LensScanline.init(lns, wy - ny * base_disp, inst.uv[1], inv_d, lu, lv).sample255(wx - nx * base_disp, inst.uv[0], inv_d);
                    const c3 = LensScanline.init(lns, wy - ny * d3, inst.uv[1], inv_d, lu, lv).sample255(wx - nx * d3, inst.uv[0], inv_d);
                    const c4 = LensScanline.init(lns, wy - ny * d4, inst.uv[1], inv_d, lu, lv).sample255(wx - nx * d4, inst.uv[0], inv_d);
                    break :blk combineDispersedBgra(c0, c1, c2, c3, c4);
                } else blk: {
                    const sl = LensScanline.init(lns, wy - ny * base_disp, inst.uv[1], inv_d, lu, lv);
                    break :blk sl.sample255(wx - nx * base_disp, inst.uv[0], inv_d);
                };
                var rim_w: f32 = 0.0;
                var light255: f32 = 0.0;
                if (in_rim) {
                    const rr = dist_in / @max(inst.inner[3], 1e-4);
                    const ndl = @abs(nx * inst.border[0] + ny * inst.border[1]);
                    if (crystal) {
                        const spec = 0.54 + 0.46 * std.math.pow(f32, ndl, 1.25);
                        rim_w = inst.inner[2] * @exp(-rr * rr) * spec;
                        light255 = 255.0;
                    } else {
                        rim_w = inst.inner[2] * @exp(-rr * rr);
                        light255 = ndl * 255.0;
                    }
                }
                tn.finish255Edge(tn.apply255Unclamped(raw255), raw255, edge_prof, inst.grad[1], rim_w, light255, alpha, dst, blend);
            }
        }.f;

        var row = hit.top;
        while (row < hit.bottom) : (row += 1) {
            const line = t.rowSlice(row);
            const wy = num(row) + 0.5;
            var mid_l: i32 = hit.right;
            var mid_r: i32 = hit.left;
            if (inner_r_f > inner_l_f) {
                const bl: i32 = @intFromFloat(@max(num(hit.left), inner_l_f));
                const br: i32 = @intFromFloat(@min(num(hit.right), inner_r_f));
                if (br > bl) {
                    if (clipRowSafeSpan(i, wy, bl, br)) |cs| {
                        mid_l = cs[0];
                        mid_r = cs[1];
                    }
                }
            }
            if (mid_r <= mid_l) {
                var col = hit.left;
                while (col < hit.right) : (col += 1) {
                    shadeEdge(i, lens, &tone, pre_outer, pre_clip, r_abs, num(col) + 0.5, wy, inv_down, lim_u, lim_v, &line[@intCast(col - t.ox)]);
                }
                continue;
            }

            // Left rounded end
            var col = hit.left;
            while (col < mid_l) : (col += 1) {
                shadeEdge(i, lens, &tone, pre_outer, pre_clip, r_abs, num(col) + 0.5, wy, inv_down, lim_u, lim_v, &line[@intCast(col - t.ox)]);
            }

            // Middle scanline: geometry, alpha, Snell/dome refraction, rim & vertical scanline are constant across the row!
            const probe_x = num(@divTrunc(mid_l + mid_r, 2)) + 0.5;
            const cov = pre_outer.coverage(probe_x, wy, q, i.radii);
            const alpha = cov * i.params[3];
            if (alpha > 0.0) {
                const d = sdRoundRect(probe_x, wy, q, r_abs);
                const dist_in = @max(-d, 0.0);
                const crystal = i.border[2] > 0.5;
                const in_refract = dist_in < i.inner[0] and i.inner[0] > 0.0 and i.inner[1] > 0.0;
                const in_rim = i.inner[2] > 0.0 and i.inner[3] > 0.0 and dist_in < 3.0 * i.inner[3];
                const dy = wy - (q[1] + q[3] * 0.5);
                const ny: f32 = std.math.copysign(@as(f32, 1.0), dy);
                const edge_prof: f32 = if (in_refract) (if (crystal) domeOffset(dist_in, i.inner[0]) else snellOffset(dist_in, i.inner[0])) else 0.0;
                const base_disp: f32 = if (in_refract) i.inner[1] * edge_prof else 0.0;
                const sample_y = wy - ny * base_disp;
                var rim_w: f32 = 0.0;
                var light255: f32 = 0.0;
                if (in_rim) {
                    const rr = dist_in / @max(i.inner[3], 1e-4);
                    const ndl = @abs(ny * i.border[1]);
                    if (crystal) {
                        const spec = 0.54 + 0.46 * std.math.pow(f32, ndl, 1.25);
                        rim_w = i.inner[2] * @exp(-rr * rr) * spec;
                        light255 = 255.0;
                    } else {
                        rim_w = i.inner[2] * @exp(-rr * rr);
                        light255 = ndl * 255.0;
                    }
                }
                const sl = LensScanline.init(lens, sample_y, i.uv[1], inv_down, lim_u, lim_v);

                col = mid_l;
                const delta = dispersionOffset(i, dist_in);
                if (delta > 0.0001) {
                    const sl0 = LensScanline.init(lens, wy - ny * (base_disp + delta), i.uv[1], inv_down, lim_u, lim_v);
                    const sl1 = LensScanline.init(lens, wy - ny * (base_disp + 0.5 * delta), i.uv[1], inv_down, lim_u, lim_v);
                    const sl3 = LensScanline.init(lens, wy - ny * (base_disp - 0.5 * delta), i.uv[1], inv_down, lim_u, lim_v);
                    const sl4 = LensScanline.init(lens, wy - ny * (base_disp - delta), i.uv[1], inv_down, lim_u, lim_v);
                    while (col < mid_r) : (col += 1) {
                        const wx = num(col) + 0.5;
                        const raw255 = combineDispersedBgra(
                            sl0.sample255(wx, i.uv[0], inv_down),
                            sl1.sample255(wx, i.uv[0], inv_down),
                            sl.sample255(wx, i.uv[0], inv_down),
                            sl3.sample255(wx, i.uv[0], inv_down),
                            sl4.sample255(wx, i.uv[0], inv_down),
                        );
                        tone.finish255Edge(tone.apply255Unclamped(raw255), raw255, edge_prof, i.grad[1], rim_w, light255, alpha, &line[@intCast(col - t.ox)], blend);
                    }
                } else if (edge_prof > 0.001 and i.grad[1] > 0) {
                    while (col < mid_r) : (col += 1) {
                        const raw255 = sl.sample255(num(col) + 0.5, i.uv[0], inv_down);
                        tone.finish255Edge(tone.apply255Unclamped(raw255), raw255, edge_prof, i.grad[1], rim_w, light255, alpha, &line[@intCast(col - t.ox)], blend);
                    }
                } else if (is_down4) {
                    const max_u_span = @min(@as(f32, @floatFromInt(sl.max_col)), sl.max_u);
                    // Leading unaligned pixels before 4-pixel tap boundary
                    while (col < mid_r) {
                        const u_px = col - uv0_i;
                        if (col + 4 <= mid_r and u_px >= 2 and @mod(u_px - 2, 4) == 0 and
                            @as(f32, @floatFromInt(@divTrunc(u_px - 2, 4) + 1)) <= max_u_span) break;
                        const raw255 = sl.sample255(num(col) + 0.5, i.uv[0], 0.25);
                        tone.finish255(tone.apply255Unclamped(raw255), rim_w, light255, alpha, &line[@intCast(col - t.ox)], blend);
                        col += 1;
                    }
                    // Vectorized 4-output-pixels-per-tap loop
                    if (col + 4 <= mid_r) {
                        var tap: usize = @intCast(@divTrunc(col - uv0_i - 2, 4));
                        var a = sl.at255(tap);
                        var va = tone.apply255Unclamped(a);
                        while (col + 4 <= mid_r and @as(f32, @floatFromInt(tap + 1)) <= max_u_span) : (col += 4) {
                            tap += 1;
                            const b = sl.at255(tap);
                            const dst4 = line[@intCast(col - t.ox)..][0..4];
                            if (@reduce(.And, a == b)) {
                                if (alpha >= 0.9999 and (blend == .over or blend == .copy)) {
                                    var px: Pixel = undefined;
                                    tone.finish255(va, rim_w, light255, alpha, &px, .copy);
                                    @memset(dst4, px);
                                } else {
                                    inline for (0..4) |j| tone.finish255(va, rim_w, light255, alpha, &dst4[j], blend);
                                }
                                continue;
                            }
                            const vb = tone.apply255Unclamped(b);
                            if (!tone.curve or (tone.interpolate and @reduce(.Max, @abs(a - b)) <= 4.0)) {
                                const dv = vb - va;
                                inline for (0..4) |j| {
                                    const w_f = (num(j) + 0.5) * 0.25;
                                    tone.finish255(@mulAdd(Color, dv, splat(w_f), va), rim_w, light255, alpha, &dst4[j], blend);
                                }
                            } else {
                                const dab = b - a;
                                inline for (0..4) |j| {
                                    const w_f = (num(j) + 0.5) * 0.25;
                                    tone.finish255(tone.apply255Unclamped(@mulAdd(Color, dab, splat(w_f), a)), rim_w, light255, alpha, &dst4[j], blend);
                                }
                            }
                            a = b;
                            va = vb;
                        }
                    }
                    // Trailing pixels
                    while (col < mid_r) : (col += 1) {
                        const raw255 = sl.sample255(num(col) + 0.5, i.uv[0], 0.25);
                        tone.finish255(tone.apply255Unclamped(raw255), rim_w, light255, alpha, &line[@intCast(col - t.ox)], blend);
                    }
                } else {
                    while (col < mid_r) : (col += 1) {
                        const raw255 = sl.sample255(num(col) + 0.5, i.uv[0], inv_down);
                        tone.finish255(tone.apply255Unclamped(raw255), rim_w, light255, alpha, &line[@intCast(col - t.ox)], blend);
                    }
                }
            }

            // Right rounded end
            col = mid_r;
            while (col < hit.right) : (col += 1) {
                shadeEdge(i, lens, &tone, pre_outer, pre_clip, r_abs, num(col) + 0.5, wy, inv_down, lim_u, lim_v, &line[@intCast(col - t.ox)]);
            }
        }
        return;
    }

    // General path (transformed glass or clip_mask texture)
    var row = hit.top;
    while (row < hit.bottom) : (row += 1) {
        const line = t.rowSlice(row);
        const wy = num(row) + 0.5;
        var col = hit.left;
        while (col < hit.right) : (col += 1) {
            const wx = num(col) + 0.5;
            const lp = fr.toLocal(wx, wy);
            const cov = fr.localCoverage(wx, wy, q, i.radii);
            if (cov <= 0.0) continue;
            const op = clipOpacityPre(i, wx, wy, fr, pre_clip, clip_tex);
            const alpha = cov * op;
            if (alpha <= 0.0) continue;

            const d = sdRoundRect(lp[0], lp[1], q, r_abs);
            const dist_in = @max(-d, 0.0);
            const crystal = i.border[2] > 0.5;
            const in_refract = dist_in < i.inner[0] and i.inner[0] > 0.0 and i.inner[1] > 0.0;
            const in_rim = i.inner[2] > 0.0 and i.inner[3] > 0.0 and dist_in < 3.0 * i.inner[3];

            var base_disp: f32 = 0.0;
            var edge_prof: f32 = 0.0;
            var nx: f32 = 0.0;
            var ny: f32 = 0.0;
            if (in_refract or in_rim) {
                const hw = q[2] * 0.5;
                const hh = q[3] * 0.5;
                const dx = lp[0] - q[0] - hw;
                const dy = lp[1] - q[1] - hh;
                const cr = cornerRadius(lp[0], lp[1], q, r_abs);
                const rad = @min(cr, @min(hw, hh));
                const ax = @abs(dx) - (hw - rad);
                const ay = @abs(dy) - (hh - rad);
                if (ax > 0.0 and ay > 0.0) {
                    const l = @sqrt(ax * ax + ay * ay);
                    nx = std.math.copysign(ax / l, dx);
                    ny = std.math.copysign(ay / l, dy);
                } else if (ax > ay) {
                    nx = std.math.copysign(@as(f32, 1.0), dx);
                } else {
                    ny = std.math.copysign(@as(f32, 1.0), dy);
                }
                if (in_refract) {
                    edge_prof = if (crystal) domeOffset(dist_in, i.inner[0]) else snellOffset(dist_in, i.inner[0]);
                    base_disp = i.inner[1] * edge_prof;
                }
            }

            const sampleAt = struct {
                inline fn f(
                    lns: TextureView,
                    frm: Frame,
                    inst: *const Instance,
                    loc: [2]f32,
                    w_x: f32,
                    w_y: f32,
                    n_x: f32,
                    n_y: f32,
                    disp_v: f32,
                    inv_d: f32,
                    lu: f32,
                    lv: f32,
                    ilw: f32,
                    ilh: f32,
                ) Color {
                    const sx = if (frm.transformed) frm.toWorld(loc[0] - n_x * disp_v, loc[1] - n_y * disp_v)[0] else w_x - n_x * disp_v;
                    const sy = if (frm.transformed) frm.toWorld(loc[0] - n_x * disp_v, loc[1] - n_y * disp_v)[1] else w_y - n_y * disp_v;
                    const u = std.math.clamp((sx - inst.uv[0]) * inv_d, 0.5, lu) * ilw;
                    const v = std.math.clamp((sy - inst.uv[1]) * inv_d, 0.5, lv) * ilh;
                    return lns.sampleBilinear(u, v);
                }
            }.f;

            const delta = dispersionOffset(i, dist_in);
            const raw = if (delta > 0.0001) blk: {
                break :blk combineDispersedBgra(
                    sampleAt(lens, fr, i, lp, wx, wy, nx, ny, base_disp + delta, inv_down, lim_u, lim_v, inv_lw, inv_lh),
                    sampleAt(lens, fr, i, lp, wx, wy, nx, ny, base_disp + 0.5 * delta, inv_down, lim_u, lim_v, inv_lw, inv_lh),
                    sampleAt(lens, fr, i, lp, wx, wy, nx, ny, base_disp, inv_down, lim_u, lim_v, inv_lw, inv_lh),
                    sampleAt(lens, fr, i, lp, wx, wy, nx, ny, base_disp - 0.5 * delta, inv_down, lim_u, lim_v, inv_lw, inv_lh),
                    sampleAt(lens, fr, i, lp, wx, wy, nx, ny, base_disp - delta, inv_down, lim_u, lim_v, inv_lw, inv_lh),
                );
            } else sampleAt(lens, fr, i, lp, wx, wy, nx, ny, base_disp, inv_down, lim_u, lim_v, inv_lw, inv_lh);

            var rgb = GlassTone.applyFrostedEdge(tone.apply(raw), raw, edge_prof, i.grad[1]);
            if (in_rim) {
                const rr = dist_in / @max(i.inner[3], 1e-4);
                const ndl = @abs(nx * i.border[0] + ny * i.border[1]);
                if (crystal) {
                    const spec = 0.54 + 0.46 * std.math.pow(f32, ndl, 1.25);
                    const rim_w = i.inner[2] * @exp(-rr * rr) * spec;
                    rgb = rgb * splat(1.0 - rim_w) + splat(rim_w);
                } else {
                    const rim_w = i.inner[2] * @exp(-rr * rr);
                    rgb = rgb * splat(1.0 - rim_w) + splat(ndl * rim_w);
                }
            }
            const out = Color{ rgb[0] * alpha, rgb[1] * alpha, rgb[2] * alpha, alpha };
            blendPixel(&line[@intCast(col - t.ox)], out, blend);
        }
    }
}

// ── Effect 2: Backdrop Blur ────────────────

fn paintBlurEffect(t: Target, i: *const Instance, lens: TextureView, clip: Box, clip_tex: TextureView, comptime blend: Blend) void {
    if (lens.empty()) return;
    const fr = Frame.init(i);
    const hit = fr.worldBounds(i.rect, 1.0, clip);
    if (hit.empty()) return;
    const q = i.rect;
    const down = @max(1.0, i.params[2]);
    const inv_down = 1.0 / down;
    const inv_lw = 1.0 / num(lens.w);
    const inv_lh = 1.0 / num(lens.h);
    const lim_u = @max(0.5, i.uv[2] - 0.5);
    const lim_v = @max(0.5, i.uv[3] - 0.5);
    const gx = i.inner[2] - i.inner[0];
    const gy = i.inner[3] - i.inner[1];
    const g2 = gx * gx + gy * gy;
    const tint_bgra = Color{ i.border[2], i.border[1], i.border[0], 1.0 };
    const pre_outer = if (!fr.transformed) PreRect.init(q, i.radii) else PreRect{};
    const pre_clip = if (i.transform1[3] < 0.5) PreRect.init(i.clip, i.clip_radii) else PreRect{};

    // Fast scanline path for axis-aligned BGRA8 backdrop blur (Settings modal / translucent surfaces)
    const simple_clip = i.transform1[3] > 2.5 or i.transform1[3] < 0.5;
    if (!fr.transformed and simple_clip and lens.format == .bgra8 and lens.tile_src == null) {
        const outer_m = cornerMargin(i.radii);
        const sat_mul = splat(1.0 + i.color2[0]);
        const bright_add = i.color2[1];
        const tint_amt = splat(i.color2[2]);
        const tint255 = Color{ i.border[2], i.border[1], i.border[0], 1.0 } * splat(255.0);
        const uniform_mask = g2 <= 0.0;
        const uniform_mv = if (uniform_mask) unit((i.color[1] - i.color[2]) / @max(i.color[3] - i.color[2], 1e-6)) else 1.0;
        const is_down4 = down == 4.0 and i.uv[0] == @floor(i.uv[0]);
        const uv0_i: i32 = if (is_down4) @intFromFloat(i.uv[0]) else 0;

        const shadeBlur255 = struct {
            inline fn f(s255: Color, sm: Color, ba: f32, ta: Color, t255: Color) Color {
                const lum = s255[0] * 0.0722 + s255[1] * 0.7152 + s255[2] * 0.2126;
                const a = s255[3];
                const adj = @min(splat(a), @max(splat(0), splat(lum) + (s255 - splat(lum)) * sm + splat(ba * a)));
                const s = Color{ adj[0], adj[1], adj[2], a };
                return s + (t255 - s) * ta;
            }
            inline fn write(out255: Color, alpha: f32, dst: *Pixel) void {
                const scaled = out255 * splat(alpha);
                switch (blend) {
                    .copy => dst.* = pixel(scaled),
                    .over => {
                        if (scaled[3] <= 0.0) return;
                        if (scaled[3] >= 254.99) {
                            dst.* = pixel(scaled);
                        } else {
                            const bg: Color = @floatFromInt(dst.*);
                            dst.* = pixel(scaled + bg * splat(1.0 - scaled[3] * (1.0 / 255.0)));
                        }
                    },
                    .hole => {
                        if (scaled[3] <= 0.0) return;
                        if (scaled[3] >= 254.99) {
                            dst.* = @splat(0);
                        } else {
                            const bg: Color = @floatFromInt(dst.*);
                            dst.* = pixel(bg * splat(1.0 - scaled[3] * (1.0 / 255.0)));
                        }
                    },
                }
            }
        };

        var row = hit.top;
        while (row < hit.bottom) : (row += 1) {
            const line = t.rowSlice(row);
            const wy = num(row) + 0.5;
            const sl = LensScanline.init(lens, wy, i.uv[1], inv_down, lim_u, lim_v);

            // Uniform-mask interior fast span (full-screen Settings modal blur!)
            var span_l: i32 = hit.right;
            var span_r: i32 = hit.left;
            if (uniform_mask and uniform_mv > 0.0 and wy >= q[1] + 1.0 and wy <= q[1] + q[3] - 1.0) {
                const xm = if (wy >= q[1] + outer_m and wy <= q[1] + q[3] - outer_m) @as(f32, 1.0) else outer_m;
                const bl: i32 = @intFromFloat(@max(num(hit.left), @ceil(q[0] + xm)));
                const br: i32 = @intFromFloat(@min(num(hit.right), @floor(q[0] + q[2] - xm)));
                if (br > bl) {
                    if (clipRowSafeSpan(i, wy, bl, br)) |cs| {
                        span_l = cs[0];
                        span_r = cs[1];
                    }
                }
            }

            if (span_r > span_l) {
                const alpha_mid = i.params[3] * uniform_mv;
                var col = hit.left;
                while (col < span_l) : (col += 1) {
                    const wx = num(col) + 0.5;
                    const cov = pre_outer.coverage(wx, wy, q, i.radii);
                    if (cov <= 0.0) continue;
                    const op = if (i.transform1[3] < 0.5) i.params[3] * pre_clip.coverage(wx, wy, i.clip, i.clip_radii) else i.params[3];
                    const a = cov * op * uniform_mv;
                    if (a <= 0.0) continue;
                    shadeBlur255.write(shadeBlur255.f(sl.sample255(wx, i.uv[0], inv_down), sat_mul, bright_add, tint_amt, tint255), a, &line[@intCast(col - t.ox)]);
                }
                col = span_l;
                if (is_down4) {
                    const max_u_span = @min(@as(f32, @floatFromInt(sl.max_col)), sl.max_u);
                    while (col < span_r) {
                        const u_px = col - uv0_i;
                        if (col + 4 <= span_r and u_px >= 2 and @mod(u_px - 2, 4) == 0 and
                            @as(f32, @floatFromInt(@divTrunc(u_px - 2, 4) + 1)) <= max_u_span) break;
                        shadeBlur255.write(shadeBlur255.f(sl.sample255(num(col) + 0.5, i.uv[0], 0.25), sat_mul, bright_add, tint_amt, tint255), alpha_mid, &line[@intCast(col - t.ox)]);
                        col += 1;
                    }
                    if (col + 4 <= span_r) {
                        var tap: usize = @intCast(@divTrunc(col - uv0_i - 2, 4));
                        var a = sl.at255(tap);
                        var fa = shadeBlur255.f(a, sat_mul, bright_add, tint_amt, tint255);
                        while (col + 4 <= span_r and @as(f32, @floatFromInt(tap + 1)) <= max_u_span) : (col += 4) {
                            tap += 1;
                            const b = sl.at255(tap);
                            const dst4 = line[@intCast(col - t.ox)..][0..4];
                            if (@reduce(.And, a == b)) {
                                if (alpha_mid >= 0.9999 and fa[3] >= 254.99 and (blend == .over or blend == .copy)) {
                                    @memset(dst4, pixel(fa));
                                } else {
                                    inline for (0..4) |j| shadeBlur255.write(fa, alpha_mid, &dst4[j]);
                                }
                                continue;
                            }
                            const dab = b - a;
                            inline for (0..4) |j| {
                                const w_f = (num(j) + 0.5) * 0.25;
                                const s255 = @mulAdd(Color, dab, splat(w_f), a);
                                shadeBlur255.write(shadeBlur255.f(s255, sat_mul, bright_add, tint_amt, tint255), alpha_mid, &dst4[j]);
                            }
                            a = b;
                            fa = shadeBlur255.f(b, sat_mul, bright_add, tint_amt, tint255);
                        }
                    }
                    while (col < span_r) : (col += 1) {
                        shadeBlur255.write(shadeBlur255.f(sl.sample255(num(col) + 0.5, i.uv[0], 0.25), sat_mul, bright_add, tint_amt, tint255), alpha_mid, &line[@intCast(col - t.ox)]);
                    }
                } else {
                    while (col < span_r) : (col += 1) {
                        shadeBlur255.write(shadeBlur255.f(sl.sample255(num(col) + 0.5, i.uv[0], inv_down), sat_mul, bright_add, tint_amt, tint255), alpha_mid, &line[@intCast(col - t.ox)]);
                    }
                }
                col = span_r;
                while (col < hit.right) : (col += 1) {
                    const wx = num(col) + 0.5;
                    const cov = pre_outer.coverage(wx, wy, q, i.radii);
                    if (cov <= 0.0) continue;
                    const op = if (i.transform1[3] < 0.5) i.params[3] * pre_clip.coverage(wx, wy, i.clip, i.clip_radii) else i.params[3];
                    const a = cov * op * uniform_mv;
                    if (a <= 0.0) continue;
                    shadeBlur255.write(shadeBlur255.f(sl.sample255(wx, i.uv[0], inv_down), sat_mul, bright_add, tint_amt, tint255), a, &line[@intCast(col - t.ox)]);
                }
            } else {
                var col = hit.left;
                while (col < hit.right) : (col += 1) {
                    const wx = num(col) + 0.5;
                    const cov = pre_outer.coverage(wx, wy, q, i.radii);
                    if (cov <= 0.0) continue;
                    const op = if (i.transform1[3] < 0.5) i.params[3] * pre_clip.coverage(wx, wy, i.clip, i.clip_radii) else i.params[3];
                    const gt = if (g2 > 0.0) unit(((wx - i.inner[0]) * gx + (wy - i.inner[1]) * gy) / @max(g2, 1e-4)) else 1.0;
                    const mask_v = unit(((i.color[0] * (1.0 - gt) + i.color[1] * gt) - i.color[2]) / @max(i.color[3] - i.color[2], 1e-6));
                    const a = cov * op * mask_v;
                    if (a <= 0.0) continue;
                    shadeBlur255.write(shadeBlur255.f(sl.sample255(wx, i.uv[0], inv_down), sat_mul, bright_add, tint_amt, tint255), a, &line[@intCast(col - t.ox)]);
                }
            }
        }
        return;
    }

    var row = hit.top;
    while (row < hit.bottom) : (row += 1) {
        const line = t.rowSlice(row);
        const wy = num(row) + 0.5;
        var col = hit.left;
        while (col < hit.right) : (col += 1) {
            const wx = num(col) + 0.5;
            const cov = fr.localCoverage(wx, wy, q, i.radii);
            if (cov <= 0.0) continue;
            const op = clipOpacityPre(i, wx, wy, fr, pre_clip, clip_tex);
            const lp = fr.toLocal(wx, wy);
            const gt = if (g2 > 0.0) unit(((lp[0] - i.inner[0]) * gx + (lp[1] - i.inner[1]) * gy) / @max(g2, 1e-4)) else 1.0;
            const mask_v = unit(((i.color[0] * (1.0 - gt) + i.color[1] * gt) - i.color[2]) / @max(i.color[3] - i.color[2], 1e-6));
            const alpha = cov * op * mask_v;
            if (alpha <= 0.0) continue;

            const u = std.math.clamp((wx - i.uv[0]) * inv_down, 0.5, lim_u) * inv_lw;
            const v = std.math.clamp((wy - i.uv[1]) * inv_down, 0.5, lim_v) * inv_lh;
            var s = lens.sampleBilinear(u, v);
            const lum = s[0] * 0.0722 + s[1] * 0.7152 + s[2] * 0.2126;
            const a = s[3];
            const adj = @min(splat(a), @max(splat(0), splat(lum) + (s - splat(lum)) * splat(1.0 + i.color2[0]) + splat(i.color2[1] * a)));
            s = .{ adj[0], adj[1], adj[2], a };
            const out = (s + (tint_bgra - s) * splat(i.color2[2])) * splat(alpha);
            blendPixel(&line[@intCast(col - t.ox)], out, blend);
        }
    }
}

// ── Effect 3: Theme Wave Transition ──────────────

const WaveUniforms = extern struct {
    image_sizes: [4][4]f32,
    rect_size: [2]f32,
    scale: f32,
    _pad0: f32,
    _pad_u3: [2]f32,
    _pad1: [2]f32,
    _pad_u4: [4]f32,
    _pad_u5: [4]f32,
    _pad_u6: [4]f32,
    _pad_u7: [5][4]f32,
    origin: [2]f32,
    radius: f32,
    ring_alpha: f32,
    ring_col: [4]f32,
    sheen_col: [4]f32,
};
comptime {
    if (@sizeOf(WaveUniforms) != 272) @compileError("WaveUniforms layout mismatch");
}

fn paintThemeWave(t: Target, i: *const Instance, uniforms: []const u8, t0: TextureView, t1: TextureView, clip: Box, clip_tex: TextureView) void {
    if (uniforms.len < @sizeOf(WaveUniforms)) return;
    const u: *align(1) const WaveUniforms = @ptrCast(uniforms.ptr);
    const fr = Frame.init(i);
    const hit = fr.worldBounds(i.rect, 0.5, clip);
    if (hit.empty()) return;
    const inv_scale = 1.0 / @max(u.scale, 1e-4);
    const sx = u.image_sizes[0][0] / @max(u.rect_size[0], 1e-4);
    const sy = u.image_sizes[0][1] / @max(u.rect_size[1], 1e-4);
    const ring_p = premul(u.ring_col);
    const sheen_p = premul(u.sheen_col);
    const draw_ring = u.ring_alpha > 0.03 and u.radius > 6.0;

    var row = hit.top;
    while (row < hit.bottom) : (row += 1) {
        const line = t.rowSlice(row);
        const wy = num(row) + 0.5;
        const dy_dip = (wy - i.rect[1]) * inv_scale - u.origin[1];
        const py_tex: u32 = @intFromFloat(@max(0.0, @floor((wy - i.rect[1]) * inv_scale * sy)));
        var col = hit.left;
        while (col < hit.right) : (col += 1) {
            const wx = num(col) + 0.5;
            const dx_dip = (wx - i.rect[0]) * inv_scale - u.origin[0];
            const px_tex: u32 = @intFromFloat(@max(0.0, @floor((wx - i.rect[0]) * inv_scale * sx)));
            const dist = @sqrt(dx_dip * dx_dip + dy_dip * dy_dip);
            var out: Color = undefined;
            if (u.radius > 1.0 and dist <= u.radius - 30.0) {
                out = if (!t0.empty() and px_tex < t0.w and py_tex < t0.h) t0.pixelAt(px_tex, py_tex) else @splat(0);
            } else if (u.radius <= 1.0 or dist >= u.radius + 2.5) {
                out = if (!t1.empty() and px_tex < t1.w and py_tex < t1.h) t1.pixelAt(px_tex, py_tex) else @splat(0);
            } else {
                const c0 = if (!t0.empty() and px_tex < t0.w and py_tex < t0.h) t0.pixelAt(px_tex, py_tex) else @as(Color, @splat(0));
                out = c0;
                if (dist > u.radius - 14.0) {
                    const c1 = if (!t1.empty() and px_tex < t1.w and py_tex < t1.h) t1.pixelAt(px_tex, py_tex) else @as(Color, @splat(0));
                    const f = unit((dist - (u.radius - 14.0)) / 14.0);
                    out = c0 * splat(1.0 - f) + c1 * splat(f);
                }
                if (draw_ring) {
                    const glow = if (dist < u.radius - 2.2)
                        sheen_p * splat(unit((dist - (u.radius - 30.0)) / 27.8))
                    else if (dist < u.radius) blk: {
                        const f = unit((dist - (u.radius - 2.2)) / 2.2);
                        break :blk sheen_p * splat(1.0 - f) + ring_p * splat(f);
                    } else ring_p * splat(unit((u.radius + 2.5 - dist) / 2.5));
                    out = glow + out * splat(1.0 - glow[3]);
                }
            }
            const cov = fr.localCoverage(wx, wy, i.rect, i.radii) * clipOpacity(i, wx, wy, fr, clip_tex);
            blendPixel(&line[@intCast(col - t.ox)], out * splat(cov), .over);
        }
    }
}

// ── Top-Level DrawList Execution on a Target Tile/Region ────────────────────

pub fn rasterize(
    target: Target,
    list: *const List,
    areas: []const Box,
    clear_target: bool,
    resolver: Resolver,
) void {
    const tbounds = target.bounds();
    const batches = draw.slice(Batch, list.batches, list.batch_count) catch return;
    const instances: []align(1) const Instance = if (list.instance_count == 0)
        &.{}
    else
        @as([*]align(1) const Instance, @ptrCast(list.instances orelse return))[0..list.instance_count];
    const uniforms = draw.slice(u8, list.uniform_data, list.uniform_data_len) catch &.{};
    const mask_atlas = resolver.getTexture(list.mask_atlas);
    const color_atlas = resolver.getTexture(list.color_atlas);
    const clear_px = clearPixel(list.clear_rgba);

    var table = GlyphTable{};
    for (areas) |raw_area| {
        const area = raw_area.intersect(tbounds);
        if (area.empty()) continue;
        if (clear_target) target.clear(area, clear_px);

        for (batches) |b| {
            if (b.count == 0 or b.start > instances.len or b.count > instances.len - b.start) continue;
            const b_clip = if (!b.bounds.empty()) b.scissor.intersect(b.bounds) else b.scissor;
            const clip = b_clip.intersect(area);
            if (clip.empty()) continue;

            const blend: Blend = if (b.flags & 2 != 0) .hole else if (b.flags & 4 != 0) .copy else .over;
            const clip_tex = resolver.getTexture(b.clip_mask);

            if (b.effect_id == 3) {
                const off = b.uniform_offset;
                if (off <= uniforms.len and b.uniform_len <= uniforms.len - off) {
                    const t0 = resolver.getTexture(b.shader_textures[0]);
                    const t1 = resolver.getTexture(b.shader_textures[1]);
                    for (instances[b.start..][0..b.count]) |*item| {
                        const inst = item.*;
                        paintThemeWave(target, &inst, uniforms[off..][0..b.uniform_len], t0, t1, clip, clip_tex);
                    }
                }
                continue;
            }

            if (b.effect_id == 1 or b.effect_id == 2) {
                const lens = resolver.getBackdrop(if ((b.flags & draw.retained_sample) != 0) @intCast(b.shader_textures[0]) else std.math.maxInt(usize));
                for (instances[b.start..][0..b.count]) |*item| {
                    const inst = item.*;
                    if (b.effect_id == 1) {
                        switch (blend) {
                            .over => paintGlass(target, &inst, lens, clip, clip_tex, .over),
                            .hole => paintGlass(target, &inst, lens, clip, clip_tex, .hole),
                            .copy => paintGlass(target, &inst, lens, clip, clip_tex, .copy),
                        }
                    } else {
                        switch (blend) {
                            .over => paintBlurEffect(target, &inst, lens, clip, clip_tex, .over),
                            .hole => paintBlurEffect(target, &inst, lens, clip, clip_tex, .hole),
                            .copy => paintBlurEffect(target, &inst, lens, clip, clip_tex, .copy),
                        }
                    }
                }
                continue;
            }

            const img_tex = if (b.image != 0) resolver.getTexture(b.image) else TextureView{};
            const chroma_tex = if (b.chroma != 0) resolver.getTexture(b.chroma) else TextureView{};

            for (instances[b.start..][0..b.count]) |*item| {
                // Fast vertical/horizontal reject for axis-aligned primitives before copying 224 bytes.
                if (item.transform0[3] < 0.5) {
                    const pad: f32 = if (item.params[0] == 1) 3.0 * item.params[2] + 2.0 else 1.0;
                    if (item.rect[0] + item.rect[2] + pad <= num(clip.left) or
                        item.rect[0] - pad >= num(clip.right) or
                        item.rect[1] + item.rect[3] + pad <= num(clip.top) or
                        item.rect[1] - pad >= num(clip.bottom)) continue;
                }
                const inst = item.*;
                const kind = inst.params[0];
                if (kind < 0.5) {
                    const stops = if (inst.params[2] > 3.5) stopsFor(list, &inst) else &.{};
                    switch (blend) {
                        .over => paintBox(target, &inst, clip, stops, clip_tex, .over),
                        .hole => paintBox(target, &inst, clip, stops, clip_tex, .hole),
                        .copy => paintBox(target, &inst, clip, stops, clip_tex, .copy),
                    }
                } else if (kind < 1.5) {
                    switch (blend) {
                        .over => paintShadow(target, &inst, clip, clip_tex, .over),
                        .hole => paintShadow(target, &inst, clip, clip_tex, .hole),
                        .copy => paintShadow(target, &inst, clip, clip_tex, .copy),
                    }
                } else if (kind < 2.5) {
                    const stops = if (inst.params[2] > 3.5) stopsFor(list, &inst) else &.{};
                    switch (blend) {
                        .over => paintGlyph(target, &inst, mask_atlas, clip, stops, clip_tex, &table, .over),
                        .hole => paintGlyph(target, &inst, mask_atlas, clip, stops, clip_tex, &table, .hole),
                        .copy => paintGlyph(target, &inst, mask_atlas, clip, stops, clip_tex, &table, .copy),
                    }
                } else if (kind < 3.5) {
                    switch (blend) {
                        .over => paintColorGlyph(target, &inst, color_atlas, clip, clip_tex, .over),
                        .hole => paintColorGlyph(target, &inst, color_atlas, clip, clip_tex, .hole),
                        .copy => paintColorGlyph(target, &inst, color_atlas, clip, clip_tex, .copy),
                    }
                } else if (kind < 4.5) {
                    switch (blend) {
                        .over => paintImage(target, &inst, img_tex, chroma_tex, clip, clip_tex, .over),
                        .hole => paintImage(target, &inst, img_tex, chroma_tex, clip, clip_tex, .hole),
                        .copy => paintImage(target, &inst, img_tex, chroma_tex, clip, clip_tex, .copy),
                    }
                } else if (kind >= 6.5 and kind < 7.5) {
                    switch (blend) {
                        .over => paintLiquidButton(target, &inst, clip, clip_tex, .over),
                        .hole => paintLiquidButton(target, &inst, clip, clip_tex, .hole),
                        .copy => paintLiquidButton(target, &inst, clip, clip_tex, .copy),
                    }
                }
            }
        }
    }
}

fn lbSmoothstep(a: f32, b: f32, x: f32) f32 {
    if (@abs(b - a) < 1e-6) return if (x >= b) 1.0 else 0.0;
    const t = unit((x - a) / (b - a));
    return t * t * (3.0 - 2.0 * t);
}

fn lbSdRoundRect(px: f32, py: f32, hx: f32, hy: f32, r: f32) f32 {
    const ax = @abs(px) - hx + r;
    const ay = @abs(py) - hy + r;
    const ox = @max(ax, 0.0);
    const oy = @max(ay, 0.0);
    return @sqrt(ox * ox + oy * oy) + @min(@max(ax, ay), 0.0) - r;
}

/// Atelier Thin Optical Glass button/pill rasterizer (`params[0] == 7`),
/// matching `gui/src/gpu/shaders/liquid_button.frag` pixel-for-pixel.
fn paintLiquidButton(t: Target, i: *const Instance, clip: Box, clip_tex: TextureView, comptime blend: Blend) void {
    if (i.rect[2] <= 0.01 or i.rect[3] <= 0.01 or i.params[3] <= 0.0001) return;
    const fr = Frame.init(i);
    const hit = fr.worldBounds(i.rect, 1.5, clip);
    if (hit.empty()) return;

    const half_x = @max(i.rect[2] * 0.5, 1.0);
    const half_y = @max(i.rect[3] * 0.5, 1.0);
    const cx = i.rect[0] + half_x;
    const cy = i.rect[1] + half_y;
    const r_px = std.math.clamp(@abs(i.radii[0]), 0.0, @min(half_x, half_y));
    const hx_r = half_x - r_px;
    const hy_r = half_y - r_px;

    const dpi = @max(i.inner[0], 0.5);
    const inv_dpi = 1.0 / dpi;
    const press = unit(i.inner[1]);
    const is_clear = i.inner[2] >= 0.5;
    const u_inner = i.inner[3];
    const u_rim = i.color2[3];
    const light_dir_x = i.uv[0];
    const light_dir_y = i.uv[1];
    const light_mix = unit(i.grad[3]);
    const glow_rad = @max(i.uv[2], 1.0);
    const inv_glow_rad = 1.0 / glow_rad;
    const glow_amt = i.uv[3];
    const light_rad = @max(i.radii[3], 1.0);
    const inv_light_rad = 1.0 / light_rad;
    const light_a = i.params[1];
    const bw_px = i.params[2];
    const bw_css = bw_px * inv_dpi;
    const u_caustic = i.transform2[3];
    const press_x = i.radii[1];
    const press_y = i.radii[2];
    const inset_start: f32 = if (bw_css > 0.1) bw_css else 0.25;
    const e_px: f32 = 0.5;
    const px_step: f32 = if (fr.transformed) blk: {
        const sx = @sqrt(fr.r0[0] * fr.r0[0] + fr.r1[0] * fr.r1[0]);
        const sy = @sqrt(fr.r0[1] * fr.r0[1] + fr.r1[1] * fr.r1[1]);
        const s_min = @max(@min(sx, sy), 0.001);
        break :blk @max(1.0 / s_min, 0.5);
    } else 1.0;
    const inv_px_step = 1.0 / px_step;
    const inv_half_y = 1.0 / half_y;

    const has_rim = u_rim > 0.001;
    const has_inner_dark = !is_clear and u_inner > 0.0005;
    const has_press_inset = !is_clear and press > 0.005;
    const has_caustic = u_caustic > 0.0005;
    const has_glow = glow_amt > 0.001;
    const has_light = light_a > 0.001;
    const has_border = bw_px > 0.0 and i.border[3] > 0.001;
    const has_light_glint = light_mix > 0.005 and has_border and bw_css <= 1.25;
    const need_facing = light_mix > 0.005 and (has_rim or has_light_glint);

    const max_rim_css: f32 = if (has_rim) (if (is_clear) @as(f32, 5.5) else 7.5) else 0.0;
    const max_inner_css: f32 = if (has_rim or has_inner_dark) inset_start + 1.15 else 0.0;
    const max_press_css: f32 = if (has_press_inset) 4.0 else 0.0;
    const max_caustic_css: f32 = if (has_caustic) 6.0 else 0.0;
    const edge_band_css = @max(@max(max_rim_css, max_inner_css), @max(max_press_css, max_caustic_css));
    const border_band_px: f32 = if (has_border) bw_px + 0.5 * px_step else 0.5 * px_step;
    const interior_margin_px: f32 = @max(edge_band_css * dpi, border_band_px) + 0.5;
    const interior_r: f32 = r_px - interior_margin_px;
    const interior_r_sq: f32 = if (interior_r > 0.0) interior_r * interior_r else 0.0;
    const fast_span_ok = !fr.transformed and i.transform1[3] >= 2.5 and clip_tex.empty() and !has_glow and !has_light and
        half_x > interior_margin_px + 1.0 and half_y > interior_margin_px + 1.0;

    const base_a = unit(i.color[3]);
    const inst_op = i.params[3];

    var row = hit.top;
    while (row < hit.bottom) : (row += 1) {
        const line = t.rowSlice(row);
        const wy = num(row) + 0.5;

        // Compute the exact flat-interior column span [span_l, span_r) where mask == 1
        // and all rim/sheen/caustic/border terms are identically zero.
        var span_l: i32 = hit.right;
        var span_r: i32 = hit.right;
        if (fast_span_ok) {
            const ly = @abs(wy - cy);
            if (ly <= half_y - interior_margin_px) {
                var max_lx: f32 = -1.0;
                if (ly <= hy_r) {
                    max_lx = half_x - interior_margin_px;
                } else {
                    const oy = ly - hy_r;
                    if (interior_r > 0.0 and oy < interior_r) {
                        max_lx = @min(half_x - interior_margin_px, hx_r + @sqrt(interior_r_sq - oy * oy));
                    }
                }
                if (max_lx > 1.0) {
                    const fl: i32 = @intFromFloat(@ceil(cx - max_lx - 0.5));
                    const fr_c: i32 = @intFromFloat(@floor(cx + max_lx - 0.5));
                    const cl = std.math.clamp(fl, hit.left, hit.right);
                    const cr = std.math.clamp(fr_c + 1, cl, hit.right);
                    if (cr > cl) {
                        span_l = cl;
                        span_r = cr;
                    }
                }
            }
        }

        const v_t_row = unit(((wy - cy) * inv_half_y) * 0.5 + 0.5);
        const row_r = i.color[0] + (i.color2[0] - i.color[0]) * v_t_row;
        const row_g = i.color[1] + (i.color2[1] - i.color[1]) * v_t_row;
        const row_b = i.color[2] + (i.color2[2] - i.color[2]) * v_t_row;

        var col = hit.left;
        while (col < hit.right) {
            if (col == span_l and span_r > span_l) {
                const fill_a = base_a * inst_op;
                if (fill_a > 0.0001) {
                    const px_col = Color{ unit(row_b) * fill_a, unit(row_g) * fill_a, unit(row_r) * fill_a, fill_a };
                    const dst = line[@intCast(span_l - t.ox)..@intCast(span_r - t.ox)];
                    for (dst) |*p| blendPixel(p, px_col, blend);
                }
                col = span_r;
                continue;
            }

            const wx = num(col) + 0.5;
            const clip_op = clipOpacity(i, wx, wy, fr, clip_tex);
            if (clip_op <= 0.0001) {
                col += 1;
                continue;
            }

            const loc = if (fr.transformed) fr.toLocal(wx, wy) else [2]f32{ wx, wy };
            const lp_x = loc[0] - cx;
            const lp_y = loc[1] - cy;
            const abs_x = @abs(lp_x);
            const abs_y = @abs(lp_y);
            const ax = abs_x - hx_r;
            const ay = abs_y - hy_r;
            const ox = @max(ax, 0.0);
            const oy = @max(ay, 0.0);
            const corner_len = if (ox > 0.0 and oy > 0.0) @sqrt(ox * ox + oy * oy) else ox + oy;
            const dist_px = corner_len + @min(@max(ax, ay), 0.0) - r_px;
            const mask = unit(0.5 - dist_px * inv_px_step);
            if (mask <= 0.0001) {
                col += 1;
                continue;
            }

            const v_t = if (!fr.transformed) v_t_row else unit((lp_y * inv_half_y) * 0.5 + 0.5);
            var r = if (!fr.transformed) row_r else i.color[0] + (i.color2[0] - i.color[0]) * v_t;
            var g = if (!fr.transformed) row_g else i.color[1] + (i.color2[1] - i.color[1]) * v_t;
            var b = if (!fr.transformed) row_b else i.color[2] + (i.color2[2] - i.color[2]) * v_t;
            var body_a = base_a;

            const neg_dist = @max(-dist_px, 0.0);
            const depth_css = neg_dist * inv_dpi;
            const in_edge_band = depth_css < edge_band_css;
            const in_border_band = has_border and neg_dist < border_band_px;

            var facing: f32 = 0.0;
            if (in_edge_band or (in_border_band and has_light_glint)) {
                var dir_x: f32 = 0.0;
                var dir_y: f32 = -1.0;
                if (ax > e_px and ay > e_px and corner_len > 3.0) {
                    const inv_l = 1.0 / corner_len;
                    dir_x = if (lp_x >= 0.0) ax * inv_l else -ax * inv_l;
                    dir_y = if (lp_y >= 0.0) ay * inv_l else -ay * inv_l;
                } else if (ay <= -e_px and ax > ay + 2.0 * e_px and abs_x > e_px) {
                    dir_x = if (lp_x >= 0.0) 1.0 else -1.0;
                    dir_y = 0.0;
                } else if (ax <= -e_px and ay > ax + 2.0 * e_px and abs_y > e_px) {
                    dir_x = 0.0;
                    dir_y = if (lp_y >= 0.0) 1.0 else -1.0;
                } else {
                    const d_xp = lbSdRoundRect(lp_x + e_px, lp_y, half_x, half_y, r_px);
                    const d_xm = lbSdRoundRect(lp_x - e_px, lp_y, half_x, half_y, r_px);
                    const d_yp = lbSdRoundRect(lp_x, lp_y + e_px, half_x, half_y, r_px);
                    const d_ym = lbSdRoundRect(lp_x, lp_y - e_px, half_x, half_y, r_px);
                    const gx = d_xp - d_xm;
                    const gy = d_yp - d_ym;
                    const gl = @sqrt(gx * gx + gy * gy);
                    if (gl > 1e-5) {
                        dir_x = gx / gl;
                        dir_y = gy / gl;
                    }
                }

                if (need_facing) {
                    const fdot = unit(dir_x * light_dir_x + dir_y * light_dir_y);
                    facing = if (fdot <= 0.0) 0.0 else if (fdot >= 1.0) 1.0 else std.math.pow(f32, fdot, 2.2);
                }

                if (in_edge_band) {
                    const up = unit(-dir_y);
                    const down = unit(dir_y);
                    const inner_line = if (depth_css > inset_start - 0.20 and depth_css < inset_start + 1.15)
                        lbSmoothstep(inset_start - 0.20, inset_start + 0.25, depth_css) *
                            (1.0 - lbSmoothstep(inset_start + 0.45, inset_start + 1.15, depth_css))
                    else
                        0.0;

                    if (is_clear) {
                        if (has_rim) {
                            const top_arc: f32 = if (up <= 0.0) 0.0 else if (up >= 1.0) 1.0 else std.math.pow(f32, up, 1.85);
                            if (inner_line > 0.0) {
                                const aim_dir = @max(top_arc * 0.60, facing * 1.05);
                                const spec_dir = top_arc * 0.65 + (aim_dir - top_arc * 0.65) * light_mix;
                                const spec_amt = std.math.clamp(inner_line * spec_dir * u_rim, 0.0, 0.72);
                                r += (1.0 - r) * spec_amt;
                                g += (1.0 - g) * spec_amt;
                                b += (1.0 - b) * spec_amt;
                                body_a = unit(body_a + spec_amt * 0.25);
                            }
                            if (depth_css < 5.5) {
                                const top_sheen = std.math.clamp(@max(top_arc * 0.45, facing * light_mix) * (1.0 - depth_css / 5.5) * u_rim * 0.075, 0.0, 0.10);
                                r += (1.0 - r) * top_sheen;
                                g += (1.0 - g) * top_sheen;
                                b += (1.0 - b) * top_sheen;
                            }
                        }
                    } else {
                        if (has_rim) {
                            if (up > 0.0 and depth_css < 7.5) {
                                const top_sheen = std.math.clamp(up * (1.0 - depth_css / 7.5) * u_rim * 0.11 * (1.0 - 0.5 * press), 0.0, 0.16);
                                r += (1.0 - r) * top_sheen;
                                g += (1.0 - g) * top_sheen;
                                b += (1.0 - b) * top_sheen;
                            }
                            if (inner_line > 0.0) {
                                const top_arc: f32 = if (up <= 0.0) 0.0 else if (up >= 1.0) 1.0 else std.math.pow(f32, up, 1.85);
                                const aim_dir = @max(top_arc * 0.80, facing * 1.12);
                                const spec_dir = top_arc * 0.88 + (aim_dir - top_arc * 0.88) * light_mix;
                                const spec_amt = std.math.clamp(inner_line * spec_dir * u_rim * (1.0 - 0.45 * press), 0.0, 0.92);
                                r += (1.0 - r) * spec_amt;
                                g += (1.0 - g) * spec_amt;
                                b += (1.0 - b) * spec_amt;
                                body_a = unit(body_a + spec_amt * 0.35);
                            }
                        }

                        if (has_inner_dark and inner_line > 0.0 and down > 0.0) {
                            const down_pow: f32 = if (down >= 1.0) 1.0 else std.math.pow(f32, down, 1.9);
                            const mul = 1.0 - inner_line * down_pow * u_inner;
                            r *= mul;
                            g *= mul;
                            b *= mul;
                        }

                        if (has_press_inset and up > 0.0 and depth_css < 4.0) {
                            const press_inset = lbSmoothstep(0.0, 2.6, depth_css) * (1.0 - lbSmoothstep(1.2, 4.0, depth_css)) * up * press;
                            const mul = 1.0 - press_inset * 0.055;
                            r *= mul;
                            g *= mul;
                            b *= mul;
                        }
                    }

                    if (has_caustic and down > 0.01 and depth_css < 6.0) {
                        const bounce_band = lbSmoothstep(0.0, 3.0, depth_css) * (1.0 - lbSmoothstep(1.8, 6.0, depth_css));
                        const caust = bounce_band * down * u_caustic;
                        r += 1.0 * caust;
                        g += 0.96 * caust;
                        b += 0.92 * caust;
                    }
                }
            }

            if (has_glow) {
                const gdx = (lp_x - press_x) * inv_glow_rad;
                const gdy = (lp_y - press_y) * inv_glow_rad;
                const glow_here = glow_amt * @exp(-(gdx * gdx + gdy * gdy));
                if (glow_here > 0.002) {
                    const luma = @max(r * 0.2126 + g * 0.7152 + b * 0.0722, 1e-4);
                    const raw_lift = std.math.pow(f32, luma, 1.0 / (1.0 + glow_here)) / luma;
                    const peak = @max(r, @max(g, b));
                    const max_safe: f32 = if (peak > 1e-4) @min(@as(f32, 1.26), 0.94 / peak) else 1.0;
                    const extra = @max(raw_lift - 1.0, 0.0);
                    const headroom = @max(max_safe - 1.0, 0.0);
                    const lift: f32 = 1.0 + if (headroom > 1e-4) (extra * headroom) / (extra + headroom) else 0.0;
                    r *= lift;
                    g *= lift;
                    b *= lift;
                    body_a = unit(body_a + @min(glow_here * 0.05, 0.08));
                }
            }

            if (has_light) {
                const ldx = lp_x - press_x;
                const ldy = lp_y - press_y;
                const d2 = ldx * ldx + ldy * ldy;
                if (d2 < light_rad * light_rad) {
                    const lt = @max(1.0 - @sqrt(d2) * inv_light_rad, 0.0);
                    const w_amt = light_a * lt * lt;
                    if (w_amt > 0.001) {
                        const peak = @max(r, @max(g, b));
                        const damp = 1.0 - 0.55 * lbSmoothstep(0.55, 0.92, peak);
                        const mix_w = @min(w_amt * damp, 0.14);
                        r += (1.0 - r) * mix_w;
                        g += (1.0 - g) * mix_w;
                        b += (1.0 - b) * mix_w;
                        body_a = unit(body_a + mix_w * 0.18);
                    }
                }
            }

            const op = clip_op;
            const fill_a = unit(body_a) * mask;
            const fill_r = unit(r) * fill_a;
            const fill_g = unit(g) * fill_a;
            const fill_b = unit(b) * fill_a;
            var out_r = fill_r;
            var out_g = fill_g;
            var out_b = fill_b;
            var out_a = fill_a;

            if (in_border_band) {
                const inner_cov = unit(0.5 - (dist_px + bw_px) * inv_px_step);
                const ring_cov = unit(mask - inner_cov);
                if (ring_cov > 0.0001) {
                    const ba = ring_cov * i.border[3];
                    var br = i.border[0];
                    var bg = i.border[1];
                    var bb = i.border[2];
                    if (has_light_glint) {
                        const glt = facing * light_mix * 0.16;
                        br += (1.0 - br) * glt;
                        bg += (1.0 - bg) * glt;
                        bb += (1.0 - bb) * glt;
                    }
                    const inv_ba = 1.0 - ba;
                    out_r = unit(br) * ba + fill_r * inv_ba;
                    out_g = unit(bg) * ba + fill_g * inv_ba;
                    out_b = unit(bb) * ba + fill_b * inv_ba;
                    out_a = ba + fill_a * inv_ba;
                }
            }

            out_r *= op;
            out_g *= op;
            out_b *= op;
            out_a *= op;
            if (out_a > 0.0001) {
                blendPixel(&line[@intCast(col - t.ox)], Color{ out_b, out_g, out_r, out_a }, blend);
            }
            col += 1;
        }
    }
}

/// Render a smooth gradient tile at 1/4 resolution (`im.w == ceil(tw/4)`, `im.h == ceil(th/4)`).
/// Each texel samples the exact DrawList gradient color at the center of its 4x4 pixel footprint.
pub fn rasterizeCoarse4(im: Image, tile_box: Box, list: *const List) void {
    const batches = draw.slice(Batch, list.batches, list.batch_count) catch return;
    const instances: []align(1) const Instance = if (list.instance_count == 0)
        &.{}
    else
        @as([*]align(1) const Instance, @ptrCast(list.instances orelse return))[0..list.instance_count];

    const tw: f32 = @floatFromInt(tile_box.right - tile_box.left);
    const th: f32 = @floatFromInt(tile_box.bottom - tile_box.top);
    const sx = tw / @as(f32, @floatFromInt(im.w));
    const sy = th / @as(f32, @floatFromInt(im.h));
    const clear_col = Color{ list.clear_rgba[2], list.clear_rgba[1], list.clear_rgba[0], list.clear_rgba[3] };

    for (0..im.h) |py| {
        const y = @as(f32, @floatFromInt(tile_box.top)) + (@as(f32, @floatFromInt(py)) + 0.5) * sy;
        const row = im.row(py);
        for (0..im.w) |px| {
            const x = @as(f32, @floatFromInt(tile_box.left)) + (@as(f32, @floatFromInt(px)) + 0.5) * sx;
            var col = clear_col;
            for (batches) |b| {
                if (b.count == 0 or b.start > instances.len or b.count > instances.len - b.start) continue;
                const b_clip = if (!b.bounds.empty()) b.scissor.intersect(b.bounds) else b.scissor;
                if (b_clip.intersect(tile_box).empty()) continue;
                if (x < num(b_clip.left) or x > num(b_clip.right) or y < num(b_clip.top) or y > num(b_clip.bottom)) continue;
                for (instances[b.start..][0..b.count]) |*item| {
                    if (x < item.rect[0] or x > item.rect[0] + item.rect[2] or
                        y < item.rect[1] or y > item.rect[1] + item.rect[3]) continue;
                    if (instanceSkipsInteriorTile(item, tile_box)) continue;
                    const inst: Instance = item.*;
                    const stops = stopsFor(list, &inst);
                    const ink = evalPaint(&inst, stops, x, y) * splat(inst.params[3]);
                    if ((b.flags & 4) != 0) {
                        col = ink;
                    } else {
                        col = ink + col * splat(1.0 - ink[3]);
                    }
                }
            }
            row[px] = pixel(col * splat(255));
        }
    }
}

/// Returns true if an untransformed outer shadow or hollow border instance has
/// zero pixel coverage inside `tile_box` (because `tile_box` lies strictly inside its interior hole).
inline fn instanceSkipsInteriorTile(item: *align(1) const Instance, tile_box: Box) bool {
    if (item.transform0[3] >= 0.5) return false;
    // Outer drop shadow with interior cutout `uv` / `inner`
    if (item.params[0] == 1 and item.params[1] < 0.5 and item.uv[2] > 0 and item.uv[3] > 0) {
        const ir = maxAbs4(item.inner);
        const ipad: f32 = if (ir > 0) ir + 0.5 else 0.5;
        if (item.uv[0] + ipad <= num(tile_box.left) and
            item.uv[1] + ipad <= num(tile_box.top) and
            item.uv[0] + item.uv[2] - ipad >= num(tile_box.right) and
            item.uv[1] + item.uv[3] - ipad >= num(tile_box.bottom)) return true;
    }
    // Hollow outline / optical sheen / liquid-glass bevel (`params[0] == 0`, transparent interior fill)
    if (item.params[0] == 0 and (item.uv[0] > 0 or item.uv[1] > 0 or item.uv[2] > 0 or item.uv[3] > 0)) {
        const hollow_fill = (item.params[2] == 0 or item.params[1] > 1.5) and item.color[3] <= 0.0;
        if (hollow_fill) {
            const ir = @max(maxAbs4(item.inner), maxAbs4(item.radii));
            const bpad = maxAbs4(item.uv) + ir + 1.0;
            if (item.rect[0] + bpad <= num(tile_box.left) and
                item.rect[1] + bpad <= num(tile_box.top) and
                item.rect[0] + item.rect[2] - bpad >= num(tile_box.right) and
                item.rect[1] + item.rect[3] - bpad >= num(tile_box.bottom)) return true;
        }
    }
    return false;
}

/// Returns true if a tile region is guaranteed to contain only smooth gradients/fills
/// (no glyphs, sharp borders, shadows, images, or effects) so it can safely be rendered at
/// 1/4 resolution and upscaled cleanly by CoreAnimation's hardware bilinear filter.
pub fn isSmoothGradientTile(list: *const List, tile_box: Box) bool {
    const batches = draw.slice(Batch, list.batches, list.batch_count) catch return false;
    const instances: []align(1) const Instance = if (list.instance_count == 0)
        &.{}
    else
        @as([*]align(1) const Instance, @ptrCast(list.instances orelse return false))[0..list.instance_count];
    var saw_gradient = false;
    for (batches) |b| {
        if (b.count == 0 or b.start > instances.len or b.count > instances.len - b.start) continue;
        const b_clip = if (!b.bounds.empty()) b.scissor.intersect(b.bounds) else b.scissor;
        const hit = b_clip.intersect(tile_box);
        if (hit.empty()) continue;
        if (b.effect_id != 0 or b.clip_mask != 0 or b.image != 0 or (b.flags & 2) != 0) return false;
        const full_cover = hit.left <= tile_box.left and hit.top <= tile_box.top and hit.right >= tile_box.right and hit.bottom >= tile_box.bottom;
        for (instances[b.start..][0..b.count]) |*item| {
            if (item.transform0[3] >= 0.5) return false;
            const ip: f32 = if (item.params[0] == 1) 3.0 * item.params[2] + 2.0 else if (item.params[0] == 0) 0.0 else 1.0;
            if (item.rect[0] + item.rect[2] + ip <= num(tile_box.left) or
                item.rect[0] - ip >= num(tile_box.right) or
                item.rect[1] + item.rect[3] + ip <= num(tile_box.top) or
                item.rect[1] - ip >= num(tile_box.bottom)) continue;
            if (instanceSkipsInteriorTile(item, tile_box)) continue;
            if (item.params[0] != 0 or item.params[1] != 0) return false;
            const m = item.params[2];
            const is_fade_radial = (m == 8 or m == 9) and item.grad[2] >= 64.0 and blk: {
                const inst: Instance = item.*;
                const stops = stopsFor(list, &inst);
                break :blk stops.len > 0 and stops[stops.len - 1].color[3] <= 0.001;
            };
            if (!full_cover and !is_fade_radial) return false;
            if (item.transform1[3] < 2.5) {
                if (item.transform1[3] >= 0.5) return false;
                const cp = if (maxAbs4(item.clip_radii) > 0) cornerMargin(item.clip_radii) else 0.5;
                if (item.clip[0] + cp > num(tile_box.left) or
                    item.clip[1] + cp > num(tile_box.top) or
                    item.clip[0] + item.clip[2] - cp < num(tile_box.right) or
                    item.clip[1] + item.clip[3] - cp < num(tile_box.bottom)) return false;
            }
            // Must completely cover the tile (strictly inside any rounded/squircle corners and borders).
            const max_r = maxAbs4(item.radii);
            const max_b = maxAbs4(item.uv);
            const rpad: f32 = if (max_r > 0) cornerMargin(item.radii) else 0.0;
            const bpad: f32 = if (max_b > 0) max_b + 1.0 else 0.0;
            const pad = @max(rpad, bpad);
            if (item.rect[0] + pad > num(tile_box.left) or
                item.rect[1] + pad > num(tile_box.top) or
                item.rect[0] + item.rect[2] - pad < num(tile_box.right) or
                item.rect[1] + item.rect[3] - pad < num(tile_box.bottom)) return false;
            if (m == 1 or m == 2 or m == 4 or m == 5 or is_fade_radial) {
                saw_gradient = true;
            } else if ((m == 8 or m == 9) and item.grad[2] >= 64.0) {
                saw_gradient = true;
            } else if (m != 0) {
                return false;
            }
        }
    }
    return saw_gradient;
}

/// Fast pre-raster solid-color check: if no batch intersects the tile (or only fully
/// covering solid boxes do), compute the exact BGRA pixel without allocating a surface.
pub fn fastSolidTile(list: *const List, tile_box: Box) ?Pixel {
    const batches = draw.slice(Batch, list.batches, list.batch_count) catch return null;
    const instances: []align(1) const Instance = if (list.instance_count == 0)
        &.{}
    else
        @as([*]align(1) const Instance, @ptrCast(list.instances orelse return null))[0..list.instance_count];
    var col = Color{ list.clear_rgba[2], list.clear_rgba[1], list.clear_rgba[0], list.clear_rgba[3] };
    for (batches) |b| {
        if (b.count == 0 or b.start > instances.len or b.count > instances.len - b.start) continue;
        const b_clip = if (!b.bounds.empty()) b.scissor.intersect(b.bounds) else b.scissor;
        const hit = b_clip.intersect(tile_box);
        if (hit.empty()) continue;
        if (b.effect_id != 0 or b.clip_mask != 0 or b.image != 0 or (b.flags & 2) != 0) return null;
        const full_cover = hit.left <= tile_box.left and hit.top <= tile_box.top and hit.right >= tile_box.right and hit.bottom >= tile_box.bottom;
        for (instances[b.start..][0..b.count]) |*item| {
            if (item.transform0[3] >= 0.5) return null;
            const pad: f32 = if (item.params[0] == 1) 3.0 * item.params[2] + 2.0 else if (item.params[0] == 0) 0.0 else 1.0;
            if (item.rect[0] + item.rect[2] + pad <= num(tile_box.left) or
                item.rect[0] - pad >= num(tile_box.right) or
                item.rect[1] + item.rect[3] + pad <= num(tile_box.top) or
                item.rect[1] - pad >= num(tile_box.bottom)) continue;
            if (instanceSkipsInteriorTile(item, tile_box)) continue;
            if (!full_cover or item.params[0] != 0 or item.params[1] != 0 or item.params[2] != 0) return null;
            if (item.transform1[3] < 2.5) {
                if (item.transform1[3] >= 0.5) return null;
                const cp = if (maxAbs4(item.clip_radii) > 0) cornerMargin(item.clip_radii) else 0.5;
                if (item.clip[0] + cp > num(tile_box.left) or
                    item.clip[1] + cp > num(tile_box.top) or
                    item.clip[0] + item.clip[2] - cp < num(tile_box.right) or
                    item.clip[1] + item.clip[3] - cp < num(tile_box.bottom)) return null;
            }
            const max_r = maxAbs4(item.radii);
            const max_b = maxAbs4(item.uv);
            const rpad: f32 = if (max_r > 0) cornerMargin(item.radii) else 0.0;
            const bpad: f32 = if (max_b > 0) max_b + 1.0 else 0.0;
            const cpad = @max(rpad, bpad);
            if (item.rect[0] + cpad > num(tile_box.left) or
                item.rect[1] + cpad > num(tile_box.top) or
                item.rect[0] + item.rect[2] - cpad < num(tile_box.right) or
                item.rect[1] + item.rect[3] - cpad < num(tile_box.bottom)) return null;
            const ink = premul(item.color) * splat(item.params[3]);
            if ((b.flags & 4) != 0) {
                col = ink;
            } else {
                col = ink + col * splat(1.0 - ink[3]);
            }
        }
    }
    return pixel(col * splat(255));
}

test "fastGlyph recognizes texel-aligned glyphs after the atlas grows to 3072 rows" {
    const t = std.testing;
    var bytes: [4 * 3072]u8 = @splat(0);
    bytes[1024 * 4 + 1] = 255;
    bytes[1025 * 4 + 2] = 128;
    const mask = TextureView{ .data = &bytes, .w = 4, .h = 3072, .stride = 4, .format = .r8 };
    var buf: [4]Pixel = @splat(.{ 0, 0, 0, 0 });
    const target = Target{ .im = .{ .base = &buf, .stride = 2, .w = 2, .h = 2 } };
    var glyph = std.mem.zeroes(Instance);
    glyph.rect = .{ 0, 0, 2, 2 };
    glyph.uv = .{ 0.25, 1024.0 / 3072.0, 0.75, 1026.0 / 3072.0 };
    glyph.color = @splat(1);
    glyph.params = .{ 2, 0, 0, 1 };
    glyph.transform1[3] = 3;
    const ink = GlyphInk.init(&glyph);
    var table = GlyphTable{};
    try t.expect(fastGlyph(target, &glyph, mask, Box.full(2, 2), ink, &table, .over));
    try t.expectEqual(@as(u8, 255), buf[0][3]);
    try t.expectEqual(@as(u8, 0), buf[1][3]);
    try t.expectEqual(@as(u8, 128), buf[3][3]);

    // Scaled and subpixel samples still require filtering.
    glyph.uv[3] = 1027.0 / 3072.0;
    try t.expect(!fastGlyph(target, &glyph, mask, Box.full(2, 2), ink, &table, .over));
    glyph.uv[1] = 1024.25 / 3072.0;
    glyph.uv[3] = 1026.25 / 3072.0;
    try t.expect(!fastGlyph(target, &glyph, mask, Box.full(2, 2), ink, &table, .over));
}

test "ca_raster renders solid, radial, conic, dashed, shadow, clip, and glass primitives" {
    const t = std.testing;
    const w: u32 = 64;
    const h: u32 = 64;
    var buf: [w * h]Pixel = @splat(.{ 0, 0, 0, 255 });
    const target = Target{ .im = .{ .base = &buf, .stride = w, .w = w, .h = h } };

    var insts = std.mem.zeroes([2]Instance);
    // Solid opaque blue rect covering full 64x64
    insts[0].rect = .{ 0, 0, 64, 64 };
    insts[0].color = .{ 0, 0, 1, 1 };
    insts[0].params = .{ 0, 0, 0, 1 };
    insts[0].transform1[3] = 3;
    // Semi-transparent red rounded rect in center
    insts[1].rect = .{ 16, 16, 32, 32 };
    insts[1].radii = .{ 6, 6, 6, 6 };
    insts[1].color = .{ 1, 0, 0, 0.5 };
    insts[1].params = .{ 0, 0, 0, 1 };
    insts[1].transform1[3] = 3;

    var batch = std.mem.zeroes(Batch);
    batch.start = 0;
    batch.count = 2;
    batch.scissor = Box.full(w, h);
    batch.bounds = Box.full(w, h);
    var list = std.mem.zeroes(List);
    list.width = w;
    list.height = h;
    list.clear_rgba = .{ 0, 0, 0, 1 };
    list.instances = @ptrCast(&insts);
    list.instance_count = 2;
    list.batches = @ptrCast(&batch);
    list.batch_count = 1;

    const empty_res = Resolver{
        .ctx = undefined,
        .texture = struct {
            fn f(_: *const anyopaque, _: u64) TextureView {
                return .{};
            }
        }.f,
        .backdrop = struct {
            fn f(_: *const anyopaque, _: usize) TextureView {
                return .{};
            }
        }.f,
    };

    try t.expect(fastSolidTile(&list, Box.full(16, 16)) != null);
    try t.expect(fastSolidTile(&list, .{ .left = 16, .top = 16, .right = 32, .bottom = 32 }) == null);

    rasterize(target, &list, &.{Box.full(w, h)}, true, empty_res);
    // Corner (2,2) should be pure blue BGRA = (255, 0, 0, 255)
    try t.expectEqual(Pixel{ 255, 0, 0, 255 }, buf[2 * w + 2]);
    // Center (32,32) should be 50% red over blue BGRA = (128, 0, 128, 255)
    const center = buf[32 * w + 32];
    try t.expect(center[0] >= 127 and center[0] <= 128);
    try t.expectEqual(@as(u8, 0), center[1]);
    try t.expect(center[2] >= 127 and center[2] <= 128);
    try t.expectEqual(@as(u8, 255), center[3]);
}

test "ca_raster renders liquid_button tinted bevel and hue-preserving press GLOW" {
    const t = std.testing;
    const w: u32 = 128;
    const h: u32 = 64;
    var rest_buf: [w * h]Pixel = @splat(.{ 244, 244, 245, 255 });
    var press_buf: [w * h]Pixel = @splat(.{ 244, 244, 245, 255 });
    const empty_res = Resolver{
        .ctx = undefined,
        .texture = struct {
            fn f(_: *const anyopaque, _: u64) TextureView {
                return .{};
            }
        }.f,
        .backdrop = struct {
            fn f(_: *const anyopaque, _: usize) TextureView {
                return .{};
            }
        }.f,
    };

    var inst = std.mem.zeroes(Instance);
    inst.rect = .{ 16, 12, 96, 40 };
    inst.radii = .{ 20, 0, 0, 86 };
    inst.inner = .{ 1.0, 0.0, 0.0, 0.10 };
    inst.color = .{ 0.145, 0.388, 0.922, 1.0 }; // blue-600
    inst.color2 = .{ 0.145, 0.388, 0.922, 0.55 };
    inst.grad = .{ 0.96, 0.96, 0.96, 0.0 };
    inst.uv = .{ 0.707, -0.707, 66, 0.0 };
    inst.params = .{ 7, 0.0, 0.0, 1.0 };
    inst.transform1[3] = 3;
    inst.transform2[3] = 0.08;

    var batch = std.mem.zeroes(Batch);
    batch.start = 0;
    batch.count = 1;
    batch.flags = draw.liquid_button_batch;
    batch.scissor = Box.full(w, h);
    batch.bounds = Box.full(w, h);
    var list = std.mem.zeroes(List);
    list.width = w;
    list.height = h;
    list.clear_rgba = .{ 0.96, 0.96, 0.96, 1 };
    list.instances = @ptrCast(&inst);
    list.instance_count = 1;
    list.batches = @ptrCast(&batch);
    list.batch_count = 1;

    rasterize(.{ .im = .{ .base = &rest_buf, .stride = w, .w = w, .h = h } }, &list, &.{Box.full(w, h)}, false, empty_res);

    // Pressed button injects GLOW (amount = 3.55) + LIGHT (0.30) at center.
    inst.inner[1] = 1.0;
    inst.uv[3] = 3.55;
    inst.params[1] = 0.30;
    rasterize(.{ .im = .{ .base = &press_buf, .stride = w, .w = w, .h = h } }, &list, &.{Box.full(w, h)}, false, empty_res);

    const rest_mid = rest_buf[32 * w + 64]; // BGRA
    const press_mid = press_buf[32 * w + 64];
    const outside = rest_buf[2 * w + 2];
    try t.expectEqual(Pixel{ 244, 244, 245, 255 }, outside);
    // Blue channel dominates red in resting tinted blue button.
    try t.expect(rest_mid[0] > rest_mid[2] + 80);
    // At a blue peak of 0.922 the glow rolls off at 0.94. The damped
    // quadratic light then mixes in about 13% white at the center.
    try t.expectApproxEqAbs(@as(f32, 121), num(press_mid[1]), 2);
    try t.expect(press_mid[1] > rest_mid[1]);
    try t.expect(press_mid[0] > rest_mid[0] and press_mid[0] < 255);
    try t.expect(press_mid[0] > press_mid[2] + 80);
}

test "ca_raster crystal glass lens keeps interior 1:1 transparent and splits rim strokes spectrally" {
    const t = std.testing;
    const w: u32 = 160;
    const h: u32 = 80;
    var backdrop_buf: [w * h]Pixel = @splat(.{ 245, 245, 245, 255 });
    // At the last covered pixel the red taps land above y=49, while
    // blue still samples the stroke. A wider bar hides that second edge.
    for (49..54) |y| {
        for (30..130) |x| {
            backdrop_buf[y * w + x] = .{ 16, 16, 16, 255 };
        }
    }
    var out_buf: [w * h]Pixel = @splat(.{ 245, 245, 245, 255 });
    const Ctx = struct {
        bk: TextureView,
    };
    const rctx = Ctx{
        .bk = .{
            .data = std.mem.sliceAsBytes(&backdrop_buf),
            .w = w,
            .h = h,
            .stride = w * 4,
            .format = .bgra8,
        },
    };
    const res = Resolver{
        .ctx = &rctx,
        .texture = struct {
            fn f(_: *const anyopaque, _: u64) TextureView {
                return .{};
            }
        }.f,
        .backdrop = struct {
            fn f(ptr: *const anyopaque, _: usize) TextureView {
                const c: *const Ctx = @ptrCast(@alignCast(ptr));
                return c.bk;
            }
        }.f,
    };

    var inst = std.mem.zeroes(Instance);
    inst.rect = .{ 10, 8, 140, 64 };
    inst.radii = .{ 16, 16, 16, 16 };
    inst.inner = .{ 18.0, 28.0, 0.0, 1.5 }; // bezel=18, refract_k=28, no rim wash so spectral channels are isolated
    inst.color = .{ 0, 0, 0, 0 }; // 100% transparent interior
    inst.color2 = .{ 0, 1, 1, 1 }; // identity tone
    inst.border = .{ 0.5, 0.866, 1.0, 0.28 }; // crystal=1, dispersion=0.28
    inst.uv = .{ 0, 0, @floatFromInt(w), @floatFromInt(h) };
    inst.params = .{ 6, 0, 1.0, 1.0 };
    inst.transform1[3] = 3;

    var batch = std.mem.zeroes(Batch);
    batch.start = 0;
    batch.count = 1;
    batch.effect_id = 1;
    batch.backdrop_index = 1;
    batch.scissor = Box.full(w, h);
    batch.bounds = Box.full(w, h);
    var list = std.mem.zeroes(List);
    list.width = w;
    list.height = h;
    list.clear_rgba = .{ 0.96, 0.96, 0.96, 1 };
    list.instances = @ptrCast(&inst);
    list.instance_count = 1;
    list.batches = @ptrCast(&batch);
    list.batch_count = 1;

    rasterize(.{ .im = .{ .base = &out_buf, .stride = w, .w = w, .h = h } }, &list, &.{Box.full(w, h)}, false, res);

    // Flat interior (y=36, t=28 >= bezel 18) must remain exact 1:1 untouched backdrop white.
    try t.expectEqual(Pixel{ 245, 245, 245, 255 }, out_buf[36 * w + 80]);
    // Inside dark stroke above bezel boundary (y=50, t=22 >= 18) stays exact crisp black.
    try t.expectEqual(Pixel{ 16, 16, 16, 255 }, out_buf[50 * w + 80]);
    // Lower curved glass rim (y=55..71, t=1..17) refracts the stroke into the lip with chromatic R/B separation:
    // cyan/blue (B > R) on the inner edge of the refracted stroke, warm orange/gold (R > B) closer to outer lip.
    var saw_cyan_inner = false;
    var saw_gold_outer = false;
    for (55..72) |y| {
        const px = out_buf[y * w + 80]; // BGRA: [0]=B, [2]=R
        if (@as(i32, px[0]) - @as(i32, px[2]) > 45) saw_cyan_inner = true;
        if (@as(i32, px[2]) - @as(i32, px[0]) > 45) saw_gold_outer = true;
    }
    try t.expect(saw_cyan_inner);
    try t.expect(saw_gold_outer);

    // Uniform white backdrop produces zero false color dispersion even inside the curved rim.
    @memset(&backdrop_buf, .{ 245, 245, 245, 255 });
    @memset(&out_buf, .{ 245, 245, 245, 255 });
    rasterize(.{ .im = .{ .base = &out_buf, .stride = w, .w = w, .h = h } }, &list, &.{Box.full(w, h)}, false, res);
    for (56..71) |y| {
        const px = out_buf[y * w + 80];
        try t.expectEqual(px[0], px[1]);
        try t.expectEqual(px[1], px[2]);
    }
}

test "ca_raster frosted Liquid Glass keeps planar interior tinted while glassifying curved bevel" {
    const t = std.testing;
    const w: u32 = 160;
    const h: u32 = 96;
    // Vivid blue backdrop everywhere.
    var backdrop_buf: [w * h]Pixel = @splat(.{ 230, 90, 40, 255 }); // BGRA: B=230, G=90, R=40
    var out_buf: [w * h]Pixel = @splat(.{ 255, 255, 255, 255 });
    const Ctx = struct {
        bk: TextureView,
    };
    const rctx = Ctx{
        .bk = .{
            .data = std.mem.sliceAsBytes(&backdrop_buf),
            .w = w,
            .h = h,
            .stride = w * 4,
            .format = .bgra8,
        },
    };
    const res = Resolver{
        .ctx = &rctx,
        .texture = struct {
            fn f(_: *const anyopaque, _: u64) TextureView {
                return .{};
            }
        }.f,
        .backdrop = struct {
            fn f(ptr: *const anyopaque, _: usize) TextureView {
                const c: *const Ctx = @ptrCast(@alignCast(ptr));
                return c.bk;
            }
        }.f,
    };

    var inst = std.mem.zeroes(Instance);
    inst.rect = .{ 8, 8, 144, 80 };
    inst.radii = .{ 16, 16, 16, 16 };
    inst.inner = .{ 18.0, 32.0, 0.0, 1.5 };
    inst.color = .{ 1.0, 1.0, 1.0, 0.60 }; // heavy light-mode frosted white veil
    inst.color2 = .{ 0.25, 1.0, 1.15, 1.4 };
    inst.border = .{ 0.4629, -0.8864, 1.0, 0.24 };
    var frost = std.mem.zeroes(Backdrop);
    frost.has_blur = 1;
    frost.blur_h.sigma = 4;
    inst.resolveGlass(&frost);
    inst.uv = .{ 0, 0, @floatFromInt(w), @floatFromInt(h) };
    inst.params = .{ 6, 0, 1.0, 1.0 };
    inst.transform1[3] = 3;

    var batch = std.mem.zeroes(Batch);
    batch.start = 0;
    batch.count = 1;
    batch.effect_id = 1;
    batch.backdrop_index = 1;
    batch.scissor = Box.full(w, h);
    batch.bounds = Box.full(w, h);
    var list = std.mem.zeroes(List);
    list.width = w;
    list.height = h;
    list.clear_rgba = .{ 1, 1, 1, 1 };
    list.instances = @ptrCast(&inst);
    list.instance_count = 1;
    list.batches = @ptrCast(&batch);
    list.batch_count = 1;

    rasterize(.{ .im = .{ .base = &out_buf, .stride = w, .w = w, .h = h } }, &list, &.{Box.full(w, h)}, false, res);

    // Center pixel (t=40 >= bezel 18) keeps full calm frosted veil (high red/green from white tint).
    const center = out_buf[48 * w + 80];
    // Curved rim pixel (y=86, t=2 < bezel 18) opens toward the vivid blue backdrop (higher B-R chroma).
    const rim = out_buf[86 * w + 80];
    const center_chroma = @as(i32, center[0]) - @as(i32, center[2]);
    const rim_chroma = @as(i32, rim[0]) - @as(i32, rim[2]);
    try t.expect(center[2] > 165); // calm bright frosted reading surface
    try t.expect(rim_chroma > center_chroma + 35); // curved bevel visibly glassifies toward refracted backdrop

    // Horizontal middle-scanline specular rim matches glass_fast.frag (0.54 + 0.46 * |n·L|^1.25).
    @memset(&backdrop_buf, .{ 0, 0, 0, 255 });
    @memset(&out_buf, .{ 0, 0, 0, 255 });
    inst.inner = .{ 18.0, 24.0, 0.50, 2.0 };
    inst.color = .{ 0, 0, 0, 0 };
    inst.color2 = .{ 0.0, 1.0, 1.0, 1.0 };
    inst.border = .{ 1.0, 0.0, 1.0, 0.0 }; // horizontal light -> vertical normal has ndl=0, spec must be 0.54 (not 0.28)
    rasterize(.{ .im = .{ .base = &out_buf, .stride = w, .w = w, .h = h } }, &list, &.{Box.full(w, h)}, false, res);
    // Top outer lip at y=8 (dist_in = 0.5, rr = 0.25): rw = 0.50 * exp(-0.0625) * 0.54 = 0.2536 -> ~65/255.
    const lip = out_buf[8 * w + 80];
    try t.expectApproxEqAbs(@as(f32, 65.0), num(lip[1]), 2.0);
}

test "paintLiquidButton fast interior span and analytical normal match reference formula" {
    const t = std.testing;
    const w: u32 = 240;
    const h: u32 = 64;
    var fast_buf: [w * h]Pixel = undefined;
    var ref_buf: [w * h]Pixel = undefined;

    const Case = struct {
        rect: [4]f32,
        radius: f32,
        clear: bool,
        press: f32,
        light_mix: f32,
        glow: f32,
        light_a: f32,
        bw: f32,
        caustic: f32,
    };
    const cases = [_]Case{
        // Wide frosted pill (e.g. Settings modelPicker / tab capsule) -> hits fast_span_ok
        .{ .rect = .{ 4, 6, 232, 52 }, .radius = 26, .clear = false, .press = 0.0, .light_mix = 0.0, .glow = 0.0, .light_a = 0.0, .bw = 2.0, .caustic = 0.06 },
        // Wide clear pill with angled specular light -> hits fast_span_ok + clear rim
        .{ .rect = .{ 8, 8, 224, 48 }, .radius = 16, .clear = true, .press = 0.0, .light_mix = 0.85, .glow = 0.0, .light_a = 0.0, .bw = 1.5, .caustic = 0.0 },
        // Pressed frosted pill with hover spotlight + touch glow
        .{ .rect = .{ 20, 8, 180, 48 }, .radius = 24, .clear = false, .press = 0.65, .light_mix = 0.7, .glow = 0.32, .light_a = 0.22, .bw = 2.0, .caustic = 0.05 },
        // Small circular badge button
        .{ .rect = .{ 96, 8, 48, 48 }, .radius = 24, .clear = false, .press = 0.2, .light_mix = 0.5, .glow = 0.0, .light_a = 0.0, .bw = 1.5, .caustic = 0.04 },
    };

    const res = Resolver{
        .ctx = &cases,
        .texture = struct {
            fn f(_: *const anyopaque, _: u64) TextureView {
                return .{};
            }
        }.f,
        .backdrop = struct {
            fn f(_: *const anyopaque, _: usize) TextureView {
                return .{};
            }
        }.f,
    };

    for (cases) |tc| {
        @memset(&fast_buf, .{ 44, 52, 60, 255 });
        @memset(&ref_buf, .{ 44, 52, 60, 255 });

        var inst = std.mem.zeroes(Instance);
        inst.rect = tc.rect;
        inst.radii = .{ tc.radius, 18.0, -4.0, 60.0 };
        inst.inner = .{ 2.0, tc.press, if (tc.clear) 1.0 else 0.0, 0.08 };
        inst.color = .{ 0.92, 0.94, 0.97, if (tc.clear) 0.14 else 0.76 };
        inst.color2 = .{ 0.84, 0.87, 0.92, 0.55 };
        inst.border = .{ 1.0, 1.0, 1.0, 0.34 };
        inst.uv = .{ 0.55, -0.835, 52.0, tc.glow };
        inst.grad = .{ 1.0, 0.98, 0.95, tc.light_mix };
        inst.params = .{ 7, tc.light_a, tc.bw, 0.94 };
        inst.transform0 = .{ 1, 0, 0, 0 };
        inst.transform1 = .{ 0, 1, 0, 3 };
        inst.transform2 = .{ 0, 0, 0, tc.caustic };

        var batch = std.mem.zeroes(Batch);
        batch.start = 0;
        batch.count = 1;
        batch.scissor = Box.full(w, h);
        batch.bounds = Box.full(w, h);
        var list = std.mem.zeroes(List);
        list.width = w;
        list.height = h;
        list.clear_rgba = .{ 0, 0, 0, 0 };
        list.instances = @ptrCast(&inst);
        list.instance_count = 1;
        list.batches = @ptrCast(&batch);
        list.batch_count = 1;

        // Render via fast path (untransformed -> uses fast_span_ok when glow/light == 0).
        rasterize(.{ .im = .{ .base = &fast_buf, .stride = w, .w = w, .h = h } }, &list, &.{Box.full(w, h)}, false, res);

        // Render via identity transform0[3] = 1 (bypasses fast_span_ok) as reference.
        inst.transform0[3] = 1.0;
        rasterize(.{ .im = .{ .base = &ref_buf, .stride = w, .w = w, .h = h } }, &list, &.{Box.full(w, h)}, false, res);

        var max_diff: i32 = 0;
        for (fast_buf, ref_buf) |fp, rp| {
            inline for (0..4) |ch| {
                const d = @as(i32, fp[ch]) - @as(i32, rp[ch]);
                max_diff = @max(max_diff, if (d < 0) -d else d);
            }
        }
        try t.expect(max_diff <= 1);
    }
}
