const std = @import("std");
pub const vk = @import("vk");
const theme = @import("theme.zig");
const A = std.mem.Allocator;
pub const Vec4 = [4]f32;
pub const Rect = Vec4;
pub const Box = vk.VkScissor;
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
const Clip = struct { rect: Rect, radius: f32, parent: usize, key: u64, bounds: Box, mask: u64 = 0 };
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
    sample_key: u64 = 0,
    region_slot: ?usize = null,
    uniform_blur: bool = false,
    sample_color: ?Vec4 = null,
    sample_change: ?Box = null,
    overlay_start: ?usize = null,
};
const Stamp = struct { key: u64, area: Box, hollow: Box = std.mem.zeroes(Box) };
const LensInput = struct { index: usize, stamp_index: usize, key: u64 };
const CachedEffect = struct {
    slot: usize,
    index: usize,
    sample_key: u64,
    pose_key: u64,
    bk_sig: u64,
    area: Box,
};
const EffectRecord = struct {
    slot: usize,
    index: usize,
    stamp_index: usize,
    sample_key: u64,
    pose_key: u64,
    bk_sig: u64,
    area: Box,
    bk: vk.VkBackdrop,
    sample: Box,
    sample_input_idx: ?usize,
};
const max_cached_effects = 16;

fn findPrevEffect(prev: []const CachedEffect, slot: usize) ?CachedEffect {
    for (prev) |pe| {
        if (pe.slot == slot) return pe;
    }
    return null;
}

pub const ScrollBlit = struct {
    first: usize,
    end: usize,
    rect: Box,
    scroll_y_px: i32,
    content_key: u64,
    clip: usize = none,
};

pub const Cache = struct {
    allocator: A,
    previous: std.ArrayList(Stamp) = .empty,
    captured_prefix: std.ArrayList(Stamp) = .empty,
    captured_content: ?u64 = null,
    stale_prefix: std.ArrayList(Box) = .empty,
    full: ?u64 = null,
    prefix: ?u64 = null,
    prefix_content: ?u64 = null,
    overlay_underlay: ?u64 = null,
    glass_count: usize = 0,
    lens_input: ?LensInput = null,
    prev_effects: [max_cached_effects]CachedEffect = undefined,
    prev_effect_count: usize = 0,
    scroll_blit_key: ?u64 = null,
    scroll_blit_rect: Box = std.mem.zeroes(Box),
    scroll_blit_y: i32 = 0,
    scroll_blit_ring_y: u32 = 0,
    scroll_blit_valid: bool = false,
    scratch: std.heap.ArenaAllocator.State = .{},
    base: ?u64 = null,
    submissions: u64 = 0,
    last_renderer: ?*R = null,
    last_submission: u64 = 0,
    pub fn deinit(c: *Cache) void {
        var scratch = c.scratch.promote(c.allocator);
        scratch.deinit();
        c.previous.deinit(c.allocator);
        c.captured_prefix.deinit(c.allocator);
        c.stale_prefix.deinit(c.allocator);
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
    // Boundary before a moving list. Retain the window chrome here while
    // scrolling, even when a later glass layer needs a new sample every frame.
    scroll_base: ?usize = null,
    scroll_blit: ?ScrollBlit = null,
    sample_change: ?Box = null,
    moving_column: ?struct { first: usize, right: i32 } = null,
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
        const parent_bounds = if (parent == none) Box.full(s.width, s.height) else s.clips.items[parent].bounds;
        try s.clips.append(s.a, .{ .rect = q, .radius = radius, .parent = parent, .key = clip_key, .bounds = parent_bounds.intersect(bounds(q, 0)) });
        s.active_clip = s.clips.items.len - 1;
    }
    pub fn popClip(s: *Scene) !void {
        if (s.active_clip == none) return error.ClipUnderflow;
        s.active_clip = s.clips.items[s.active_clip].parent;
    }
    /// Update a previously pushed clip rectangle and refresh derived bounds/keys
    /// for it and any descendant clips pushed after `clip_idx`.
    pub fn updateClipRect(s: *Scene, clip_idx: usize, q: Rect) void {
        if (clip_idx >= s.clips.items.len) return;
        const full = Box.full(s.width, s.height);
        const root_clip = &s.clips.items[clip_idx];
        root_clip.rect = q;
        root_clip.key = hash(hash(if (root_clip.parent == none) 0 else s.clips.items[root_clip.parent].key, q), root_clip.radius);
        const root_parent = if (root_clip.parent == none) full else s.clips.items[root_clip.parent].bounds;
        root_clip.bounds = root_parent.intersect(bounds(q, 0));
        for (s.clips.items[clip_idx + 1 ..]) |*child| {
            const p_bounds = if (child.parent == none) full else s.clips.items[child.parent].bounds;
            const p_key = if (child.parent == none) 0 else s.clips.items[child.parent].key;
            child.bounds = p_bounds.intersect(bounds(child.rect, 0));
            child.key = hash(hash(p_key, child.rect), child.radius);
        }
    }
    /// Append an independent overlay in paint order after the workbench.
    pub fn appendScene(s: *Scene, overlay: *const Scene) !void {
        const item_base = s.items.items.len;
        const clip_base = s.clips.items.len;
        const stop_base = s.stops.items.len;
        const wave_base = s.waves.items.len;
        try s.clips.ensureUnusedCapacity(s.a, overlay.clips.items.len);
        try s.items.ensureUnusedCapacity(s.a, overlay.items.items.len);
        try s.stops.ensureUnusedCapacity(s.a, overlay.stops.items.len);
        try s.waves.ensureUnusedCapacity(s.a, overlay.waves.items.len);
        s.stops.appendSliceAssumeCapacity(overlay.stops.items);
        s.waves.appendSliceAssumeCapacity(overlay.waves.items);
        const full = Box.full(s.width, s.height);
        for (overlay.clips.items) |source| {
            var clip = source;
            if (clip.parent != none) clip.parent += clip_base;
            const parent_bounds = if (clip.parent == none) full else s.clips.items[clip.parent].bounds;
            clip.bounds = parent_bounds.intersect(bounds(clip.rect, 0));
            s.clips.appendAssumeCapacity(clip);
        }
        for (overlay.items.items) |source| {
            var it = source;
            it.overlay_start = item_base + (source.overlay_start orelse 0);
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
        // For radial glows whose outer stop is transparent (alpha == 0), every pixel
        // beyond axis[2] * last_stop.at contributes strictly zero under Source-Over.
        // Tighten item.area to the non-zero disk bounding box (keeping rect intact).
        if (radial and colors.len > 0 and colors[colors.len - 1].color[3] == 0 and axis[2] > 0) {
            const r_eff = @max(@as(f32, 0), axis[2] * @max(@as(f32, 0), colors[colors.len - 1].at));
            const disk = bounds(.{ axis[0] - r_eff, axis[1] - r_eff, 2 * r_eff, 2 * r_eff }, 1);
            it.area = it.area.intersect(disk);
        }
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
            const full = Box.full(s.width, s.height);
            for (s.clips.items[first_clip..]) |*clip| {
                clip.rect = .{
                    sx * clip.rect[0] + ox,
                    sy * clip.rect[1] + oy,
                    clip.rect[2] * sx,
                    clip.rect[3] * sy,
                };
                clip.radius *= rad_scale;
                clip.key = hash(hash(if (clip.parent == none) 0 else s.clips.items[clip.parent].key, clip.rect), clip.radius);
                const parent_bounds = if (clip.parent == none) full else s.clips.items[clip.parent].bounds;
                clip.bounds = parent_bounds.intersect(bounds(clip.rect, 0));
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
                // Padded input belongs to the blur pass. Only the lens itself
                // writes pixels to the scene.
                it.area = bounds(it.i.rect, 2);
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
            // Keep the original fractional transform and opacity for translation and
            // pure axis-aligned scale (e.g. modal/menu enter transitions). Only rotation/shear
            // needs the fully general uber-shader pipeline.
            it.classes = if (nx1 == 0 and ny0 == 0)
                vk.translatedClass(it.classes)
            else
                1;
        }
    }

    /// Translate all clips and items by an exact integer pixel offset without enabling
    /// affine transforms on axis-aligned primitives, preserving fast_ui / fast_grad / fast_shadow.
    fn translateInt(s: *Scene, dx: i32, dy: i32) void {
        if (dx == 0 and dy == 0) return;
        const tx = number(dx);
        const ty = number(dy);
        const full = Box.full(s.width, s.height);
        for (s.clips.items) |*clip| {
            clip.rect[0] += tx;
            clip.rect[1] += ty;
            clip.key = hash(hash(if (clip.parent == none) 0 else s.clips.items[clip.parent].key, clip.rect), clip.radius);
            const parent_bounds = if (clip.parent == none) full else s.clips.items[clip.parent].bounds;
            clip.bounds = parent_bounds.intersect(bounds(clip.rect, 0));
        }
        for (s.items.items) |*it| {
            if (it.i.transform0[3] == 0) {
                it.i.rect[0] += tx;
                it.i.rect[1] += ty;
                if (it.i.params[0] == 1) {
                    // Shadow cutout rect.
                    it.i.uv[0] += tx;
                    it.i.uv[1] += ty;
                } else if (it.classes == 4) {
                    if (it.i.params[2] == 4 or it.i.params[2] == 5) {
                        // Linear gradient endpoints (x0, y0, x1, y1).
                        it.i.grad[0] += tx;
                        it.i.grad[1] += ty;
                        it.i.grad[2] += tx;
                        it.i.grad[3] += ty;
                    } else if (it.i.params[2] == 8 or it.i.params[2] == 6) {
                        // Radial / conic gradient center (cx, cy).
                        it.i.grad[0] += tx;
                        it.i.grad[1] += ty;
                    }
                }
            } else {
                it.i.transform0[2] += tx;
                it.i.transform1[2] += ty;
            }
            it.area = .{
                .left = it.area.left + dx,
                .top = it.area.top + dy,
                .right = it.area.right + dx,
                .bottom = it.area.bottom + dy,
            };
        }
    }

    pub fn backdropGlass(s: *Scene, q: Rect, radius: f32, p: theme.Palette, scale: f32) !void {
        if (p.glass_level <= 0.005) return s.box(q, radius, theme.withAlpha(theme.settingsSheetBase(p), 1));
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

    /// The menu moves inside this envelope. Keep its sample grid fixed so
    /// changing opacity, scale or corner radius cannot shimmer or reblur it.
    pub fn menuGlass(s: *Scene, q: Rect, radius: f32, glass: theme.GlassMaterial, travel: f32) !void {
        try s.backdropGlassLens(q, radius, glass);
        // For effects compile() replaces UVs with the resolved texture mapping.
        s.items.items[s.items.items.len - 1].i.uv = .{ q[0], q[1] - travel, q[2], q[3] + 2 * travel };
    }

    pub fn opticalSheen(s: *Scene, q: Rect, radius: f32, sheen: Vec4, edge: Vec4, scale: f32) !void {
        if (sheen[3] == 0 and edge[3] == 0) return;
        try s.pushClip(q, radius);
        defer s.popClip() catch unreachable;
        const empty = theme.withAlpha(edge, 0);
        const h = @min(q[3] * 0.44, 72 * scale);
        if (sheen[3] > 0 and h > 4 * scale) try s.gradient(.{ q[0], q[1], q[2], h }, 0, false, .{ q[0], q[1], q[0], q[1] + h }, &.{ .{ .at = 0, .color = sheen }, .{ .at = 0.45, .color = theme.withAlpha(sheen, sheen[3] * 0.42) }, .{ .at = 1, .color = theme.withAlpha(sheen, 0) } });
        if (edge[3] == 0) return;
        const inset = @min(radius * 0.52, 10 * scale);
        const left = q[0] + inset;
        const right = q[0] + q[2] - inset;
        if (right - left > 8 * scale) {
            try s.gradient(.{ left, q[1] + 0.5 * scale, right - left, scale }, 0.5 * scale, false, .{ left, 0, right, 0 }, &.{ .{ .at = 0, .color = empty }, .{ .at = 0.14, .color = edge }, .{ .at = 0.58, .color = theme.withAlpha(edge, edge[3] * 0.82) }, .{ .at = 0.88, .color = theme.withAlpha(edge, edge[3] * 0.52) }, .{ .at = 1, .color = empty } });
            if (q[3] > 26 * scale) try s.gradient(.{ left, q[1] + q[3] - 1.3 * scale, right - left, 0.8 * scale }, 0.4 * scale, false, .{ left, 0, right, 0 }, &.{ .{ .at = 0, .color = empty }, .{ .at = 0.24, .color = theme.withAlpha(edge, edge[3] * 0.30 * 0.65) }, .{ .at = 0.72, .color = theme.withAlpha(edge, edge[3] * 0.30) }, .{ .at = 1, .color = empty } });
        }
        const side = @min(q[3] - 2 * inset, @max(0.64 * q[3], 24 * scale));
        const top = q[1] + inset;
        if (side > 10 * scale and q[2] > 24 * scale) try s.gradient(.{ q[0] + 0.5 * scale, top, scale, side }, 0.5 * scale, false, .{ 0, top, 0, top + side }, &.{ .{ .at = 0, .color = empty }, .{ .at = 0.14, .color = theme.withAlpha(edge, edge[3] * 0.68) }, .{ .at = 0.62, .color = theme.withAlpha(edge, edge[3] * 0.68 * 0.38) }, .{ .at = 1, .color = empty } });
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
    const AtlasSigs = struct { mask: u64, color: u64 };
    fn computeAtlasSigs(s: *const Scene) AtlasSigs {
        var mh = std.hash.Wyhash.init(0x6d61736b);
        const mid = s.atlases.mask_identity orelse s.atlases.mask;
        mh.update(std.mem.asBytes(&mid));
        if (s.atlases.mask_identity == null) mh.update(std.mem.asBytes(&s.atlases.mask_size));
        mh.update(std.mem.asBytes(&s.atlases.version));

        var ch = std.hash.Wyhash.init(0x636f6c72);
        const cid = s.atlases.color_identity orelse s.atlases.color;
        ch.update(std.mem.asBytes(&cid));
        if (s.atlases.color_identity == null) ch.update(std.mem.asBytes(&s.atlases.color_size));
        ch.update(std.mem.asBytes(&s.atlases.version));
        return .{ .mask = mh.final(), .color = ch.final() };
    }
    fn key(s: *Scene, r: *R, it: *const Item) u64 {
        return s.keyWithSigs(r, it, s.computeAtlasSigs());
    }
    fn keyWithSigs(s: *Scene, r: *R, it: *const Item, sigs: AtlasSigs) u64 {
        const clip_key: u64 = if (it.clip != none) s.clips.items[it.clip].key else 0x9e3779b97f4a7c15;
        if (it.effect == 0 and it.flags == 0 and it.image == 0 and it.stops_len == 0) {
            if (it.classes == 16 and it.i.params[0] == 2 and it.i.transform0[3] == 0) {
                const FastGlyph = extern struct {
                    rect: [4]f32,
                    color: [4]f32,
                    uv: [4]f32,
                    opacity: f32,
                    gamma_flag: f32,
                    clip_key: u64,
                    atlas_sig: u64,
                };
                const fg = FastGlyph{
                    .rect = it.i.rect,
                    .color = it.i.color,
                    .uv = it.i.uv,
                    .opacity = it.i.params[3],
                    .gamma_flag = it.i.inner[0],
                    .clip_key = clip_key,
                    .atlas_sig = sigs.mask,
                };
                return std.hash.Wyhash.hash(0x16a1b2c3d4e5f601, std.mem.asBytes(&fg));
            }
            if (it.classes == 17 and it.i.params[0] == 2 and it.i.transform0[3] != 0 and
                it.i.transform0[0] == 1 and it.i.transform0[1] == 0 and
                it.i.transform1[0] == 0 and it.i.transform1[1] == 1 and
                it.i.transform2[0] == 0 and it.i.transform2[1] == 0 and it.i.transform2[2] == 0)
            {
                const FastTransGlyph = extern struct {
                    rect: [4]f32,
                    color: [4]f32,
                    uv: [4]f32,
                    opacity: f32,
                    gamma_flag: f32,
                    tx: f32,
                    ty: f32,
                    clip_key: u64,
                    atlas_sig: u64,
                };
                const fg = FastTransGlyph{
                    .rect = it.i.rect,
                    .color = it.i.color,
                    .uv = it.i.uv,
                    .opacity = it.i.params[3],
                    .gamma_flag = it.i.inner[0],
                    .tx = it.i.transform0[2],
                    .ty = it.i.transform1[2],
                    .clip_key = clip_key,
                    .atlas_sig = sigs.mask,
                };
                return std.hash.Wyhash.hash(0x17a1b2c3d4e5f602, std.mem.asBytes(&fg));
            }
            if (it.classes == 2 and it.i.params[0] == 0 and it.i.params[1] == 0 and it.i.params[2] == 0 and it.i.transform0[3] == 0) {
                const FastBox = extern struct {
                    rect: [4]f32,
                    radii: [4]f32,
                    color: [4]f32,
                    opacity: f32,
                    _pad: u32 = 0,
                    clip_key: u64,
                };
                const fb = FastBox{
                    .rect = it.i.rect,
                    .radii = it.i.radii,
                    .color = it.i.color,
                    .opacity = it.i.params[3],
                    .clip_key = clip_key,
                };
                return std.hash.Wyhash.hash(0x02a1b2c3d4e5f603, std.mem.asBytes(&fb));
            }
        }
        var h = std.hash.Wyhash.init(0);
        h.update(std.mem.asBytes(&it.i));
        const meta = extern struct {
            classes: u32,
            flags: u32,
            blur: f32,
            _pad: u32 = 0,
            image: u64,
            effect: u64,
            textures: [2]u64,
            revision: u64,
        }{
            .classes = it.classes,
            .flags = it.flags,
            .blur = it.blur,
            .image = it.image,
            .effect = it.effect,
            .textures = it.textures,
            .revision = it.revision,
        };
        h.update(std.mem.asBytes(&meta));
        if (it.image != 0 or it.textures[0] != 0 or it.textures[1] != 0) {
            for ([_]u64{ it.image, it.textures[0], it.textures[1] }) |handle| {
                if (handle != 0) {
                    const rev: u64 = if (r.resources.textures.getPtr(handle)) |entry| entry.revision else std.math.maxInt(u64);
                    h.update(std.mem.asBytes(&rev));
                }
            }
        }
        if (it.clip != none) h.update(std.mem.asBytes(&s.clips.items[it.clip].key));
        if (it.i.params[0] == 2 or it.i.params[0] == 3) {
            const sig = if (it.i.params[0] == 2) sigs.mask else sigs.color;
            h.update(std.mem.asBytes(&sig));
        }
        if (it.stops_len > 0) h.update(std.mem.sliceAsBytes(s.stops.items[it.stops_start..][0..it.stops_len]));
        if (it.effect == 3) h.update(std.mem.asBytes(&s.waves.items[it.wave]));
        return h.final();
    }
    // Render a moving sidebar and a scrolling or fading list in one pass.
    // Reorder only disjoint columns, retaining paint order within each one.
    // Split crossing shadows at a device-pixel boundary. Backdrop effects
    // can read across that boundary and must use the original order.
    fn partitionColumns(s: *Scene, a: A, r: *R, stamps: []const Stamp) !?[]const Stamp {
        const col = s.moving_column orelse return null;
        const end = s.scroll_base orelse return null;
        if (col.first >= end or col.right <= 0 or col.right >= s.width) return null;
        const old = s.items.items;
        if (end >= old.len or old[old.len - 1].overlay_start != null) return null;
        const middle = old[col.first..end];
        for (middle) |it| if (it.effect != 0 or it.overlay_start != null) return null;
        // Use frame scratch only. No new render target or retained texture.
        var out: std.ArrayList(Item) = .empty;
        try out.ensureTotalCapacity(a, old.len + middle.len);
        try out.appendSlice(a, old[0..col.first]);
        // Emit the retained prefix in draw order. Damage and glass inputs
        // keep their original paint order even as the sidebar starts moving.
        const prefix = try a.alloc(Stamp, end);
        @memcpy(prefix[0..col.first], stamps[0..col.first]);
        var clips: std.ArrayList(Clip) = .empty;
        try clips.appendSlice(a, s.clips.items);
        s.clips = clips;
        s.a = a;
        for ([_]bool{ false, true }) |left| {
            for (middle, stamps[col.first..end]) |source, stamp| {
                const area = source.area.intersect(s.clipBounds(source.clip));
                if (if (left) area.left >= col.right else area.right <= col.right) continue;
                var it = source;
                if (area.left < col.right and area.right > col.right) {
                    s.active_clip = it.clip;
                    const x = number(col.right);
                    try s.pushClip(.{ if (left) 0 else x, 0, if (left) x else number(s.width) - x, number(s.height) }, 0);
                    it.clip = s.active_clip;
                }
                if (!left) {
                    prefix[out.items.len] = if (it.clip == source.clip) stamp else .{
                        .area = area.intersect(s.clipBounds(it.clip)),
                        .key = s.key(r, &it),
                    };
                }
                out.appendAssumeCapacity(it);
            }
            if (!left) s.scroll_base = out.items.len;
        }
        try out.appendSlice(a, old[end..]);
        s.items = out;
        return prefix[0..s.scroll_base.?];
    }
    pub fn render(s: *Scene, r: *R, c: *Cache, present: bool) !Mode {
        var arena = c.scratch.promote(c.allocator);
        _ = arena.reset(.{ .retain_with_limit = 512 * 1024 });
        defer c.scratch = arena.state;
        const a = arena.allocator();
        var frame = s.*;
        return frame.renderCached(a, r, c, present);
    }

    fn renderCached(s: *Scene, a: A, r: *R, c: *Cache, present: bool) !Mode {
        const base = hash(hash(hash(0, s.clear), s.width), s.height);
        var full = base;
        var regions: ?u64 = null;
        var prefix_content: ?u64 = null;
        var overlay_start: ?usize = null;
        var layer_underlay = base;
        var overlay_underlay: ?u64 = null;
        var split: usize = 0;
        var scroll_content: ?u64 = null;
        var scroll_inputs: usize = 0;
        var scroll_effects: usize = 0;
        var effects: usize = 0;
        var cur_effects: [max_cached_effects]EffectRecord = undefined;
        var cur_effect_count: usize = 0;
        var sample_inputs: std.ArrayList(Box) = .empty;
        var samples_match = true;
        var lens_input: ?LensInput = null;
        s.sample_change = null;
        const sigs = s.computeAtlasSigs();
        const BlitPrep = struct {
            first: usize,
            end: usize,
            view: Box,
            uniform: bool,
            layer_clear: Vec4,
            layer_key: u64,
            scroll_y_px: i32,
            clip_key: u64,
        };
        const collapse_blit: ?BlitPrep = blk: {
            const sb = s.scroll_blit orelse break :blk null;
            const sbase = s.scroll_base orelse break :blk null;
            if (s.moving_column != null) break :blk null;
            if (sb.first < sbase or sb.end <= sb.first or sb.end > s.items.items.len) break :blk null;
            if (s.items.items[s.items.items.len - 1].overlay_start != null) break :blk null;
            const sb_clip = if (sb.clip != none and sb.clip < s.clips.items.len) sb.clip else none;
            const view = sb.rect.intersect(s.clipBounds(sb_clip)).intersect(Box.full(s.width, s.height));
            if (view.empty()) break :blk null;
            const opaque_clip = sb_clip == none or s.opaqueClips(sb_clip, view);
            var uniform_color = s.clear;
            var uniform = opaque_clip and s.clear[3] >= 0.9999;
            if (opaque_clip) {
                for (s.items.items[0..sb.first]) |source| {
                    const area = source.area.intersect(s.clipBounds(source.clip));
                    if (area.intersect(view).empty()) continue;
                    const inside = bounds(source.i.rect, -(@abs(source.i.radii[0]) + 1));
                    const covers = source.classes == 2 and source.effect == 0 and source.flags == 0 and
                        source.i.params[0] == 0 and source.i.color[3] >= 0.9999 and source.i.params[3] >= 0.9999 and
                        source.i.transform0[3] == 0 and (source.clip == none or std.meta.eql(s.clipBounds(source.clip).intersect(view), view)) and
                        std.meta.eql(inside.intersect(view), view);
                    if (covers) {
                        uniform = true;
                        uniform_color = source.i.color;
                    } else {
                        uniform = false;
                    }
                }
            }
            for (s.items.items[sb.first..sb.end]) |it| {
                if (it.effect != 0 or it.overlay_start != null or (!uniform and (it.flags & 6) != 0)) break :blk null;
            }
            const layer_clear: Vec4 = if (uniform) uniform_color else .{ 0, 0, 0, 0 };
            const layer_key = hash(hash(sb.content_key, uniform), layer_clear);
            const clip_key: u64 = if (sb_clip == none) 0 else s.clips.items[sb_clip].key;
            break :blk .{
                .first = sb.first,
                .end = sb.end,
                .view = view,
                .uniform = uniform,
                .layer_clear = layer_clear,
                .layer_key = layer_key,
                .scroll_y_px = sb.scroll_y_px,
                .clip_key = clip_key,
            };
        };
        const stamp_cap = if (collapse_blit) |cb| s.items.items.len - (cb.end - cb.first) + 1 else s.items.items.len;
        const stamps_buf = try a.alloc(Stamp, stamp_cap);
        const stamp_items = try a.alloc(usize, stamp_cap);
        var stamp_len: usize = 0;
        var j: usize = 0;
        while (j < s.items.items.len) : (j += 1) {
            if (s.scroll_base == j) {
                scroll_content = full;
                scroll_inputs = sample_inputs.items.len;
                scroll_effects = effects;
            }
            if (collapse_blit) |cb| {
                if (j == cb.first) {
                    const scroll_stamp_key = hash(hash(hash(cb.layer_key, cb.scroll_y_px), cb.view), cb.clip_key);
                    full = hash(full, scroll_stamp_key);
                    stamps_buf[stamp_len] = .{ .key = scroll_stamp_key, .area = cb.view };
                    stamp_items[stamp_len] = none;
                    stamp_len += 1;
                    j = cb.end - 1;
                    continue;
                }
            }
            const it = &s.items.items[j];
            if (it.overlay_start != overlay_start) {
                layer_underlay = full;
                overlay_start = it.overlay_start;
            }
            const clip = s.clipBounds(it.clip);
            const output = it.area.intersect(clip);
            if (output.empty()) {
                stamps_buf[stamp_len] = .{ .key = 0, .area = output };
                stamp_items[stamp_len] = j;
                stamp_len += 1;
                continue;
            }
            var k = s.keyWithSigs(r, it, sigs);
            if (it.effect == 1 or it.effect == 2) {
                const raw_key = k;
                const source_rect = sampleRect(it);
                const bk = backdrop(source_rect, clip, it.blur);
                const sample = Box{ .left = bk.down.origin[0], .top = bk.down.origin[1], .right = bk.down.limit[0] + 1, .bottom = bk.down.limit[1] + 1 };
                const anchored = it.effect == 1 and it.i.uv[2] > 0;
                var deps = if (anchored) hash(hash(hash(base, source_rect), clip), it.blur) else hash(base, k);
                var uniform_color = s.clear;
                var uniform = s.clear[3] == 1;
                for (stamps_buf[0..stamp_len], stamp_items[0..stamp_len]) |prior, src_idx| {
                    if (prior.area.intersect(sample).empty()) continue;
                    deps = hash(deps, prior.key);
                    if (src_idx == none) {
                        uniform = false;
                        continue;
                    }
                    const source = s.items.items[src_idx];
                    // A flat opaque box covering the entire footprint hides
                    // all preceding variation, including rounded/AA edges.
                    const inside = bounds(source.i.rect, -(@abs(source.i.radii[0]) + 1));
                    uniform = source.classes == 2 and source.effect == 0 and source.flags == 0 and
                        source.i.params[0] == 0 and source.i.color[3] == 1 and source.i.params[3] == 1 and
                        source.i.transform0[3] == 0 and source.clip == none and std.meta.eql(inside.intersect(sample), sample);
                    if (uniform) uniform_color = source.i.color;
                }
                if (!anchored and !uniform and bk.has_blur != 0) lens_input = .{ .index = j, .stamp_index = stamp_len, .key = k };
                it.uniform_blur = uniform and it.effect == 2;
                it.sample_color = if (uniform) uniform_color else null;
                it.sample_change = null;
                it.region_slot = effects;
                it.sample_key = deps;
                var sample_input_idx: ?usize = null;
                if (!it.uniform_blur and (effects >= r.samples.items.len or r.samples.items[effects].key != deps)) {
                    samples_match = false;
                    // A partial frame contains last frame's foreground. Replay
                    // the padded footprint before reading a new nonuniform sample.
                    if (!uniform) {
                        sample_input_idx = sample_inputs.items.len;
                        try sample_inputs.append(a, sample);
                    }
                }
                if (cur_effect_count < max_cached_effects) {
                    cur_effects[cur_effect_count] = .{
                        .slot = effects,
                        .index = j,
                        .stamp_index = stamp_len,
                        .sample_key = deps,
                        .pose_key = raw_key,
                        .bk_sig = vk.backdropSig(&bk),
                        .area = output,
                        .bk = bk,
                        .sample = sample,
                        .sample_input_idx = sample_input_idx,
                    };
                    cur_effect_count += 1;
                }
                effects += 1;
                // Separate the cached sample identity from the visible pose.
                k = if (anchored) hash(deps, k) else deps;
                regions = hash(regions orelse base, deps);
                // Keep every animated menu element above the retained base.
                split = if (anchored and overlay_start == j) j else j + 1;
                if (split == j) prefix_content = full;
                overlay_underlay = if (overlay_start != null) layer_underlay else null;
            }
            full = hash(full, k);
            stamps_buf[stamp_len] = .{ .key = k, .area = output, .hollow = hollowCenter(it) };
            stamp_items[stamp_len] = j;
            stamp_len += 1;
            if (split == j + 1) prefix_content = full;
        }
        const stamps = stamps_buf[0..stamp_len];
        try r.reserveSamples(effects);
        for (0..effects) |ei| r.touchSample(ei);
        const retained = c.last_renderer == r and c.last_submission == r.submission_id and !(present and r.present_whole);
        if (retained and c.full == full and r.valid_surface and r.cb == null and (present or r.pending_count == 0)) return .unchanged;
        const retained_base = retained and c.base == base and r.valid_surface;
        // Reuse the existing backdrop image. The same change tracking that
        // repairs overlays also handles a moving sidebar, wallpaper or resize.
        const scrolling = scroll_content != null and overlay_underlay == null;
        const orig_scroll_base = s.scroll_base;
        const orig_items_len = s.items.items.len;
        const columns = if (scrolling and s.moving_column != null) try s.partitionColumns(a, r, stamps) else null;
        const item_shift = s.items.items.len - orig_items_len;
        if (scrolling) {
            if (columns) |prefix| {
                var signature = base;
                for (prefix) |st| {
                    if (!st.area.empty()) signature = hash(signature, st.key);
                }
                scroll_content = signature;
            }
            split = s.scroll_base.?;
            prefix_content = scroll_content;
            if (regions == null) regions = base;
        }
        const new_overlay = overlay_underlay != null and (c.overlay_underlay == null or effects > c.glass_count);
        const capture = regions != null and (!retained_base or c.prefix == null or new_overlay or !r.hasBackdropImage());
        const frozen = regions != null and !capture and c.prefix_content == prefix_content and (r.valid_backdrop or samples_match or scrolling);
        const repair = frozen and !r.valid_backdrop;
        // Allow stationary prefix blurs (e.g. wallpaper + island glass) and
        // partitioned moving sidebar columns without disabling partial-sample
        // blur clipping or direct presentation under the composer lens.
        const dynamic_effects = effects -| scroll_effects;
        const timeline_lens = scrolling and dynamic_effects == 1 and lens_input != null and lens_input.?.index >= orig_scroll_base.?;
        const same_lens = timeline_lens and frozen and !repair and c.lens_input != null and
            c.lens_input.?.stamp_index < c.previous.items.len and c.lens_input.?.key == lens_input.?.key;
        // Keep the snapshot current during an overlay transition or when the
        // chrome changes during a scroll. Only repair the changed rectangles.
        const update_prefix = !capture and !frozen and (scrolling or (overlay_underlay != null and c.overlay_underlay == overlay_underlay));
        const mode: Mode = if (regions != null)
            (if (!capture and (samples_match or (frozen and !scrolling))) Mode.hit else .miss)
        else if (retained_base and c.prefix == null) .partial else .whole;
        const prefix_stamps = columns orelse stamps[0..split];
        // A menu can be presented directly even if the saved background
        // outside it is stale. takeStaleAreas repairs the complete damage
        // (including pending_surface) before the overlay is drawn.
        const direct_overlay = overlay_underlay != null and samples_match;
        const direct_scroll = scrolling and !repair and
            (samples_match or (timeline_lens and sample_inputs.items.len == 1 and scroll_inputs == 0));
        const direct_suffix = samples_match and !repair;
        const direct_partial = !capture and !frozen and !update_prefix and mode != .whole and sample_inputs.items.len == 0;
        var direct = present and r.direct_window and ((frozen and (direct_overlay or direct_scroll or direct_suffix)) or direct_partial);
        var damage: std.ArrayList(Box) = .empty;
        if (!capture and mode != .whole) {
            if (same_lens) {
                // Align the two paint streams at the stationary composer. A
                // changing number of glyphs must not invalidate its shadow.
                const old = c.lens_input.?.stamp_index;
                const current = lens_input.?.stamp_index;
                const lens_item_idx = lens_input.?.index + item_shift;
                const lens_slot = s.items.items[lens_item_idx].region_slot.?;
                try changedAreas(a, &damage, c.previous.items[0..old], stamps[0..current]);
                var lens_damage: ?Box = null;
                if (sample_inputs.items.len == 1 and scroll_inputs == 0 and r.samples.items[lens_slot].key == c.previous.items[old].key) {
                    const input = &sample_inputs.items[0];
                    var lens_change: ?Box = null;
                    for (damage.items) |region| {
                        const hit = input.intersect(region);
                        if (!hit.empty()) lens_change = if (lens_change) |change| combine(change, hit) else hit;
                    }
                    if (lens_change) |change| {
                        const glass = &s.items.items[lens_item_idx];
                        const bk = backdrop(glass.i.rect, s.clipBounds(glass.clip), glass.blur);
                        const changed = vk.SampleRegion.compute(&bk, change);
                        input.* = changed.input;
                        glass.sample_change = change;
                        s.sample_change = change;
                        // The lens itself didn't move. Its output can change
                        // only inside the blur footprint plus refraction and
                        // a bilinear texel at each edge.
                        const d = bk.down.down;
                        const pad = d + @as(i32, @intFromFloat(@ceil(@abs(glass.i.inner[1]))));
                        lens_damage = stamps[current].area.intersect(.{
                            .left = bk.down.origin[0] + changed.output.left * d - pad,
                            .top = bk.down.origin[1] + changed.output.top * d - pad,
                            .right = bk.down.origin[0] + changed.output.right * d + pad,
                            .bottom = bk.down.origin[1] + changed.output.bottom * d + pad,
                        });
                    }
                }
                if (lens_damage) |area| {
                    try addArea(a, &damage, area);
                    try changedAreas(a, &damage, c.previous.items[old + 1 ..], stamps[current + 1 ..]);
                } else try changedAreas(a, &damage, c.previous.items[old..], stamps[current..]);
            } else {
                // Generalize partial backdrop blur to all stationary glass/blur
                // layers (including popovers over live header indicators and
                // multiple glass surfaces) by aligning the previous and current
                // item streams at each qualifying retained-sample slot.
                var prev_cursor: usize = 0;
                var cur_cursor: usize = 0;
                for (cur_effects[0..cur_effect_count]) |e| {
                    const si = e.sample_input_idx orelse continue;
                    if (e.bk.has_blur == 0) continue;
                    if (c.stale_prefix.items.len > 0 and e.index < split) continue;
                    if (e.slot >= r.samples.items.len) continue;
                    const slot_state = &r.samples.items[e.slot];
                    if (slot_state.key == null or slot_state.is_uniform or slot_state.backdrop_sig != e.bk_sig) continue;
                    const pe = findPrevEffect(c.prev_effects[0..c.prev_effect_count], e.slot) orelse continue;
                    if (pe.index < prev_cursor or pe.index >= c.previous.items.len) continue;
                    if (pe.bk_sig != e.bk_sig or slot_state.key.? != pe.sample_key) continue;

                    try changedAreas(a, &damage, c.previous.items[prev_cursor..pe.index], stamps[cur_cursor..e.stamp_index]);
                    var eff_change: ?Box = null;
                    for (damage.items) |region| {
                        const hit = e.sample.intersect(region);
                        if (!hit.empty()) eff_change = if (eff_change) |acc| combine(acc, hit) else hit;
                    }
                    if (eff_change) |change| {
                        const glass_idx = if (columns != null and e.index >= orig_scroll_base.?) e.index + item_shift else e.index;
                        const glass = &s.items.items[glass_idx];
                        const changed = vk.SampleRegion.compute(&e.bk, change);
                        sample_inputs.items[si] = changed.input;
                        glass.sample_change = change;
                        s.sample_change = change;
                        const stationary = pe.pose_key == e.pose_key and std.meta.eql(pe.area, e.area);
                        if (stationary) {
                            const d = e.bk.down.down;
                            const pad = d + @as(i32, @intFromFloat(@ceil(@abs(glass.i.inner[1]))));
                            const lens_damage = e.area.intersect(.{
                                .left = e.bk.down.origin[0] + changed.output.left * d - pad,
                                .top = e.bk.down.origin[1] + changed.output.top * d - pad,
                                .right = e.bk.down.origin[0] + changed.output.right * d + pad,
                                .bottom = e.bk.down.origin[1] + changed.output.bottom * d + pad,
                            });
                            if (!lens_damage.empty()) try addArea(a, &damage, lens_damage);
                            prev_cursor = pe.index + 1;
                            cur_cursor = e.stamp_index + 1;
                        } else {
                            prev_cursor = pe.index;
                            cur_cursor = e.stamp_index;
                        }
                    } else {
                        prev_cursor = pe.index;
                        cur_cursor = e.stamp_index;
                    }
                }
                try changedAreas(a, &damage, c.previous.items[prev_cursor..], stamps[cur_cursor..]);
            }
            // Direct frames leave the offscreen surface behind. Replay its
            // exact outstanding rectangles before a fallback or readback.
            if (direct) {
                var pixels: i64 = 0;
                for (damage.items) |area| pixels += areaSize(area);
                if (r.pending_count == 0 and columns != null) {
                    // Cover the preceding subpixel positions of moving edges
                    // across a triple-buffered swapchain, once per transition.
                    for (damage.items) |*area| {
                        area.left -|= 3;
                        area.top -|= 3;
                        area.right +|= 3;
                        area.bottom +|= 3;
                    }
                } else {
                    var pending: i64 = 0;
                    for (r.pending_surface[0..r.pending_count]) |area| pending += areaSize(area);
                    if (pending > 2 * pixels) direct = false;
                }
            }
            for (r.pending_surface[0..r.pending_count]) |area| try addArea(a, &damage, area);
            for (sample_inputs.items) |area| try addArea(a, &damage, area);
            if (damage.items.len > 1) {
                compactDamage(&damage, max_damage_rects);
                if (scrolling) std.mem.sort(Box, damage.items, {}, struct {
                    fn larger(_: void, lhs: Box, rhs: Box) bool {
                        return lhs.pixels() > rhs.pixels();
                    }
                }.larger);
            }
        }
        try c.previous.ensureTotalCapacity(c.allocator, stamps.len);
        const changed_capture = capture or update_prefix or (repair and c.captured_content != prefix_content);
        if (changed_capture) try c.captured_prefix.ensureTotalCapacity(c.allocator, split);
        if (r.cb == null) try r.begin();
        errdefer if (r.cb != null) r.abandon();
        if (capture) {
            const pre = try s.compile(r, a, s.items.items[0..split], true, null);
            const post = try s.compile(r, a, s.items.items[split..], true, null);
            try r.submitFrame(2, &pre, &post, &.{}, present);
            c.stale_prefix.clearRetainingCapacity();
        } else if (frozen or update_prefix) {
            if (update_prefix or repair) {
                if (changed_capture) try changedAreas(c.allocator, &c.stale_prefix, c.captured_prefix.items, prefix_stamps);
                const needed = if (update_prefix) blk: {
                    // A sample behind the list belongs to the saved image.
                    // The composer's padded input is replayed only on the surface.
                    const inputs = if (scrolling) sample_inputs.items[0..scroll_inputs] else sample_inputs.items;
                    for (inputs) |area| try addArea(c.allocator, &c.stale_prefix, area);
                    break :blk c.stale_prefix.items;
                } else try takeStaleAreas(a, c, damage.items);
                if (needed.len > 0) {
                    const prefix = try s.compile(r, a, s.items.items[0..split], true, needed);
                    try r.repairBackdrop(&prefix, needed);
                }
                if (update_prefix) c.stale_prefix.clearRetainingCapacity();
            }
            const post_items = (try s.prepareScrollBlit(a, r, c, split, item_shift)) orelse s.items.items[split..];
            const post = try s.compile(r, a, post_items, true, damage.items);
            try r.submitFrozen(@backingInt(mode), &post, damage.items, c.stale_prefix.items.len == 0, present, direct);
        } else {
            c.scroll_blit_valid = false;
            const list = try s.compile(r, a, s.items.items, true, if (mode == .whole) null else damage.items);
            if (mode == .whole) try r.submitFrame(0, &list, null, &.{}, present) else try r.submitPartialDirect(@backingInt(mode), &list, damage.items, present, direct);
        }
        if (changed_capture) {
            c.captured_content = prefix_content;
            c.captured_prefix.clearRetainingCapacity();
            c.captured_prefix.appendSliceAssumeCapacity(prefix_stamps);
        }
        c.last_renderer = r;
        c.last_submission = r.submission_id;
        c.full = full;
        c.prefix = regions;
        c.prefix_content = prefix_content;
        c.overlay_underlay = overlay_underlay;
        c.glass_count = effects;
        c.lens_input = if (timeline_lens) lens_input else null;
        c.prev_effect_count = cur_effect_count;
        for (cur_effects[0..cur_effect_count], 0..) |e, ei| {
            c.prev_effects[ei] = .{
                .slot = e.slot,
                .index = e.stamp_index,
                .sample_key = e.sample_key,
                .pose_key = e.pose_key,
                .bk_sig = e.bk_sig,
                .area = e.area,
            };
        }
        c.base = base;
        c.previous.clearRetainingCapacity();
        c.previous.appendSliceAssumeCapacity(stamps);
        c.submissions += 1;
        return mode;
    }
    fn isAncestorClip(clips: []const Clip, root: usize, target: usize) bool {
        var cur = root;
        while (cur != none and cur < clips.len) {
            if (cur == target) return true;
            cur = clips[cur].parent;
        }
        return false;
    }

    fn stripScrollAncestorClips(local: *Scene, parent_clips: []const Clip, sb_clip: usize) void {
        if (sb_clip == none) return;
        for (local.items.items) |*it| {
            if (it.clip != none and isAncestorClip(parent_clips, sb_clip, it.clip)) it.clip = none;
        }
        const full = Box.full(local.width, local.height);
        for (local.clips.items) |*clip| {
            if (clip.parent != none and isAncestorClip(parent_clips, sb_clip, clip.parent)) clip.parent = none;
            clip.key = hash(hash(if (clip.parent == none) 0 else local.clips.items[clip.parent].key, clip.rect), clip.radius);
            const parent_bounds = if (clip.parent == none) full else local.clips.items[clip.parent].bounds;
            clip.bounds = parent_bounds.intersect(bounds(clip.rect, 0));
        }
    }

    /// Maintain a single-texture ring-buffered offscreen scroll layer (`scroll_handles[0]`)
    /// and replace the scrollable item range with 1 or 2 batched textured quads. On incremental
    /// scroll, zero texture copy (`vkCmdCopyImage` / `scroll_copy`) is needed: only the newly
    /// exposed `|dy|` strip is rasterized into the wrapped band of the ring texture.
    fn prepareScrollBlit(s: *const Scene, a: A, r: *R, c: *Cache, split: usize, item_shift: usize) !?[]const Item {
        const sb = s.scroll_blit orelse {
            c.scroll_blit_valid = false;
            return null;
        };
        const blit_first = sb.first + item_shift;
        const blit_end = sb.end + item_shift;
        if (blit_first < split or blit_end <= blit_first or blit_end > s.items.items.len) {
            c.scroll_blit_valid = false;
            return null;
        }
        const sb_clip = if (sb.clip != none and sb.clip < s.clips.items.len) sb.clip else none;
        const view = sb.rect.intersect(s.clipBounds(sb_clip)).intersect(Box.full(s.width, s.height));
        if (view.empty()) {
            c.scroll_blit_valid = false;
            return null;
        }
        const opaque_clip = sb_clip == none or s.opaqueClips(sb_clip, view);
        // Check if the background behind `view` is a single uniform opaque color.
        // When uniform and not intersected by a rounded ancestor clip, clear scroll_buf to
        // that color and blit with BlendMode.none (zero destination readback). When non-uniform
        // (theme gradients, glass glows, wallpaper, or rounded outer island corners), render into
        // a premultiplied transparent scroll_buf ({0,0,0,0}) and composite with BlendMode.over so
        // anti-aliased rounded corners never double-blend with the underlying opaque fill.
        var uniform_color = s.clear;
        var uniform = opaque_clip and s.clear[3] >= 0.9999;
        if (opaque_clip) {
            for (s.items.items[0..blit_first]) |source| {
                const area = source.area.intersect(s.clipBounds(source.clip));
                if (area.intersect(view).empty()) continue;
                const inside = bounds(source.i.rect, -(@abs(source.i.radii[0]) + 1));
                const covers = source.classes == 2 and source.effect == 0 and source.flags == 0 and
                    source.i.params[0] == 0 and source.i.color[3] >= 0.9999 and source.i.params[3] >= 0.9999 and
                    source.i.transform0[3] == 0 and (source.clip == none or std.meta.eql(s.clipBounds(source.clip).intersect(view), view)) and
                    std.meta.eql(inside.intersect(view), view);
                if (covers) {
                    uniform = true;
                    uniform_color = source.i.color;
                } else {
                    uniform = false;
                }
            }
        }
        for (s.items.items[blit_first..blit_end]) |it| {
            if (it.effect != 0 or it.overlay_start != null or (!uniform and (it.flags & 6) != 0)) {
                c.scroll_blit_valid = false;
                return null;
            }
        }
        const layer_clear: Vec4 = if (uniform) uniform_color else .{ 0, 0, 0, 0 };
        const layer_key = hash(hash(sb.content_key, uniform), layer_clear);
        const bw: u32 = @intCast(view.right - view.left);
        const bh: u32 = @intCast(view.bottom - view.top);
        const same_cache = c.scroll_blit_valid and c.last_renderer == r and r.hasScrollLayer() and c.scroll_blit_key == layer_key and std.meta.eql(c.scroll_blit_rect, view);
        const dy_px: i32 = if (same_cache) c.scroll_blit_y - sb.scroll_y_px else 0;
        const full_seed = !same_cache or @abs(dy_px) >= bh;

        var ring_y: u32 = 0;
        var ref: R.ScrollLayerRef = undefined;
        if (full_seed) {
            ring_y = 0;
            var local = Scene.init(a, bw, bh, layer_clear);
            local.atlases = s.atlases;
            local.stops = s.stops;
            try local.clips.appendSlice(a, s.clips.items);
            try local.items.ensureTotalCapacity(a, blit_end - blit_first);
            for (s.items.items[blit_first..blit_end]) |it| {
                if (!it.area.intersect(view).empty()) local.items.appendAssumeCapacity(it);
            }
            stripScrollAncestorClips(&local, s.clips.items, sb_clip);
            local.translateInt(-view.left, -view.top);
            const full_list = try local.compile(r, a, local.items.items, false, null);
            ref = try r.updateScrollLayerRing(bw, bh, &full_list, &.{}, true);
        } else if (dy_px != 0) {
            const bh_i64: i64 = @intCast(bh);
            ring_y = @intCast(@mod(@as(i64, c.scroll_blit_ring_y) - @as(i64, dy_px), bh_i64));
            const shift: u32 = @intCast(@abs(dy_px));
            const strip_top: u32 = if (dy_px > 0) 0 else bh - shift;
            const tex_top: u32 = (ring_y + strip_top) % bh;
            const h1: u32 = @min(shift, bh - tex_top);
            const h2: u32 = shift - h1;

            const renderStrip = struct {
                fn run(
                    parent: *const Scene,
                    arena: A,
                    ren: *R,
                    src_items: []const Item,
                    v: Box,
                    w: u32,
                    h: u32,
                    clear_col: Vec4,
                    anc_clip: usize,
                    vp_y: u32,
                    dst_y: u32,
                    sh: u32,
                ) !R.ScrollLayerRef {
                    const screen_strip = Box{
                        .left = v.left,
                        .top = v.top + @as(i32, @intCast(vp_y)),
                        .right = v.right,
                        .bottom = v.top + @as(i32, @intCast(vp_y + sh)),
                    };
                    var local = Scene.init(arena, w, h, clear_col);
                    local.atlases = parent.atlases;
                    local.stops = parent.stops;
                    try local.clips.appendSlice(arena, parent.clips.items);
                    for (src_items) |it| {
                        if (!it.area.intersect(screen_strip).empty()) try local.items.append(arena, it);
                    }
                    stripScrollAncestorClips(&local, parent.clips.items, anc_clip);
                    local.translateInt(-v.left, @as(i32, @intCast(dst_y)) - (v.top + @as(i32, @intCast(vp_y))));
                    const tex_box = Box{ .left = 0, .top = @intCast(dst_y), .right = @intCast(w), .bottom = @intCast(dst_y + sh) };
                    const strip_areas = [_]Box{tex_box};
                    const strip_list = try local.compile(ren, arena, local.items.items, false, &strip_areas);
                    return ren.updateScrollLayerRing(w, h, &strip_list, &strip_areas, false);
                }
            }.run;

            ref = try renderStrip(s, a, r, s.items.items[blit_first..blit_end], view, bw, bh, layer_clear, sb_clip, strip_top, tex_top, h1);
            if (h2 > 0) {
                ref = try renderStrip(s, a, r, s.items.items[blit_first..blit_end], view, bw, bh, layer_clear, sb_clip, strip_top + h1, 0, h2);
            }
        } else {
            ring_y = c.scroll_blit_ring_y;
            ref = try r.updateScrollLayerRing(bw, bh, null, &.{}, false);
        }
        c.scroll_blit_valid = true;
        c.scroll_blit_key = layer_key;
        c.scroll_blit_rect = view;
        c.scroll_blit_y = sb.scroll_y_px;
        c.scroll_blit_ring_y = ring_y;

        const quad_count: usize = if (ring_y == 0) 1 else 2;
        const before_len = blit_first - split;
        const after_len = s.items.items.len - blit_end;
        const out = try a.alloc(Item, before_len + quad_count + after_len);
        @memcpy(out[0..before_len], s.items.items[split..blit_first]);

        const top_h = bh - ring_y;
        const split_v = number(ring_y) / number(bh);
        var q1 = Item{
            .i = std.mem.zeroes(vk.Instance),
            .classes = 64,
            // Opaque uniform layer skips destination blend readback (BlendMode.none);
            // transparent layer composites premultiplied rows over the stationary backdrop.
            .flags = if (uniform) 4 else 0,
            .clip = sb_clip,
            .image = ref.handle,
            .revision = ref.revision,
            .area = .{ .left = view.left, .top = view.top, .right = view.right, .bottom = view.top + @as(i32, @intCast(top_h)) },
        };
        q1.i.rect = .{ number(view.left), number(view.top), number(bw), number(top_h) };
        q1.i.color = @splat(1);
        q1.i.params = .{ 4, 0, 0, 1 };
        q1.i.uv = .{ 0, split_v, 1, 1 };
        q1.i.transform0[0] = 1;
        q1.i.transform1 = .{ 0, 1, 0, 3 };
        out[before_len] = q1;

        if (ring_y > 0) {
            var q2 = q1;
            const y2 = view.top + @as(i32, @intCast(top_h));
            q2.area = .{ .left = view.left, .top = y2, .right = view.right, .bottom = view.bottom };
            q2.i.rect = .{ number(view.left), number(y2), number(bw), number(ring_y) };
            q2.i.uv = .{ 0, 0, 1, split_v };
            out[before_len + 1] = q2;
        }
        @memcpy(out[before_len + quad_count ..], s.items.items[blit_end..]);
        return out;
    }

    /// Record an uncached reference frame into an already open renderer frame.
    pub fn renderWhole(s: *Scene, r: *R, present: bool) !void {
        var arena = std.heap.ArenaAllocator.init(s.a);
        defer arena.deinit();
        try r.submitFrame(0, &try s.compile(r, arena.allocator(), s.items.items, false, null), null, &.{}, present);
    }
    /// Record a retained canvas in the current frame. The high ID bit is reserved for clip masks.
    pub fn captureCanvas(s: *Scene, r: *R, id: u64) !u64 {
        var arena = std.heap.ArenaAllocator.init(s.a);
        defer arena.deinit();
        if (id >> 63 != 0) return error.ReservedCanvasId;
        return r.drawCanvas(id, &try s.compile(r, arena.allocator(), s.items.items, false, null));
    }
    fn clipBounds(s: *const Scene, idx: usize) Box {
        return if (idx == none) Box.full(s.width, s.height) else s.clips.items[idx].bounds;
    }
    // Rectangular clips are enforced by the scissor. Stay clear of the
    // antialiasing fringe and the entire rounded corner of every ancestor.
    fn opaqueClips(s: *const Scene, first: usize, area: Box) bool {
        var idx = first;
        while (idx != none) {
            const clip = s.clips.items[idx];
            idx = clip.parent;
            if (clip.radius == 0) continue;
            if (clip.radius < 0) return false;
            const q = clip.rect;
            const x = @min(number(area.left) - q[0], q[0] + q[2] - number(area.right));
            const y = @min(number(area.top) - q[1], q[1] + q[3] - number(area.bottom));
            if (@min(x, y) < 2 or @max(x, y) < clip.radius + 2) return false;
        }
        return true;
    }
    fn clipped(s: *Scene, r: *R, idx: usize, i: *vk.Instance, b: *vk.VkBatch, cached: bool) anyerror!void {
        if (idx == none) return;
        const clip = &s.clips.items[idx];
        b.scissor = b.scissor.intersect(bounds(clip.rect, 0));
        if (clip.radius == 0) return s.clipped(r, clip.parent, i, b, cached);
        var ancestor = clip.parent;
        while (ancestor != none and s.clips.items[ancestor].radius == 0) {
            b.scissor = b.scissor.intersect(bounds(s.clips.items[ancestor].rect, 0));
            ancestor = s.clips.items[ancestor].parent;
        }
        // When the whole visible clip lies inside the opaque core of every
        // rounded parent, evaluate the one remaining rounded edge analytically
        // in the fragment shader instead of allocating an offscreen mask pass.
        if (ancestor != none and
            i.transform0[0] == 1 and i.transform0[1] == 0 and i.transform1[0] == 0 and i.transform1[1] == 1 and
            s.opaqueClips(ancestor, s.clipBounds(idx)))
        {
            b.scissor = b.scissor.intersect(s.clipBounds(idx));
            ancestor = none;
        }
        if (ancestor == none) {
            if (clip.radius < 0) b.flags |= 1;
            i.transform1[3] = 0;
            i.clip = clip.rect;
            i.clip_radii = @splat(clip.radius);
            return;
        }
        const visible = s.clipBounds(idx);
        b.scissor = b.scissor.intersect(visible);
        if (b.scissor.empty()) return;
        if (cached and !b.bounds.empty() and s.opaqueClips(idx, b.bounds.intersect(b.scissor))) return;

        // Keep small masks in local coordinates, even at the viewport edge.
        // The scissor handles cropping. Full renders retain the reference path.
        const whole = bounds(clip.rect, 0);
        const local = cached and areaSize(whole) <= 512 * 1024 and
            whole.right - whole.left <= s.width and whole.bottom - whole.top <= s.height and
            s.opaqueClips(clip.parent, visible);
        const area = if (local) whole else visible;
        if (clip.mask == 0) clip.mask = try s.roundedMask(r, idx, area, local, cached);
        b.clip_mask = clip.mask;
        i.transform1[3] = 1;
        i.clip = .{ number(area.left), number(area.top), number(area.right - area.left), number(area.bottom - area.top) };
    }
    fn roundedMask(s: *Scene, r: *R, idx: usize, area: Box, local: bool, cached: bool) !u64 {
        const clip = &s.clips.items[idx];
        const primary = (@as(u64, 1) << 63) | idx;
        var id = primary;
        const q = Rect{ clip.rect[0] - number(area.left), clip.rect[1] - number(area.top), clip.rect[2], clip.rect[3] };
        const size = [2]i32{ area.right - area.left, area.bottom - area.top };
        const mask_key = if (local) hash(hash(hash(0, q), clip.radius), size) else hash(clip.key, area);
        // Fractional DPI can alternate between two exact local origins.
        // Bound the second slot to 1 MiB per scrolling clip and never
        // round away a subpixel difference in the mask key.
        const ids = [_]u64{ primary, primary | (@as(u64, 1) << 62) };
        const count: usize = if (local and s.scroll_base != null and areaSize(area) <= 256 * 1024) 2 else 1;
        var oldest: u64 = std.math.maxInt(u64);
        for (ids[0..count]) |slot| {
            const handle = r.resources.canvases.get(slot) orelse {
                id = slot;
                break;
            };
            const texture = r.resources.textures.getPtr(handle).?;
            if (texture.clip_key == mask_key) return handle;
            if (texture.last_frame < oldest) {
                oldest = texture.last_frame;
                id = slot;
            }
        }
        var mask = std.mem.zeroes(vk.Instance);
        mask.rect = q;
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
        if (!local) try s.clipped(r, clip.parent, &mask, &batch, cached);
        var list = std.mem.zeroes(vk.VkDrawList);
        mask.clip[0] -= number(area.left);
        mask.clip[1] -= number(area.top);
        list.width = @intCast(area.right - area.left);
        list.height = @intCast(area.bottom - area.top);
        batch.scissor = Box.full(list.width, list.height);
        list.instances = @ptrCast(&mask);
        list.instance_count = 1;
        list.batches = @ptrCast(&batch);
        list.batch_count = 1;
        const handle = try r.drawMaskCanvas(id, &list);
        r.resources.textures.getPtr(handle).?.clip_key = mask_key;
        return handle;
    }
    fn itemOpaqueCore(s: *const Scene, it: *const Item, clip_box: Box) ?Box {
        if (it.effect != 0 or (it.flags & 3) != 0 or it.i.transform0[3] != 0 or it.i.params[3] < 0.9999) return null;
        if (it.clip != none and !s.opaqueClips(it.clip, clip_box)) return null;
        const opaque_fill = (it.classes == 2 and it.i.params[0] == 0 and it.i.color[3] >= 0.9999) or
            (it.classes == 4 and (it.i.params[2] == 4 or it.i.params[2] == 5 or it.i.params[2] == 8) and blk: {
                if (it.stops_len == 0) break :blk false;
                for (s.stops.items[it.stops_start..][0..it.stops_len]) |st| {
                    if (st.color[3] < 0.9999) break :blk false;
                }
                break :blk true;
            });
        if (!opaque_fill) return null;
        var radius: f32 = 0;
        for (it.i.radii) |rv| radius = @max(radius, @abs(rv));
        const q = it.i.rect;
        const pad = radius + 2;
        if (q[2] <= 2 * pad or q[3] <= 2 * pad) return null;
        const core = Box{
            .left = @intFromFloat(@ceil(q[0] + pad)),
            .top = @intFromFloat(@ceil(q[1] + pad)),
            .right = @intFromFloat(@floor(q[0] + q[2] - pad)),
            .bottom = @intFromFloat(@floor(q[1] + q[3] - pad)),
        };
        const clipped_core = core.intersect(clip_box);
        return if (areaSize(clipped_core) >= 20_000) clipped_core else null;
    }

    fn isOpaqueBlendNone(s: *const Scene, it: *const Item, i: *const vk.Instance, b: *const vk.VkBatch) bool {
        if (b.effect_id != 0 or (b.flags & 3) != 0 or b.clip_mask != 0) return false;
        if (i.transform0[3] != 0 or i.transform1[3] != 3 or i.params[3] < 0.9999) return false;
        if (i.radii[0] != 0 or i.radii[1] != 0 or i.radii[2] != 0 or i.radii[3] != 0) return false;
        if (areaSize(b.bounds.intersect(b.scissor)) < 20_000) return false;
        const q = i.rect;
        if (@floor(q[0]) != q[0] or @floor(q[1]) != q[1] or @floor(q[0] + q[2]) != q[0] + q[2] or @floor(q[1] + q[3]) != q[1] + q[3]) return false;
        if (b.classes == 2 and i.params[0] == 0 and i.color[3] >= 0.9999) return true;
        if (b.classes == 4 and (i.params[2] == 4 or i.params[2] == 5 or i.params[2] == 8) and it.stops_len > 0) {
            for (s.stops.items[it.stops_start..][0..it.stops_len]) |st| {
                if (st.color[3] < 0.9999) return false;
            }
            return true;
        }
        return false;
    }

    fn compile(s: *Scene, r: *R, a: A, items: []const Item, cached: bool, damage: ?[]const Box) !vk.VkDrawList {
        // A capture between frames can reuse a scratch canvas ID. Only reuse
        // its mask inside this compilation, while the recorded contents are known.
        for (s.clips.items) |*clip| clip.mask = 0;
        var batches: std.ArrayList(vk.VkBatch) = .empty;
        var backs: std.ArrayList(vk.VkBackdrop) = .empty;
        var stops: std.ArrayList(Stop) = .empty;
        var uniforms: std.ArrayList(WaveUniforms) = .empty;
        const instances = try a.alloc(vk.Instance, items.len);
        const full_box = Box.full(s.width, s.height);
        const enclosing = if (damage) |areas| Box.enclosing(areas, full_box) else full_box;
        // Exact reverse-order opaque occlusion culling: drop items completely
        // covered by a later large opaque fill (reset across backdrop effects so
        // glass/blur always sees its complete underlay).
        const occluded = try a.alloc(bool, items.len);
        @memset(occluded, false);
        if (items.len > 1) {
            var occluders: [8]Box = undefined;
            var occ_count: usize = 0;
            var rev = items.len;
            while (rev > 0) {
                rev -= 1;
                const it = &items[rev];
                if (it.effect != 0) {
                    occ_count = 0;
                    continue;
                }
                const vis = it.area.intersect(s.clipBounds(it.clip));
                if (!vis.empty() and occ_count > 0) {
                    for (occluders[0..occ_count]) |occ| {
                        if (std.meta.eql(occ.intersect(vis), vis)) {
                            occluded[rev] = true;
                            break;
                        }
                    }
                }
                if (!occluded[rev] and occ_count < occluders.len) {
                    if (s.itemOpaqueCore(it, s.clipBounds(it.clip))) |core| {
                        occluders[occ_count] = core;
                        occ_count += 1;
                    }
                }
            }
        }
        var used: usize = 0;
        var prev_hollow = false;
        for (items, 0..) |it, item_idx| {
            if (occluded[item_idx]) continue;
            if (damage) |areas| {
                if (it.area.intersect(enclosing).empty()) continue;
                for (areas) |area| {
                    if (!it.area.intersect(area).empty()) break;
                } else continue;
            }
            const i = &instances[used];
            i.* = it.i;
            var b = std.mem.zeroes(vk.VkBatch);
            b.start = @intCast(used);
            b.count = 1;
            b.bounds = it.area;
            b.scissor = Box.full(s.width, s.height);
            // Keep whole renders on the original path for pixel comparisons.
            b.classes = if (!cached and it.classes & 1 != 0) 1 else it.classes;
            b.flags = it.flags;
            b.image = it.image;
            b.effect_id = it.effect;
            // Lower pure 2D translation on compiled GPU instances (Settings tab reveal,
            // stage slide, chat reveal, sheet enter) so GPU shaders skip the 4-loop 16x
            // supersampled localCoverage path and use fast_ui / fast_grad / transparentCenter,
            // while preserving transform0/transform1 on recorded Scene.items.
            // Only lower thin fills translated by a UI pose. Explicit local
            // geometry (class 1), e.g. diagram strokes, needs supersampling
            // even when a particular segment happens to be horizontal.
            const simple_fill = it.classes != 1 and i.params[0] == 0 and i.params[1] == 0 and i.border[3] == 0 and
                (i.params[2] == 0 or i.params[2] == 4);
            const simple_glyph = it.classes != 1 and (i.params[0] == 2 or i.params[0] == 3);
            if (b.effect_id == 0 and i.transform0[3] != 0 and
                i.transform0[0] == 1 and i.transform0[1] == 0 and
                i.transform1[0] == 0 and i.transform1[1] == 1 and
                i.transform2[0] == 0 and i.transform2[1] == 0 and i.transform2[2] == 0 and
                (simple_fill or simple_glyph or (i.rect[2] >= 2 and i.rect[3] >= 2)))
            {
                const tx = i.transform0[2];
                const ty = i.transform1[2];
                i.rect[0] += tx;
                i.rect[1] += ty;
                const kind = i.params[0];
                if (kind == 1) {
                    i.uv[0] += tx;
                    i.uv[1] += ty;
                    b.classes = 8;
                } else if (kind == 0) {
                    if (i.params[2] != 0) {
                        const gmode = i.params[2];
                        if (gmode == 4 or gmode == 5) {
                            i.grad[0] += tx;
                            i.grad[1] += ty;
                            i.grad[2] += tx;
                            i.grad[3] += ty;
                        } else if (gmode == 8 or gmode == 6) {
                            i.grad[0] += tx;
                            i.grad[1] += ty;
                        }
                    }
                    b.classes = if (i.border[3] == 0 and i.params[1] == 0 and i.params[2] == 0) 2 else 4;
                } else if (kind == 2) {
                    b.classes = 16;
                } else {
                    b.classes = 64;
                }
                i.transform0 = .{ 1, 0, 0, 0 };
                i.transform1[0] = 0;
                i.transform1[1] = 1;
                i.transform1[2] = 0;
            }
            try s.clipped(r, it.clip, i, &b, cached);
            // For radial glows with tightened non-zero disk bounds, clip hardware scissor
            // directly so full-screen / full-island radial glows skip 65-88% empty pixels.
            if (it.classes == 4 and i.params[2] == 8 and i.transform0[3] == 0) {
                b.scissor = b.scissor.intersect(b.bounds);
            }
            if (b.scissor.intersect(b.bounds).empty() or (cached and it.uniform_blur)) continue;
            if (s.isOpaqueBlendNone(&it, i, &b)) b.flags |= 4;
            used += 1;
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
                    const bk = backdrop(sampleRect(&it), b.scissor, it.blur);
                    if (cached) if (it.region_slot) |slot| {
                        b.flags |= vk.retained_sample;
                        b.shader_textures[0] = slot;
                        b.shader_textures[1] = it.sample_key;
                        if (it.sample_color) |solid| {
                            b.flags |= vk.uniform_sample;
                            b.shader_textures[2..4].* = @bitCast(solid);
                        } else if (it.sample_change) |change| {
                            b.flags |= vk.partial_sample;
                            b.shader_textures[2..4].* = @bitCast([4]i32{ change.left, change.top, change.right, change.bottom });
                        }
                    };
                    try backs.append(a, bk);
                    b.backdrop_index = @intCast(backs.items.len);
                    i.params[2] = number(bk.down.down);
                    i.uv = .{ number(bk.down.origin[0]), number(bk.down.origin[1]), number(bk.width), number(bk.height) };
                }
            }
            const cur_hollow = blk: {
                const hc = hollowCenter(&it);
                break :blk !hc.empty() and areaSize(hc.intersect(b.scissor)) >= 20_000;
            };
            if (batches.items.len > 0 and b.effect_id == 0) {
                const prev = &batches.items[batches.items.len - 1];
                const same_state = prev.start + prev.count == b.start and prev.effect_id == 0 and
                    prev.flags == b.flags and prev.image == b.image and prev.clip_mask == b.clip_mask and
                    std.meta.eql(prev.scissor, b.scissor);
                // Merge adjacent plain-box / fill-border / glyph items in paint order
                // into a single specialized multi-class pipeline (2 | 4 | 16) to slash
                // draw calls and pipeline binds, while keeping large hollow shapes
                // isolated so transparentCenter can skip their empty interiors.
                const mergeable_triad: u32 = 2 | 4 | 16;
                const same_xform = (prev.classes & 1) == (b.classes & 1);
                const triad_compat = !prev_hollow and !cur_hollow and same_xform and
                    prev.classes != 1 and b.classes != 1 and
                    ((prev.classes | b.classes) & ~(mergeable_triad | 1)) == 0;
                if (same_state and (prev.classes == b.classes or triad_compat)) {
                    prev.classes |= b.classes;
                    prev.count += 1;
                    prev.bounds = combine(prev.bounds, b.bounds);
                    prev_hollow = prev_hollow and cur_hollow;
                    continue;
                }
            }
            prev_hollow = cur_hollow;
            try batches.append(a, b);
        }
        // Promote finalized uniform-radius plain-box / uniform-width solid-border /
        // grayscale-glyph batches (no dashed strokes, gradients, shadows, transforms,
        // continuous corners, or clip masks) to the compact 6-location zero-SSBO fast_ui
        // shader without splitting any merged {2, 4, 16} batches.
        for (batches.items) |*b| {
            if (b.effect_id != 0 or (b.flags & 1) != 0 or b.clip_mask != 0) continue;
            if (b.classes == 0 or (b.classes & ~@as(u32, 2 | 4 | 16)) != 0) continue;
            var ok = true;
            for (instances[b.start..][0..b.count]) |inst| {
                if (inst.transform0[3] != 0 or (inst.transform1[3] != 0 and inst.transform1[3] != 3) or
                    inst.transform2[0] != 0 or inst.transform2[1] != 0 or inst.transform2[2] != 0)
                {
                    ok = false;
                    break;
                }
                if (inst.transform1[3] == 0 and (inst.clip_radii[0] != inst.clip_radii[1] or inst.clip_radii[0] != inst.clip_radii[2] or inst.clip_radii[0] != inst.clip_radii[3])) {
                    ok = false;
                    break;
                }
                if (inst.params[0] == 0) {
                    if (inst.params[1] != 0 or inst.params[2] != 0) {
                        ok = false;
                        break;
                    }
                    if (inst.radii[0] != inst.radii[1] or inst.radii[0] != inst.radii[2] or inst.radii[0] != inst.radii[3]) {
                        ok = false;
                        break;
                    }
                    if (inst.border[3] > 0 and (inst.uv[0] != inst.uv[1] or inst.uv[0] != inst.uv[2] or inst.uv[0] != inst.uv[3])) {
                        ok = false;
                        break;
                    }
                } else if (inst.params[0] != 2) {
                    ok = false;
                    break;
                }
            }
            if (ok) {
                b.flags |= vk.fast_ui_batch;
                continue;
            }
            // Promote finalized pure linear/radial sRGB gradient batches (e.g. theme
            // backdrops, island washes, optical sheen) to the compact -O fast_grad shader.
            if (b.classes == 4) {
                var grad_ok = true;
                for (instances[b.start..][0..b.count]) |inst| {
                    if (inst.transform0[3] != 0 or (inst.transform1[3] != 0 and inst.transform1[3] != 3) or
                        inst.transform2[0] != 0 or inst.transform2[1] != 0 or inst.transform2[2] != 0 or
                        inst.params[0] != 0 or inst.params[1] != 0 or
                        (inst.params[2] != 4 and inst.params[2] != 8) or inst.border[3] != 0)
                    {
                        grad_ok = false;
                        break;
                    }
                    if (inst.radii[0] != inst.radii[1] or inst.radii[0] != inst.radii[2] or inst.radii[0] != inst.radii[3]) {
                        grad_ok = false;
                        break;
                    }
                    if (inst.transform1[3] == 0 and (inst.clip_radii[0] != inst.clip_radii[1] or inst.clip_radii[0] != inst.clip_radii[2] or inst.clip_radii[0] != inst.clip_radii[3])) {
                        grad_ok = false;
                        break;
                    }
                }
                if (grad_ok) b.flags |= vk.fast_grad_batch;
            }
        }
        // Promote finalized non-transformed, non-continuous, unmasked analytical
        // shadow batches (classes == 8) to the compact -O fast_shadow shader.
        for (batches.items) |*b| {
            if (b.effect_id != 0 or b.classes != 8 or (b.flags & 7) != 0 or b.clip_mask != 0) continue;
            var sh_ok = true;
            for (instances[b.start..][0..b.count]) |inst| {
                if (inst.transform0[3] != 0 or (inst.transform1[3] != 0 and inst.transform1[3] != 3) or
                    inst.transform2[0] != 0 or inst.transform2[1] != 0 or inst.transform2[2] != 0 or
                    inst.params[0] != 1)
                {
                    sh_ok = false;
                    break;
                }
                if (inst.radii[0] != inst.radii[1] or inst.radii[0] != inst.radii[2] or inst.radii[0] != inst.radii[3] or
                    inst.inner[0] != inst.inner[1] or inst.inner[0] != inst.inner[2] or inst.inner[0] != inst.inner[3])
                {
                    sh_ok = false;
                    break;
                }
                if (inst.transform1[3] == 0 and (inst.clip_radii[0] != inst.clip_radii[1] or inst.clip_radii[0] != inst.clip_radii[2] or inst.clip_radii[0] != inst.clip_radii[3])) {
                    sh_ok = false;
                    break;
                }
            }
            if (sh_ok) b.flags |= vk.fast_shadow_batch;
        }
        var l = std.mem.zeroes(vk.VkDrawList);
        l.width = s.width;
        l.height = s.height;
        l.clear_rgba = theme.premul(s.clear);
        l.mask_atlas = s.atlases.mask;
        l.color_atlas = s.atlases.color;
        l.instances = @ptrCast(instances.ptr);
        l.instance_count = @intCast(used);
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

// A newly frozen snapshot may still contain pixels from an older prefix.
// Repair each pixel on its first restore. Keep the rest for future tabs.
fn takeStaleAreas(a: A, c: *Cache, areas: []const Box) ![]const Box {
    var needed: std.ArrayList(Box) = .empty;
    const stale = &c.stale_prefix;
    for (areas) |area| {
        var i = stale.items.len;
        while (i > 0) {
            i -= 1;
            const box = stale.items[i];
            const hit = area.intersect(box);
            if (hit.empty()) continue;
            try addArea(a, &needed, hit);
            _ = stale.swapRemove(i);
            for (box.outside(hit)) |piece| {
                if (!piece.empty()) try stale.append(c.allocator, piece);
            }
        }
    }
    return needed.items;
}

fn hollowCenter(it: *const Item) Box {
    if (it.effect != 0 or (it.flags & ~@as(u32, 1)) != 0 or it.i.transform0[3] != 0) return std.mem.zeroes(Box);
    const shadow = it.classes == 8;
    if (shadow) {
        if (it.i.params[0] != 1 or it.i.params[1] != 0) return std.mem.zeroes(Box);
    } else if (it.classes == 4) {
        const conic = it.i.params[1] == 2 and it.i.params[2] == 6;
        const plain_or_dashed = (it.i.params[1] == 0 or it.i.params[1] == 1) and it.i.params[2] == 0;
        if (it.i.params[0] != 0 or it.i.color[3] != 0 or (!plain_or_dashed and !conic)) return std.mem.zeroes(Box);
    } else return std.mem.zeroes(Box);
    const q = if (shadow) it.i.uv else it.i.rect;
    var radius: f32 = 0;
    var width: f32 = 0;
    for (0..4) |j| {
        radius = @max(radius, @abs(it.i.inner[j]), @abs(it.i.radii[j]));
        if (!shadow) width = @max(width, @abs(it.i.uv[j]));
    }
    const pad = width + radius + 2;
    if (q[2] <= 2 * pad or q[3] <= 2 * pad) return std.mem.zeroes(Box);
    return .{
        .left = @intFromFloat(@ceil(q[0] + pad)),
        .top = @intFromFloat(@ceil(q[1] + pad)),
        .right = @intFromFloat(@floor(q[0] + q[2] - pad)),
        .bottom = @intFromFloat(@floor(q[1] + q[3] - pad)),
    };
}

fn addStampDamage(a: A, damage: *std.ArrayList(Box), st: Stamp) !void {
    if (st.area.empty()) return;
    if (!st.hollow.empty()) {
        const skip = st.area.intersect(st.hollow);
        if (!skip.empty() and areaSize(skip) >= 20_000) {
            for (st.area.outside(skip)) |strip| try addArea(a, damage, strip);
            return;
        }
    }
    try addArea(a, damage, st.area);
}

fn changedAreas(a: A, damage: *std.ArrayList(Box), old: []const Stamp, new: []const Stamp) !void {
    var i: usize = 0;
    while (i < @min(old.len, new.len) and std.meta.eql(old[i], new[i])) i += 1;
    var j = i;
    var old_end = old.len;
    var new_end = new.len;
    while (old_end > i and new_end > j and std.meta.eql(old[old_end - 1], new[new_end - 1])) {
        old_end -= 1;
        new_end -= 1;
    }
    // Only skip a subsequence in paint order. Reordered items are emitted
    // as removals/insertions, including when identical stamps occur twice.
    while (i < old_end and j < new_end) {
        if (!std.meta.eql(old[i], new[j])) {
            for (1..17) |shift| {
                if (shift < new_end - j and std.meta.eql(old[i], new[j + shift])) {
                    for (new[j..][0..shift]) |st| try addStampDamage(a, damage, st);
                    j += shift;
                    break;
                }
                if (shift < old_end - i and std.meta.eql(old[i + shift], new[j])) {
                    for (old[i..][0..shift]) |st| try addStampDamage(a, damage, st);
                    i += shift;
                    break;
                }
            } else {
                try addStampDamage(a, damage, old[i]);
                try addStampDamage(a, damage, new[j]);
            }
        }
        i += 1;
        j += 1;
    }
    for (old[i..old_end]) |st| try addStampDamage(a, damage, st);
    for (new[j..new_end]) |st| try addStampDamage(a, damage, st);
}
fn areaSize(b: Box) i64 {
    return (@as(i64, b.right) - b.left) * (@as(i64, b.bottom) - b.top);
}
const max_damage_rects: usize = 8;
const compact_trigger: usize = 20;

fn compactDamage(damage: *std.ArrayList(Box), limit: usize) void {
    while (damage.items.len > 1) {
        const n = damage.items.len;
        var best_i: usize = 0;
        var best_j: usize = 1;
        var best_waste: i64 = std.math.maxInt(i64);
        for (0..n) |i| {
            const a = damage.items[i];
            for (i + 1..n) |j| {
                const b = damage.items[j];
                const both = combine(a, b);
                const waste = a.mergeWaste(b, both);
                if (waste >= best_waste) continue;
                if (n <= limit) {
                    const gap_x = @max(a.left - b.right, b.left - a.right);
                    const gap_y = @max(a.top - b.bottom, b.top - a.bottom);
                    if (gap_x > 64 or gap_y > 64 or waste > @max(512, @divTrunc(areaSize(both), 5))) continue;
                }
                best_waste = waste;
                best_i = i;
                best_j = j;
                if (waste == 0) break;
            }
            if (best_waste == 0) break;
        }
        if (best_waste == std.math.maxInt(i64)) break;
        damage.items[best_i] = combine(damage.items[best_i], damage.items[best_j]);
        _ = damage.swapRemove(best_j);
    }
}

fn addArea(a: A, damage: *std.ArrayList(Box), box: Box) !void {
    if (box.empty()) return;
    var merged = box;
    // Paint-adjacent glyphs usually coalesce. Bound the search so many
    // widely separated edits still take linear time.
    var j = damage.items.len -| 16;
    while (j < damage.items.len) {
        const other = damage.items[j];
        const both = combine(other, merged);
        // Adjacent text quads share a single scissor and backdrop copy.
        if (other.mergeWaste(merged, both) <= 256) {
            merged = both;
            _ = damage.swapRemove(j);
            j = damage.items.len -| 16;
        } else j += 1;
    }
    try damage.append(a, merged);
    if (damage.items.len >= compact_trigger) {
        compactDamage(damage, max_damage_rects + 4);
    }
}
fn combine(a: Box, b: Box) Box {
    return .{ .left = @min(a.left, b.left), .top = @min(a.top, b.top), .right = @max(a.right, b.right), .bottom = @max(a.bottom, b.bottom) };
}
fn sampleRect(it: *const Item) Rect {
    const q = it.i.rect;
    const frame = it.i.uv;
    if (it.effect == 1 and frame[2] > 0 and q[0] >= frame[0] - 0.001 and q[1] >= frame[1] - 0.001 and
        q[0] + q[2] <= frame[0] + frame[2] + 0.001 and q[1] + q[3] <= frame[1] + frame[3] + 0.001)
        return frame;
    return q;
}

fn backdrop(q: Rect, clip: Box, blur: f32) vk.VkBackdrop {
    var b = std.mem.zeroes(vk.VkBackdrop);
    var d: u32 = 1;
    // Sigma is in display pixels. At 8 and 16 pixels the Gaussian runs
    // at quarter and eighth resolution, with padding in display pixels.
    while (d < 8 and blur >= 4 * number(d)) d *= 2;
    const ds = number(d);
    const sigma = @sqrt(@max(0, blur * blur - ds * ds / 12)) / ds;
    const radius: i32 = @intFromFloat(@ceil(3 * sigma));
    const area = bounds(q, (number(radius) + 1) * ds).intersect(clip);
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

test "disjoint animated damage retains each glass sample and matches a whole GPU render" {
    const a = std.testing.allocator;
    const r = try R.open(null, 320, 96, 1);
    defer r.close();
    var s = Scene.init(a, 320, 96, .{ 0, 0, 0, 1 });
    defer s.deinit();
    var cache = Cache{ .allocator = a };
    defer cache.deinit();
    try s.box(.{ 4, 30, 12, 12 }, 6, .{ 1, 0, 0, 1 });
    try s.box(.{ 115, 20, 9, 55 }, 0, .{ 1, 1, 0, 1 });
    try s.backdropBlur(.{ 100, 10, 70, 70 }, 5, 3);
    try s.box(.{ 245, 20, 10, 55 }, 0, .{ 0, 1, 1, 1 });
    try s.backdropGlass(.{ 230, 10, 70, 70 }, 8, theme.palette(.graphite, false), 1);
    try std.testing.expectEqual(Mode.miss, try s.render(r, &cache, false));
    try std.testing.expect(r.stats.blur_passes > 0 and r.stats.blur_passes <= 4);
    s.items.items[0].i.color = .{ 0, 1, 0, 1 };
    try std.testing.expectEqual(Mode.hit, try s.render(r, &cache, false));
    try std.testing.expectEqual(0, r.stats.blur_passes);
    var pixels: [320 * 96 * 4]u8 = undefined;
    var reference: @TypeOf(pixels) = undefined;
    const whole = try R.open(null, 320, 96, 1);
    defer whole.close();
    try whole.begin();
    try s.renderWhole(whole, false);
    try whole.readback(&reference, 320 * 4);
    try r.readback(&pixels, 320 * 4);
    try std.testing.expectEqualSlices(u8, &reference, &pixels);
    s.items.items[1].i.color = .{ 0, 0, 1, 1 };
    try std.testing.expectEqual(Mode.miss, try s.render(r, &cache, false));
    try std.testing.expect(r.stats.blur_passes > 0 and r.stats.blur_passes <= 2);
    try r.readback(&pixels, 320 * 4);
    try r.begin();
    try s.renderWhole(r, false);
    try r.readback(&reference, 320 * 4);
    try std.testing.expectEqualSlices(u8, &reference, &pixels);
}

test "rectangular clip chains use scissors and uniform opaque backgrounds need no Gaussian passes" {
    const a = std.testing.allocator;
    const r = try R.open(null, 160, 96, 1);
    defer r.close();
    var s = Scene.init(a, 160, 96, .{ 0, 0, 0, 1 });
    defer s.deinit();
    var cache = Cache{ .allocator = a };
    defer cache.deinit();
    try s.pushClip(.{ 20, 10, 110, 70 }, 0);
    try s.pushClip(.{ 40, 20, 90, 40 }, 0);
    try s.backdropBlur(.{ 35, 15, 100, 60 }, 4, 8);
    try s.box(.{ 0, 0, 160, 96 }, 0, @splat(1));
    _ = try s.render(r, &cache, false);
    try std.testing.expectEqual(0, r.stats.blur_passes);
    try std.testing.expectEqual(0, r.resources.canvases.count());
    var pixels: [160 * 96 * 4]u8 = undefined;
    try r.readback(&pixels, 160 * 4);
    try std.testing.expectEqual(0, pixels[(30 * 160 + 39) * 4]);
    try std.testing.expectEqual(255, pixels[(30 * 160 + 40) * 4]);
    try std.testing.expectEqual(0, pixels[(60 * 160 + 40) * 4]);
}

fn expectWholePixels(s: *Scene, r: *R, reference: *R) !void {
    return compareWholePixels(s, r, reference, null);
}

fn compareWholePixels(s: *Scene, r: *R, reference: *R, comptime lens: ?[4]usize) !void {
    const stride = @as(usize, s.width) * 4;
    const pixels = try std.testing.allocator.alloc(u8, stride * s.height);
    defer std.testing.allocator.free(pixels);
    const expected = try std.testing.allocator.alloc(u8, pixels.len);
    defer std.testing.allocator.free(expected);
    try r.readback(pixels, stride);
    try reference.begin();
    try s.renderWhole(reference, false);
    try reference.readback(expected, stride);
    if (lens != null and @import("builtin").os.tag == .macos)
        return expectGlassPixels(expected, pixels, stride, lens.?);
    try std.testing.expectEqualSlices(u8, expected, pixels);
}

/// MoltenVK and D3D11 can round a filtered glass sample one level apart
/// between cached and whole draws. Require exact alpha and exact pixels
/// outside the lens, and limit rounding to 0.1% of all frame channels.
pub fn expectGlassPixels(expected: []const u8, pixels: []const u8, stride: usize, lens: [4]usize) !void {
    try std.testing.expectEqual(expected.len, pixels.len);
    var rounded: usize = 0;
    for (expected, pixels, 0..) |want, got, i| {
        if (want == got) continue;
        const x = i % stride / 4;
        const y = i / stride;
        const inside = x >= lens[0] and x < lens[0] + lens[2] and y >= lens[1] and y < lens[1] + lens[3];
        if (!inside or i % 4 == 3 or @abs(@as(i16, want) - got) > 1) {
            std.debug.print("Unexpected pixel at ({d}, {d}), channel {d}\n", .{ x, y, i % 4 });
            return std.testing.expectEqual(want, got);
        }
        rounded += 1;
    }
    try std.testing.expect(rounded <= pixels.len / 1000);
}

test "foreground restores translucent pixels in place across disjoint changes and empty lists" {
    const a = std.testing.allocator;
    const r = try R.open(null, 481, 225, 1);
    defer r.close();
    const ref = try R.open(null, 481, 225, 1);
    defer ref.close();
    var c = Cache{ .allocator = a };
    defer c.deinit();
    for (0..6) |frame| {
        var s = Scene.init(a, 481, 225, .{ 0.1, 0.3, 0.6, 0.25 });
        defer s.deinit();
        try s.gradient(.{ 0, 0, 481, 225 }, 0, false, .{ 0, 0, 425, 210 }, &.{
            .{ .at = 0, .color = .{ 0.9, 0.6, 0.3, 0.7 } },
            .{ .at = 1, .color = .{ 0.3, 0.4, 0.7, 0.1 } },
        });
        s.scroll_base = s.items.items.len;
        if (frame != 3) {
            const step = number(frame) * 2.5;
            try s.box(.{ -3, step, 154, 146 }, 8, .{ 1, 0.1, 0.3, 0.38 });
            try s.box(.{ 336 - step, 85, 150, 146 }, 13, .{ 0.1, 0.7, 1, 0.6 });
        } else {
            // Keep the split point while the last visible foreground disappears.
            try s.box(.{ 600, 20, 8, 8 }, 0, @splat(1));
        }
        _ = try s.render(r, &c, false);
        if (frame == 1 or frame == 2) {
            try std.testing.expectEqual(2, r.damage.items.len);
            try std.testing.expectEqual(0, r.copy_regions.items.len);
        }
        try expectWholePixels(&s, r, ref);
    }
}

test "independent animated columns retain their base and split crossing shadows exactly" {
    const a = std.testing.allocator;
    const r = try R.open(null, 320, 200, 1);
    defer r.close();
    const reference = try R.open(null, 320, 200, 1);
    defer reference.close();
    var cache = Cache{ .allocator = a };
    defer cache.deinit();
    var base: ?u64 = null;
    for (0..10) |j| {
        var s = Scene.init(a, 320, 200, .{ 0.1, 0.2, 0.5, 1 });
        defer s.deinit();
        try s.box(.{ 10, 10, 85, 180 }, 13, .{ 0.4, 0.2, 0.5, 1 });
        s.moving_column = .{ .first = s.items.items.len, .right = 94 };
        try s.pushClip(.{ 10, 10, 84, 180 }, 0);
        try s.box(.{ 12, 20 + number(j) * 11.25, 82, 36 }, 11, .{ 1, 0.3, 0.1, 0.75 });
        try s.popClip();
        const stage: Rect = .{ 99, 10, 212, 180 };
        try s.shadow(stage, 11, .{ 0.2, 0.1, 0.4, 0.6 }, 7, stage, false);
        try s.box(stage, 11, .{ 0.6, 0.8, 0.9, 0.7 });
        if (j == 9) try s.backdropBlur(.{ 85, 15, 135, 130 }, 8, 3);
        s.scroll_base = s.items.items.len;
        try s.box(.{ 110, 80 - number(j) * 2.5, 180, 40 }, 8, .{ 0.2, 0.5, 0.4, 0.6 });
        _ = try s.render(r, &cache, false);
        if (j == 0) base = cache.captured_content;
        if (j < 9) {
            try std.testing.expectEqual(base, cache.captured_content);
            try std.testing.expectEqual(3, cache.captured_prefix.items.len);
        } else try std.testing.expectEqual(s.scroll_base.?, cache.captured_prefix.items.len);
        try expectWholePixels(&s, r, reference);
    }
}

test "translated rounded content skips intermediate masks only inside opaque ancestors" {
    const a = std.testing.allocator;
    const r = try R.open(null, 240, 180, 1);
    defer r.close();
    const reference = try R.open(null, 240, 180, 1);
    defer reference.close();
    var cache = Cache{ .allocator = a };
    defer cache.deinit();
    for ([_]f32{ 36.5, 21.125, 4.25, 38.125 }, 0..) |y, j| {
        var s = Scene.init(a, 240, 180, .{ 0.2, 0.3, 0.4, 1 });
        defer s.deinit();
        try s.pushClip(.{ 8, 2, 185, 165 }, 0);
        try s.pushClip(.{ 4, 4, 225, 170 }, 26);
        try s.pushClip(.{ 5, y, 204, 44 }, 9);
        try s.box(.{ 4, y - 3, 216, 50 }, 0, .{ 0.9, 0.1, 0.1, 0.65 });
        s.applyPoseAndOpacity(0, 2, 0, 0.375, 1, 1, 0, 0, 0.75);
        _ = try s.render(r, &cache, false);
        try std.testing.expectEqual(j == 0 or j == 3, s.clips.items[2].mask == 0);
        if (j == 0) try std.testing.expectEqual(0, r.resources.canvases.count());
        try expectWholePixels(&s, r, reference);
    }
}

test "translated hairlines move their fill and gradient together while strokes keep local coverage" {
    const a = std.testing.allocator;
    const r = try R.open(null, 128, 64, 1);
    defer r.close();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var s = Scene.init(a, 128, 64, @splat(0));
    defer s.deinit();
    try s.box(.{ 4, 6, 1, 35 }, 0, @splat(1));
    try s.gradient(.{ 8, 12, 90, 0.75 }, 0.375, false, .{ 8, 12, 98, 12 }, &.{
        .{ .at = 0, .color = .{ 1, 0, 0, 1 } },
        .{ .at = 1, .color = .{ 0, 0, 1, 1 } },
    });
    try s.border(.{ 8, 24, 90, 1 }, 0, @splat(0), @splat(1), @splat(0.5), true);
    s.applyPoseAndOpacity(0, 0, 0.25, 3.5, 1, 1, 0, 0, 0.75);
    try s.box(.{ -0.7, -0.7, 90, 1.4 }, 0.7, @splat(1));
    s.transformLast(.{ 1, 0, 8 }, .{ 0, 1, 42 });
    const list = try s.compile(r, arena.allocator(), s.items.items, true, null);
    try std.testing.expectEqual(4, list.instance_count);
    const inst: [*]align(1) const vk.Instance = @ptrCast(list.instances.?);
    try std.testing.expectEqual(Rect{ 4.25, 9.5, 1, 35 }, inst[0].rect);
    try std.testing.expectEqual(Rect{ 8.25, 15.5, 90, 0.75 }, inst[1].rect);
    try std.testing.expectEqual(Vec4{ 8.25, 15.5, 98.25, 15.5 }, inst[1].grad);
    for (inst[0..2]) |i| {
        try std.testing.expectEqual(0, i.transform0[3]);
        try std.testing.expectEqual(0.75, i.params[3]);
    }
    try std.testing.expect(inst[2].transform0[3] != 0);
    try std.testing.expect(inst[3].transform0[3] != 0);
    try std.testing.expect(s.items.items[1].i.transform0[3] != 0);
}

test "fractional translation preserves rounded clips, shadows, dashed outlines and opacity" {
    const a = std.testing.allocator;
    const r = try R.open(null, 320, 240, 1);
    defer r.close();
    const reference = try R.open(null, 320, 240, 1);
    defer reference.close();
    var cache = Cache{ .allocator = a };
    defer cache.deinit();
    for ([_]f32{ 0.125, 4.5, -9.75, 1.25, 0 }, 0..) |shift, j| {
        var s = Scene.init(a, 320, 240, .{ 0.22, 0.4, 0.48, 1 });
        defer s.deinit();
        try s.box(.{ 8, 5, 185, 160 }, 12, .{ 0.7, 0.3, 0.1, 0.9 });
        s.scroll_base = s.items.items.len;
        try s.pushClip(.{ 10, 10, 290, 215 }, 14);
        const q: Rect = .{ 22.5, 34.25, 271, 154.75 };
        const radius: f32 = if (j % 2 == 0) 15 else -15;
        try s.shadow(.{ 24, 41.75, 271, 154.75 }, radius, .{ 0, 0.2, 0.1, 0.5 }, 8, q, j == 1);
        try s.box(q, radius, .{ 0.8, 0.3, 0.4, 0.6 });
        try s.border(q, radius, @splat(0), .{ 1, 0.9, 0.8, 0.7 }, .{ 1, 2, 3, 4 }, j == 2);
        s.applyPoseAndOpacity(s.scroll_base.?, 0, shift / 2, shift, 1, 1, 0, 0, 0.25 + number(j) * 0.18);
        _ = try s.render(r, &cache, false);
        try expectWholePixels(&s, r, reference);
    }
}

test "hollow foreground skips only transparent centers with asymmetric outlines and offset shadows" {
    const a = std.testing.allocator;
    const r = try R.open(null, 530, 300, 1);
    defer r.close();
    const ref = try R.open(null, 530, 300, 1);
    defer ref.close();
    var c = Cache{ .allocator = a };
    defer c.deinit();
    for (0..9) |frame| {
        var s = Scene.init(a, 530, 300, .{ 0.2, 0.3, 0.5, 1 });
        defer s.deinit();
        try s.box(.{ 30, 22, 265, 238 }, 10, .{ 0.9, 0.4, 0.1, 0.62 });
        s.scroll_base = s.items.items.len;
        const y = 50.5 - number(frame) * 8.25;
        const q: Rect = .{ 18.25, y, 474.5, 185 };
        try s.shadow(.{ 26.5, y + 9.5, 474.5, 185 }, 16, .{ 0.1, 0.2, 0.7, 0.8 }, 12, q, frame == 3);
        try s.border(q, 16, .{ 1, 0.1, 0.4, if (frame == 4) 0.5 else 0 }, .{ 0.1, 0.9, 0.3, 0.9 }, .{ 2, 8, 1.5, 4 }, frame == 5);
        if (frame == 6) s.transformLast(.{ 0.9, 0.1, 1 }, .{ 0, 1, 0 });
        if (frame >= 7) try s.backdropGlass(.{ 30, 155, 420, 100 }, 12, theme.palette(.spring_missive, false), 1);
        _ = try s.render(r, &c, false);
        if (frame == 1) try std.testing.expectEqual(8, r.stats.instances);
        try expectWholePixels(&s, r, ref);
    }
}

test "rounded scroll masks reuse exact pixel phases and respect viewport and ancestor edges" {
    const a = std.testing.allocator;
    const r = try R.open(null, 320, 240, 1);
    defer r.close();
    const reference = try R.open(null, 320, 240, 1);
    defer reference.close();
    var cache = Cache{ .allocator = a };
    defer cache.deinit();
    var phases: [2]u64 = undefined;
    for ([_]f32{ 62.25, 55.75, 48.25, 41.75, 34.25, 27.75, 20.25, 13.75, 6.25, 4.25, 3.25, 2.25 }, 0..) |y, j| {
        var s = Scene.init(a, 320, 240, .{ 0.2, 0.35, 0.44, 1 });
        defer s.deinit();
        try s.box(.{ 0, 0, 320, 240 }, 0, .{ 0.6, 0.8, 0.9, 0.8 });
        s.scroll_base = s.items.items.len;
        try s.pushClip(.{ 4, 4, 312, 232 }, 22);
        try s.pushClip(.{ 0, if (j < 8) 38 else 0, 320, 200 }, 0);
        const x: f32 = if (j < 8) 60.5 else 5.5;
        try s.pushClip(.{ x, y, 124, 54 }, if (j == 10) 5 else 13);
        try s.box(.{ x - 2, y - 2, 128, 58 }, 0, .{ 0.9, 0.12, 0.23, 1 });
        try s.popClip();
        try s.pushClip(.{ 192, y + 36, 112, 76 }, 10);
        try s.box(.{ 222, y + 60, 50, 20 }, 0, .{ 0.18, 0.71, 0.4, 1 });
        try s.popClip();
        try s.popClip();
        try s.popClip();
        _ = try s.render(r, &cache, false);
        const mask = s.clips.items[2].mask;
        // Strictly inside the ancestor's opaque core (j < 8), the clip evaluates
        // analytically in the fragment shader with zero offscreen mask passes;
        // near the ancestor's rounded corner (j >= 8), it allocates an R8 mask.
        if (j < 8) {
            try std.testing.expectEqual(@as(u64, 0), mask);
        } else {
            try std.testing.expect(mask != 0);
        }
        try std.testing.expectEqual(0, s.clips.items[3].mask);
        if (j >= 8 and j < 10) {
            phases[j - 8] = mask;
        }
        try expectWholePixels(&s, r, reference);
    }
    try std.testing.expect(phases[0] != 0 and phases[1] != 0);
}

test "a moving menu blurs its underlay once, refreshing only when pixels behind it change" {
    const a = std.testing.allocator;
    const r = try R.open(null, 640, 320, 1);
    defer r.close();
    const reference = try R.open(null, 640, 320, 1);
    defer reference.close();
    var cache = Cache{ .allocator = a };
    defer cache.deinit();
    const q = Rect{ 128, 42, 170, 227 };
    const material = theme.regularGlass(theme.palette(.spring_missive, false), 170, 1, .{ 0.3, 0.6, 0.7, 0.56 }, 0.52, @splat(0));
    for (0..24) |n| {
        var s = Scene.init(a, 640, 320, .{ 0.92, 0.91, 0.96, 1 });
        defer s.deinit();
        try s.box(.{ 106, if (n < 12) 66 else 86, 98, 29 }, 5, .{ 0.2, 0.3, 0.4, 0.87 });
        try s.box(.{ 525, 31 + number(n), 36, 10 }, 3, .{ 0.3, 0.4, 0.95, 1 });
        var overlay = Scene.init(a, 640, 320, s.clear);
        defer overlay.deinit();
        try overlay.menuGlass(q, 14, material, 6);
        try overlay.shadow(.{ 128, 58, 170, 227 }, 14, .{ 0, 0, 0, 0.15 }, 20, q, false);
        try overlay.box(.{ 140, 48 + number(n), 100, 31 }, 3, .{ 0.3, 0.1, 0.2, 0.61 });
        const p = number(@min(n, 23 - n)) / 11;
        const scale = 0.95 + 0.05 * p;
        overlay.applyPoseAndOpacity(0, 0, 0, (p - 1) * 6, scale, scale, q[0], q[1], p);
        try s.appendScene(&overlay);
        _ = try s.render(r, &cache, false);
        if (n == 0 or n == 12) {
            try std.testing.expect(r.stats.blur_passes > 0 and r.stats.blur_passes <= 2);
        } else {
            try std.testing.expectEqual(@as(u32, 0), r.stats.blur_passes);
        }
        // Include the menu's six-pixel travel envelope.
        try compareWholePixels(&s, r, reference, .{ 128, 36, 170, 239 });
    }
}

test "scrolling short runs under a stationary lens redraws only affected samples and preserves full BGRA" {
    const a = std.testing.allocator;
    const r = try R.open(null, 867, 269, 1);
    defer r.close();
    const reference = try R.open(null, 867, 269, 1);
    defer reference.close();
    var cache = Cache{ .allocator = a };
    defer cache.deinit();
    var partial: usize = 0;
    for (0..28) |n| {
        var s = Scene.init(a, 867, 269, .{ 0.94, 0.95, 0.93, 1 });
        defer s.deinit();
        try s.gradient(.{ 0, 0, 867, 269 }, 0, false, .{ 0, 0, 853, 218 }, &.{
            .{ .at = 0, .color = s.clear },
            .{ .at = 1, .color = .{ 0.25, 0.35, 0.46, 1 } },
        });
        s.scroll_base = s.items.items.len;
        const x: f32 = if (n < 9) 13 else if (n < 18) 478 else 805;
        const y = 109.25 + number(n % 9) * 11.25;
        if (n % 6 != 3) try s.box(.{ x, y, 53, 13 }, 4, .{ 0.2, 0.22, 0.26, 0.91 });
        try s.box(.{ 37, y - 98, 113, 17 }, 3, .{ 0.25, 0.4, 0.22, 0.84 });
        const q = Rect{ 12.5, 130, 838, 99 };
        var glass = theme.regularGlass(theme.palette(.spring_missive, false), 99, 1, .{ 0.3, 0.6, 0.7, 0.56 }, 0.68, @splat(0));
        glass.blur = ([_]f32{ 3.25, 5.25, 9.5, 17 })[n / 7];
        try s.backdropGlassLens(q, 13, glass);
        try s.box(.{ 660, 153, 93, 19 }, 5, .{ 0.1, 0.4, 0.3, 0.6 });
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        _ = try s.renderCached(arena.allocator(), r, &cache, false);
        if (s.sample_change) |change| {
            const bk = backdrop(q, Box.full(867, 269), glass.blur);
            const clipped = vk.SampleRegion.compute(&bk, change);
            if (clipped.output.pixels() < bk.width * bk.height / 2) partial += 1;
        }
        try expectWholePixels(&s, r, reference);
    }
    try std.testing.expect(partial >= 10);
}

test "scroll reuse keeps moving rows under live glass pixel-identical across stops, overlays and resize" {
    const a = std.testing.allocator;
    const r = try R.open(null, 384, 256, 1);
    defer r.close();
    const reference = try R.open(null, 384, 256, 1);
    defer reference.close();
    var c = Cache{ .allocator = a };
    defer c.deinit();
    for (0..16) |frame| {
        const width: u32 = if (frame < 10) 384 else 420;
        if (frame == 10) {
            try r.resize(width, 256, 1);
            try reference.resize(width, 256, 1);
        }
        var s = Scene.init(a, width, 256, if (frame < 12) .{ 0.11, 0.12, 0.14, 1 } else .{ 0.95, 0.96, 0.97, 1 });
        defer s.deinit();
        const screen: Rect = .{ 0, 0, number(width), 256 };
        try s.gradient(screen, 0, false, .{ 0, 0, 360, 160 }, &.{
            .{ .at = 0, .color = s.clear },
            .{ .at = 1, .color = .{ 0.3, 0.6, 0.9, 1 } },
        });
        try s.box(.{ 20, 60, 24, 40 }, 4, .{ 1, if (frame < 3) 0 else 0.8, 0, 1 });
        if (frame < 13) try s.backdropBlur(.{ 10, 20, 70, 184 }, 10, 6);
        for (0..8) |_| try s.box(screen, 12, .{ 0.15, 0.17, 0.19, 0.08 });
        const overlay = frame == 7 or frame == 8;
        const paused = frame == 4 or frame == 5 or overlay;
        if (frame > 0 and !paused) s.scroll_base = s.items.items.len;
        const step = if (paused) frame - frame % 3 else frame;
        try s.box(.{ 112, 148 + number(step) * 3, 175, 18 }, 3, .{ 0.96, 0.86, 0.3, 1 });
        if (frame < 13) try s.backdropGlass(.{ 100, 140, 220, 92 }, 14, theme.palette(.spring_missive, false), 1);
        try s.box(.{ 116, 164, 48, 14 }, 6, .{ number(frame % 2), 0.2, 0.3, 0.75 });
        if (overlay) {
            var layer = Scene.init(a, width, 256, s.clear);
            defer layer.deinit();
            try layer.backdropBlur(.{ 70, 60, 240, 128 }, 16, 9);
            try layer.box(.{ 160, 122, 40, 32 }, 4, .{ 0.4, 0.7, 0.5, 0.6 });
            try s.appendScene(&layer);
        }
        _ = try s.render(r, &c, false);
        if (frame == 2 or frame == 11 or frame == 14) {
            try std.testing.expectEqual(s.scroll_base.?, c.captured_prefix.items.len);
            // A batch can intersect two disjoint dirty rectangles.
            const moving_count = s.items.items.len - s.scroll_base.?;
            try std.testing.expect(r.stats.instances <= moving_count * r.damage.items.len);
            if (frame == 14) {
                try std.testing.expectEqual(@as(u32, 0), r.stats.blur_passes);
            } else {
                try std.testing.expect(r.stats.blur_passes > 0 and r.stats.blur_passes <= 2);
            }
        }
        try expectWholePixels(&s, r, reference);
    }
}

test "1080p active Workbench prefix with cached Composer glass and disjoint animation" {
    try checkComposerFrame(1440, 900);
    try checkComposerFrame(1920, 1080);
}

fn checkComposerFrame(w: u32, h: u32) !void {
    const r = try R.open(null, w, h, 1);
    defer r.close();
    const reference = try R.open(null, w, h, 1);
    defer reference.close();
    var c = Cache{ .allocator = std.testing.allocator };
    defer c.deinit();
    var s = Scene.init(std.testing.allocator, w, h, .{ 0.13, 0.18, 0.24, 1 });
    defer s.deinit();
    try s.box(.{ 16, 16, 16, 16 }, 8, .{ 1, 0, 0, 1 });
    try s.box(.{ number(w / 2) - 160, number(h) - 200, 200, 120 }, 6, .{ 0.92, 0.48, 0.17, 1 });
    try s.backdropBlur(.{ number(w / 2) - 480, number(h) - 180, 960, 100 }, 18, 12);
    try s.box(.{ number(w / 2) - 440, number(h) - 160, 120, 28 }, 14, .{ 1, 1, 1, 0.45 });
    try s.box(.{ number(w) - 60, number(h) - 60, 16, 16 }, 8, .{ 0, 0, 1, 1 });
    try std.testing.expectEqual(Mode.miss, try s.render(r, &c, false));
    var times: [31]u64 = undefined;
    for (0..times.len + 8) |i| {
        const value = number((i + 1) % 2);
        s.items.items[0].i.color[1] = value;
        s.items.items[4].i.color[0] = value;
        const timer = vk.FrameTimer.start();
        try std.testing.expectEqual(Mode.hit, try s.render(r, &c, false));
        try std.testing.expectEqual(0, r.stats.blur_passes);
        const elapsed = try timer.finish(r);
        if (i >= 8) times[i - 8] = elapsed;
    }
    std.mem.sort(u64, &times, {}, std.sort.asc(u64));
    try expectWholePixels(&s, r, reference);
    std.debug.print("{s} | {d}x{d} cached Composer, two disjoint animations | {s} median of {d}: {d} ns | {d}/{d} BGRA bytes\n", .{
        std.mem.sliceTo(&r.stats.adapter_name, 0), w, h, vk.FrameTimer.source, times.len, times[times.len / 2], w * h * 4, w * h * 4,
    });
    try std.testing.expectEqual(0, r.copy_regions.items.len);
    try std.testing.expectEqual(2, r.damage.items.len);

    // Repaint *through* cached glass as well as changing the active prefix.
    s.items.items[0].i.color[1] = 0;
    s.items.items[3].i.color[1] = 0;
    try std.testing.expectEqual(Mode.hit, try s.render(r, &c, false));
    try std.testing.expectEqual(0, r.stats.blur_passes);
    try std.testing.expectEqual(0, r.copy_regions.items.len);
    try expectWholePixels(&s, r, reference);

    // A scroll behind the Composer requires the entire Gaussian input,
    // including the opaque stripe outside the lens and below its suffix.
    s.items.items[1].i.rect[0] += 7;
    s.items.items[1].area = bounds(s.items.items[1].i.rect, 1);
    try std.testing.expectEqual(Mode.miss, try s.render(r, &c, false));
    try std.testing.expect(r.stats.blur_passes > 0 and r.stats.blur_passes <= 2);
    try std.testing.expectEqual(0, r.copy_regions.items.len);
    try expectWholePixels(&s, r, reference);

    // Only the suffix changes after the scroll. The old snapshot needs
    // repair solely where the suffix reads it for the first time.
    for (0..2) |i| {
        s.items.items[3].i.color[1] = number(1 - i);
        try std.testing.expectEqual(Mode.hit, try s.render(r, &c, false));
        try std.testing.expectEqual(0, r.stats.blur_passes);
        if (i == 1) try std.testing.expectEqual(1, r.stats.instances);
        try expectWholePixels(&s, r, reference);
    }

    // Run an overlay entry transition above frozen content, then hover it.
    var overlay = Scene.init(s.a, w, h, s.clear);
    defer overlay.deinit();
    try overlay.backdropGlassLens(.{ 120, 100, 1040, 680 }, 22, theme.settingsGlass(theme.palette(.graphite, false), 680, 1));
    try overlay.box(.{ 160, 140, 120, 28 }, 10, .{ 1, 1, 1, 0.65 });
    try s.appendScene(&overlay);
    try std.testing.expectEqual(Mode.miss, try s.render(r, &c, false));
    s.items.items[5].i.rect[0] += 8;
    s.items.items[5].area = bounds(s.items.items[5].i.rect, 1);
    _ = try s.render(r, &c, false);
    try std.testing.expect(r.valid_backdrop);
    try expectWholePixels(&s, r, reference);
    for (0..2) |i| {
        s.items.items[6].i.color[0] = number(i);
        try std.testing.expectEqual(Mode.hit, try s.render(r, &c, false));
        try std.testing.expectEqual(0, r.stats.blur_passes);
        try std.testing.expectEqual(1, r.copy_regions.items.len);
        try std.testing.expectEqual(1, r.stats.instances);
        try expectWholePixels(&s, r, reference);
    }
}

test "middle insertions and removals preserve 650 stationary siblings and overlapping paint order" {
    const a = std.testing.allocator;
    var damage: std.ArrayList(Box) = .empty;
    defer damage.deinit(a);
    var old: [704]Stamp = undefined;
    for (&old, 0..) |*st, i| {
        const x: i32 = @intCast(i * 10);
        st.* = .{ .key = i, .area = .{ .left = x, .right = x + 8, .top = 0, .bottom = 8 } };
    }
    var new: [old.len + 1]Stamp = undefined;
    new[0..50].* = old[0..50].*;
    new[50] = .{ .key = 900, .area = .{ .left = 8, .right = 24, .top = 90, .bottom = 106 } };
    new[51..].* = old[50..].*;
    new[701].key += 99;
    for (0..2) |reverse| {
        damage.clearRetainingCapacity();
        if (reverse == 0) try changedAreas(a, &damage, &old, &new) else try changedAreas(a, &damage, &new, &old);
        try std.testing.expectEqualSlices(Box, &.{ new[50].area, old[700].area }, damage.items);
    }
    const red = Stamp{ .key = 1, .area = Box.full(28, 20) };
    const blue = Stamp{ .key = 2, .area = .{ .left = 8, .right = 30, .top = 6, .bottom = 25 } };
    damage.clearRetainingCapacity();
    try changedAreas(a, &damage, &.{ red, blue, red }, &.{ red, red, blue });
    try std.testing.expectEqual(1, damage.items.len);
    const overlap = red.area.intersect(blue.area);
    try std.testing.expectEqual(overlap, damage.items[0].intersect(overlap));
}

test "regional blur downsampling preserves padded and clipped sampling bounds" {
    const clip = Box.full(1920, 1080);
    for ([_]f32{ 3, 4, 8, 16, 32 }, [_]u32{ 1, 2, 4, 8, 8 }) |sigma, down| {
        const bk = backdrop(.{ 0, 900, 720, 180 }, clip, sigma);
        try std.testing.expectEqual(@as(i32, @intCast(down)), bk.down.down);
        try std.testing.expectEqual(0, bk.down.origin[0]);
        try std.testing.expectEqual(1079, bk.down.limit[1]);
        try std.testing.expect(bk.down.origin[1] < 900 and bk.down.limit[0] > 720);
        try std.testing.expect(bk.width * down < 1000 and bk.height * down < 320);
    }
}

test "direct regional replay rebuilds stacked glass inputs in paint order" {
    const a = std.testing.allocator;
    const r = try R.open(null, 256, 160, 1);
    defer r.close();
    const reference = try R.open(null, 256, 160, 1);
    defer reference.close();
    var s = Scene.init(a, 256, 160, .{ 0.12, 0.16, 0.2, 1 });
    defer s.deinit();
    var c = Cache{ .allocator = a };
    defer c.deinit();
    try s.box(.{ 34, 16, 40, 112 }, 8, .{ 1, 0.1, 0.2, 1 });
    try s.backdropBlur(.{ 60, 18, 100, 108 }, 8, 8);
    try s.box(.{ 128, 20, 28, 112 }, 3, .{ 0, 0.8, 0.2, 0.7 });
    try s.backdropBlur(.{ 142, 36, 74, 88 }, 12, 16);
    try s.box(.{ 52, 90, 162, 24 }, 12, .{ 1, 1, 1, 0.5 });
    _ = try s.render(r, &c, false);
    s.items.items[0].i.color[2] = 1;
    try std.testing.expectEqual(Mode.miss, try s.render(r, &c, false));
    try std.testing.expect(r.stats.blur_passes > 0 and r.stats.blur_passes <= 4);
    try std.testing.expectEqual(0, r.copy_regions.items.len);
    try expectWholePixels(&s, r, reference);
}

test "1080p inserted and removed hover pill matches a whole render across a distant edit" {
    const a = std.testing.allocator;
    const w = 1920;
    const h = 1080;
    const r = try R.open(null, w, h, 1);
    defer r.close();
    const reference = try R.open(null, w, h, 1);
    defer reference.close();
    var s = Scene.init(a, w, h, .{ 0.1, 0.2, 0.3, 1 });
    defer s.deinit();
    var c = Cache{ .allocator = a };
    defer c.deinit();
    for (0..704) |i| {
        try s.box(.{ number(i % 40) * 44, number(i / 40) * 50, 24, 17 }, 4, .{ 1, 0.3, 0.4, 0.65 });
    }
    _ = try s.render(r, &c, false);
    try s.box(.{ 445, 55, 40, 24 }, 12, .{ 0, 1, 1, 0.7 });
    const pill = s.items.pop().?;
    try s.items.insert(a, 50, pill);
    s.items.items[701].i.color[2] = 1;
    const distant = s.items.items[701].area;
    for (0..2) |i| {
        if (i == 1) {
            _ = s.items.orderedRemove(50);
            s.items.items[700].i.color[2] = 0;
        }
        try std.testing.expectEqual(Mode.partial, try s.render(r, &c, false));
        try std.testing.expectEqualSlices(Box, &.{ pill.area, distant }, r.damage.items);
        try expectWholePixels(&s, r, reference);
    }
}

test "scrolling thousands of text quads compacts damage while keeping distant animations disjoint" {
    const a = std.testing.allocator;
    const w = 1440;
    const h = 900;
    const r = try R.open(null, w, h, 1);
    defer r.close();
    const reference = try R.open(null, w, h, 1);
    defer reference.close();
    var s = Scene.init(a, w, h, .{ 0.96, 0.95, 0.93, 1 });
    defer s.deinit();
    var c = Cache{ .allocator = a };
    defer c.deinit();
    // Distant sidebar indicator at left edge
    try s.box(.{ 20, 120, 14, 14 }, 7, .{ 0.14, 0.56, 0.51, 1 });
    // 600 text-sized quads in the chat column (x = 420..1100)
    for (0..600) |i| {
        const col = i % 30;
        const row = i / 30;
        try s.box(.{ 420 + number(col) * 22, 80 + number(row) * 34, 14, 18 }, 0, .{ 0.1, 0.12, 0.16, 1 });
    }
    _ = try s.render(r, &c, false);
    // Scroll the 600 chat quads by 12px and animate the distant sidebar dot.
    s.items.items[0].i.color[1] = 0.85;
    for (s.items.items[1..]) |*it| {
        it.i.rect[1] -= 12;
        it.area = bounds(it.i.rect, 1);
    }
    try std.testing.expectEqual(Mode.partial, try s.render(r, &c, false));
    // Damage stays tightly bounded (<= max_damage_rects) instead of exploding into hundreds of rects,
    // and the distant sidebar dot does not merge into the chat column.
    try std.testing.expect(r.damage.items.len >= 2 and r.damage.items.len <= max_damage_rects);
    try expectWholePixels(&s, r, reference);
}

test "static prefix blurs (wallpaper + islands) preserve partial-sample scrolling under live glass" {
    const a = std.testing.allocator;
    const w = 960;
    const h = 420;
    const r = try R.open(null, w, h, 1);
    defer r.close();
    const reference = try R.open(null, w, h, 1);
    defer reference.close();
    var c = Cache{ .allocator = a };
    defer c.deinit();
    var partial_hits: usize = 0;
    for (0..8) |frame| {
        var s = Scene.init(a, w, h, .{ 0.10, 0.14, 0.22, 1 });
        defer s.deinit();
        // Simulated wallpaper + full-viewport blur + sidebar & stage island blurs in prefix
        try s.gradient(.{ 0, 0, w, h }, 0, true, .{ 180, 90, 420, 0 }, &.{
            .{ .at = 0, .color = .{ 0.2, 0.6, 0.55, 0.45 } },
            .{ .at = 0.72, .color = .{ 0.2, 0.6, 0.55, 0 } },
        });
        try s.backdropBlur(.{ 0, 0, w, h }, 0, 10);
        try s.backdropBlur(.{ 10, 10, 220, 400 }, 14, 8);
        try s.backdropBlur(.{ 240, 10, 710, 400 }, 14, 8);
        try s.box(.{ 240, 10, 710, 400 }, 14, .{ 0.12, 0.15, 0.24, 0.78 });
        s.scroll_base = s.items.items.len;
        // Narrow scrolling run crossing the left side of the stationary composer lens
        try s.box(.{ 270, 255 + number(frame) * 7.5, 64, 16 }, 4, .{ 0.95, 0.78, 0.32, 1 });
        const lens_rect = Rect{ 260, 260, 670, 120 };
        var glass = theme.regularGlass(theme.palette(.spring_missive, true), 120, 1, .{ 0.12, 0.16, 0.24, 0.35 }, 0.68, @splat(0));
        glass.blur = 5.5;
        try s.backdropGlassLens(lens_rect, 14, glass);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        _ = try s.renderCached(arena.allocator(), r, &c, false);
        if (frame >= 2) {
            try std.testing.expect(s.sample_change != null);
            const bk = backdrop(lens_rect, Box.full(w, h), glass.blur);
            const clipped = vk.SampleRegion.compute(&bk, s.sample_change);
            if (clipped.output.pixels() < bk.width * bk.height / 2) partial_hits += 1;
            // Only the 1 composer lens blurs; all 3 prefix wallpaper/island blurs remain cached!
            try std.testing.expect(r.stats.blur_passes > 0 and r.stats.blur_passes <= 2);
        }
        try expectWholePixels(&s, r, reference);
    }
    try std.testing.expect(partial_hits >= 4);
}

test "stacked hollow conic borders damage only perimeter strips and skip interior pixels" {
    const a = std.testing.allocator;
    const w = 960;
    const h = 240;
    const r = try R.open(null, w, h, 1);
    defer r.close();
    const reference = try R.open(null, w, h, 1);
    defer reference.close();
    var c = Cache{ .allocator = a };
    defer c.deinit();
    const card = Rect{ 60, 40, 840, 150 };
    for (0..4) |frame| {
        var s = Scene.init(a, w, h, .{ 0.10, 0.12, 0.18, 1 });
        defer s.deinit();
        try s.box(card, 14, .{ 0.16, 0.20, 0.28, 1 });
        // Interior widgets inside the composer that should NOT be touched by the rotating border
        try s.box(.{ 160, 80, 620, 60 }, 8, .{ 0.24, 0.28, 0.36, 1 });
        const angle = number(frame) * 0.45;
        const stops = [_]Stop{
            .{ .at = 0.0, .color = .{ 0.14, 0.56, 0.51, 0.9 } },
            .{ .at = 0.5, .color = .{ 0.89, 0.76, 0.48, 0.9 } },
            .{ .at = 1.0, .color = .{ 0.14, 0.56, 0.51, 0.9 } },
        };
        for ([_]f32{ 6.0, 3.0, 1.5 }) |bw| {
            try s.conicBorder(card, 14, bw, angle, &stops);
        }
        _ = try s.render(r, &c, false);
        if (frame >= 1) {
            var damaged_px: i64 = 0;
            for (r.damage.items) |d| damaged_px += d.pixels();
            // Perimeter strips cover well under 45% of the full 840x150 = 126,000 px card area.
            try std.testing.expect(damaged_px < 55_000);
        }
        try expectWholePixels(&s, r, reference);
    }
}

test "GPU scroll-blit translates preserved rows under live glass and matches whole render bit-for-bit" {
    const a = std.testing.allocator;
    const w = 480;
    const h = 360;
    const r = try R.open(null, w, h, 1);
    defer r.close();
    const reference = try R.open(null, w, h, 1);
    defer reference.close();
    var c = Cache{ .allocator = a };
    defer c.deinit();
    const view_box = Box{ .left = 40, .top = 20, .right = 440, .bottom = 340 };
    const offsets = [_]i32{ 0, 18, 42, 66, 30, 12 };
    for (offsets, 0..) |scroll_y, frame| {
        var s = Scene.init(a, w, h, .{ 0.96, 0.96, 0.97, 1 });
        defer s.deinit();
        // Stationary uniform opaque backdrop behind the scroll viewport.
        try s.box(.{ 20, 10, 440, 340 }, 0, .{ 0.94, 0.95, 0.96, 1 });
        const list_first = s.items.items.len;
        if (frame > 0) s.scroll_base = list_first;
        try s.pushClip(.{ 40, 20, 400, 320 }, 0);
        for (0..18) |row| {
            const y = 24 + number(row) * 30 - number(scroll_y);
            if (y + 22 < 20 or y > 340) continue;
            const tint: f32 = 0.2 + 0.04 * number(row % 10);
            try s.box(.{ 56, y, 360, 22 }, 6, .{ tint, 0.4, 0.7 - tint * 0.5, 1 });
        }
        const rows_end = s.items.items.len;
        try s.popClip();
        if (frame > 0) {
            s.scroll_blit = .{
                .first = list_first,
                .end = rows_end,
                .rect = view_box,
                .scroll_y_px = scroll_y,
                .content_key = 0x12345678,
            };
        }
        // Stationary liquid glass composer lens overlapping the bottom of the scroll viewport.
        try s.backdropGlass(.{ 70, 250, 340, 72 }, 14, theme.palette(.spring_missive, false), 1);
        _ = try s.render(r, &c, false);
        if (frame > 0) try std.testing.expect(c.scroll_blit_valid);
        try expectWholePixels(&s, r, reference);
    }
}

test "stationary glass overlay over a small live indicator uses partial blur and matches whole render" {
    const a = std.testing.allocator;
    const w = 960;
    const h = 640;
    const r = try R.open(null, w, h, 1);
    defer r.close();
    const reference = try R.open(null, w, h, 1);
    defer reference.close();
    var c = Cache{ .allocator = a };
    defer c.deinit();
    const pop_rect = Rect{ 500, 40, 420, 460 };
    var partial_hits: usize = 0;
    for (0..5) |frame| {
        var s = Scene.init(a, w, h, .{ 0.94, 0.93, 0.90, 1 });
        defer s.deinit();
        // Rich workbench background + stationary composer glass + small animating top-right orb.
        try s.gradient(.{ 0, 0, w, h }, 0, false, .{ 0, 0, w, h }, &.{
            .{ .at = 0, .color = .{ 0.96, 0.95, 0.92, 1 } },
            .{ .at = 1, .color = .{ 0.85, 0.88, 0.91, 1 } },
        });
        try s.box(.{ 24, 180 + number(frame % 2) * 2, 18, 18 }, 9, .{ 0.2, 0.6, 0.5, 1 }); // disjoint sidebar spinner
        try s.box(.{ 860, 72, 24, 24 }, 12, .{ 0.15 + 0.12 * number(frame), 0.55, 0.72, 1 }); // live orb under popover
        try s.backdropGlass(.{ 160, 520, 620, 96 }, 14, theme.palette(.spring_missive, false), 1);

        // Append stationary menuGlass popover overlay directly over the live top-right orb.
        var overlay = Scene.init(a, w, h, .{ 0, 0, 0, 0 });
        defer overlay.deinit();
        const glass = theme.regularGlass(theme.palette(.spring_missive, false), pop_rect[3], 1, .{ 0.95, 0.96, 0.98, 0.52 }, 0.65, @splat(0));
        try overlay.menuGlass(pop_rect, 14, glass, 8);
        try overlay.box(.{ pop_rect[0] + 20, pop_rect[1] + 24, 180, 16 }, 4, .{ 0.2, 0.24, 0.28, 0.85 });
        try s.appendScene(&overlay);

        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        _ = try s.renderCached(arena.allocator(), r, &c, false);
        if (frame >= 2) {
            try std.testing.expect(s.sample_change != null);
            const sample_rect = Rect{ pop_rect[0], pop_rect[1] - 8, pop_rect[2], pop_rect[3] + 16 };
            const bk = backdrop(sample_rect, Box.full(w, h), glass.blur);
            const clipped = vk.SampleRegion.compute(&bk, s.sample_change);
            if (clipped.output.pixels() < bk.width * bk.height / 2) partial_hits += 1;
            var dmg_px: i64 = 0;
            for (r.damage.items) |d| dmg_px += d.pixels();
            // Partial backdrop blur avoids damaging the entire 420x460 (193,200 px) popover.
            try std.testing.expect(dmg_px < 95_000);
        }
        try expectWholePixels(&s, r, reference);
    }
    try std.testing.expect(partial_hits >= 3);
}

test "transparent premultiplied scroll-blit works over radial gradient glass backdrops within 1 LSB" {
    const a = std.testing.allocator;
    const w = 480;
    const h = 360;
    const r = try R.open(null, w, h, 1);
    defer r.close();
    const reference = try R.open(null, w, h, 1);
    defer reference.close();
    var c = Cache{ .allocator = a };
    defer c.deinit();
    const view_box = Box{ .left = 40, .top = 40, .right = 440, .bottom = 320 };
    for (0..5) |frame| {
        var s = Scene.init(a, w, h, .{ 0.95, 0.94, 0.91, 1 });
        defer s.deinit();
        // Non-uniform atmospheric linear + radial backdrop (same structure as Spring Missive / Nebula glass).
        try s.gradient(.{ 0, 0, w, h }, 0, false, .{ 0, 0, w, h }, &.{
            .{ .at = 0, .color = .{ 0.96, 0.94, 0.90, 1 } },
            .{ .at = 1, .color = .{ 0.87, 0.90, 0.95, 1 } },
        });
        try s.gradient(.{ 0, 0, w, h }, 0, true, .{ 80, 40, 260, 0 }, &.{
            .{ .at = 0, .color = .{ 0.32, 0.87, 0.78, 0.16 } },
            .{ .at = 0.76, .color = .{ 0.32, 0.87, 0.78, 0 } },
        });
        const list_first = s.items.items.len;
        s.scroll_base = list_first;
        try s.pushClip(.{ 40, 40, 400, 280 }, 0);
        const scroll_y: i32 = @intCast(frame * 18);
        for (0..12) |row_i| {
            const ry = 48 + @as(f32, @floatFromInt(row_i * 42)) - @as(f32, @floatFromInt(scroll_y));
            if (ry + 34 < 40 or ry > 320) continue;
            try s.border(.{ 52, ry, 376, 32 }, 8, .{ 1, 1, 1, 0.72 }, .{ 0.2, 0.25, 0.32, 0.25 }, @splat(1), false);
            try s.box(.{ 64, ry + 10, 120, 12 }, 3, .{ 0.14, 0.18, 0.24, 0.9 });
        }
        try s.popClip();
        const rows_end = s.items.items.len;
        s.scroll_blit = .{
            .first = list_first,
            .end = rows_end,
            .rect = view_box,
            .scroll_y_px = scroll_y,
            .content_key = 0x55aa1234,
        };
        try s.backdropGlass(.{ 70, 250, 340, 62 }, 14, theme.palette(.spring_missive, false), 1);
        _ = try s.render(r, &c, false);
        if (frame > 0) try std.testing.expect(c.scroll_blit_valid);

        const actual = try a.alloc(u8, w * h * 4);
        defer a.free(actual);
        try r.readback(actual, w * 4);
        try reference.begin();
        try s.renderWhole(reference, false);
        const expected = try a.alloc(u8, w * h * 4);
        defer a.free(expected);
        try reference.readback(expected, w * 4);
        var max_diff: u8 = 0;
        for (actual, expected) |av, ev| {
            const d: u8 = if (av > ev) av - ev else ev - av;
            if (d > max_diff) max_diff = d;
        }
        try std.testing.expect(max_diff <= 1);
    }
}
