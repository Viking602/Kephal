const std = @import("std");
pub const vk = @import("vk");
const theme = @import("theme.zig");
const A = std.mem.Allocator;
pub const Vec4 = [4]f32;
pub const Rect = Vec4;
const Box = vk.VkScissor;
const R = vk.Renderer;
pub const Mode = enum(u32) { whole, partial, miss, hit, unchanged };
pub fn number(n: anytype) f32 {
    return @floatFromInt(n);
}
fn bounds(q: Rect, pad: f32) Box {
    return .{ .left = @intFromFloat(@floor(q[0] - pad)), .top = @intFromFloat(@floor(q[1] - pad)), .right = @intFromFloat(@ceil(q[0] + q[2] + pad)), .bottom = @intFromFloat(@ceil(q[1] + q[3] + pad)) };
}
fn hash(seed: u64, data: anytype) u64 {
    return std.hash.Wyhash.hash(seed, std.mem.asBytes(&data));
}
pub const Stop = extern struct { color: Vec4, at: f32, spare: [3]f32 = @splat(0) };
const Triplet = [3]f32;

fn mul3(matrix: [3]Triplet, vector: Triplet) Triplet {
    var result: Triplet = undefined;
    for (&result, matrix) |*out, row| out.* = row[0] * vector[0] + row[1] * vector[1] + row[2] * vector[2];
    return result;
}

fn toLab(color: Vec4) Triplet {
    var linear: Triplet = undefined;
    for (&linear, color[0..3]) |*out, x| out.* = if (x <= 0.04045) x / 12.92 else std.math.pow(f32, (x + 0.055) / 1.055, 2.4);
    var lms = mul3(.{ .{ 0.41222147, 0.53633254, 0.05144599 }, .{ 0.21190350, 0.68069955, 0.10739696 }, .{ 0.08830246, 0.28171884, 0.62997870 } }, linear);
    for (&lms) |*v| v.* = std.math.cbrt(v.*);
    return mul3(.{ .{ 0.21045426, 0.79361779, -0.00407205 }, .{ 1.97799850, -2.42859221, 0.45059371 }, .{ 0.02590404, 0.78277177, -0.80867577 } }, lms);
}

// std140, set 1 binding 0. The image-size array uses a 16-byte stride.
// Origin 224:8, CurR 232:4, RingAlpha 236:4, RingCol 240:16, SheenCol 256:16.
pub const WaveUniforms = extern struct {
    image_sizes: [4]Vec4,
    rect_size: [2]f32,
    scale: f32,
    pad: f32 = 0,
    builtins: [36]f32 = @splat(0),
    origin: [2]f32,
    radius: f32,
    ring_alpha: f32,
    ring_col: Vec4,
    sheen_col: Vec4,
};
comptime {
    if (@sizeOf(WaveUniforms) != 272 or @offsetOf(WaveUniforms, "origin") != 224 or @offsetOf(WaveUniforms, "sheen_col") != 256) @compileError("theme wave std140 mismatch");
}
const Clip = struct { rect: Rect, radius: f32, parent: usize, key: u64, mask: u64 = 0 };
const none = std.math.maxInt(usize);
const Item = struct {
    i: vk.Instance,
    classes: u32,
    flags: u32 = 0,
    image: u64 = 0,
    effect: u64 = 0,
    blur: f32 = 0,
    clip: usize = none,
    area: Box,
    stops_start: usize = 0,
    stops_len: usize = 0,
    wave: usize = 0,
    textures: [2]u64 = .{ 0, 0 },
    revision: u64 = 0,
};
const Stamp = struct { key: u64, area: Box };
pub const Cache = struct {
    allocator: A,
    previous: std.ArrayList(Stamp) = .empty,
    full: ?u64 = null,
    prefix: ?u64 = null,
    base: ?u64 = null,
    submissions: u64 = 0,
    last_renderer: ?*R = null,
    last_submission: u64 = 0,
    pub fn deinit(c: *Cache) void {
        c.previous.deinit(c.allocator);
    }
};
pub const Atlases = struct {
    mask: u64 = 0,
    color: u64 = 0,
    mask_size: [2]u32 = .{ 1, 1 },
    color_size: [2]u32 = .{ 1, 1 },
    // Append-only sheets retain their first handle as a content identity
    // across growth. Mutable sheets can invalidate existing quads via version.
    mask_identity: ?u64 = null,
    color_identity: ?u64 = null,
    version: u64 = 0,
};
pub const Scene = struct {
    a: A,
    width: u32,
    height: u32,
    clear: Vec4,
    atlases: Atlases = .{},
    items: std.ArrayList(Item) = .empty,
    clips: std.ArrayList(Clip) = .empty,
    stops: std.ArrayList(Stop) = .empty,
    waves: std.ArrayList(WaveUniforms) = .empty,
    active_clip: usize = none,
    pub fn init(a: A, w: u32, h: u32, clear: Vec4) Scene {
        return .{ .a = a, .width = w, .height = h, .clear = clear };
    }
    pub fn deinit(s: *Scene) void {
        s.items.deinit(s.a);
        s.clips.deinit(s.a);
        s.stops.deinit(s.a);
        s.waves.deinit(s.a);
    }
    pub fn pushClip(s: *Scene, q: Rect, radius: f32) !void {
        const parent = s.active_clip;
        const clip_key = hash(hash(if (parent == none) 0 else s.clips.items[parent].key, q), radius);
        try s.clips.append(s.a, .{ .rect = q, .radius = radius, .parent = parent, .key = clip_key });
        s.active_clip = s.clips.items.len - 1;
    }
    pub fn popClip(s: *Scene) !void {
        if (s.active_clip == none) return error.ClipUnderflow;
        s.active_clip = s.clips.items[s.active_clip].parent;
    }
    /// Append an independent overlay in paint order after the workbench.
    pub fn appendScene(s: *Scene, overlay: *const Scene) !void {
        const clip_base = s.clips.items.len;
        const stop_base = s.stops.items.len;
        const wave_base = s.waves.items.len;
        try s.clips.ensureUnusedCapacity(s.a, overlay.clips.items.len);
        try s.items.ensureUnusedCapacity(s.a, overlay.items.items.len);
        try s.stops.ensureUnusedCapacity(s.a, overlay.stops.items.len);
        try s.waves.ensureUnusedCapacity(s.a, overlay.waves.items.len);
        s.stops.appendSliceAssumeCapacity(overlay.stops.items);
        s.waves.appendSliceAssumeCapacity(overlay.waves.items);
        for (overlay.clips.items) |source| {
            var clip = source;
            if (clip.parent != none) clip.parent += clip_base;
            s.clips.appendAssumeCapacity(clip);
        }
        for (overlay.items.items) |source| {
            var it = source;
            if (it.clip != none) it.clip += clip_base;
            it.stops_start += stop_base;
            it.wave += wave_base;
            s.items.appendAssumeCapacity(it);
        }
    }
    fn item(s: *Scene, q: Rect, radius: f32, color: Vec4, classes: u32) !*Item {
        var i = std.mem.zeroes(vk.Instance);
        i.rect = q;
        i.radii = @splat(std.math.sign(radius) * @min(@abs(radius), @max(0, @min(q[2], q[3]) * 0.5)));
        i.color = color;
        i.params[3] = 1;
        i.transform0[0] = 1;
        i.transform1 = .{ 0, 1, 0, 3 };
        try s.items.append(s.a, .{ .i = i, .classes = classes, .flags = @intFromBool(radius < 0), .clip = s.active_clip, .area = bounds(q, 1) });
        return &s.items.items[s.items.items.len - 1];
    }
    pub fn box(s: *Scene, q: Rect, radius: f32, color: Vec4) !void {
        _ = try s.item(q, radius, color, 2);
    }
    pub fn hole(s: *Scene, q: Rect, radius: f32) !void {
        const it = try s.item(q, radius, @splat(1), 2);
        it.flags |= 2;
    }
    pub fn border(s: *Scene, q: Rect, radius: f32, fill: Vec4, ink: Vec4, widths: Vec4, dashed: bool) !void {
        const it = try s.item(q, radius, fill, 4);
        it.i.border = ink;
        it.i.uv = widths;
        it.i.params[1] = number(@intFromBool(dashed));
        for (0..4) |j| it.i.inner[j] = std.math.sign(radius) * @max(0, @abs(radius) - @max(widths[j], widths[(j + 3) % 4]));
    }
    pub fn gradient(s: *Scene, q: Rect, radius: f32, radial: bool, axis: Vec4, colors: []const Stop) !void {
        const first = s.stops.items.len;
        try s.stops.appendSlice(s.a, colors);
        const it = try s.item(q, radius, @splat(0), 4);
        it.i.grad = axis;
        it.i.params[2] = if (radial) 8 else 4;
        it.stops_start = first;
        it.stops_len = colors.len;
    }
    pub fn linearOklab(s: *Scene, q: Rect, radius: f32, axis: Vec4, colors: []const Stop) !void {
        const first = s.stops.items.len;
        try s.gradient(q, radius, false, axis, colors);
        for (s.stops.items[first..]) |*st| st.spare = toLab(st.color);
        s.items.items[s.items.items.len - 1].i.params[2] = 5;
    }
    /// GPU conic-gradient rounded-rect stroke (params[1]=2, params[2]=6, Oklab interpolated).
    pub fn conicBorder(s: *Scene, q: Rect, radius: f32, width: f32, start_angle: f32, colors: []const Stop) !void {
        if (colors.len == 0 or width <= 0) return;
        const first = s.stops.items.len;
        try s.stops.appendSlice(s.a, colors);
        for (s.stops.items[first..]) |*st| st.spare = toLab(st.color);
        const it = try s.item(q, radius, @splat(0), 4);
        it.i.border = .{ 1, 1, 1, 1 };
        it.i.uv = @splat(width);
        it.i.params[1] = 2;
        it.i.params[2] = 6;
        it.i.grad = .{ q[0] + q[2] * 0.5, q[1] + q[3] * 0.5, start_angle, 0 };
        const abs_rad = @abs(radius);
        const sign_rad = std.math.sign(radius);
        for (0..4) |j| it.i.inner[j] = sign_rad * @max(0, abs_rad - width);
        it.stops_start = first;
        it.stops_len = colors.len;
    }
    pub fn shadow(s: *Scene, q: Rect, radius: f32, ink: Vec4, sigma: f32, cutout: Rect, inset: bool) !void {
        const it = try s.item(q, radius, ink, 8);
        it.i.inner = @splat(radius);
        it.i.uv = cutout;
        it.i.params = .{ 1, number(@intFromBool(inset)), sigma, 1 };
        it.area = bounds(q, 3 * sigma + 1);
    }
    pub fn image(s: *Scene, q: Rect, radius: f32, handle: u64, uv: Vec4, revision: u64) !void {
        const it = try s.item(q, radius, @splat(1), 64);
        it.i.params[0] = 4;
        it.i.uv = uv;
        it.image = handle;
        it.revision = revision;
    }
    pub fn glyph(s: *Scene, q: Rect, pixels: Vec4, color: Vec4, is_color: bool) !void {
        const it = try s.item(q, 0, color, if (is_color) 64 else 16);
        it.i.params[0] = if (is_color) 3 else 2;
        it.i.uv = pixels;
        if (!is_color) {
            // DirectWrite 1.8 gamma coverage coefficients consumed by the fragment shader.
            it.i.radii = .{ 0.148054421, -0.894594550, 1.47590804, -0.324668258 };
            it.i.inner[0] = 1;
        }
    }
    pub fn maskQuad(s: *Scene, q: Rect, pixels: Vec4, ink: Vec4) !void {
        const it = try s.item(q, 0, ink, 16);
        it.i.params[0] = 2;
        it.i.uv = pixels;
    }
    /// Apply an affine pose to the last quad and publish its transformed damage bounds.
    pub fn transformLast(s: *Scene, row_x: [3]f32, row_y: [3]f32) void {
        const it = &s.items.items[s.items.items.len - 1];
        const q = it.i.rect;
        const x = row_x[0] * q[0] + row_x[1] * q[1] + row_x[2];
        const y = row_y[0] * q[0] + row_y[1] * q[1] + row_y[2];
        const xx = row_x[0] * q[2];
        const xy = row_x[1] * q[3];
        const yx = row_y[0] * q[2];
        const yy = row_y[1] * q[3];
        it.area = bounds(.{ x + @min(0, xx) + @min(0, xy), y + @min(0, yx) + @min(0, yy), @abs(xx) + @abs(xy), @abs(yx) + @abs(yy) }, 2);
        it.i.transform0 = row_x ++ [1]f32{1};
        it.i.transform1 = row_y ++ [1]f32{3};
        it.classes = 1;
    }

    /// Apply a screen-space 2D pose (scale about pivot + translate) and opacity multiplier
    /// to a contiguous range of recorded items and clips in device pixels.
    pub fn applyPoseAndOpacity(
        s: *Scene,
        first_item: usize,
        first_clip: usize,
        tx: f32,
        ty: f32,
        sx: f32,
        sy: f32,
        pivot_x: f32,
        pivot_y: f32,
        opacity: f32,
    ) void {
        const has_pose = tx != 0 or ty != 0 or sx != 1 or sy != 1;
        const op = std.math.clamp(opacity, 0, 1);
        const has_op = op < 0.9999;
        if (!has_pose and !has_op) return;
        const ox = pivot_x * (1 - sx) + tx;
        const oy = pivot_y * (1 - sy) + ty;
        const rad_scale = @min(@abs(sx), @abs(sy));
        if (has_pose) {
            for (s.clips.items[first_clip..]) |*clip| {
                clip.rect = .{
                    sx * clip.rect[0] + ox,
                    sy * clip.rect[1] + oy,
                    clip.rect[2] * sx,
                    clip.rect[3] * sy,
                };
                clip.radius *= rad_scale;
                clip.key = hash(hash(if (clip.parent == none) 0 else s.clips.items[clip.parent].key, clip.rect), clip.radius);
            }
        }
        for (s.items.items[first_item..]) |*it| {
            if (has_op) it.i.params[3] *= op;
            if (!has_pose) continue;
            if (it.effect == 1 or it.effect == 2) {
                it.i.rect = .{
                    sx * it.i.rect[0] + ox,
                    sy * it.i.rect[1] + oy,
                    it.i.rect[2] * sx,
                    it.i.rect[3] * sy,
                };
                for (&it.i.radii) |*r| r.* *= rad_scale;
                it.area = bounds(it.i.rect, @max(2, it.blur * 3 + 2));
                continue;
            }
            const a = it.i.transform0[0];
            const b = it.i.transform0[1];
            const c = it.i.transform0[2];
            const d = it.i.transform1[0];
            const e = it.i.transform1[1];
            const f = it.i.transform1[2];
            const nx0 = sx * a;
            const nx1 = sx * b;
            const nx2 = sx * c + ox;
            const ny0 = sy * d;
            const ny1 = sy * e;
            const ny2 = sy * f + oy;
            it.i.transform0[0] = nx0;
            it.i.transform0[1] = nx1;
            it.i.transform0[2] = nx2;
            it.i.transform0[3] = 1;
            it.i.transform1[0] = ny0;
            it.i.transform1[1] = ny1;
            it.i.transform1[2] = ny2;
            const q = it.i.rect;
            const x = nx0 * q[0] + nx1 * q[1] + nx2;
            const y = ny0 * q[0] + ny1 * q[1] + ny2;
            const xx = nx0 * q[2];
            const xy = nx1 * q[3];
            const yx = ny0 * q[2];
            const yy = ny1 * q[3];
            const pad: f32 = if (it.i.params[0] == 1) 3 * it.i.params[2] + 2 else 2;
            it.area = bounds(.{
                x + @min(0, xx) + @min(0, xy),
                y + @min(0, yx) + @min(0, yy),
                @abs(xx) + @abs(xy),
                @abs(yx) + @abs(yy),
            }, pad);
            it.classes = 1;
        }
    }

    pub fn backdropGlass(s: *Scene, q: Rect, radius: f32, p: theme.Palette, scale: f32) !void {
        if (p.glass_level <= 0.005) return s.box(q, radius, theme.withAlpha(p.panel_opaque, 1));
        if (scale <= 0) return error.InvalidScale;
        const glass = theme.settingsGlass(p, @min(q[2], q[3]), scale);
        try s.backdropGlassLens(q, radius, glass);
        const edge = theme.withAlpha(glass.sheen, @min(0.82, glass.sheen[3] * 2.2));
        try s.opticalSheen(q, radius, glass.sheen, edge, scale);
    }

    /// Record the cached backdrop effect. Surface optics are separate draws in the suffix.
    pub fn backdropGlassLens(s: *Scene, q: Rect, radius: f32, glass: theme.GlassMaterial) !void {
        const it = try s.item(q, radius, glass.tint, 1);
        it.i.params[0] = 6;
        it.effect = 1;
        it.blur = glass.blur;
        it.i.inner = glass.lens;
        it.i.color2 = glass.tone;
        it.i.border = .{ 0, 1, 0, 0 };
    }

    pub fn opticalSheen(s: *Scene, q: Rect, radius: f32, sheen: Vec4, edge: Vec4, scale: f32) !void {
        if (sheen[3] == 0 and edge[3] == 0) return;
        try s.pushClip(q, radius);
        defer s.popClip() catch unreachable;
        const empty = theme.withAlpha(edge, 0);
        const h = @min(q[3] * 0.44, 72 * scale);
        if (sheen[3] > 0 and h > 4 * scale) try s.gradient(.{ q[0], q[1], q[2], h }, 0, false, .{ q[0], q[1], q[0], q[1] + h }, &.{ .{ .at = 0, .color = sheen }, .{ .at = 0.45, .color = theme.withAlpha(sheen, sheen[3] * sheen[3] * 0.42) }, .{ .at = 1, .color = theme.withAlpha(sheen, 0) } });
        if (edge[3] == 0) return;
        const inset = @min(radius * 0.52, 10 * scale);
        const left = q[0] + inset;
        const right = q[0] + q[2] - inset;
        if (right - left > 8 * scale) {
            try s.gradient(.{ left, q[1] + 0.5 * scale, right - left, scale }, 0.5 * scale, false, .{ left, 0, right, 0 }, &.{ .{ .at = 0, .color = empty }, .{ .at = 0.14, .color = edge }, .{ .at = 0.58, .color = theme.withAlpha(edge, edge[3] * edge[3] * 0.82) }, .{ .at = 0.88, .color = theme.withAlpha(edge, edge[3] * edge[3] * 0.52) }, .{ .at = 1, .color = empty } });
            if (q[3] > 26 * scale) try s.gradient(.{ left, q[1] + q[3] - 1.3 * scale, right - left, 0.8 * scale }, 0.4 * scale, false, .{ left, 0, right, 0 }, &.{ .{ .at = 0, .color = empty }, .{ .at = 0.24, .color = theme.withAlpha(edge, edge[3] * edge[3] * 0.30 * 0.65) }, .{ .at = 0.72, .color = theme.withAlpha(edge, edge[3] * edge[3] * 0.30) }, .{ .at = 1, .color = empty } });
        }
        const side = @min(q[3] - 2 * inset, @max(0.64 * q[3], 24 * scale));
        const top = q[1] + inset;
        if (side > 10 * scale and q[2] > 24 * scale) try s.gradient(.{ q[0] + 0.5 * scale, top, scale, side }, 0.5 * scale, false, .{ 0, top, 0, top + side }, &.{ .{ .at = 0, .color = empty }, .{ .at = 0.14, .color = theme.withAlpha(edge, edge[3] * edge[3] * 0.68) }, .{ .at = 0.62, .color = theme.withAlpha(edge, edge[3] * edge[3] * 0.68 * 0.38) }, .{ .at = 1, .color = empty } });
    }
    pub fn backdropBlur(s: *Scene, q: Rect, radius: f32, sigma: f32) !void {
        const it = try s.item(q, radius, .{ 1, 1, 0, 1 }, 1);
        it.effect = 2;
        it.i.params[0] = 6;
        it.blur = @max(0, sigma);
    }
    /// Geometry is in device pixels. Scale preserves the shader's 14 DIP feather at any DPI.
    pub fn themeWave(s: *Scene, new: u64, old: u64, origin: [2]f32, radius: f32, alpha: f32, ring: Vec4, sheen: Vec4, revision: u64, scale: f32) !void {
        if (scale <= 0) return error.InvalidScale;
        const w = number(s.width);
        const h = number(s.height);
        const idx = s.waves.items.len;
        try s.waves.append(s.a, .{ .image_sizes = .{ .{ w, h, 0, 0 }, .{ w, h, 0, 0 }, @splat(0), @splat(0) }, .rect_size = .{ w / scale, h / scale }, .scale = scale, .origin = .{ origin[0] / scale, origin[1] / scale }, .radius = radius / scale, .ring_alpha = alpha, .ring_col = ring, .sheen_col = sheen });
        const it = try s.item(.{ 0, 0, w, h }, 0, @splat(0), 1);
        it.i.params[0] = 6;
        it.effect = 3;
        it.wave = idx;
        it.textures = .{ new, old };
        it.revision = revision;
    }
    fn key(s: *Scene, r: *R, it: Item) u64 {
        var h = hash(0, it.i);
        inline for (.{ "classes", "flags", "image", "effect", "blur", "textures", "revision" }) |field| h = hash(h, @field(it, field));
        for ([_]u64{ it.image, it.textures[0], it.textures[1] }) |handle| {
            if (handle != 0) h = hash(h, if (r.resources.textures.getPtr(handle)) |entry| entry.revision else std.math.maxInt(u64));
        }
        if (it.clip != none) h = hash(h, s.clips.items[it.clip].key);
        if (it.i.params[0] == 2 or it.i.params[0] == 3) {
            const mask = it.i.params[0] == 2;
            const identity = if (mask) s.atlases.mask_identity else s.atlases.color_identity;
            h = hash(h, identity orelse if (mask) s.atlases.mask else s.atlases.color);
            if (identity == null) h = hash(h, if (mask) s.atlases.mask_size else s.atlases.color_size);
            h = hash(h, s.atlases.version);
        }
        if (it.stops_len > 0) h = std.hash.Wyhash.hash(h, std.mem.sliceAsBytes(s.stops.items[it.stops_start..][0..it.stops_len]));
        if (it.effect == 3) h = hash(h, s.waves.items[it.wave]);
        return h;
    }
    pub fn render(s: *Scene, r: *R, c: *Cache, present: bool) !Mode {
        var arena = std.heap.ArenaAllocator.init(s.a);
        defer arena.deinit();
        const a = arena.allocator();
        const base = hash(hash(hash(0, s.clear), s.width), s.height);
        var full = base;
        var prefix: ?u64 = null;
        var split: usize = 0;
        const stamps = try a.alloc(Stamp, s.items.items.len);
        for (s.items.items, 0..) |it, j| {
            const k = s.key(r, it);
            full = hash(full, k);
            stamps[j] = .{ .key = k, .area = it.area };
            if (it.effect == 1 or it.effect == 2) {
                split = j + 1;
                prefix = full;
            }
        }
        const retained = c.last_renderer == r and c.last_submission == r.submission_id and !(present and r.present_whole);
        if (retained and c.full == full and r.valid_surface and !r.present_deferred and r.cb == null) return .unchanged;
        const mode: Mode = if (prefix != null) (if (retained and c.prefix == prefix and r.valid_backdrop and !r.present_deferred) Mode.hit else .miss) else if (retained and c.base == base and r.valid_surface and !r.present_deferred and c.prefix == null) .partial else .whole;
        var damage: std.ArrayList(Box) = .empty;
        const suffix = stamps[split..];
        if (mode == .hit or mode == .partial) {
            try changedAreas(a, &damage, c.previous.items, suffix);
        }
        try c.previous.ensureTotalCapacity(c.allocator, suffix.len);
        if (r.cb == null) try r.begin();
        errdefer if (r.cb != null) r.abandon();
        const pre = if (mode == .hit) null else try s.compile(r, a, if (split == 0) s.items.items else s.items.items[0..split]);
        const post = if (split == 0) null else try s.compile(r, a, s.items.items[split..]);
        try r.submitFrame(@backingInt(mode), if (pre) |*v| v else null, if (post) |*v| v else null, damage.items, present);
        c.last_renderer = r;
        c.last_submission = r.submission_id;
        c.full = full;
        c.prefix = prefix;
        c.base = base;
        c.previous.clearRetainingCapacity();
        c.previous.appendSliceAssumeCapacity(suffix);
        c.submissions += 1;
        return mode;
    }
    /// Record an uncached reference frame into an already open renderer frame.
    pub fn renderWhole(s: *Scene, r: *R, present: bool) !void {
        var arena = std.heap.ArenaAllocator.init(s.a);
        defer arena.deinit();
        try r.submitFrame(0, &try s.compile(r, arena.allocator(), s.items.items), null, &.{}, present);
    }
    /// Record a retained canvas in the current frame. The high ID bit is reserved for clip masks.
    pub fn captureCanvas(s: *Scene, r: *R, id: u64) !u64 {
        var arena = std.heap.ArenaAllocator.init(s.a);
        defer arena.deinit();
        if (id >> 63 != 0) return error.ReservedCanvasId;
        return r.drawCanvas(id, &try s.compile(r, arena.allocator(), s.items.items));
    }
    fn clipped(s: *Scene, r: *R, idx: usize, i: *vk.Instance, b: *vk.VkBatch) anyerror!void {
        if (idx == none) return;
        const clip = &s.clips.items[idx];
        b.scissor = b.scissor.intersect(bounds(clip.rect, 0));
        if (clip.parent == none) {
            if (clip.radius < 0) b.flags |= 1;
            i.transform1[3] = 0;
            i.clip = clip.rect;
            i.clip_radii = @splat(clip.radius);
            return;
        }
        if (clip.mask == 0) {
            var mask = std.mem.zeroes(vk.Instance);
            mask.rect = clip.rect;
            mask.radii = @splat(clip.radius);
            mask.color = @splat(1);
            mask.params[3] = 1;
            mask.transform0[0] = 1;
            mask.transform1 = .{ 0, 1, 0, 3 };
            var batch = std.mem.zeroes(vk.VkBatch);
            batch.scissor = Box.full(s.width, s.height);
            batch.count = 1;
            batch.classes = 2;
            batch.flags = @intFromBool(clip.radius < 0);
            try s.clipped(r, clip.parent, &mask, &batch);
            var list = std.mem.zeroes(vk.VkDrawList);
            list.width = s.width;
            list.height = s.height;
            list.instances = @ptrCast(&mask);
            list.instance_count = 1;
            list.batches = @ptrCast(&batch);
            list.batch_count = 1;
            clip.mask = try r.drawCanvas((@as(u64, 1) << 63) | idx, &list);
        }
        b.clip_mask = clip.mask;
        i.transform1[3] = 1;
        i.clip = .{ 0, 0, number(s.width), number(s.height) };
    }
    fn compile(s: *Scene, r: *R, a: A, items: []const Item) !vk.VkDrawList {
        // A capture between frames can reuse a scratch canvas ID. Only reuse
        // its mask inside this compilation, while the recorded contents are known.
        for (s.clips.items) |*clip| clip.mask = 0;
        var batches: std.ArrayList(vk.VkBatch) = .empty;
        var backs: std.ArrayList(vk.VkBackdrop) = .empty;
        var stops: std.ArrayList(Stop) = .empty;
        var uniforms: std.ArrayList(WaveUniforms) = .empty;
        const instances = try a.alloc(vk.Instance, items.len);
        for (items, instances, 0..) |it, *i, j| {
            i.* = it.i;
            var b = std.mem.zeroes(vk.VkBatch);
            b.start = @intCast(j);
            b.count = 1;
            b.bounds = it.area;
            b.scissor = Box.full(s.width, s.height);
            b.classes = it.classes;
            b.flags = it.flags;
            b.image = it.image;
            b.effect_id = it.effect;
            try s.clipped(r, it.clip, i, &b);
            if (it.stops_len > 0) {
                i.color2 = .{ number(stops.items.len), number(it.stops_len), 0, 0 };
                try stops.appendSlice(a, s.stops.items[it.stops_start..][0..it.stops_len]);
            }
            if (i.params[0] == 2 or i.params[0] == 3) {
                const dim = if (i.params[0] == 2) s.atlases.mask_size else s.atlases.color_size;
                for (&i.uv, 0..) |*v, k| v.* /= number(dim[k % 2]);
            }
            if (it.effect != 0) {
                try r.shaders.register(it.effect, if (it.effect == 3) 0 else @intCast(it.effect), if (it.effect == 3) vk.theme_wave_shader else &.{});
                if (it.effect == 3) {
                    b.flags |= 8;
                    b.uniform_offset = @intCast(uniforms.items.len * @sizeOf(WaveUniforms));
                    b.uniform_len = @sizeOf(WaveUniforms);
                    try uniforms.append(a, s.waves.items[it.wave]);
                    b.shader_textures = .{ it.textures[0], it.textures[1], 0, 0 };
                } else {
                    const bk = backdrop(i.rect, s.width, s.height, it.blur);
                    try backs.append(a, bk);
                    b.backdrop_index = @intCast(backs.items.len);
                    i.params[2] = number(bk.down.down);
                    i.uv = .{ number(bk.down.origin[0]), number(bk.down.origin[1]), number(bk.width), number(bk.height) };
                }
            }
            if (batches.items.len > 0 and b.effect_id == 0) {
                const prev = &batches.items[batches.items.len - 1];
                if (prev.effect_id == 0 and prev.classes == b.classes and prev.flags == b.flags and prev.image == b.image and prev.clip_mask == b.clip_mask and std.meta.eql(prev.scissor, b.scissor)) {
                    prev.count += 1;
                    prev.bounds = combine(prev.bounds, b.bounds);
                    continue;
                }
            }
            try batches.append(a, b);
        }
        var l = std.mem.zeroes(vk.VkDrawList);
        l.width = s.width;
        l.height = s.height;
        l.clear_rgba = theme.premul(s.clear);
        l.mask_atlas = s.atlases.mask;
        l.color_atlas = s.atlases.color;
        l.instances = @ptrCast(instances.ptr);
        l.instance_count = @intCast(items.len);
        l.batches = batches.items.ptr;
        l.batch_count = @intCast(batches.items.len);
        l.backdrops = backs.items.ptr;
        l.backdrop_count = @intCast(backs.items.len);
        l.uniform_data = @ptrCast(uniforms.items.ptr);
        l.uniform_data_len = @intCast(uniforms.items.len * @sizeOf(WaveUniforms));
        l.stops = @ptrCast(stops.items.ptr);
        l.stop_float_count = @intCast(stops.items.len * 8);
        return l;
    }
};
fn changedAreas(a: A, damage: *std.ArrayList(Box), old: []const Stamp, new: []const Stamp) !void {
    // Trim a shared tail before comparing positions. An inserted glyph must
    // damage the glyph and anything it moved, while stationary siblings survive.
    var old_end = old.len;
    var new_end = new.len;
    while (old_end > 0 and new_end > 0 and old[old_end - 1].key == new[new_end - 1].key) {
        old_end -= 1;
        new_end -= 1;
    }
    for (0..@max(old_end, new_end)) |j| {
        if (j < old_end and j < new_end and old[j].key == new[j].key) continue;
        if (j < old_end) try addArea(a, damage, old[j].area);
        if (j < new_end) try addArea(a, damage, new[j].area);
    }
}
fn areaSize(b: Box) i64 {
    return (@as(i64, b.right) - b.left) * (@as(i64, b.bottom) - b.top);
}
fn addArea(a: A, damage: *std.ArrayList(Box), box: Box) !void {
    if (box.empty()) return;
    var merged = box;
    var j: usize = 0;
    while (j < damage.items.len) {
        const other = damage.items[j];
        const both = combine(other, merged);
        // Adjacent text quads share a single scissor and backdrop copy.
        if (areaSize(both) <= areaSize(other) + areaSize(merged) + 32) {
            merged = both;
            _ = damage.swapRemove(j);
            j = 0;
        } else j += 1;
    }
    try damage.append(a, merged);
}
fn combine(a: Box, b: Box) Box {
    return .{ .left = @min(a.left, b.left), .top = @min(a.top, b.top), .right = @max(a.right, b.right), .bottom = @max(a.bottom, b.bottom) };
}
fn backdrop(q: Rect, w: u32, h: u32, blur: f32) vk.VkBackdrop {
    var b = std.mem.zeroes(vk.VkBackdrop);
    var d: u32 = 1;
    while (d < 8 and blur >= 4 * number(d)) d *= 2;
    const ds = number(d);
    const sigma = @sqrt(@max(0, blur * blur - ds * ds / 12)) / ds;
    const radius: i32 = @intFromFloat(@ceil(3 * sigma));
    const area = bounds(q, (number(radius) + 1) * ds).intersect(Box.full(w, h));
    b.width = (@as(u32, @intCast(@max(1, area.right - area.left))) + d - 1) / d;
    b.height = (@as(u32, @intCast(@max(1, area.bottom - area.top))) + d - 1) / d;
    b.down.down = @intCast(d);
    b.down.origin = .{ area.left, area.top };
    b.down.limit = .{ area.right - 1, area.bottom - 1 };
    b.blur_h.limit = .{ @intCast(b.width - 1), @intCast(b.height - 1) };
    b.blur_h.radius = radius;
    b.blur_h.sigma = sigma;
    b.blur_h.dir = .{ 1, 0 };
    b.blur_v = b.blur_h;
    b.blur_v.dir = .{ 0, 1 };
    b.has_blur = @intFromBool(radius > 0);
    return b;
}
