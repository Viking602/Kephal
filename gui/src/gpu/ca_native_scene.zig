//! Reconcile shared draw lists with retained Core Animation layers. Text and
//! sprite pixels live in cached IOSurfaces. Translations can reuse their contents.
const std = @import("std");
const draw = @import("draw_types.zig");
const surface = @import("ca_surface.zig");
const glass = @import("ca_glass.zig");
const raster = @import("ca_raster.zig");

const alloc = std.heap.c_allocator;
const Obj = surface.Obj;
const send = surface.send;
const Box = draw.Scissor;
const List = draw.DrawList;
const Batch = draw.DrawBatch;
const Instance = draw.Instance;
const Backdrop = draw.Backdrop;
const Rect = [4]f32;
const Pixel = surface.Pixel;

pub const TextureInfo = struct {
    view: raster.TextureView = .{},
    revision: u64 = 0,
    glyph_identity: ?u64 = null,
    theme_layer: Obj = null,

    // The UI copies existing glyphs to the same texels on atlas growth.
    // Normalized UVs change with the dimensions, even for unchanged text.
    fn glyphRegion(info: *const TextureInfo, uv: Rect) Rect {
        if (info.glyph_identity == null) return uv;
        const w = num(info.view.w);
        const h = num(info.view.h);
        return .{ uv[0] * w, uv[1] * h, uv[2] * w, uv[3] * h };
    }
};

pub const ResourceLookup = struct {
    ctx: *const anyopaque,
    get: *const fn (*const anyopaque, u64) TextureInfo,
    mark_sample: *const fn (*const anyopaque, usize, u64) void,

    pub inline fn texture(self: ResourceLookup, handle: u64) TextureInfo {
        if (handle == 0) return .{};
        return self.get(self.ctx, handle);
    }
};

const Stop = extern struct { color: Rect, at: f32, spare: [3]f32 };

pub const theme_wave_seconds: f64 = 0.38;
pub const WaveUniforms = extern struct {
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

fn num(v: anytype) f32 {
    return @floatFromInt(v);
}

fn stopsFor(list: *const List, i: *const Instance) []align(1) const Stop {
    const first = i.color2[0];
    const len = i.color2[1];
    if (!(len >= 1 and first >= 0 and first + len <= num(list.stop_float_count / 8))) return &.{};
    const stops: [*]align(1) const Stop = @ptrCast(list.stops orelse return &.{});
    return stops[@intFromFloat(first)..][0..@intFromFloat(len)];
}

fn srgbToLinear(c: f32) f32 {
    const a = @abs(c);
    const v = if (a <= 0.04045) a / 12.92 else std.math.pow(f32, (a + 0.055) / 1.055, 2.4);
    return std.math.copysign(v, c);
}

fn linearToSrgb(linear: f32) f32 {
    const x = std.math.clamp(linear, 0.0, 1.0);
    return if (x <= 0.0031308) x * 12.92 else 1.055 * std.math.pow(f32, x, 1.0 / 2.4) - 0.055;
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

fn oklabToStraightRGBA(lab: [3]f32, alpha: f32) [4]f32 {
    if (alpha <= 0.0001) return .{ 0, 0, 0, 0 };
    const l_ = lab[0] + 0.39633778 * lab[1] + 0.21580376 * lab[2];
    const m_ = lab[0] - 0.10556135 * lab[1] - 0.06385417 * lab[2];
    const s_ = lab[0] - 0.08948418 * lab[1] - 1.29148555 * lab[2];
    const l = l_ * l_ * l_;
    const m = m_ * m_ * m_;
    const s = s_ * s_ * s_;
    const r = linearToSrgb(4.0767417 * l - 3.3077116 * m + 0.23096994 * s);
    const g = linearToSrgb(-1.2684380 * l + 2.6097574 * m - 0.34131938 * s);
    const b = linearToSrgb(-0.00419609 * l - 0.70341861 * m + 1.7076147 * s);
    return .{ r, g, b, std.math.clamp(alpha, 0.0, 1.0) };
}

fn mixOklabStraight(a_col: [4]f32, a_lab: [3]f32, b_col: [4]f32, b_lab: [3]f32, u: f32) [4]f32 {
    const wa = a_col[3] * (1.0 - u);
    const wb = b_col[3] * u;
    const alpha = wa + wb;
    if (alpha <= 0.0001) {
        return .{
            a_col[0] * (1.0 - u) + b_col[0] * u,
            a_col[1] * (1.0 - u) + b_col[1] * u,
            a_col[2] * (1.0 - u) + b_col[2] * u,
            0.0,
        };
    }
    const lab = [3]f32{
        (a_lab[0] * wa + b_lab[0] * wb) / alpha,
        (a_lab[1] * wa + b_lab[1] * wb) / alpha,
        (a_lab[2] * wa + b_lab[2] * wb) / alpha,
    };
    return oklabToStraightRGBA(lab, alpha);
}

fn maxAbs4(r: Rect) f32 {
    return @max(@abs(r[0]), @abs(r[1]), @abs(r[2]), @abs(r[3]));
}

fn hasContinuousCorners(r: Rect) bool {
    return r[0] < 0 or r[1] < 0 or r[2] < 0 or r[3] < 0;
}

fn cornerMargin(r: Rect) f32 {
    const m = maxAbs4(r);
    if (m <= 0.0) return 1.0;
    return if (hasContinuousCorners(r)) m * 1.528665 + 1.0 else m + 1.0;
}

const CornerInfo = struct {
    radius: f32 = 0,
    continuous: bool = false,
    mask: usize = surface.kCALayerAllCorners,
    uniform_or_masked: bool = true,
    radii_abs: [4]f32 = .{ 0, 0, 0, 0 },
};

fn analyzeCorners(radii: Rect) CornerInfo {
    const abs = [4]f32{ @abs(radii[0]), @abs(radii[1]), @abs(radii[2]), @abs(radii[3]) };
    const cont = hasContinuousCorners(radii);
    var r_nonzero: f32 = 0;
    var mask: usize = 0;
    var uniform = true;
    // Kephal radii order: [0]=TL, [1]=TR, [2]=BR, [3]=BL.
    // CoreAnimation flipped corner bits: MinXMinY(TL)=1, MaxXMinY(TR)=2, MinXMaxY(BL)=4, MaxXMaxY(BR)=8.
    const bits = [4]usize{
        surface.kCALayerMinXMinYCorner,
        surface.kCALayerMaxXMinYCorner,
        surface.kCALayerMaxXMaxYCorner,
        surface.kCALayerMinXMaxYCorner,
    };
    for (abs, 0..) |v, k| {
        if (v > 0.05) {
            mask |= bits[k];
            if (r_nonzero == 0) {
                r_nonzero = v;
            } else if (@abs(v - r_nonzero) > 0.25) {
                uniform = false;
            }
        }
    }
    if (mask == 0) mask = surface.kCALayerAllCorners;
    return .{
        .radius = r_nonzero,
        .continuous = cont,
        .mask = mask,
        .uniform_or_masked = uniform,
        .radii_abs = abs,
    };
}

// Keep a small set of reusable widths and round height more finely.
// A 34-pixel text run across the viewport should never rent 64 rows.
fn textSurfaceSize(w: u32, h: u32) struct { w: u32, h: u32 } {
    // BGRA needs 16 pixels per 64-byte row alignment. A few rows of
    // vertical padding on a wide text line can consume a whole VM page.
    const width = std.mem.alignForward(u32, @max(w, 32), if (w <= 256) 16 else 32);
    const height = std.mem.alignForward(u32, @max(h, 16), if (width >= 256) 4 else 8);
    return .{ .w = width, .h = height };
}

// ── Translation-Invariant Text & Sprite Surface Cache ────────────────────────

pub const TextSurfaceCache = struct {
    pub const CachedSurface = struct {
        surf: Obj,
        w: u32,
        h: u32,
        sw: u32,
        sh: u32,
        last_frame: u64,

        fn allocationBytes(entry: CachedSurface) usize {
            // Each IOSurface has its own mapping. Even a small changing
            // badge occupies a full page until this cache releases it.
            return std.mem.alignForward(usize, @as(usize, entry.sw) * entry.sh * 4, std.heap.pageSize());
        }
    };

    entries: std.AutoHashMapUnmanaged(u64, CachedSurface) = .empty,
    scratch_insts: std.ArrayList(Instance) = .empty,
    total_bytes: usize = 0,
    max_bytes: usize = 6 * 1024 * 1024,
    frame_hits: u32 = 0,
    frame_misses: u32 = 0,

    pub fn resetFrameCounters(self: *TextSurfaceCache) void {
        self.frame_hits = 0;
        self.frame_misses = 0;
    }

    pub fn deinit(self: *TextSurfaceCache, pool: *surface.SurfacePool) void {
        var it = self.entries.valueIterator();
        while (it.next()) |e| pool.recycle(e.surf, e.sw, e.sh);
        self.entries.deinit(alloc);
        self.scratch_insts.deinit(alloc);
        self.total_bytes = 0;
    }

    pub fn getOrRasterizeGlyphs(
        self: *TextSurfaceCache,
        key: u64,
        base_x: f32,
        base_y: f32,
        w: u32,
        h: u32,
        glyphs: []align(1) const Instance,
        list: *const List,
        blend_flags: u32,
        strip_transform: bool,
        factor_opacity: bool,
        mask_view: raster.TextureView,
        color_view: raster.TextureView,
        frame: u64,
        pool: *surface.SurfacePool,
    ) !CachedSurface {
        if (self.entries.getPtr(key)) |hit| {
            hit.last_frame = frame;
            self.frame_hits += 1;
            return hit.*;
        }
        self.frame_misses += 1;
        const size = textSurfaceSize(w, h);
        const sw = size.w;
        const sh = size.h;
        const surf = try pool.acquire(sw, sh);
        errdefer pool.recycle(surf, sw, sh);

        const map = surface.Map.lock(surf, false) orelse return error.IoSurfaceLock;
        defer map.unlock();
        const cw = @min(sw, w + 1);
        const ch = @min(sh, h + 1);
        map.image.clear(0, 0, cw, ch, .{ 0, 0, 0, 0 });

        const snapNearInt = struct {
            inline fn f(v: f32) f32 {
                const r = @round(v);
                return if (@abs(v - r) < 0.01) r else v;
            }
        }.f;

        self.scratch_insts.clearRetainingCapacity();
        try self.scratch_insts.ensureTotalCapacity(alloc, glyphs.len);
        for (glyphs) |g| {
            var inst = g;
            inst.rect[0] = snapNearInt(inst.rect[0] - base_x);
            inst.rect[1] = snapNearInt(inst.rect[1] - base_y);
            if (inst.params[2] >= 0.5) {
                inst.grad[0] -= base_x;
                inst.grad[1] -= base_y;
                inst.grad[2] -= base_x;
                inst.grad[3] -= base_y;
            }
            if (factor_opacity) {
                inst.color[3] = 1.0;
                inst.params[3] = 1.0;
            }
            inst.transform1[3] = 3; // Clip handled by CoreAnimation container on GPU!
            if (strip_transform) {
                inst.transform0 = .{ 1, 0, 0, 0 };
                inst.transform1 = .{ 0, 1, 0, 3 };
                inst.transform2 = .{ 0, 0, 0, 0 };
            }
            self.scratch_insts.appendAssumeCapacity(inst);
        }

        const box = Box{ .left = 0, .top = 0, .right = @intCast(w), .bottom = @intCast(h) };
        var batch = std.mem.zeroes(Batch);
        batch.start = 0;
        batch.count = @intCast(self.scratch_insts.items.len);
        batch.scissor = box;
        batch.bounds = box;
        batch.flags = blend_flags & 6;

        var sub = std.mem.zeroes(List);
        sub.width = w;
        sub.height = h;
        sub.clear_rgba = .{ 0, 0, 0, 0 };
        sub.mask_atlas = list.mask_atlas;
        sub.color_atlas = list.color_atlas;
        sub.instances = @ptrCast(self.scratch_insts.items.ptr);
        sub.instance_count = @intCast(self.scratch_insts.items.len);
        sub.stops = list.stops;
        sub.stop_float_count = list.stop_float_count;
        sub.batches = @ptrCast(&batch);
        sub.batch_count = 1;

        const Ctx = struct {
            mask_id: u64,
            color_id: u64,
            mask_v: raster.TextureView,
            color_v: raster.TextureView,
        };
        const ctx = Ctx{ .mask_id = list.mask_atlas, .color_id = list.color_atlas, .mask_v = mask_view, .color_v = color_view };
        const resolver = raster.Resolver{
            .ctx = &ctx,
            .texture = struct {
                fn f(raw: *const anyopaque, handle: u64) raster.TextureView {
                    const c: *const Ctx = @ptrCast(@alignCast(raw));
                    if (handle != 0 and handle == c.mask_id) return c.mask_v;
                    if (handle != 0 and handle == c.color_id) return c.color_v;
                    return .{};
                }
            }.f,
            .backdrop = struct {
                fn f(_: *const anyopaque, _: usize) raster.TextureView {
                    return .{};
                }
            }.f,
        };
        raster.rasterize(.{ .im = map.image, .ox = 0, .oy = 0 }, &sub, &.{box}, false, resolver);

        const entry = CachedSurface{
            .surf = surf,
            .w = w,
            .h = h,
            .sw = sw,
            .sh = sh,
            .last_frame = frame,
        };
        try self.entries.put(alloc, key, entry);
        self.total_bytes += entry.allocationBytes();
        return entry;
    }

    pub fn getOrRasterizeSprite(
        self: *TextSurfaceCache,
        key: u64,
        min_x: i32,
        min_y: i32,
        w: u32,
        h: u32,
        inst_in: Instance,
        batch_in: Batch,
        list: *const List,
        lookup: ResourceLookup,
        frame: u64,
        pool: *surface.SurfacePool,
    ) !CachedSurface {
        if (self.entries.getPtr(key)) |hit| {
            hit.last_frame = frame;
            self.frame_hits += 1;
            return hit.*;
        }
        self.frame_misses += 1;
        const size = textSurfaceSize(w, h);
        const sw = size.w;
        const sh = size.h;
        const surf = try pool.acquire(sw, sh);
        errdefer pool.recycle(surf, sw, sh);

        const map = surface.Map.lock(surf, false) orelse return error.IoSurfaceLock;
        defer map.unlock();
        const cw = @min(sw, w + 1);
        const ch = @min(sh, h + 1);
        map.image.clear(0, 0, cw, ch, .{ 0, 0, 0, 0 });

        var inst = inst_in;
        inst.transform1[3] = 3;
        inst.transform0 = .{ 1, 0, 0, 0 };
        inst.transform1 = .{ 0, 1, 0, 3 };
        inst.transform2[0] = 0;
        inst.transform2[1] = 0;
        inst.transform2[2] = 0;
        const box = Box{ .left = min_x, .top = min_y, .right = min_x + @as(i32, @intCast(w)), .bottom = min_y + @as(i32, @intCast(h)) };
        var batch = batch_in;
        batch.start = 0;
        batch.count = 1;
        batch.scissor = box;
        batch.bounds = box;
        batch.clip_mask = 0;

        var sub = std.mem.zeroes(List);
        sub.width = @intCast(@max(@as(i32, 1), min_x + @as(i32, @intCast(w))));
        sub.height = @intCast(@max(@as(i32, 1), min_y + @as(i32, @intCast(h))));
        sub.clear_rgba = .{ 0, 0, 0, 0 };
        sub.mask_atlas = list.mask_atlas;
        sub.color_atlas = list.color_atlas;
        sub.instances = @ptrCast(&inst);
        sub.instance_count = 1;
        sub.stops = list.stops;
        sub.stop_float_count = list.stop_float_count;
        sub.batches = @ptrCast(&batch);
        sub.batch_count = 1;

        const resolver = raster.Resolver{
            .ctx = &lookup,
            .texture = struct {
                fn f(raw: *const anyopaque, handle: u64) raster.TextureView {
                    const l: *const ResourceLookup = @ptrCast(@alignCast(raw));
                    return l.texture(handle).view;
                }
            }.f,
            .backdrop = struct {
                fn f(_: *const anyopaque, _: usize) raster.TextureView {
                    return .{};
                }
            }.f,
        };
        raster.rasterize(.{ .im = map.image, .ox = min_x, .oy = min_y }, &sub, &.{box}, false, resolver);

        const entry = CachedSurface{ .surf = surf, .w = w, .h = h, .sw = sw, .sh = sh, .last_frame = frame };
        try self.entries.put(alloc, key, entry);
        self.total_bytes += entry.allocationBytes();
        return entry;
    }

    pub fn trim(self: *TextSurfaceCache, frame: u64, max_age: u64, force: bool, evict_visible: bool, pool: *surface.SurfacePool) void {
        var stale: [64]u64 = undefined;
        while (true) {
            var count: usize = 0;
            var it = self.entries.iterator();
            while (it.next()) |kv| {
                const age = frame -| kv.value_ptr.last_frame;
                if (!evict_visible and age == 0) continue;
                if (evict_visible or force or age > max_age or (self.total_bytes > self.max_bytes and age > 2)) {
                    stale[count] = kv.key_ptr.*;
                    count += 1;
                    if (count == stale.len) break;
                }
            }
            for (stale[0..count]) |k| {
                if (self.entries.fetchRemove(k)) |rem| {
                    self.total_bytes -= rem.value.allocationBytes();
                    pool.recycle(rem.value.surf, rem.value.sw, rem.value.sh);
                }
            }
            if (count < stale.len) break;
        }
        if (evict_visible) self.scratch_insts.clearAndFree(alloc);
    }
};

// ── Image & Clip-Mask Zero-Copy IOSurface Cache ──────────────────────────────

pub const ImageSurfaceCache = struct {
    pub const Entry = struct {
        surf: Obj,
        w: u32,
        h: u32,
        revision: u64,
        last_frame: u64,
    };

    entries: std.AutoHashMapUnmanaged(u64, Entry) = .empty,

    pub fn deinit(self: *ImageSurfaceCache, pool: *surface.SurfacePool) void {
        var it = self.entries.valueIterator();
        while (it.next()) |e| pool.recycle(e.surf, e.w, e.h);
        self.entries.deinit(alloc);
    }

    pub fn surfaceFor(
        self: *ImageSurfaceCache,
        handle: u64,
        info: TextureInfo,
        frame: u64,
        pool: *surface.SurfacePool,
    ) !?Entry {
        if (handle == 0 or info.view.empty()) return null;
        const w = info.view.w;
        const h = info.view.h;
        if (self.entries.getPtr(handle)) |existing| {
            if (existing.revision == info.revision and existing.w == w and existing.h == h) {
                existing.last_frame = frame;
                return existing.*;
            }
            pool.recycle(existing.surf, existing.w, existing.h);
            _ = self.entries.remove(handle);
        }

        const surf = try pool.acquire(w, h);
        errdefer pool.recycle(surf, w, h);
        const map = surface.Map.lock(surf, false) orelse return error.IoSurfaceLock;
        defer map.unlock();
        uploadViewToImage(info.view, map.image);

        const entry = Entry{ .surf = surf, .w = w, .h = h, .revision = info.revision, .last_frame = frame };
        try self.entries.put(alloc, handle, entry);
        return entry;
    }

    fn uploadViewToImage(v: raster.TextureView, dst: surface.Image) void {
        const w = @min(v.w, dst.w);
        const h = @min(v.h, dst.h);
        switch (v.format) {
            .bgra8 => {
                for (0..h) |y| {
                    const src_row: [*]const Pixel = @ptrCast(@alignCast(v.data.ptr + y * v.stride));
                    @memcpy(dst.row(y)[0..w], src_row[0..w]);
                }
            },
            .rgba8 => {
                for (0..h) |y| {
                    const src_bytes = v.data[y * v.stride ..];
                    const dst_row = dst.row(y);
                    for (0..w) |x| {
                        const p = src_bytes[x * 4 ..][0..4];
                        dst_row[x] = .{ p[2], p[1], p[0], p[3] };
                    }
                }
            },
            .r8 => {
                for (0..h) |y| {
                    const src_bytes = v.data[y * v.stride ..];
                    const dst_row = dst.row(y);
                    for (0..w) |x| {
                        const a = src_bytes[x];
                        dst_row[x] = .{ a, a, a, a };
                    }
                }
            },
            .rg8 => {
                for (0..h) |y| {
                    const src_bytes = v.data[y * v.stride ..];
                    const dst_row = dst.row(y);
                    for (0..w) |x| {
                        dst_row[x] = .{ src_bytes[x * 2], src_bytes[x * 2 + 1], 0, 255 };
                    }
                }
            },
        }
    }

    pub fn trim(self: *ImageSurfaceCache, frame: u64, max_age: u64, force: bool, evict_visible: bool, pool: *surface.SurfacePool) void {
        var stale: [64]u64 = undefined;
        while (true) {
            var count: usize = 0;
            var it = self.entries.iterator();
            while (it.next()) |kv| {
                const age = frame -| kv.value_ptr.last_frame;
                if (!evict_visible and age == 0) continue;
                if (evict_visible or force or age > max_age) {
                    stale[count] = kv.key_ptr.*;
                    count += 1;
                    if (count == stale.len) break;
                }
            }
            for (stale[0..count]) |k| {
                if (self.entries.fetchRemove(k)) |rem| {
                    pool.recycle(rem.value.surf, rem.value.w, rem.value.h);
                }
            }
            if (count < stale.len) break;
        }
    }
};

// ── Retained Native CoreAnimation Layer Graph (NSH-style Reconciler) ─────────

const NodeClass = enum(u8) {
    plain,
    gradient,
    shape,
    glass,
    lens,
    wave,
    clip,
    // A resizing lens can miss its geometry key. Keep its fallback clip
    // available to the lens even when an incoming row needs a clip first.
    glass_clip,
};

const GradKind = enum(u8) { axial, radial, conic };

const ClipKey = struct {
    has_scissor: bool = false,
    scissor: Box = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 },
    has_round: bool = false,
    round_rect: [4]i32 = .{ 0, 0, 0, 0 }, // quantized 1/16 px
    round_radii: [4]i32 = .{ 0, 0, 0, 0 },
    mask_handle: u64 = 0,
    mask_rect: [4]i32 = .{ 0, 0, 0, 0 },

    fn isNone(c: ClipKey) bool {
        return !c.has_scissor and !c.has_round and c.mask_handle == 0;
    }
};

fn quant16(v: f32) i32 {
    if (!std.math.isFinite(v)) return 0;
    return @intFromFloat(@round(std.math.clamp(v, -1e7, 1e7) * 16.0));
}

fn rectContainedInBox(q: Rect, b: Box) bool {
    return q[0] >= num(b.left) - 0.01 and q[1] >= num(b.top) - 0.01 and
        q[0] + q[2] <= num(b.right) + 0.01 and q[1] + q[3] <= num(b.bottom) + 0.01;
}

fn rectContainedInSafeRounded(q: Rect, cl: Rect, radii: Rect) bool {
    if (q[0] < cl[0] - 0.01 or q[1] < cl[1] - 0.01 or
        q[0] + q[2] > cl[0] + cl[2] + 0.01 or q[1] + q[3] > cl[1] + cl[3] + 0.01) return false;
    const m = cornerMargin(radii);
    if (m <= 1.0) return true;
    const x_safe = q[0] >= cl[0] + m and q[0] + q[2] <= cl[0] + cl[2] - m;
    const y_safe = q[1] >= cl[1] + m and q[1] + q[3] <= cl[1] + cl[3] - m;
    return x_safe or y_safe;
}

fn instanceWorldRect(i: *const Instance) Rect {
    if (i.transform0[3] < 0.5) {
        if (i.params[0] >= 0.5 and i.params[0] < 1.5 and i.params[1] < 0.5) {
            const pad = 3.0 * i.params[2] + 2.0;
            return .{ i.rect[0] - pad, i.rect[1] - pad, i.rect[2] + 2 * pad, i.rect[3] + 2 * pad };
        }
        return i.rect;
    }
    // Conservative world bounding rect of transformed instance
    const q = i.rect;
    const xs = [2]f32{ q[0], q[0] + q[2] };
    const ys = [2]f32{ q[1], q[1] + q[3] };
    var min_x: f32 = std.math.inf(f32);
    var min_y: f32 = std.math.inf(f32);
    var max_x: f32 = -std.math.inf(f32);
    var max_y: f32 = -std.math.inf(f32);
    for (xs) |lx| for (ys) |ly| {
        const wz = i.transform2[0] * lx + i.transform2[1] * ly + (1.0 - 2.0 * i.transform2[2]);
        const inv = if (@abs(wz) > 1e-6) 1.0 / wz else 1.0;
        const wx = (i.transform0[0] * lx + i.transform0[1] * ly + i.transform0[2]) * inv;
        const wy = (i.transform1[0] * lx + i.transform1[1] * ly + i.transform1[2]) * inv;
        min_x = @min(min_x, wx);
        min_y = @min(min_y, wy);
        max_x = @max(max_x, wx);
        max_y = @max(max_y, wy);
    };
    if (!std.math.isFinite(min_x) or !std.math.isFinite(max_x)) return .{ -1e6, -1e6, 2e6, 2e6 };
    return .{ min_x - 2, min_y - 2, (max_x - min_x) + 4, (max_y - min_y) + 4 };
}

fn computeClipKey(item_rect: Rect, inst: *const Instance, b: *const Batch, win_box: Box) ClipKey {
    var ck = ClipKey{};
    const sc = b.scissor.intersect(win_box);
    // Keep every item inside a non-full-window scissor (e.g. chat viewport, sidebar,
    // Settings content pane) permanently parented to that one persistent clip CALayer
    // so scrolling items across the top/bottom edge never flip parent_layer or stable_key!
    if (!std.meta.eql(sc, win_box)) {
        ck.has_scissor = true;
        ck.scissor = sc;
    }
    const mode = inst.transform1[3];
    if (mode < 0.5) {
        if (!rectContainedInSafeRounded(item_rect, inst.clip, inst.clip_radii)) {
            if (maxAbs4(inst.clip_radii) > 0.05) {
                ck.has_round = true;
                ck.round_rect = .{ quant16(inst.clip[0]), quant16(inst.clip[1]), quant16(inst.clip[2]), quant16(inst.clip[3]) };
                ck.round_radii = .{ quant16(inst.clip_radii[0]), quant16(inst.clip_radii[1]), quant16(inst.clip_radii[2]), quant16(inst.clip_radii[3]) };
            } else {
                const cl_box = Box{
                    .left = @intFromFloat(@floor(inst.clip[0])),
                    .top = @intFromFloat(@floor(inst.clip[1])),
                    .right = @intFromFloat(@ceil(inst.clip[0] + inst.clip[2])),
                    .bottom = @intFromFloat(@ceil(inst.clip[1] + inst.clip[3])),
                };
                const merged = if (ck.has_scissor) ck.scissor.intersect(cl_box) else cl_box.intersect(win_box);
                if (!std.meta.eql(merged, win_box)) {
                    ck.has_scissor = true;
                    ck.scissor = merged;
                }
            }
        }
    } else if (mode < 2.5 and b.clip_mask != 0) {
        const mr = if (mode > 1.5) inst.clip_radii else inst.clip;
        ck.mask_handle = b.clip_mask;
        ck.mask_rect = .{ quant16(mr[0]), quant16(mr[1]), quant16(mr[2]), quant16(mr[3]) };
    }
    return ck;
}

const root_parent: u32 = std.math.maxInt(u32);

const GradStopData = struct {
    color: [4]f32,
    at: f32,
};

// The shared shader measures angles in pixels, clockwise from twelve o'clock.
// CAGradientLayer measures both its start ray and its stops in a unit square.
// computeGradPoints already normalizes the start ray. Project each subsequent
// ray in the same space before taking its offset from that start.
fn projectConicStops(stops: []GradStopData, w: f64, h: f64, start: f64) void {
    if (w == h or w <= 0 or h <= 0) return;
    const tau = 2 * std.math.pi;
    const origin = std.math.atan2(h * @sin(start), w * @cos(start));
    for (stops) |*stop| {
        // Preserve the two sides of the seam, including hard stops.
        if (stop.at <= 0 or stop.at >= 1) continue;
        const angle = start + tau * @as(f64, stop.at);
        const ray = std.math.atan2(h * @sin(angle), w * @cos(angle));
        stop.at = @floatCast(@mod(ray - origin, tau) / tau);
    }
}

const DesiredNode = struct {
    class: NodeClass,
    parent_idx: u32 = root_parent,
    previous_idx: u32 = root_parent,
    stable_key: u64 = 0,
    z_pos: f64 = 0,
    // Geometry in parent point coordinates
    pos: surface.CGPoint = .{},
    bounds: surface.CGRect = .{},
    has_transform: bool = false,
    transform: surface.CATransform3D = .{},
    opacity: f32 = 1.0,
    // Appearance
    bg_rgba: [4]f32 = .{ 0, 0, 0, 0 },
    border_rgba: [4]f32 = .{ 0, 0, 0, 0 },
    border_w: f64 = 0,
    corner_r: f64 = 0,
    corner_cont: bool = false,
    masked_corners: usize = surface.kCALayerAllCorners,
    masks_to_bounds: bool = false,
    // Contents (IOSurface for text/images)
    contents_surf: Obj = null,
    contents_rect: surface.CGRect = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 1, .height = 1 } },
    contents_scale: f64 = 1.0,
    nearest_filter: bool = false,
    // Gradient payload
    grad_kind: GradKind = .axial,
    grad_start: surface.CGPoint = .{},
    grad_end: surface.CGPoint = .{},
    grad_stop_start: u32 = 0,
    grad_stop_len: u32 = 0,
    grad_sig: u64 = 0,
    grad_stroke_mask: bool = false,
    grad_stroke_w: f64 = 0,
    grad_stroke_radii: [4]f64 = .{ 0, 0, 0, 0 },
    // Shape / Shadow payload
    is_shadow: bool = false,
    shadow_inner: bool = false,
    shadow_rgba: [4]f32 = .{ 0, 0, 0, 0 },
    shadow_opacity: f32 = 0,
    shadow_radius: f64 = 0,
    shadow_rect: surface.CGRect = .{},
    shadow_radii: [4]f64 = .{ 0, 0, 0, 0 },
    shadow_has_cutout: bool = false,
    shadow_cut_rect: surface.CGRect = .{},
    shadow_cut_radii: [4]f64 = .{ 0, 0, 0, 0 },
    shadow_sig: u64 = 0,
    // Shape fill/stroke payload (arbitrary corner radii or dashed stroke)
    shape_fill_rgba: [4]f32 = .{ 0, 0, 0, 0 },
    shape_stroke_rgba: [4]f32 = .{ 0, 0, 0, 0 },
    shape_line_w: f64 = 0,
    shape_dashed: bool = false,
    shape_dash_len: f64 = 0,
    shape_radii: [4]f64 = .{ 0, 0, 0, 0 },
    shape_sig: u64 = 0,
    // Glass / Blur payload
    glass_blur_pt: f64 = 0,
    glass_sat: f64 = 1.0,
    glass_bri: f64 = 0.0,
    glass_scale: f64 = 0.5,
    glass_tint: [4]f32 = .{ 0, 0, 0, 0 },
    glass_lens: ?glass.Lens = null,
    glass_filter_sig: u64 = 0,
    // Clip mask IOSurface payload for both ordinary and glass clips.
    clip_mask_surf: Obj = null,
    clip_mask_bounds: surface.CGRect = .{},
    clip_mask_pos: surface.CGPoint = .{},
    // Theme wave payload
    wave_layers: bool = false,
    wave_t0: Obj = null,
    wave_t1: Obj = null,
    wave_origin: surface.CGPoint = .{},
    wave_radius: f64 = 0,
    wave_ring_alpha: f32 = 0,
    wave_ring_rgba: [4]f32 = .{ 0, 0, 0, 0 },
};

// A CALayer can own its contents before the render server starts reading
// them. Mark that whole interval busy so the pool cannot recycle visible
// pixels when the text or image cache evicts its copy of the reference.
fn bindSurface(layer: Obj, current: *Obj, next: Obj) void {
    const previous = current.*;
    if (previous == next) return;
    if (next != null) {
        _ = surface.CFRetain(next);
        surface.IOSurfaceIncrementUseCount(next);
    }
    send(void, layer, "setContents:", .{next});
    current.* = next;
    if (previous != null) {
        surface.IOSurfaceDecrementUseCount(previous);
        surface.CFRelease(previous);
    }
}

const RetainedNode = struct {
    class: NodeClass,
    stable_key: u64 = 0,
    layer: Obj = null,
    // Sublayers / auxiliary masks owned by this node
    aux_a: Obj = null, // glass: CABackdropLayer; wave: t1 layer; shadow/grad: mask CAShapeLayer; clip: mask CALayer
    aux_b: Obj = null, // glass: tint CALayer; wave: t0 layer
    aux_c: Obj = null, // lens: CASDFLayer; wave: circle mask CAShapeLayer; inner shadow: cast CALayer
    aux_d: Obj = null, // lens: CASDFElementLayer; wave: ring CAShapeLayer
    parent_layer: Obj = null,
    // Shadow-cached ObjC state to skip redundant msgSends
    hidden: bool = true,
    z_pos: f64 = -1e9,
    pos: surface.CGPoint = .{ .x = -1e9, .y = -1e9 },
    bounds: surface.CGRect = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = -1, .height = -1 } },
    has_transform: bool = false,
    transform: surface.CATransform3D = .{},
    opacity: f32 = -1,
    bg_rgba: [4]f32 = .{ -1, -1, -1, -1 },
    border_rgba: [4]f32 = .{ -1, -1, -1, -1 },
    border_w: f64 = -1,
    corner_r: f64 = -1,
    corner_cont: bool = false,
    masked_corners: usize = surface.kCALayerAllCorners,
    masks_to_bounds: bool = false,
    contents_surf: Obj = null,
    contents_rect: surface.CGRect = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 1, .height = 1 } },
    contents_scale: f64 = 0,
    nearest_filter: bool = false,
    grad_sig: u64 = 0,
    shape_sig: u64 = 0,
    shadow_sig: u64 = 0,
    shadow_opacity: f32 = -1,
    filter_sig: u64 = 0,
    tint_rgba: [4]f32 = .{ -1, -1, -1, -1 },
    mask_surf: Obj = null,
    wave_surfs: [2]Obj = .{ null, null },
    consumed: bool = false,

    fn clearWaveSurfaces(self: *RetainedNode) void {
        bindSurface(self.aux_a, &self.wave_surfs[1], null);
        bindSurface(self.aux_b, &self.wave_surfs[0], null);
    }

    fn clearSurfaces(self: *RetainedNode) void {
        bindSurface(self.layer, &self.contents_surf, null);
        if (self.mask_surf != null) {
            send(void, self.layer, "setMask:", .{@as(Obj, null)});
            bindSurface(self.aux_a, &self.mask_surf, null);
        }
        if (self.class == .wave) self.clearWaveSurfaces();
    }

    fn deinit(self: *RetainedNode) void {
        self.clearSurfaces();
        if (self.layer != null) {
            send(void, self.layer, "setMask:", .{@as(Obj, null)});
            send(void, self.layer, "setBackgroundColor:", .{@as(Obj, null)});
            send(void, self.layer, "setShadowPath:", .{@as(Obj, null)});
            send(void, self.layer, "removeFromSuperlayer", .{});
            surface.objc_release(self.layer);
            self.layer = null;
        }
        inline for (.{ &self.aux_a, &self.aux_b, &self.aux_c, &self.aux_d }) |slot| {
            if (slot.* != null) {
                send(void, slot.*, "setMask:", .{@as(Obj, null)});
                send(void, slot.*, "setContents:", .{@as(Obj, null)});
                send(void, slot.*, "removeFromSuperlayer", .{});
                surface.objc_release(slot.*);
                slot.* = null;
            }
        }
        self.parent_layer = null;
    }

    fn park(self: *RetainedNode) void {
        if (self.parent_layer != null) {
            send(void, self.layer, "removeFromSuperlayer", .{});
            self.parent_layer = null;
        }
        if (!self.hidden) {
            send(void, self.layer, "setHidden:", .{true});
            self.hidden = true;
        }
        self.clearSurfaces();
    }
};

fn createNode(cls: NodeClass) !RetainedNode {
    var node = RetainedNode{ .class = cls };
    errdefer node.deinit();
    switch (cls) {
        .plain, .clip, .glass_clip => {
            node.layer = try surface.makeTypedLayer("CALayer");
            send(void, node.layer, "setContentsGravity:", .{surface.string("resize")});
        },
        .gradient => {
            node.layer = try surface.makeTypedLayer("CAGradientLayer");
        },
        .shape => {
            node.layer = try surface.makeTypedLayer("CAShapeLayer");
        },
        .glass, .lens => {
            node.layer = try surface.makeTypedLayer("CALayer");
            send(void, node.layer, "setMasksToBounds:", .{true});
            node.masks_to_bounds = true;
            node.aux_a = try surface.makeTypedLayer("CABackdropLayer");
            node.aux_b = try surface.makeTypedLayer("CALayer");
            if (cls == .lens) {
                node.aux_c = try surface.makeTypedLayer("CASDFLayer");
                node.aux_d = try surface.makeTypedLayer("CASDFElementLayer");
                glass.attach(node.aux_a, node.aux_c, node.aux_d);
            }
            send(void, node.layer, "addSublayer:", .{node.aux_a});
            send(void, node.layer, "addSublayer:", .{node.aux_b});
        },
        .wave => {
            node.layer = try surface.makeTypedLayer("CALayer");
            send(void, node.layer, "setMasksToBounds:", .{true});
            node.masks_to_bounds = true;
            node.aux_a = try surface.makeTypedLayer("CALayer");
            node.aux_b = try surface.makeTypedLayer("CALayer");
            node.aux_c = try surface.makeTypedLayer("CAShapeLayer");
            node.aux_d = try surface.makeTypedLayer("CAShapeLayer");
            send(void, node.aux_a, "setContentsGravity:", .{surface.string("resize")});
            send(void, node.aux_b, "setContentsGravity:", .{surface.string("resize")});
            const white = surface.cgColorSRGB(.{ 1, 1, 1, 1 });
            defer if (white != null) surface.CGColorRelease(white);
            send(void, node.aux_c, "setFillColor:", .{white});
            send(void, node.aux_b, "setMask:", .{node.aux_c});
            send(void, node.aux_d, "setFillColor:", .{@as(Obj, null)});
            send(void, node.layer, "addSublayer:", .{node.aux_a});
            send(void, node.layer, "addSublayer:", .{node.aux_b});
            send(void, node.layer, "addSublayer:", .{node.aux_d});
        },
    }
    send(void, node.layer, "setHidden:", .{true});
    return node;
}

fn eqlPt(a: surface.CGPoint, b: surface.CGPoint) bool {
    return a.x == b.x and a.y == b.y;
}
fn eqlRect(a: surface.CGRect, b: surface.CGRect) bool {
    return a.origin.x == b.origin.x and a.origin.y == b.origin.y and
        a.size.width == b.size.width and a.size.height == b.size.height;
}
fn eqlVec4(a: [4]f32, b: [4]f32) bool {
    return a[0] == b[0] and a[1] == b[1] and a[2] == b[2] and a[3] == b[3];
}
fn eqlTransform(a: surface.CATransform3D, b: surface.CATransform3D) bool {
    return std.mem.eql(u8, std.mem.asBytes(&a), std.mem.asBytes(&b));
}

pub const CaLayerTree = struct {
    z_pos: f64 = 0.0,
    is_overlay: bool = false,
    root_host: Obj = null,
    container: Obj = null,
    container_w: f64 = 0,
    container_h: f64 = 0,
    container_bg: [4]f32 = .{ -1, -1, -1, -1 },
    visible: bool = false,

    active: std.ArrayList(RetainedNode) = .empty,
    next_active: std.ArrayList(RetainedNode) = .empty,
    idle: std.ArrayList(RetainedNode) = .empty,

    // Per-frame reusable scratch (zero per-frame allocator churn)
    desired: std.ArrayList(DesiredNode) = .empty,
    grad_stops: std.ArrayList(GradStopData) = .empty,
    occ_counts: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    prev_map: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    used_text_keys: std.ArrayList(u64) = .empty,
    used_image_keys: std.ArrayList(u64) = .empty,
    last_list_sig: u64 = 0,
    last_draw_calls: u32 = 0,
    last_instances: u32 = 0,

    pub fn deinit(self: *CaLayerTree) void {
        // Reconciliation transfers ownership to active or idle before it returns.
        std.debug.assert(self.next_active.items.len == 0);
        for (self.active.items) |*n| n.deinit();
        for (self.idle.items) |*n| n.deinit();
        self.active.deinit(alloc);
        self.next_active.deinit(alloc);
        self.idle.deinit(alloc);
        self.desired.deinit(alloc);
        self.grad_stops.deinit(alloc);
        self.occ_counts.deinit(alloc);
        self.prev_map.deinit(alloc);
        self.used_text_keys.deinit(alloc);
        self.used_image_keys.deinit(alloc);
        self.last_list_sig = 0;
        surface.removeLayer(&self.container);
        self.root_host = null;
        self.visible = false;
    }

    pub fn hideInTransaction(self: *CaLayerTree) void {
        if (self.container != null and self.visible) {
            send(void, self.container, "setHidden:", .{true});
            self.visible = false;
        }
        // Release active contents references when an overlay tree hides so pooled IOSurfaces can recycle.
        for (self.active.items) |*n| {
            n.park();
            self.idle.append(alloc, n.*) catch n.deinit();
        }
        self.active.clearRetainingCapacity();
        self.used_text_keys.clearRetainingCapacity();
        self.used_image_keys.clearRetainingCapacity();
        self.last_list_sig = 0;
    }

    pub fn touchUsedCaches(self: *const CaLayerTree, text_cache: *TextSurfaceCache, image_cache: *ImageSurfaceCache, frame: u64) void {
        if (!self.visible) return;
        for (self.used_text_keys.items) |k| {
            if (text_cache.entries.getPtr(k)) |e| e.last_frame = frame;
        }
        for (self.used_image_keys.items) |k| {
            if (image_cache.entries.getPtr(k)) |e| e.last_frame = frame;
        }
    }

    pub fn trimIdleInTransaction(self: *CaLayerTree, force: bool) void {
        const keep: usize = if (force) 0 else 96;
        while (self.idle.items.len > keep) {
            var n = self.idle.pop().?;
            n.deinit();
        }
        if (force) {
            self.desired.clearAndFree(alloc);
            self.grad_stops.clearAndFree(alloc);
            self.occ_counts.clearAndFree(alloc);
            self.prev_map.clearAndFree(alloc);
            if (!self.visible or self.active.items.len == 0) {
                self.used_text_keys.clearAndFree(alloc);
                self.used_image_keys.clearAndFree(alloc);
                self.last_list_sig = 0;
            }
        }
    }

    fn ensureContainerInTransaction(self: *CaLayerTree, root: Obj, w_pt: f64, h_pt: f64, scale: f64, bg: [4]f32) !void {
        if (self.container != null and self.root_host != root) {
            surface.removeLayer(&self.container);
            self.container_w = 0;
            self.container_h = 0;
            self.container_bg = .{ -1, -1, -1, -1 };
            // Detach cached nodes so they reattach to new container.
            for (self.active.items) |*n| n.parent_layer = null;
            for (self.idle.items) |*n| n.parent_layer = null;
        }
        if (self.container == null) {
            const c = try surface.makeTypedLayer("CALayer");
            send(void, c, "setZPosition:", .{self.z_pos});
            send(void, c, "setPosition:", .{surface.CGPoint{ .x = 0, .y = 0 }});
            send(void, c, "setAllowsGroupOpacity:", .{false});
            // Guarantee top-left flipped coordinates for all descendants regardless of root orientation.
            const root_flipped = surface.layerFlipped(root);
            if (!root_flipped) send(void, c, "setGeometryFlipped:", .{true});
            // Theme backgrounds stay detached until mounted inside a wave.
            if (root != null) send(void, root, "addSublayer:", .{c});
            self.container = c;
            self.root_host = root;
            self.visible = true;
        }
        if (!self.visible) {
            send(void, self.container, "setHidden:", .{false});
            self.visible = true;
        }
        if (self.container_w != w_pt or self.container_h != h_pt) {
            send(void, self.container, "setBounds:", .{surface.CGRect{
                .origin = .{ .x = 0, .y = 0 },
                .size = .{ .width = w_pt, .height = h_pt },
            }});
            send(void, self.container, "setContentsScale:", .{scale});
            self.container_w = w_pt;
            self.container_h = h_pt;
        }
        const want_bg: [4]f32 = if (self.is_overlay) .{ 0, 0, 0, 0 } else bg;
        if (!eqlVec4(self.container_bg, want_bg)) {
            const col = surface.cgColorSRGB(want_bg);
            defer if (col != null) surface.CGColorRelease(col);
            send(void, self.container, "setBackgroundColor:", .{col});
            send(void, self.container, "setOpaque:", .{!self.is_overlay and want_bg[3] >= 0.9999});
            self.container_bg = want_bg;
        }
    }

    fn uniqueKey(self: *CaLayerTree, base_key: u64) !u64 {
        const gop = try self.occ_counts.getOrPut(alloc, base_key);
        const occ: u32 = if (gop.found_existing) blk: {
            gop.value_ptr.* += 1;
            break :blk gop.value_ptr.*;
        } else blk: {
            gop.value_ptr.* = 0;
            break :blk 0;
        };
        if (occ == 0) return base_key;
        return std.hash.Wyhash.hash(base_key, std.mem.asBytes(&occ));
    }

    const ClipContext = struct {
        key: ClipKey = .{},
        node_idx: u32 = root_parent,
        ox_px: f64 = 0,
        oy_px: f64 = 0,

        fn safelyEncloses(self: ClipContext, item_rect: Rect) bool {
            if (self.key.isNone() or self.key.mask_handle != 0) return false;
            if (self.key.has_scissor and !rectContainedInBox(item_rect, self.key.scissor)) return false;
            if (self.key.has_round) {
                const cl = Rect{
                    @as(f32, @floatFromInt(self.key.round_rect[0])) / 16.0,
                    @as(f32, @floatFromInt(self.key.round_rect[1])) / 16.0,
                    @as(f32, @floatFromInt(self.key.round_rect[2])) / 16.0,
                    @as(f32, @floatFromInt(self.key.round_rect[3])) / 16.0,
                };
                const rad = Rect{
                    @as(f32, @floatFromInt(self.key.round_radii[0])) / 16.0,
                    @as(f32, @floatFromInt(self.key.round_radii[1])) / 16.0,
                    @as(f32, @floatFromInt(self.key.round_radii[2])) / 16.0,
                    @as(f32, @floatFromInt(self.key.round_radii[3])) / 16.0,
                };
                if (!rectContainedInSafeRounded(item_rect, cl, rad)) return false;
            }
            return true;
        }
    };

    fn ensureClipContext(
        self: *CaLayerTree,
        cur: *ClipContext,
        item_rect: Rect,
        want: ClipKey,
        scale: f64,
        order_counter: *usize,
        lookup: ResourceLookup,
        image_cache: *ImageSurfaceCache,
        frame: u64,
        pool: *surface.SurfacePool,
    ) !void {
        if (std.meta.eql(cur.key, want)) return;
        // Sticky enclosing clip: if an item needs no clip of its own and sits strictly inside
        // the currently active clip container's safe interior, keep the container active so we
        // don't fragment a viewport/panel into dozens of duplicate clip layers.
        if (want.isNone() and cur.safelyEncloses(item_rect)) return;
        cur.key = want;
        if (want.isNone()) {
            cur.node_idx = root_parent;
            cur.ox_px = 0;
            cur.oy_px = 0;
            return;
        }
        var parent: u32 = root_parent;
        var ox: f64 = 0;
        var oy: f64 = 0;

        if (want.has_scissor) {
            const sc = want.scissor;
            const x_px: f64 = @floatFromInt(sc.left);
            const y_px: f64 = @floatFromInt(sc.top);
            const w_px: f64 = @floatFromInt(@max(0, sc.right - sc.left));
            const h_px: f64 = @floatFromInt(@max(0, sc.bottom - sc.top));
            // A row's clip moves with its contents. Match its extent here and
            // apply the actual position every frame. Children have their own
            // content keys so a newly visible clip never renumbers them.
            const extent = [2]i32{ sc.right - sc.left, sc.bottom - sc.top };
            const k = try self.uniqueKey(std.hash.Wyhash.hash(0xc119_5c15, std.mem.asBytes(&extent)));
            const idx: u32 = @intCast(self.desired.items.len);
            try self.desired.append(alloc, .{
                .class = .clip,
                .parent_idx = parent,
                .stable_key = k,
                .z_pos = @floatFromInt(order_counter.*),
                .pos = .{ .x = (x_px - ox) / scale, .y = (y_px - oy) / scale },
                .bounds = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = w_px / scale, .height = h_px / scale } },
                .masks_to_bounds = true,
            });
            order_counter.* += 1;
            parent = idx;
            ox = x_px;
            oy = y_px;
        }

        if (want.has_round) {
            const x_px: f64 = @as(f64, @floatFromInt(want.round_rect[0])) / 16.0;
            const y_px: f64 = @as(f64, @floatFromInt(want.round_rect[1])) / 16.0;
            const w_px: f64 = @as(f64, @floatFromInt(want.round_rect[2])) / 16.0;
            const h_px: f64 = @as(f64, @floatFromInt(want.round_rect[3])) / 16.0;
            const rad = Rect{
                @as(f32, @floatFromInt(want.round_radii[0])) / 16.0,
                @as(f32, @floatFromInt(want.round_radii[1])) / 16.0,
                @as(f32, @floatFromInt(want.round_radii[2])) / 16.0,
                @as(f32, @floatFromInt(want.round_radii[3])) / 16.0,
            };
            const ci = analyzeCorners(rad);
            var h = std.hash.Wyhash.init(0xc119_700d);
            h.update(std.mem.asBytes(want.round_rect[2..4]));
            h.update(std.mem.asBytes(&want.round_radii));
            const k = try self.uniqueKey(h.final());
            const idx: u32 = @intCast(self.desired.items.len);
            try self.desired.append(alloc, .{
                .class = .clip,
                .parent_idx = parent,
                .stable_key = k,
                .z_pos = @floatFromInt(order_counter.*),
                .pos = .{ .x = (x_px - ox) / scale, .y = (y_px - oy) / scale },
                .bounds = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = w_px / scale, .height = h_px / scale } },
                .corner_r = @as(f64, ci.radius) / scale,
                .corner_cont = ci.continuous,
                .masked_corners = ci.mask,
                .masks_to_bounds = true,
            });
            order_counter.* += 1;
            parent = idx;
            ox = x_px;
            oy = y_px;
        }

        if (want.mask_handle != 0) {
            const info = lookup.texture(want.mask_handle);
            if (try image_cache.surfaceFor(want.mask_handle, info, frame, pool)) |entry| {
                try self.used_image_keys.append(alloc, want.mask_handle);
                const x_px: f64 = @as(f64, @floatFromInt(want.mask_rect[0])) / 16.0;
                const y_px: f64 = @as(f64, @floatFromInt(want.mask_rect[1])) / 16.0;
                const w_px: f64 = @as(f64, @floatFromInt(want.mask_rect[2])) / 16.0;
                const h_px: f64 = @as(f64, @floatFromInt(want.mask_rect[3])) / 16.0;
                var h = std.hash.Wyhash.init(0xc119_a540);
                h.update(std.mem.asBytes(&want.mask_handle));
                h.update(std.mem.asBytes(want.mask_rect[2..4]));
                const k = try self.uniqueKey(h.final());
                const idx: u32 = @intCast(self.desired.items.len);
                try self.desired.append(alloc, .{
                    .class = .clip,
                    .parent_idx = parent,
                    .stable_key = k,
                    .z_pos = @floatFromInt(order_counter.*),
                    .pos = .{ .x = (x_px - ox) / scale, .y = (y_px - oy) / scale },
                    .bounds = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = w_px / scale, .height = h_px / scale } },
                    .masks_to_bounds = true,
                    .clip_mask_surf = entry.surf,
                    .clip_mask_pos = .{ .x = 0, .y = 0 },
                    .clip_mask_bounds = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = w_px / scale, .height = h_px / scale } },
                    .contents_scale = scale,
                });
                order_counter.* += 1;
                parent = idx;
                ox = x_px;
                oy = y_px;
            }
        }

        cur.node_idx = parent;
        cur.ox_px = ox;
        cur.oy_px = oy;
    }

    fn computeTransform3D(inst: *const Instance, ox_px: f64, oy_px: f64, scale: f64) surface.CATransform3D {
        const q = inst.rect;
        const t0 = inst.transform0;
        const t1 = inst.transform1;
        const t2 = inst.transform2;
        const qx: f64 = q[0];
        const qy: f64 = q[1];
        const w2: f64 = 1.0 - 2.0 * @as(f64, t2[2]);
        const ox_pt = ox_px / scale;
        const oy_pt = oy_px / scale;
        const m14: f64 = @as(f64, t2[0]) * scale;
        const m24: f64 = @as(f64, t2[1]) * scale;
        const m44: f64 = @as(f64, t2[0]) * qx + @as(f64, t2[1]) * qy + w2;
        const tx_pt = (@as(f64, t0[0]) * qx + @as(f64, t0[1]) * qy + @as(f64, t0[2])) / scale;
        const ty_pt = (@as(f64, t1[0]) * qx + @as(f64, t1[1]) * qy + @as(f64, t1[2])) / scale;
        return .{
            .m11 = @as(f64, t0[0]) - ox_pt * m14,
            .m12 = @as(f64, t1[0]) - oy_pt * m14,
            .m14 = m14,
            .m21 = @as(f64, t0[1]) - ox_pt * m24,
            .m22 = @as(f64, t1[1]) - oy_pt * m24,
            .m24 = m24,
            .m41 = tx_pt - ox_pt * m44,
            .m42 = ty_pt - oy_pt * m44,
            .m44 = m44,
        };
    }

    fn appendGradientStops(
        self: *CaLayerTree,
        inst: *const Instance,
        list: *const List,
        modulate: ?[4]f32,
    ) !struct { start: u32, len: u32, kind: GradKind, sig: u64 } {
        const mode = inst.params[2];
        const start: u32 = @intCast(self.grad_stops.items.len);
        const mod = modulate orelse [4]f32{ 1, 1, 1, 1 };
        const mulMod = struct {
            inline fn f(c: [4]f32, m: [4]f32) [4]f32 {
                return .{ c[0] * m[0], c[1] * m[1], c[2] * m[2], c[3] * m[3] };
            }
        }.f;

        var kind: GradKind = .axial;
        if (mode >= 5.5 and mode < 7.5) {
            kind = .conic;
        } else if (mode >= 7.5) {
            kind = .radial;
        }

        const is_oklab = (mode >= 1.5 and mode < 2.5) or (mode >= 4.5 and mode < 5.5) or
            (mode >= 6.5 and mode < 7.5) or mode >= 8.5;

        if (mode < 3.5) {
            // 2-stop linear gradient (mode 1 sRGB, mode 2 Oklab)
            if (!is_oklab) {
                try self.grad_stops.append(alloc, .{ .color = mulMod(inst.color, mod), .at = 0.0 });
                try self.grad_stops.append(alloc, .{ .color = mulMod(inst.color2, mod), .at = 1.0 });
            } else {
                const la = srgbToOklab(.{ inst.color[0], inst.color[1], inst.color[2] });
                const lb = srgbToOklab(.{ inst.color2[0], inst.color2[1], inst.color2[2] });
                const steps: usize = 8;
                for (0..steps + 1) |k| {
                    const t = @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(steps));
                    try self.grad_stops.append(alloc, .{ .color = mulMod(mixOklabStraight(inst.color, la, inst.color2, lb, t), mod), .at = t });
                }
            }
        } else {
            const stops = stopsFor(list, inst);
            if (stops.len == 0) {
                try self.grad_stops.append(alloc, .{ .color = .{ 0, 0, 0, 0 }, .at = 0.0 });
                try self.grad_stops.append(alloc, .{ .color = .{ 0, 0, 0, 0 }, .at = 1.0 });
            } else if (!is_oklab or stops.len == 1) {
                var prev_at: f32 = 0.0;
                for (stops) |st| {
                    const at = @max(prev_at, std.math.clamp(st.at, 0.0, 1.0));
                    prev_at = at;
                    try self.grad_stops.append(alloc, .{ .color = mulMod(st.color, mod), .at = at });
                }
                if (stops.len == 1) {
                    try self.grad_stops.append(alloc, .{ .color = mulMod(stops[0].color, mod), .at = 1.0 });
                }
            } else {
                // Multi-stop Oklab: subdivide each interval with 2 intermediate Oklab-evaluated stops.
                var prev = stops[0];
                var prev_at = std.math.clamp(prev.at, 0.0, 1.0);
                try self.grad_stops.append(alloc, .{ .color = mulMod(prev.color, mod), .at = prev_at });
                for (stops[1..]) |next| {
                    const next_at = @max(prev_at, std.math.clamp(next.at, 0.0, 1.0));
                    const span = next_at - prev_at;
                    if (span > 0.04) {
                        inline for ([_]f32{ 1.0 / 3.0, 2.0 / 3.0 }) |u| {
                            const c = mixOklabStraight(prev.color, prev.spare, next.color, next.spare, u);
                            try self.grad_stops.append(alloc, .{ .color = mulMod(c, mod), .at = prev_at + span * u });
                        }
                    }
                    try self.grad_stops.append(alloc, .{ .color = mulMod(next.color, mod), .at = next_at });
                    prev = next;
                    prev_at = next_at;
                }
            }
        }
        if (kind == .conic) {
            projectConicStops(self.grad_stops.items[start..], inst.rect[2], inst.rect[3], inst.grad[2]);
        }
        const len: u32 = @intCast(self.grad_stops.items.len - start);
        var h = std.hash.Wyhash.init(0x67ad_5709);
        h.update(std.mem.asBytes(&kind));
        h.update(std.mem.sliceAsBytes(self.grad_stops.items[start..][0..len]));
        return .{ .start = start, .len = len, .kind = kind, .sig = h.final() };
    }

    fn computeGradPoints(inst: *const Instance, kind: GradKind) struct { start: surface.CGPoint, end: surface.CGPoint } {
        const q = inst.rect;
        const g = inst.grad;
        const inv_w: f64 = 1.0 / @max(@as(f64, q[2]), 1e-4);
        const inv_h: f64 = 1.0 / @max(@as(f64, q[3]), 1e-4);
        return switch (kind) {
            .axial => .{
                .start = .{ .x = (@as(f64, g[0]) - q[0]) * inv_w, .y = (@as(f64, g[1]) - q[1]) * inv_h },
                .end = .{ .x = (@as(f64, g[2]) - q[0]) * inv_w, .y = (@as(f64, g[3]) - q[1]) * inv_h },
            },
            .radial => blk: {
                const cx = (@as(f64, g[0]) - q[0]) * inv_w;
                const cy = (@as(f64, g[1]) - q[1]) * inv_h;
                const rad = @max(@as(f64, g[2]), 1e-3);
                break :blk .{
                    .start = .{ .x = cx, .y = cy },
                    .end = .{ .x = cx + rad * inv_w, .y = cy + rad * inv_h },
                };
            },
            .conic => blk: {
                const cx = (@as(f64, g[0]) - q[0]) * inv_w;
                const cy = (@as(f64, g[1]) - q[1]) * inv_h;
                const ang: f64 = g[2];
                const reach = @max(@as(f64, q[2]), @as(f64, q[3])) * 0.5;
                break :blk .{
                    .start = .{ .x = cx, .y = cy },
                    .end = .{
                        .x = cx + @sin(ang) * reach * inv_w,
                        .y = cy - @cos(ang) * reach * inv_h,
                    },
                };
            },
        };
    }

    fn emitLiquidButtonNode(
        self: *CaLayerTree,
        inst: *const Instance,
        batch: *const Batch,
        list: *const List,
        clip_ctx: ClipContext,
        scale: f64,
        order_counter: *usize,
        lookup: ResourceLookup,
        text_cache: *TextSurfaceCache,
        frame: u64,
        pool: *surface.SurfacePool,
    ) !void {
        const q = inst.rect;
        if (q[2] <= 0.01 or q[3] <= 0.01 or inst.params[3] <= 0.0001) return;
        const transformed = inst.transform0[3] >= 0.5;
        const min_x: i32 = @intFromFloat(@floor(q[0] - 1.0));
        const min_y: i32 = @intFromFloat(@floor(q[1] - 1.0));
        const max_x: i32 = @intFromFloat(@ceil(q[0] + q[2] + 1.0));
        const max_y: i32 = @intFromFloat(@ceil(q[1] + q[3] + 1.0));
        const w: u32 = @intCast(@max(1, max_x - min_x));
        const h: u32 = @intCast(@max(1, max_y - min_y));
        if (@as(u64, w) * h > 512 * 1024) return;

        var xform_inst = inst.*;
        xform_inst.rect[0] = @floatFromInt(min_x);
        xform_inst.rect[1] = @floatFromInt(min_y);
        const xform = if (transformed) computeTransform3D(&xform_inst, clip_ctx.ox_px, clip_ctx.oy_px, scale) else surface.CATransform3D{};

        // Shift into local sprite origin so scrolling/moving buttons reuse cached IOSurfaces.
        var local_inst = inst.*;
        local_inst.rect[0] = q[0] - @as(f32, @floatFromInt(min_x));
        local_inst.rect[1] = q[1] - @as(f32, @floatFromInt(min_y));
        local_inst.params[3] = 1.0;

        var kh = std.hash.Wyhash.init(0x11c0_b770);
        kh.update(std.mem.asBytes(&w));
        kh.update(std.mem.asBytes(&h));
        kh.update(std.mem.asBytes(&local_inst.rect));
        kh.update(std.mem.asBytes(&local_inst.radii));
        kh.update(std.mem.asBytes(&local_inst.inner));
        kh.update(std.mem.asBytes(&local_inst.color));
        kh.update(std.mem.asBytes(&local_inst.color2));
        kh.update(std.mem.asBytes(&local_inst.border));
        kh.update(std.mem.asBytes(&local_inst.grad));
        kh.update(std.mem.asBytes(&local_inst.uv));
        kh.update(std.mem.asBytes(&local_inst.params[1]));
        kh.update(std.mem.asBytes(&local_inst.params[2]));
        kh.update(std.mem.asBytes(&local_inst.transform2[3]));
        const skey = kh.final();
        const cs = try text_cache.getOrRasterizeSprite(skey, 0, 0, w, h, local_inst, batch.*, list, lookup, frame, pool);
        try self.used_text_keys.append(alloc, skey);

        const pos = if (transformed) surface.CGPoint{ .x = 0, .y = 0 } else surface.CGPoint{
            .x = (@as(f64, @floatFromInt(min_x)) - clip_ctx.ox_px) / scale,
            .y = (@as(f64, @floatFromInt(min_y)) - clip_ctx.oy_px) / scale,
        };
        const bounds_rect = surface.CGRect{
            .origin = .{ .x = 0, .y = 0 },
            .size = .{ .width = @as(f64, @floatFromInt(w)) / scale, .height = @as(f64, @floatFromInt(h)) / scale },
        };
        try self.desired.append(alloc, .{
            .class = .plain,
            .parent_idx = clip_ctx.node_idx,
            .stable_key = try self.uniqueKey(skey),
            .z_pos = @floatFromInt(order_counter.*),
            .pos = pos,
            .bounds = bounds_rect,
            .has_transform = transformed,
            .transform = xform,
            .opacity = inst.params[3],
            .contents_surf = cs.surf,
            .contents_rect = .{
                .origin = .{ .x = 0, .y = 0 },
                .size = .{
                    .width = @as(f64, @floatFromInt(w)) / @as(f64, @floatFromInt(cs.sw)),
                    .height = @as(f64, @floatFromInt(h)) / @as(f64, @floatFromInt(cs.sh)),
                },
            },
            .contents_scale = scale,
        });
        order_counter.* += 1;
    }

    fn emitBoxNode(
        self: *CaLayerTree,
        inst: *const Instance,
        batch: *const Batch,
        list: *const List,
        clip_ctx: ClipContext,
        scale: f64,
        order_counter: *usize,
        lookup: ResourceLookup,
        text_cache: *TextSurfaceCache,
        frame: u64,
        pool: *surface.SurfacePool,
    ) !void {
        const q = inst.rect;
        if (q[2] <= 0.01 or q[3] <= 0.01 or inst.params[3] <= 0.0001) return;
        const widths = inst.uv;
        const has_border = (widths[0] > 0 or widths[1] > 0 or widths[2] > 0 or widths[3] > 0) and inst.border[3] > 0.0001;
        const grad_border = inst.params[1] > 1.5;
        const dashed = (inst.params[1] - (if (grad_border) @as(f32, 2.0) else 0.0)) > 0.5;
        const mode = inst.params[2];
        const has_grad = mode >= 0.5;
        const has_fill = (if (grad_border) inst.color[3] > 0.0001 else (has_grad or inst.color[3] > 0.0001));
        if (!has_fill and !has_border) return;

        const transformed = inst.transform0[3] >= 0.5;
        const pos = if (transformed) surface.CGPoint{ .x = 0, .y = 0 } else surface.CGPoint{
            .x = (@as(f64, q[0]) - clip_ctx.ox_px) / scale,
            .y = (@as(f64, q[1]) - clip_ctx.oy_px) / scale,
        };
        const bounds_rect = surface.CGRect{
            .origin = .{ .x = 0, .y = 0 },
            .size = .{ .width = @as(f64, q[2]) / scale, .height = @as(f64, q[3]) / scale },
        };
        const xform = if (transformed) computeTransform3D(inst, clip_ctx.ox_px, clip_ctx.oy_px, scale) else surface.CATransform3D{};
        const ci = analyzeCorners(inst.radii);
        const uniform_border = has_border and @abs(widths[0] - widths[1]) <= 0.05 and
            @abs(widths[0] - widths[2]) <= 0.05 and @abs(widths[0] - widths[3]) <= 0.05;

        // Mode 3 (repeating stripe): rare pattern -> cache into a small IOSurface sprite.
        if (mode >= 2.5 and mode < 3.5 and !grad_border) {
            const min_x: i32 = @intFromFloat(@floor(q[0]));
            const min_y: i32 = @intFromFloat(@floor(q[1]));
            const max_x: i32 = @intFromFloat(@ceil(q[0] + q[2]));
            const max_y: i32 = @intFromFloat(@ceil(q[1] + q[3]));
            const w: u32 = @intCast(@max(1, max_x - min_x));
            const h: u32 = @intCast(@max(1, max_y - min_y));
            if (@as(u64, w) * h <= 512 * 1024) {
                var kh = std.hash.Wyhash.init(0x5771_9e03);
                kh.update(std.mem.asBytes(&w));
                kh.update(std.mem.asBytes(&h));
                kh.update(std.mem.asBytes(&inst.color));
                kh.update(std.mem.asBytes(&inst.color2));
                kh.update(std.mem.asBytes(&inst.grad));
                kh.update(std.mem.asBytes(&inst.radii));
                const skey = kh.final();
                const cs = try text_cache.getOrRasterizeSprite(skey, min_x, min_y, w, h, inst.*, batch.*, list, lookup, frame, pool);
                try self.used_text_keys.append(alloc, skey);
                try self.desired.append(alloc, .{
                    .class = .plain,
                    .parent_idx = clip_ctx.node_idx,
                    .stable_key = try self.uniqueKey(skey),
                    .z_pos = @floatFromInt(order_counter.*),
                    .pos = if (transformed) surface.CGPoint{ .x = 0, .y = 0 } else surface.CGPoint{ .x = (@as(f64, @floatFromInt(min_x)) - clip_ctx.ox_px) / scale, .y = (@as(f64, @floatFromInt(min_y)) - clip_ctx.oy_px) / scale },
                    .bounds = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = @as(f64, @floatFromInt(w)) / scale, .height = @as(f64, @floatFromInt(h)) / scale } },
                    .has_transform = transformed,
                    .transform = xform,
                    .opacity = inst.params[3],
                    .contents_surf = cs.surf,
                    .contents_rect = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = @as(f64, @floatFromInt(w)) / @as(f64, @floatFromInt(cs.sw)), .height = @as(f64, @floatFromInt(h)) / @as(f64, @floatFromInt(cs.sh)) } },
                    .contents_scale = scale,
                });
                order_counter.* += 1;
                return;
            }
        }

        // Fast native path 1: Solid box + optional uniform solid border (90%+ of all boxes!)
        if ((!has_grad or grad_border) and ci.uniform_or_masked and !dashed and (!has_border or (uniform_border and !grad_border))) {
            var kh = std.hash.Wyhash.init(0x60ca_b001);
            const qw = quant16(q[2]);
            const qh = quant16(q[3]);
            kh.update(std.mem.asBytes(&qw));
            kh.update(std.mem.asBytes(&qh));
            kh.update(std.mem.asBytes(inst.color[0..3]));
            kh.update(std.mem.asBytes(inst.border[0..3]));
            kh.update(std.mem.asBytes(&inst.radii));
            kh.update(std.mem.asBytes(&widths[0]));
            try self.desired.append(alloc, .{
                .class = .plain,
                .parent_idx = clip_ctx.node_idx,
                .stable_key = try self.uniqueKey(kh.final()),
                .z_pos = @floatFromInt(order_counter.*),
                .pos = pos,
                .bounds = bounds_rect,
                .has_transform = transformed,
                .transform = xform,
                .opacity = inst.params[3],
                .bg_rgba = inst.color,
                .border_rgba = if (has_border) inst.border else .{ 0, 0, 0, 0 },
                .border_w = if (has_border) @as(f64, widths[0]) / scale else 0,
                .corner_r = @as(f64, ci.radius) / scale,
                .corner_cont = ci.continuous,
                .masked_corners = ci.mask,
            });
            order_counter.* += 1;
            return;
        }

        // Fast native path 2: Gradient fill (axial / radial / conic) + optional uniform solid border
        if (has_grad and !grad_border and ci.uniform_or_masked and (!has_border or (uniform_border and !dashed))) {
            const ginfo = try self.appendGradientStops(inst, list, null);
            const pts = computeGradPoints(inst, ginfo.kind);
            var sig_h = std.hash.Wyhash.init(ginfo.sig);
            sig_h.update(std.mem.asBytes(&pts));
            const full_sig = sig_h.final();

            var kh = std.hash.Wyhash.init(0x60ca_97ad);
            const qw = quant16(q[2]);
            const qh = quant16(q[3]);
            kh.update(std.mem.asBytes(&qw));
            kh.update(std.mem.asBytes(&qh));
            kh.update(std.mem.asBytes(&ginfo.kind));
            kh.update(std.mem.asBytes(&pts));
            kh.update(std.mem.asBytes(&inst.radii));
            try self.desired.append(alloc, .{
                .class = .gradient,
                .parent_idx = clip_ctx.node_idx,
                .stable_key = try self.uniqueKey(kh.final()),
                .z_pos = @floatFromInt(order_counter.*),
                .pos = pos,
                .bounds = bounds_rect,
                .has_transform = transformed,
                .transform = xform,
                .opacity = inst.params[3],
                .border_rgba = if (has_border) inst.border else .{ 0, 0, 0, 0 },
                .border_w = if (has_border) @as(f64, widths[0]) / scale else 0,
                .corner_r = @as(f64, ci.radius) / scale,
                .corner_cont = ci.continuous,
                .masked_corners = ci.mask,
                .grad_kind = ginfo.kind,
                .grad_start = pts.start,
                .grad_end = pts.end,
                .grad_stop_start = ginfo.start,
                .grad_stop_len = ginfo.len,
                .grad_sig = full_sig,
            });
            order_counter.* += 1;
            return;
        }

        // General path: emit fill first (if any), then border (asymmetric / dashed / gradient-border / custom-radii)!
        if (has_fill) {
            if (has_grad and !grad_border) {
                const ginfo = try self.appendGradientStops(inst, list, null);
                const pts = computeGradPoints(inst, ginfo.kind);
                var sig_h = std.hash.Wyhash.init(ginfo.sig);
                sig_h.update(std.mem.asBytes(&pts));
                const full_sig = sig_h.final();
                var kh = std.hash.Wyhash.init(0x60ca_97af);
                kh.update(std.mem.asBytes(&full_sig));
                try self.desired.append(alloc, .{
                    .class = .gradient,
                    .parent_idx = clip_ctx.node_idx,
                    .stable_key = try self.uniqueKey(kh.final()),
                    .z_pos = @floatFromInt(order_counter.*),
                    .pos = pos,
                    .bounds = bounds_rect,
                    .has_transform = transformed,
                    .transform = xform,
                    .opacity = inst.params[3],
                    .corner_r = @as(f64, ci.radius) / scale,
                    .corner_cont = ci.continuous,
                    .masked_corners = ci.mask,
                    .grad_kind = ginfo.kind,
                    .grad_start = pts.start,
                    .grad_end = pts.end,
                    .grad_stop_start = ginfo.start,
                    .grad_stop_len = ginfo.len,
                    .grad_sig = full_sig,
                });
                order_counter.* += 1;
            } else if (ci.uniform_or_masked) {
                var kh = std.hash.Wyhash.init(0x60ca_f111);
                const qw = quant16(q[2]);
                const qh = quant16(q[3]);
                kh.update(std.mem.asBytes(&qw));
                kh.update(std.mem.asBytes(&qh));
                kh.update(std.mem.asBytes(&inst.color));
                try self.desired.append(alloc, .{
                    .class = .plain,
                    .parent_idx = clip_ctx.node_idx,
                    .stable_key = try self.uniqueKey(kh.final()),
                    .z_pos = @floatFromInt(order_counter.*),
                    .pos = pos,
                    .bounds = bounds_rect,
                    .has_transform = transformed,
                    .transform = xform,
                    .opacity = inst.params[3],
                    .bg_rgba = inst.color,
                    .corner_r = @as(f64, ci.radius) / scale,
                    .corner_cont = ci.continuous,
                    .masked_corners = ci.mask,
                });
                order_counter.* += 1;
            } else {
                // Non-uniform per-corner radii solid fill -> CAShapeLayer
                const r_pt = [4]f64{
                    @as(f64, ci.radii_abs[0]) / scale,
                    @as(f64, ci.radii_abs[1]) / scale,
                    @as(f64, ci.radii_abs[2]) / scale,
                    @as(f64, ci.radii_abs[3]) / scale,
                };
                var sh = std.hash.Wyhash.init(0x54a9_f111);
                sh.update(std.mem.asBytes(&bounds_rect.size));
                sh.update(std.mem.asBytes(&r_pt));
                sh.update(std.mem.asBytes(&inst.color));
                const ssig = sh.final();
                try self.desired.append(alloc, .{
                    .class = .shape,
                    .parent_idx = clip_ctx.node_idx,
                    .stable_key = try self.uniqueKey(ssig),
                    .z_pos = @floatFromInt(order_counter.*),
                    .pos = pos,
                    .bounds = bounds_rect,
                    .has_transform = transformed,
                    .transform = xform,
                    .opacity = inst.params[3],
                    .shape_fill_rgba = inst.color,
                    .shape_radii = r_pt,
                    .shape_sig = ssig,
                });
                order_counter.* += 1;
            }
        }

        if (!has_border) return;

        // Gradient border (optical sheen / conic marquee ring): CAGradientLayer masked by stroked CAShapeLayer!
        if (grad_border) {
            const bw_px = @max(@max(widths[0], widths[1]), @max(widths[2], widths[3]));
            const ginfo = try self.appendGradientStops(inst, list, inst.border);
            const pts = computeGradPoints(inst, ginfo.kind);
            const r_pt = [4]f64{
                @as(f64, ci.radii_abs[0]) / scale,
                @as(f64, ci.radii_abs[1]) / scale,
                @as(f64, ci.radii_abs[2]) / scale,
                @as(f64, ci.radii_abs[3]) / scale,
            };
            var sig_h = std.hash.Wyhash.init(ginfo.sig);
            sig_h.update(std.mem.asBytes(&pts));
            sig_h.update(std.mem.asBytes(&bounds_rect.size));
            sig_h.update(std.mem.asBytes(&r_pt));
            sig_h.update(std.mem.asBytes(&bw_px));
            const full_sig = sig_h.final();
            var kh = std.hash.Wyhash.init(0x60ca_9b0d);
            kh.update(std.mem.asBytes(&full_sig));
            try self.desired.append(alloc, .{
                .class = .gradient,
                .parent_idx = clip_ctx.node_idx,
                .stable_key = try self.uniqueKey(kh.final()),
                .z_pos = @floatFromInt(order_counter.*),
                .pos = pos,
                .bounds = bounds_rect,
                .has_transform = transformed,
                .transform = xform,
                .opacity = inst.params[3],
                .grad_kind = ginfo.kind,
                .grad_start = pts.start,
                .grad_end = pts.end,
                .grad_stop_start = ginfo.start,
                .grad_stop_len = ginfo.len,
                .grad_sig = full_sig,
                .grad_stroke_mask = true,
                .grad_stroke_w = @as(f64, bw_px) / scale,
                .grad_stroke_radii = r_pt,
            });
            order_counter.* += 1;
            return;
        }

        // Dashed or custom-radii uniform border -> CAShapeLayer
        if (dashed or (uniform_border and !ci.uniform_or_masked)) {
            const bw_pt = @as(f64, @max(@max(widths[0], widths[1]), @max(widths[2], widths[3]))) / scale;
            const r_pt = [4]f64{
                @as(f64, ci.radii_abs[0]) / scale,
                @as(f64, ci.radii_abs[1]) / scale,
                @as(f64, ci.radii_abs[2]) / scale,
                @as(f64, ci.radii_abs[3]) / scale,
            };
            var sh = std.hash.Wyhash.init(0x54a9_b0d0);
            sh.update(std.mem.asBytes(&bounds_rect.size));
            sh.update(std.mem.asBytes(&r_pt));
            sh.update(std.mem.asBytes(&bw_pt));
            sh.update(std.mem.asBytes(&dashed));
            sh.update(std.mem.asBytes(&inst.border));
            const ssig = sh.final();
            try self.desired.append(alloc, .{
                .class = .shape,
                .parent_idx = clip_ctx.node_idx,
                .stable_key = try self.uniqueKey(ssig),
                .z_pos = @floatFromInt(order_counter.*),
                .pos = pos,
                .bounds = bounds_rect,
                .has_transform = transformed,
                .transform = xform,
                .opacity = inst.params[3],
                .shape_stroke_rgba = inst.border,
                .shape_line_w = bw_pt,
                .shape_dashed = dashed,
                .shape_dash_len = bw_pt * 3.0,
                .shape_radii = r_pt,
                .shape_sig = ssig,
            });
            order_counter.* += 1;
            return;
        }

        // Asymmetric solid borders (top/right/bottom/left strips — e.g. 1px divider or left accent bar)
        const edges = [4]struct { w: f32, r: Rect }{
            .{ .w = widths[0], .r = .{ q[0], q[1], q[2], widths[0] } }, // top
            .{ .w = widths[1], .r = .{ q[0] + q[2] - widths[1], q[1], widths[1], q[3] } }, // right
            .{ .w = widths[2], .r = .{ q[0], q[1] + q[3] - widths[2], q[2], widths[2] } }, // bottom
            .{ .w = widths[3], .r = .{ q[0], q[1], widths[3], q[3] } }, // left
        };
        for (edges, 0..) |e, ei| {
            if (e.w <= 0.01 or e.r[2] <= 0.01 or e.r[3] <= 0.01) continue;
            var kh = std.hash.Wyhash.init(0x60ca_ed90 + ei);
            const ew = quant16(e.r[2]);
            const eh = quant16(e.r[3]);
            kh.update(std.mem.asBytes(&ew));
            kh.update(std.mem.asBytes(&eh));
            kh.update(std.mem.asBytes(&inst.border));
            const e_inst_xform = if (transformed) blk: {
                var tmp = inst.*;
                tmp.rect = e.r;
                break :blk computeTransform3D(&tmp, clip_ctx.ox_px, clip_ctx.oy_px, scale);
            } else surface.CATransform3D{};
            try self.desired.append(alloc, .{
                .class = .plain,
                .parent_idx = clip_ctx.node_idx,
                .stable_key = try self.uniqueKey(kh.final()),
                .z_pos = @floatFromInt(order_counter.*),
                .pos = if (transformed) surface.CGPoint{ .x = 0, .y = 0 } else surface.CGPoint{
                    .x = (@as(f64, e.r[0]) - clip_ctx.ox_px) / scale,
                    .y = (@as(f64, e.r[1]) - clip_ctx.oy_px) / scale,
                },
                .bounds = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = @as(f64, e.r[2]) / scale, .height = @as(f64, e.r[3]) / scale } },
                .has_transform = transformed,
                .transform = e_inst_xform,
                .opacity = inst.params[3],
                .bg_rgba = inst.border,
            });
            order_counter.* += 1;
        }
    }

    fn emitShadowNode(
        self: *CaLayerTree,
        inst: *const Instance,
        clip_ctx: ClipContext,
        scale: f64,
        order_counter: *usize,
    ) !void {
        const op = inst.color[3] * inst.params[3];
        if (op <= 0.0005 or inst.rect[2] <= 0.01 or inst.rect[3] <= 0.01) return;
        const is_inner = inst.params[1] > 0.5;
        const sigma_pt = @max(0.0, @as(f64, inst.params[2]) / scale);
        const transformed = inst.transform0[3] >= 0.5;
        const has_cutout = inst.uv[2] > 0.01 and inst.uv[3] > 0.01;
        const r_abs = [4]f64{
            @as(f64, @abs(inst.radii[0])) / scale,
            @as(f64, @abs(inst.radii[1])) / scale,
            @as(f64, @abs(inst.radii[2])) / scale,
            @as(f64, @abs(inst.radii[3])) / scale,
        };
        const cut_r = [4]f64{
            @as(f64, @abs(inst.inner[0])) / scale,
            @as(f64, @abs(inst.inner[1])) / scale,
            @as(f64, @abs(inst.inner[2])) / scale,
            @as(f64, @abs(inst.inner[3])) / scale,
        };

        if (is_inner) {
            const ci = analyzeCorners(inst.radii);
            const w_pt = @as(f64, inst.rect[2]) / scale;
            const h_pt = @as(f64, inst.rect[3]) / scale;
            const cut_rect = surface.CGRect{
                .origin = .{
                    .x = (@as(f64, inst.uv[0]) - inst.rect[0]) / scale,
                    .y = (@as(f64, inst.uv[1]) - inst.rect[1]) / scale,
                },
                .size = .{ .width = @as(f64, inst.uv[2]) / scale, .height = @as(f64, inst.uv[3]) / scale },
            };
            var sh = std.hash.Wyhash.init(0x54ad_1001);
            sh.update(std.mem.asBytes(&w_pt));
            sh.update(std.mem.asBytes(&h_pt));
            sh.update(std.mem.asBytes(&sigma_pt));
            sh.update(std.mem.asBytes(&cut_rect));
            sh.update(std.mem.asBytes(&cut_r));
            sh.update(std.mem.asBytes(&inst.color));
            const ssig = sh.final();
            try self.desired.append(alloc, .{
                .class = .plain,
                .parent_idx = clip_ctx.node_idx,
                .stable_key = try self.uniqueKey(ssig),
                .z_pos = @floatFromInt(order_counter.*),
                .pos = if (transformed) surface.CGPoint{ .x = 0, .y = 0 } else surface.CGPoint{
                    .x = (@as(f64, inst.rect[0]) - clip_ctx.ox_px) / scale,
                    .y = (@as(f64, inst.rect[1]) - clip_ctx.oy_px) / scale,
                },
                .bounds = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = w_pt, .height = h_pt } },
                .has_transform = transformed,
                .transform = if (transformed) computeTransform3D(inst, clip_ctx.ox_px, clip_ctx.oy_px, scale) else surface.CATransform3D{},
                .corner_r = @as(f64, ci.radius) / scale,
                .corner_cont = ci.continuous,
                .masked_corners = ci.mask,
                .masks_to_bounds = true,
                .is_shadow = true,
                .shadow_inner = true,
                .shadow_rgba = .{ inst.color[0], inst.color[1], inst.color[2], 1.0 },
                .shadow_opacity = std.math.clamp(op, 0.0, 1.0),
                .shadow_radius = sigma_pt,
                .shadow_has_cutout = has_cutout,
                .shadow_cut_rect = cut_rect,
                .shadow_cut_radii = cut_r,
                .shadow_sig = ssig,
            });
            order_counter.* += 1;
            return;
        }

        // Outer shadow: expand layer bounds by `pad` so both shadow blur & even-odd cutout mask stay strictly inside bounds.
        const pad_pt = @ceil(sigma_pt * 3.0 + 8.0);
        const pad_px = pad_pt * scale;
        const w_pt = @as(f64, inst.rect[2]) / scale;
        const h_pt = @as(f64, inst.rect[3]) / scale;
        const bounds_rect = surface.CGRect{
            .origin = .{ .x = 0, .y = 0 },
            .size = .{ .width = w_pt + 2.0 * pad_pt, .height = h_pt + 2.0 * pad_pt },
        };
        const shadow_rect = surface.CGRect{
            .origin = .{ .x = pad_pt, .y = pad_pt },
            .size = .{ .width = w_pt, .height = h_pt },
        };
        const cut_rect = surface.CGRect{
            .origin = .{
                .x = pad_pt + (@as(f64, inst.uv[0]) - inst.rect[0]) / scale,
                .y = pad_pt + (@as(f64, inst.uv[1]) - inst.rect[1]) / scale,
            },
            .size = .{ .width = @as(f64, inst.uv[2]) / scale, .height = @as(f64, inst.uv[3]) / scale },
        };

        var xform = surface.CATransform3D{};
        if (transformed) {
            var tmp = inst.*;
            tmp.rect[0] -= @floatCast(pad_px);
            tmp.rect[1] -= @floatCast(pad_px);
            tmp.rect[2] += @floatCast(2.0 * pad_px);
            tmp.rect[3] += @floatCast(2.0 * pad_px);
            xform = computeTransform3D(&tmp, clip_ctx.ox_px, clip_ctx.oy_px, scale);
        }

        var sh = std.hash.Wyhash.init(0x54ad_0001);
        sh.update(std.mem.asBytes(&bounds_rect.size));
        sh.update(std.mem.asBytes(&sigma_pt));
        sh.update(std.mem.asBytes(&r_abs));
        sh.update(std.mem.asBytes(&has_cutout));
        if (has_cutout) {
            sh.update(std.mem.asBytes(&cut_rect));
            sh.update(std.mem.asBytes(&cut_r));
        }
        sh.update(std.mem.asBytes(inst.color[0..3]));
        const ssig = sh.final();

        try self.desired.append(alloc, .{
            .class = .plain,
            .parent_idx = clip_ctx.node_idx,
            .stable_key = try self.uniqueKey(ssig),
            .z_pos = @floatFromInt(order_counter.*),
            .pos = if (transformed) surface.CGPoint{ .x = 0, .y = 0 } else surface.CGPoint{
                .x = (@as(f64, inst.rect[0]) - pad_px - clip_ctx.ox_px) / scale,
                .y = (@as(f64, inst.rect[1]) - pad_px - clip_ctx.oy_px) / scale,
            },
            .bounds = bounds_rect,
            .has_transform = transformed,
            .transform = xform,
            .is_shadow = true,
            .shadow_inner = false,
            .shadow_rgba = .{ inst.color[0], inst.color[1], inst.color[2], 1.0 },
            .shadow_opacity = std.math.clamp(op, 0.0, 1.0),
            .shadow_radius = sigma_pt,
            .shadow_rect = shadow_rect,
            .shadow_radii = r_abs,
            .shadow_has_cutout = has_cutout,
            .shadow_cut_rect = cut_rect,
            .shadow_cut_radii = cut_r,
            .shadow_sig = ssig,
        });
        order_counter.* += 1;
    }

    fn emitGlassOrBlurNode(
        self: *CaLayerTree,
        inst: *const Instance,
        batch: *const Batch,
        backdrops: []const Backdrop,
        clip_ctx: ClipContext,
        scale: f64,
        order_counter: *usize,
        lookup: ResourceLookup,
    ) !void {
        if ((batch.flags & draw.retained_sample) != 0) {
            lookup.mark_sample(lookup.ctx, @intCast(batch.shader_textures[0]), batch.shader_textures[1]);
        }
        const q = inst.rect;
        if (q[2] <= 0.01 or q[3] <= 0.01 or inst.params[3] <= 0.0001) return;

        var blur_pt: f64 = 12.0;
        if (batch.backdrop_index > 0 and batch.backdrop_index <= backdrops.len) {
            const bk = &backdrops[batch.backdrop_index - 1];
            blur_pt = bk.blurPoints(@floatCast(scale));
        }

        var sat: f64 = 1.0;
        var bri: f64 = 0.0;
        var tint: [4]f32 = .{ 0, 0, 0, 0 };
        var bk_scale: f64 = 0.5;
        var rim_a: f32 = 0.0;

        if (batch.effect_id == 1) {
            // Exact algebraic mapping of Kephal's GlassTone(lo, hi, gamma, sat) + tint color `i.color`:
            //   out = blurred * (hi - lo) * (1 - c.a) + lo * (1 - c.a) + c.rgb * c.a
            // Equivalent to Porter-Duff source-over of (eff_rgb, eff_a) over saturated blurred backdrop!
            const c = inst.color;
            const lo = std.math.clamp(inst.color2[0], 0.0, 1.0);
            const hi = std.math.clamp(inst.color2[1], lo, 1.0);
            sat = std.math.clamp(@as(f64, inst.color2[3]), 0.0, 1.0);
            const one_minus_ca = 1.0 - std.math.clamp(c[3], 0.0, 1.0);
            const eff_a = std.math.clamp(1.0 - (hi - lo) * one_minus_ca, 0.0, 1.0);
            if (eff_a > 0.0005) {
                tint = .{
                    std.math.clamp((c[0] * c[3] + lo * one_minus_ca) / eff_a, 0.0, 1.0),
                    std.math.clamp((c[1] * c[3] + lo * one_minus_ca) / eff_a, 0.0, 1.0),
                    std.math.clamp((c[2] * c[3] + lo * one_minus_ca) / eff_a, 0.0, 1.0),
                    eff_a,
                };
            }
            // Subtle rim catchlight when liquid lens rim strength > 0
            if (inst.inner[2] > 0.01) rim_a = std.math.clamp(inst.inner[2] * 0.25, 0.0, 0.22);
            bk_scale = if (blur_pt >= 10.0) 0.25 else 0.5;
        } else {
            // Effect 2: Backdrop Blur (Settings backdrop scrim, frosted surfaces)
            sat = std.math.clamp(1.0 + @as(f64, inst.color2[0]), 0.0, 2.5);
            bri = std.math.clamp(@as(f64, inst.color2[1]), -0.5, 0.5);
            tint = .{ inst.border[0], inst.border[1], inst.border[2], std.math.clamp(inst.color2[2], 0.0, 1.0) };
            bk_scale = 0.25;
        }

        const transformed = inst.transform0[3] >= 0.5;
        const ci = analyzeCorners(inst.radii);
        const pos = if (transformed) surface.CGPoint{ .x = 0, .y = 0 } else surface.CGPoint{
            .x = (@as(f64, q[0]) - clip_ctx.ox_px) / scale,
            .y = (@as(f64, q[1]) - clip_ctx.oy_px) / scale,
        };
        const bounds_rect = surface.CGRect{
            .origin = .{ .x = 0, .y = 0 },
            .size = .{ .width = @as(f64, q[2]) / scale, .height = @as(f64, q[3]) / scale },
        };
        const xform = if (transformed) computeTransform3D(inst, clip_ctx.ox_px, clip_ctx.oy_px, scale) else surface.CATransform3D{};

        // A traveling tab is a clear lens: it still needs the live backdrop
        // when both blur and tint are zero. Plain blur and opaque fills do not.
        const optics = if (batch.effect_id == 1 and tint[3] < 0.999) glass.Lens.from(inst, scale) else null;
        const lens = if (optics != null and glass.support().refraction) optics else null;
        if (tint[3] >= 0.999 or (blur_pt <= 0.05 and lens == null)) {
            var kh = std.hash.Wyhash.init(0x61a5_09a0);
            kh.update(std.mem.asBytes(&bounds_rect.size));
            kh.update(std.mem.asBytes(&tint));
            try self.desired.append(alloc, .{
                .class = .plain,
                .parent_idx = clip_ctx.node_idx,
                .stable_key = try self.uniqueKey(kh.final()),
                .z_pos = @floatFromInt(order_counter.*),
                .pos = pos,
                .bounds = bounds_rect,
                .has_transform = transformed,
                .transform = xform,
                .opacity = inst.params[3],
                .bg_rgba = tint,
                .border_rgba = if (optics != null) .{ 1, 1, 1, rim_a } else @splat(0),
                .border_w = if (optics != null and rim_a > 0) 1.0 / scale else 0,
                .corner_r = @as(f64, ci.radius) / scale,
                .corner_cont = ci.continuous,
                .masked_corners = ci.mask,
            });
            order_counter.* += 1;
            return;
        }

        var fh = std.hash.Wyhash.init(0x61a5_f117);
        if (lens) |l| {
            // Keep clear and light-blur glass at native scale so text under the face stays crisp.
            if (blur_pt <= 2.0) bk_scale = 1;
            // When glassBackground handles face tone/tint and bevel specular directly,
            // keep the separate tint layer and uniform border off so refraction, dispersion
            // and rim highlights remain unobstructed (matching Windows/Linux glass_fast).
            if (l.use_face_tint != 0) {
                sat = 1.0;
                tint = .{ 0, 0, 0, 0 };
            }
            if (glass.support().bevel) rim_a = 0.0;
            // Quantize optical parameters to avoid rebuilding CAFilter pipelines on sub-LSB spring jitter.
            const ql = [12]i32{
                @intFromFloat(@round(l.height * 32.0)),
                @intFromFloat(@round(l.amount * 32.0)),
                @intFromFloat(@round(l.dispersion * 64.0)),
                @intFromFloat(@round(l.bleed * 256.0)),
                @intFromFloat(@round(l.light_angle * 256.0)),
                @intFromFloat(@round(l.rim_strength * 256.0)),
                @intFromFloat(@round(l.rim_width * 32.0)),
                @intFromFloat(@round(l.face_black * 512.0)),
                @intFromFloat(@round(l.face_white * 512.0)),
                @intFromFloat(@round(l.face_sat * 256.0)),
                @intFromFloat(@round((l.face_fill[0] + l.face_fill[1] * 257.0 + l.face_fill[2] * 65537.0) * 256.0)),
                @intFromFloat(@round(l.face_fill[3] * 512.0)),
            };
            fh.update(std.mem.asBytes(&ql));
            fh.update(std.mem.asBytes(&l.use_face_tint));
        }
        const q_blur: i32 = @intFromFloat(@round(blur_pt * 4.0));
        const q_sat: i32 = @intFromFloat(@round(sat * 100.0));
        const q_bri: i32 = @intFromFloat(@round(bri * 100.0));
        fh.update(std.mem.asBytes(&q_blur));
        fh.update(std.mem.asBytes(&q_sat));
        fh.update(std.mem.asBytes(&q_bri));
        fh.update(std.mem.asBytes(&bk_scale));
        const fsig = fh.final();

        var kh = std.hash.Wyhash.init(0x61a5_b0d4);
        kh.update(std.mem.asBytes(&batch.effect_id));
        // An incoming floating pill must not take the composer's backdrop
        // and shift every subsequent filter to a different surface. Keep
        // position and animated optical properties out of the identity.
        const extent = [2]i32{ quant16(q[2]), quant16(q[3]) };
        kh.update(std.mem.asBytes(&extent));
        kh.update(&.{@intFromBool(lens != null)});
        try self.desired.append(alloc, .{
            .class = if (lens != null) .lens else .glass,
            .parent_idx = clip_ctx.node_idx,
            .stable_key = try self.uniqueKey(kh.final()),
            .z_pos = @floatFromInt(order_counter.*),
            .pos = pos,
            .bounds = bounds_rect,
            .has_transform = transformed,
            .transform = xform,
            .opacity = inst.params[3],
            .corner_r = @as(f64, ci.radius) / scale,
            .corner_cont = ci.continuous,
            .masked_corners = ci.mask,
            .masks_to_bounds = true,
            .border_rgba = if (rim_a > 0.005) .{ 1.0, 1.0, 1.0, rim_a } else .{ 0, 0, 0, 0 },
            .border_w = if (rim_a > 0.005) 1.0 / scale else 0,
            .glass_blur_pt = blur_pt,
            .glass_sat = sat,
            .glass_bri = bri,
            .glass_scale = bk_scale,
            .glass_tint = tint,
            .glass_lens = lens,
            .glass_filter_sig = fsig,
        });
        order_counter.* += 1;
    }

    fn emitThemeWaveNode(
        self: *CaLayerTree,
        inst: *const Instance,
        batch: *const Batch,
        uniforms: []const u8,
        clip_ctx: ClipContext,
        scale: f64,
        order_counter: *usize,
        lookup: ResourceLookup,
        image_cache: *ImageSurfaceCache,
        frame: u64,
        pool: *surface.SurfacePool,
    ) !void {
        if (batch.uniform_offset > uniforms.len or batch.uniform_len < @sizeOf(WaveUniforms) or
            batch.uniform_len > uniforms.len - batch.uniform_offset) return;
        const u: *align(1) const WaveUniforms = @ptrCast(uniforms[batch.uniform_offset..].ptr);
        const tex0 = lookup.texture(batch.shader_textures[0]);
        const tex1 = lookup.texture(batch.shader_textures[1]);
        const layers = tex0.theme_layer != null and tex1.theme_layer != null;
        const s0 = if (layers) null else try image_cache.surfaceFor(batch.shader_textures[0], tex0, frame, pool);
        const s1 = if (layers) null else try image_cache.surfaceFor(batch.shader_textures[1], tex1, frame, pool);
        if (s0 != null) try self.used_image_keys.append(alloc, batch.shader_textures[0]);
        if (s1 != null) try self.used_image_keys.append(alloc, batch.shader_textures[1]);
        if (!layers and s0 == null and s1 == null) return;
        const q = inst.rect;
        const k = try self.uniqueKey(0x74ea_8a0e);
        try self.desired.append(alloc, .{
            .class = .wave,
            .parent_idx = clip_ctx.node_idx,
            .stable_key = k,
            .z_pos = @floatFromInt(order_counter.*),
            .pos = .{ .x = (@as(f64, q[0]) - clip_ctx.ox_px) / scale, .y = (@as(f64, q[1]) - clip_ctx.oy_px) / scale },
            .bounds = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = @as(f64, q[2]) / scale, .height = @as(f64, q[3]) / scale } },
            .masks_to_bounds = true,
            .wave_layers = layers,
            .wave_t0 = if (layers) tex0.theme_layer else if (s0) |e| e.surf else null,
            .wave_t1 = if (layers) tex1.theme_layer else if (s1) |e| e.surf else null,
            .wave_origin = .{ .x = @as(f64, u.origin[0]), .y = @as(f64, u.origin[1]) },
            .wave_radius = @as(f64, u.radius),
            .wave_ring_alpha = u.ring_alpha,
            .wave_ring_rgba = u.ring_col,
            .contents_scale = scale,
        });
        order_counter.* += 1;
    }

    fn emitImageNode(
        self: *CaLayerTree,
        inst: *const Instance,
        batch: *const Batch,
        list: *const List,
        clip_ctx: ClipContext,
        scale: f64,
        order_counter: *usize,
        lookup: ResourceLookup,
        image_cache: *ImageSurfaceCache,
        text_cache: *TextSurfaceCache,
        frame: u64,
        pool: *surface.SurfacePool,
    ) !void {
        const q = inst.rect;
        if (q[2] <= 0.01 or q[3] <= 0.01 or inst.params[3] <= 0.0001) return;
        const info = lookup.texture(batch.image);
        if (info.view.empty()) return;

        const mode = inst.params[1];
        const uv = inst.uv;
        const ci = analyzeCorners(inst.radii);
        const transformed = inst.transform0[3] >= 0.5;
        const untinted = @abs(inst.color[0] - 1.0) <= 0.002 and @abs(inst.color[1] - 1.0) <= 0.002 and @abs(inst.color[2] - 1.0) <= 0.002;
        const positive_uv = uv[2] > uv[0] and uv[3] > uv[1];
        const can_direct = mode < 0.5 and untinted and positive_uv and ci.uniform_or_masked and (info.view.format == .bgra8 or info.view.format == .rgba8);

        if (can_direct) {
            const entry = (try image_cache.surfaceFor(batch.image, info, frame, pool)) orelse return;
            try self.used_image_keys.append(alloc, batch.image);
            var kh = std.hash.Wyhash.init(0x1a9e_d17c);
            kh.update(std.mem.asBytes(&batch.image));
            kh.update(std.mem.asBytes(&uv));
            const qw = quant16(q[2]);
            const qh = quant16(q[3]);
            kh.update(std.mem.asBytes(&qw));
            kh.update(std.mem.asBytes(&qh));
            try self.desired.append(alloc, .{
                .class = .plain,
                .parent_idx = clip_ctx.node_idx,
                .stable_key = try self.uniqueKey(kh.final()),
                .z_pos = @floatFromInt(order_counter.*),
                .pos = if (transformed) surface.CGPoint{ .x = 0, .y = 0 } else surface.CGPoint{
                    .x = (@as(f64, q[0]) - clip_ctx.ox_px) / scale,
                    .y = (@as(f64, q[1]) - clip_ctx.oy_px) / scale,
                },
                .bounds = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = @as(f64, q[2]) / scale, .height = @as(f64, q[3]) / scale } },
                .has_transform = transformed,
                .transform = if (transformed) computeTransform3D(inst, clip_ctx.ox_px, clip_ctx.oy_px, scale) else surface.CATransform3D{},
                .opacity = std.math.clamp(inst.color[3] * inst.params[3], 0.0, 1.0),
                .corner_r = @as(f64, ci.radius) / scale,
                .corner_cont = ci.continuous,
                .masked_corners = ci.mask,
                .masks_to_bounds = ci.radius > 0.05,
                .contents_surf = entry.surf,
                .contents_rect = .{
                    .origin = .{ .x = @as(f64, uv[0]), .y = @as(f64, uv[1]) },
                    .size = .{ .width = @as(f64, uv[2] - uv[0]), .height = @as(f64, uv[3] - uv[1]) },
                },
                .contents_scale = scale,
                .nearest_filter = inst.params[2] > 0.5,
            });
            order_counter.* += 1;
            return;
        }

        // Tinted icon / grayscale / NV12 / flipped UV -> cache rendered sprite keyed by
        // opacity- and translation-invariant local layout so fading/sliding sprites hit 100% cache!
        const op = std.math.clamp(inst.color[3] * inst.params[3], 0.0, 1.0);
        if (op <= 0.0005) return;
        const min_x: i32 = @intFromFloat(@floor(q[0]));
        const min_y: i32 = @intFromFloat(@floor(q[1]));
        const max_x: i32 = @intFromFloat(@ceil(q[0] + q[2]));
        const max_y: i32 = @intFromFloat(@ceil(q[1] + q[3]));
        const w: u32 = @intCast(@max(1, max_x - min_x));
        const h: u32 = @intCast(@max(1, max_y - min_y));
        var local_inst = inst.*;
        local_inst.rect[0] = q[0] - num(min_x);
        local_inst.rect[1] = q[1] - num(min_y);
        local_inst.color[3] = 1.0;
        local_inst.params[3] = 1.0;
        const chroma_rev = if (batch.chroma != 0) lookup.texture(batch.chroma).revision else 0;
        var kh = std.hash.Wyhash.init(0x1a9e_5971);
        kh.update(std.mem.asBytes(&batch.image));
        kh.update(std.mem.asBytes(&info.revision));
        kh.update(std.mem.asBytes(&batch.chroma));
        kh.update(std.mem.asBytes(&chroma_rev));
        kh.update(std.mem.asBytes(&w));
        kh.update(std.mem.asBytes(&h));
        kh.update(std.mem.asBytes(&local_inst.rect));
        kh.update(std.mem.asBytes(&uv));
        kh.update(std.mem.asBytes(local_inst.color[0..3]));
        kh.update(std.mem.asBytes(&local_inst.radii));
        kh.update(std.mem.asBytes(local_inst.params[0..3]));
        const skey = kh.final();
        const cs = try text_cache.getOrRasterizeSprite(skey, 0, 0, w, h, local_inst, batch.*, list, lookup, frame, pool);
        try self.used_text_keys.append(alloc, skey);
        var xform = surface.CATransform3D{};
        if (transformed) {
            var tmp = inst.*;
            tmp.rect = .{ num(min_x), num(min_y), num(w), num(h) };
            xform = computeTransform3D(&tmp, clip_ctx.ox_px, clip_ctx.oy_px, scale);
        }
        try self.desired.append(alloc, .{
            .class = .plain,
            .parent_idx = clip_ctx.node_idx,
            .stable_key = try self.uniqueKey(skey),
            .z_pos = @floatFromInt(order_counter.*),
            .pos = if (transformed) surface.CGPoint{ .x = 0, .y = 0 } else surface.CGPoint{
                .x = (@as(f64, @floatFromInt(min_x)) - clip_ctx.ox_px) / scale,
                .y = (@as(f64, @floatFromInt(min_y)) - clip_ctx.oy_px) / scale,
            },
            .bounds = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = @as(f64, @floatFromInt(w)) / scale, .height = @as(f64, @floatFromInt(h)) / scale } },
            .has_transform = transformed,
            .transform = xform,
            .opacity = op,
            .contents_surf = cs.surf,
            .contents_rect = .{
                .origin = .{ .x = 0, .y = 0 },
                .size = .{
                    .width = @as(f64, @floatFromInt(w)) / @as(f64, @floatFromInt(cs.sw)),
                    .height = @as(f64, @floatFromInt(h)) / @as(f64, @floatFromInt(cs.sh)),
                },
            },
            .contents_scale = scale,
            .nearest_filter = !transformed,
        });
        order_counter.* += 1;
    }

    fn emitGlyphRun(
        self: *CaLayerTree,
        glyphs: []align(1) const Instance,
        batch: *const Batch,
        list: *const List,
        clip_ctx: ClipContext,
        scale: f64,
        order_counter: *usize,
        mask_info: TextureInfo,
        color_info: TextureInfo,
        text_cache: *TextSurfaceCache,
        frame: u64,
        pool: *surface.SurfacePool,
    ) !void {
        if (glyphs.len == 0) return;
        const xformed = glyphs[0].transform0[3] >= 0.5;
        var min_x_f: f32 = std.math.inf(f32);
        var min_y_f: f32 = std.math.inf(f32);
        var max_x_f: f32 = -std.math.inf(f32);
        var max_y_f: f32 = -std.math.inf(f32);
        var factor_opacity = true;
        var uses_mask = false;
        var uses_color = false;
        const first_op = glyphs[0].color[3] * glyphs[0].params[3];
        for (glyphs) |g| {
            if (g.params[0] < 2.5) uses_mask = true else uses_color = true;
            min_x_f = @min(min_x_f, g.rect[0]);
            min_y_f = @min(min_y_f, g.rect[1]);
            max_x_f = @max(max_x_f, g.rect[0] + g.rect[2]);
            max_y_f = @max(max_y_f, g.rect[1] + g.rect[3]);
            if (g.params[2] >= 0.5 or @abs(g.color[3] * g.params[3] - first_op) > 0.001) {
                factor_opacity = false;
            }
        }
        if (factor_opacity and first_op <= 0.0005) return;
        const win_box = Box.full(list.width, list.height);
        const vis = batch.scissor.intersect(win_box);
        if (!xformed) {
            if (max_x_f <= num(vis.left) or min_x_f >= num(vis.right) or max_y_f <= num(vis.top) or min_y_f >= num(vis.bottom)) return;
        } else {
            var tmp_vis = glyphs[0];
            tmp_vis.rect = .{ min_x_f, min_y_f, max_x_f - min_x_f, max_y_f - min_y_f };
            const wr = instanceWorldRect(&tmp_vis);
            if (wr[0] + wr[2] <= num(vis.left) or wr[0] >= num(vis.right) or wr[1] + wr[3] <= num(vis.top) or wr[1] >= num(vis.bottom)) return;
        }

        var all_rel_int = true;
        for (glyphs) |g| {
            const rx = g.rect[0] - min_x_f;
            const ry = g.rect[1] - min_y_f;
            if (@abs(rx - @round(rx)) > 0.01 or @abs(ry - @round(ry)) > 0.01) {
                all_rel_int = false;
                break;
            }
        }
        // Static maskQuad icons resting on exact half-pixels (e.g. 13.5 DIP icons at .25/.5 DIP)
        // snap their IOSurface origin to an integer device pixel so CoreAnimation blits 1:1 with
        // kCAFilterNearest at rest. Sliding/scrolling/transformed icons at arbitrary subpixel
        // positions use a float origin so they hit 100% cache across every animation frame.
        const is_mask_quad = glyphs.len == 1 and glyphs[0].params[0] < 2.5 and glyphs[0].inner[0] == 0.0;
        const isHalfOrInt = struct {
            inline fn f(v: f32) bool {
                const fr = v - @floor(v);
                return fr < 0.01 or fr > 0.99 or @abs(fr - 0.5) < 0.01;
            }
        }.f;
        const is_static_half_icon = is_mask_quad and !xformed and isHalfOrInt(min_x_f) and isHalfOrInt(min_y_f);
        const use_float_origin = !is_static_half_icon and all_rel_int;
        const base_x: f32 = if (use_float_origin) min_x_f else @floor(min_x_f);
        const base_y: f32 = if (use_float_origin) min_y_f else @floor(min_y_f);

        const span_w = max_x_f - base_x;
        const span_h = max_y_f - base_y;
        if (span_w <= 0.01 or span_h <= 0.01) return;
        const w: u32 = @intCast(@max(@as(i32, 1), @as(i32, @intFromFloat(@ceil(span_w + 1e-3)))));
        const h: u32 = @intCast(@max(@as(i32, 1), @as(i32, @intFromFloat(@ceil(span_h + 1e-3)))));

        // Translation- and opacity-invariant Wyhash over quantized relative glyph layout!
        // Sliding tabs and fade animations hit 100% cache with zero re-rasterization.
        var kh = std.hash.Wyhash.init(0x7e47_9175);
        kh.update(std.mem.asBytes(&w));
        kh.update(std.mem.asBytes(&h));
        // A first emoji or a color atlas resize leaves mask-only runs intact.
        if (uses_mask) {
            const id = mask_info.glyph_identity orelse list.mask_atlas;
            kh.update(std.mem.asBytes(&id));
            kh.update(std.mem.asBytes(&mask_info.revision));
        }
        if (uses_color) {
            const id = color_info.glyph_identity orelse list.color_atlas;
            kh.update(std.mem.asBytes(&id));
            kh.update(std.mem.asBytes(&color_info.revision));
        }
        const bflags = batch.flags & 6;
        kh.update(std.mem.asBytes(&bflags));
        kh.update(std.mem.asBytes(&factor_opacity));
        for (glyphs) |g| {
            const rel = [4]i32{
                quant16(g.rect[0] - base_x),
                quant16(g.rect[1] - base_y),
                quant16(g.rect[2]),
                quant16(g.rect[3]),
            };
            kh.update(std.mem.asBytes(&rel));
            const region = if (g.params[0] < 2.5) mask_info.glyphRegion(g.uv) else color_info.glyphRegion(g.uv);
            kh.update(std.mem.asBytes(&region));
            if (factor_opacity) {
                kh.update(std.mem.asBytes(g.color[0..3]));
                kh.update(std.mem.asBytes(g.params[0..3]));
            } else {
                kh.update(std.mem.asBytes(&g.color));
                kh.update(std.mem.asBytes(&g.params));
            }
            kh.update(std.mem.asBytes(&g.inner));
            kh.update(std.mem.asBytes(&g.radii));
            if (g.params[2] >= 0.5) {
                const rg = [4]i32{
                    quant16(g.grad[0] - base_x),
                    quant16(g.grad[1] - base_y),
                    quant16(g.grad[2] - base_x),
                    quant16(g.grad[3] - base_y),
                };
                kh.update(std.mem.asBytes(&rg));
                kh.update(std.mem.asBytes(&g.color2));
                const st = stopsFor(list, &g);
                if (st.len > 0) kh.update(std.mem.sliceAsBytes(st));
            }
        }
        const surf_key = kh.final();
        const cs = try text_cache.getOrRasterizeGlyphs(
            surf_key,
            base_x,
            base_y,
            w,
            h,
            glyphs,
            list,
            bflags,
            xformed,
            factor_opacity,
            mask_info.view,
            color_info.view,
            frame,
            pool,
        );
        try self.used_text_keys.append(alloc, surf_key);

        var xform = surface.CATransform3D{};
        if (xformed) {
            var tmp = glyphs[0];
            tmp.rect = .{ base_x, base_y, num(w), num(h) };
            xform = computeTransform3D(&tmp, clip_ctx.ox_px, clip_ctx.oy_px, scale);
        }
        const is_int_pos = !xformed and @abs(base_x - @round(base_x)) < 0.01 and @abs(base_y - @round(base_y)) < 0.01;
        try self.desired.append(alloc, .{
            .class = .plain,
            .parent_idx = clip_ctx.node_idx,
            .stable_key = try self.uniqueKey(surf_key),
            .z_pos = @floatFromInt(order_counter.*),
            .pos = if (xformed) surface.CGPoint{ .x = 0, .y = 0 } else surface.CGPoint{
                .x = (@as(f64, base_x) - clip_ctx.ox_px) / scale,
                .y = (@as(f64, base_y) - clip_ctx.oy_px) / scale,
            },
            .bounds = .{
                .origin = .{ .x = 0, .y = 0 },
                .size = .{ .width = @as(f64, @floatFromInt(w)) / scale, .height = @as(f64, @floatFromInt(h)) / scale },
            },
            .has_transform = xformed,
            .transform = xform,
            .opacity = if (factor_opacity) std.math.clamp(first_op, 0.0, 1.0) else 1.0,
            .contents_surf = cs.surf,
            .contents_rect = .{
                .origin = .{ .x = 0, .y = 0 },
                .size = .{
                    .width = @as(f64, @floatFromInt(w)) / @as(f64, @floatFromInt(cs.sw)),
                    .height = @as(f64, @floatFromInt(h)) / @as(f64, @floatFromInt(cs.sh)),
                },
            },
            .contents_scale = scale,
            .nearest_filter = is_int_pos,
        });
        order_counter.* += 1;
    }

    pub const SyncStats = struct {
        draw_calls: u32 = 0,
        instances: u32 = 0,
        active_layers: u32 = 0,
        reused_layers: u32 = 0,
        created_layers: u32 = 0,
        lower_ns: u64 = 0,
        reconcile_ns: u64 = 0,
    };

    fn computeListSig(list: *const List, scale: f64, lookup: ResourceLookup) !u64 {
        const batches = try draw.slice(Batch, list.batches, list.batch_count);
        const instances: []align(1) const Instance = if (list.instance_count == 0)
            &.{}
        else
            @as([*]align(1) const Instance, @ptrCast(list.instances orelse return error.NullData))[0..list.instance_count];
        const backdrops = try draw.slice(Backdrop, list.backdrops, list.backdrop_count);
        const uniforms = try draw.slice(u8, list.uniform_data, list.uniform_data_len);
        const stops: []align(1) const f32 = if (list.stop_float_count == 0)
            &.{}
        else
            @as([*]align(1) const f32, @ptrCast(list.stops orelse return error.NullData))[0..list.stop_float_count];
        const mask_info = lookup.texture(list.mask_atlas);
        const color_info = lookup.texture(list.color_atlas);

        var h = std.hash.Wyhash.init(0xca1a_73e1);
        h.update(std.mem.asBytes(&list.width));
        h.update(std.mem.asBytes(&list.height));
        h.update(std.mem.asBytes(&scale));
        h.update(std.mem.asBytes(&list.clear_rgba));
        h.update(std.mem.asBytes(&list.mask_atlas));
        h.update(std.mem.asBytes(&mask_info.revision));
        h.update(std.mem.asBytes(&list.color_atlas));
        h.update(std.mem.asBytes(&color_info.revision));
        h.update(std.mem.sliceAsBytes(batches));
        h.update(std.mem.sliceAsBytes(instances));
        h.update(std.mem.sliceAsBytes(backdrops));
        h.update(std.mem.sliceAsBytes(stops));
        h.update(uniforms);
        for (batches) |*b| {
            if (b.image != 0) {
                const ti = lookup.texture(b.image);
                h.update(std.mem.asBytes(&ti.revision));
            }
            if (b.chroma != 0) {
                const ti = lookup.texture(b.chroma);
                h.update(std.mem.asBytes(&ti.revision));
            }
            if (b.clip_mask != 0) {
                const ti = lookup.texture(b.clip_mask);
                h.update(std.mem.asBytes(&ti.revision));
            }
            if (b.effect_id == 3) {
                const t0 = lookup.texture(b.shader_textures[0]);
                const t1 = lookup.texture(b.shader_textures[1]);
                const p0: usize = @intFromPtr(t0.theme_layer);
                const p1: usize = @intFromPtr(t1.theme_layer);
                h.update(std.mem.asBytes(&t0.revision));
                h.update(std.mem.asBytes(&t1.revision));
                h.update(std.mem.asBytes(&p0));
                h.update(std.mem.asBytes(&p1));
            }
        }
        const out = h.final();
        return if (out == 0) 1 else out;
    }

    /// Lower `list` into `desired`, reconcile against `active` layers with O(N) diffing,
    /// and apply ONLY mutated CoreAnimation properties inside the active `CATransaction`.
    pub fn syncInTransaction(
        self: *CaLayerTree,
        root: Obj,
        list: *const List,
        scale: f64,
        lookup: ResourceLookup,
        text_cache: *TextSurfaceCache,
        image_cache: *ImageSurfaceCache,
        frame: u64,
        pool: *surface.SurfacePool,
    ) !SyncStats {
        const t_start = surface.nowNs();
        const w_pt = @as(f64, @floatFromInt(list.width)) / scale;
        const h_pt = @as(f64, @floatFromInt(list.height)) / scale;
        const sig = try computeListSig(list, scale, lookup);
        if (self.visible and self.container != null and self.root_host == root and
            self.container_w == w_pt and self.container_h == h_pt and
            self.last_list_sig == sig and sig != 0)
        {
            var all_warm = true;
            for (self.used_text_keys.items) |k| {
                if (!text_cache.entries.contains(k)) {
                    all_warm = false;
                    break;
                }
            }
            if (all_warm) {
                for (self.used_image_keys.items) |k| {
                    if (!image_cache.entries.contains(k)) {
                        all_warm = false;
                        break;
                    }
                }
            }
            if (all_warm) {
                for (self.used_text_keys.items) |k| {
                    if (text_cache.entries.getPtr(k)) |e| {
                        e.last_frame = frame;
                        text_cache.frame_hits += 1;
                    }
                }
                for (self.used_image_keys.items) |k| {
                    if (image_cache.entries.getPtr(k)) |e| e.last_frame = frame;
                }
                const count: u32 = @intCast(self.active.items.len);
                return .{
                    .draw_calls = self.last_draw_calls,
                    .instances = self.last_instances,
                    .active_layers = count,
                    .reused_layers = count,
                    .created_layers = 0,
                    .lower_ns = surface.nowNs() -| t_start,
                    .reconcile_ns = 0,
                };
            }
        }
        try self.ensureContainerInTransaction(root, w_pt, h_pt, scale, list.clear_rgba);

        self.desired.clearRetainingCapacity();
        self.grad_stops.clearRetainingCapacity();
        self.occ_counts.clearRetainingCapacity();
        self.used_text_keys.clearRetainingCapacity();
        self.used_image_keys.clearRetainingCapacity();

        const batches = try draw.slice(Batch, list.batches, list.batch_count);
        const instances: []align(1) const Instance = if (list.instance_count == 0)
            &.{}
        else
            @as([*]align(1) const Instance, @ptrCast(list.instances orelse return error.NullData))[0..list.instance_count];
        const backdrops = try draw.slice(Backdrop, list.backdrops, list.backdrop_count);
        const uniforms = try draw.slice(u8, list.uniform_data, list.uniform_data_len);
        const mask_info = lookup.texture(list.mask_atlas);
        const color_info = lookup.texture(list.color_atlas);
        const win_box = Box.full(list.width, list.height);

        var clip_ctx = ClipContext{};
        var order_counter: usize = 0;
        var draw_calls: u32 = 0;
        var total_insts: u32 = 0;

        for (batches) |*b| {
            if (b.count == 0 or b.start > instances.len or b.count > instances.len - b.start) continue;
            const b_vis = if (!b.bounds.empty()) b.scissor.intersect(b.bounds).intersect(win_box) else b.scissor.intersect(win_box);
            if (b_vis.empty()) continue;
            draw_calls += 1;
            total_insts += b.count;

            const slice_insts = instances[b.start..][0..b.count];
            var idx: usize = 0;
            while (idx < slice_insts.len) {
                const inst = slice_insts[idx];

                if (b.effect_id == 3) {
                    const wr = instanceWorldRect(&inst);
                    const ck = computeClipKey(wr, &inst, b, win_box);
                    try self.ensureClipContext(&clip_ctx, wr, ck, scale, &order_counter, lookup, image_cache, frame, pool);
                    try self.emitThemeWaveNode(&inst, b, uniforms, clip_ctx, scale, &order_counter, lookup, image_cache, frame, pool);
                    idx += 1;
                    continue;
                }
                if (b.effect_id == 1 or b.effect_id == 2) {
                    const wr = instanceWorldRect(&inst);
                    const ck = computeClipKey(wr, &inst, b, win_box);
                    // A live backdrop needs its own clip chain. Reusing the
                    // previous row's clip makes it change parents as rows
                    // enter and leave the viewport, even with a fixed lens.
                    clip_ctx = .{};
                    const first_clip = self.desired.items.len;
                    try self.ensureClipContext(&clip_ctx, wr, ck, scale, &order_counter, lookup, image_cache, frame, pool);
                    const effect_idx = self.desired.items.len;
                    try self.emitGlassOrBlurNode(&inst, b, backdrops, clip_ctx, scale, &order_counter, lookup);
                    if (effect_idx < self.desired.items.len) {
                        const effect = &self.desired.items[effect_idx];
                        if (effect.class == .glass or effect.class == .lens) {
                            for (self.desired.items[first_clip..effect_idx], 0..) |*clip, depth| {
                                clip.class = .glass_clip;
                                clip.stable_key = std.hash.Wyhash.hash(0xc119_61a5 ^ effect.stable_key, std.mem.asBytes(&depth));
                            }
                        }
                    }
                    idx += 1;
                    continue;
                }

                const kind = inst.params[0];
                if (kind >= 1.5 and kind < 3.5) {
                    // Group consecutive glyphs sharing identical transform, clip & tight spatial
                    // bounds into one compact translation-invariant TextSurfaceCache IOSurface!
                    // Preserves identical surf_key and CALayer across rest and pose animations
                    // (tab switches, session reveals, sheet open/dismiss) with zero layer churn.
                    const is_xformed = inst.transform0[3] >= 0.5;
                    var run_min_x = inst.rect[0];
                    var run_min_y = inst.rect[1];
                    var run_max_x = inst.rect[0] + inst.rect[2];
                    var run_max_y = inst.rect[1] + inst.rect[3];
                    var prev_r = inst.rect;
                    const first_clip_mode = inst.transform1[3];
                    const first_clip_rect = inst.clip;
                    const first_clip_radii = inst.clip_radii;
                    const first_is_mask = inst.params[0] < 2.5 and inst.inner[0] == 0.0;

                    var end = idx + 1;
                    while (!first_is_mask and end < slice_insts.len) : (end += 1) {
                        const nxt = slice_insts[end];
                        const nk = nxt.params[0];
                        if (nk < 1.5 or nk >= 3.5 or (nxt.transform0[3] >= 0.5) != is_xformed) break;
                        if (is_xformed) {
                            if (!eqlVec4(nxt.transform0, inst.transform0) or
                                nxt.transform1[0] != inst.transform1[0] or
                                nxt.transform1[1] != inst.transform1[1] or
                                nxt.transform1[2] != inst.transform1[2] or
                                nxt.transform2[0] != inst.transform2[0] or
                                nxt.transform2[1] != inst.transform2[1] or
                                nxt.transform2[2] != inst.transform2[2]) break;
                        }
                        // Keep maskQuad icons (inner[0] == 0) isolated from text glyphs so
                        // fractional icon placement never shifts or blurs adjacent text runs,
                        // and identical icons share a single cached IOSurface.
                        if (nk < 2.5 and nxt.inner[0] == 0.0) break;
                        // Keep mismatched subpixel phases separate so integer-aligned text
                        // always hits fastGlyph with zero bilinear blur.
                        const dx_rel = nxt.rect[0] - inst.rect[0];
                        const dy_rel = nxt.rect[1] - inst.rect[1];
                        if (@abs(dx_rel - @round(dx_rel)) > 0.01 or @abs(dy_rel - @round(dy_rel)) > 0.01) break;
                        if (nxt.transform1[3] != first_clip_mode) break;
                        if (first_clip_mode < 2.5 and (!eqlVec4(nxt.clip, first_clip_rect) or !eqlVec4(nxt.clip_radii, first_clip_radii))) break;

                        const n_min_x = @min(run_min_x, nxt.rect[0]);
                        const n_min_y = @min(run_min_y, nxt.rect[1]);
                        const n_max_x = @max(run_max_x, nxt.rect[0] + nxt.rect[2]);
                        const n_max_y = @max(run_max_y, nxt.rect[1] + nxt.rect[3]);
                        const new_w = n_max_x - n_min_x;
                        const new_h = n_max_y - n_min_y;
                        if (new_w > 1024.0 or new_h > 128.0) break;

                        const dy_jump = @abs(nxt.rect[1] - prev_r[1]);
                        if (dy_jump > 48.0) break;
                        // A wrap back to the left on a separate line would
                        // cache the transparent gap between both runs. Keep
                        // each line reusable when only its neighbor changes.
                        if (nxt.rect[0] < prev_r[0] and nxt.rect[1] > run_max_y + 2) break;
                        if (dy_jump <= 12.0) {
                            const dx_gap = @max(nxt.rect[0] - (prev_r[0] + prev_r[2]), prev_r[0] - (nxt.rect[0] + nxt.rect[2]));
                            if (dx_gap > 128.0) break;
                        }
                        const old_area = (run_max_x - run_min_x) * (run_max_y - run_min_y);
                        const new_area = new_w * new_h;
                        if (new_area > 65536.0 and (new_area - old_area) > 24576.0) break;

                        run_min_x = n_min_x;
                        run_min_y = n_min_y;
                        run_max_x = n_max_x;
                        run_max_y = n_max_y;
                        prev_r = nxt.rect;
                    }

                    const run_rect = Rect{ run_min_x, run_min_y, run_max_x - run_min_x, run_max_y - run_min_y };
                    const run_wr = if (is_xformed) blk: {
                        var tmp = inst;
                        tmp.rect = run_rect;
                        break :blk instanceWorldRect(&tmp);
                    } else run_rect;
                    const ck = computeClipKey(run_wr, &inst, b, win_box);
                    try self.ensureClipContext(&clip_ctx, run_wr, ck, scale, &order_counter, lookup, image_cache, frame, pool);
                    try self.emitGlyphRun(slice_insts[idx..end], b, list, clip_ctx, scale, &order_counter, mask_info, color_info, text_cache, frame, pool);
                    idx = end;
                    continue;
                }

                const wr = instanceWorldRect(&inst);
                const ck = computeClipKey(wr, &inst, b, win_box);
                try self.ensureClipContext(&clip_ctx, wr, ck, scale, &order_counter, lookup, image_cache, frame, pool);
                if (kind < 0.5) {
                    try self.emitBoxNode(&inst, b, list, clip_ctx, scale, &order_counter, lookup, text_cache, frame, pool);
                } else if (kind < 1.5) {
                    try self.emitShadowNode(&inst, clip_ctx, scale, &order_counter);
                } else if (kind < 4.5) {
                    try self.emitImageNode(&inst, b, list, clip_ctx, scale, &order_counter, lookup, image_cache, text_cache, frame, pool);
                } else if (kind >= 6.5 and kind < 7.5) {
                    try self.emitLiquidButtonNode(&inst, b, list, clip_ctx, scale, &order_counter, lookup, text_cache, frame, pool);
                }
                idx += 1;
            }
        }

        const t_reconcile = surface.nowNs();
        const reused = try self.reconcile(acquireOrCreate);
        const t_done = surface.nowNs();
        self.last_list_sig = sig;
        self.last_draw_calls = draw_calls;
        self.last_instances = total_insts;
        const count: u32 = @intCast(self.active.items.len);
        return .{
            .draw_calls = draw_calls,
            .instances = total_insts,
            .active_layers = count,
            .reused_layers = reused,
            .created_layers = count - reused,
            .lower_ns = t_reconcile -| t_start,
            .reconcile_ns = t_done -| t_reconcile,
        };
    }

    /// Return exact key matches. A miss may still use a layer from an exiting row or the idle pool.
    fn reconcile(self: *CaLayerTree, comptime acquire: anytype) !u32 {
        std.debug.assert(self.next_active.items.len == 0);
        try self.next_active.ensureTotalCapacity(alloc, self.desired.items.len);
        self.prev_map.clearRetainingCapacity();
        try self.prev_map.ensureTotalCapacity(alloc, @intCast(self.active.items.len));
        for (self.active.items, 0..) |*n, i| {
            n.consumed = false;
            self.prev_map.putAssumeCapacity(n.stable_key, @intCast(i));
        }

        // Reserve exact matches first. A new row entering at the top must
        // never steal an existing row's CALayer further down the viewport.
        var reused: u32 = 0;
        for (self.desired.items) |*d| {
            d.previous_idx = root_parent;
            if (self.prev_map.get(d.stable_key)) |prev_i| {
                const cand = &self.active.items[prev_i];
                if (!cand.consumed and cand.class == d.class) {
                    cand.consumed = true;
                    d.previous_idx = prev_i;
                    reused += 1;
                }
            }
        }

        // Borrowed nodes remain owned by active until all acquisitions succeed.
        // Leave the displayed tree intact on failure and release only new owners.
        errdefer {
            for (self.next_active.items, 0..) |*node, i| {
                if (self.desired.items[i].previous_idx == root_parent) node.deinit();
            }
            self.next_active.clearRetainingCapacity();
        }
        var cursor: [std.enums.values(NodeClass).len]usize = @splat(0);
        for (self.desired.items) |*d| {
            if (d.previous_idx == root_parent) {
                // Rebind exiting nodes in place, avoiding detach, hide and remount.
                const next = &cursor[@backingInt(d.class)];
                while (next.* < self.active.items.len) {
                    const idx = next.*;
                    next.* += 1;
                    const cand = &self.active.items[idx];
                    if (cand.consumed or cand.class != d.class) continue;
                    cand.consumed = true;
                    d.previous_idx = @intCast(idx);
                    break;
                }
            }
            var node = if (d.previous_idx == root_parent) try acquire(self, d.class) else self.active.items[d.previous_idx];
            node.stable_key = d.stable_key;
            node.consumed = false;
            self.next_active.appendAssumeCapacity(node);
        }

        // Parents precede their children, including when a clip changes parent.
        for (self.next_active.items, self.desired.items) |*node, *d| {
            const parent_obj = if (d.parent_idx == root_parent) self.container else self.next_active.items[d.parent_idx].layer;
            self.applyDesired(node, d, parent_obj);
        }

        // Park unconsumed previous layers into bounded idle pool.
        const max_idle: usize = 512;
        for (self.active.items) |*old| {
            if (old.consumed) continue;
            old.park();
            if (self.idle.items.len < max_idle) {
                self.idle.append(alloc, old.*) catch old.deinit();
            } else {
                old.deinit();
            }
        }

        std.mem.swap(std.ArrayList(RetainedNode), &self.active, &self.next_active);
        // Every old owner was moved to active/idle or destroyed above.
        self.next_active.clearRetainingCapacity();
        return reused;
    }

    fn acquireOrCreate(self: *CaLayerTree, cls: NodeClass) !RetainedNode {
        var i = self.idle.items.len;
        while (i > 0) {
            i -= 1;
            if (self.idle.items[i].class == cls) {
                return self.idle.swapRemove(i);
            }
        }
        return try createNode(cls);
    }

    fn applyDesired(self: *CaLayerTree, n: *RetainedNode, d: *const DesiredNode, parent_obj: Obj) void {
        if (n.parent_layer != parent_obj) {
            send(void, parent_obj, "addSublayer:", .{n.layer});
            n.parent_layer = parent_obj;
        }
        if (n.hidden) {
            send(void, n.layer, "setHidden:", .{false});
            n.hidden = false;
        }
        // Core Animation sorts siblings. Use local order within a clip,
        // and count back from the front of the transparent overlay so a
        // variable number of rows below fixed glass cannot shift its depth.
        const z = if (d.parent_idx != root_parent)
            d.z_pos - self.desired.items[d.parent_idx].z_pos
        else if (self.is_overlay)
            d.z_pos - @as(f64, @floatFromInt(self.desired.items.len))
        else
            d.z_pos;
        if (n.z_pos != z) {
            send(void, n.layer, "setZPosition:", .{z});
            n.z_pos = z;
        }
        if (!eqlPt(n.pos, d.pos)) {
            send(void, n.layer, "setPosition:", .{d.pos});
            n.pos = d.pos;
        }
        const bounds_changed = !eqlRect(n.bounds, d.bounds);
        if (bounds_changed) {
            send(void, n.layer, "setBounds:", .{d.bounds});
            n.bounds = d.bounds;
        }
        if (d.has_transform) {
            if (!n.has_transform or !eqlTransform(n.transform, d.transform)) {
                send(void, n.layer, "setTransform:", .{d.transform});
                n.transform = d.transform;
                n.has_transform = true;
            }
        } else if (n.has_transform) {
            send(void, n.layer, "setTransform:", .{surface.CATransform3D{}});
            n.transform = .{};
            n.has_transform = false;
        }
        if (n.opacity != d.opacity) {
            send(void, n.layer, "setOpacity:", .{d.opacity});
            n.opacity = d.opacity;
        }

        // Common corner / clip / border properties
        if (n.corner_r != d.corner_r) {
            send(void, n.layer, "setCornerRadius:", .{d.corner_r});
            if (n.class == .lens) send(void, n.aux_d, "setCornerRadius:", .{d.corner_r});
            n.corner_r = d.corner_r;
        }
        if (d.corner_r > 0.01 and n.corner_cont != d.corner_cont) {
            const curve = if (d.corner_cont) surface.kCACornerCurveContinuous else surface.kCACornerCurveCircular;
            send(void, n.layer, "setCornerCurve:", .{curve});
            if (n.class == .lens) send(void, n.aux_d, "setCornerCurve:", .{curve});
            n.corner_cont = d.corner_cont;
        }
        if (d.corner_r > 0.01 and n.masked_corners != d.masked_corners) {
            send(void, n.layer, "setMaskedCorners:", .{d.masked_corners});
            if (n.class == .lens) send(void, n.aux_d, "setMaskedCorners:", .{d.masked_corners});
            n.masked_corners = d.masked_corners;
        }
        if (n.masks_to_bounds != d.masks_to_bounds) {
            send(void, n.layer, "setMasksToBounds:", .{d.masks_to_bounds});
            n.masks_to_bounds = d.masks_to_bounds;
        }
        if (n.border_w != d.border_w) {
            send(void, n.layer, "setBorderWidth:", .{d.border_w});
            n.border_w = d.border_w;
        }
        if (!eqlVec4(n.border_rgba, d.border_rgba)) {
            const bc = if (d.border_w > 0) surface.cgColorSRGB(d.border_rgba) else null;
            defer if (bc != null) surface.CGColorRelease(bc);
            send(void, n.layer, "setBorderColor:", .{bc});
            n.border_rgba = d.border_rgba;
        }

        switch (d.class) {
            .plain => self.applyPlain(n, d, bounds_changed),
            .clip, .glass_clip => self.applyClip(n, d),
            .gradient => self.applyGradient(n, d),
            .shape => self.applyShape(n, d),
            .glass, .lens => self.applyGlass(n, d, bounds_changed),
            .wave => self.applyWave(n, d, bounds_changed),
        }
    }

    fn applyPlain(_: *CaLayerTree, n: *RetainedNode, d: *const DesiredNode, bounds_changed: bool) void {
        if (!eqlVec4(n.bg_rgba, d.bg_rgba)) {
            const bg = surface.cgColorSRGB(d.bg_rgba);
            defer if (bg != null) surface.CGColorRelease(bg);
            send(void, n.layer, "setBackgroundColor:", .{bg});
            n.bg_rgba = d.bg_rgba;
        }
        bindSurface(n.layer, &n.contents_surf, d.contents_surf);
        if (d.contents_surf != null) {
            if (!eqlRect(n.contents_rect, d.contents_rect)) {
                send(void, n.layer, "setContentsRect:", .{d.contents_rect});
                n.contents_rect = d.contents_rect;
            }
            if (n.contents_scale != d.contents_scale) {
                send(void, n.layer, "setContentsScale:", .{d.contents_scale});
                n.contents_scale = d.contents_scale;
            }
            if (n.nearest_filter != d.nearest_filter) {
                const filt = if (d.nearest_filter) surface.kCAFilterNearest else surface.kCAFilterLinear;
                send(void, n.layer, "setMagnificationFilter:", .{filt});
                send(void, n.layer, "setMinificationFilter:", .{filt});
                n.nearest_filter = d.nearest_filter;
            }
        }

        if (d.is_shadow) {
            const geom_dirty = n.shadow_sig != d.shadow_sig or bounds_changed;
            if (geom_dirty) {
                if (d.shadow_inner) {
                    if (n.aux_c == null) {
                        n.aux_c = surface.makeTypedLayer("CALayer") catch null;
                        if (n.aux_c != null) send(void, n.layer, "addSublayer:", .{n.aux_c});
                    }
                    if (n.aux_c) |cast| {
                        send(void, cast, "setBounds:", .{d.bounds});
                        send(void, cast, "setPosition:", .{surface.CGPoint{ .x = 0, .y = 0 }});
                        const pad = d.shadow_radius * 3.0 + 16.0;
                        const outer = surface.CGRect{
                            .origin = .{ .x = -pad, .y = -pad },
                            .size = .{ .width = d.bounds.size.width + 2 * pad, .height = d.bounds.size.height + 2 * pad },
                        };
                        const path = if (d.shadow_has_cutout)
                            surface.createEvenOddCutoutPath(outer, d.shadow_cut_rect, d.shadow_cut_radii)
                        else
                            surface.createRoundedRectPath(outer, .{ 0, 0, 0, 0 });
                        defer if (path != null) surface.CGPathRelease(path);
                        const sc = surface.cgColorSRGB(d.shadow_rgba);
                        defer if (sc != null) surface.CGColorRelease(sc);
                        send(void, cast, "setShadowPath:", .{path});
                        send(void, cast, "setShadowColor:", .{sc});
                        send(void, cast, "setShadowRadius:", .{d.shadow_radius});
                        send(void, cast, "setShadowOffset:", .{surface.CGSize{ .width = 0, .height = 0 }});
                        send(void, cast, "setHidden:", .{false});
                    }
                    send(void, n.layer, "setShadowOpacity:", .{@as(f32, 0.0)});
                    send(void, n.layer, "setMask:", .{@as(Obj, null)});
                } else {
                    if (n.aux_c != null) send(void, n.aux_c, "setHidden:", .{true});
                    const path = surface.createRoundedRectPath(d.shadow_rect, d.shadow_radii);
                    defer if (path != null) surface.CGPathRelease(path);
                    const sc = surface.cgColorSRGB(d.shadow_rgba);
                    defer if (sc != null) surface.CGColorRelease(sc);
                    send(void, n.layer, "setShadowPath:", .{path});
                    send(void, n.layer, "setShadowColor:", .{sc});
                    send(void, n.layer, "setShadowRadius:", .{d.shadow_radius});
                    send(void, n.layer, "setShadowOffset:", .{surface.CGSize{ .width = 0, .height = 0 }});

                    if (d.shadow_has_cutout) {
                        if (n.aux_a == null) {
                            n.aux_a = surface.makeTypedLayer("CAShapeLayer") catch null;
                            if (n.aux_a != null) {
                                send(void, n.aux_a, "setFillRule:", .{surface.kCAFillRuleEvenOdd});
                                const white = surface.cgColorSRGB(.{ 1, 1, 1, 1 });
                                defer if (white != null) surface.CGColorRelease(white);
                                send(void, n.aux_a, "setFillColor:", .{white});
                            }
                        }
                        if (n.aux_a) |mask_sh| {
                            const mpath = surface.createEvenOddCutoutPath(d.bounds, d.shadow_cut_rect, d.shadow_cut_radii);
                            defer if (mpath != null) surface.CGPathRelease(mpath);
                            send(void, mask_sh, "setBounds:", .{d.bounds});
                            send(void, mask_sh, "setPosition:", .{surface.CGPoint{ .x = 0, .y = 0 }});
                            send(void, mask_sh, "setPath:", .{mpath});
                            send(void, n.layer, "setMask:", .{mask_sh});
                        }
                    } else {
                        send(void, n.layer, "setMask:", .{@as(Obj, null)});
                    }
                }
                n.shadow_sig = d.shadow_sig;
                n.shadow_opacity = -1;
            }
            if (n.shadow_opacity != d.shadow_opacity) {
                const target = if (d.shadow_inner) n.aux_c else n.layer;
                if (target != null) send(void, target, "setShadowOpacity:", .{d.shadow_opacity});
                n.shadow_opacity = d.shadow_opacity;
            }
        } else if (n.shadow_sig != 0) {
            send(void, n.layer, "setShadowOpacity:", .{@as(f32, 0.0)});
            send(void, n.layer, "setShadowPath:", .{@as(Obj, null)});
            send(void, n.layer, "setMask:", .{@as(Obj, null)});
            if (n.aux_c != null) send(void, n.aux_c, "setHidden:", .{true});
            n.shadow_sig = 0;
            n.shadow_opacity = 0;
        }
    }

    fn applyClip(_: *CaLayerTree, n: *RetainedNode, d: *const DesiredNode) void {
        if (d.clip_mask_surf != null) {
            if (n.aux_a == null) {
                n.aux_a = surface.makeTypedLayer("CALayer") catch null;
                if (n.aux_a != null) send(void, n.aux_a, "setContentsGravity:", .{surface.string("resize")});
            }
            if (n.aux_a) |ml| {
                if (n.mask_surf != d.clip_mask_surf) {
                    bindSurface(ml, &n.mask_surf, d.clip_mask_surf);
                    send(void, ml, "setContentsScale:", .{d.contents_scale});
                    send(void, n.layer, "setMask:", .{ml});
                }
                send(void, ml, "setPosition:", .{d.clip_mask_pos});
                send(void, ml, "setBounds:", .{d.clip_mask_bounds});
            }
        } else if (n.mask_surf != null) {
            send(void, n.layer, "setMask:", .{@as(Obj, null)});
            bindSurface(n.aux_a, &n.mask_surf, null);
        }
    }

    fn applyGradient(self: *CaLayerTree, n: *RetainedNode, d: *const DesiredNode) void {
        if (n.grad_sig == d.grad_sig) return;
        n.grad_sig = d.grad_sig;

        const gtype = switch (d.grad_kind) {
            .axial => surface.kCAGradientLayerAxial,
            .radial => surface.kCAGradientLayerRadial,
            .conic => surface.kCAGradientLayerConic,
        };
        send(void, n.layer, "setType:", .{gtype});
        send(void, n.layer, "setStartPoint:", .{d.grad_start});
        send(void, n.layer, "setEndPoint:", .{d.grad_end});

        const stops = self.grad_stops.items[d.grad_stop_start..][0..d.grad_stop_len];
        var col_stack: [32]Obj = undefined;
        var loc_stack: [32]Obj = undefined;
        const count = @min(stops.len, col_stack.len);
        for (0..count) |i| {
            const s = stops[i];
            col_stack[i] = surface.CGColorCreateSRGB(
                std.math.clamp(@as(f64, s.color[0]), 0.0, 1.0),
                std.math.clamp(@as(f64, s.color[1]), 0.0, 1.0),
                std.math.clamp(@as(f64, s.color[2]), 0.0, 1.0),
                std.math.clamp(@as(f64, s.color[3]), 0.0, 1.0),
            );
            loc_stack[i] = surface.nsNumberDouble(@as(f64, s.at));
        }
        defer for (0..count) |i| if (col_stack[i] != null) surface.CGColorRelease(col_stack[i]);

        const cols_arr = surface.cfArray(col_stack[0..count]);
        defer if (cols_arr != null) surface.CFRelease(cols_arr);
        const locs_arr = surface.cfArray(loc_stack[0..count]);
        defer if (locs_arr != null) surface.CFRelease(locs_arr);
        send(void, n.layer, "setColors:", .{cols_arr});
        send(void, n.layer, "setLocations:", .{locs_arr});

        if (d.grad_stroke_mask) {
            if (n.aux_a == null) {
                n.aux_a = surface.makeTypedLayer("CAShapeLayer") catch null;
                if (n.aux_a != null) {
                    const white = surface.cgColorSRGB(.{ 1, 1, 1, 1 });
                    defer if (white != null) surface.CGColorRelease(white);
                    send(void, n.aux_a, "setFillColor:", .{@as(Obj, null)});
                    send(void, n.aux_a, "setStrokeColor:", .{white});
                }
            }
            if (n.aux_a) |mask_sh| {
                const half = d.grad_stroke_w * 0.5;
                const inset_rect = surface.CGRect{
                    .origin = .{ .x = half, .y = half },
                    .size = .{
                        .width = @max(0.0, d.bounds.size.width - d.grad_stroke_w),
                        .height = @max(0.0, d.bounds.size.height - d.grad_stroke_w),
                    },
                };
                const inset_r = [4]f64{
                    @max(0.0, d.grad_stroke_radii[0] - half),
                    @max(0.0, d.grad_stroke_radii[1] - half),
                    @max(0.0, d.grad_stroke_radii[2] - half),
                    @max(0.0, d.grad_stroke_radii[3] - half),
                };
                const path = surface.createRoundedRectPath(inset_rect, inset_r);
                defer if (path != null) surface.CGPathRelease(path);
                send(void, mask_sh, "setBounds:", .{d.bounds});
                send(void, mask_sh, "setPosition:", .{surface.CGPoint{ .x = 0, .y = 0 }});
                send(void, mask_sh, "setLineWidth:", .{d.grad_stroke_w});
                send(void, mask_sh, "setPath:", .{path});
                send(void, n.layer, "setMask:", .{mask_sh});
            }
        } else {
            send(void, n.layer, "setMask:", .{@as(Obj, null)});
        }
    }

    fn applyShape(_: *CaLayerTree, n: *RetainedNode, d: *const DesiredNode) void {
        if (n.shape_sig == d.shape_sig) return;
        n.shape_sig = d.shape_sig;

        const has_stroke = d.shape_line_w > 0 and d.shape_stroke_rgba[3] > 0.0001;
        const half = if (has_stroke) d.shape_line_w * 0.5 else 0.0;
        const rect = surface.CGRect{
            .origin = .{ .x = half, .y = half },
            .size = .{
                .width = @max(0.0, d.bounds.size.width - 2.0 * half),
                .height = @max(0.0, d.bounds.size.height - 2.0 * half),
            },
        };
        const r = [4]f64{
            @max(0.0, d.shape_radii[0] - half),
            @max(0.0, d.shape_radii[1] - half),
            @max(0.0, d.shape_radii[2] - half),
            @max(0.0, d.shape_radii[3] - half),
        };
        const path = surface.createRoundedRectPath(rect, r);
        defer if (path != null) surface.CGPathRelease(path);
        send(void, n.layer, "setPath:", .{path});

        const fc = surface.cgColorSRGB(d.shape_fill_rgba);
        defer if (fc != null) surface.CGColorRelease(fc);
        send(void, n.layer, "setFillColor:", .{fc});

        const sc = if (has_stroke) surface.cgColorSRGB(d.shape_stroke_rgba) else null;
        defer if (sc != null) surface.CGColorRelease(sc);
        send(void, n.layer, "setStrokeColor:", .{sc});
        send(void, n.layer, "setLineWidth:", .{d.shape_line_w});

        if (d.shape_dashed and d.shape_dash_len > 0.1) {
            const pat = [_]Obj{ surface.nsNumberDouble(d.shape_dash_len), surface.nsNumberDouble(d.shape_dash_len) };
            const arr = surface.cfArray(&pat);
            defer if (arr != null) surface.CFRelease(arr);
            send(void, n.layer, "setLineDashPattern:", .{arr});
        } else {
            send(void, n.layer, "setLineDashPattern:", .{@as(Obj, null)});
        }
    }

    fn applyGlass(_: *CaLayerTree, n: *RetainedNode, d: *const DesiredNode, bounds_changed: bool) void {
        if (bounds_changed) {
            if (n.aux_a != null) {
                send(void, n.aux_a, "setBounds:", .{d.bounds});
                send(void, n.aux_a, "setPosition:", .{surface.CGPoint{ .x = 0, .y = 0 }});
            }
            if (n.aux_b != null) {
                send(void, n.aux_b, "setBounds:", .{d.bounds});
                send(void, n.aux_b, "setPosition:", .{surface.CGPoint{ .x = 0, .y = 0 }});
            }
            if (n.class == .lens) {
                send(void, n.aux_c, "setBounds:", .{d.bounds});
                send(void, n.aux_d, "setBounds:", .{d.bounds});
            }
        }
        if (n.filter_sig != d.glass_filter_sig) {
            if (n.aux_a) |bk| {
                send(void, bk, "setValue:forKey:", .{ surface.nsNumberDouble(d.glass_scale), surface.string("scale") });
                const lens = if (d.glass_lens) |l| l.filter(d.glass_blur_pt) else null;
                const filters = surface.makeBackdropFilters(d.glass_blur_pt, d.glass_sat, d.glass_bri, lens);
                defer if (filters != null) surface.CFRelease(filters);
                send(void, bk, "setFilters:", .{filters});
            }
            n.filter_sig = d.glass_filter_sig;
        }
        if (!eqlVec4(n.tint_rgba, d.glass_tint)) {
            if (n.aux_b) |tint_layer| {
                const col = surface.cgColorSRGB(d.glass_tint);
                defer if (col != null) surface.CGColorRelease(col);
                send(void, tint_layer, "setBackgroundColor:", .{col});
            }
            n.tint_rgba = d.glass_tint;
        }
    }

    const FrameRateRange = extern struct { minimum: f32 = 30, maximum: f32 = 60, preferred: f32 = 60 };

    fn runWaveAnimation(target: Obj, animation: Obj, name: [:0]const u8) void {
        send(void, animation, "setDuration:", .{theme_wave_seconds});
        send(void, animation, "setPreferredFrameRateRange:", .{FrameRateRange{}});
        send(void, target, "addAnimation:forKey:", .{ animation, surface.string(name) });
    }

    /// The model layer holds the final state. Replaying the same scene for
    /// input or a streaming response must not restart the in-flight reveal.
    fn revealBackground(n: *RetainedNode, d: *const DesiredNode) void {
        if (surface.get(d.wave_t0, "superlayer") == n.aux_b and
            surface.get(d.wave_t1, "superlayer") == n.aux_a) return;
        send(void, n.aux_a, "addSublayer:", .{d.wave_t1});
        send(void, n.aux_b, "addSublayer:", .{d.wave_t0});
        const initial = surface.CGPathCreateWithEllipseInRect(.{
            .origin = .{ .x = d.wave_origin.x - 0.01, .y = d.wave_origin.y - 0.01 },
            .size = .{ .width = 0.02, .height = 0.02 },
        }, null);
        defer if (initial != null) surface.CGPathRelease(initial);
        const r = d.wave_radius;
        const final = surface.CGPathCreateWithEllipseInRect(.{
            .origin = .{ .x = d.wave_origin.x - r, .y = d.wave_origin.y - r },
            .size = .{ .width = 2 * r, .height = 2 * r },
        }, null);
        defer if (final != null) surface.CGPathRelease(final);
        const path = send(Obj, surface.class("CABasicAnimation"), "animationWithKeyPath:", .{surface.string("path")});
        const ease = send(Obj, surface.class("CAMediaTimingFunction"), "functionWithControlPoints::::", .{
            @as(f32, 0.22), @as(f32, 0.85), @as(f32, 0.32), @as(f32, 1),
        });
        send(void, path, "setFromValue:", .{initial});
        send(void, path, "setToValue:", .{final});
        send(void, path, "setTimingFunction:", .{ease});
        for ([_]Obj{ n.aux_c, n.aux_d }) |shape| {
            send(void, shape, "setPath:", .{final});
            runWaveAnimation(shape, path, "theme.reveal");
        }
        const stroke = surface.cgColorSRGB(d.wave_ring_rgba);
        defer if (stroke != null) surface.CGColorRelease(stroke);
        send(void, n.aux_d, "setStrokeColor:", .{stroke});
        send(void, n.aux_d, "setLineWidth:", .{@as(f64, 2.5)});
        send(void, n.aux_d, "setOpacity:", .{@as(f32, 0)});
        send(void, n.aux_d, "setHidden:", .{false});
        var values: [9]Obj = undefined;
        for (&values, 0..) |*v, i| {
            const t = @as(f64, @floatFromInt(i)) / 8;
            v.* = surface.nsNumberDouble((1 - t) * (1 - t) * @min(1, t * 8));
        }
        const opacity = send(Obj, surface.class("CAKeyframeAnimation"), "animationWithKeyPath:", .{surface.string("opacity")});
        const levels = surface.cfArray(&values) orelse return;
        defer surface.CFRelease(levels);
        send(void, opacity, "setValues:", .{levels});
        runWaveAnimation(n.aux_d, opacity, "theme.ring");
    }

    fn applyWave(_: *CaLayerTree, n: *RetainedNode, d: *const DesiredNode, bounds_changed: bool) void {
        if (bounds_changed) {
            inline for (.{ n.aux_a, n.aux_b, n.aux_c, n.aux_d }) |sub| {
                if (sub != null) {
                    send(void, sub, "setBounds:", .{d.bounds});
                    send(void, sub, "setPosition:", .{surface.CGPoint{ .x = 0, .y = 0 }});
                }
            }
        }
        if (d.wave_layers) {
            n.clearWaveSurfaces();
            return revealBackground(n, d);
        }
        if (n.aux_a) |l1| {
            bindSurface(l1, &n.wave_surfs[1], d.wave_t1);
            send(void, l1, "setContentsScale:", .{d.contents_scale});
        }
        if (n.aux_b) |l0| {
            bindSurface(l0, &n.wave_surfs[0], d.wave_t0);
            send(void, l0, "setContentsScale:", .{d.contents_scale});
        }
        const r = @max(0.0, d.wave_radius);
        const circle = surface.CGRect{
            .origin = .{ .x = d.wave_origin.x - r, .y = d.wave_origin.y - r },
            .size = .{ .width = 2.0 * r, .height = 2.0 * r },
        };
        const cpath = surface.CGPathCreateWithEllipseInRect(circle, null);
        defer if (cpath != null) surface.CGPathRelease(cpath);
        if (n.aux_c) |mask_sh| send(void, mask_sh, "setPath:", .{cpath});
        if (n.aux_d) |ring_sh| {
            if (d.wave_ring_alpha > 0.03 and r > 6.0) {
                const rc = surface.cgColorSRGB(d.wave_ring_rgba);
                defer if (rc != null) surface.CGColorRelease(rc);
                send(void, ring_sh, "setHidden:", .{false});
                send(void, ring_sh, "setPath:", .{cpath});
                send(void, ring_sh, "setStrokeColor:", .{rc});
                send(void, ring_sh, "setLineWidth:", .{@as(f64, 2.5)});
            } else {
                send(void, ring_sh, "setHidden:", .{true});
            }
        }
    }
};

test "native CA retains the moving clear lens and updates its shape and frost independently" {
    const t = std.testing;
    const ar = surface.Pool.init();
    defer ar.deinit();
    surface.Transaction.begin();
    defer surface.Transaction.commit();
    var tree = CaLayerTree{};
    defer tree.deinit();
    try tree.ensureContainerInTransaction(null, 400, 300, 2, @splat(0));

    const Frame = struct {
        i: Instance = std.mem.zeroes(Instance),
        b: Batch = std.mem.zeroes(Batch),
        bk: Backdrop = std.mem.zeroes(Backdrop),

        fn apply(f: *@This(), s: *CaLayerTree) !RetainedNode {
            s.desired.clearRetainingCapacity();
            s.occ_counts.clearRetainingCapacity();
            var order: usize = 0;
            var compiled = f.i;
            compiled.grad[0] = 2;
            if (f.b.effect_id == 1) compiled.resolveGlass(&f.bk);
            try s.emitGlassOrBlurNode(&compiled, &f.b, &.{f.bk}, .{}, 2, &order, .{
                .ctx = s,
                .get = unusedTexture,
                .mark_sample = unusedSample,
            });
            _ = try s.reconcile(CaLayerTree.acquireOrCreate);
            return s.active.items[0];
        }
        fn unusedTexture(_: *const anyopaque, _: u64) TextureInfo {
            unreachable;
        }
        fn unusedSample(_: *const anyopaque, _: usize, _: u64) void {
            unreachable;
        }
        fn input(n: RetainedNode, index: usize, key: [:0]const u8) !f64 {
            const filters = surface.get(n.aux_a, "filters");
            try t.expect(index < send(usize, filters, "count", .{}));
            const filter = send(Obj, filters, "objectAtIndex:", .{index});
            try t.expect(send(bool, surface.get(filter, "inputKeys"), "containsObject:", .{surface.string(key)}));
            const value = send(Obj, filter, "valueForKey:", .{surface.string(key)});
            return send(f64, value, "doubleValue", .{});
        }
        fn expectBlur(n: RetainedNode, radius: f64) !void {
            const opacity: f64 = if (radius > 0) 1 else 0;
            try t.expectEqual(radius, try input(n, 0, "inputBlurRadius"));
            inline for (.{ "0", "1", "2", "3" }) |i| {
                try t.expectEqual(opacity, try input(n, 0, "inputBlurOpacity" ++ i));
            }
            if (glass.support().fifth_blur_stop)
                try t.expectEqual(opacity, try input(n, 0, "inputBlurOpacity4"));
            if (glass.support().bleed and radius > 0)
                try t.expectEqual(radius, try input(n, 0, "inputBleedBlurRadius"));
            try t.expectEqual(@as(f64, 0), try input(n, 0, "inputRefractionOpacity"));
        }
    };
    var frame = Frame{};
    frame.i.rect = .{ 20, 40, 200, 80 };
    frame.i.radii = @splat(40);
    frame.i.inner = .{ 20, 32, 0.42, 3.3 };
    frame.i.params = .{ 6, 0, 1, 1 };
    frame.i.color2 = .{ 0, 1, 1, 1 };
    frame.i.border = .{ 0.48, -0.88, 1, 0.22 };
    frame.b.effect_id = 1;
    frame.b.backdrop_index = 1;
    const clear = try frame.apply(&tree);
    const caps = glass.support();
    var clear_amount: f64 = 0;
    if (!caps.refraction) {
        try t.expectEqual(NodeClass.plain, clear.class);
        try t.expect(clear.border_w > 0);
    } else {
        try t.expectEqual(NodeClass.lens, clear.class);
        try t.expectEqual(@as(f64, 1), tree.desired.items[0].glass_scale);
        const height = try Frame.input(clear, 0, "inputInnerRefractionHeight");
        const amount = try Frame.input(clear, 0, "inputInnerRefractionAmount");
        try t.expectEqual(@as(f64, 10), height);
        try t.expectApproxEqAbs(@as(f64, -16), amount, 0.001);
        if (caps.dispersion) {
            const separation = try Frame.input(clear, 0, "inputAberrationAmount");
            try t.expect(separation > 0 and separation < 1);
            try t.expect(try Frame.input(clear, 0, "inputAberrationHeight") <= height * 0.55);
        }
        if (caps.bevel) {
            try t.expect(try Frame.input(clear, 0, "inputKeyFillHighlightAmount") > 0);
            try t.expect(try Frame.input(clear, 0, "inputKeyFillHighlightColorBias") > 0.5);
            try t.expectEqual(@as(f64, 0), clear.border_w);
        }
        try Frame.expectBlur(clear, 0);
        frame.i.rect[0] += 48;
        const moved = try frame.apply(&tree);
        try t.expectEqual(clear.layer, moved.layer);
        try t.expectEqual(clear.aux_d, moved.aux_d);
        try t.expectEqual(clear.filter_sig, moved.filter_sig);
        frame.i.radii = @splat(24);
        const reshaped = try frame.apply(&tree);
        try t.expectEqual(@as(f64, 12), send(f64, reshaped.aux_d, "cornerRadius", .{}));
        try t.expectEqual(@as(f64, 10), try Frame.input(reshaped, 0, "inputInnerRefractionHeight"));
        frame.i.inner[1] = 20;
        const settling = try frame.apply(&tree);
        clear_amount = try Frame.input(settling, 0, "inputInnerRefractionAmount");
        try t.expect(clear_amount < 0 and clear_amount > amount);
    }
    frame.bk.has_blur = 1;
    frame.bk.down.down = 4;
    frame.bk.blur_h.sigma = 3;
    frame.i.color = .{ 0.97, 0.97, 0.98, 0.60 };
    frame.i.color2 = .{ 0.18, 0.95, 1, 0.94 };
    const frosted = try frame.apply(&tree);
    if (caps.refraction) {
        try t.expectEqual(clear.layer, frosted.layer);
        const filters = surface.get(frosted.aux_a, "filters");
        // A second filter is only needed for saturation on older systems.
        try t.expectEqual(@as(usize, if (caps.face_fill) 1 else 2), send(usize, filters, "count", .{}));
        // A sharp sample at even the last stop exposes glyphs during scroll.
        try Frame.expectBlur(frosted, 3);
        if (caps.dispersion) try t.expectEqual(@as(f64, 0), try Frame.input(frosted, 0, "inputAberrationAmount"));
        const amount = try Frame.input(frosted, 0, "inputInnerRefractionAmount");
        const height = try Frame.input(frosted, 0, "inputInnerRefractionHeight");
        try t.expect(amount < 0 and @abs(amount) < @abs(clear_amount));
        try t.expectEqual(@as(f64, 10), height);
        if (caps.bevel) {
            try t.expect(try Frame.input(frosted, 0, "inputKeyFillHighlightAmount") > 0);
        }
        if (caps.bleed) {
            try t.expectEqual(amount, try Frame.input(frosted, 0, "inputBleedAmount"));
            try t.expect(try Frame.input(frosted, 0, "inputBleedOpacity") > 0.5);
            try t.expectEqual(@as(f64, 0), try Frame.input(frosted, 0, "inputBleedDarkenBlend"));
            try t.expect(try Frame.input(frosted, 0, "inputBleedDistance0") < 0);
        }
        if (caps.face_fill) {
            try t.expectEqual([4]f32{ 0, 0, 0, 0 }, frosted.tint_rgba);
            try t.expectApproxEqAbs(@as(f64, 0.18), try Frame.input(frosted, 0, "inputFaceColorMatrixBlack"), 0.002);
            try t.expectApproxEqAbs(@as(f64, 0.95), try Frame.input(frosted, 0, "inputFaceColorMatrixWhite"), 0.002);
            try t.expectApproxEqAbs(@as(f64, (0.95 - 0.18) * 0.94), try Frame.input(frosted, 0, "inputFaceColorMatrixSaturation"), 0.002);
        } else {
            try t.expectApproxEqAbs(@as(f64, 0.94), try Frame.input(frosted, 1, "inputAmount"), 0.01);
        }
        frame.i.rect[0] += 24;
        const moved = try frame.apply(&tree);
        try t.expectEqual(frosted.filter_sig, moved.filter_sig);
        try Frame.expectBlur(moved, 3);
        if (caps.face_fill) {
            // A darker face narrows the chroma interval as well.
            frame.i.color = .{ 0.11, 0.12, 0.16, 0.50 };
            frame.i.color2 = .{ 0.11, 0.66, 1, 0.94 };
            const dark = try frame.apply(&tree);
            try t.expectEqual(moved.layer, dark.layer);
            try t.expectApproxEqAbs(@as(f64, 0.66), try Frame.input(dark, 0, "inputFaceColorMatrixWhite"), 0.002);
            try t.expectApproxEqAbs(@as(f64, (0.66 - 0.11) * 0.94), try Frame.input(dark, 0, "inputFaceColorMatrixSaturation"), 0.002);
            if (caps.face_max_luma) {
                try t.expectEqual(@as(f64, 1), try Frame.input(dark, 0, "inputFaceColorMatrixMaxLuma"));
                try t.expectEqual(@as(f64, 1), try Frame.input(dark, 0, "inputFaceColorMatrixMaxLumaSDR"));
            }
            if (caps.bleed) {
                try t.expectEqual(@as(f64, 0), try Frame.input(dark, 0, "inputBleedDarkenBlend"));
            }
            try t.expectEqual(amount, try Frame.input(dark, 0, "inputInnerRefractionAmount"));
            try Frame.expectBlur(dark, 3);
        }
        frame.i.radii = @splat(12);
        const tight = try frame.apply(&tree);
        try Frame.expectBlur(tight, 3);
        try t.expectEqual(@as(f64, 6), try Frame.input(tight, 0, "inputInnerRefractionHeight"));
        try t.expect(@abs(try Frame.input(tight, 0, "inputInnerRefractionAmount")) < @abs(amount));
        // A square header still has a bevel along its straight edges.
        frame.i.radii = @splat(0);
        frame.i.inner[2] = 0;
        const header = try frame.apply(&tree);
        try t.expectEqual(NodeClass.lens, header.class);
        try Frame.expectBlur(header, 3);
        try t.expectEqual(height, try Frame.input(header, 0, "inputInnerRefractionHeight"));
        if (caps.bleed) {
            try t.expect(try Frame.input(header, 0, "inputBleedOpacity") > 0.5);
        }
        frame.i.radii = @splat(24);
        frame.i.inner[2] = 0.42;
        // Light blur runs at native resolution and must still cover the rim.
        frame.bk.blur_h.sigma = 0.75;
        const light = try frame.apply(&tree);
        try t.expectEqual(frosted.layer, light.layer);
        try t.expectEqual(@as(f64, 1), tree.desired.items[0].glass_scale);
        try Frame.expectBlur(light, 0.75);
        const partial = if (caps.dispersion) try Frame.input(light, 0, "inputAberrationAmount") else 0;
        frame.i.color = @splat(0);
        frame.i.color2 = .{ 0, 1, 1, 1 };
        frame.bk.has_blur = 0;
        const clear_again = try frame.apply(&tree);
        try t.expectEqual(clear_amount, try Frame.input(clear_again, 0, "inputInnerRefractionAmount"));
        try t.expectEqual(frosted.layer, clear_again.layer);
        try Frame.expectBlur(clear_again, 0);
        if (caps.dispersion) {
            try t.expect(partial > 0 and partial < try Frame.input(clear_again, 0, "inputAberrationAmount"));
        }
        frame.bk.blur_h.sigma = 3;
        frame.bk.has_blur = 1;
    } else {
        try t.expectEqual(@as(f64, 6), try Frame.input(frosted, 0, "inputRadius"));
        try t.expectEqual(@as(f64, 1), try Frame.input(frosted, 0, "inputNormalizeEdges"));
    }
    frame.i.color[3] = 1;
    try t.expectEqual(NodeClass.plain, (try frame.apply(&tree)).class);
    frame.b.effect_id = 2;
    frame.i.color2 = @splat(0); // Plain blur stores its tint opacity here.
    const plain_blur = try frame.apply(&tree);
    try t.expectEqual(NodeClass.glass, plain_blur.class);
    try t.expectEqual(@as(f64, 6), try Frame.input(plain_blur, 0, "inputRadius"));
    try t.expectEqual(@as(f64, 1), try Frame.input(plain_blur, 0, "inputNormalizeEdges"));
}

test "scrolling a floating pill into view preserves the composer and header backdrops" {
    const t = std.testing;
    const ar = surface.Pool.init();
    defer ar.deinit();
    surface.Transaction.begin();
    defer surface.Transaction.commit();
    var pool = surface.SurfacePool{};
    defer pool.deinit();
    var text = TextSurfaceCache{};
    defer text.deinit(&pool);
    var images = ImageSurfaceCache{};
    defer images.deinit(&pool);
    var tree = CaLayerTree{ .is_overlay = true };
    defer tree.deinit();

    const NoTextures = struct {
        fn get(_: *const anyopaque, _: u64) TextureInfo {
            unreachable;
        }
        fn mark(_: *const anyopaque, _: usize, _: u64) void {
            unreachable;
        }
    };
    const lookup = ResourceLookup{ .ctx = &tree, .get = NoTextures.get, .mark_sample = NoTextures.mark };
    var bk = std.mem.zeroes(Backdrop);
    bk.has_blur = 1;
    bk.down.down = 4;
    bk.blur_h.sigma = 3;
    const rects = [_]Rect{
        .{ 80, 220, 1440, 48 }, // Variable row count in the same viewport
        .{ 700, 760, 200, 64 }, // Scroll to bottom
        .{ 80, 880, 1440, 236 }, // Composer
        .{ 36, 120, 1528, 86 }, // Header
    };
    var insts = std.mem.zeroes([rects.len]Instance);
    var batches = std.mem.zeroes([rects.len]Batch);
    for (rects, &insts, &batches, 0..) |q, *inst, *batch, i| {
        batch.start = @intCast(i);
        batch.count = 1;
        batch.scissor = .{ .left = 36, .top = 120, .right = 1564, .bottom = 1160 };
        inst.rect = q;
        inst.transform1[3] = 3;
        inst.color = .{ 1, 1, 1, if (i == 3) 0.24 else 0.5 };
        inst.params[3] = 1;
        if (i == 0) continue;
        batch.effect_id = 1;
        batch.backdrop_index = 1;
        inst.params[0] = 6;
        inst.radii = @splat(if (i == 3) 0 else 28);
        inst.inner = .{ 20, 32, 0.42, 3.3 };
        inst.color2 = .{ 0, 1, 1, 1 };
        inst.border = .{ 0.48, -0.88, 1, 0.22 };
        inst.grad[0] = 2;
        inst.resolveGlass(&bk);
    }
    var list = std.mem.zeroes(List);
    list.width = 1600;
    list.height = 1200;
    list.instances = @ptrCast(&insts);
    list.instance_count = insts.len;
    list.batches = &batches;
    list.batch_count = batches.len;
    list.backdrops = @ptrCast(&bk);
    list.backdrop_count = 1;
    var previous: [3]?RetainedNode = @splat(null);
    var clip_z: [3]f64 = undefined;
    for (0..8) |frame| {
        batches[0].count = @intCast(frame % 2);
        batches[1].count = @intCast((frame / 2) % 2);
        // While the pill scales in, another row can enter ahead of it.
        insts[1].rect = if (frame % 4 == 2) .{ 710, 766, 180, 57.6 } else rects[1];
        if (batches[1].count == 0) previous[0] = null;
        _ = try tree.syncInTransaction(null, &list, 2, lookup, &text, &images, frame + 1, &pool);
        var index: usize = if (batches[1].count == 0) 1 else 0;
        var prev_z = -std.math.inf(f64);
        for (tree.active.items) |node| {
            if (node.parent_layer == tree.container) {
                try t.expect(node.z_pos > prev_z);
                prev_z = node.z_pos;
            }
            if (node.class != .glass and node.class != .lens) continue;
            if (node.class == .lens) {
                const filters = surface.get(node.aux_a, "filters");
                try t.expectEqual(@as(usize, 1), send(usize, filters, "count", .{}));
                const filter = send(Obj, filters, "objectAtIndex:", .{@as(usize, 0)});
                const source = send(Obj, filter, "valueForKey:", .{surface.string("inputSourceSublayerName")});
                try t.expect(send(bool, source, "isEqual:", .{surface.get(node.aux_c, "name")}));
                try t.expect(eqlRect(node.bounds, send(surface.CGRect, node.aux_c, "bounds", .{})));
                try t.expect(eqlRect(node.bounds, send(surface.CGRect, node.aux_d, "bounds", .{})));
                if (surface.respondsTo(node.aux_a, "setSourceSublayerDefinesBounds:"))
                    try t.expect(send(bool, node.aux_a, "sourceSublayerDefinesBounds", .{}));
                if (surface.respondsTo(node.aux_a, "setDisableFilterCache:"))
                    try t.expect(send(bool, node.aux_a, "disableFilterCache", .{}));
            }
            const parent_z = send(f64, node.parent_layer, "zPosition", .{});
            if (previous[index]) |before| {
                try t.expectEqual(before.layer, node.layer);
                try t.expectEqual(before.parent_layer, node.parent_layer);
                try t.expectEqual(before.aux_a, node.aux_a);
                // Refraction is clamped to the short side of a scaling lens.
                if (eqlRect(before.bounds, node.bounds)) try t.expectEqual(before.filter_sig, node.filter_sig);
                try t.expectEqual(before.z_pos, node.z_pos);
                try t.expectEqual(clip_z[index], parent_z);
            }
            previous[index] = node;
            clip_z[index] = parent_z;
            index += 1;
        }
        try t.expectEqual(previous.len, index);
    }
}

test "a cached surface cannot be reused until every layer has let go" {
    const t = std.testing;
    const ar = surface.Pool.init();
    defer ar.deinit();
    var pool: surface.SurfacePool = .{};
    defer pool.deinit();
    var a = try createNode(.plain);
    defer a.deinit();
    var b = try createNode(.plain);
    defer b.deinit();
    const s = try pool.acquire(64, 32);
    bindSurface(a.layer, &a.contents_surf, s);
    bindSurface(a.layer, &a.contents_surf, s);
    bindSurface(b.layer, &b.contents_surf, s);
    pool.recycle(s, 64, 32);
    try t.expect(surface.IOSurfaceIsInUse(s));
    try t.expect(!pool.entries[0].is_volatile);
    const other = try pool.acquire(64, 32);
    defer surface.CFRelease(other);
    try t.expect(other != s);
    a.park();
    try t.expect(surface.IOSurfaceIsInUse(s));
    bindSurface(b.layer, &b.contents_surf, other);
    try t.expect(!surface.IOSurfaceIsInUse(s));
    pool.trim(false);
    try t.expect(pool.entries[0].is_volatile);
    const reused = try pool.acquire(64, 32);
    defer surface.CFRelease(reused);
    try t.expectEqual(s, reused);
    try t.expect(surface.IOSurfaceIsInUse(other));
    b.deinit();
    try t.expect(!surface.IOSurfaceIsInUse(other));
}

test "wide text surface buckets preserve the entire row without doubling its height" {
    const t = std.testing;
    for ([_]u32{ 1, 32, 65, 256, 513, 1024, 2037, 16384 }) |w| {
        for ([_]u32{ 1, 16, 32, 34, 63, 72, 132, 16384 }) |h| {
            const sz = textSurfaceSize(w, h);
            try t.expect(sz.w >= w and sz.h >= h);
            try t.expect(sz.w % 16 == 0 and sz.w - w < 64);
            try t.expect(sz.h - h < 16);
        }
    }
    const wide = textSurfaceSize(2048, 34);
    try t.expectEqual(@as(u32, 36), wide.h);
}

test "native conic stops preserve physical rays on wide, tall and square layers" {
    const t = std.testing;
    const tau: f64 = 2 * std.math.pi;
    for ([_][2]f64{ .{ 800, 100 }, .{ 100, 800 }, .{ 256, 256 } }) |size| {
        const w = size[0];
        const h = size[1];
        for ([_]f64{ 0, tau / 8, tau * 0.93, -tau * 0.4 }) |start| {
            var stops = std.mem.zeroes([17]GradStopData);
            for (&stops, 0..) |*stop, i| stop.at = num(i) / 16;
            projectConicStops(&stops, w, h, start);
            try t.expectEqual(0, stops[0].at);
            try t.expectEqual(1, stops[16].at);
            const origin = std.math.atan2(@sin(start) / w, @cos(start) / h);
            for (stops, 0..) |stop, i| {
                if (i > 0) try t.expect(stop.at > stops[i - 1].at);
                const ray = origin + tau * @as(f64, stop.at);
                const actual = std.math.atan2(w * @sin(ray), h * @cos(ray));
                const expected = start + tau * @as(f64, @floatFromInt(i)) / 16;
                try t.expectApproxEqAbs(@sin(expected), @sin(actual), 0.00001);
                try t.expectApproxEqAbs(@cos(expected), @cos(actual), 0.00001);
            }
        }
    }
}

test "native CA translates a clipped row without replacing its box, gradient or shadow" {
    const t = std.testing;
    const ar = surface.Pool.init();
    defer ar.deinit();

    const root = try surface.makeTypedLayer("CALayer");
    defer surface.objc_release(root);
    send(void, root, "setBounds:", .{surface.CGRect{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 400, .height = 300 } }});
    send(void, root, "setGeometryFlipped:", .{true});

    var sp = surface.SurfacePool{};
    defer sp.deinit();
    var text_cache = TextSurfaceCache{};
    defer text_cache.deinit(&sp);
    var img_cache = ImageSurfaceCache{};
    defer img_cache.deinit(&sp);
    var tree = CaLayerTree{ .z_pos = 0.0, .is_overlay = false };
    defer tree.deinit();

    var insts = std.mem.zeroes([3]Instance);
    // 0: rounded box with border
    insts[0].rect = .{ 20, 20, 200, 100 };
    insts[0].radii = .{ -14, -14, -14, -14 };
    insts[0].color = .{ 0.1, 0.2, 0.3, 1.0 };
    insts[0].border = .{ 1, 1, 1, 0.2 };
    insts[0].uv = .{ 2, 2, 2, 2 };
    insts[0].params = .{ 0, 0, 0, 1 };
    insts[0].transform1[3] = 3;
    // 1: Oklab linear gradient box
    insts[1].rect = .{ 20, 140, 200, 80 };
    insts[1].radii = .{ 8, 8, 8, 8 };
    insts[1].color = .{ 0.9, 0.2, 0.3, 1.0 };
    insts[1].color2 = .{ 0.1, 0.5, 0.9, 1.0 };
    insts[1].grad = .{ 20, 140, 220, 220 };
    insts[1].params = .{ 0, 0, 2, 1 };
    insts[1].transform1[3] = 3;
    // 2: outer shadow with cutout
    insts[2].rect = .{ 260, 40, 100, 80 };
    insts[2].radii = .{ 12, 12, 12, 12 };
    insts[2].uv = .{ 260, 40, 100, 80 };
    insts[2].inner = .{ 12, 12, 12, 12 };
    insts[2].color = .{ 0, 0, 0, 0.4 };
    insts[2].params = .{ 1, 0, 10, 1 };
    insts[2].transform1[3] = 3;

    var batch = std.mem.zeroes(Batch);
    batch.start = 0;
    batch.count = 3;
    batch.scissor = .{ .left = 0, .top = 8, .right = 800, .bottom = 300 };
    batch.bounds = Box.full(800, 600);

    var list = std.mem.zeroes(List);
    list.width = 800;
    list.height = 600;
    list.clear_rgba = .{ 0.05, 0.07, 0.11, 1.0 };
    list.instances = @ptrCast(&insts);
    list.instance_count = 3;
    list.batches = @ptrCast(&batch);
    list.batch_count = 1;

    const dummy_lookup = ResourceLookup{
        .ctx = &tree,
        .get = struct {
            fn f(_: *const anyopaque, _: u64) TextureInfo {
                return .{};
            }
        }.f,
        .mark_sample = struct {
            fn f(_: *const anyopaque, _: usize, _: u64) void {}
        }.f,
    };

    surface.Transaction.begin();
    const s1 = try tree.syncInTransaction(root, &list, 2.0, dummy_lookup, &text_cache, &img_cache, 1, &sp);
    surface.Transaction.commit();
    try t.expectEqual(@as(u32, 3), s1.instances);
    try t.expectEqual(@as(usize, 4), tree.active.items.len);
    const clip = tree.active.items[0].layer;
    const box = tree.active.items[1].layer;
    const local_pos = tree.active.items[1].pos;

    // At 2x the clip moves eight points and children retain local geometry.
    batch.scissor.top += 16;
    batch.scissor.bottom += 16;
    for (&insts) |*in| in.rect[1] += 16;
    insts[1].grad[1] += 16;
    insts[1].grad[3] += 16;
    insts[2].uv[1] += 16;

    surface.Transaction.begin();
    const s2 = try tree.syncInTransaction(root, &list, 2.0, dummy_lookup, &text_cache, &img_cache, 2, &sp);
    surface.Transaction.commit();
    try t.expectEqual(@as(u32, 4), s2.reused_layers);
    try t.expectEqual(clip, tree.active.items[0].layer);
    try t.expectEqual(@as(f64, 12), tree.active.items[0].pos.y);
    try t.expectEqual(box, tree.active.items[1].layer);
    try t.expectEqual(local_pos, tree.active.items[1].pos);
    try t.expectEqual(@as(usize, 0), tree.idle.items.len);
    try t.expectEqual(@as(usize, 0), tree.next_active.items.len);

    // A row crossing the viewport boundary changes its clip extent only.
    batch.scissor.top += 2;
    surface.Transaction.begin();
    const s3 = try tree.syncInTransaction(root, &list, 2.0, dummy_lookup, &text_cache, &img_cache, 3, &sp);
    surface.Transaction.commit();
    try t.expectEqual(@as(u32, 3), s3.reused_layers);
    try t.expectEqual(clip, tree.active.items[0].layer);
    try t.expectEqual(box, tree.active.items[1].layer);
    try t.expectEqual(local_pos.y - 1, tree.active.items[1].pos.y);
}

test "native CA reserves exact matches before rebinding exiting layers and rolls back allocation failure" {
    const t = std.testing;
    const ar = surface.Pool.init();
    defer ar.deinit();
    surface.Transaction.begin();
    defer surface.Transaction.commit();
    var tree = CaLayerTree{ .container = try surface.makeTypedLayer("CALayer") };
    defer tree.deinit();
    try tree.desired.appendSlice(alloc, &.{
        .{ .class = .plain, .stable_key = 1 },
        .{ .class = .plain, .stable_key = 2 },
    });
    _ = try tree.reconcile(CaLayerTree.acquireOrCreate);
    const kept = tree.active.items[0].layer;
    const exiting = tree.active.items[1].layer;
    tree.desired.clearRetainingCapacity();
    try tree.desired.appendSlice(alloc, &.{
        .{ .class = .plain, .stable_key = 3, .pos = .{ .y = 50 } },
        .{ .class = .plain, .stable_key = 1 },
        .{ .class = .clip, .stable_key = 4 },
        .{ .class = .shape, .stable_key = 5 },
    });
    const fail_last = struct {
        fn acquire(s: *CaLayerTree, cls: NodeClass) !RetainedNode {
            if (cls == .shape) return error.OutOfMemory;
            return s.acquireOrCreate(cls);
        }
    }.acquire;
    try t.expectError(error.OutOfMemory, tree.reconcile(fail_last));
    try t.expectEqual(@as(usize, 0), tree.next_active.items.len);
    try t.expectEqual(@as(usize, 2), tree.active.items.len);
    try t.expectEqual(kept, tree.active.items[0].layer);
    try t.expectEqual(exiting, tree.active.items[1].layer);
    try t.expectEqual(@as(f64, 0), send(surface.CGPoint, exiting, "position", .{}).y);

    tree.desired.shrinkRetainingCapacity(2);
    try t.expectEqual(@as(u32, 1), try tree.reconcile(CaLayerTree.acquireOrCreate));
    try t.expectEqual(exiting, tree.active.items[0].layer);
    try t.expectEqual(kept, tree.active.items[1].layer);
    try t.expectEqual(@as(f64, 50), send(surface.CGPoint, exiting, "position", .{}).y);
    try t.expectEqual(@as(usize, 0), tree.next_active.items.len);
    try t.expectEqual(@as(usize, 0), tree.idle.items.len);
    tree.hideInTransaction();
    try t.expectEqual(@as(usize, 2), tree.idle.items.len);
    tree.trimIdleInTransaction(true);
    try t.expectEqual(@as(usize, 0), tree.idle.items.len);
}

test "fractional maskQuad icon never shifts or blurs adjacent integer text glyphs" {
    const t = std.testing;
    const ar = surface.Pool.init();
    defer ar.deinit();

    const root = try surface.makeTypedLayer("CALayer");
    defer surface.objc_release(root);
    send(void, root, "setBounds:", .{surface.CGRect{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 300, .height = 100 } }});
    send(void, root, "setGeometryFlipped:", .{true});

    // Synthetic 64x64 r8 mask atlas with a crisp 2px vertical stem for the glyph and an icon box.
    var mask_pixels: [64 * 64]u8 = @splat(0);
    for (4..24) |y| {
        for (4..24) |x| mask_pixels[y * 64 + x] = 255; // icon at (4..24, 4..24)
        mask_pixels[y * 64 + 40] = 255; // 2px crisp glyph stem at x=40..41
        mask_pixels[y * 64 + 41] = 255;
    }

    const LookupCtx = struct {
        data: []const u8,
        fn get(raw: *const anyopaque, handle: u64) TextureInfo {
            if (handle != 1) return .{};
            const self: *const @This() = @ptrCast(@alignCast(raw));
            return .{
                .view = .{ .data = self.data, .w = 64, .h = 64, .stride = 64, .format = .r8 },
                .revision = 1,
            };
        }
        fn mark(_: *const anyopaque, _: usize, _: u64) void {}
    };
    const lctx = LookupCtx{ .data = &mask_pixels };
    const lookup = ResourceLookup{ .ctx = &lctx, .get = LookupCtx.get, .mark_sample = LookupCtx.mark };

    var sp = surface.SurfacePool{};
    defer sp.deinit();
    var text_cache = TextSurfaceCache{};
    defer text_cache.deinit(&sp);
    var img_cache = ImageSurfaceCache{};
    defer img_cache.deinit(&sp);
    var tree = CaLayerTree{ .z_pos = 0.0, .is_overlay = false };
    defer tree.deinit();

    // Batch containing a half-pixel wrench maskQuad (inner[0] == 0) immediately followed
    // by two integer-aligned text glyphs (inner[0] == 1), matching toolSegment() in chat.zig.
    var insts = std.mem.zeroes([3]Instance);
    // 0: fractional maskQuad icon at (10.5, 12.5, 27, 27)
    insts[0].rect = .{ 10.5, 12.5, 27.0, 27.0 };
    insts[0].uv = .{ 4.0 / 64.0, 4.0 / 64.0, 24.0 / 64.0, 24.0 / 64.0 };
    insts[0].color = .{ 0.3, 0.34, 0.4, 1.0 };
    insts[0].params = .{ 2, 0, 0, 1 };
    insts[0].transform1[3] = 3;
    // 1 & 2: integer-aligned text glyphs at (56, 14) and (80, 14)
    for (insts[1..3], [_]f32{ 56.0, 80.0 }) |*g, gx| {
        g.rect = .{ gx, 14.0, 16.0, 20.0 };
        g.uv = .{ 32.0 / 64.0, 4.0 / 64.0, 48.0 / 64.0, 24.0 / 64.0 };
        g.color = .{ 0.3, 0.34, 0.4, 1.0 };
        g.radii = .{ 0.148054421, -0.894594550, 1.47590804, -0.324668258 };
        g.inner[0] = 1.0;
        g.params = .{ 2, 0, 0, 1 };
        g.transform1[3] = 3;
    }

    var batch = std.mem.zeroes(Batch);
    batch.start = 0;
    batch.count = 3;
    batch.scissor = Box.full(600, 200);
    batch.bounds = Box.full(600, 200);

    var list = std.mem.zeroes(List);
    list.width = 600;
    list.height = 200;
    list.clear_rgba = .{ 1, 1, 1, 1 };
    list.mask_atlas = 1;
    list.instances = @ptrCast(&insts);
    list.instance_count = 3;
    list.batches = @ptrCast(&batch);
    list.batch_count = 1;

    surface.Transaction.begin();
    _ = try tree.syncInTransaction(root, &list, 2.0, lookup, &text_cache, &img_cache, 1, &sp);
    surface.Transaction.commit();

    // Must produce 2 distinct layers: icon at integer floor (10/2, 12/2) and text at exact (56/2, 14/2).
    try t.expectEqual(@as(usize, 2), tree.active.items.len);
    const icon_node = tree.active.items[0];
    const text_node = tree.active.items[1];
    try t.expectEqual(@as(f64, 5.0), icon_node.pos.x);
    try t.expectEqual(@as(f64, 6.0), icon_node.pos.y);
    try t.expect(icon_node.nearest_filter);
    try t.expectEqual(@as(f64, 28.0), text_node.pos.x);
    try t.expectEqual(@as(f64, 7.0), text_node.pos.y);
    try t.expect(text_node.nearest_filter);

    // Inspect the text IOSurface directly: the 2px vertical stem at local x=8..9 must remain
    // razor-sharp (255 alpha at x=8..9 and 0 at x=7 and x=10 — zero bilinear bleed!).
    const map = surface.Map.lock(text_node.contents_surf, true) orelse return error.IoSurfaceLock;
    defer map.unlock();
    const row = map.image.row(10);
    try t.expectEqual(@as(u8, 0), row[7][3]);
    try t.expectEqual(@as(u8, 255), row[8][3]);
    try t.expectEqual(@as(u8, 255), row[9][3]);
    try t.expectEqual(@as(u8, 0), row[10][3]);

    // Sliding the text glyphs uniformly by (+0.37, +0.25) must hit TextSurfaceCache with 0 misses!
    text_cache.resetFrameCounters();
    for (insts[1..3]) |*g| {
        g.rect[0] += 0.37;
        g.rect[1] += 0.25;
    }
    batch.start = 1;
    batch.count = 2;
    surface.Transaction.begin();
    _ = try tree.syncInTransaction(root, &list, 2.0, lookup, &text_cache, &img_cache, 2, &sp);
    surface.Transaction.commit();
    try t.expectEqual(@as(u32, 1), text_cache.frame_hits);
    try t.expectEqual(@as(u32, 0), text_cache.frame_misses);

    // Moving under a new clip must preserve the text node and its backing.
    batch.scissor.top = 3;
    surface.Transaction.begin();
    const clipped = try tree.syncInTransaction(root, &list, 2.0, lookup, &text_cache, &img_cache, 3, &sp);
    surface.Transaction.commit();
    try t.expectEqual(@as(u32, 1), clipped.reused_layers);
    try t.expectEqual(text_node.layer, tree.active.items[1].layer);
    try t.expectEqual(text_node.contents_surf, tree.active.items[1].contents_surf);
    try t.expectEqual(tree.active.items[0].layer, tree.active.items[1].parent_layer);

    // Changing RGB in place must invalidate cached pixels even when the same
    // array backs the draw list and opacity is factored into the CALayer.
    text_cache.resetFrameCounters();
    for (insts[1..3]) |*g| g.color[0] = 1;
    surface.Transaction.begin();
    _ = try tree.syncInTransaction(root, &list, 2.0, lookup, &text_cache, &img_cache, 4, &sp);
    surface.Transaction.commit();
    try t.expectEqual(@as(u32, 1), text_cache.frame_misses);
    try t.expect(text_node.contents_surf != tree.active.items[1].contents_surf);

    // A line break with both glyphs in the same batch must not leave a
    // large transparent rectangle pinned between the tail and the next line.
    insts[1].rect = .{ 260, 14, 16, 20 };
    insts[2].rect = .{ 12, 58, 16, 20 };
    batch.scissor.top = 0;
    surface.Transaction.begin();
    _ = try tree.syncInTransaction(root, &list, 2.0, lookup, &text_cache, &img_cache, 5, &sp);
    surface.Transaction.commit();
    try t.expectEqual(@as(usize, 2), tree.active.items.len);
    try t.expectEqual(tree.active.items[0].contents_surf, tree.active.items[1].contents_surf);
    // The same pixels are visible twice but occupy exactly one small surface.
    text_cache.max_bytes = 0;
    text_cache.trim(5, 240, false, false, &sp);
    try t.expect(text_cache.entries.count() > 1);
    tree.touchUsedCaches(&text_cache, &img_cache, 7);
    text_cache.trim(7, 240, false, false, &sp);
    try t.expectEqual(@as(usize, 1), text_cache.entries.count());
    try t.expectEqual(std.heap.pageSize(), text_cache.total_bytes);
    text_cache.trim(10, 240, false, false, &sp);
    try t.expectEqual(@as(usize, 0), text_cache.total_bytes);
}

test "transformed glyph runs batch into one layer and reuse resting IOSurface across animation" {
    const t = std.testing;
    const ar = surface.Pool.init();
    defer ar.deinit();

    var sp = surface.SurfacePool{};
    defer sp.deinit();
    var text_cache = TextSurfaceCache{};
    defer text_cache.deinit(&sp);
    var img_cache = ImageSurfaceCache{};
    defer img_cache.deinit(&sp);
    var tree = CaLayerTree{};
    defer {
        surface.Transaction.begin();
        tree.deinit();
        surface.Transaction.commit();
    }

    const root = try surface.makeTypedLayer("CALayer");
    defer surface.objc_release(root);
    send(void, root, "setContentsScale:", .{@as(f64, 2.0)});

    var atlas: [64 * 64]u8 = @splat(0);
    for (4..24) |y| {
        for (8..12) |x| atlas[y * 64 + x] = 255;
    }
    const Ctx = struct {
        mask: TextureInfo,
        img: TextureInfo,
        fn lookup(raw: *const anyopaque, handle: u64) TextureInfo {
            const self: *const @This() = @ptrCast(@alignCast(raw));
            return switch (handle) {
                1 => self.mask,
                2 => self.img,
                else => .{},
            };
        }
    };
    var rgba_img: [16 * 16 * 4]u8 = @splat(255);
    const ctx = Ctx{
        .mask = .{ .view = .{ .data = &atlas, .w = 64, .h = 64, .stride = 64, .format = .r8 }, .revision = 1 },
        .img = .{ .view = .{ .data = &rgba_img, .w = 16, .h = 16, .stride = 64, .format = .rgba8 }, .revision = 1 },
    };
    const lookup = ResourceLookup{
        .ctx = &ctx,
        .get = Ctx.lookup,
        .mark_sample = struct {
            fn f(_: *const anyopaque, _: usize, _: u64) void {}
        }.f,
    };

    // 4 consecutive glyphs forming a word at rest.
    var insts: [4]Instance = std.mem.zeroes([4]Instance);
    for (&insts, 0..) |*g, idx| {
        g.rect = .{ 40.0 + @as(f32, @floatFromInt(idx)) * 18.0, 24.0, 14.0, 20.0 };
        g.uv = .{ 4.0 / 64.0, 4.0 / 64.0, 18.0 / 64.0, 24.0 / 64.0 };
        g.color = .{ 0.15, 0.2, 0.25, 1.0 };
        g.radii = .{ 0.148054421, -0.894594550, 1.47590804, -0.324668258 };
        g.inner[0] = 1.0;
        g.params = .{ 2, 0, 0, 1 };
        g.transform0 = .{ 1, 0, 0, 0 };
        g.transform1 = .{ 0, 1, 0, 3 };
        g.transform2 = .{ 0, 0, 0, 0 };
    }
    var batch = std.mem.zeroes(Batch);
    batch.start = 0;
    batch.count = 4;
    batch.scissor = Box.full(600, 200);
    batch.bounds = Box.full(600, 200);
    var list = std.mem.zeroes(List);
    list.width = 600;
    list.height = 200;
    list.clear_rgba = .{ 1, 1, 1, 1 };
    list.mask_atlas = 1;
    list.instances = @ptrCast(&insts);
    list.instance_count = 4;
    list.batches = @ptrCast(&batch);
    list.batch_count = 1;

    // Frame 1: at rest -> 1 batched layer.
    surface.Transaction.begin();
    const st1 = try tree.syncInTransaction(root, &list, 2.0, lookup, &text_cache, &img_cache, 1, &sp);
    surface.Transaction.commit();
    try t.expectEqual(@as(usize, 1), tree.active.items.len);
    try t.expectEqual(@as(u32, 1), st1.created_layers);
    const rest_layer = tree.active.items[0].layer;
    const rest_surf = tree.active.items[0].contents_surf;

    // Frame 2: identical draw list -> fast-skip path reuses all layers with 0 misses.
    text_cache.resetFrameCounters();
    surface.Transaction.begin();
    const st2 = try tree.syncInTransaction(root, &list, 2.0, lookup, &text_cache, &img_cache, 2, &sp);
    surface.Transaction.commit();
    try t.expectEqual(@as(u32, 1), st2.reused_layers);
    try t.expectEqual(@as(u32, 0), st2.created_layers);
    try t.expectEqual(@as(u32, 1), text_cache.frame_hits);
    try t.expectEqual(@as(u32, 0), text_cache.frame_misses);

    // Frame 3: applyPoseAndOpacity-style affine scale+translate + 0.55 fade on all 4 glyphs.
    // Must stay 1 single layer, reuse the exact resting CALayer & IOSurface, and incur 0 misses!
    text_cache.resetFrameCounters();
    for (&insts) |*g| {
        g.transform0 = .{ 0.96, 0, 14.5, 1.0 };
        g.transform1 = .{ 0, 0.96, 22.0, 3 };
        g.transform2 = .{ 0, 0, 0, 0 };
        g.params[3] = 0.55;
    }
    surface.Transaction.begin();
    const st3 = try tree.syncInTransaction(root, &list, 2.0, lookup, &text_cache, &img_cache, 3, &sp);
    surface.Transaction.commit();
    try t.expectEqual(@as(usize, 1), tree.active.items.len);
    try t.expectEqual(@as(u32, 1), st3.reused_layers);
    try t.expectEqual(@as(u32, 0), st3.created_layers);
    try t.expectEqual(rest_layer, tree.active.items[0].layer);
    try t.expectEqual(rest_surf, tree.active.items[0].contents_surf);
    try t.expectEqual(@as(u32, 1), text_cache.frame_hits);
    try t.expectEqual(@as(u32, 0), text_cache.frame_misses);
    try t.expectApproxEqAbs(@as(f32, 0.55), tree.active.items[0].opacity, 0.001);

    // Frame 4: touchUsedCaches keeps active tree's text cache warm across force-trim.
    tree.touchUsedCaches(&text_cache, &img_cache, 10);
    text_cache.trim(10, 4, true, false, &sp);
    try t.expectEqual(@as(usize, 1), text_cache.entries.count());

    // Frame 5-6: tinted non-direct image sprite factors opacity onto CALayer with 0 misses across fade+slide.
    var img_inst = std.mem.zeroes(Instance);
    img_inst.rect = .{ 20, 30, 16, 16 };
    img_inst.uv = .{ 0, 0, 1, 1 };
    img_inst.color = .{ 0.2, 0.5, 0.9, 0.4 };
    img_inst.params = .{ 3, 0, 0, 1 };
    img_inst.transform1[3] = 3;
    var img_batch = std.mem.zeroes(Batch);
    img_batch.start = 0;
    img_batch.count = 1;
    img_batch.image = 2;
    img_batch.scissor = Box.full(600, 200);
    img_batch.bounds = Box.full(600, 200);
    var img_list = std.mem.zeroes(List);
    img_list.width = 600;
    img_list.height = 200;
    img_list.clear_rgba = .{ 1, 1, 1, 1 };
    img_list.instances = @ptrCast(&img_inst);
    img_list.instance_count = 1;
    img_list.batches = @ptrCast(&img_batch);
    img_list.batch_count = 1;

    text_cache.resetFrameCounters();
    surface.Transaction.begin();
    _ = try tree.syncInTransaction(root, &img_list, 2.0, lookup, &text_cache, &img_cache, 11, &sp);
    surface.Transaction.commit();
    try t.expectEqual(@as(u32, 1), text_cache.frame_misses);
    const sprite_surf = tree.active.items[0].contents_surf;

    text_cache.resetFrameCounters();
    img_inst.rect[0] = 52;
    img_inst.rect[1] = 44;
    img_inst.color[3] = 0.9;
    surface.Transaction.begin();
    _ = try tree.syncInTransaction(root, &img_list, 2.0, lookup, &text_cache, &img_cache, 12, &sp);
    surface.Transaction.commit();
    try t.expectEqual(@as(u32, 1), text_cache.frame_hits);
    try t.expectEqual(@as(u32, 0), text_cache.frame_misses);
    try t.expectEqual(sprite_surf, tree.active.items[0].contents_surf);
    try t.expectApproxEqAbs(@as(f32, 0.9), tree.active.items[0].opacity, 0.001);
}
