//! The macOS window backend uses retained Core Animation layer trees for
//! its base and foreground. Headless draws and pixel readback use tiled
//! IOSurfaces. Both paths consume the same draw lists and texture uploads.
const std = @import("std");
const zui = @import("zui");
const draw = @import("draw_types.zig");
const common = @import("renderer_common.zig");
const surface = @import("ca_surface.zig");
const raster = @import("ca_raster.zig");
const tiles = @import("ca_tiles.zig");
const native = @import("ca_native_scene.zig");

const Obj = surface.Obj;
const send = surface.send;
const alloc = std.heap.c_allocator;
const page_alloc = std.heap.page_allocator;

pub const FrameTimer = @import("frame_timer.zig");
pub const tracks_drawables = true;
pub const supports_ca_layers = true;
pub const UploadRect = draw.UploadRect;
pub const Instance = draw.Instance;
pub const Scissor = draw.Scissor;
pub const FilterPass = draw.FilterPass;
pub const Backdrop = draw.Backdrop;
pub const DrawBatch = draw.DrawBatch;
pub const DrawList = draw.DrawList;
pub const FrameStats = draw.FrameStats;
pub const SampleRegion = draw.SampleRegion;
pub const backdropSig = draw.backdropSig;
pub const slice = draw.slice;
pub const retained_sample = draw.retained_sample;
pub const uniform_sample = draw.uniform_sample;
pub const partial_sample = draw.partial_sample;
pub const fast_ui_batch = draw.fast_ui_batch;
pub const fast_grad_batch = draw.fast_grad_batch;
pub const fast_shadow_batch = draw.fast_shadow_batch;
pub const liquid_button_batch = draw.liquid_button_batch;

pub fn translatedClass(base: u32) u32 {
    return switch (base) {
        2, 4 => 1 | 4,
        8, 16 => 1 | base,
        else => 1,
    };
}

const Box = Scissor;
const List = DrawList;
const Batch = DrawBatch;
const Pixel = surface.Pixel;
const Color = raster.Color;

const large_alloc_threshold = 64 << 10;

fn largeAlloc(comptime T: type, count: usize) ![]T {
    const bytes = count * @sizeOf(T);
    const a = if (bytes >= large_alloc_threshold) page_alloc else alloc;
    return try a.alloc(T, count);
}

fn largeFree(comptime T: type, buf: []T) void {
    if (buf.len == 0) return;
    const bytes = buf.len * @sizeOf(T);
    const a = if (bytes >= large_alloc_threshold) page_alloc else alloc;
    a.free(buf);
}

// ── Compact LZ4 Strip Archive ────────────────────────

const lz4_raw = 0x101;
const archive_rows: u32 = 16;
extern "compression" fn compression_encode_scratch_buffer_size(algorithm: c_int) usize;
extern "compression" fn compression_encode_buffer(dst: [*]u8, capacity: usize, src: [*]const u8, size: usize, scratch: ?*anyopaque, algorithm: c_int) usize;
extern "compression" fn compression_decode_buffer(dst: [*]u8, capacity: usize, src: [*]const u8, size: usize, scratch: ?*anyopaque, algorithm: c_int) usize;

const PreviewArchive = struct {
    w: u32,
    h: u32,
    offsets: [1024 / archive_rows + 1]u32 = undefined,
    bytes: []u8 = &.{},

    fn encode(w: u32, h: u32, src: []const u8) !PreviewArchive {
        if (w == 0 or h == 0 or @max(w, h) > 1024 or src.len != @as(usize, w) * h * 4 or src.len < 192 * 1024) return error.InvalidExtent;
        const capacity = src.len / 2 -| @sizeOf(PreviewArchive);
        if (capacity == 0) return error.NoSavings;
        const work = try page_alloc.alloc(u8, compression_encode_scratch_buffer_size(lz4_raw));
        defer page_alloc.free(work);
        const buf = try page_alloc.alloc(u8, capacity);
        errdefer page_alloc.free(buf);
        if (h >= 4 * archive_rows) {
            const raw = @as(usize, w) * 4 * archive_rows;
            const bound = @min(capacity, raw * 7 / 8);
            for (1..4) |i| {
                const y = h * i / 4;
                if (compression_encode_buffer(buf.ptr, bound, src.ptr + y * 4 * w, raw, work.ptr, lz4_raw) != 0) break;
            } else return error.NoSavings;
        }
        var arc = PreviewArchive{ .w = w, .h = h };
        var count: usize = 0;
        arc.offsets[0] = 0;
        const strips = std.math.divCeil(usize, h, archive_rows) catch unreachable;
        for (0..strips) |idx| {
            const y = idx * archive_rows;
            const n = @min(archive_rows, h - y) * @as(usize, w) * 4;
            const len = compression_encode_buffer(buf[count..].ptr, buf.len - count, src.ptr + y * @as(usize, w) * 4, n, work.ptr, lz4_raw);
            if (len == 0) return error.NoSavings;
            count += len;
            arc.offsets[idx + 1] = @intCast(count);
        }
        arc.bytes = if (page_alloc.resize(buf, count)) buf[0..count] else buf;
        return arc;
    }

    fn decodeAll(arc: *const PreviewArchive, dst: []u8) bool {
        if (dst.len < @as(usize, arc.w) * arc.h * 4) return false;
        const strips = std.math.divCeil(usize, arc.h, archive_rows) catch unreachable;
        for (0..strips) |idx| {
            const y = idx * archive_rows;
            const n = @min(archive_rows, arc.h - y) * @as(usize, arc.w) * 4;
            const block = arc.bytes[arc.offsets[idx]..arc.offsets[idx + 1]];
            if (compression_decode_buffer(dst.ptr + y * @as(usize, arc.w) * 4, n, block.ptr, block.len, null, lz4_raw) != n) return false;
        }
        return true;
    }

    fn deinit(arc: *PreviewArchive) void {
        if (arc.bytes.len > 0) page_alloc.free(arc.bytes);
        arc.bytes = &.{};
    }
};

const InlinePreview = union(enum) {
    strips: PreviewArchive,
    raw: struct { allocator: std.mem.Allocator, bytes: []u8, rgb: bool = false },

    fn deinit(p: *InlinePreview) void {
        switch (p.*) {
            .strips => |*arc| arc.deinit(),
            .raw => |r| r.allocator.free(r.bytes),
        }
    }

    fn packOpaque(p: *InlinePreview) void {
        const raw = &p.raw;
        const n = raw.bytes.len / 4;
        for (0..n) |i| if (raw.bytes[4 * i + 3] != 255) return;
        for (0..n) |i| {
            const px = raw.bytes[4 * i ..][0..3].*;
            raw.bytes[3 * i ..][0..3].* = px;
        }
        if (raw.allocator.resize(raw.bytes, n * 3)) raw.bytes = raw.bytes[0 .. n * 3];
        raw.rgb = true;
    }
};

// ── CPU / Page-Backed Resource Store (zero duplicate GPU copies) ──────────────

const TextureKind = enum { upload, canvas, scroll, blur, theme };

/// The UI writes new glyphs only into unoccupied slots. Raster workers finish
/// synchronously before the next UI update. Only the UI thread owns references.
/// A resize keeps the old storage alive until the replacement is published.
const AtlasStorage = struct {
    pixels: []align(std.heap.page_size_min) u8,
    refs: usize = 1,
    // Only append-only growth inherits the first published handle.
    identity: ?u64,

    pub fn create(len: usize, identity: ?u64) !*AtlasStorage {
        if (len == 0) return error.InvalidExtent;
        const storage = try alloc.create(AtlasStorage);
        errdefer alloc.destroy(storage);
        // Anonymous pages are zero-filled on demand. Do not dirty unused
        // rows just to initialize padding when the shared atlas grows.
        const pixels = std.posix.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0) catch return error.OutOfMemory;
        storage.* = .{ .pixels = pixels, .identity = identity };
        return storage;
    }

    pub fn release(self: *AtlasStorage) void {
        self.refs -= 1;
        if (self.refs == 0) {
            std.posix.munmap(self.pixels);
            alloc.destroy(self);
        }
    }
};

pub const ResourceImage = struct {
    width: u32 = 0,
    height: u32 = 0,
};

pub const ResourceEntry = struct {
    glyph_atlas: ?*AtlasStorage = null,
    theme_tree: ?*native.CaLayerTree = null,
    data: []u8 = &.{},
    stride: usize = 0,
    preview: ?*InlinePreview = null,
    image: ResourceImage = .{},
    format: raster.TextureFormat = .bgra8,
    kind: TextureKind = .upload,
    id: u64 = 0,
    revision: u64 = 0,
    materialized_rev: u64 = 0,
    last_frame: u64 = 0,
    clip_key: ?u64 = null,
    is_external_scroll: bool = false,

    fn bpp(fmt: raster.TextureFormat) usize {
        return switch (fmt) {
            .r8 => 1,
            .rg8 => 2,
            .rgba8, .bgra8 => 4,
        };
    }

    fn freeData(e: *ResourceEntry) void {
        if (e.glyph_atlas) |atlas| atlas.release() else largeFree(u8, e.data);
        e.glyph_atlas = null;
        e.data = &.{};
        e.stride = 0;
        e.materialized_rev = 0;
    }

    fn freePreview(e: *ResourceEntry) void {
        if (e.preview) |p| {
            p.deinit();
            alloc.destroy(p);
            e.preview = null;
        }
    }

    fn deinit(e: *ResourceEntry) void {
        if (e.theme_tree) |tree| {
            surface.Transaction.begin();
            tree.deinit();
            surface.Transaction.commit();
            alloc.destroy(tree);
            e.theme_tree = null;
        }
        e.freePreview();
        e.freeData();
    }

    fn fit(e: *ResourceEntry, w: u32, h: u32, fmt: raster.TextureFormat, zero_init: bool) !void {
        const stride = @as(usize, w) * bpp(fmt);
        const total = stride * h;
        if (e.data.len == total and e.image.width == w and e.image.height == h and e.format == fmt) {
            if (zero_init) @memset(e.data, 0);
            return;
        }
        const buf = try largeAlloc(u8, total);
        if (zero_init) @memset(buf, 0);
        e.freeData();
        e.data = buf;
        e.stride = stride;
        e.image = .{ .width = w, .height = h };
        e.format = fmt;
    }

    /// Decode an inline preview into `e.data` on demand when actually rasterized.
    fn materializePreview(e: *ResourceEntry) !void {
        const p = e.preview orelse return;
        if (e.data.len > 0) return;
        const w = e.image.width;
        const h = e.image.height;
        const total = @as(usize, w) * h * 4;
        switch (p.*) {
            .strips => |*arc| {
                const buf = try largeAlloc(u8, total);
                errdefer largeFree(u8, buf);
                if (!arc.decodeAll(buf)) return error.InvalidTexture;
                e.data = buf;
                e.stride = @as(usize, w) * 4;
                e.format = .rgba8;
            },
            .raw => |raw| {
                if (!raw.rgb) {
                    // Borrow raw RGBA bytes directly with zero copy!
                    return;
                }
                const buf = try largeAlloc(u8, total);
                const n = @as(usize, w) * h;
                for (0..n) |i| {
                    buf[4 * i ..][0..3].* = raw.bytes[3 * i ..][0..3].*;
                    buf[4 * i + 3] = 255;
                }
                e.data = buf;
                e.stride = @as(usize, w) * 4;
                e.format = .rgba8;
            },
        }
    }

    fn view(e: *const ResourceEntry) raster.TextureView {
        if (e.data.len > 0) {
            return .{
                .data = e.data,
                .w = e.image.width,
                .h = e.image.height,
                .stride = e.stride,
                .format = e.format,
            };
        }
        if (e.preview) |p| {
            if (p.* == .raw and !p.raw.rgb) {
                return .{
                    .data = p.raw.bytes,
                    .w = e.image.width,
                    .h = e.image.height,
                    .stride = @as(usize, e.image.width) * 4,
                    .format = .rgba8,
                };
            }
        }
        return .{};
    }
};

pub const Resources = struct {
    textures: std.AutoHashMapUnmanaged(u64, ResourceEntry) = .empty,
    canvases: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    scroll: u64 = 0,
    frame: u64 = 0,
    next: u64 = 1,

    pub fn deinit(r: *Resources) void {
        var iter = r.textures.valueIterator();
        while (iter.next()) |e| e.deinit();
        r.textures.deinit(alloc);
        r.canvases.deinit(alloc);
        r.scroll = 0;
    }

    pub fn drop(r: *Resources, id: u64) !void {
        var kv = r.textures.fetchRemove(id) orelse return error.InvalidTexture;
        if (kv.value.kind == .canvas) _ = r.canvases.remove(kv.value.id);
        if (r.scroll == id) r.scroll = 0;
        kv.value.deinit();
    }

    fn insert(r: *Resources, entry: ResourceEntry) !u64 {
        const id = r.next;
        try r.textures.put(alloc, id, entry);
        r.next += 1;
        return id;
    }

    pub fn takePreview(r: *Resources, w: u32, h: u32, a: std.mem.Allocator, pixels: *[]u8) ?u64 {
        if (w == 0 or h == 0 or @max(w, h) > 1024 or pixels.len != @as(usize, w) * h * 4 or pixels.len < 192 * 1024) return null;
        const data = alloc.create(InlinePreview) catch return null;
        if (PreviewArchive.encode(w, h, pixels.*)) |arc| {
            data.* = .{ .strips = arc };
        } else |_| {
            data.* = .{ .raw = .{ .allocator = a, .bytes = pixels.* } };
        }
        const id = r.insert(.{
            .kind = .upload,
            .image = .{ .width = w, .height = h },
            .format = .rgba8,
            .preview = data,
            .revision = 1,
        }) catch {
            if (data.* == .strips) data.deinit();
            alloc.destroy(data);
            return null;
        };
        if (data.* == .strips) a.free(pixels.*) else data.packOpaque();
        pixels.* = &.{};
        return id;
    }

    pub fn upload(r: *Resources, old: u64, w: u32, h: u32, fmt_raw: u32, box: UploadRect, bytes: []const u8, stride: usize) !u64 {
        return r.writeTexture(old, w, h, fmt_raw, box, bytes, stride, .update);
    }

    fn writeTexture(r: *Resources, old: u64, w: u32, h: u32, fmt_raw: u32, box: UploadRect, bytes: []const u8, stride: usize, comptime kind: enum { update, append_glyphs }) !u64 {
        if (fmt_raw > 3 or box.w == 0 or box.h == 0 or box.x > w or box.w > w - box.x or box.y > h or box.h > h - box.y) return error.InvalidUpload;
        const fmt: raster.TextureFormat = @fromBackingInt(@intCast(fmt_raw));
        const bpp = ResourceEntry.bpp(fmt);
        const row_bytes = @as(usize, box.w) * bpp;
        if (stride < row_bytes or bytes.len < row_bytes or box.h - 1 > (bytes.len - row_bytes) / stride) return error.ShortUpload;

        const handle = if (old != 0) old else blk: {
            const fresh = try r.insert(.{ .kind = .upload, .format = fmt });
            errdefer r.drop(fresh) catch {};
            const e = r.textures.getPtr(fresh).?;
            const partial = box.w != w or box.h != h;
            try e.fit(w, h, fmt, partial);
            break :blk fresh;
        };
        const e = r.textures.getPtr(handle) orelse return error.InvalidTexture;
        if (e.glyph_atlas != null or e.kind != .upload or e.format != fmt or e.image.width != w or e.image.height != h) return error.InvalidUpload;
        if (e.preview != null) {
            try e.materializePreview();
            e.freePreview();
        }
        for (0..box.h) |y| {
            const dst_off = (@as(usize, box.y) + y) * e.stride + @as(usize, box.x) * bpp;
            @memcpy(e.data[dst_off..][0..row_bytes], bytes[y * stride ..][0..row_bytes]);
        }
        // A run reads immutable glyph slots. New slots have distinct UVs,
        // and a resize gets a new handle. Generic writes can change old pixels.
        if (kind == .update or old == 0) e.revision +%= 1;
        e.last_frame = r.frame;
        return handle;
    }

    pub fn target(r: *Resources, kind: TextureKind, id: u64, w: u32, h: u32, fmt: raster.TextureFormat) !u64 {
        const old = switch (kind) {
            .scroll => r.scroll,
            .canvas => r.canvases.get(id) orelse 0,
            .blur => blk: {
                var it = r.textures.iterator();
                while (it.next()) |kv| if (kv.value_ptr.kind == .blur and kv.value_ptr.last_frame != r.frame) break :blk kv.key_ptr.*;
                break :blk @as(u64, 0);
            },
            .upload, .theme => unreachable,
        };
        const handle = if (old != 0) old else blk: {
            if (kind == .canvas) try r.canvases.ensureUnusedCapacity(alloc, 1);
            const fresh = try r.insert(.{ .kind = kind, .id = id, .format = fmt });
            if (kind == .canvas) r.canvases.putAssumeCapacity(id, fresh);
            if (kind == .scroll) r.scroll = fresh;
            break :blk fresh;
        };
        const e = r.textures.getPtr(handle).?;
        if (kind != .scroll) {
            try e.fit(w, h, fmt, false);
        } else {
            e.image = .{ .width = w, .height = h };
            e.format = fmt;
            e.is_external_scroll = true;
            e.freeData();
        }
        e.last_frame = r.frame;
        e.clip_key = null;
        e.revision +%= 1;
        return handle;
    }

    pub fn transient(r: *const Resources) bool {
        if (r.scroll != 0 or r.canvases.count() != 0) return true;
        var it = r.textures.valueIterator();
        while (it.next()) |e| {
            if (e.kind != .upload) return true;
            if (e.preview != null and e.data.len > 0) return true;
        }
        return false;
    }

    pub fn trim(r: *Resources, idle: u64, force: bool) void {
        const mask_age = common.maskAgeLimit(r, idle -| 1, 4);
        var stale: [64]u64 = undefined;
        while (true) {
            var count: usize = 0;
            var iter = r.textures.iterator();
            while (iter.next()) |item| {
                const t = item.value_ptr;
                const age = r.frame -| t.last_frame;
                if (t.kind == .upload) {
                    // Drop materialized cache of LZ4/RGB24 inline previews when idle!
                    if (t.preview != null and t.data.len > 0 and (force or age >= idle)) {
                        t.freeData();
                    }
                    continue;
                }
                if (t.is_external_scroll and t.data.len > 0 and (force or age >= 2)) {
                    t.freeData();
                }
                if (!force and age < idle and (t.clip_key == null or age <= mask_age)) continue;
                stale[count] = item.key_ptr.*;
                count += 1;
                if (count == stale.len) break;
            }
            for (stale[0..count]) |id| r.drop(id) catch unreachable;
            if (count < stale.len) break;
        }
    }
};

// ── Retained Backdrop Blur Sample Slot ───────────────────────────────────────

const Sample = struct {
    key: ?u64 = null,
    backdrop_sig: u64 = 0,
    is_uniform: bool = false,
    last_frame: u64 = 0,
    w: u32 = 0,
    h: u32 = 0,
    pixels: []Pixel = &.{},

    fn reset(s: *Sample) void {
        largeFree(Pixel, s.pixels);
        s.* = .{};
    }

    fn fit(s: *Sample, w: u32, h: u32) !bool {
        if (s.w == w and s.h == h and s.pixels.len == @as(usize, w) * h) return false;
        const buf = try largeAlloc(Pixel, @as(usize, w) * h);
        largeFree(Pixel, s.pixels);
        s.pixels = buf;
        s.w = w;
        s.h = h;
        return true;
    }

    fn image(s: *const Sample) surface.Image {
        return .{ .base = s.pixels.ptr, .stride = s.w, .w = s.w, .h = s.h };
    }

    fn view(s: *const Sample) raster.TextureView {
        if (s.pixels.len == 0 or s.w == 0 or s.h == 0) return .{};
        return .{
            .data = std.mem.sliceAsBytes(s.pixels),
            .w = s.w,
            .h = s.h,
            .stride = @as(usize, s.w) * 4,
            .format = .bgra8,
        };
    }
};

// ── Composite Pixel Reader for Backdrop Blur (reads live TileGrids, 0 copies) ─

const GridPixelSource = struct {
    base: *const tiles.TileGrid.LockGuard,
    fg: ?*const tiles.TileGrid.LockGuard = null,
    scroll: ?*const tiles.TileGrid.LockGuard = null,
    scroll_view: Box = std.mem.zeroes(Box),
    scroll_ring_y: u32 = 0,
    scroll_ring_h: u32 = 0,
    scroll_uniform: bool = false,
    scroll_shell: ?tiles.RoundedShell = null,
    underlay: ?*const Instance = null,
    extra_layers: []const LockedLayer = &.{},

    const LockedLayer = struct {
        box: Box,
        map: ?surface.Map = null,
        solid: ?Pixel = null,
        translation: [2]f32 = .{ 0, 0 },

        inline fn over(l: *const LockedLayer, x: i32, y: i32, bg: Pixel) Pixel {
            if (x < l.box.left or x >= l.box.right or y < l.box.top or y >= l.box.bottom) return bg;
            const px: Pixel = if (l.solid) |s| s else if (l.map) |m| m.image.row(@intCast(y - l.box.top))[@intCast(x - l.box.left)] else return bg;
            return blendOver(bg, px);
        }
    };

    inline fn blendOver(bg: Pixel, fg: Pixel) Pixel {
        if (fg[3] == 0) return bg;
        if (fg[3] == 255) return fg;
        const f: Color = @floatFromInt(fg);
        const b: Color = @floatFromInt(bg);
        const inv: Color = @splat(1.0 - @as(f32, @floatFromInt(fg[3])) / 255.0);
        return raster.pixel(f + b * inv);
    }

    inline fn solidInstanceOver(inst: *const Instance, x: i32, y: i32, bg: Pixel) Pixel {
        const q = inst.rect;
        const fx: f32 = @as(f32, @floatFromInt(x)) + 0.5;
        const fy: f32 = @as(f32, @floatFromInt(y)) + 0.5;
        if (fx < q[0] - 0.5 or fx > q[0] + q[2] + 0.5 or fy < q[1] - 0.5 or fy > q[1] + q[3] + 0.5) return bg;
        const r = @max(0, inst.radii[0]);
        const cov: f32 = if (r <= 0) blk: {
            const w = @min(q[0] + q[2], fx + 0.5) - @max(q[0], fx - 0.5);
            const h = @min(q[1] + q[3], fy + 0.5) - @max(q[1], fy - 0.5);
            break :blk raster.unit(w) * raster.unit(h);
        } else blk: {
            const u = @abs(fx - q[0] - q[2] * 0.5) - q[2] * 0.5 + r;
            const v = @abs(fy - q[1] - q[3] * 0.5) - q[3] * 0.5 + r;
            const d = if (u > 0 and v > 0) @sqrt(u * u + v * v) else @max(u, v);
            break :blk raster.unit(r + 0.5 - d);
        };
        const a = cov * inst.params[3] * inst.color[3];
        if (a <= 0) return bg;
        const ink = Color{ inst.color[2], inst.color[1], inst.color[0], 1.0 } * @as(Color, @splat(a * 255.0));
        const b: Color = @floatFromInt(bg);
        return raster.pixel(ink + b * @as(Color, @splat(1.0 - a)));
    }

    fn read(raw: *const anyopaque, x: i32, y: i32) Pixel {
        const self: *const GridPixelSource = @ptrCast(@alignCast(raw));
        const ux: u32 = @intCast(@max(0, x));
        const uy: u32 = @intCast(@max(0, y));
        var px = self.base.readPixel(ux, uy);
        if (self.fg) |fg| {
            const col = @min(ux, fg.grid.width -| 1) / tiles.tile_size;
            const row = @min(uy, fg.grid.height -| 1) / tiles.tile_size;
            const tile = fg.tileAt(col, row);
            if (tile.kind != .empty) {
                const fpx = fg.readPixel(ux, uy);
                px = if (tile.seeded_from_base) fpx else blendOver(px, fpx);
            }
        }
        if (self.scroll) |sc| {
            const v = self.scroll_view;
            if (x >= v.left and x < v.right and y >= v.top and y < v.bottom and self.scroll_ring_h > 0) {
                const sx: u32 = @intCast(x - v.left);
                const sy: u32 = (@as(u32, @intCast(y - v.top)) + self.scroll_ring_y) % self.scroll_ring_h;
                var spx = sc.readPixel(sx, sy);
                if (self.scroll_shell) |sh| {
                    const sa = sh.alpha(x, y);
                    if (sa < 1.0) {
                        const c: Color = @floatFromInt(spx);
                        spx = raster.pixel(c * @as(Color, @splat(sa)));
                    }
                }
                px = if (self.scroll_uniform) spx else blendOver(px, spx);
            }
        }
        if (self.underlay) |u| px = solidInstanceOver(u, x, y, px);
        for (self.extra_layers) |*l| px = l.over(x, y, px);
        return px;
    }
};

// ── Renderer ─────────────────────────────────────────────────────────────────

const Target = struct { width: u32, height: u32, recording: bool = false, stale: bool = false };
const Native = struct { target: Target };

pub const Renderer = struct {
    pub const dispatchParallel = surface.dispatchParallel;

    pub const theme_wave_seconds = native.theme_wave_seconds;
    pub const supports_ca_layers = true;
    pub const supports_header_underlay = true;
    pub const LayerPose = tiles.Pose;
    pub const ScrollAtlas = tiles.ScrollAtlas;
    pub const LayerTransaction = surface.Transaction;
    pub const max_chrome_layers = tiles.max_chrome_layers;
    pub const panel_band_height = tiles.panel_band_height;
    pub const max_panel_bands = tiles.max_panel_bands;

    pub const ScrollSurfaceInfo = struct {
        view: Scissor,
        ring_y: u32,
        ring_h: u32,
        uniform: bool,
        dirty_pixels: bool,
        opaque_base: bool = false,
        shell: ?tiles.RoundedShell = null,
    };

    pub const LayerSlice = struct {
        list: ?*const DrawList = null,
        box: Scissor = std.mem.zeroes(Scissor),
        pose: LayerPose = .{},
        content_key: u64 = 0,
        geom_key: u64 = 0,
        z_pos: f64 = 15.0,
    };

    pub const LensSpec = struct {
        band_keys: []const u64 = &.{},
        flat: bool = false,
        underlay: ?*const Instance = null,
        geom_key: u64 = 0,
        list: ?*const DrawList = null,
        box: Scissor = std.mem.zeroes(Scissor),
        content_key: u64 = 0,
        sample_slot: usize = 0,
        sample_key: u64 = 0,
        bk: Backdrop = std.mem.zeroes(Backdrop),
        sample_uniform: ?[4]f32 = null,
        sample_change: ?Scissor = null,
    };

    pub const ScrollLayerRef = struct { handle: u64, revision: u64 };

    layer: Obj = null,
    backend: Native,
    resources: Resources = .{},
    surface_pool: surface.SurfacePool = .{},
    base_grid: tiles.TileGrid = .{ .z_pos = 0.0, .is_overlay = false },
    fg_grid: tiles.TileGrid = .{ .z_pos = 1.0, .is_overlay = true },
    native_base: native.CaLayerTree = .{ .z_pos = 0.0, .is_overlay = false },
    native_fg: native.CaLayerTree = .{ .z_pos = 1.0, .is_overlay = true },
    text_cache: native.TextSurfaceCache = .{},
    image_cache: native.ImageSurfaceCache = .{},
    fg_active: bool = false,
    compositor: tiles.CaCompositor = .{},
    samples: std.ArrayList(Sample) = .empty,
    temporary: Sample = .{},
    blur_scratch: std.ArrayList(Pixel) = .empty,
    cb: Obj = null,
    measured: ?usize = null,
    stats: FrameStats = std.mem.zeroes(FrameStats),
    current: FrameStats = std.mem.zeroes(FrameStats),
    damage: std.ArrayList(Box) = .empty,
    copy_regions: std.ArrayList(Box) = .empty,
    fragments: std.ArrayList(Box) = .empty,
    valid_surface: bool = false,
    valid_backdrop: bool = false,
    has_backdrop: bool = false,
    base_has_suffix: bool = false,
    present_whole: bool = true,
    present_deferred: bool = false,
    direct_window: bool = false,
    submission_id: u64 = 0,
    queue_submissions: u64 = 0,
    pending_surface: [12]Box = undefined,
    pending_count: usize = 0,
    shared_scroll: bool = false,
    scroll_writer: ?struct {
        scratch: std.mem.Allocator,
        atlas: tiles.ScrollAtlas,
        preserve_commands: bool,
    } = null,

    const active_cb_sentinel: Obj = @ptrFromInt(1);

    pub const OpenError = error{ InvalidExtent, OutOfMemory };

    pub fn open(win_surface: ?zui.Surface, w: u32, h: u32, scale: f32) OpenError!*Renderer {
        return openWithCache(win_surface, w, h, scale, null);
    }

    pub fn openWithCache(win_surface: ?zui.Surface, w: u32, h: u32, _: f32, _: ?[]const u8) OpenError!*Renderer {
        if (w == 0 or h == 0 or @max(w, h) > 16384) return error.InvalidExtent;
        const ar = surface.Pool.init();
        defer ar.deinit();
        const layer = if (win_surface) |s| surface.objc_retain(s.window) else null;
        errdefer surface.objc_release(layer);

        const r = try alloc.create(Renderer);
        errdefer alloc.destroy(r);
        r.* = .{
            .layer = layer,
            .backend = .{ .target = .{ .width = w, .height = h } },
        };
        const name = if (layer != null) "Apple CoreAnimation (Native Layer Tree)" else "Apple CoreAnimation (Tiled IOSurface)";
        const n = @min(name.len, r.stats.adapter_name.len - 1);
        @memcpy(r.stats.adapter_name[0..n], name[0..n]);
        if (layer == null) {
            try r.base_grid.resize(w, h, &r.surface_pool);
            try r.fg_grid.resize(w, h, &r.surface_pool);
        }
        return r;
    }

    pub fn isNativeLayerTree(r: *const Renderer) bool {
        return r.layer != null;
    }

    pub fn needsPrefixReset(r: *const Renderer) bool {
        return r.base_has_suffix;
    }

    fn makeNativeLookup(r: *Renderer) native.ResourceLookup {
        return .{
            .ctx = r,
            .get = struct {
                fn f(raw: *const anyopaque, handle: u64) native.TextureInfo {
                    const self: *const Renderer = @ptrCast(@alignCast(raw));
                    const e = self.resources.textures.getPtr(handle) orelse return .{};
                    return .{
                        .view = e.view(),
                        .revision = e.revision,
                        .glyph_identity = if (e.glyph_atlas) |atlas| atlas.identity orelse handle else null,
                        .theme_layer = if (e.theme_tree) |tree| tree.container else null,
                    };
                }
            }.f,
            .mark_sample = struct {
                fn f(raw: *const anyopaque, slot_idx: usize, key: u64) void {
                    const self: *Renderer = @ptrCast(@alignCast(@constCast(raw)));
                    if (slot_idx < self.samples.items.len) {
                        self.samples.items[slot_idx].key = key;
                        self.samples.items[slot_idx].last_frame = self.resources.frame;
                    }
                }
            }.f,
        };
    }

    pub fn close(r: *Renderer) void {
        const ar = surface.Pool.init();
        defer ar.deinit();
        r.endScrollWrites();
        r.cb = null;
        if (r.layer != null) {
            surface.Transaction.begin();
            r.native_fg.deinit();
            r.native_base.deinit();
            surface.Transaction.commit();
        } else {
            r.native_fg.deinit();
            r.native_base.deinit();
        }
        r.text_cache.deinit(&r.surface_pool);
        r.image_cache.deinit(&r.surface_pool);
        r.compositor.deinit(&r.surface_pool);
        r.fg_grid.deinit(&r.surface_pool);
        r.base_grid.deinit(&r.surface_pool);
        r.surface_pool.deinit();
        r.temporary.reset();
        r.blur_scratch.deinit(alloc);
        for (r.samples.items) |*s| s.reset();
        r.samples.deinit(alloc);
        r.damage.deinit(alloc);
        r.copy_regions.deinit(alloc);
        r.fragments.deinit(alloc);
        r.resources.deinit();
        surface.objc_release(r.layer);
        alloc.destroy(r);
    }

    fn full(r: *const Renderer) Box {
        return Box.full(r.backend.target.width, r.backend.target.height);
    }

    fn invalidate(r: *Renderer) void {
        r.shared_scroll = false;
        r.endScrollWrites();
        _ = r.compositor.hideAll();
        r.compositor.resetBase();
        if (r.layer != null) {
            surface.Transaction.begin();
            r.native_fg.hideInTransaction();
            r.fg_grid.clearToEmptyInTransaction(&r.surface_pool);
            surface.Transaction.commit();
        } else {
            r.fg_grid.clearToEmptyInTransaction(&r.surface_pool);
        }
        r.fg_active = false;
        for (r.samples.items) |*s| s.key = null;
        r.valid_surface = false;
        r.valid_backdrop = false;
        r.has_backdrop = false;
        r.base_has_suffix = false;
        r.pending_count = 0;
        r.present_whole = true;
        r.present_deferred = false;
    }

    pub fn markSurfaceInvalidated(r: *Renderer) void {
        if (r.cb != null) r.abandon();
        r.invalidate();
        r.backend.target.stale = true;
    }

    pub fn resize(r: *Renderer, w: u32, h: u32, _: f32) !void {
        if (w == 0 or h == 0 or @max(w, h) > 16384) return error.InvalidExtent;
        if (r.cb != null) r.abandon();
        if (w != r.backend.target.width or h != r.backend.target.height) {
            r.invalidate();
            r.backend.target.width = w;
            r.backend.target.height = h;
            if (r.layer == null) {
                try r.base_grid.resize(w, h, &r.surface_pool);
                try r.fg_grid.resize(w, h, &r.surface_pool);
            }
        }
    }

    pub fn reserveSamples(r: *Renderer, count: usize) !void {
        const n = r.samples.items.len;
        if (count <= n) return;
        try r.samples.resize(alloc, count);
        @memset(r.samples.items[n..], .{});
    }

    pub fn touchSample(r: *Renderer, index: usize) void {
        if (index < r.samples.items.len) r.samples.items[index].last_frame = r.resources.frame;
    }

    pub fn hasScrollLayer(r: *const Renderer) bool {
        return r.resources.scroll != 0 and r.compositor.scroll.hasRing();
    }

    pub fn hasBackdropImage(r: *const Renderer) bool {
        if (r.isNativeLayerTree()) return r.has_backdrop;
        return r.has_backdrop and r.base_grid.tiles.len > 0;
    }

    pub fn hasTransientMemory(r: *const Renderer) bool {
        if (r.resources.transient() or r.temporary.pixels.len > 0 or r.blur_scratch.capacity > 0 or r.compositor.hasTransientMemory() or r.surface_pool.count > 0) return true;
        for (r.samples.items) |s| if (s.pixels.len > 0 and r.resources.frame -| s.last_frame > 30) return true;
        return false;
    }

    pub fn releaseIdleBackdrop(r: *Renderer) void {
        if (r.cb != null) return;
        // `base_grid` IS the displayed window root; only mark backdrop flag false if not active.
        if (!r.compositor.isActive() and !r.fg_active) {
            r.valid_backdrop = false;
            r.has_backdrop = false;
            r.base_has_suffix = false;
        }
    }

    /// Retired surfaces stay purgeable between frames. trimIdle and
    /// reclaimBackground release the pool once the display settles.
    pub fn recycleFrameSurfaces(r: *Renderer) void {
        r.surface_pool.trim(false);
    }

    pub fn trimIdle(r: *Renderer, idle: u64, force: bool) void {
        if (r.cb != null) return;
        const ar = surface.Pool.init();
        defer ar.deinit();
        // A stationary scroll view can still have a live spinner or caret.
        // The periodic sweep forces scratch reclamation even then. Expire
        // backdrop samples by their last use, or drop all on backgrounding.
        for (r.samples.items) |*s| if (r.resources.frame -| s.last_frame > idle) s.reset();
        if (force or r.resources.frame -| r.temporary.last_frame > idle) r.temporary.reset();
        if (force) r.blur_scratch.clearAndFree(alloc);
        r.resources.trim(idle, force);
        r.compositor.trimIdle(force, &r.surface_pool);
        if (!r.compositor.scroll.visible and r.resources.scroll == 0 and r.compositor.scroll.hasRing()) {
            surface.Transaction.begin();
            r.compositor.scroll.releaseSurfaceInTransaction(&r.surface_pool);
            surface.Transaction.commit();
        }
        if (r.layer != null) {
            surface.Transaction.begin();
            if (!r.fg_active) {
                r.native_fg.hideInTransaction();
                r.fg_grid.clearToEmptyInTransaction(&r.surface_pool);
            }
            r.native_base.trimIdleInTransaction(force);
            r.native_fg.trimIdleInTransaction(force);
            r.fg_grid.trimEmptyLayersInTransaction();
            r.base_grid.trimEmptyLayersInTransaction();
            surface.Transaction.commit();
        }
        const text_age: u64 = if (force) @max(@as(u64, 4), idle) else @max(@as(u64, 180), idle);
        const img_age: u64 = if (force) @max(@as(u64, 16), idle) else @max(@as(u64, 180), idle);
        r.text_cache.trim(r.resources.frame, text_age, force, false, &r.surface_pool);
        r.image_cache.trim(r.resources.frame, img_age, force, false, &r.surface_pool);
        r.surface_pool.trim(force);
    }

    pub fn reclaimBackground(r: *Renderer) void {
        r.markSurfaceInvalidated();
        for (r.samples.items) |*s| s.reset();
        r.temporary.reset();
        r.blur_scratch.clearAndFree(alloc);
        if (r.layer != null) {
            surface.Transaction.begin();
            r.native_base.hideInTransaction();
            r.native_fg.hideInTransaction();
            r.native_base.trimIdleInTransaction(true);
            r.native_fg.trimIdleInTransaction(true);
            r.base_grid.clearToEmptyInTransaction(&r.surface_pool);
            r.fg_grid.clearToEmptyInTransaction(&r.surface_pool);
            r.base_grid.trimEmptyLayersInTransaction();
            r.fg_grid.trimEmptyLayersInTransaction();
            surface.Transaction.commit();
        } else {
            r.base_grid.clearToEmptyInTransaction(&r.surface_pool);
            r.fg_grid.clearToEmptyInTransaction(&r.surface_pool);
        }
        r.text_cache.trim(r.resources.frame, 0, true, true, &r.surface_pool);
        r.image_cache.trim(r.resources.frame, 0, true, true, &r.surface_pool);
        r.trimIdle(0, true);
        r.surface_pool.trim(true);
    }

    pub fn gpuTime(r: *Renderer, _: bool) u64 {
        r.measured = null;
        return r.stats.gpu_ns;
    }

    pub fn begin(r: *Renderer) !void {
        if (r.cb != null) return error.FrameActive;
        r.surface_pool.trim(false);
        r.cb = active_cb_sentinel;
        r.backend.target.recording = true;
        r.resources.frame += 1;
        r.copy_regions.clearRetainingCapacity();
        r.current = std.mem.zeroes(FrameStats);
        r.current.adapter_name = r.stats.adapter_name;
    }

    pub fn abandon(r: *Renderer) void {
        r.endScrollWrites();
        r.cb = null;
        r.backend.target.recording = false;
    }

    // ── Textures, Previews, Canvases, Image Blur ─────────────────────────────

    pub fn tryUploadShared(r: *Renderer, old: u64, w: u32, h: u32, fmt: u32, box: UploadRect, bytes: []const u8, stride: usize) !?u64 {
        // CPU-backed textures can always be uploaded directly with zero command buffer!
        return try r.resources.upload(old, w, h, fmt, box, bytes, stride);
    }

    pub const GlyphStorage = AtlasStorage;

    /// Publish an append-only atlas directly as a CPU texture. New UVs don't
    /// invalidate existing runs, but replacing the atlas gets a fresh handle.
    pub fn bindGlyphAtlas(r: *Renderer, atlas: *GlyphStorage, w: u32, h: u32, bpp: u32) !u64 {
        const format: raster.TextureFormat = switch (bpp) {
            1 => .r8,
            4 => .rgba8,
            else => return error.InvalidUpload,
        };
        const stride = @as(usize, w) * bpp;
        if (w == 0 or h == 0 or atlas.pixels.len / h != stride or atlas.pixels.len % h != 0) return error.InvalidUpload;
        const handle = try r.resources.insert(.{
            .kind = .upload,
            .format = format,
            .image = .{ .width = w, .height = h },
            .glyph_atlas = atlas,
            .data = atlas.pixels,
            .stride = stride,
            .revision = 1,
            .last_frame = r.resources.frame,
        });
        atlas.refs += 1;
        return handle;
    }

    /// Partial uploads for callers supplying a temporary pixel slice.
    pub fn uploadGlyphAtlas(r: *Renderer, old: u64, w: u32, h: u32, fmt: u32, box: UploadRect, bytes: []const u8, stride: usize) !u64 {
        return r.resources.writeTexture(old, w, h, fmt, box, bytes, stride, .append_glyphs);
    }

    pub fn storeInlinePreview(r: *Renderer, w: u32, h: u32, a: std.mem.Allocator, pixels: *[]u8) ?u64 {
        return r.resources.takePreview(w, h, a, pixels);
    }

    pub fn uploadImage(r: *Renderer, old: u64, w: u32, h: u32, fmt: u32, box: UploadRect, bytes: []const u8, stride: usize) !u64 {
        if (r.cb == null and old == 0 and (box.w != w or box.h != h)) return error.NoFrame;
        return try r.resources.upload(old, w, h, fmt, box, bytes, stride);
    }

    fn materializeUsedTextures(r: *Renderer, list: *const List) !void {
        const batches = try slice(Batch, list.batches, list.batch_count);
        for (batches) |b| {
            const handles = [_]u64{ b.image, b.chroma, b.clip_mask, b.shader_textures[0], b.shader_textures[1] };
            for (handles) |h| {
                if (h == 0) continue;
                if (r.resources.textures.getPtr(h)) |e| {
                    if (e.preview != null and e.data.len == 0) try e.materializePreview();
                    e.last_frame = r.resources.frame;
                }
            }
        }
        if (list.mask_atlas != 0) if (r.resources.textures.getPtr(list.mask_atlas)) |e| {
            e.last_frame = r.resources.frame;
        };
        if (list.color_atlas != 0) if (r.resources.textures.getPtr(list.color_atlas)) |e| {
            e.last_frame = r.resources.frame;
        };
    }

    /// Zero-copy lock of `compositor.scroll.grid` tiles when a `DrawList` directly
    /// draws the scroll ring handle (avoids allocating and copying a 15 MB flat buffer).
    const ScrollTileLock = struct {
        guard: ?tiles.TileGrid.LockGuard = null,
        stack_entries: [256]raster.TileSource.Entry = undefined,
        heap_entries: []raster.TileSource.Entry = &.{},
        src: ?raster.TileSource = null,

        fn acquireIfNeeded(self: *ScrollTileLock, r: *const Renderer, list: *const List) !void {
            const sh = r.resources.scroll;
            if (sh == 0 or !r.compositor.scroll.hasRing()) return;
            const batches = try slice(Batch, list.batches, list.batch_count);
            var used = false;
            for (batches) |b| {
                if (b.image == sh or b.chroma == sh or b.clip_mask == sh or b.shader_textures[0] == sh or b.shader_textures[1] == sh) {
                    used = true;
                    break;
                }
            }
            if (!used) return;
            self.guard = tiles.TileGrid.LockGuard.acquire(&r.compositor.scroll.grid);
            const n = r.compositor.scroll.grid.tiles.len;
            const buf: []raster.TileSource.Entry = if (n <= self.stack_entries.len)
                self.stack_entries[0..n]
            else blk: {
                self.heap_entries = try alloc.alloc(raster.TileSource.Entry, n);
                break :blk self.heap_entries;
            };
            self.src = self.guard.?.toTileSource(buf);
        }

        fn release(self: *ScrollTileLock) void {
            if (self.guard) |*g| g.release();
            if (self.heap_entries.len > 0) alloc.free(self.heap_entries);
            self.guard = null;
            self.heap_entries = &.{};
            self.src = null;
        }
    };

    const ResolverCtx = struct {
        r: *const Renderer,
        sample_override: ?*const Sample = null,
        scroll_tile_src: ?raster.TileSource = null,
    };

    fn makeResolver(ctx: *const ResolverCtx) raster.Resolver {
        return .{
            .ctx = ctx,
            .texture = struct {
                fn f(raw: *const anyopaque, handle: u64) raster.TextureView {
                    if (handle == 0) return .{};
                    const c: *const ResolverCtx = @ptrCast(@alignCast(raw));
                    if (c.scroll_tile_src) |ts| {
                        if (handle == c.r.resources.scroll) {
                            return .{ .w = ts.w, .h = ts.h, .format = .bgra8, .tile_src = ts };
                        }
                    }
                    const e = c.r.resources.textures.getPtr(handle) orelse return .{};
                    return e.view();
                }
            }.f,
            .backdrop = struct {
                fn f(raw: *const anyopaque, slot_idx: usize) raster.TextureView {
                    const c: *const ResolverCtx = @ptrCast(@alignCast(raw));
                    if (c.sample_override) |s| return s.view();
                    if (slot_idx == std.math.maxInt(usize)) return c.r.temporary.view();
                    if (slot_idx < c.r.samples.items.len) return c.r.samples.items[slot_idx].view();
                    return .{};
                }
            }.f,
        };
    }

    pub fn blurImage(r: *Renderer, input: u64, bk: *const Backdrop) !u64 {
        if (r.cb == null) return error.NoFrame;
        if (bk.width == 0 or bk.height == 0) return error.InvalidBackdrop;
        const src_e = r.resources.textures.getPtr(input) orelse return error.InvalidTexture;
        if (src_e.preview != null and src_e.data.len == 0) try src_e.materializePreview();
        src_e.last_frame = r.resources.frame;
        const handle = try r.resources.target(.blur, 0, bk.width, bk.height, .bgra8);
        if (input == handle) return error.FeedbackLoop;
        // Re-fetch pointers after potential hashmap mutation in `target`.
        const in_view = r.resources.textures.getPtr(input).?.view();
        const dst_e = r.resources.textures.getPtr(handle).?;
        const out_im = surface.Image{
            .base = @ptrCast(@alignCast(dst_e.data.ptr)),
            .stride = dst_e.image.width,
            .w = dst_e.image.width,
            .h = dst_e.image.height,
        };
        const TexReader = struct {
            v: raster.TextureView,
            fn read(raw: *const anyopaque, x: i32, y: i32) Pixel {
                const self: *const @This() = @ptrCast(@alignCast(raw));
                if (self.v.empty()) return .{ 0, 0, 0, 0 };
                const cx: u32 = @intCast(std.math.clamp(x, 0, @as(i32, @intCast(self.v.w - 1))));
                const cy: u32 = @intCast(std.math.clamp(y, 0, @as(i32, @intCast(self.v.h - 1))));
                return self.v.rawPixelBGRA(cx, cy);
            }
        };
        const reader = TexReader{ .v = in_view };
        try raster.computeBackdropBlur(alloc, &reader, TexReader.read, out_im, bk, SampleRegion.compute(bk, null));
        r.current.blur_passes += 1;
        return handle;
    }

    pub fn compositesThemeWave(r: *const Renderer) bool {
        return r.isNativeLayerTree();
    }

    /// Capture just the background into an unmounted layer tree. The wave
    /// owns two handles until completion, including across intervening frames.
    pub fn drawThemeBackdrop(r: *Renderer, id: u64, list: *const List) !u64 {
        if (!r.compositesThemeWave()) return r.drawCanvas(id, list);
        if (r.cb == null) return error.NoFrame;
        if (list.width == 0 or list.height == 0) return error.InvalidExtent;
        try r.materializeUsedTextures(list);
        const ar = surface.Pool.init();
        defer ar.deinit();
        surface.Transaction.begin();
        defer surface.Transaction.commit();
        const tree = try alloc.create(native.CaLayerTree);
        tree.* = .{};
        errdefer {
            tree.deinit();
            alloc.destroy(tree);
        }
        _ = try tree.syncInTransaction(null, list, surface.layerScale(r.layer), r.makeNativeLookup(), &r.text_cache, &r.image_cache, r.resources.frame, &r.surface_pool);
        return try r.resources.insert(.{
            .kind = .theme,
            .theme_tree = tree,
            .image = .{ .width = list.width, .height = list.height },
            .last_frame = r.resources.frame,
            .revision = 1,
        });
    }

    pub fn drawCanvas(r: *Renderer, id: u64, list: *const List) !u64 {
        if (r.cb == null) return error.NoFrame;
        if (list.width == 0 or list.height == 0) return error.InvalidExtent;
        try r.materializeUsedTextures(list);
        const handle = try r.resources.target(.canvas, id, list.width, list.height, .bgra8);
        const dst_e = r.resources.textures.getPtr(handle).?;
        const target = raster.Target{
            .im = .{
                .base = @ptrCast(@alignCast(dst_e.data.ptr)),
                .stride = list.width,
                .w = list.width,
                .h = list.height,
            },
        };
        var scroll_lock = ScrollTileLock{};
        try scroll_lock.acquireIfNeeded(r, list);
        defer scroll_lock.release();
        const rctx = ResolverCtx{ .r = r, .scroll_tile_src = scroll_lock.src };
        raster.rasterize(target, list, &.{Box.full(list.width, list.height)}, true, makeResolver(&rctx));
        return handle;
    }

    /// Clip masks only need an 8-bit alpha channel (`r8`), cutting mask RAM by 4x!
    pub fn drawMaskCanvas(r: *Renderer, id: u64, list: *const List) !u64 {
        if (r.cb == null) return error.NoFrame;
        if (list.width == 0 or list.height == 0) return error.InvalidExtent;
        try r.materializeUsedTextures(list);
        const handle = try r.resources.target(.canvas, id, list.width, list.height, .r8);
        const tmp = try largeAlloc(Pixel, @as(usize, list.width) * list.height);
        defer largeFree(Pixel, tmp);
        const target = raster.Target{
            .im = .{ .base = tmp.ptr, .stride = list.width, .w = list.width, .h = list.height },
        };
        var scroll_lock = ScrollTileLock{};
        try scroll_lock.acquireIfNeeded(r, list);
        defer scroll_lock.release();
        const rctx = ResolverCtx{ .r = r, .scroll_tile_src = scroll_lock.src };
        raster.rasterize(target, list, &.{Box.full(list.width, list.height)}, true, makeResolver(&rctx));
        const dst_e = r.resources.textures.getPtr(handle).?;
        for (tmp, 0..) |px, i| dst_e.data[i] = px[3];
        return handle;
    }

    // ── Backdrop Sample Computation ──────────────────────────────────────────

    fn sampleSlot(r: *Renderer, b: *const Batch) !*Sample {
        if (b.flags & retained_sample == 0) return &r.temporary;
        if (b.shader_textures[0] >= r.samples.items.len) return error.InvalidBackdrop;
        return &r.samples.items[b.shader_textures[0]];
    }

    fn acquireScrollRegion(grid: *const tiles.TileGrid, input: Box, si: ScrollSurfaceInfo) ?tiles.TileGrid.LockGuard {
        const hit = input.intersect(si.view);
        if (hit.empty() or si.ring_h == 0) return null;
        const h: u32 = @intCast(hit.bottom - hit.top);
        const ry0: u32 = (si.ring_y + @as(u32, @intCast(hit.top - si.view.top))) % si.ring_h;
        if (ry0 + h <= si.ring_h) {
            const box = Box{
                .left = hit.left - si.view.left,
                .top = @intCast(ry0),
                .right = hit.right - si.view.left,
                .bottom = @intCast(ry0 + h),
            };
            return tiles.TileGrid.LockGuard.acquireRegion(grid, box);
        }
        // Wraps across the ring seam: lock the horizontal columns of the full ring.
        const box = Box{
            .left = hit.left - si.view.left,
            .top = 0,
            .right = hit.right - si.view.left,
            .bottom = @intCast(grid.height),
        };
        return tiles.TileGrid.LockGuard.acquireRegion(grid, box);
    }

    fn computeBlurFast(
        r: *Renderer,
        src: *const GridPixelSource,
        out: surface.Image,
        bk: *const Backdrop,
        region: SampleRegion,
    ) !void {
        var base_stack: [256]raster.TileSource.Entry = undefined;
        var base_heap: []raster.TileSource.Entry = &.{};
        defer if (base_heap.len > 0) alloc.free(base_heap);
        const base_buf: []raster.TileSource.Entry = if (src.base.grid.tiles.len <= base_stack.len)
            base_stack[0..src.base.grid.tiles.len]
        else blk: {
            base_heap = try alloc.alloc(raster.TileSource.Entry, src.base.grid.tiles.len);
            break :blk base_heap;
        };

        var fg_stack: [256]raster.TileSource.Entry = undefined;
        var fg_heap: []raster.TileSource.Entry = &.{};
        defer if (fg_heap.len > 0) alloc.free(fg_heap);
        var fg_src: ?raster.TileSource = null;
        if (src.fg) |fg| {
            const buf: []raster.TileSource.Entry = if (fg.grid.tiles.len <= fg_stack.len)
                fg_stack[0..fg.grid.tiles.len]
            else blk: {
                fg_heap = try alloc.alloc(raster.TileSource.Entry, fg.grid.tiles.len);
                break :blk fg_heap;
            };
            fg_src = fg.toTileSource(buf);
        }

        var scroll_stack: [256]raster.TileSource.Entry = undefined;
        var scroll_heap: []raster.TileSource.Entry = &.{};
        defer if (scroll_heap.len > 0) alloc.free(scroll_heap);
        var scroll_src: ?raster.TileSource = null;
        if (src.scroll) |sc| {
            const buf: []raster.TileSource.Entry = if (sc.grid.tiles.len <= scroll_stack.len)
                scroll_stack[0..sc.grid.tiles.len]
            else blk: {
                scroll_heap = try alloc.alloc(raster.TileSource.Entry, sc.grid.tiles.len);
                break :blk scroll_heap;
            };
            scroll_src = sc.toTileSource(buf);
        }

        const u_box = if (src.underlay) |u| Box{
            .left = @intFromFloat(@floor(u.rect[0] - 1.0)),
            .top = @intFromFloat(@floor(u.rect[1] - 1.0)),
            .right = @intFromFloat(@ceil(u.rect[0] + u.rect[2] + 1.0)),
            .bottom = @intFromFloat(@ceil(u.rect[1] + u.rect[3] + 1.0)),
        } else std.mem.zeroes(Box);

        const stack = raster.BackdropStack{
            .base = src.base.toTileSource(base_buf),
            .fg = fg_src,
            .scroll = scroll_src,
            .scroll_view = src.scroll_view,
            .scroll_ring_y = src.scroll_ring_y,
            .scroll_ring_h = src.scroll_ring_h,
            .scroll_uniform = src.scroll_uniform,
            .scroll_shell_box = if (src.scroll_shell) |sh| sh.box else std.mem.zeroes(Box),
            .scroll_shell_radius = if (src.scroll_shell) |sh| sh.radius else 0,
            .has_shell = src.scroll_shell != null,
            .has_underlay = src.underlay != null,
            .underlay_box = u_box,
            .has_extra_layers = src.extra_layers.len > 0,
            .fallback_ctx = src,
            .fallback_read = GridPixelSource.read,
        };
        try raster.computeBackdropBlurFast(alloc, &r.blur_scratch, &stack, out, bk, region);
    }

    fn updateSampleFromSource(
        r: *Renderer,
        src: *const GridPixelSource,
        b: *const Batch,
        bk: *const Backdrop,
        slot: *Sample,
        region: SampleRegion,
        solid: bool,
    ) !void {
        if (solid) {
            const rgba: [4]f32 = @bitCast(b.shader_textures[2..4].*);
            slot.pixels[0] = raster.clearPixel(rgba);
        } else {
            try r.computeBlurFast(src, slot.image(), bk, region);
            r.current.blur_passes += 1;
        }
        slot.key = if (b.flags & retained_sample != 0) b.shader_textures[1] else null;
        slot.last_frame = r.resources.frame;
        slot.backdrop_sig = backdropSig(bk);
        slot.is_uniform = solid;
    }

    fn updateLensSlot(r: *Renderer, dl: *const LensSpec, scroll_info: ?ScrollSurfaceInfo, extra_layers: []const GridPixelSource.LockedLayer) !void {
        if (dl.flat) return;
        if (dl.sample_slot >= r.samples.items.len) return error.InvalidBackdrop;
        const slot = &r.samples.items[dl.sample_slot];
        if (slot.key == dl.sample_key and dl.sample_key != 0) {
            slot.last_frame = r.resources.frame;
            return;
        }
        if (dl.sample_uniform) |rgba| {
            _ = try slot.fit(1, 1);
            slot.pixels[0] = raster.clearPixel(rgba);
            slot.key = dl.sample_key;
            slot.last_frame = r.resources.frame;
            slot.backdrop_sig = backdropSig(&dl.bk);
            slot.is_uniform = true;
            return;
        }
        const resized = try slot.fit(dl.bk.width, dl.bk.height);
        const can_partial = !resized and slot.key != null and !slot.is_uniform and
            slot.backdrop_sig == backdropSig(&dl.bk) and dl.sample_change != null;
        const region = SampleRegion.compute(&dl.bk, if (can_partial) dl.sample_change else null);

        var base_guard = tiles.TileGrid.LockGuard.acquireRegion(&r.base_grid, region.input);
        defer base_guard.release();
        var scroll_guard: ?tiles.TileGrid.LockGuard = if (scroll_info) |si|
            if (r.compositor.scroll.hasRing()) acquireScrollRegion(&r.compositor.scroll.grid, region.input, si) else null
        else
            null;
        defer if (scroll_guard) |*sg| sg.release();

        var src = GridPixelSource{
            .base = &base_guard,
            .underlay = dl.underlay,
            .extra_layers = extra_layers,
        };
        if (scroll_info) |si| {
            if (scroll_guard) |*sg| {
                src.scroll = sg;
                src.scroll_view = si.view;
                src.scroll_ring_y = si.ring_y;
                src.scroll_ring_h = si.ring_h;
                src.scroll_uniform = si.uniform;
                src.scroll_shell = si.shell;
            }
        }
        try r.computeBlurFast(&src, slot.image(), &dl.bk, region);
        r.current.blur_passes += 1;
        slot.key = dl.sample_key;
        slot.last_frame = r.resources.frame;
        slot.backdrop_sig = backdropSig(&dl.bk);
        slot.is_uniform = false;
    }

    // ── Core Grid Rendering with Automatic Mid-Pass Backdrop Splitting ────────

    fn tallyStats(r: *Renderer, list: *const List, areas: []const Box) !void {
        const batches = try slice(Batch, list.batches, list.batch_count);
        const full_area = areas.len == 1 and std.meta.eql(areas[0], Box.full(list.width, list.height));
        for (batches) |b| {
            if (b.count == 0) continue;
            const sc = if (!full_area and !b.bounds.empty()) b.scissor.intersect(b.bounds) else b.scissor;
            for (areas) |area| {
                if (area.intersect(sc).empty()) continue;
                r.current.draw_calls += 1;
                r.current.instances += b.count;
            }
        }
    }

    fn renderListToGrid(
        r: *Renderer,
        grid: *tiles.TileGrid,
        list: *const List,
        areas: []const Box,
        initial_mode: tiles.ClearMode,
        base_opt: ?*const tiles.TileGrid,
        mount_root: Obj,
        scale: f64,
        win_h: u32,
        flipped: bool,
        in_tx: bool,
    ) !void {
        try r.materializeUsedTextures(list);
        try r.tallyStats(list, areas);
        const batches = try slice(Batch, list.batches, list.batch_count);
        const backdrops = try slice(Backdrop, list.backdrops, list.backdrop_count);

        var scroll_lock = ScrollTileLock{};
        try scroll_lock.acquireIfNeeded(r, list);
        defer scroll_lock.release();

        const pass_token = grid.nextPassToken();
        var start: usize = 0;
        var mode = initial_mode;
        while (start < batches.len or (start == 0 and batches.len == 0)) {
            // Find the next batch that requires computing a missing/stale backdrop blur sample.
            var split = batches.len;
            for (batches[start..], start..) |*b, bi| {
                if (b.count == 0 or b.backdrop_index == 0) continue;
                if (b.backdrop_index > backdrops.len) return error.InvalidBackdrop;
                const slot = try r.sampleSlot(b);
                if (slot.key != b.shader_textures[1] or (b.flags & retained_sample) == 0) {
                    split = bi;
                    break;
                } else {
                    slot.last_frame = r.resources.frame;
                }
            }

            if (split > start or (start == 0 and batches.len == 0)) {
                var sub = list.*;
                if (batches.len > 0) {
                    sub.batches = @ptrCast(&batches[start]);
                    sub.batch_count = @intCast(split - start);
                }
                const is_final = split == batches.len;
                const rctx = ResolverCtx{ .r = r, .scroll_tile_src = scroll_lock.src };
                try grid.renderSplit(
                    &sub,
                    list,
                    areas,
                    mode,
                    base_opt,
                    null,
                    r.layer != null,
                    pass_token,
                    is_final,
                    makeResolver(&rctx),
                    &r.surface_pool,
                    if (is_final) mount_root else null,
                    scale,
                    win_h,
                    flipped,
                    in_tx,
                );
                mode = .load;
            }

            if (split >= batches.len) break;

            // Compute the backdrop blur for batch `split` from the live tile grids!
            const b = &batches[split];
            const bk = &backdrops[b.backdrop_index - 1];
            const slot = try r.sampleSlot(b);
            const solid = (b.flags & uniform_sample) != 0;
            const resized = try slot.fit(if (solid) 1 else bk.width, if (solid) 1 else bk.height);
            const can_partial = !solid and !resized and (b.flags & partial_sample) != 0 and
                slot.key != null and !slot.is_uniform and slot.backdrop_sig == backdropSig(bk);
            const region = if (solid) std.mem.zeroes(SampleRegion) else if (can_partial) draw.sampleRegion(bk, b) else SampleRegion.compute(bk, null);
            if (solid) {
                const dummy_base = tiles.TileGrid.LockGuard{ .grid = &r.base_grid };
                const src = GridPixelSource{ .base = &dummy_base };
                try r.updateSampleFromSource(&src, b, bk, slot, region, true);
            } else {
                var base_guard = tiles.TileGrid.LockGuard.acquireRegion(&r.base_grid, region.input);
                defer base_guard.release();
                var fg_guard: ?tiles.TileGrid.LockGuard = if (grid == &r.fg_grid and split > 0)
                    tiles.TileGrid.LockGuard.acquireRegion(&r.fg_grid, region.input)
                else
                    null;
                defer if (fg_guard) |*fg| fg.release();
                const src = GridPixelSource{
                    .base = &base_guard,
                    .fg = if (fg_guard) |*fg| fg else null,
                };
                try r.updateSampleFromSource(&src, b, bk, slot, region, false);
            }

            // Now render batch `split` (and any subsequent batches until the next miss).
            var next_split = split + 1;
            while (next_split < batches.len) : (next_split += 1) {
                const nb = &batches[next_split];
                if (nb.count == 0 or nb.backdrop_index == 0) continue;
                if (nb.backdrop_index > backdrops.len) return error.InvalidBackdrop;
                const nslot = try r.sampleSlot(nb);
                if (nslot.key != nb.shader_textures[1] or (nb.flags & retained_sample) == 0) break;
                nslot.last_frame = r.resources.frame;
            }
            var sub = list.*;
            sub.batches = @ptrCast(&batches[split]);
            sub.batch_count = @intCast(next_split - split);
            const is_final = next_split == batches.len;
            const rctx = ResolverCtx{ .r = r, .scroll_tile_src = scroll_lock.src };
            try grid.renderSplit(
                &sub,
                list,
                areas,
                mode,
                base_opt,
                null,
                r.layer != null,
                pass_token,
                is_final,
                makeResolver(&rctx),
                &r.surface_pool,
                if (is_final) mount_root else null,
                scale,
                win_h,
                flipped,
                in_tx,
            );
            mode = .load;
            start = next_split;
        }
    }

    // ── Backdrop Capture / Repair & Standard Frame Submission ────────────────

    fn dirty(r: *Renderer, boxes: []const Box, limit: Box) ![]const Box {
        return common.disjoint(alloc, &r.fragments, &r.damage, boxes, limit, &.{});
    }

    pub fn captureBackdrop(r: *Renderer, prefix: *const List) !void {
        if (r.cb == null) return error.NoFrame;
        const ar = surface.Pool.init();
        defer ar.deinit();
        if (r.isNativeLayerTree()) {
            try r.materializeUsedTextures(prefix);
            const scale = surface.layerScale(r.layer);
            const lookup = r.makeNativeLookup();
            surface.Transaction.begin();
            errdefer surface.Transaction.commit();
            const st = try r.native_base.syncInTransaction(r.layer, prefix, scale, lookup, &r.text_cache, &r.image_cache, r.resources.frame, &r.surface_pool);
            surface.Transaction.commit();
            r.current.draw_calls += st.draw_calls;
            r.current.instances += st.instances;
            r.valid_backdrop = true;
            r.has_backdrop = true;
            r.base_has_suffix = false;
            return;
        }
        const all = [_]Box{r.full()};
        try r.renderListToGrid(&r.base_grid, prefix, &all, .clear_rgba, null, null, 1.0, r.backend.target.height, true, true);
        r.valid_backdrop = true;
        r.has_backdrop = true;
        r.base_has_suffix = false;
    }

    pub fn repairBackdrop(r: *Renderer, prefix: *const List, boxes: []const Box) !void {
        if (r.cb == null) return error.NoFrame;
        if (!r.hasBackdropImage()) return error.MissingBackdrop;
        const ar = surface.Pool.init();
        defer ar.deinit();
        if (r.isNativeLayerTree()) {
            try r.materializeUsedTextures(prefix);
            const scale = surface.layerScale(r.layer);
            const lookup = r.makeNativeLookup();
            surface.Transaction.begin();
            errdefer surface.Transaction.commit();
            const st = try r.native_base.syncInTransaction(r.layer, prefix, scale, lookup, &r.text_cache, &r.image_cache, r.resources.frame, &r.surface_pool);
            surface.Transaction.commit();
            r.current.draw_calls += st.draw_calls;
            r.current.instances += st.instances;
            r.valid_backdrop = true;
            r.base_has_suffix = false;
            return;
        }
        if (r.base_has_suffix) {
            const all = [_]Box{r.full()};
            r.fg_grid.clearToEmptyInTransaction(&r.surface_pool);
            r.fg_active = false;
            try r.renderListToGrid(&r.base_grid, prefix, &all, .clear_rgba, null, null, 1.0, r.backend.target.height, true, true);
            r.valid_backdrop = true;
            r.base_has_suffix = false;
            return;
        }
        const areas = try r.dirty(boxes, r.full());
        if (areas.len > 0) {
            const layered = r.isScrollLayerActive() or r.isOverlayLayerActive();
            const mount = if (r.layer != null and layered) r.layer else null;
            const scale = surface.layerScale(r.layer);
            const flipped = surface.layerFlipped(r.layer);
            try r.materializeUsedTextures(prefix);
            const handoff: ?*tiles.TileGrid = if (!layered and r.valid_surface) &r.fg_grid else null;
            // For non-split prefix repairs (common case), transfer old base tiles to `fg_grid`
            // so untouched screen pixels outside the upcoming `submitFrozen` damage stay intact.
            const batches = try slice(Batch, prefix.batches, prefix.batch_count);
            var has_miss = false;
            for (batches) |*b| {
                if (b.count == 0 or b.backdrop_index == 0) continue;
                const slot = try r.sampleSlot(b);
                if (slot.key != b.shader_textures[1] or (b.flags & retained_sample) == 0) {
                    has_miss = true;
                    break;
                }
            }
            if (!has_miss) {
                const rctx = ResolverCtx{ .r = r };
                try r.base_grid.renderEx(prefix, prefix, areas, .patch, null, handoff, r.layer != null, makeResolver(&rctx), &r.surface_pool, mount, scale, r.backend.target.height, flipped, false);
            } else {
                // Handoff old tiles before multi-split render.
                if (handoff) |hfg| {
                    for (r.base_grid.tiles, hfg.tiles, 0..) |*bt, *ft, idx| {
                        if (ft.kind != .empty or bt.kind == .empty) continue;
                        const row: u32 = @intCast(idx / r.base_grid.cols);
                        const col: u32 = @intCast(idx % r.base_grid.cols);
                        const tbox = Box{
                            .left = @intCast(col * tiles.tile_size),
                            .top = @intCast(row * tiles.tile_size),
                            .right = @intCast(@min(r.base_grid.width, (col + 1) * tiles.tile_size)),
                            .bottom = @intCast(@min(r.base_grid.height, (row + 1) * tiles.tile_size)),
                        };
                        var hit = false;
                        for (areas) |a| if (!a.intersect(tbox).empty()) {
                            hit = true;
                            break;
                        };
                        if (!hit) continue;
                        ft.kind = bt.kind;
                        ft.coarse = bt.coarse;
                        ft.opaque_pixels = bt.opaque_pixels;
                        ft.solid_color = bt.solid_color;
                        ft.seeded_from_base = true;
                        if (bt.kind == .surface and bt.surface != null) {
                            const copy = try r.surface_pool.acquire(bt.sw, bt.sh);
                            const src = surface.Map.lock(bt.surface, true) orelse return error.IoSurfaceLock;
                            defer src.unlock();
                            const dst = surface.Map.lock(copy, false) orelse return error.IoSurfaceLock;
                            defer dst.unlock();
                            for (0..bt.sh) |y| @memcpy(dst.image.row(y), src.image.row(y));
                            ft.surface = copy;
                            ft.sw = bt.sw;
                            ft.sh = bt.sh;
                        }
                    }
                }
                try r.renderListToGrid(&r.base_grid, prefix, areas, .patch, null, mount, scale, r.backend.target.height, flipped, false);
            }
            if (handoff != null) r.fg_active = true;
        }
        r.valid_backdrop = true;
    }

    pub fn submitFrame(r: *Renderer, mode: u32, prefix: ?*const List, suffix: ?*const List, boxes: []const Box, present: bool) !void {
        return r.encode(mode, mode, prefix, suffix, boxes, present);
    }

    /// Updating the backdrop and the foreground together prevents a transient
    /// frame with stale content and avoids a second compositor commit.
    pub fn submitLayerFrame(r: *Renderer, reported: u32, prefix: *const List, suffix: *const List, present: bool) !void {
        try r.encode(2, reported, prefix, suffix, &.{}, present);
    }

    pub fn submitPartial(r: *Renderer, mode: u32, list: *const List, boxes: []const Box, present: bool) !void {
        return r.encode(1, mode, list, null, boxes, present);
    }

    pub fn submitPartialDirect(r: *Renderer, mode: u32, list: *const List, boxes: []const Box, present: bool, _: bool) !void {
        return r.encode(1, mode, list, null, boxes, present);
    }

    pub fn submitFrozen(r: *Renderer, mode: u32, list: *const List, boxes: []const Box, valid: bool, present: bool, _: bool) !void {
        try r.encode(3, mode, null, list, boxes, present);
        r.valid_backdrop = valid;
    }

    fn encodeNative(r: *Renderer, mode: u32, reported: u32, prefix: ?*const List, suffix: ?*const List) !void {
        const t0 = surface.nowNs();
        const ar = surface.Pool.init();
        defer ar.deinit();

        const scale = surface.layerScale(r.layer);
        const lookup = r.makeNativeLookup();
        r.text_cache.resetFrameCounters();
        var sync_st = native.CaLayerTree.SyncStats{};
        var t_commit_ns: u64 = 0;

        switch (mode) {
            0, 1 => {
                const lst = prefix orelse return error.MissingList;
                try r.materializeUsedTextures(lst);
                surface.Transaction.begin();
                errdefer surface.Transaction.commit();
                if (r.fg_active) {
                    r.native_fg.hideInTransaction();
                    r.fg_active = false;
                }
                const st = try r.native_base.syncInTransaction(r.layer, lst, scale, lookup, &r.text_cache, &r.image_cache, r.resources.frame, &r.surface_pool);
                const tc0 = surface.nowNs();
                surface.Transaction.commit();
                t_commit_ns = surface.nowNs() -| tc0;
                sync_st = st;
                r.current.draw_calls += st.draw_calls;
                r.current.instances += st.instances;
                r.valid_backdrop = false;
                if (mode == 0) {
                    r.has_backdrop = false;
                    r.base_has_suffix = false;
                } else {
                    // `native_base` now contains a full scene (prefix + suffix). Preserve
                    // `has_backdrop` so consecutive mode-1 partial hits stay `.hit`, but
                    // record `base_has_suffix` so returning to frozen mode resets `native_base`.
                    r.base_has_suffix = true;
                }
            },
            2, 3 => {
                if (mode == 2) {
                    const pre = prefix orelse return error.MissingList;
                    try r.materializeUsedTextures(pre);
                } else if (!r.hasBackdropImage()) {
                    return error.MissingBackdrop;
                }
                if (suffix) |post| try r.materializeUsedTextures(post);

                surface.Transaction.begin();
                errdefer surface.Transaction.commit();
                if (mode == 2) {
                    const st_pre = try r.native_base.syncInTransaction(r.layer, prefix.?, scale, lookup, &r.text_cache, &r.image_cache, r.resources.frame, &r.surface_pool);
                    r.current.draw_calls += st_pre.draw_calls;
                    r.current.instances += st_pre.instances;
                    sync_st.lower_ns += st_pre.lower_ns;
                    sync_st.reconcile_ns += st_pre.reconcile_ns;
                    sync_st.active_layers += st_pre.active_layers;
                    sync_st.reused_layers += st_pre.reused_layers;
                    sync_st.created_layers += st_pre.created_layers;
                    r.valid_backdrop = true;
                    r.has_backdrop = true;
                    r.base_has_suffix = false;
                } else {
                    // Frozen backdrop remains mounted behind the foreground overlay; keep its
                    // cached surfaces alive so closing the overlay never re-rasterizes them.
                    r.native_base.touchUsedCaches(&r.text_cache, &r.image_cache, r.resources.frame);
                }
                if (suffix) |post| {
                    const st_post = try r.native_fg.syncInTransaction(r.layer, post, scale, lookup, &r.text_cache, &r.image_cache, r.resources.frame, &r.surface_pool);
                    r.current.draw_calls += st_post.draw_calls;
                    r.current.instances += st_post.instances;
                    sync_st.lower_ns += st_post.lower_ns;
                    sync_st.reconcile_ns += st_post.reconcile_ns;
                    sync_st.active_layers += st_post.active_layers;
                    sync_st.reused_layers += st_post.reused_layers;
                    sync_st.created_layers += st_post.created_layers;
                    r.fg_active = true;
                } else if (r.fg_active) {
                    r.native_fg.hideInTransaction();
                    r.fg_active = false;
                }
                const tc0 = surface.nowNs();
                surface.Transaction.commit();
                t_commit_ns = surface.nowNs() -| tc0;
            },
            else => return error.InvalidMode,
        }

        // Over budget, only older runs are evicted. The current frame and
        // the last two frames stay available for interactive transitions.
        r.text_cache.trim(r.resources.frame, 240, false, false, &r.surface_pool);
        r.image_cache.trim(r.resources.frame, 240, false, false, &r.surface_pool);

        const elapsed = surface.nowNs() -| t0;
        if (std.c.getenv("KEPHAL_CA_PROFILE") != null) {
            std.debug.print(
                "[ca-native] f={d} mode={d} total={d}us lower={d}us rec={d}us commit={d}us layers={d} (reuse={d} new={d}) text(hit={d} miss={d} cached={d} kb={d})\n",
                .{
                    r.resources.frame,
                    mode,
                    elapsed / 1000,
                    sync_st.lower_ns / 1000,
                    sync_st.reconcile_ns / 1000,
                    t_commit_ns / 1000,
                    sync_st.active_layers,
                    sync_st.reused_layers,
                    sync_st.created_layers,
                    r.text_cache.frame_hits,
                    r.text_cache.frame_misses,
                    r.text_cache.entries.count(),
                    r.text_cache.total_bytes / 1024,
                },
            );
        }
        r.current.mode = reported;
        r.current.gpu_ns = @max(@as(u64, 1), elapsed);
        r.stats = r.current;
        r.cb = null;
        r.backend.target.recording = false;
        r.backend.target.stale = false;
        r.valid_surface = true;
        r.present_deferred = false;
        r.present_whole = false;
        r.pending_count = 0;
        r.measured = null;
        r.submission_id +%= 1;
        r.queue_submissions +%= 1;
    }

    fn encode(r: *Renderer, mode: u32, reported: u32, prefix: ?*const List, suffix: ?*const List, boxes: []const Box, present: bool) !void {
        if (r.cb == null) return error.NoFrame;
        if (r.isNativeLayerTree()) {
            return r.encodeNative(mode, reported, prefix, suffix);
        }
        const t0 = surface.nowNs();
        const ar = surface.Pool.init();
        defer ar.deinit();

        const was_layered = r.isLayeredActive() or r.compositor.base_state == .scroll_prefix;
        const all = [_]Box{r.full()};
        const partial = (mode == 1 or mode == 3);
        const areas: []const Box = if (partial and !was_layered) try r.dirty(boxes, all[0]) else &all;
        if (mode == 3 and areas.len == 1 and !areas[0].large() and !r.direct_window) {
            try r.copy_regions.append(alloc, areas[0]);
        }

        const mount: Obj = if (present) r.layer else null;
        const scale = surface.layerScale(r.layer);
        const flipped = surface.layerFlipped(r.layer);
        const win_h = r.backend.target.height;

        if (mount != null) surface.Transaction.begin();
        errdefer if (mount != null) surface.Transaction.commit();

        switch (mode) {
            0, 1 => {
                const lst = prefix orelse return error.MissingList;
                if (r.fg_active) {
                    if (mode == 1) {
                        // Preserve composited prefix+suffix pixels outside partial `areas` with 0 copies.
                        try r.base_grid.absorbOverlayInTransaction(&r.fg_grid, &r.surface_pool, mount, scale, win_h, flipped);
                    } else {
                        r.fg_grid.clearToEmptyInTransaction(&r.surface_pool);
                    }
                    r.fg_active = false;
                }
                try r.renderListToGrid(&r.base_grid, lst, areas, if (mode == 0) .clear_rgba else .patch, null, mount, scale, win_h, flipped, true);
                r.valid_backdrop = false;
                if (mode == 0) {
                    r.has_backdrop = false;
                    r.base_has_suffix = false;
                } else {
                    r.base_has_suffix = true;
                }
            },
            2, 3 => {
                if (mode == 2) {
                    const pre = prefix orelse return error.MissingList;
                    try r.renderListToGrid(&r.base_grid, pre, &all, .clear_rgba, null, mount, scale, win_h, flipped, true);
                    r.valid_backdrop = true;
                    r.has_backdrop = true;
                    r.base_has_suffix = false;
                } else if (!r.hasBackdropImage()) {
                    return error.MissingBackdrop;
                } else if (mount != null and was_layered) {
                    try r.base_grid.ensureMountedInTransaction(mount, scale, win_h, flipped);
                }
                if (suffix) |post| {
                    const fg_areas = if (mode == 2 or !r.fg_active) &all else areas;
                    try r.renderListToGrid(&r.fg_grid, post, fg_areas, .restore_base, &r.base_grid, mount, scale, win_h, flipped, true);
                    r.fg_active = true;
                } else if (r.fg_active) {
                    r.fg_grid.clearToEmptyInTransaction(&r.surface_pool);
                    r.fg_active = false;
                }
            },
            else => return error.InvalidMode,
        }

        if (was_layered) {
            r.compositor.hideAllInTransaction();
            r.compositor.resetBase();
        } else if (r.compositor.base_state != .none) {
            r.compositor.resetBase();
        }

        if (mount != null) surface.Transaction.commit();

        const elapsed = surface.nowNs() -| t0;
        r.current.mode = reported;
        r.current.gpu_ns = @max(@as(u64, 1), elapsed);
        r.stats = r.current;
        r.cb = null;
        r.backend.target.recording = false;
        r.backend.target.stale = false;
        r.valid_surface = true;
        r.present_deferred = false;
        r.present_whole = false;
        r.pending_count = 0;
        r.measured = null;
        r.submission_id +%= 1;
        r.queue_submissions +%= 1;
    }

    pub fn retryPresent(r: *Renderer) !bool {
        r.present_deferred = false;
        r.present_whole = false;
        return true;
    }

    // ── CoreAnimation Layered Scroll & Overlay Compositing ─────

    /// Bitmap overlays need a mounted tile grid at the current scale. The
    /// native tree already owns its descendants and never mounts that grid.
    pub fn canCompositeLayers(r: *const Renderer) bool {
        return r.direct_window and r.layer != null and r.base_grid.attached_root == r.layer and
            r.base_grid.width == r.backend.target.width and r.base_grid.height == r.backend.target.height;
    }

    pub fn scrollBandHeight(width: u32) u32 {
        if (width == 0 or width > 16384) return 0;
        const stride = std.mem.alignForward(u32, width * 4, 64);
        return @min(tiles.scroll_ring_slack / 2, (512 * 1024 / stride) & ~@as(u32, 7));
    }

    pub fn scrollRingHeight(r: *const Renderer, bw: u32, bh: u32, extra: u32, active: bool) u32 {
        if (!r.canCompositeLayers()) return bh;
        const previous = if (active and r.compositor.scroll.width() == bw) r.compositor.scroll.height() else 0;
        const expanded = if (extra > 0 and extra <= 16384 -| bh) ringHeight(bw, bh + extra, 0) else 0;
        return ringHeight(bw, bh, @max(previous, expanded));
    }

    fn ringHeight(width: u32, height: u32, previous: u32) u32 {
        const slack = 2 * scrollBandHeight(width);
        const wanted = if (height <= 16384 - slack) height + slack else height;
        const extra = previous -| wanted;
        if (extra > 0 and extra <= tiles.scroll_ring_slack and @as(u64, width) * extra <= 1024 * 1024) return previous;
        return wanted;
    }

    pub fn needsChromeLayer(r: *const Renderer, idx: usize, box: Box, geom_key: u64) bool {
        if (idx >= max_chrome_layers) return true;
        const ch = &r.compositor.chrome[idx];
        return !(ch.content_key != 0 and ch.geom_key == geom_key and tiles.LayerSwap.sameSize(ch.frame_box, box));
    }

    pub fn needsDockShadow(r: *const Renderer, box: Box, content_key: u64) bool {
        const ds = &r.compositor.dock_shadow;
        return !(ds.content_key == content_key and content_key != 0 and std.meta.eql(ds.frame_box, box));
    }

    pub fn needsDockChrome(r: *const Renderer, box: Box, content_key: u64) bool {
        const dc = &r.compositor.dock_chrome;
        return !(dc.content_key == content_key and content_key != 0 and std.meta.eql(dc.frame_box, box));
    }

    pub fn needsScrollHeader(r: *const Renderer, box: Box, key: u64) bool {
        const header = &r.compositor.header;
        return key == 0 or header.content_key != key or !std.meta.eql(header.frame_box, box);
    }

    pub fn dockLensUpdate(r: *const Renderer, box: Box, content_key: u64, sample_slot: usize, sample_key: u64, tick_key: u64) enum { cached, deferred, render } {
        const dl = &r.compositor.dock_lens;
        if (content_key == 0 or !std.meta.eql(dl.frame_box, box) or sample_slot >= r.samples.items.len) return .render;
        if (dl.content_key == content_key and (r.scroll_writer != null or r.samples.items[sample_slot].key == sample_key)) return .cached;
        if (tick_key != 0 and dl.geom_key == tick_key and dl.visible and r.isScrollLayerActive()) return .deferred;
        return .render;
    }

    pub fn needsOverlayRender(r: *const Renderer, box: Box, pose: LayerPose, geom_key: u64, sample_key: u64) bool {
        const ov = &r.compositor.overlay;
        const same_geom = ov.content_key != 0 and r.compositor.overlay_geom_key == geom_key and std.meta.eql(ov.frame_box, box);
        if (!same_geom) return true;
        const sample_frozen = !pose.isIdentity() and ov.visible;
        if (sample_frozen) return false;
        return r.compositor.overlay_sample_key != sample_key;
    }

    pub fn isOverlayLayerActive(r: *const Renderer) bool {
        return r.compositor.mode == .overlay and r.compositor.base_state == .full_workbench;
    }

    pub fn isScrollLayerActive(r: *const Renderer) bool {
        return r.compositor.mode == .scroll and r.compositor.base_state == .scroll_prefix;
    }

    pub fn hasChatLayers(r: *const Renderer) bool {
        return r.direct_window and r.isScrollLayerActive() and r.compositor.header.visible;
    }

    pub fn retainsChatBase(r: *const Renderer) bool {
        return r.hasChatLayers() and r.valid_surface and r.valid_backdrop;
    }

    pub fn canShareScrollBase(r: *const Renderer) bool {
        return r.isNativeLayerTree() and r.direct_window;
    }

    pub fn beginScrollWrites(r: *Renderer, scratch: std.mem.Allocator, atlas: ScrollAtlas) void {
        if (!r.retainsChatBase() or r.present_deferred or r.present_whole or r.backend.target.stale) return;
        if (r.valid_surface) r.scroll_writer = .{ .scratch = scratch, .atlas = atlas, .preserve_commands = r.cb != null };
    }

    pub fn endScrollWrites(r: *Renderer) void {
        r.scroll_writer = null;
    }

    pub fn flushScrollStage(_: *Renderer) !void {}

    pub fn isLayeredActive(r: *const Renderer) bool {
        return r.compositor.isActive() or r.compositor.anyVisible();
    }

    pub fn hasPresentedBase(r: *const Renderer, key: u64) bool {
        return r.valid_surface and r.isOverlayLayerActive() and r.compositor.base_key == key and
            !r.compositor.chrome[0].visible and !r.compositor.chrome[1].visible;
    }

    pub fn updateScrollLayerRing(r: *Renderer, w: u32, h: u32, list: ?*const List, areas: []const Box, seed: bool) !ScrollLayerRef {
        if (!seed and areas.len == 0) {
            const handle = r.resources.scroll;
            const entry = r.resources.textures.getPtr(handle) orelse return error.InvalidTexture;
            entry.last_frame = r.resources.frame;
            return .{ .handle = handle, .revision = entry.revision };
        }
        if (r.cb == null and r.scroll_writer == null) return error.NoFrame;
        const ar = surface.Pool.init();
        defer ar.deinit();
        const commands = list orelse return error.MissingList;
        const all = [_]Box{Box.full(w, h)};

        const resized = try r.compositor.scroll.fit(w, h, &r.surface_pool);
        const effective_seed = seed or resized;
        const damage = if (effective_seed) &all else try r.dirty(areas, Box.full(w, h));
        try r.materializeUsedTextures(commands);
        const rctx = ResolverCtx{ .r = r };
        try r.compositor.scroll.paint(commands, damage, effective_seed, r.layer != null, makeResolver(&rctx), &r.surface_pool);
        const handle = try r.resources.target(.scroll, 0, w, h, .bgra8);
        const entry = r.resources.textures.getPtr(handle).?;
        return .{ .handle = handle, .revision = entry.revision };
    }

    /// Render a floating layer list into `swap`'s back IOSurface (or collapse to 0-byte solid).
    /// Parallelizes wide/tall floating layers (composer glass, header glass, modal overlays)
    /// across Apple Silicon P-cores via GCD horizontal strips.
    fn rasterLayerSwap(r: *Renderer, swap: *tiles.LayerSwap, list: *const List, sample_override: ?*const Sample) !?Pixel {
        if (list.width == 0 or list.height == 0) return Pixel{ 0, 0, 0, 0 };
        try r.materializeUsedTextures(list);
        const full_box = Box.full(list.width, list.height);
        if (raster.fastSolidTile(list, full_box)) |px| return px;

        var scroll_lock = ScrollTileLock{};
        try scroll_lock.acquireIfNeeded(r, list);
        defer scroll_lock.release();

        const surf = try swap.writableBack(list.width, list.height, &r.surface_pool);
        const dst = surface.Map.lock(surf, false) orelse return error.IoSurfaceLock;
        defer dst.unlock();
        const rctx = ResolverCtx{ .r = r, .sample_override = sample_override, .scroll_tile_src = scroll_lock.src };
        const res = makeResolver(&rctx);

        const pixels = @as(u64, list.width) * list.height;
        if (pixels >= 65536 and list.height >= 48) {
            const strip_h: u32 = @max(16, (list.height + 7) / 8);
            const chunks: usize = (list.height + strip_h - 1) / strip_h;
            const StripCtx = struct {
                im: surface.Image,
                list: *const List,
                res: raster.Resolver,
                w: u32,
                h: u32,
                strip_h: u32,
            };
            var sctx = StripCtx{ .im = dst.image, .list = list, .res = res, .w = list.width, .h = list.height, .strip_h = strip_h };
            const work = struct {
                fn f(raw: ?*anyopaque, idx: usize) callconv(.c) void {
                    const c: *const StripCtx = @ptrCast(@alignCast(raw.?));
                    const y0: u32 = @intCast(idx * c.strip_h);
                    const y1: u32 = @min(c.h, y0 + c.strip_h);
                    const strip_box = Box{ .left = 0, .top = @intCast(y0), .right = @intCast(c.w), .bottom = @intCast(y1) };
                    raster.rasterize(.{ .im = c.im }, c.list, &.{strip_box}, true, c.res);
                }
            }.f;
            surface.dispatchParallel(chunks, &sctx, work);
        } else {
            raster.rasterize(.{ .im = dst.image }, list, &.{full_box}, true, res);
        }
        return dst.image.isSolid();
    }

    pub fn submitLayeredScroll(
        r: *Renderer,
        reported: u32,
        base_key: u64,
        base_dirty: []const Box,
        scroll_info: ScrollSurfaceInfo,
        chrome: []const LayerSlice,
        dock_shadow: ?LayerSlice,
        dock_lens: ?LensSpec,
        dock_chrome: ?LayerSlice,
        header: ?LensSpec,
        backdrop_valid: bool,
    ) !bool {
        if (!r.canCompositeLayers()) return false;
        if (!r.hasBackdropImage() or !r.compositor.scroll.hasRing()) return false;
        const view = scroll_info.view;
        if (scroll_info.ring_h != r.compositor.scroll.height() or view.empty() or
            @as(i64, view.bottom) - view.top > r.compositor.scroll.height() or
            @as(i64, view.right) - view.left != r.compositor.scroll.width()) return false;
        if (scroll_info.shell) |q| {
            if (scroll_info.uniform or !std.meta.eql(view.intersect(q.box), view)) return false;
        }
        if (chrome.len > max_chrome_layers) return false;

        const t0 = surface.nowNs();
        const ar = surface.Pool.init();
        defer ar.deinit();

        const entering = r.compositor.mode != .scroll or r.compositor.base_state != .scroll_prefix;
        var chrome_solids: [max_chrome_layers]?Pixel = @splat(null);
        var chrome_rendered: [max_chrome_layers]bool = @splat(false);
        var shadow_rendered = false;
        var shadow_solid: ?Pixel = null;
        var lens_rendered = false;
        var lens_solid: ?Pixel = null;
        var dock_chrome_rendered = false;
        var dock_chrome_solid: ?Pixel = null;
        var header_rendered = false;
        var header_solid: ?Pixel = null;

        for (chrome, 0..) |ch, idx| {
            if (ch.list) |lst| {
                chrome_solids[idx] = try r.rasterLayerSwap(&r.compositor.chrome[idx], lst, null);
                chrome_rendered[idx] = true;
            }
        }
        if (dock_shadow) |ds| {
            if (ds.list) |lst| {
                shadow_solid = try r.rasterLayerSwap(&r.compositor.dock_shadow, lst, null);
                shadow_rendered = true;
            }
        }
        if (dock_lens) |*dl| {
            if (dl.list) |lst| {
                try r.updateLensSlot(dl, scroll_info, &.{});
                lens_solid = try r.rasterLayerSwap(&r.compositor.dock_lens, lst, null);
                lens_rendered = true;
            }
        }
        if (dock_chrome) |dc| {
            if (dc.list) |lst| {
                dock_chrome_solid = try r.rasterLayerSwap(&r.compositor.dock_chrome, lst, null);
                dock_chrome_rendered = true;
            }
        }
        if (header) |*spec| {
            if (spec.list) |lst| {
                if (!spec.flat) try r.updateLensSlot(spec, scroll_info, &.{});
                header_solid = try r.rasterLayerSwap(&r.compositor.header, lst, null);
                header_rendered = true;
            }
        }

        const scale = surface.layerScale(r.layer);
        const flipped = surface.layerFlipped(r.layer);
        const win_h = r.backend.target.height;

        surface.Transaction.begin();
        errdefer surface.Transaction.commit();

        if (entering or base_dirty.len > 0) {
            try r.base_grid.ensureMountedInTransaction(r.layer, scale, win_h, flipped);
        }
        if (r.fg_active) {
            r.fg_grid.clearToEmptyInTransaction(&r.surface_pool);
            r.fg_active = false;
        }
        r.compositor.scroll_patch.hide();
        r.compositor.overlay.hide();
        r.compositor.panel.hide();
        r.compositor.overlay_rows.hide();
        r.compositor.tooltip.hide();

        try r.compositor.scroll.presentInShell(r.layer, scroll_info.view, scroll_info.shell, scroll_info.ring_y, scroll_info.uniform, scale, win_h, flipped);

        for (0..max_chrome_layers) |idx| {
            if (idx < chrome.len and !chrome[idx].box.empty()) {
                const ch = chrome[idx];
                if (chrome_rendered[idx]) {
                    try r.compositor.chrome[idx].presentBackGeom(r.layer, ch.z_pos, ch.box, ch.pose, ch.content_key, ch.geom_key, scale, win_h, flipped, chrome_solids[idx], &r.surface_pool);
                } else {
                    r.compositor.chrome[idx].presentCached(ch.box, ch.pose, scale, win_h, flipped, &r.surface_pool);
                }
            } else {
                r.compositor.chrome[idx].hide();
            }
        }
        if (dock_shadow) |ds| {
            if (shadow_rendered) {
                try r.compositor.dock_shadow.presentBackGeom(r.layer, 19.0, ds.box, .{}, ds.content_key, ds.geom_key, scale, win_h, flipped, shadow_solid, &r.surface_pool);
            } else {
                r.compositor.dock_shadow.presentCached(ds.box, .{}, scale, win_h, flipped, &r.surface_pool);
            }
        } else r.compositor.dock_shadow.hide();

        if (dock_lens) |dl| {
            if (lens_rendered) {
                try r.compositor.dock_lens.presentBackGeom(r.layer, 20.0, dl.box, .{}, dl.content_key, dl.geom_key, scale, win_h, flipped, lens_solid, &r.surface_pool);
            } else {
                r.compositor.dock_lens.presentCached(dl.box, .{}, scale, win_h, flipped, &r.surface_pool);
            }
        } else r.compositor.dock_lens.hide();

        if (dock_chrome) |dc| {
            if (dock_chrome_rendered) {
                try r.compositor.dock_chrome.presentBackGeom(r.layer, 25.0, dc.box, .{}, dc.content_key, dc.geom_key, scale, win_h, flipped, dock_chrome_solid, &r.surface_pool);
            } else {
                r.compositor.dock_chrome.presentCached(dc.box, .{}, scale, win_h, flipped, &r.surface_pool);
            }
        } else r.compositor.dock_chrome.hide();

        if (header) |spec| {
            if (header_rendered) {
                try r.compositor.header.presentBackGeom(r.layer, 26.0, spec.box, .{}, spec.content_key, 0, scale, win_h, flipped, header_solid, &r.surface_pool);
            } else {
                r.compositor.header.presentCached(spec.box, .{}, scale, win_h, flipped, &r.surface_pool);
            }
        } else r.compositor.header.hide();

        surface.Transaction.commit();

        const elapsed = surface.nowNs() -| t0;
        r.current.mode = reported;
        r.current.gpu_ns = @max(@as(u64, 1), elapsed);
        r.stats = r.current;
        r.cb = null;
        r.backend.target.recording = false;
        r.compositor.mode = .scroll;
        r.compositor.base_state = .scroll_prefix;
        r.compositor.base_key = base_key;
        r.shared_scroll = true;
        r.valid_backdrop = backdrop_valid;
        r.valid_surface = true;
        r.present_deferred = false;
        r.present_whole = false;
        r.pending_count = 0;
        r.measured = null;
        r.submission_id +%= 1;
        r.queue_submissions +%= 1;
        return true;
    }

    pub fn supportsScrollOverlay(_: ScrollAtlas, list: *const List, lens: ?*const LensSpec) bool {
        if (list.width == 0 or list.height == 0) return false;
        if (lens) |spec| {
            if (spec.bk.width == 0 or spec.bk.height == 0) return false;
        }
        return true;
    }

    pub fn presentScrollOverlay(
        r: *Renderer,
        _: std.mem.Allocator,
        _: ScrollAtlas,
        tooltip: bool,
        box: Box,
        pose: LayerPose,
        geom: u64,
        base: u64,
        list: *const List,
        spec: *const LensSpec,
    ) !bool {
        const c = &r.compositor;
        if (!r.shared_scroll or !r.retainsChatBase() or !c.scroll.visible or !c.scroll.hasRing()) return false;
        const ar = surface.Pool.init();
        defer ar.deinit();

        const scale = surface.layerScale(r.layer);
        const flipped = surface.layerFlipped(r.layer);
        const win_h = r.backend.target.height;

        // Build input stack key from scroll state + visible floating chrome under sampling_box.
        const bk = &spec.bk;
        const sampling_box = Box{ .left = bk.down.origin[0], .top = bk.down.origin[1], .right = bk.down.limit[0] + 1, .bottom = bk.down.limit[1] + 1 };
        const max_extra = max_chrome_layers + 8;
        var extra_swaps: [max_extra]*const tiles.LayerSwap = undefined;
        var extra_count: usize = 0;

        const addSwap = struct {
            fn f(swaps: *[max_extra]*const tiles.LayerSwap, count: *usize, sw: *const tiles.LayerSwap, sbox: Box) void {
                if (!sw.visible or sw.frame_box.intersect(sbox).empty() or count.* >= max_extra) return;
                var pos = count.*;
                while (pos > 0 and swaps[pos - 1].z > sw.z) : (pos -= 1) swaps[pos] = swaps[pos - 1];
                swaps[pos] = sw;
                count.* += 1;
            }
        }.f;

        addSwap(&extra_swaps, &extra_count, &c.dock_shadow, sampling_box);
        addSwap(&extra_swaps, &extra_count, &c.dock_lens, sampling_box);
        addSwap(&extra_swaps, &extra_count, &c.dock_chrome, sampling_box);
        for (&c.chrome) |*ch| addSwap(&extra_swaps, &extra_count, ch, sampling_box);
        addSwap(&extra_swaps, &extra_count, &c.header, sampling_box);
        if (tooltip) {
            for (c.panel.parts[0..c.panel.count]) |*p| addSwap(&extra_swaps, &extra_count, p, sampling_box);
            addSwap(&extra_swaps, &extra_count, &c.overlay_rows, sampling_box);
        }

        const surface_key = if (r.resources.textures.get(r.resources.scroll)) |entry|
            std.hash.Wyhash.hash(r.resources.scroll, std.mem.asBytes(&entry.revision))
        else
            base;
        var digest = std.hash.Wyhash.init(c.base_key);
        digest.update(std.mem.asBytes(&surface_key));
        digest.update(std.mem.asBytes(&c.scroll.ring_y));
        for (extra_swaps[0..extra_count]) |sw| {
            digest.update(std.mem.asBytes(&sw.frame_box));
            digest.update(std.mem.asBytes(&sw.content_key));
            digest.update(std.mem.asBytes(&sw.geom_key));
        }
        const stack_key = digest.final();

        if (!tooltip) c.panel.resize(1, &r.surface_pool);
        const swap = if (tooltip) &c.tooltip else &c.panel.parts[0];
        const same_geom = swap.geom_key == geom and swap.content_key != 0 and std.meta.eql(swap.frame_box, box);
        if (same_geom and (!pose.isIdentity() or swap.input_key == stack_key)) {
            swap.presentCached(box, pose, scale, win_h, flipped, &r.surface_pool);
            return true;
        }

        // Lock visible extra layers above the ring so the popover glass refracts them too.
        var locked_layers: [max_extra]GridPixelSource.LockedLayer = undefined;
        var locked_count: usize = 0;
        defer for (locked_layers[0..locked_count]) |l| if (l.map) |m| m.unlock();
        for (extra_swaps[0..extra_count]) |sw| {
            if (sw.is_solid) {
                locked_layers[locked_count] = .{ .box = sw.frame_box, .solid = sw.solid_color };
                locked_count += 1;
            } else if (sw.frontSurface()) |surf| {
                if (surface.Map.lock(surf, true)) |m| {
                    locked_layers[locked_count] = .{ .box = sw.frame_box, .map = m };
                    locked_count += 1;
                }
            }
        }

        // Compute blurred backdrop into a temporary sample for this popover/tooltip.
        const info = ScrollSurfaceInfo{
            .view = c.scroll.view,
            .ring_h = c.scroll.height(),
            .ring_y = c.scroll.ring_y,
            .uniform = c.scroll.uniform,
            .shell = c.scroll.shell,
            .dirty_pixels = false,
        };
        var overlay_sample = Sample{};
        defer overlay_sample.reset();
        _ = try overlay_sample.fit(bk.width, bk.height);
        {
            const region = SampleRegion.compute(bk, null);
            var base_guard = tiles.TileGrid.LockGuard.acquireRegion(&r.base_grid, region.input);
            defer base_guard.release();
            var scroll_guard = acquireScrollRegion(&r.compositor.scroll.grid, region.input, info);
            defer if (scroll_guard) |*sg| sg.release();
            const src = GridPixelSource{
                .base = &base_guard,
                .scroll = if (scroll_guard) |*sg| sg else null,
                .scroll_view = info.view,
                .scroll_ring_y = info.ring_y,
                .scroll_ring_h = info.ring_h,
                .scroll_uniform = info.uniform,
                .scroll_shell = info.shell,
                .extra_layers = locked_layers[0..locked_count],
            };
            try r.computeBlurFast(&src, overlay_sample.image(), bk, region);
        }

        const solid = try r.rasterLayerSwap(swap, list, &overlay_sample);
        const key = geom ^ (stack_key *% 0x9e3779b97f4a7c15);
        try swap.presentBackGeom(r.layer, if (tooltip) 31.0 else 30.0, box, pose, key, geom, scale, win_h, flipped, solid, &r.surface_pool);
        swap.input_key = stack_key;
        return true;
    }

    pub fn presentOverlayRows(r: *Renderer, _: ScrollAtlas, box: Box, pose: LayerPose, key: u64, list: *const List) !bool {
        const rows = &r.compositor.overlay_rows;
        const scale = surface.layerScale(r.layer);
        const flipped = surface.layerFlipped(r.layer);
        const win_h = r.backend.target.height;
        if (rows.content_key == key and key != 0 and std.meta.eql(rows.frame_box, box)) {
            rows.presentCached(box, pose, scale, win_h, flipped, &r.surface_pool);
            return true;
        }
        const solid = try r.rasterLayerSwap(rows, list, null);
        try rows.presentBackGeom(r.layer, 30.5, box, pose, key, 0, scale, win_h, flipped, solid, &r.surface_pool);
        return true;
    }

    pub fn closeOverlayRows(r: *Renderer) void {
        if (r.compositor.overlay_rows.hasSurface()) r.compositor.overlay_rows.deinit(&r.surface_pool);
    }

    pub fn closeScrollTooltip(r: *Renderer) void {
        if (r.compositor.tooltip.hasSurface()) r.compositor.tooltip.deinit(&r.surface_pool);
    }

    pub fn closeScrollOverlay(r: *Renderer) bool {
        if (!r.isScrollLayerActive() or (r.compositor.panel.count == 0 and !r.compositor.overlay_rows.hasSurface() and !r.compositor.tooltip.hasSurface())) return false;
        surface.Transaction.begin();
        defer surface.Transaction.commit();
        r.compositor.panel.resize(0, &r.surface_pool);
        r.closeOverlayRows();
        r.closeScrollTooltip();
        return true;
    }

    pub fn submitLayeredOverlay(
        r: *Renderer,
        reported: u32,
        base_key: u64,
        base_already_on_screen: bool,
        base_dirty: []const Box,
        base_replay: ?*const List,
        base_patch: ?LayerSlice,
        base_sprite: ?LayerSlice,
        overlay_box: Box,
        overlay_pose: LayerPose,
        overlay_geom_key: u64,
        overlay_sample_key: u64,
        overlay_list: ?*const List,
        lens: ?LensSpec,
        backdrop_valid: bool,
    ) !bool {
        if (!r.canCompositeLayers() or overlay_box.empty()) return false;
        const t0 = surface.nowNs();
        const ar = surface.Pool.init();
        defer ar.deinit();

        const from_scroll = r.compositor.mode == .scroll or r.compositor.base_state == .scroll_prefix;
        const entering = r.compositor.mode != .overlay or r.compositor.base_state != .full_workbench;
        const use_patch = !from_scroll and !entering and base_patch != null;
        const use_sprite = use_patch and base_sprite != null;
        const hide_old_patch = !use_patch and (r.compositor.chrome[0].visible or r.compositor.chrome[1].visible);
        const hide_old_sprite = use_patch and !use_sprite and r.compositor.chrome[1].visible;
        const full_seed = from_scroll or !base_already_on_screen;
        const need_base = !use_patch and (full_seed or base_dirty.len > 0);
        const need_patch_render = use_patch and base_patch.?.list != null;
        const need_sprite_render = use_sprite and base_sprite.?.list != null;
        const need_overlay = overlay_list != null;

        if (!r.hasBackdropImage()) {
            if (full_seed or use_patch or !r.isOverlayLayerActive() or hide_old_patch) return false;
            if (need_base != (base_replay != null)) return false;
        }

        const scale = surface.layerScale(r.layer);
        const flipped = surface.layerFlipped(r.layer);
        const win_h = r.backend.target.height;

        var patch_solid: ?Pixel = null;
        var sprite_solid: ?Pixel = null;
        var overlay_solid: ?Pixel = null;

        if (need_patch_render) {
            patch_solid = try r.rasterLayerSwap(&r.compositor.chrome[0], base_patch.?.list.?, null);
        }
        if (need_sprite_render) {
            sprite_solid = try r.rasterLayerSwap(&r.compositor.chrome[1], base_sprite.?.list.?, null);
        }
        if (need_overlay) {
            if (lens) |*dl| try r.updateLensSlot(dl, null, &.{});
            overlay_solid = try r.rasterLayerSwap(&r.compositor.overlay, overlay_list.?, null);
        }

        surface.Transaction.begin();
        errdefer surface.Transaction.commit();

        if (need_base) {
            if (base_replay) |lst| {
                const areas = if (full_seed) &[_]Box{r.full()} else try r.dirty(base_dirty, r.full());
                try r.renderListToGrid(&r.base_grid, lst, areas, .patch, null, r.layer, scale, win_h, flipped, true);
            } else {
                try r.base_grid.ensureMountedInTransaction(r.layer, scale, win_h, flipped);
            }
        }
        if (r.fg_active) {
            r.fg_grid.clearToEmptyInTransaction(&r.surface_pool);
            r.fg_active = false;
        }
        if (from_scroll) {
            r.compositor.hideScrollLayers();
        } else if (hide_old_patch) {
            r.compositor.chrome[0].hide();
            r.compositor.chrome[1].hide();
        }

        if (use_patch) {
            const bp = base_patch.?;
            if (need_patch_render) {
                try r.compositor.chrome[0].presentBackGeom(r.layer, 25.0, bp.box, bp.pose, bp.content_key, bp.geom_key, scale, win_h, flipped, patch_solid, &r.surface_pool);
            } else {
                r.compositor.chrome[0].presentCached(bp.box, bp.pose, scale, win_h, flipped, &r.surface_pool);
            }
        }
        if (use_sprite) {
            const bs = base_sprite.?;
            if (need_sprite_render) {
                try r.compositor.chrome[1].presentBackGeom(r.layer, 26.0, bs.box, bs.pose, bs.content_key, bs.geom_key, scale, win_h, flipped, sprite_solid, &r.surface_pool);
            } else {
                r.compositor.chrome[1].presentCached(bs.box, bs.pose, scale, win_h, flipped, &r.surface_pool);
            }
        } else if (hide_old_sprite) {
            r.compositor.chrome[1].hide();
        }
        if (need_overlay) {
            const key = overlay_geom_key ^ (overlay_sample_key *% 0x9e3779b97f4a7c15);
            try r.compositor.overlay.presentBackGeom(r.layer, 30.0, overlay_box, overlay_pose, key, overlay_geom_key, scale, win_h, flipped, overlay_solid, &r.surface_pool);
            r.compositor.overlay_geom_key = overlay_geom_key;
            r.compositor.overlay_sample_key = overlay_sample_key;
        } else {
            r.compositor.overlay.presentCached(overlay_box, overlay_pose, scale, win_h, flipped, &r.surface_pool);
        }

        surface.Transaction.commit();

        const elapsed = surface.nowNs() -| t0;
        r.current.mode = reported;
        r.current.gpu_ns = @max(@as(u64, 1), elapsed);
        r.stats = r.current;
        r.cb = null;
        r.backend.target.recording = false;
        r.compositor.mode = .overlay;
        r.compositor.base_state = .full_workbench;
        r.compositor.base_key = base_key;
        r.valid_backdrop = backdrop_valid and r.hasBackdropImage();
        r.valid_surface = true;
        r.present_deferred = false;
        r.present_whole = false;
        r.pending_count = 0;
        r.measured = null;
        r.submission_id +%= 1;
        r.queue_submissions +%= 1;
        return true;
    }

    pub fn dismissLayeredOverlay(r: *Renderer, reported: u32, _: []const Box, backdrop_valid: bool) !bool {
        if (!r.isOverlayLayerActive() or !r.canCompositeLayers()) return false;
        const t0 = surface.nowNs();
        const ar = surface.Pool.init();
        defer ar.deinit();

        const scale = surface.layerScale(r.layer);
        const flipped = surface.layerFlipped(r.layer);
        const win_h = r.backend.target.height;

        surface.Transaction.begin();
        try r.base_grid.ensureMountedInTransaction(r.layer, scale, win_h, flipped);
        r.compositor.chrome[0].hide();
        r.compositor.chrome[1].hide();
        r.compositor.overlay.hide();
        r.compositor.panel.hide();
        r.compositor.overlay_rows.hide();
        r.compositor.tooltip.hide();
        r.compositor.mode = .none;
        surface.Transaction.commit();

        const elapsed = surface.nowNs() -| t0;
        r.current.mode = reported;
        r.current.gpu_ns = @max(@as(u64, 1), elapsed);
        r.stats = r.current;
        r.cb = null;
        r.backend.target.recording = false;
        r.valid_backdrop = backdrop_valid;
        r.valid_surface = true;
        r.present_deferred = false;
        r.present_whole = false;
        r.measured = null;
        r.submission_id +%= 1;
        r.queue_submissions +%= 1;
        return true;
    }

    // ── Readback (for tests & pixel-parity checks) ───────────────────────────

    pub fn readback(r: *Renderer, out: []u8, stride: usize) !void {
        if (r.cb != null or !r.valid_surface or r.pending_count != 0) return error.InvalidReadback;
        const w = r.backend.target.width;
        const h = r.backend.target.height;
        const row_bytes = @as(usize, w) * 4;
        if (w == 0 or h == 0 or stride < row_bytes or out.len < row_bytes or h - 1 > (out.len - row_bytes) / stride) {
            return error.InvalidReadback;
        }
        var base_guard = tiles.TileGrid.LockGuard.acquire(&r.base_grid);
        defer base_guard.release();
        var fg_guard: ?tiles.TileGrid.LockGuard = if (r.fg_active) tiles.TileGrid.LockGuard.acquire(&r.fg_grid) else null;
        defer if (fg_guard) |*fg| fg.release();

        const src = GridPixelSource{
            .base = &base_guard,
            .fg = if (fg_guard) |*fg| fg else null,
        };
        for (0..h) |y| {
            const dst: [*]Pixel = @ptrCast(@alignCast(out[y * stride ..].ptr));
            for (0..w) |x| {
                dst[x] = GridPixelSource.read(&src, @intCast(x), @intCast(y));
            }
        }
    }
};

// ── Unit Tests ───────────────────────────────────────────────────────────────

test "scratch sweep preserves visible backdrop samples until stale or hidden" {
    const t = std.testing;
    const r = try Renderer.open(null, 128, 96, 2);
    defer r.close();
    try r.reserveSamples(2);
    for (r.samples.items, 0..) |*s, i| {
        _ = try s.fit(8, 8);
        s.key = i + 1;
    }
    r.resources.frame = 60;
    r.touchSample(0);
    r.trimIdle(30, true);
    try t.expectEqual(@as(?u64, 1), r.samples.items[0].key);
    try t.expectEqual(64, r.samples.items[0].pixels.len);
    try t.expect(r.samples.items[1].key == null and r.samples.items[1].pixels.len == 0);
    r.reclaimBackground();
    try t.expect(r.samples.items[0].key == null and r.samples.items[0].pixels.len == 0);
}

test "tiled renderer runs full DrawList, frozen overlay, glass blur, readback, and reclaim" {
    const t = std.testing;
    const r = try Renderer.open(null, 512, 384, 2.0);
    defer r.close();

    // Build a prefix scene: solid dark blue background + red rounded card in tile (0,0)
    var pre_insts = std.mem.zeroes([2]Instance);
    pre_insts[0].rect = .{ 0, 0, 512, 384 };
    pre_insts[0].color = .{ 0.05, 0.10, 0.20, 1.0 };
    pre_insts[0].params = .{ 0, 0, 0, 1 };
    pre_insts[0].transform1[3] = 3;
    pre_insts[1].rect = .{ 32, 32, 160, 120 };
    pre_insts[1].radii = .{ 12, 12, 12, 12 };
    pre_insts[1].color = .{ 0.9, 0.2, 0.2, 1.0 };
    pre_insts[1].params = .{ 0, 0, 0, 1 };
    pre_insts[1].transform1[3] = 3;

    var pre_batch = std.mem.zeroes(Batch);
    pre_batch.start = 0;
    pre_batch.count = 2;
    pre_batch.scissor = Box.full(512, 384);
    pre_batch.bounds = Box.full(512, 384);
    var pre_list = std.mem.zeroes(List);
    pre_list.width = 512;
    pre_list.height = 384;
    pre_list.clear_rgba = .{ 0, 0, 0, 1 };
    pre_list.instances = @ptrCast(&pre_insts);
    pre_list.instance_count = 2;
    pre_list.batches = @ptrCast(&pre_batch);
    pre_list.batch_count = 1;

    // Build a suffix scene: semi-transparent green badge in tile (0,0)
    var suf_inst = std.mem.zeroes(Instance);
    suf_inst.rect = .{ 60, 60, 80, 60 };
    suf_inst.color = .{ 0.0, 1.0, 0.0, 0.5 };
    suf_inst.params = .{ 0, 0, 0, 1 };
    suf_inst.transform1[3] = 3;
    var suf_batch = std.mem.zeroes(Batch);
    suf_batch.start = 0;
    suf_batch.count = 1;
    suf_batch.scissor = Box.full(512, 384);
    suf_batch.bounds = .{ .left = 60, .top = 60, .right = 140, .bottom = 120 };
    var suf_list = std.mem.zeroes(List);
    suf_list.width = 512;
    suf_list.height = 384;
    suf_list.clear_rgba = .{ 0, 0, 0, 0 };
    suf_list.instances = @ptrCast(&suf_inst);
    suf_list.instance_count = 1;
    suf_list.batches = @ptrCast(&suf_batch);
    suf_list.batch_count = 1;

    try r.begin();
    try r.submitFrame(2, &pre_list, &suf_list, &.{Box.full(512, 384)}, false);
    try t.expect(r.gpuTime(true) >= 1);
    try t.expect(r.valid_backdrop and r.valid_surface);
    // Only 1 tile of base_grid + 1 tile of fg_grid should hold IOSurfaces; rest are 0-byte solid/empty!
    try t.expectEqual(@as(usize, 256 * 256 * 4), r.base_grid.surfaceBytes());
    try t.expectEqual(@as(usize, 256 * 256 * 4), r.fg_grid.surfaceBytes());

    var out: [512 * 384 * 4]u8 = undefined;
    try r.readback(&out, 512 * 4);
    // Check solid background pixel at (400, 300)
    const bg_off = (300 * 512 + 400) * 4;
    try t.expectEqual(@as(u8, 255), out[bg_off + 3]);
    try t.expect(out[bg_off + 0] >= 50 and out[bg_off + 0] <= 52); // B ~ 0.20 * 255
    // Check blended green over red at (100, 90)
    const fg_off = (90 * 512 + 100) * 4;
    try t.expect(out[fg_off + 1] >= 150); // G blended
    try t.expect(out[fg_off + 2] >= 110 and out[fg_off + 2] <= 120); // R halved

    // Mode 3 partial frozen update: clear suffix inside (60..140, 60..120) -> restores red card!
    var empty_suf = suf_list;
    empty_suf.batch_count = 0;
    empty_suf.instance_count = 0;
    try r.begin();
    try r.submitFrozen(3, &empty_suf, &.{.{ .left = 60, .top = 60, .right = 140, .bottom = 120 }}, true, false, false);
    // fg_grid should collapse back to 0 bytes!
    try t.expectEqual(@as(usize, 0), r.fg_grid.surfaceBytes());
    try r.readback(&out, 512 * 4);
    try t.expect(out[fg_off + 2] >= 228 and out[fg_off + 2] <= 231); // Full red restored!

    // Background reclaim drops all surfaces cleanly.
    r.reclaimBackground();
    try t.expectEqual(@as(usize, 0), r.base_grid.surfaceBytes());
    try t.expectEqual(@as(usize, 0), r.fg_grid.surfaceBytes());
    try t.expectEqual(@as(usize, 0), r.surface_pool.count);
}

test "mode 1 full-scene submission invalidates frozen backdrop so subsequent tab switches recapture cleanly" {
    const t = std.testing;
    const ar = surface.Pool.init();
    defer ar.deinit();

    // Test both headless tiled mode and live native CoreAnimation layer-tree mode.
    const root = try surface.makeTypedLayer("CALayer");
    defer surface.objc_release(root);
    send(void, root, "setBounds:", .{surface.CGRect{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 256, .height = 256 } }});
    send(void, root, "setGeometryFlipped:", .{true});

    const surfaces = [_]?zui.Surface{ null, .{ .window = root.?, .display = root.? } };
    for (surfaces) |surf| {
        const r = try Renderer.open(surf, 256, 256, 1.0);
        defer r.close();

        var inst = std.mem.zeroes(Instance);
        inst.rect = .{ 0, 0, 256, 256 };
        inst.color = .{ 0.1, 0.2, 0.3, 1.0 };
        inst.params = .{ 0, 0, 0, 1 };
        inst.transform1[3] = 3;
        var batch = std.mem.zeroes(Batch);
        batch.start = 0;
        batch.count = 1;
        batch.scissor = Box.full(256, 256);
        batch.bounds = Box.full(256, 256);
        var list = std.mem.zeroes(List);
        list.width = 256;
        list.height = 256;
        list.clear_rgba = .{ 0, 0, 0, 1 };
        list.instances = @ptrCast(&inst);
        list.instance_count = 1;
        list.batches = @ptrCast(&batch);
        list.batch_count = 1;

        // Frame 1: mode 2 establishes frozen prefix in base + suffix in fg.
        try r.begin();
        try r.submitFrame(2, &list, &list, &.{Box.full(256, 256)}, surf != null);
        try t.expect(r.hasBackdropImage());
        try t.expect(r.valid_backdrop);

        // Frame 2: mode 1 (submitPartialDirect) overwrites base with full scene (e.g. changing
        // glass transparency slider inside Settings) and hides fg. `needsPrefixReset()` MUST
        // become true so returning to frozen mode resets `base` to the clean prefix!
        try r.begin();
        try r.submitPartialDirect(1, &list, &.{Box.full(256, 256)}, surf != null, true);
        try t.expect(r.hasBackdropImage());
        try t.expect(!r.valid_backdrop);
        try t.expect(r.needsPrefixReset());
        try t.expect(!r.fg_active);

        // Repairing backdrop clears `needsPrefixReset()`.
        try r.begin();
        try r.repairBackdrop(&list, &.{Box.full(256, 256)});
        try t.expect(r.valid_backdrop);
        try t.expect(!r.needsPrefixReset());
        r.abandon();

        if (surf != null) {
            r.direct_window = true;
            try t.expect(r.canShareScrollBase());
            try t.expect(!r.canCompositeLayers());
            const previous = r.submission_id;
            try r.begin();
            try r.submitLayerFrame(3, &list, &list, true);
            try t.expectEqual(previous + 1, r.submission_id);
            try t.expectEqual(@as(u32, 3), r.stats.mode);
            try t.expect(r.valid_backdrop and r.fg_active and !r.needsPrefixReset());
            try t.expect(r.native_base.active.items.len != 0 and r.native_fg.active.items.len != 0);
        }
    }
}

test "native glyph runs survive atlas appends and invalidate on writes or replacement" {
    const t = std.testing;
    const ar = surface.Pool.init();
    defer ar.deinit();
    const root = try surface.makeTypedLayer("CALayer");
    defer surface.objc_release(root);
    const r = try Renderer.open(.{ .window = root.?, .display = root.? }, 64, 64, 1);
    defer r.close();
    const check = struct {
        fn submit(renderer: *Renderer, list: *const List, hit: bool) !void {
            try renderer.begin();
            try renderer.submitFrame(0, list, null, &.{}, true);
            try std.testing.expectEqual(@as(u32, @intFromBool(hit)), renderer.text_cache.frame_hits);
            try std.testing.expectEqual(@as(u32, @intFromBool(!hit)), renderer.text_cache.frame_misses);
        }
    }.submit;

    var glyphs = std.mem.zeroes([2]Instance);
    for (&glyphs, 0..) |*g, i| {
        g.rect = .{ if (i == 0) 4 else 10, 4, 4, 4 };
        g.uv = .{ 0, 0, 0.5, 0.5 };
        g.color = @splat(1);
        g.inner[0] = 1;
        g.params = .{ if (i == 0) 2 else 3, 0, 0, 1 };
        g.transform1[3] = 3;
    }
    var batch = std.mem.zeroes(Batch);
    batch.count = 1;
    batch.scissor = Box.full(64, 64);
    batch.bounds = batch.scissor;
    var list = std.mem.zeroes(List);
    list.width = 64;
    list.height = 64;
    list.instances = @ptrCast(&glyphs);
    list.instance_count = 2;
    list.batches = @ptrCast(&batch);
    list.batch_count = 1;

    const full = UploadRect{ .x = 0, .y = 0, .w = 8, .h = 8 };
    const fresh = UploadRect{ .x = 6, .y = 6, .w = 1, .h = 1 };
    const overwrite = UploadRect{ .x = 1, .y = 1, .w = 1, .h = 1 };
    var mask: [64]u8 = @splat(0);
    mask[9] = 255;
    list.mask_atlas = try r.uploadGlyphAtlas(0, 8, 8, 0, full, &mask, 8);
    try check(r, &list, false);
    const layer = r.native_base.active.items[0].layer;
    list.mask_atlas = try r.uploadGlyphAtlas(list.mask_atlas, 8, 8, 0, fresh, &.{127}, 1);
    try t.expectEqual(@as(u8, 127), r.resources.textures.get(list.mask_atlas).?.data[54]);
    try check(r, &list, true);
    const rgba: [256]u8 = @splat(0);
    list.color_atlas = try r.uploadGlyphAtlas(0, 8, 8, 2, full, &rgba, 32);
    try check(r, &list, true);
    try t.expectEqual(layer, r.native_base.active.items[0].layer);
    _ = try r.tryUploadShared(list.mask_atlas, 8, 8, 0, overwrite, &.{0}, 1);
    try check(r, &list, false);
    try r.resources.drop(list.mask_atlas);
    list.mask_atlas = try r.uploadGlyphAtlas(0, 8, 8, 0, full, &mask, 8);
    try check(r, &list, false);

    // The same run can contain both an ordinary glyph and an emoji.
    batch.count = 2;
    try check(r, &list, false);
    list.color_atlas = try r.uploadGlyphAtlas(list.color_atlas, 8, 8, 2, fresh, &.{ 1, 2, 3, 4 }, 4);
    try check(r, &list, true);
    _ = try r.uploadImage(list.color_atlas, 8, 8, 2, overwrite, &.{ 0, 0, 0, 255 }, 4);
    try check(r, &list, false);

    // The shared atlas keeps the same texel coordinates across growth.
    // Both the texture handles and the normalized coordinates change.
    const shared = struct {
        fn bind(renderer: *Renderer, w: u32, h: u32, bpp: u32, identity: ?u64) !u64 {
            const storage = try AtlasStorage.create(w * h * bpp, identity);
            defer storage.release();
            @memset(storage.pixels, 255);
            return renderer.bindGlyphAtlas(storage, w, h, bpp);
        }
    }.bind;
    list.mask_atlas = try shared(r, 8, 8, 1, null);
    list.color_atlas = try shared(r, 8, 8, 4, null);
    try check(r, &list, false);
    const mixed = r.native_base.active.items[0].contents_surf;
    list.mask_atlas = try shared(r, 8, 16, 1, list.mask_atlas);
    list.color_atlas = try shared(r, 16, 8, 4, list.color_atlas);
    glyphs[0].uv[3] = 0.25;
    glyphs[1].uv[2] = 0.25;
    try check(r, &list, true);
    try t.expectEqual(mixed, r.native_base.active.items[0].contents_surf);
    // A different slot or a new atlas with identical dimensions is a miss.
    glyphs[0].uv = .{ 0, 0.5, 0.5, 0.75 };
    try check(r, &list, false);
    list.color_atlas = try shared(r, 16, 8, 4, null);
    try check(r, &list, false);
}

test "native theme transition animates detached backgrounds without allocating window-sized surfaces" {
    const t = std.testing;
    const ar = surface.Pool.init();
    defer ar.deinit();
    const root = try surface.makeTypedLayer("CALayer");
    defer surface.objc_release(root);
    send(void, root, "setContentsScale:", .{@as(f64, 2)});
    const r = try Renderer.open(.{ .window = root.?, .display = root.? }, 2560, 1440, 2);
    defer r.close();
    try r.begin();
    var list = std.mem.zeroes(List);
    list.width = 2560;
    list.height = 1440;
    list.clear_rgba = .{ 1, 1, 1, 1 };
    const old = try r.drawThemeBackdrop(1, &list);
    list.clear_rgba = .{ 0, 0, 0, 1 };
    const new = try r.drawThemeBackdrop(2, &list);
    const src = r.makeNativeLookup().texture(old);
    const dst = r.makeNativeLookup().texture(new);
    try t.expect(src.view.empty() and dst.view.empty());
    try t.expect(src.theme_layer != null and dst.theme_layer != null);
    try t.expect(surface.get(src.theme_layer, "superlayer") == null);

    var inst = std.mem.zeroes(Instance);
    inst.rect = .{ 0, 0, 2560, 1440 };
    inst.params = .{ 6, 0, 0, 1 };
    inst.transform1[3] = 3;
    var batch = std.mem.zeroes(Batch);
    batch.scissor = Box.full(2560, 1440);
    batch.bounds = batch.scissor;
    batch.count = 1;
    batch.effect_id = 3;
    batch.shader_textures = .{ new, old, 0, 0 };
    var uniforms = std.mem.zeroes(native.WaveUniforms);
    uniforms.origin = .{ 16, 680 };
    uniforms.radius = 1500;
    uniforms.ring_col = .{ 1, 0, 0, 0.3 };
    batch.uniform_len = @sizeOf(native.WaveUniforms);
    list.uniform_data = @ptrCast(&uniforms);
    list.uniform_data_len = batch.uniform_len;
    list.instances = @ptrCast(&inst);
    list.instance_count = 1;
    list.batches = @ptrCast(&batch);
    list.batch_count = 1;
    try r.submitFrame(0, &list, null, &.{}, true);
    try t.expectEqual(@as(usize, 0), r.image_cache.entries.count());
    const node = r.native_base.active.items[0];
    try t.expectEqual(node.aux_a, surface.get(src.theme_layer, "superlayer"));
    try t.expectEqual(node.aux_b, surface.get(dst.theme_layer, "superlayer"));
    const key = surface.string("theme.reveal");
    const animation = send(Obj, node.aux_c, "animationForKey:", .{key});
    try t.expect(animation != null);
    try t.expectApproxEqAbs(native.theme_wave_seconds, send(f64, animation, "duration", .{}), 1e-6);
    try r.begin();
    try r.submitFrame(0, &list, null, &.{}, true);
    try t.expectEqual(animation, send(Obj, node.aux_c, "animationForKey:", .{key}));
    try r.resources.drop(old);
    try r.resources.drop(new);
    try t.expectEqual(@as(usize, 0), r.resources.textures.count());
}

test "ca_surface, ca_raster, ca_tiles, and ca_native_scene suites are included in test-gpu" {
    std.testing.refAllDecls(surface);
    std.testing.refAllDecls(raster);
    std.testing.refAllDecls(tiles);
    std.testing.refAllDecls(native);
}

test "Core Animation raster glass refracts a stroke and preserves frost through the moving rim" {
    const r = try Renderer.open(null, 160, 80, 1);
    defer r.close();
    try @import("glass_test.zig").check(r);
}
