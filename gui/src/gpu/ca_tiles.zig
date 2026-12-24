//! macOS sparse 256x256 CoreAnimation tile grid, banded scroll ring,
//! and multi-layer IOSurface hardware compositor.
//!
//! Memory invariants:
//! - Solid tiles use 0-byte `CALayer.backgroundColor` (no IOSurface).
//! - Smooth gradient tiles use 1/4-res IOSurfaces (16x smaller) with hardware `kCAFilterLinear`.
//! - Transparent overlay tiles are unallocated (0 bytes, hidden).
//! - Retired tile IOSurfaces return to a volatile `SurfacePool` (`kIOSurfacePurgeableVolatile`).
//! - All CoreAnimation/AppKit mutations happen strictly on the main thread inside `CATransaction`.
const std = @import("std");
const draw = @import("draw_types.zig");
const surface = @import("ca_surface.zig");
const raster = @import("ca_raster.zig");

const Obj = surface.Obj;
const send = surface.send;
const Box = draw.Scissor;
const List = draw.DrawList;
const Batch = draw.DrawBatch;
const Instance = draw.Instance;
const Pixel = surface.Pixel;
const Color = raster.Color;
const Image = surface.Image;
const alloc = std.heap.c_allocator;

pub const tile_size: u32 = 256;
pub const scroll_ring_slack: u32 = 512;
pub const max_chrome_layers: usize = 43;
pub const panel_band_height: u32 = 128;
pub const max_panel_bands: usize = 12;

pub const Pose = struct {
    tx: f32 = 0,
    ty: f32 = 0,
    sx: f32 = 1,
    sy: f32 = 1,
    pivot_x: f32 = 0,
    pivot_y: f32 = 0,
    opacity: f32 = 1,
    affine: ?[6]f32 = null,

    pub fn isIdentity(p: Pose) bool {
        return p.affine == null and p.tx == 0 and p.ty == 0 and p.sx == 1 and p.sy == 1 and p.opacity >= 0.9999;
    }
};

pub const RoundedShell = struct {
    box: Box,
    radius: f32,

    pub inline fn coversBlock(s: RoundedShell, x: i32, y: i32) bool {
        const dx: f32 = @floatFromInt(@min(x - s.box.left, s.box.right - x - 4));
        const dy: f32 = @floatFromInt(@min(y - s.box.top, s.box.bottom - y - 4));
        return @max(dx, dy) >= s.radius;
    }

    pub inline fn alpha(s: RoundedShell, x: i32, y: i32) f32 {
        const dx: f32 = @floatFromInt(@min(x - s.box.left, s.box.right - 1 - x));
        const dy: f32 = @floatFromInt(@min(y - s.box.top, s.box.bottom - 1 - y));
        const u = @max(0, s.radius - 0.5 - dx);
        const v = @max(0, s.radius - 0.5 - dy);
        return std.math.clamp(s.radius + 0.5 - @sqrt(u * u + v * v), 0, 1);
    }
};

pub const ColorAtlas = struct {
    handle: u64 = 0,
    rgba: []const u8 = &.{},
    w: u32 = 0,
    h: u32 = 0,
};

pub const ScrollAtlas = struct {
    handle: u64 = 0,
    coverage: []const u8 = &.{},
    w: u32 = 0,
    h: u32 = 0,
    color: ColorAtlas = .{},
};

pub fn layerOrigin(box: Box, scale: f64, win_h: u32, parent_flipped: bool) surface.CGPoint {
    const x = @as(f64, @floatFromInt(box.left)) / scale;
    const y = if (parent_flipped)
        @as(f64, @floatFromInt(box.top)) / scale
    else
        @as(f64, @floatFromInt(@as(i32, @intCast(win_h)) - box.bottom)) / scale;
    return .{ .x = x, .y = y };
}

pub fn layerBounds(box: Box, scale: f64) surface.CGRect {
    return .{
        .origin = .{ .x = 0, .y = 0 },
        .size = .{
            .width = @as(f64, @floatFromInt(box.right - box.left)) / scale,
            .height = @as(f64, @floatFromInt(box.bottom - box.top)) / scale,
        },
    };
}

pub fn poseTransform(box: Box, pose: Pose, scale: f64, parent_flipped: bool) surface.CATransform3D {
    if (pose.affine) |aff| {
        const a: f64 = @floatCast(aff[0]);
        const b: f64 = @floatCast(aff[1]);
        const c: f64 = @floatCast(aff[2]);
        const d: f64 = @floatCast(aff[3]);
        const e: f64 = @floatCast(aff[4]);
        const f: f64 = @floatCast(aff[5]);
        const left: f64 = @floatFromInt(box.left);
        const top: f64 = @floatFromInt(box.top);
        if (parent_flipped) {
            return .{
                .m11 = a,
                .m12 = d,
                .m21 = b,
                .m22 = e,
                .m41 = (a * left + b * top + c - left) / scale,
                .m42 = (d * left + e * top + f - top) / scale,
            };
        }
        const bottom: f64 = @floatFromInt(box.bottom);
        return .{
            .m11 = a,
            .m12 = -d,
            .m21 = -b,
            .m22 = e,
            .m41 = (a * left + b * bottom + c - left) / scale,
            .m42 = (bottom - (d * left + e * bottom + f)) / scale,
        };
    }
    const sx: f64 = @floatCast(pose.sx);
    const sy: f64 = @floatCast(pose.sy);
    const left: f64 = @floatFromInt(box.left);
    const top: f64 = @floatFromInt(box.top);
    const bottom: f64 = @floatFromInt(box.bottom);
    const dx_px = (@as(f64, @floatCast(pose.pivot_x)) - left) * (1.0 - sx) + @as(f64, @floatCast(pose.tx));
    const dy_px = if (parent_flipped)
        (@as(f64, @floatCast(pose.pivot_y)) - top) * (1.0 - sy) + @as(f64, @floatCast(pose.ty))
    else
        (bottom - @as(f64, @floatCast(pose.pivot_y))) * (1.0 - sy) - @as(f64, @floatCast(pose.ty));
    return .{
        .m11 = sx,
        .m22 = sy,
        .m41 = dx_px / scale,
        .m42 = dy_px / scale,
    };
}

pub const ClearMode = enum(u8) {
    clear_rgba,
    patch, // Clears dirty `areas` to `list.clear_rgba`, preserving untouched pixels outside `areas`
    load, // Preserves existing pixels inside `areas` and draws on top (e.g. mid-pass split)
    clear_transparent,
    restore_base,
};

pub const TileKind = enum(u8) { empty, solid, surface };

pub const Tile = struct {
    kind: TileKind = .empty,
    coarse: bool = false,
    seeded_from_base: bool = false,
    opaque_pixels: bool = false,
    solid_color: Pixel = .{ 0, 0, 0, 0 },
    surface: Obj = null,
    sw: u32 = 0,
    sh: u32 = 0,
    gen: u64 = 0,
    pass_id: u64 = 0,
    layer: Obj = null,
    visible: bool = false,
};

fn tileBox(col: u32, row: u32, w: u32, h: u32) Box {
    const x0 = col * tile_size;
    const y0 = row * tile_size;
    return .{
        .left = @intCast(x0),
        .top = @intCast(y0),
        .right = @intCast(@min(w, x0 + tile_size)),
        .bottom = @intCast(@min(h, y0 + tile_size)),
    };
}

fn areasCoverBox(areas: []const Box, box: Box) bool {
    for (areas) |a| {
        if (a.left <= box.left and a.top <= box.top and a.right >= box.right and a.bottom >= box.bottom) return true;
    }
    return false;
}

fn listHasHoleOrCopyInBox(list: *const List, box: Box) bool {
    const batches = draw.slice(Batch, list.batches, list.batch_count) catch return false;
    for (batches) |b| {
        if (b.count == 0 or (b.flags & 6) == 0) continue;
        const b_clip = if (!b.bounds.empty()) b.scissor.intersect(b.bounds) else b.scissor;
        if (!b_clip.intersect(box).empty()) return true;
    }
    return false;
}

fn listTouchesBox(list: *const List, box: Box) bool {
    const batches = draw.slice(Batch, list.batches, list.batch_count) catch return true;
    for (batches) |b| {
        if (b.count == 0) continue;
        const b_clip = if (!b.bounds.empty()) b.scissor.intersect(b.bounds) else b.scissor;
        if (!b_clip.intersect(box).empty()) return true;
    }
    return false;
}

inline fn sampleCoarsePixel(im: Image, lx: u32, ly: u32, tw: u32, th: u32) Pixel {
    if (im.w == 0 or im.h == 0) return .{ 0, 0, 0, 0 };
    const u = (@as(f32, @floatFromInt(lx)) + 0.5) * @as(f32, @floatFromInt(im.w)) / @as(f32, @floatFromInt(tw)) - 0.5;
    const v = (@as(f32, @floatFromInt(ly)) + 0.5) * @as(f32, @floatFromInt(im.h)) / @as(f32, @floatFromInt(th)) - 0.5;
    const fx = std.math.clamp(u, 0, @as(f32, @floatFromInt(im.w - 1)));
    const fy = std.math.clamp(v, 0, @as(f32, @floatFromInt(im.h - 1)));
    const x0: u32 = @intFromFloat(fx);
    const y0: u32 = @intFromFloat(fy);
    const x1 = @min(x0 + 1, im.w - 1);
    const y1 = @min(y0 + 1, im.h - 1);
    const dx: Color = @splat(fx - @as(f32, @floatFromInt(x0)));
    const dy: Color = @splat(fy - @as(f32, @floatFromInt(y0)));
    const p00: Color = @floatFromInt(im.row(y0)[x0]);
    const p10: Color = @floatFromInt(im.row(y0)[x1]);
    const p01: Color = @floatFromInt(im.row(y1)[x0]);
    const p11: Color = @floatFromInt(im.row(y1)[x1]);
    const top = p00 + (p10 - p00) * dx;
    const bot = p01 + (p11 - p01) * dx;
    const out = top + (bot - top) * dy + @as(Color, @splat(0.5));
    return @intFromFloat(@min(@as(Color, @splat(255)), @max(@as(Color, @splat(0)), out)));
}

inline fn blendOverPixel(dst: Pixel, src: Pixel) Pixel {
    if (src[3] == 0) return dst;
    if (src[3] == 255) return src;
    const fg: Color = @floatFromInt(src);
    const bg: Color = @floatFromInt(dst);
    const inv: Color = @splat(1.0 - @as(f32, @floatFromInt(src[3])) / 255.0);
    const out = fg + bg * inv + @as(Color, @splat(0.5));
    return @intFromFloat(@min(@as(Color, @splat(255)), @max(@as(Color, @splat(0)), out)));
}

/// Sparse 256x256 CoreAnimation tile grid.
/// Works identically with a live `root_layer` (on-screen CALayers) and with
/// `root_layer == null` (headless offscreen rendering & readback).
pub const TileGrid = struct {
    width: u32 = 0,
    height: u32 = 0,
    cols: u32 = 0,
    rows: u32 = 0,
    z_pos: f64 = 0.0,
    is_overlay: bool = false,
    tiles: []Tile = &.{},
    attached_root: Obj = null,
    next_pass_id: u64 = 1,

    pub fn nextPassToken(g: *TileGrid) u64 {
        const tok = g.next_pass_id;
        g.next_pass_id +%= 1;
        if (g.next_pass_id == 0) g.next_pass_id = 1;
        return tok;
    }

    pub const LockGuard = struct {
        grid: *const TileGrid,
        stack_buf: [256]?surface.Map = @splat(null),
        heap_maps: []?surface.Map = &.{},
        count: usize = 0,

        pub fn acquire(grid: *const TileGrid) LockGuard {
            return acquireRegion(grid, Box.full(grid.width, grid.height));
        }

        /// Lock only the `.surface` tiles intersecting `region`, cutting kernel
        /// `IOSurfaceLock`/`Unlock` syscalls by 10-20x for localized glass blurs and patches.
        pub fn acquireRegion(grid: *const TileGrid, region: Box) LockGuard {
            var g = LockGuard{ .grid = grid };
            const n = grid.tiles.len;
            if (n == 0 or grid.width == 0 or grid.height == 0) return g;
            const hit = region.intersect(Box.full(grid.width, grid.height));
            if (hit.empty()) return g;
            g.count = n;
            const dst: []?surface.Map = if (n <= g.stack_buf.len)
                g.stack_buf[0..n]
            else blk: {
                const mem = alloc.alloc(?surface.Map, n) catch {
                    g.count = 0;
                    return g;
                };
                @memset(mem, null);
                g.heap_maps = mem;
                break :blk mem;
            };
            const c0: u32 = @intCast(@divTrunc(hit.left, @as(i32, tile_size)));
            const r0: u32 = @intCast(@divTrunc(hit.top, @as(i32, tile_size)));
            const c1: u32 = @intCast(@divTrunc(hit.right - 1, @as(i32, tile_size)));
            const r1: u32 = @intCast(@divTrunc(hit.bottom - 1, @as(i32, tile_size)));
            for (r0..r1 + 1) |ry| {
                const row_off = ry * grid.cols;
                for (c0..c1 + 1) |cx| {
                    const idx = row_off + cx;
                    const tile = grid.tiles[idx];
                    if (tile.kind == .surface and tile.surface != null) {
                        dst[idx] = surface.Map.lock(tile.surface, true);
                    }
                }
            }
            return g;
        }

        pub fn release(g: *LockGuard) void {
            const slice = if (g.heap_maps.len > 0) g.heap_maps else g.stack_buf[0..g.count];
            for (slice) |m_opt| if (m_opt) |m| m.unlock();
            if (g.heap_maps.len > 0) alloc.free(g.heap_maps);
            g.heap_maps = &.{};
            g.count = 0;
        }

        pub inline fn tileMap(g: *const LockGuard, idx: usize) ?surface.Map {
            if (idx >= g.count) return null;
            const maps = if (g.heap_maps.len > 0) g.heap_maps else g.stack_buf[0..g.count];
            return maps[idx];
        }

        /// Populate `entries_buf` (must have len >= `grid.tiles.len`) into a zero-copy
        /// `raster.TileSource` for direct NEON reads in `paintImage` & `computeBackdropBlurFast`.
        pub fn toTileSource(g: *const LockGuard, entries_buf: []raster.TileSource.Entry) raster.TileSource {
            const n = g.grid.tiles.len;
            if (n == 0 or g.count == 0 or entries_buf.len < n) return .{};
            const maps = if (g.heap_maps.len > 0) g.heap_maps else g.stack_buf[0..g.count];
            for (g.grid.tiles, 0..) |tile, i| {
                entries_buf[i] = switch (tile.kind) {
                    .empty => .{ .kind = .empty },
                    .solid => .{ .kind = .solid, .solid = tile.solid_color },
                    .surface => if (maps[i]) |m| .{
                        .kind = .surface,
                        .coarse = tile.coarse,
                        .im = m.image,
                    } else .{ .kind = .empty },
                };
            }
            return .{
                .w = g.grid.width,
                .h = g.grid.height,
                .cols = g.grid.cols,
                .tile_size = tile_size,
                .entries = entries_buf[0..n],
            };
        }

        pub inline fn readPixel(g: *const LockGuard, x: u32, y: u32) Pixel {
            const grid = g.grid;
            if (grid.width == 0 or grid.height == 0 or g.count == 0) return .{ 0, 0, 0, 0 };
            const cx = @min(x, grid.width - 1);
            const cy = @min(y, grid.height - 1);
            const col = cx / tile_size;
            const row = cy / tile_size;
            const idx = @as(usize, row) * grid.cols + col;
            const tile = &grid.tiles[idx];
            return switch (tile.kind) {
                .empty => .{ 0, 0, 0, 0 },
                .solid => tile.solid_color,
                .surface => blk: {
                    const maps = if (g.heap_maps.len > 0) g.heap_maps else g.stack_buf[0..g.count];
                    const m = maps[idx] orelse break :blk .{ 0, 0, 0, 0 };
                    const lx = cx - col * tile_size;
                    const ly = cy - row * tile_size;
                    if (!tile.coarse) break :blk m.image.row(ly)[lx];
                    const tw = @min(tile_size, grid.width - col * tile_size);
                    const th = @min(tile_size, grid.height - row * tile_size);
                    break :blk sampleCoarsePixel(m.image, lx, ly, tw, th);
                },
            };
        }

        pub inline fn tileAt(g: *const LockGuard, col: u32, row: u32) *const Tile {
            return &g.grid.tiles[@as(usize, row) * g.grid.cols + col];
        }
    };

    pub fn deinit(g: *TileGrid, pool: ?*surface.SurfacePool) void {
        if (g.tiles.len > 0) {
            const has_layers = blk: {
                for (g.tiles) |t| if (t.layer != null) break :blk true;
                break :blk false;
            };
            if (has_layers) surface.Transaction.begin();
            for (g.tiles) |*t| {
                surface.removeLayer(&t.layer);
                if (t.surface != null) {
                    if (pool) |p| p.recycle(t.surface, t.sw, t.sh) else surface.CFRelease(t.surface);
                    t.surface = null;
                }
            }
            if (has_layers) surface.Transaction.commit();
            alloc.free(g.tiles);
        }
        g.tiles = &.{};
        g.width = 0;
        g.height = 0;
        g.cols = 0;
        g.rows = 0;
        g.attached_root = null;
    }

    pub fn resize(g: *TileGrid, w: u32, h: u32, pool: ?*surface.SurfacePool) !void {
        if (g.width == w and g.height == h and g.tiles.len > 0) return;
        const z = g.z_pos;
        const is_ov = g.is_overlay;
        g.deinit(pool);
        g.z_pos = z;
        g.is_overlay = is_ov;
        if (w == 0 or h == 0) return;
        const cols = std.math.divCeil(u32, w, tile_size) catch return error.InvalidExtent;
        const rows = std.math.divCeil(u32, h, tile_size) catch return error.InvalidExtent;
        const count = @as(usize, cols) * rows;
        g.tiles = try alloc.alloc(Tile, count);
        @memset(g.tiles, .{});
        g.width = w;
        g.height = h;
        g.cols = cols;
        g.rows = rows;
    }

    pub fn hideAllInTransaction(g: *TileGrid) void {
        for (g.tiles) |*t| {
            if (t.layer != null and t.visible) {
                send(void, t.layer, "setHidden:", .{true});
                t.visible = false;
            }
        }
    }

    pub fn clearToEmptyInTransaction(g: *TileGrid, pool: *surface.SurfacePool) void {
        for (g.tiles) |*t| {
            if (t.layer != null) {
                send(void, t.layer, "setHidden:", .{true});
                send(void, t.layer, "setContents:", .{@as(Obj, null)});
                surface.clearLayerSolidColor(t.layer);
                t.visible = false;
            }
            if (t.surface != null) {
                pool.recycle(t.surface, t.sw, t.sh);
                t.surface = null;
            }
            t.kind = .empty;
            t.coarse = false;
            t.seeded_from_base = false;
            t.solid_color = .{ 0, 0, 0, 0 };
            t.sw = 0;
            t.sh = 0;
        }
    }

    pub fn trimEmptyLayersInTransaction(g: *TileGrid) void {
        for (g.tiles) |*t| {
            if (t.kind == .empty and t.layer != null) {
                surface.removeLayer(&t.layer);
                t.visible = false;
            }
        }
    }

    pub fn hasAllocatedSurfaces(g: *const TileGrid) bool {
        for (g.tiles) |t| if (t.surface != null) return true;
        return false;
    }

    pub fn surfaceBytes(g: *const TileGrid) usize {
        var total: usize = 0;
        for (g.tiles) |t| {
            if (t.kind == .surface and t.surface != null) {
                const bpr = std.mem.alignForward(usize, @as(usize, t.sw) * 4, 64);
                total += bpr * t.sh;
            }
        }
        return total;
    }

    const TileAction = enum(u8) {
        fast_empty,
        fast_solid,
        coarse_grad,
        full,
        keep_existing,
    };

    const Job = struct {
        idx: usize = 0,
        col: u32 = 0,
        row: u32 = 0,
        box: Box = std.mem.zeroes(Box),
        full_cover: bool = false,
        mode: ClearMode = .clear_rgba,
        action: TileAction = .full,
        fast_pixel: Pixel = .{ 0, 0, 0, 0 },
        fresh_surf: Obj = null,
        in_place: bool = false,
        sw: u32 = 0,
        sh: u32 = 0,
        result_solid: ?Pixel = null,
        failed: bool = false,
    };

    /// Copy a sub-rectangle `[x0..x1) × [y0..y1)` directly from the matching tile `idx`
    /// in `base_guard` (same 256×256 tile layout as `g`), avoiding per-pixel division.
    inline fn copyTileFromBase(dst: Image, bg: *const LockGuard, idx: usize, x0: usize, y0: usize, x1: usize, y1: usize, tw: u32, th: u32) void {
        if (idx >= bg.grid.tiles.len) {
            dst.clear(x0, y0, x1, y1, .{ 0, 0, 0, 0 });
            return;
        }
        const bt = &bg.grid.tiles[idx];
        switch (bt.kind) {
            .empty => dst.clear(x0, y0, x1, y1, .{ 0, 0, 0, 0 }),
            .solid => dst.clear(x0, y0, x1, y1, bt.solid_color),
            .surface => {
                if (bg.tileMap(idx)) |bm| {
                    if (!bt.coarse and bm.image.w == tw and bm.image.h == th) {
                        for (y0..y1) |y| @memcpy(dst.row(y)[x0..x1], bm.image.row(y)[x0..x1]);
                    } else {
                        for (y0..y1) |y| {
                            const drow = dst.row(y);
                            for (x0..x1) |x| drow[x] = sampleCoarsePixel(bm.image, @intCast(x), @intCast(y), tw, th);
                        }
                    }
                } else {
                    dst.clear(x0, y0, x1, y1, .{ 0, 0, 0, 0 });
                }
            },
        }
    }

    /// Rasterize `list` into all tiles intersecting `areas` using multi-threaded
    /// Apple Silicon GCD dispatch (`dispatch_apply_f`) and commit layer updates in
    /// one CoreAnimation transaction on the main thread.
    pub fn render(
        g: *TileGrid,
        list: *const List,
        areas: []const Box,
        clear_mode: ClearMode,
        base_opt: ?*const TileGrid,
        resolver: raster.Resolver,
        pool: *surface.SurfacePool,
        root_layer: Obj,
        scale: f64,
        win_h: u32,
        flipped: bool,
        in_tx: bool,
    ) !void {
        return g.renderSplit(list, list, areas, clear_mode, base_opt, null, root_layer != null, 0, true, resolver, pool, root_layer, scale, win_h, flipped, in_tx);
    }

    pub fn renderEx(
        g: *TileGrid,
        list: *const List,
        full_list: *const List,
        areas: []const Box,
        clear_mode: ClearMode,
        base_opt: ?*const TileGrid,
        handoff_fg: ?*TileGrid,
        allow_coarse: bool,
        resolver: raster.Resolver,
        pool: *surface.SurfacePool,
        root_layer: Obj,
        scale: f64,
        win_h: u32,
        flipped: bool,
        in_tx: bool,
    ) !void {
        return g.renderSplit(list, full_list, areas, clear_mode, base_opt, handoff_fg, allow_coarse, 0, true, resolver, pool, root_layer, scale, win_h, flipped, in_tx);
    }

    /// Multi-split-aware tile renderer. When `pass_token != 0`, intermediate splits
    /// (`is_final_split == false`) mutate freshly allocated surfaces in-place without
    /// allocating/copying duplicate IOSurfaces or running `isSolid()` until the final split.
    pub fn renderSplit(
        g: *TileGrid,
        list: *const List,
        full_list: *const List,
        areas: []const Box,
        clear_mode: ClearMode,
        base_opt: ?*const TileGrid,
        handoff_fg: ?*TileGrid,
        allow_coarse: bool,
        pass_token: u64,
        is_final_split: bool,
        resolver: raster.Resolver,
        pool: *surface.SurfacePool,
        root_layer: Obj,
        scale: f64,
        win_h: u32,
        flipped: bool,
        in_tx: bool,
    ) !void {
        if (g.width == 0 or g.height == 0 or areas.len == 0) return;

        // If root layer changed, detach old CALayers cleanly before reusing grid.
        if (root_layer != null and g.attached_root != null and g.attached_root != root_layer) {
            if (!in_tx) surface.Transaction.begin();
            for (g.tiles) |*t| {
                surface.removeLayer(&t.layer);
                t.visible = false;
            }
            if (!in_tx) surface.Transaction.commit();
            g.attached_root = null;
        }

        // Collect all dirty tiles intersecting `areas`.
        var jobs_list: std.ArrayList(Job) = .empty;
        defer jobs_list.deinit(alloc);
        const full_bounds = Box.full(g.width, g.height);
        var min_c: u32 = g.cols;
        var max_c: u32 = 0;
        var min_r: u32 = g.rows;
        var max_r: u32 = 0;
        for (areas) |raw| {
            const a = raw.intersect(full_bounds);
            if (a.empty()) continue;
            const c0: u32 = @intCast(@divTrunc(a.left, @as(i32, tile_size)));
            const r0: u32 = @intCast(@divTrunc(a.top, @as(i32, tile_size)));
            const c1: u32 = @intCast(@divTrunc(a.right - 1, @as(i32, tile_size)));
            const r1: u32 = @intCast(@divTrunc(a.bottom - 1, @as(i32, tile_size)));
            min_c = @min(min_c, c0);
            max_c = @max(max_c, c1);
            min_r = @min(min_r, r0);
            max_r = @max(max_r, r1);
        }
        if (min_c > max_c or min_r > max_r) return;

        for (min_r..max_r + 1) |ry| {
            const row: u32 = @intCast(ry);
            for (min_c..max_c + 1) |cx| {
                const col: u32 = @intCast(cx);
                const tbox = tileBox(col, row, g.width, g.height);
                var hit = false;
                for (areas) |a| {
                    if (!a.intersect(tbox).empty()) {
                        hit = true;
                        break;
                    }
                }
                if (!hit) continue;
                const idx = @as(usize, row) * g.cols + col;
                const full_cover = areasCoverBox(areas, tbox);
                var eff_mode = clear_mode;
                if (clear_mode == .clear_transparent and base_opt != null) {
                    if (listHasHoleOrCopyInBox(list, tbox) or (!full_cover and g.tiles[idx].seeded_from_base)) {
                        eff_mode = .restore_base;
                    }
                }
                try jobs_list.append(alloc, .{
                    .idx = idx,
                    .col = col,
                    .row = row,
                    .box = tbox,
                    .full_cover = full_cover,
                    .mode = eff_mode,
                });
            }
        }
        const jobs = jobs_list.items;
        if (jobs.len == 0) return;

        // Pass 1: Parallel fast classification (solid tile / empty overlay / smooth gradient / untouched split).
        const ClassifyCtx = struct {
            jobs: []Job,
            list: *const List,
            full_list: *const List,
            is_overlay: bool,
            allow_coarse: bool,
            is_final_split: bool,
        };
        var cctx = ClassifyCtx{
            .jobs = jobs,
            .list = list,
            .full_list = full_list,
            .is_overlay = g.is_overlay,
            .allow_coarse = allow_coarse,
            .is_final_split = is_final_split,
        };
        const classifyWork = struct {
            fn f(raw: ?*anyopaque, i: usize) callconv(.c) void {
                const ctx: *ClassifyCtx = @ptrCast(@alignCast(raw.?));
                const job = &ctx.jobs[i];
                if (ctx.is_overlay and job.mode == .restore_base and !listTouchesBox(ctx.full_list, job.box)) {
                    job.action = .fast_empty;
                    return;
                }
                if (job.mode == .load and !listTouchesBox(ctx.list, job.box)) {
                    // Nothing in this split chunk touches this tile; keep existing pixels/layer intact!
                    job.action = .keep_existing;
                    return;
                }
                if (!job.full_cover) {
                    job.action = .full;
                    return;
                }
                switch (job.mode) {
                    .clear_rgba, .patch => {
                        if (raster.fastSolidTile(ctx.list, job.box)) |px| {
                            job.action = if (ctx.is_overlay and px[3] == 0) .fast_empty else .fast_solid;
                            job.fast_pixel = px;
                        } else if (ctx.allow_coarse and ctx.is_final_split and raster.isSmoothGradientTile(ctx.list, job.box)) {
                            job.action = .coarse_grad;
                        } else {
                            job.action = .full;
                        }
                    },
                    .clear_transparent => {
                        if (!listTouchesBox(ctx.list, job.box)) {
                            job.action = .fast_empty;
                        } else {
                            job.action = .full;
                        }
                    },
                    .load, .restore_base => {
                        job.action = .full;
                    },
                }
            }
        }.f;
        if (jobs.len >= 4) {
            surface.dispatchParallel(jobs.len, &cctx, classifyWork);
        } else {
            for (0..jobs.len) |i| classifyWork(&cctx, i);
        }

        // Main thread: Acquire fresh IOSurfaces from pool (or reuse uncommitted split surfaces in-place)
        // and lock only the needed region of base_grid.
        var base_lock_box = std.mem.zeroes(Box);
        var work_indices: std.ArrayList(usize) = .empty;
        defer work_indices.deinit(alloc);
        errdefer {
            for (jobs) |*j| {
                if (j.fresh_surf != null and !j.in_place) {
                    pool.recycle(j.fresh_surf, j.sw, j.sh);
                    j.fresh_surf = null;
                }
            }
        }
        for (jobs, 0..) |*job, ji| {
            switch (job.action) {
                .fast_empty, .fast_solid, .keep_existing => continue,
                .coarse_grad => {
                    const tw: u32 = @intCast(job.box.right - job.box.left);
                    const th: u32 = @intCast(job.box.bottom - job.box.top);
                    job.sw = @max(1, (tw + 3) / 4);
                    job.sh = @max(1, (th + 3) / 4);
                    job.fresh_surf = try pool.acquire(job.sw, job.sh);
                    try work_indices.append(alloc, ji);
                },
                .full => {
                    job.sw = @intCast(job.box.right - job.box.left);
                    job.sh = @intCast(job.box.bottom - job.box.top);
                    const old = &g.tiles[job.idx];
                    // If this tile's IOSurface was freshly created earlier in this exact same
                    // multi-split render pass (never yet presented to CoreAnimation), mutate it
                    // IN-PLACE: zero IOSurfaceCreate, zero 256 KB copy!
                    if (job.mode == .load and pass_token != 0 and old.pass_id == pass_token and
                        old.kind == .surface and !old.coarse and old.surface != null and
                        old.sw == job.sw and old.sh == job.sh)
                    {
                        job.fresh_surf = old.surface;
                        job.in_place = true;
                        try work_indices.append(alloc, ji);
                        continue;
                    }
                    if (job.mode == .restore_base or (job.mode == .load and base_opt != null and old.kind == .empty)) {
                        base_lock_box = if (base_lock_box.empty()) job.box else base_lock_box.combine(job.box);
                    }
                    job.fresh_surf = try pool.acquire(job.sw, job.sh);
                    try work_indices.append(alloc, ji);
                },
            }
        }

        var base_guard: ?LockGuard = if (!base_lock_box.empty() and base_opt != null)
            LockGuard.acquireRegion(base_opt.?, base_lock_box)
        else
            null;
        defer if (base_guard) |*bg| bg.release();

        // Pass 2: Parallel tile rasterization across Apple Silicon P-cores.
        if (work_indices.items.len > 0) {
            const RasterCtx = struct {
                grid: *const TileGrid,
                jobs: []Job,
                work: []const usize,
                list: *const List,
                areas: []const Box,
                resolver: raster.Resolver,
                base_guard: ?*const LockGuard,
                check_solid: bool,
            };
            var rctx = RasterCtx{
                .grid = g,
                .jobs = jobs,
                .work = work_indices.items,
                .list = list,
                .areas = areas,
                .resolver = resolver,
                .base_guard = if (base_guard) |*bg| bg else null,
                .check_solid = is_final_split,
            };
            const rasterWork = struct {
                fn f(raw: ?*anyopaque, wi: usize) callconv(.c) void {
                    const ctx: *RasterCtx = @ptrCast(@alignCast(raw.?));
                    const job = &ctx.jobs[ctx.work[wi]];
                    const dst = surface.Map.lock(job.fresh_surf, false) orelse {
                        job.failed = true;
                        return;
                    };
                    defer dst.unlock();
                    if (job.action == .coarse_grad) {
                        raster.rasterizeCoarse4(dst.image, job.box, ctx.list);
                        if (ctx.check_solid) job.result_solid = dst.image.isSolid();
                        return;
                    }
                    const old = &ctx.grid.tiles[job.idx];
                    const tw = job.sw;
                    const th = job.sh;
                    const ox = job.box.left;
                    const oy = job.box.top;

                    // Seed untouched pixels when updating only part of a tile or continuing `.load`
                    // (skipped completely when editing an uncommitted split surface in-place!).
                    if (!job.in_place and (!job.full_cover or job.mode == .load)) {
                        switch (old.kind) {
                            .empty => {
                                if ((job.mode == .restore_base or job.mode == .load) and ctx.base_guard != null) {
                                    copyTileFromBase(dst.image, ctx.base_guard.?, job.idx, 0, 0, tw, th, tw, th);
                                } else {
                                    dst.image.clear(0, 0, tw, th, .{ 0, 0, 0, 0 });
                                }
                            },
                            .solid => dst.image.clear(0, 0, tw, th, old.solid_color),
                            .surface => {
                                if (surface.Map.lock(old.surface, true)) |src| {
                                    defer src.unlock();
                                    if (!old.coarse and src.image.w == tw and src.image.h == th) {
                                        for (0..th) |y| @memcpy(dst.image.row(y), src.image.row(y));
                                    } else {
                                        for (0..th) |y| {
                                            const drow = dst.image.row(y);
                                            for (0..tw) |x| drow[x] = sampleCoarsePixel(src.image, @intCast(x), @intCast(y), tw, th);
                                        }
                                    }
                                } else {
                                    dst.image.clear(0, 0, tw, th, .{ 0, 0, 0, 0 });
                                }
                            },
                        }
                        // If transitioning an existing transparent overlay tile to `.restore_base`,
                        // composite its old content over base_grid outside dirty areas first.
                        if (job.mode == .restore_base and old.kind != .empty and !old.seeded_from_base) {
                            if (ctx.base_guard) |bg| {
                                for (0..th) |y| {
                                    const drow = dst.image.row(y);
                                    const gy: u32 = @intCast(oy + @as(i32, @intCast(y)));
                                    for (0..tw) |x| {
                                        const gx: u32 = @intCast(ox + @as(i32, @intCast(x)));
                                        drow[x] = blendOverPixel(bg.readPixel(gx, gy), drow[x]);
                                    }
                                }
                            }
                        }
                    }

                    // Build clipped area list (in screen space, as raster.rasterize expects).
                    var clipped_buf: [32]Box = undefined;
                    var clipped_count: usize = 0;
                    for (ctx.areas) |a| {
                        const hit = a.intersect(job.box);
                        if (hit.empty()) continue;
                        if (clipped_count < clipped_buf.len) {
                            clipped_buf[clipped_count] = hit;
                            clipped_count += 1;
                        } else {
                            clipped_buf[clipped_buf.len - 1] = clipped_buf[clipped_buf.len - 1].combine(hit);
                        }
                    }
                    const local_areas = clipped_buf[0..clipped_count];

                    // Apply clear / restore inside dirty sub-rects before drawing.
                    switch (job.mode) {
                        .clear_rgba, .patch => {
                            const bg = raster.pixel(Color{ ctx.list.clear_rgba[2], ctx.list.clear_rgba[1], ctx.list.clear_rgba[0], ctx.list.clear_rgba[3] } * @as(Color, @splat(255)));
                            for (local_areas) |a| {
                                dst.image.clear(@intCast(a.left - ox), @intCast(a.top - oy), @intCast(a.right - ox), @intCast(a.bottom - oy), bg);
                            }
                        },
                        .clear_transparent => {
                            for (local_areas) |a| {
                                dst.image.clear(@intCast(a.left - ox), @intCast(a.top - oy), @intCast(a.right - ox), @intCast(a.bottom - oy), .{ 0, 0, 0, 0 });
                            }
                        },
                        .restore_base => {
                            if (ctx.base_guard) |bg| {
                                for (local_areas) |a| {
                                    copyTileFromBase(
                                        dst.image,
                                        bg,
                                        job.idx,
                                        @intCast(a.left - ox),
                                        @intCast(a.top - oy),
                                        @intCast(a.right - ox),
                                        @intCast(a.bottom - oy),
                                        tw,
                                        th,
                                    );
                                }
                            } else {
                                for (local_areas) |a| {
                                    dst.image.clear(@intCast(a.left - ox), @intCast(a.top - oy), @intCast(a.right - ox), @intCast(a.bottom - oy), .{ 0, 0, 0, 0 });
                                }
                            }
                        },
                        .load => {},
                    }

                    raster.rasterize(.{ .im = dst.image, .ox = ox, .oy = oy }, ctx.list, local_areas, false, ctx.resolver);
                    if (ctx.check_solid) job.result_solid = dst.image.isSolid();
                }
            }.f;
            if (work_indices.items.len >= 2) {
                surface.dispatchParallel(work_indices.items.len, &rctx, rasterWork);
            } else {
                rasterWork(&rctx, 0);
            }
        }

        // Main thread: Commit tile states & CoreAnimation layer updates in one transaction.
        if (root_layer != null and !in_tx) surface.Transaction.begin();
        errdefer if (root_layer != null and !in_tx) surface.Transaction.commit();
        if (root_layer != null) g.attached_root = root_layer;

        for (jobs) |*job| {
            if (job.failed) {
                if (job.fresh_surf != null and !job.in_place) {
                    pool.recycle(job.fresh_surf, job.sw, job.sh);
                    job.fresh_surf = null;
                }
                continue;
            }
            const t = &g.tiles[job.idx];
            if (job.action == .keep_existing) {
                if (root_layer != null or is_final_split) t.pass_id = 0;
                // Mount existing tile if this final split is presenting to `root_layer`.
                if (root_layer != null) {
                    switch (t.kind) {
                        .empty => {
                            if (t.layer != null and t.visible) {
                                send(void, t.layer, "setHidden:", .{true});
                                t.visible = false;
                            }
                        },
                        .solid => {
                            if (t.layer == null) t.layer = try surface.makeLayer(root_layer, g.z_pos);
                            send(void, t.layer, "setContents:", .{@as(Obj, null)});
                            surface.setLayerSolidColor(t.layer, t.solid_color);
                            send(void, t.layer, "setContentsScale:", .{scale});
                            send(void, t.layer, "setBounds:", .{layerBounds(job.box, scale)});
                            send(void, t.layer, "setPosition:", .{layerOrigin(job.box, scale, win_h, flipped)});
                            if (!t.visible) {
                                send(void, t.layer, "setHidden:", .{false});
                                t.visible = true;
                            }
                        },
                        .surface => {
                            if (t.layer == null) t.layer = try surface.makeLayer(root_layer, g.z_pos);
                            surface.clearLayerSolidColor(t.layer);
                            send(void, t.layer, "setContentsScale:", .{scale});
                            send(void, t.layer, "setOpaque:", .{t.opaque_pixels});
                            send(void, t.layer, "setMagnificationFilter:", .{if (t.coarse) surface.kCAFilterLinear else surface.kCAFilterNearest});
                            send(void, t.layer, "setContents:", .{t.surface});
                            send(void, t.layer, "setBounds:", .{layerBounds(job.box, scale)});
                            send(void, t.layer, "setPosition:", .{layerOrigin(job.box, scale, win_h, flipped)});
                            if (!t.visible) {
                                send(void, t.layer, "setHidden:", .{false});
                                t.visible = true;
                            }
                        },
                    }
                }
                continue;
            }
            // If repairing `base_grid` under a non-layered frame, preserve untouched old pixels
            // into `handoff_fg` (zero-copy ownership transfer) before mutating `t`.
            if (handoff_fg) |hfg| {
                if (job.idx < hfg.tiles.len and hfg.tiles[job.idx].kind == .empty and t.kind != .empty) {
                    const ft = &hfg.tiles[job.idx];
                    ft.kind = t.kind;
                    ft.coarse = t.coarse;
                    ft.opaque_pixels = t.opaque_pixels;
                    ft.solid_color = t.solid_color;
                    ft.surface = t.surface;
                    ft.sw = t.sw;
                    ft.sh = t.sh;
                    ft.gen = t.gen;
                    ft.pass_id = 0;
                    ft.seeded_from_base = true;
                    // Ownership of `t.surface` moved to `ft`; clear so `t` won't recycle it.
                    t.surface = null;
                    t.sw = 0;
                    t.sh = 0;
                    t.gen = 0;
                    t.pass_id = 0;
                    if (root_layer != null) {
                        if (ft.layer == null) ft.layer = try surface.makeLayer(root_layer, hfg.z_pos);
                        switch (ft.kind) {
                            .empty => {},
                            .solid => {
                                send(void, ft.layer, "setContents:", .{@as(Obj, null)});
                                surface.setLayerSolidColor(ft.layer, ft.solid_color);
                                send(void, ft.layer, "setContentsScale:", .{scale});
                                send(void, ft.layer, "setBounds:", .{layerBounds(job.box, scale)});
                                send(void, ft.layer, "setPosition:", .{layerOrigin(job.box, scale, win_h, flipped)});
                                if (!ft.visible) {
                                    send(void, ft.layer, "setHidden:", .{false});
                                    ft.visible = true;
                                }
                            },
                            .surface => {
                                surface.clearLayerSolidColor(ft.layer);
                                send(void, ft.layer, "setContentsScale:", .{scale});
                                send(void, ft.layer, "setOpaque:", .{ft.opaque_pixels});
                                send(void, ft.layer, "setMagnificationFilter:", .{if (ft.coarse) surface.kCAFilterLinear else surface.kCAFilterNearest});
                                send(void, ft.layer, "setContents:", .{ft.surface});
                                send(void, ft.layer, "setBounds:", .{layerBounds(job.box, scale)});
                                send(void, ft.layer, "setPosition:", .{layerOrigin(job.box, scale, win_h, flipped)});
                                if (!ft.visible) {
                                    send(void, ft.layer, "setHidden:", .{false});
                                    ft.visible = true;
                                }
                            },
                        }
                    }
                }
            }
            const solid_opt: ?Pixel = switch (job.action) {
                .fast_empty => Pixel{ 0, 0, 0, 0 },
                .fast_solid => job.fast_pixel,
                .coarse_grad, .full => job.result_solid,
                .keep_existing => unreachable,
            };
            const is_empty_overlay = g.is_overlay and (job.action == .fast_empty or (solid_opt != null and solid_opt.?[3] == 0 and job.mode != .restore_base and !(job.mode == .load and base_opt != null)));
            t.seeded_from_base = (job.mode == .restore_base) or (job.mode == .load and base_opt != null);

            if (is_empty_overlay) {
                if (job.fresh_surf != null and !job.in_place) {
                    pool.recycle(job.fresh_surf, job.sw, job.sh);
                    job.fresh_surf = null;
                }
                if (t.surface != null) {
                    pool.recycle(t.surface, t.sw, t.sh);
                    t.surface = null;
                }
                t.kind = .empty;
                t.coarse = false;
                t.opaque_pixels = false;
                t.solid_color = .{ 0, 0, 0, 0 };
                t.sw = 0;
                t.sh = 0;
                t.gen = 0;
                t.pass_id = 0;
                if (t.layer != null) {
                    send(void, t.layer, "setContents:", .{@as(Obj, null)});
                    surface.clearLayerSolidColor(t.layer);
                    if (t.visible) {
                        send(void, t.layer, "setHidden:", .{true});
                        t.visible = false;
                    }
                }
            } else if (solid_opt) |px| {
                if (job.fresh_surf != null and !job.in_place) {
                    pool.recycle(job.fresh_surf, job.sw, job.sh);
                    job.fresh_surf = null;
                }
                if (t.surface != null) {
                    pool.recycle(t.surface, t.sw, t.sh);
                    t.surface = null;
                }
                const same_solid = t.kind == .solid and @as(u32, @bitCast(t.solid_color)) == @as(u32, @bitCast(px));
                t.kind = .solid;
                t.coarse = false;
                t.opaque_pixels = (px[3] == 255);
                t.solid_color = px;
                t.sw = 0;
                t.sh = 0;
                t.gen = 0;
                t.pass_id = 0;
                if (root_layer != null) {
                    const created = t.layer == null;
                    if (created) t.layer = try surface.makeLayer(root_layer, g.z_pos);
                    if (created or !same_solid or !t.visible) {
                        send(void, t.layer, "setContents:", .{@as(Obj, null)});
                        surface.setLayerSolidColor(t.layer, px);
                    }
                    send(void, t.layer, "setContentsScale:", .{scale});
                    send(void, t.layer, "setBounds:", .{layerBounds(job.box, scale)});
                    send(void, t.layer, "setPosition:", .{layerOrigin(job.box, scale, win_h, flipped)});
                    if (!t.visible) {
                        send(void, t.layer, "setHidden:", .{false});
                        t.visible = true;
                    }
                }
            } else {
                const old_surf = if (job.in_place) null else t.surface;
                const old_w = t.sw;
                const old_h = t.sh;
                t.kind = .surface;
                t.coarse = (job.action == .coarse_grad);
                t.opaque_pixels = (!g.is_overlay and list.clear_rgba[3] >= 0.9999) or t.seeded_from_base;
                t.surface = job.fresh_surf;
                t.sw = job.sw;
                t.sh = job.sh;
                t.gen +%= 1;
                if (t.gen == 0) t.gen = 1;
                t.pass_id = if (root_layer == null and !is_final_split) pass_token else 0;
                job.fresh_surf = null;
                if (root_layer != null) {
                    if (t.layer == null) t.layer = try surface.makeLayer(root_layer, g.z_pos);
                    surface.clearLayerSolidColor(t.layer);
                    send(void, t.layer, "setContentsScale:", .{scale});
                    send(void, t.layer, "setOpaque:", .{t.opaque_pixels});
                    send(void, t.layer, "setMagnificationFilter:", .{if (t.coarse) surface.kCAFilterLinear else surface.kCAFilterNearest});
                    send(void, t.layer, "setContents:", .{t.surface});
                    send(void, t.layer, "setBounds:", .{layerBounds(job.box, scale)});
                    send(void, t.layer, "setPosition:", .{layerOrigin(job.box, scale, win_h, flipped)});
                    if (!t.visible) {
                        send(void, t.layer, "setHidden:", .{false});
                        t.visible = true;
                    }
                }
                if (old_surf != null) pool.recycle(old_surf, old_w, old_h);
            }
        }
        if (root_layer != null and !in_tx) surface.Transaction.commit();
    }

    /// Zero-copy promote every non-empty tile from `fg` (seeded from `base`) directly into `base`,
    /// preserving composited pixels outside a partial `mode == 1` damage area without any pixel copy.
    pub fn absorbOverlayInTransaction(
        base: *TileGrid,
        fg: *TileGrid,
        pool: *surface.SurfacePool,
        root_layer: Obj,
        scale: f64,
        win_h: u32,
        flipped: bool,
    ) !void {
        if (base.tiles.len != fg.tiles.len) return;
        for (base.tiles, fg.tiles, 0..) |*bt, *ft, idx| {
            if (ft.kind == .empty) continue;
            // Recycle old base tile surface before replacing with promoted fg tile.
            if (bt.surface != null) {
                pool.recycle(bt.surface, bt.sw, bt.sh);
                bt.surface = null;
            }
            bt.kind = ft.kind;
            bt.coarse = ft.coarse;
            bt.opaque_pixels = ft.opaque_pixels;
            bt.solid_color = ft.solid_color;
            bt.surface = ft.surface;
            bt.sw = ft.sw;
            bt.sh = ft.sh;
            bt.gen = ft.gen;
            bt.seeded_from_base = false;

            // Detach fg tile cleanly (ownership of `ft.surface` transferred to `bt`).
            if (ft.layer != null) {
                send(void, ft.layer, "setHidden:", .{true});
                send(void, ft.layer, "setContents:", .{@as(Obj, null)});
                surface.clearLayerSolidColor(ft.layer);
                ft.visible = false;
            }
            ft.kind = .empty;
            ft.coarse = false;
            ft.seeded_from_base = false;
            ft.solid_color = .{ 0, 0, 0, 0 };
            ft.surface = null;
            ft.sw = 0;
            ft.sh = 0;
            ft.gen = 0;

            if (root_layer != null) {
                const row: u32 = @intCast(idx / base.cols);
                const col: u32 = @intCast(idx % base.cols);
                const tbox = tileBox(col, row, base.width, base.height);
                if (bt.layer == null) bt.layer = try surface.makeLayer(root_layer, base.z_pos);
                switch (bt.kind) {
                    .empty => {
                        send(void, bt.layer, "setHidden:", .{true});
                        bt.visible = false;
                    },
                    .solid => {
                        send(void, bt.layer, "setContents:", .{@as(Obj, null)});
                        surface.setLayerSolidColor(bt.layer, bt.solid_color);
                        send(void, bt.layer, "setContentsScale:", .{scale});
                        send(void, bt.layer, "setBounds:", .{layerBounds(tbox, scale)});
                        send(void, bt.layer, "setPosition:", .{layerOrigin(tbox, scale, win_h, flipped)});
                        if (!bt.visible) {
                            send(void, bt.layer, "setHidden:", .{false});
                            bt.visible = true;
                        }
                    },
                    .surface => {
                        surface.clearLayerSolidColor(bt.layer);
                        send(void, bt.layer, "setContentsScale:", .{scale});
                        send(void, bt.layer, "setOpaque:", .{bt.opaque_pixels});
                        send(void, bt.layer, "setMagnificationFilter:", .{if (bt.coarse) surface.kCAFilterLinear else surface.kCAFilterNearest});
                        send(void, bt.layer, "setContents:", .{bt.surface});
                        send(void, bt.layer, "setBounds:", .{layerBounds(tbox, scale)});
                        send(void, bt.layer, "setPosition:", .{layerOrigin(tbox, scale, win_h, flipped)});
                        if (!bt.visible) {
                            send(void, bt.layer, "setHidden:", .{false});
                            bt.visible = true;
                        }
                    },
                }
            }
        }
    }

    pub fn ensureMountedInTransaction(g: *TileGrid, root_layer: Obj, scale: f64, win_h: u32, flipped: bool) !void {
        if (root_layer == null) return;
        g.attached_root = root_layer;
        for (0..g.rows) |ry| {
            const row: u32 = @intCast(ry);
            for (0..g.cols) |cx| {
                const col: u32 = @intCast(cx);
                const idx = @as(usize, row) * g.cols + col;
                const t = &g.tiles[idx];
                const tbox = tileBox(col, row, g.width, g.height);
                switch (t.kind) {
                    .empty => {
                        if (t.layer != null and t.visible) {
                            send(void, t.layer, "setHidden:", .{true});
                            t.visible = false;
                        }
                    },
                    .solid => {
                        if (t.layer == null) t.layer = try surface.makeLayer(root_layer, g.z_pos);
                        send(void, t.layer, "setContents:", .{@as(Obj, null)});
                        surface.setLayerSolidColor(t.layer, t.solid_color);
                        send(void, t.layer, "setContentsScale:", .{scale});
                        send(void, t.layer, "setBounds:", .{layerBounds(tbox, scale)});
                        send(void, t.layer, "setPosition:", .{layerOrigin(tbox, scale, win_h, flipped)});
                        if (!t.visible) {
                            send(void, t.layer, "setHidden:", .{false});
                            t.visible = true;
                        }
                    },
                    .surface => {
                        if (t.layer == null) t.layer = try surface.makeLayer(root_layer, g.z_pos);
                        surface.clearLayerSolidColor(t.layer);
                        send(void, t.layer, "setContentsScale:", .{scale});
                        send(void, t.layer, "setOpaque:", .{t.opaque_pixels});
                        send(void, t.layer, "setMagnificationFilter:", .{if (t.coarse) surface.kCAFilterLinear else surface.kCAFilterNearest});
                        send(void, t.layer, "setContents:", .{t.surface});
                        send(void, t.layer, "setBounds:", .{layerBounds(tbox, scale)});
                        send(void, t.layer, "setPosition:", .{layerOrigin(tbox, scale, win_h, flipped)});
                        if (!t.visible) {
                            send(void, t.layer, "setHidden:", .{false});
                            t.visible = true;
                        }
                    },
                }
            }
        }
    }
};

/// 2-slot pure-IOSurface + CALayer swap with automatic 0-byte solid collapse.
pub const LayerSwap = struct {
    const Slot = struct {
        surface: Obj = null,
        w: u32 = 0,
        h: u32 = 0,

        fn release(s: *Slot, pool: ?*surface.SurfacePool) void {
            if (s.surface != null) {
                if (pool) |p| p.recycle(s.surface, s.w, s.h) else surface.CFRelease(s.surface);
            }
            s.* = .{};
        }
    };

    slots: [2]Slot = @splat(.{}),
    front: usize = 0,
    is_solid: bool = false,
    solid_color: Pixel = .{ 0, 0, 0, 0 },
    swapped_since_trim: bool = false,
    cached_frames: u8 = 0,
    layer: Obj = null,
    visible: bool = false,
    frame_box: Box = std.mem.zeroes(Box),
    content_key: u64 = 0,
    geom_key: u64 = 0,
    attached_root: Obj = null,
    z: f64 = 0,
    input_key: ?u64 = null,
    translation: ?[2]f32 = .{ 0, 0 },

    fn recordPlacement(s: *LayerSwap, pose: Pose) void {
        s.translation = if (pose.affine == null and pose.sx == 1 and pose.sy == 1 and pose.opacity == 1 and pose.tx >= 0 and pose.ty >= 0 and pose.tx < 1 and pose.ty < 1)
            .{ pose.tx, pose.ty }
        else
            null;
    }

    pub fn deinit(s: *LayerSwap, pool: ?*surface.SurfacePool) void {
        surface.removeLayer(&s.layer);
        for (&s.slots) |*slot| slot.release(pool);
        s.* = .{};
    }

    pub fn hide(s: *LayerSwap) void {
        if (s.layer != null and s.visible) {
            send(void, s.layer, "setHidden:", .{true});
        }
        s.visible = false;
    }

    fn releaseBackBuffers(s: *LayerSwap, pool: ?*surface.SurfacePool) void {
        for (&s.slots, 0..) |*slot, idx| {
            if (idx != s.front or s.is_solid) slot.release(pool);
        }
    }

    pub fn trim(s: *LayerSwap, release_all: bool, release_back: bool, pool: ?*surface.SurfacePool) void {
        if (release_all or !s.visible) {
            s.deinit(pool);
        } else if (release_back or !s.swapped_since_trim) {
            s.releaseBackBuffers(pool);
        }
        s.swapped_since_trim = false;
    }

    fn ensureLayer(s: *LayerSwap, root: Obj, z_pos: f64) !void {
        if (s.layer != null and s.attached_root == root) return;
        surface.removeLayer(&s.layer);
        s.layer = try surface.makeLayer(root, z_pos);
        s.attached_root = root;
        s.visible = false;
    }

    fn nextIndex(s: *const LayerSwap) usize {
        return (s.front + 1) % s.slots.len;
    }

    pub fn writableBack(s: *LayerSwap, w: u32, h: u32, pool: *surface.SurfacePool) !Obj {
        const back = &s.slots[s.nextIndex()];
        if (back.surface != null) {
            if (back.w == w and back.h == h and !surface.IOSurfaceIsInUse(back.surface)) {
                _ = surface.makeNonVolatile(back.surface);
                return back.surface;
            }
            back.release(pool);
        }
        const surf = try pool.acquire(w, h);
        back.* = .{ .surface = surf, .w = w, .h = h };
        return surf;
    }

    /// Commit the back buffer written by `writableBack`, collapsing to a 0-byte
    /// solid CALayer if `solid_opt` is non-null.
    pub fn presentBackGeom(
        s: *LayerSwap,
        root: Obj,
        z_pos: f64,
        box: Box,
        pose: Pose,
        key: u64,
        geom_key: u64,
        scale: f64,
        win_h: u32,
        flipped: bool,
        solid_opt: ?Pixel,
        pool: ?*surface.SurfacePool,
    ) !void {
        try s.ensureLayer(root, z_pos);
        s.z = z_pos;
        s.swapped_since_trim = true;
        s.cached_frames = 0;

        if (solid_opt) |px| {
            // 0-byte solid layer! Recycle all IOSurface slots.
            s.is_solid = true;
            s.solid_color = px;
            send(void, s.layer, "setContents:", .{@as(Obj, null)});
            surface.setLayerSolidColor(s.layer, px);
            for (&s.slots) |*slot| slot.release(pool);
        } else {
            s.is_solid = false;
            const prev_front = s.front;
            s.front = s.nextIndex();
            const surf = s.slots[s.front].surface;
            surface.clearLayerSolidColor(s.layer);
            send(void, s.layer, "setOpaque:", .{false});
            send(void, s.layer, "setContents:", .{surf});
            // Mark retired slot volatile immediately if WindowServer is done with it.
            const retired = &s.slots[prev_front];
            if (retired.surface != null and !surface.IOSurfaceIsInUse(retired.surface)) {
                surface.setVolatile(retired.surface);
            }
        }
        send(void, s.layer, "setContentsScale:", .{scale});
        send(void, s.layer, "setBounds:", .{layerBounds(box, scale)});
        send(void, s.layer, "setPosition:", .{layerOrigin(box, scale, win_h, flipped)});
        send(void, s.layer, "setTransform:", .{poseTransform(box, pose, scale, flipped)});
        send(void, s.layer, "setOpacity:", .{@as(f32, std.math.clamp(pose.opacity, 0, 1))});
        if (!s.visible) {
            send(void, s.layer, "setHidden:", .{false});
            s.visible = true;
        }
        s.frame_box = box;
        s.recordPlacement(pose);
        s.content_key = key;
        s.geom_key = geom_key;
        s.input_key = null;
    }

    pub fn presentCached(s: *LayerSwap, box: Box, pose: Pose, scale: f64, win_h: u32, flipped: bool, pool: ?*surface.SurfacePool) void {
        if (s.cached_frames < 4) {
            s.cached_frames += 1;
            if (s.cached_frames == 4) s.releaseBackBuffers(pool);
        }
        if (s.layer == null) return;
        send(void, s.layer, "setContentsScale:", .{scale});
        send(void, s.layer, "setBounds:", .{layerBounds(box, scale)});
        send(void, s.layer, "setPosition:", .{layerOrigin(box, scale, win_h, flipped)});
        send(void, s.layer, "setTransform:", .{poseTransform(box, pose, scale, flipped)});
        send(void, s.layer, "setOpacity:", .{@as(f32, std.math.clamp(pose.opacity, 0, 1))});
        if (!s.visible) {
            send(void, s.layer, "setHidden:", .{false});
            s.visible = true;
        }
        s.frame_box = box;
        s.recordPlacement(pose);
    }

    pub fn sameSize(a: Box, b: Box) bool {
        return (a.right - a.left) == (b.right - b.left) and (a.bottom - a.top) == (b.bottom - b.top);
    }

    pub fn hasSurface(s: *const LayerSwap) bool {
        if (s.is_solid and s.visible) return true;
        for (s.slots) |slot| if (slot.surface != null) return true;
        return false;
    }

    pub fn frontSurface(s: *const LayerSwap) Obj {
        return if (s.is_solid) null else s.slots[s.front].surface;
    }
};

/// Sparse 256x256 tiled scroll ring hosted inside a rounded-clipping CoreAnimation layer.
/// Scrolling only updates `CALayer` positions/contentsRects at 120 Hz; partial text/row
/// writes only touch the affected 256x256 tiles in parallel via GCD.
pub const ScrollBandLayer = struct {
    const SliceLayer = struct {
        layer: Obj = null,
        surf: Obj = null,
        gen: u64 = 0,
        visible: bool = false,
        has_solid: bool = false,
        solid: Pixel = .{ 0, 0, 0, 0 },
        last_scale: f64 = 0,
        last_opaque: bool = false,
        last_coarse: bool = false,
        has_props: bool = false,
        last_pos: surface.CGPoint = .{},
        last_bounds: surface.CGRect = .{},
        last_crect: surface.CGRect = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 1, .height = 1 } },
    };

    grid: TileGrid = .{ .z_pos = 0.0, .is_overlay = false },
    clip_layer: Obj = null,
    attached_root: Obj = null,
    parent_flipped: bool = false,
    slices: std.ArrayList(SliceLayer) = .empty,
    visible: bool = false,
    view: Box = std.mem.zeroes(Box),
    ring_y: u32 = 0,
    uniform: bool = false,
    shell: ?RoundedShell = null,

    pub fn width(s: *const ScrollBandLayer) u32 {
        return s.grid.width;
    }
    pub fn height(s: *const ScrollBandLayer) u32 {
        return s.grid.height;
    }
    pub fn hasRing(s: *const ScrollBandLayer) bool {
        return s.grid.width > 0 and s.grid.height > 0 and s.grid.tiles.len > 0;
    }

    pub fn fit(s: *ScrollBandLayer, w: u32, h: u32, pool: *surface.SurfacePool) !bool {
        const changed = (s.grid.width != w or s.grid.height != h);
        try s.grid.resize(w, h, pool);
        return changed;
    }

    pub fn paint(
        s: *ScrollBandLayer,
        list: *const List,
        areas: []const Box,
        seed: bool,
        allow_coarse: bool,
        resolver: raster.Resolver,
        pool: *surface.SurfacePool,
    ) !void {
        try s.grid.renderEx(
            list,
            list,
            areas,
            if (seed) .clear_rgba else .patch,
            null,
            null,
            allow_coarse,
            resolver,
            pool,
            null, // Mounted via wrapped slices in `clip_layer`
            1.0,
            s.grid.height,
            true,
            true,
        );
    }

    fn ensureClipLayer(s: *ScrollBandLayer, root: Obj, parent_flipped: bool) !void {
        if (s.clip_layer != null and s.attached_root == root and s.parent_flipped == parent_flipped) return;
        s.detachLayersInTransaction();
        const clip = try surface.makeLayer(root, 10.0);
        send(void, clip, "setMasksToBounds:", .{true});
        send(void, clip, "setGeometryFlipped:", .{!parent_flipped});
        s.clip_layer = clip;
        s.attached_root = root;
        s.parent_flipped = parent_flipped;
        s.visible = false;
    }

    fn detachLayersInTransaction(s: *ScrollBandLayer) void {
        for (s.slices.items) |*sl| {
            surface.removeLayer(&sl.layer);
            sl.surf = null;
            sl.gen = 0;
            sl.visible = false;
        }
        s.slices.clearRetainingCapacity();
        surface.removeLayer(&s.clip_layer);
        s.attached_root = null;
        s.visible = false;
    }

    pub fn hideInTransaction(s: *ScrollBandLayer) void {
        if (s.clip_layer != null and s.visible) {
            send(void, s.clip_layer, "setHidden:", .{true});
        }
        s.visible = false;
    }

    pub fn releaseSurfaceInTransaction(s: *ScrollBandLayer, pool: ?*surface.SurfacePool) void {
        for (s.slices.items) |*sl| {
            if (sl.layer != null) {
                send(void, sl.layer, "setHidden:", .{true});
                send(void, sl.layer, "setContents:", .{@as(Obj, null)});
                surface.clearLayerSolidColor(sl.layer);
                sl.surf = null;
                sl.gen = 0;
                sl.has_solid = false;
                sl.has_props = false;
                sl.visible = false;
            }
        }
        s.hideInTransaction();
        s.grid.deinit(pool);
    }

    pub fn deinit(s: *ScrollBandLayer, pool: ?*surface.SurfacePool) void {
        if (s.clip_layer != null) {
            surface.Transaction.begin();
            s.detachLayersInTransaction();
            surface.Transaction.commit();
        }
        s.slices.deinit(alloc);
        s.grid.deinit(pool);
        s.* = .{};
    }

    fn acquireSlice(s: *ScrollBandLayer, idx: usize) !*SliceLayer {
        while (s.slices.items.len <= idx) {
            const layer = try surface.makeLayer(s.clip_layer, 0.0);
            try s.slices.append(alloc, .{ .layer = layer });
        }
        return &s.slices.items[idx];
    }

    pub fn presentInShell(
        s: *ScrollBandLayer,
        root: Obj,
        view: Box,
        shell: ?RoundedShell,
        ring_y: u32,
        uniform: bool,
        scale: f64,
        win_h: u32,
        parent_flipped: bool,
    ) !void {
        if (!s.hasRing()) return error.MissingScrollSurface;
        try s.ensureClipLayer(root, parent_flipped);

        const bh: u32 = @intCast(view.bottom - view.top);
        const tex_h: u32 = s.grid.height;
        const ry: u32 = ring_y % tex_h;
        const outer = if (shell) |q| q.box else view;
        const offset_x: u32 = @intCast(view.left - outer.left);
        const offset_y: u32 = @intCast(view.top - outer.top);
        const radius: f64 = if (shell) |q| q.radius else 0;

        send(void, s.clip_layer, "setCornerRadius:", .{radius / scale});
        send(void, s.clip_layer, "setContentsScale:", .{scale});
        send(void, s.clip_layer, "setBounds:", .{layerBounds(outer, scale)});
        send(void, s.clip_layer, "setPosition:", .{layerOrigin(outer, scale, win_h, parent_flipped)});

        var count: usize = 0;
        var y: u32 = 0;
        while (y < bh) {
            const pos = (ry + y) % tex_h;
            const tile_row = pos / tile_size;
            const local_y = pos - tile_row * tile_size;
            const row_h = @min(tile_size, tex_h - tile_row * tile_size);
            const len = @min(bh - y, row_h - local_y);

            var col: u32 = 0;
            while (col < s.grid.cols) {
                const idx = @as(usize, tile_row) * s.grid.cols + col;
                const tile = &s.grid.tiles[idx];
                const x0 = col * tile_size;
                const tw = @min(tile_size, s.grid.width - x0);

                switch (tile.kind) {
                    .empty => {
                        col += 1;
                    },
                    .solid => {
                        if (!uniform and tile.solid_color[3] == 0) {
                            col += 1;
                            continue;
                        }
                        // Coalesce horizontally adjacent solid tiles with identical color.
                        const ref = tile.solid_color;
                        var run_w: u32 = tw;
                        var next_col = col + 1;
                        while (next_col < s.grid.cols) : (next_col += 1) {
                            const nt = &s.grid.tiles[@as(usize, tile_row) * s.grid.cols + next_col];
                            if (nt.kind != .solid or @as(u32, @bitCast(nt.solid_color)) != @as(u32, @bitCast(ref))) break;
                            run_w += @min(tile_size, s.grid.width - next_col * tile_size);
                        }
                        const sl = try s.acquireSlice(count);
                        if (sl.surf != null) {
                            send(void, sl.layer, "setContents:", .{@as(Obj, null)});
                            sl.surf = null;
                            sl.gen = 0;
                        }
                        const eff_opaque = uniform or ref[3] == 255;
                        if (!sl.has_solid or @as(u32, @bitCast(sl.solid)) != @as(u32, @bitCast(ref))) {
                            surface.setLayerSolidColor(sl.layer, ref);
                            sl.has_solid = true;
                            sl.solid = ref;
                            sl.last_opaque = ref[3] == 255;
                        }
                        if (!sl.has_props or sl.last_scale != scale) {
                            send(void, sl.layer, "setContentsScale:", .{scale});
                            sl.last_scale = scale;
                        }
                        if (!sl.has_props or sl.last_opaque != eff_opaque) {
                            send(void, sl.layer, "setOpaque:", .{eff_opaque});
                            sl.last_opaque = eff_opaque;
                        }
                        const pos_pt = surface.CGPoint{
                            .x = @as(f64, @floatFromInt(offset_x + x0)) / scale,
                            .y = @as(f64, @floatFromInt(offset_y + y)) / scale,
                        };
                        const bnd_rect = surface.CGRect{
                            .origin = .{ .x = 0, .y = 0 },
                            .size = .{
                                .width = @as(f64, @floatFromInt(run_w)) / scale,
                                .height = @as(f64, @floatFromInt(len)) / scale,
                            },
                        };
                        if (!sl.has_props or sl.last_pos.x != pos_pt.x or sl.last_pos.y != pos_pt.y) {
                            send(void, sl.layer, "setPosition:", .{pos_pt});
                            sl.last_pos = pos_pt;
                        }
                        if (!sl.has_props or sl.last_bounds.size.width != bnd_rect.size.width or sl.last_bounds.size.height != bnd_rect.size.height) {
                            send(void, sl.layer, "setBounds:", .{bnd_rect});
                            sl.last_bounds = bnd_rect;
                        }
                        sl.has_props = true;
                        if (!sl.visible) {
                            send(void, sl.layer, "setHidden:", .{false});
                            sl.visible = true;
                        }
                        count += 1;
                        col = next_col;
                    },
                    .surface => {
                        const sl = try s.acquireSlice(count);
                        if (sl.has_solid) {
                            surface.clearLayerSolidColor(sl.layer);
                            sl.has_solid = false;
                        }
                        if (sl.surf != tile.surface) {
                            send(void, sl.layer, "setContents:", .{tile.surface});
                            sl.surf = tile.surface;
                            sl.gen = tile.gen;
                        } else if (sl.gen != tile.gen) {
                            send(void, sl.layer, "setContents:", .{@as(Obj, null)});
                            send(void, sl.layer, "setContents:", .{tile.surface});
                            sl.gen = tile.gen;
                        }
                        if (!sl.has_props or sl.last_coarse != tile.coarse) {
                            send(void, sl.layer, "setMagnificationFilter:", .{if (tile.coarse) surface.kCAFilterLinear else surface.kCAFilterNearest});
                            sl.last_coarse = tile.coarse;
                        }
                        if (!sl.has_props or sl.last_scale != scale) {
                            send(void, sl.layer, "setContentsScale:", .{scale});
                            sl.last_scale = scale;
                        }
                        if (!sl.has_props or sl.last_opaque != uniform) {
                            send(void, sl.layer, "setOpaque:", .{uniform});
                            sl.last_opaque = uniform;
                        }
                        const pos_pt = surface.CGPoint{
                            .x = @as(f64, @floatFromInt(offset_x + x0)) / scale,
                            .y = @as(f64, @floatFromInt(offset_y + y)) / scale,
                        };
                        const bnd_rect = surface.CGRect{
                            .origin = .{ .x = 0, .y = 0 },
                            .size = .{
                                .width = @as(f64, @floatFromInt(tw)) / scale,
                                .height = @as(f64, @floatFromInt(len)) / scale,
                            },
                        };
                        const denom: f64 = @floatFromInt(row_h);
                        const crect = surface.CGRect{
                            .origin = .{ .x = 0, .y = @as(f64, @floatFromInt(local_y)) / denom },
                            .size = .{ .width = 1.0, .height = @as(f64, @floatFromInt(len)) / denom },
                        };
                        if (!sl.has_props or sl.last_pos.x != pos_pt.x or sl.last_pos.y != pos_pt.y) {
                            send(void, sl.layer, "setPosition:", .{pos_pt});
                            sl.last_pos = pos_pt;
                        }
                        if (!sl.has_props or sl.last_bounds.size.width != bnd_rect.size.width or sl.last_bounds.size.height != bnd_rect.size.height) {
                            send(void, sl.layer, "setBounds:", .{bnd_rect});
                            sl.last_bounds = bnd_rect;
                        }
                        if (!sl.has_props or sl.last_crect.origin.y != crect.origin.y or sl.last_crect.size.height != crect.size.height) {
                            send(void, sl.layer, "setContentsRect:", .{crect});
                            sl.last_crect = crect;
                        }
                        sl.has_props = true;
                        if (!sl.visible) {
                            send(void, sl.layer, "setHidden:", .{false});
                            sl.visible = true;
                        }
                        count += 1;
                        col += 1;
                    },
                }
            }
            y += len;
        }

        for (s.slices.items[count..]) |*sl| {
            if (!sl.visible and sl.surf == null and !sl.has_solid) continue;
            send(void, sl.layer, "setHidden:", .{true});
            send(void, sl.layer, "setContents:", .{@as(Obj, null)});
            surface.clearLayerSolidColor(sl.layer);
            sl.surf = null;
            sl.gen = 0;
            sl.has_solid = false;
            sl.has_props = false;
            sl.visible = false;
        }

        if (!s.visible) {
            send(void, s.clip_layer, "setHidden:", .{false});
            s.visible = true;
        }
        s.view = view;
        s.ring_y = ry;
        s.shell = shell;
        s.uniform = uniform;
    }
};

pub const ActiveMode = enum { none, scroll, overlay };
pub const BaseState = enum { none, scroll_prefix, full_workbench };

pub const Panel = struct {
    pub const band_height = panel_band_height;
    pub const capacity = max_panel_bands;
    pub const Band = struct {
        region: Box = std.mem.zeroes(Box),
        geom: u64 = 0,
        input: u64 = 0,
        content: ?u64 = null,
    };

    parts: [capacity]LayerSwap = @splat(.{}),
    bands: [capacity]Band = @splat(.{}),
    count: usize = 0,

    pub fn resize(panel: *Panel, rows: usize, pool: ?*surface.SurfacePool) void {
        std.debug.assert(rows <= capacity);
        if (rows != panel.count) panel.bands = @splat(.{});
        while (panel.count > rows) {
            panel.count -= 1;
            panel.parts[panel.count].deinit(pool);
        }
        panel.count = rows;
    }

    pub fn hide(panel: *Panel) void {
        for (panel.parts[0..panel.count]) |*part| part.hide();
    }

    pub fn visible(panel: *const Panel) bool {
        for (panel.parts[0..panel.count]) |*part| if (part.visible) return true;
        return false;
    }

    pub fn deinit(panel: *Panel, pool: ?*surface.SurfacePool) void {
        for (&panel.parts) |*part| part.deinit(pool);
        panel.* = .{};
    }
};

pub const CaCompositor = struct {
    scroll: ScrollBandLayer = .{},
    scroll_patch: LayerSwap = .{},
    chrome: [max_chrome_layers]LayerSwap = @splat(.{}),
    dock_shadow: LayerSwap = .{},
    dock_lens: LayerSwap = .{},
    dock_chrome: LayerSwap = .{},
    header: LayerSwap = .{},
    overlay: LayerSwap = .{},
    panel: Panel = .{},
    overlay_rows: LayerSwap = .{},
    tooltip: LayerSwap = .{},
    mode: ActiveMode = .none,
    base_state: BaseState = .none,
    base_key: u64 = 0,
    overlay_geom_key: u64 = 0,
    overlay_sample_key: u64 = 0,

    pub fn isActive(c: *const CaCompositor) bool {
        return c.mode != .none;
    }

    pub fn anyVisible(c: *const CaCompositor) bool {
        if (c.scroll.visible or c.scroll_patch.visible or c.dock_shadow.visible or c.dock_lens.visible or
            c.dock_chrome.visible or c.header.visible or c.overlay.visible or c.panel.visible() or
            c.overlay_rows.visible or c.tooltip.visible) return true;
        for (&c.chrome) |*ch| if (ch.visible) return true;
        return false;
    }

    pub fn hideScrollLayers(c: *CaCompositor) void {
        c.scroll.hideInTransaction();
        c.scroll_patch.hide();
        for (&c.chrome) |*ch| ch.hide();
        c.dock_shadow.hide();
        c.dock_lens.hide();
        c.dock_chrome.hide();
        c.header.hide();
        c.panel.hide();
        c.overlay_rows.hide();
        c.tooltip.hide();
    }

    pub fn hideAllInTransaction(c: *CaCompositor) void {
        c.hideScrollLayers();
        c.overlay.hide();
        c.mode = .none;
    }

    pub fn hideAll(c: *CaCompositor) bool {
        if (!c.isActive() and !c.anyVisible()) return false;
        surface.Transaction.begin();
        c.hideAllInTransaction();
        surface.Transaction.commit();
        return true;
    }

    pub fn resetBase(c: *CaCompositor) void {
        c.base_state = .none;
        c.base_key = 0;
        c.overlay_geom_key = 0;
        c.overlay_sample_key = 0;
    }

    pub fn hasTransientMemory(c: *const CaCompositor) bool {
        if (c.scroll_patch.hasSurface() or c.dock_shadow.hasSurface() or c.dock_lens.hasSurface() or
            c.dock_chrome.hasSurface() or c.header.hasSurface() or c.overlay.hasSurface() or
            c.overlay_rows.hasSurface() or c.tooltip.hasSurface()) return true;
        for (&c.chrome) |*ch| if (ch.hasSurface()) return true;
        for (c.panel.parts[0..c.panel.count]) |*part| if (part.hasSurface()) return true;
        return false;
    }

    pub fn trimIdle(c: *CaCompositor, force: bool, pool: ?*surface.SurfacePool) void {
        const pool_ar = surface.Pool.init();
        defer pool_ar.deinit();
        surface.Transaction.begin();
        defer surface.Transaction.commit();
        const drop_all = force and !c.isActive();
        c.scroll_patch.trim(drop_all, force, pool);
        for (&c.chrome) |*ch| ch.trim(drop_all, force, pool);
        c.dock_shadow.trim(drop_all, force, pool);
        c.dock_lens.trim(drop_all, force, pool);
        c.dock_chrome.trim(drop_all, force, pool);
        c.header.trim(drop_all, force, pool);
        c.overlay.trim(drop_all, force, pool);
        for (c.panel.parts[0..c.panel.count]) |*part| part.trim(drop_all, force, pool);
        if (drop_all or !c.panel.visible()) c.panel.resize(0, pool);
        c.overlay_rows.trim(drop_all, force, pool);
        c.tooltip.trim(drop_all, force, pool);
    }

    pub fn deinit(c: *CaCompositor, pool: ?*surface.SurfacePool) void {
        const pool_ar = surface.Pool.init();
        defer pool_ar.deinit();
        surface.Transaction.begin();
        c.scroll_patch.deinit(pool);
        for (&c.chrome) |*ch| ch.deinit(pool);
        c.dock_shadow.deinit(pool);
        c.dock_lens.deinit(pool);
        c.dock_chrome.deinit(pool);
        c.header.deinit(pool);
        c.overlay.deinit(pool);
        c.panel.deinit(pool);
        c.overlay_rows.deinit(pool);
        c.tooltip.deinit(pool);
        surface.Transaction.commit();
        c.scroll.deinit(pool);
        c.* = .{};
    }
};

test "sparse TileGrid collapses solid regions to 0 bytes and handles partial updates" {
    const t = std.testing;
    const ar = surface.Pool.init();
    defer ar.deinit();
    var sp = surface.SurfacePool{};
    defer sp.deinit();
    var grid = TileGrid{};
    defer grid.deinit(&sp);
    try grid.resize(512, 512, &sp);

    var insts = std.mem.zeroes([2]Instance);
    // Solid fill across entire 512x512
    insts[0].rect = .{ 0, 0, 512, 512 };
    insts[0].color = .{ 0.1, 0.2, 0.3, 1.0 };
    insts[0].params = .{ 0, 0, 0, 1 };
    insts[0].transform1[3] = 3;
    // Small rounded rect ONLY in tile (0, 0)
    insts[1].rect = .{ 20, 20, 80, 80 };
    insts[1].radii = .{ 8, 8, 8, 8 };
    insts[1].color = .{ 1, 0, 0, 1 };
    insts[1].params = .{ 0, 0, 0, 1 };
    insts[1].transform1[3] = 3;

    var batch = std.mem.zeroes(Batch);
    batch.start = 0;
    batch.count = 2;
    batch.scissor = Box.full(512, 512);
    batch.bounds = Box.full(512, 512);
    var list = std.mem.zeroes(List);
    list.width = 512;
    list.height = 512;
    list.clear_rgba = .{ 0, 0, 0, 1 };
    list.instances = @ptrCast(&insts);
    list.instance_count = 2;
    list.batches = @ptrCast(&batch);
    list.batch_count = 1;

    const empty_res = raster.Resolver{
        .ctx = undefined,
        .texture = struct {
            fn f(_: *const anyopaque, _: u64) raster.TextureView {
                return .{};
            }
        }.f,
        .backdrop = struct {
            fn f(_: *const anyopaque, _: usize) raster.TextureView {
                return .{};
            }
        }.f,
    };

    try grid.render(&list, &.{Box.full(512, 512)}, .clear_rgba, null, empty_res, &sp, null, 1.0, 512, true, true);
    // Only tile (0,0) should have an IOSurface; tiles (1,0), (0,1), (1,1) should be 0-byte solid!
    try t.expectEqual(TileKind.surface, grid.tiles[0].kind);
    try t.expectEqual(TileKind.solid, grid.tiles[1].kind);
    try t.expectEqual(TileKind.solid, grid.tiles[2].kind);
    try t.expectEqual(TileKind.solid, grid.tiles[3].kind);
    try t.expectEqual(@as(usize, 256 * 256 * 4), grid.surfaceBytes());

    var guard = TileGrid.LockGuard.acquire(&grid);
    defer guard.release();
    try t.expectEqual(Pixel{ 0, 0, 255, 255 }, guard.readPixel(50, 50));
    const bg = guard.readPixel(400, 400);
    try t.expectEqual(@as(u8, 255), bg[3]);
    try t.expect(bg[2] >= 25 and bg[2] <= 26); // R ~ 0.1 * 255
}

test "ScrollBandLayer multi-strip partial patch updates every strip without stale rows and bumps tile gen" {
    const t = std.testing;
    const ar = surface.Pool.init();
    defer ar.deinit();
    var sp = surface.SurfacePool{};
    defer sp.deinit();
    var scroll = ScrollBandLayer{};
    defer scroll.deinit(&sp);

    const w: u32 = 300;
    const h: u32 = 600;
    _ = try scroll.fit(w, h, &sp);

    const empty_res = raster.Resolver{
        .ctx = undefined,
        .texture = struct {
            fn f(_: *const anyopaque, _: u64) raster.TextureView {
                return .{};
            }
        }.f,
        .backdrop = struct {
            fn f(_: *const anyopaque, _: usize) raster.TextureView {
                return .{};
            }
        }.f,
    };

    // Seed ring with a RED rounded rect in every tile row so tiles become `.surface`.
    var seed_insts = std.mem.zeroes([3]Instance);
    for (&seed_insts, 0..) |*ins, i| {
        ins.rect = .{ 16, @floatFromInt(i * 200 + 20), 260, 140 };
        ins.radii = .{ 8, 8, 8, 8 };
        ins.color = .{ 1, 0, 0, 1 };
        ins.params = .{ 0, 0, 0, 1 };
        ins.transform1[3] = 3;
    }
    var seed_batch = std.mem.zeroes(Batch);
    seed_batch.count = 3;
    seed_batch.scissor = Box.full(w, h);
    seed_batch.bounds = Box.full(w, h);
    var seed_list = std.mem.zeroes(List);
    seed_list.width = w;
    seed_list.height = h;
    seed_list.clear_rgba = .{ 0.8, 0.2, 0.1, 1 };
    seed_list.instances = @ptrCast(&seed_insts);
    seed_list.instance_count = 3;
    seed_list.batches = @ptrCast(&seed_batch);
    seed_list.batch_count = 1;

    try scroll.paint(&seed_list, &.{Box.full(w, h)}, true, false, empty_res, &sp);
    const gen_before = scroll.grid.tiles[0].gen;
    try t.expect(gen_before > 0);

    // Patch 3 disjoint strips across all 3 tile rows with BLUE (leaving untouched rows RED/bg).
    var patch_inst = std.mem.zeroes(Instance);
    patch_inst.rect = .{ 0, 0, @floatFromInt(w), @floatFromInt(h) };
    patch_inst.color = .{ 0, 0, 1, 1 };
    patch_inst.params = .{ 0, 0, 0, 1 };
    patch_inst.transform1[3] = 3;
    var patch_batch = std.mem.zeroes(Batch);
    patch_batch.count = 1;
    patch_batch.scissor = Box.full(w, h);
    patch_batch.bounds = Box.full(w, h);
    var patch_list = std.mem.zeroes(List);
    patch_list.width = w;
    patch_list.height = h;
    patch_list.clear_rgba = .{ 0, 0, 1, 1 };
    patch_list.instances = @ptrCast(&patch_inst);
    patch_list.instance_count = 1;
    patch_list.batches = @ptrCast(&patch_batch);
    patch_list.batch_count = 1;

    const strips = [_]Box{
        .{ .left = 0, .right = w, .top = 40, .bottom = 90 },
        .{ .left = 0, .right = w, .top = 240, .bottom = 310 },
        .{ .left = 0, .right = w, .top = 480, .bottom = 530 },
    };
    try scroll.paint(&patch_list, &strips, false, false, empty_res, &sp);
    try t.expect(scroll.grid.tiles[0].gen > gen_before);

    var guard = TileGrid.LockGuard.acquire(&scroll.grid);
    defer guard.release();
    const blue = Pixel{ 255, 0, 0, 255 };
    const red = Pixel{ 0, 0, 255, 255 };
    // Inside all 3 patched strips: must be BLUE.
    try t.expectEqual(blue, guard.readPixel(100, 60));
    try t.expectEqual(blue, guard.readPixel(100, 250));
    try t.expectEqual(blue, guard.readPixel(100, 290));
    try t.expectEqual(blue, guard.readPixel(100, 500));
    // Outside the patched strips (inside the seeded red rects): must remain RED.
    try t.expectEqual(red, guard.readPixel(100, 30));
    try t.expectEqual(red, guard.readPixel(100, 120));
    try t.expectEqual(red, guard.readPixel(100, 225));
    try t.expectEqual(red, guard.readPixel(100, 330));
    try t.expectEqual(red, guard.readPixel(100, 450));
    try t.expectEqual(red, guard.readPixel(100, 545));
}
