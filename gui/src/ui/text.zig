const std = @import("std");
const ft = @import("freetype");
const builtin = @import("builtin");
const scene = @import("scene.zig");
const R = scene.gpu.Renderer;
const A = std.mem.Allocator;
const num = scene.number;
const catalog = @import("font_catalog.zig");
const hb = @import("harfbuzz");
const unicode = @import("unicode");
const utf8 = @import("core").utf8;
const Family = catalog.Family;
pub const FontWeight = catalog.Weight;
pub const FontSpec = struct {
    px: f32 = 16,
    weight: FontWeight = .regular,
    mono: bool = false,
    italic: bool = false,
    tnum: bool = false,
    liga: bool = true,
};
const Key = struct { face: u16, glyph: u32, size_64: u32, synth: bool, oblique: bool, phase: u3 = 0 };
const Coverage = struct { base: u16, cp: u21, weight: FontWeight, italic: bool, mono: bool };
const CoverageEntry = struct { face: u16, glyph: u32 };
// CPU shape and layout caches keep a copy per glyph. Atlas coordinates fit
// in 16 bits even at maximum extent. GPU vertices still use the same floats.
pub const Glyph = struct { face_idx: u16, glyph_id: u32, rect: [4]u16, bearing: [2]f32, advance: f32, scale: f32, is_color: bool };

fn glyphRect(width: u32, height: u32) ![4]u16 {
    if (width > 16382 or height > 16382) return error.GlyphTooLarge;
    return .{ 0, 0, @intCast(width), @intCast(height) };
}
const Atlas = struct {
    const shared = @hasDecl(R, "bindGlyphAtlas");
    storage: if (shared) ?*R.GlyphStorage else void = if (shared) null else {},
    pixels: []u8 = &.{},
    width: u32 = 1024,
    height: u32 = 256,
    bpp: u32,
    x: u32 = 1,
    y: u32 = 1,
    shelf: u32 = 0,
    strip_x: u32 = 1,
    dirty_rects: [4]scene.gpu.UploadRect = undefined,
    dirty_count: u8 = 0,
    handle: u64 = 0,
    identity: ?u64 = null,
    replace: bool = false,
    fn addDirty(at: *Atlas, box: scene.gpu.UploadRect) void {
        if (at.replace or at.handle == 0) {
            at.dirty_rects[0] = .{ .x = 0, .y = 0, .w = at.width, .h = at.height };
            at.dirty_count = 1;
            return;
        }
        // Coalesce with an existing dirty rect only if bounding-box waste is small,
        // avoiding full-width uploads when glyph packing wraps to a new shelf.
        var best: ?usize = null;
        var best_waste: u64 = std.math.maxInt(u64);
        const box_area = @as(u64, box.w) * box.h;
        for (at.dirty_rects[0..at.dirty_count], 0..) |b, i| {
            const x0 = @min(b.x, box.x);
            const y0 = @min(b.y, box.y);
            const x1 = @max(b.x + b.w, box.x + box.w);
            const y1 = @max(b.y + b.h, box.y + box.h);
            const merged_area = @as(u64, x1 - x0) * (y1 - y0);
            const b_area = @as(u64, b.w) * b.h;
            const waste = merged_area -| (b_area + box_area);
            if (waste < best_waste) {
                best_waste = waste;
                best = i;
            }
        }
        if (best) |i| {
            if (best_waste <= 4096 or at.dirty_count == at.dirty_rects.len) {
                const b = &at.dirty_rects[i];
                const x0 = @min(b.x, box.x);
                const y0 = @min(b.y, box.y);
                const x1 = @max(b.x + b.w, box.x + box.w);
                const y1 = @max(b.y + b.h, box.y + box.h);
                b.* = .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
                return;
            }
        }
        at.dirty_rects[at.dirty_count] = box;
        at.dirty_count += 1;
    }
    fn releasePixels(at: *Atlas, a: A) void {
        if (shared) {
            if (at.storage) |storage| storage.release();
            at.storage = null;
        } else a.free(at.pixels);
        at.pixels = &.{};
    }

    fn reserve(at: *Atlas, a: A, w: u32, h: u32) ![2]u32 {
        if (w > 16382 or h > 16382) return error.GlyphTooLarge;
        var x = at.x;
        var y = at.y;
        var strip = at.strip_x;
        var shelf = at.shelf;
        var nw = at.width;
        var nh = at.height;
        if (x + w + 1 > nw) {
            y += shelf;
            shelf = 0;
            x = strip;
        }
        while (nw < x + w + 1 and nw < 16384) nw *= 2;
        // Each extra row is resident on the CPU and (outside CA) the GPU.
        // Double small atlases, then grow by at most 1/8 of the height limit.
        while (nh < y + h + 1 and nh < 16384) {
            const step = if (nh < 2048) nh else if (nh < 4096) @as(u32, 1024) else 2048;
            nh = @min(16384, nh + step);
        }
        if (nh < y + h + 1 or nw < x + w + 1) {
            // Existing glyphs retain their pixel coordinates when growth opens a new strip.
            strip = at.width + 1;
            x = strip;
            y = 1;
            shelf = 0;
            while (nw < x + w + 1 and nw < 16384) nw *= 2;
            if (nw < x + w + 1) return error.AtlasFull;
        }
        if (at.pixels.len == 0 or nw != at.width or nh != at.height) {
            const len = @as(usize, nw) * nh * at.bpp;
            const old_len = at.pixels.len;
            if (!shared and old_len != 0 and nw == at.width) {
                // Same stride. Keep the old prefix and clear only new rows.
                at.pixels = try a.realloc(at.pixels, len);
                @memset(at.pixels[old_len..], 0);
            } else {
                const storage = if (shared) try R.GlyphStorage.create(len, at.identity) else {};
                const bytes = if (shared) storage.pixels else try a.alloc(u8, len);
                const stride = nw * at.bpp;
                const row = at.width * at.bpp;
                const rows = if (old_len == 0) 0 else at.height;
                for (0..rows) |j| {
                    const dst = bytes[j * stride ..][0..stride];
                    @memcpy(dst[0..row], at.pixels[j * row ..][0..row]);
                    if (!shared) @memset(dst[row..], 0);
                }
                // Shared storage already supplies zero-filled padding.
                if (!shared) @memset(bytes[@as(usize, rows) * stride ..], 0);
                at.releasePixels(a);
                if (shared) at.storage = storage;
                at.pixels = bytes;
            }
            if (old_len > 0) at.replace = true;
            at.width = nw;
            at.height = nh;
            if (at.replace) at.addDirty(.{ .x = 0, .y = 0, .w = nw, .h = nh });
        }
        at.x = x;
        at.y = y;
        at.shelf = shelf;
        at.strip_x = strip;
        const pos = [2]u32{ at.x, at.y };
        at.x += w + 2;
        at.shelf = @max(at.shelf, h + 2);
        at.addDirty(.{ .x = pos[0], .y = pos[1], .w = w, .h = h });
        return pos;
    }
    fn flush(at: *Atlas, r: *R) !void {
        if (at.dirty_count == 0) return;
        const stride = at.width * at.bpp;
        const old = at.handle;
        var current = if (at.replace) 0 else old;
        if (shared) {
            // Subsequent appends are visible through the same texture.
            if (current == 0) current = try r.bindGlyphAtlas(at.storage.?, at.width, at.height, at.bpp);
        } else for (at.dirty_rects[0..at.dirty_count]) |b| {
            const pixels = at.pixels[@as(usize, b.y) * stride + b.x * at.bpp ..];
            const format: u32 = if (at.bpp == 1) 0 else 2;
            if (comptime @hasDecl(R, "uploadGlyphAtlas")) {
                // reserve() only adds immutable slots. Merged dirty rectangles
                // may include older slots, whose pixel values stay identical.
                current = try r.uploadGlyphAtlas(current, at.width, at.height, format, b, pixels, stride);
                continue;
            }
            if (r.cb == null) {
                if (@hasDecl(R, "tryUploadShared")) {
                    if (try r.tryUploadShared(current, at.width, at.height, format, b, pixels, stride)) |handle| {
                        current = handle;
                        continue;
                    }
                }
                try r.begin();
            }
            current = try r.uploadImage(current, at.width, at.height, format, b, pixels, stride);
        }
        if (at.replace and old != 0) try r.resources.drop(old);
        at.handle = current;
        if (at.identity == null) at.identity = current;
        at.replace = false;
        at.dirty_count = 0;
    }
};

// Keep the four-way lookup fast for visible labels. Also bound total bytes:
// one wrapped log line can cost as much as hundreds of short labels. A clock
// sweep gives recently hit entries a second chance without sorting the cache.
fn TextCache(comptime Entry: type, comptime sets: usize, comptime limit: usize) type {
    return struct {
        const Self = @This();
        buckets: [sets][4]?*Entry = @splat(@splat(null)),
        bytes: usize = 0,
        cursor: usize = 0,

        fn detach(self: *Self, slot: *?*Entry) ?*Entry {
            const entry = slot.* orelse return null;
            self.bytes -= entry.cacheBytes();
            slot.* = null;
            return entry;
        }

        fn remove(self: *Self, slot: *?*Entry) void {
            if (self.detach(slot)) |entry| entry.evict();
        }

        fn trim(self: *Self, target: usize) void {
            if (target == 0) {
                for (&self.buckets) |*bucket| for (bucket) |*slot| self.remove(slot);
                return;
            }
            while (self.bytes > target) {
                const slot = &self.buckets[self.cursor / 4][self.cursor % 4];
                self.cursor = (self.cursor + 1) % (sets * 4);
                const entry = slot.* orelse continue;
                if (entry.recent) {
                    entry.recent = false;
                    continue;
                }
                self.remove(slot);
            }
        }

        fn insert(self: *Self, slot: *?*Entry, entry: *Entry) bool {
            const size = entry.cacheBytes();
            if (size > limit) return false;
            self.remove(slot);
            self.trim(limit - size);
            slot.* = entry;
            self.bytes += size;
            return true;
        }
    };
}

pub const Engine = struct {
    // With compact glyphs, 896 KiB retains the Windows 4K scroll working
    // set. Smaller budgets start evicting runs reused by the next viewport.
    const shape_budget = switch (builtin.os.tag) {
        .macos => 640 << 10,
        .windows => 896 << 10,
        else => 1 << 20,
    };
    // Count canonical storage once. Mutable copies have a separate, bounded
    // pool shared by both caches, independent of the number of text keys.
    const layout_budget = if (builtin.os.tag == .macos) 320 << 10 else 2 << 20;
    const inline_budget = 1 << 20;
    a: A,
    lib: ft.FT_Library,
    fonts: *catalog.Catalog,
    faces: *std.ArrayList(catalog.Face),
    coverage: std.AutoHashMapUnmanaged(Coverage, CoverageEntry) = .empty,
    shapes: TextCache(ShapeData, 512, shape_budget) = .{},
    shape_clock: u64 = 0,
    layouts: TextCache(CachedLayout, 512, layout_budget) = .{},
    inline_layouts: TextCache(CachedLayout, 64, inline_budget) = .{},
    layout_pool: LayoutPool = .{},
    layout_clock: u64 = 0,
    buffer: *hb.hb_buffer_t,
    inline_bytes: std.ArrayList(u8) = .empty,
    inline_styles: std.ArrayList(Style) = .empty,
    scratch_shape_styles: std.ArrayList(ShapeStyle) = .empty,
    scratch_color_runs: std.ArrayList(ColorRun) = .empty,
    scratch_levels: std.ArrayList(u8) = .empty,
    scratch_stops: std.ArrayList(Stop) = .empty,
    scratch_cells: std.ArrayList(Cell) = .empty,
    scratch_runs: std.ArrayList(Run) = .empty,
    cache: std.AutoHashMapUnmanaged(Key, Glyph) = .empty,
    mask_scratch: std.ArrayList(u8) = .empty,
    mask: Atlas = .{ .bpp = 1 },
    color: Atlas = .{ .width = 512, .height = 128, .bpp = 4 },
    version: u64 = 0,
    shape_hits: u32 = 0,
    shape_misses: u32 = 0,
    layout_hits: u32 = 0,
    layout_misses: u32 = 0,
    preferred_sans: ?u16 = null,
    preferred_mono: ?u16 = null,
    pub fn familyIndex(e: *const Engine, name: []const u8) ?u16 {
        return e.fonts.familyIndex(name);
    }
    pub fn init(a: A) !Engine {
        const fonts = try catalog.Catalog.init(a);
        errdefer fonts.deinit();
        const buffer = hb.hb_buffer_create() orelse return error.OutOfMemory;
        return .{ .a = a, .lib = fonts.lib, .fonts = fonts, .faces = &fonts.faces, .buffer = buffer };
    }
    pub fn deinit(e: *Engine) void {
        e.trimShapeCache();
        hb.hb_buffer_destroy(e.buffer);
        e.fonts.deinit();
        e.coverage.deinit(e.a);
        e.cache.deinit(e.a);
        e.mask_scratch.deinit(e.a);
        e.mask.releasePixels(e.a);
        e.color.releasePixels(e.a);
    }
    pub fn trimShapeCache(e: *Engine) void {
        e.layout_pool.trim(e.a, 0);
        e.layouts.trim(0);
        e.inline_layouts.trim(0);
        e.shapes.trim(0);
        e.trimScratch(0);
    }
    pub fn trimIdle(e: *Engine) void {
        e.layout_pool.trim(e.a, 64 << 10);
        e.layouts.trim(layout_budget / 4);
        e.inline_layouts.trim(inline_budget / 4);
        e.shapes.trim(shape_budget / 4);
        e.trimScratch(64 << 10);
    }
    fn trimScratch(e: *Engine, limit: usize) void {
        // Clearing HarfBuzz contents keeps the largest run's backing buffers.
        // Discard them along with the corresponding large Zig work arrays.
        if (e.scratch_cells.capacity > 4096) {
            if (hb.hb_buffer_create()) |fresh| {
                hb.hb_buffer_destroy(e.buffer);
                e.buffer = fresh;
            }
        }
        inline for (.{ "inline_bytes", "inline_styles", "scratch_shape_styles", "scratch_color_runs", "scratch_levels", "scratch_stops", "scratch_cells", "scratch_runs", "mask_scratch" }) |name| {
            const list = &@field(e, name);
            if (list.capacity * @sizeOf(std.meta.Elem(@TypeOf(list.items))) > limit) list.clearAndFree(e.a);
        }
    }
    pub fn fontKeys(e: *const Engine) [2]u16 {
        return .{ e.preferred_sans orelse e.fonts.sans, e.preferred_mono orelse e.fonts.mono };
    }

    /// A bounded advance table for measuring a long, single-style run.
    /// No atlas entries or hit-test cells are needed for offscreen rows.
    pub const ProseMeasure = struct {
        ascii_key: ?Key,
        spec: FontSpec,
        batch: ?*Batch = null,

        pub const Window = struct {
            const capacity = 2048;
            advances: [capacity + 1]i32 = undefined,
            start: usize = 0,
            end: usize = 0,
            script: hb.hb_script_t = hb.HB_SCRIPT_COMMON,
            fallback: bool = false,
        };

        // Long single-style paragraphs can use all cores for independent
        // look-ahead windows. Only immutable font data is shared across tasks.
        // The engine, its caches and the line-breaking cursor stay on the UI thread.
        const Batch = struct {
            const lanes = 8;
            const stride = Window.capacity - 256;
            windows: [lanes]Window = @splat(.{}),
            buffers: [lanes]*hb.hb_buffer_t = undefined,
            font: *hb.hb_font_t,
            spec: FontSpec,
            source: []const u8 = "",
            base: usize = 0,

            fn shapeWindow(ctx: ?*anyopaque, i: usize) callconv(.c) void {
                const b: *Batch = @ptrCast(@alignCast(ctx.?));
                const w = &b.windows[i];
                w.start = b.base + i * stride;
                w.end = @min(b.source.len, w.start + Window.capacity);
                const bytes = b.source[w.start..w.end];
                w.script = scriptOf(bytes);
                w.fallback = true;
                const buf = b.buffers[i];
                hb.hb_buffer_clear_contents(buf);
                hb.hb_buffer_add_utf8(buf, bytes.ptr, @intCast(bytes.len), 0, @intCast(bytes.len));
                shapeBuffer(b.font, buf, hb.HB_DIRECTION_LTR, w.script, b.spec) catch return;
                @memset(w.advances[0 .. bytes.len + 1], -1);
                var advance: i64 = 0;
                if (!record(buf, w, hb.hb_buffer_get_length(buf), &advance)) return;
                w.advances[0] = 0;
                w.advances[bytes.len] = @intCast(advance);
                w.fallback = false;
            }

            fn find(b: *Batch, source: []const u8, start: usize, end: usize) ?*Window {
                if (comptime !@hasDecl(R, "dispatchParallel")) return null;
                if (start < b.base or start >= b.base + lanes * stride or b.source.ptr != source.ptr or b.source.len != source.len) {
                    b.base = start;
                    b.source = source;
                    const count = @min(lanes, 1 + (source.len - start - 1) / stride);
                    R.dispatchParallel(count, b, shapeWindow);
                }
                const w = &b.windows[(start - b.base) / stride];
                return if (end <= w.end and !w.fallback) w else null;
            }
        };

        pub fn beginBatch(m: *ProseMeasure, e: *Engine, a: A, len: usize) void {
            if (comptime !@hasDecl(R, "dispatchParallel")) return;
            if (len < 128 * 1024) return;
            const key = m.ascii_key orelse return;
            const original = e.faces.items[key.face].hb_font;
            const b = a.create(Batch) catch return;
            const font = hb.hb_font_create(hb.hb_font_get_face(original)) orelse {
                a.destroy(b);
                return;
            };
            hb.hb_ot_font_set_funcs(font);
            var count: c_uint = 0;
            const coords = hb.hb_font_get_var_coords_normalized(original, &count);
            if (count != 0) hb.hb_font_set_var_coords_normalized(font, coords, count);
            hb.hb_font_set_scale(font, @intCast(key.size_64), @intCast(key.size_64));
            hb.hb_font_make_immutable(font);
            b.* = .{ .font = font, .spec = m.spec };
            for (&b.buffers, 0..) |*buf, i| {
                buf.* = hb.hb_buffer_create() orelse {
                    for (b.buffers[0..i]) |prev| hb.hb_buffer_destroy(prev);
                    hb.hb_font_destroy(font);
                    a.destroy(b);
                    return;
                };
            }
            m.batch = b;
        }

        pub fn endBatch(m: *ProseMeasure, a: A) void {
            const b = m.batch orelse return;
            for (b.buffers) |buf| hb.hb_buffer_destroy(buf);
            hb.hb_font_destroy(b.font);
            a.destroy(b);
            m.batch = null;
        }

        fn scriptOf(bytes: []const u8) hb.hb_script_t {
            for (bytes) |ch| {
                std.debug.assert(ch >= 32 and ch <= 126);
                if (std.ascii.isAlphabetic(ch)) return hb.HB_SCRIPT_LATIN;
            }
            return hb.HB_SCRIPT_COMMON;
        }

        /// Call with one window per immutable run. Only subtract advances at
        /// cluster edges that HarfBuzz says are safe to break. A split inside
        /// a ligature or kerned pair still shapes the exact candidate.
        pub fn rangeWidth(m: ProseMeasure, e: *Engine, local: *Window, source: []const u8, start: usize, end: usize) !f32 {
            if (start == end) return 0;
            const bytes = source[start..end];
            const w = if (m.batch) |batch| batch.find(source, start, end) orelse local else local;
            if (w.fallback or bytes.len > Window.capacity) return m.width(e, bytes);
            if (start < w.start or end > w.end) {
                w.start = start;
                w.end = @min(source.len, start + Window.capacity);
                while (w.end < source.len and source[w.end] & 0xc0 == 0x80) w.end -= 1;
                if (end > w.end) return m.width(e, bytes);
                if (!try m.fill(e, w, source[w.start..w.end])) {
                    w.fallback = true;
                    return m.width(e, bytes);
                }
            }
            const left = w.advances[start - w.start];
            const right = w.advances[end - w.start];
            if (left < 0 or right < 0) return m.isolatedWidth(e, bytes);
            if (m.ascii_key != null) {
                if (w.script != scriptOf(bytes)) return m.width(e, bytes);
            } else {
                // At a new line a neutral prefix can inherit a different
                // script from the text following it.
                if (weakScript(hb.hb_unicode_script(hb.hb_unicode_funcs_get_default(), scalar(bytes)))) return m.isolatedWidth(e, bytes);
            }
            return num(right - left) / 64;
        }

        fn isolatedWidth(m: ProseMeasure, e: *Engine, bytes: []const u8) !f32 {
            if (m.ascii_key == null) {
                var exact: Window = .{};
                if (try m.fill(e, &exact, bytes)) return num(exact.advances[bytes.len]) / 64;
            }
            return m.width(e, bytes);
        }

        fn fill(m: ProseMeasure, e: *Engine, w: *Window, bytes: []const u8) !bool {
            @memset(w.advances[0 .. bytes.len + 1], -1);
            var advance: i64 = 0;
            if (m.ascii_key) |key| {
                w.script = scriptOf(bytes);
                const count = try m.shape(e, key, bytes, 0, bytes.len, w.script);
                if (!record(e.buffer, w, count, &advance)) return false;
            } else {
                var it = try unicode.graphemes(bytes);
                try e.prepareRuns(&it, bytes, &.{.{ .end = bytes.len, .spec = m.spec }}, null, .ltr_width);
                for (e.scratch_runs.items) |run| {
                    const face = e.faces.items[run.key.face];
                    // Native design units and small fixed-pitch faces have
                    // separate advance rules in shapeSegment.
                    if (run.level != 0 or face.native != null or (run.key.size_64 <= 18 * 64 and
                        face.ptr.*.face_flags & ft.FT_FACE_FLAG_FIXED_WIDTH != 0)) return false;
                    const stops = e.scratch_stops.items[run.first..run.end];
                    const count = try m.shape(e, run.key, bytes, stops[0].from, stops[stops.len - 1].to, run.script);
                    if (!record(e.buffer, w, count, &advance)) return false;
                }
            }
            w.advances[0] = 0;
            w.advances[bytes.len] = @intCast(advance);
            return true;
        }

        fn record(buf: *hb.hb_buffer_t, w: *Window, count: c_uint, advance: *i64) bool {
            const infos = hb.hb_buffer_get_glyph_infos(buf, null);
            const pos = hb.hb_buffer_get_glyph_positions(buf, null);
            for (infos[0..count], pos[0..count], 0..) |info, p, i| {
                if ((i == 0 or infos[i - 1].cluster != info.cluster) and
                    info.mask & hb.HB_GLYPH_FLAG_UNSAFE_TO_BREAK == 0)
                    w.advances[info.cluster] = @intCast(advance.*);
                advance.* += p.x_advance;
                // Longer sums can round differently in f32.
                if (p.x_advance < 0 or advance.* > 1 << 24) return false;
            }
            return true;
        }

        fn shape(m: ProseMeasure, e: *Engine, key: Key, bytes: []const u8, from: usize, end: usize, script: hb.hb_script_t) !c_uint {
            if (bytes.len > std.math.maxInt(c_int)) return error.LineTooLong;
            const font = e.faces.items[key.face].hb_font;
            const scale: c_int = @intCast(key.size_64);
            hb.hb_font_set_scale(font, scale, scale);
            const buf = e.buffer;
            hb.hb_buffer_clear_contents(buf);
            hb.hb_buffer_add_utf8(buf, bytes.ptr, @intCast(bytes.len), @intCast(from), @intCast(end - from));
            try shapeBuffer(font, buf, hb.HB_DIRECTION_LTR, script, m.spec);
            return hb.hb_buffer_get_length(buf);
        }

        pub fn width(m: ProseMeasure, e: *Engine, bytes: []const u8) !f32 {
            const key = m.ascii_key orelse {
                var line = try e.shapeSingleLine(bytes, m.spec);
                defer line.deinit();
                return line.width;
            };
            const count = try m.shape(e, key, bytes, 0, bytes.len, scriptOf(bytes));
            const pos = hb.hb_buffer_get_glyph_positions(e.buffer, null);
            var advance: f32 = 0;
            for (pos[0..count]) |p| advance += num(p.x_advance) / 64;
            return advance;
        }
    };

    /// Each supported scalar is a complete left-to-right grapheme. Preserve
    /// the full text path for combining marks, emoji, tabs and other scripts.
    pub fn hanMeasure(spec: FontSpec, bytes: []const u8) ?ProseMeasure {
        var it = (std.unicode.Utf8View.init(bytes) catch return null).iterator();
        while (it.nextCodepoint()) |cp| switch (cp) {
            0x20...0x7e, 0x3400...0x4dbf, 0x4e00...0x9fff, 0x3000...0x3002, 0x3008...0x3011, 0xff01, 0xff08, 0xff09, 0xff0c, 0xff1a, 0xff1b, 0xff1f => {},
            else => return null,
        };
        return .{ .ascii_key = null, .spec = spec };
    }

    pub fn asciiMeasure(e: *Engine, spec: FontSpec) ?ProseMeasure {
        const first = e.choose(' ', spec);
        const face = e.faces.items[first.face];
        // Native design-unit positioning and hinted integer cells have
        // separate advance rules in shapeSegment.
        if (face.native != null or first.glyph == 0 or
            face.ptr.*.face_flags & ft.FT_FACE_FLAG_FIXED_WIDTH != 0) return null;
        for (33..127) |ch| {
            const key = e.choose(@intCast(ch), spec);
            if (key.face != first.face or key.glyph == 0) return null;
        }
        return .{ .ascii_key = first, .spec = spec };
    }

    /// A uniform ASCII cell is useful for height-only layout of code. Check
    /// the selected font at the requested size, including common ligatures.
    /// Fall back to regular shaping if any glyph switches face or advances.
    pub fn asciiCellAdvance(e: *Engine, spec: FontSpec) !?f32 {
        const sample = comptime blk: {
            var chars: [95]u8 = undefined;
            for (&chars, 32..) |*ch, i| ch.* = @intCast(i);
            break :blk chars ++ " fi fl -> => <= == != === ===> ++ // AV";
        };
        var shaped_line = try e.shapeSingleLine(sample, spec);
        defer shaped_line.deinit();
        const cells = shaped_line.data.cells;
        if (cells.len != sample.len) return null;
        const first = cells[0].g;
        if (first.advance <= 0 or e.faces.items[first.face_idx].ptr.*.face_flags & ft.FT_FACE_FLAG_FIXED_WIDTH == 0) return null;
        for (cells) |cell| {
            if (cell.g.face_idx != first.face_idx or cell.g.glyph_id == 0 or cell.g.advance != first.advance) return null;
        }
        return first.advance;
    }

    fn choose(e: *Engine, cp: u21, spec: FontSpec) Key {
        const base = e.fontKeys()[@intFromBool(spec.mono)];
        const lookup: Coverage = .{ .base = base, .cp = cp, .weight = spec.weight, .italic = spec.italic, .mono = spec.mono };
        const cov = e.coverage.get(lookup) orelse blk: {
            var idx = e.fonts.variant(base, spec.weight, spec.italic, spec.mono);
            var glyph_id = ft.FT_Get_Char_Index(e.faces.items[idx].ptr, cp);
            if (glyph_id == 0) {
                if (e.fonts.fallback(cp, spec.weight, spec.italic, e.faces.items[base].name())) |fb| {
                    idx = fb;
                    glyph_id = ft.FT_Get_Char_Index(e.faces.items[idx].ptr, cp);
                }
            }
            const entry = CoverageEntry{ .face = idx, .glyph = glyph_id };
            if (e.coverage.count() >= 32768) e.coverage.clearRetainingCapacity();
            e.coverage.put(e.a, lookup, entry) catch {};
            break :blk entry;
        };
        const face = e.faces.items[cov.face];
        // 12.5 DIP at 125% is 15.625 px. Keep FreeType's 26.6 precision
        // for native fonts so zooming does not change the run's advances.
        const size_64: u32 = if (face.native != null)
            @intFromFloat(std.math.clamp(@round(spec.px * 64), 16, 65535 * 16))
        else
            @as(u32, @intFromFloat(std.math.clamp(@round(spec.px * 4), 1, 65535))) * 16;
        return .{ .face = cov.face, .glyph = cov.glyph, .size_64 = size_64, .synth = catalog.numeric(spec.weight) >= 600 and face.actual_weight < 600, .oblique = spec.italic and !face.italic() };
    }
    fn setSize(face: ft.FT_Face, size_64: u32) !f32 {
        if (ft.FT_Set_Char_Size(face, 0, @intCast(size_64), 72, 72) == 0) return 1;
        var nearest: c_int = 0;
        var diff: f32 = 1e10;
        for (0..@intCast(face.*.num_fixed_sizes)) |j| {
            const v = @abs(num(face.*.available_sizes[j].y_ppem) / 64 - num(size_64) / 64);
            if (v < diff) {
                diff = v;
                nearest = @intCast(j);
            }
        }
        if (diff == 1e10 or ft.FT_Select_Size(face, nearest) != 0) return error.FontSize;
        return (num(size_64) / 64) / (num(face.*.available_sizes[@intCast(nearest)].y_ppem) / 64);
    }
    pub fn glyph(e: *Engine, cp: u21, spec: FontSpec) !Glyph {
        if (!std.math.isFinite(spec.px) or spec.px <= 0) return error.FontSize;
        return e.raster(e.choose(cp, spec));
    }
    fn nativeGlyph(e: *Engine, key: Key) !?Glyph {
        const native = if (e.faces.items[key.face].native) |*face| face else return null;
        const system = if (e.fonts.system) |*s| s else return null;
        if (key.glyph > std.math.maxInt(u16) or key.synth or key.oblique) return null;
        const phase = num(key.phase) / 8;
        const bmp = try native.raster(system, &e.mask_scratch, e.a, @intCast(key.glyph), num(key.size_64) / 64, phase) orelse return null;
        var g = Glyph{
            .face_idx = key.face,
            .glyph_id = key.glyph,
            .rect = try glyphRect(bmp.width, bmp.height),
            .bearing = .{ num(bmp.left) - phase, -num(bmp.top) },
            .advance = bmp.advance,
            .scale = 1,
            .is_color = false,
        };
        if (bmp.pixels.len != 0) {
            const pos = try e.mask.reserve(e.a, bmp.width, bmp.height);
            g.rect[0] = @intCast(pos[0]);
            g.rect[1] = @intCast(pos[1]);
            for (0..bmp.height) |y| {
                const start = (y + pos[1]) * e.mask.width + pos[0];
                @memcpy(e.mask.pixels[start..][0..bmp.width], bmp.pixels[y * bmp.width ..][0..bmp.width]);
            }
            e.version +%= 1;
        }
        return g;
    }
    fn raster(e: *Engine, key: Key) !Glyph {
        if (e.cache.get(key)) |g| return g;
        if (builtin.os.tag == .windows) {
            if (try e.nativeGlyph(key)) |g| {
                try e.cache.put(e.a, key, g);
                return g;
            }
        }
        const face = e.faces.items[key.face].ptr;
        const scale = try setSize(face, key.size_64);
        const scalable_gray = (face.*.face_flags & ft.FT_FACE_FLAG_SCALABLE != 0) and (face.*.face_flags & ft.FT_FACE_FLAG_COLOR == 0);
        // Only fixed cells use integer advances. Horizontal grid fitting on
        // proportional outlines would disagree with HarfBuzz's fractional pen.
        const small_gray = scalable_gray and key.size_64 <= 18 * 64 and
            face.*.face_flags & ft.FT_FACE_FLAG_FIXED_WIDTH != 0;
        const flags: c_int = if (!scalable_gray)
            ft.FT_LOAD_COLOR
        else if (small_gray)
            (ft.FT_LOAD_NO_BITMAP | ft.FT_LOAD_FORCE_AUTOHINT | ft.FT_LOAD_TARGET_NORMAL)
        else
            (ft.FT_LOAD_NO_BITMAP | ft.FT_LOAD_TARGET_LIGHT);
        // Apply the shear to outlines before native antialiasing. Real italic
        // siblings and subsequent upright glyphs use the identity transform.
        var shear: ft.FT_Matrix = .{ .xx = 65536, .xy = 13930, .yx = 0, .yy = 65536 };
        // FreeType offsets are in 26.6 units. The atlas key uses eighths of
        // a pixel, just like DirectWrite. Remove the baked offset at emission.
        var shift: ft.FT_Vector = .{ .x = @as(c_long, key.phase) * 8, .y = 0 };
        ft.FT_Set_Transform(face, if (key.oblique) &shear else null, if (key.phase != 0) &shift else null);
        if (ft.FT_Load_Glyph(face, key.glyph, flags) != 0) return error.LoadGlyph;
        const slot = face.*.glyph;
        if (key.synth) ft.FT_GlyphSlot_Embolden(slot);
        const render_error = ft.FT_Render_Glyph(slot, if (scalable_gray and !small_gray) ft.FT_RENDER_MODE_LIGHT else ft.FT_RENDER_MODE_NORMAL);
        if (render_error != 0) {
            // Some system fonts expose glyphs whose preferred presentation
            // FreeType cannot render. Reload the outline without hinting or
            // embedded images before failing the entire text run.
            const no_svg = if (@hasDecl(ft, "FT_LOAD_NO_SVG")) ft.FT_LOAD_NO_SVG else 0;
            if (ft.FT_Load_Glyph(face, key.glyph, ft.FT_LOAD_NO_HINTING | ft.FT_LOAD_NO_BITMAP | no_svg) != 0)
                return error.LoadGlyph;
            if (key.synth) ft.FT_GlyphSlot_Embolden(slot);
            if (ft.FT_Render_Glyph(slot, ft.FT_RENDER_MODE_NORMAL) != 0) {
                if (builtin.is_test) std.debug.print("FreeType render failed ({d}) for {s} face {d} glyph {d}, format {x}\n", .{
                    render_error, e.faces.items[key.face].path, face.*.face_index, key.glyph, slot.*.format,
                });
                return error.Rasterize;
            }
        }
        const bmp = slot.*.bitmap;
        const color = bmp.pixel_mode == ft.FT_PIXEL_MODE_BGRA;
        const at = if (color) &e.color else &e.mask;
        var g = Glyph{ .face_idx = key.face, .glyph_id = key.glyph, .scale = scale, .rect = try glyphRect(bmp.width, bmp.rows), .bearing = .{ num(slot.*.bitmap_left) * scale, num(slot.*.bitmap_top) * scale }, .advance = num(slot.*.advance.x) * scale / 64, .is_color = color };
        g.bearing[0] -= num(key.phase) / 8;
        if (bmp.width > 0 and bmp.rows > 0) {
            const pos = try at.reserve(e.a, bmp.width, bmp.rows);
            g.rect[0] = @intCast(pos[0]);
            g.rect[1] = @intCast(pos[1]);
            const stride = @abs(bmp.pitch);
            for (0..bmp.rows) |y| {
                const sy = if (bmp.pitch >= 0) y else bmp.rows - 1 - y;
                const src = bmp.buffer[sy * stride ..][0..stride];
                const dst = at.pixels[((y + pos[1]) * at.width + pos[0]) * at.bpp ..][0 .. bmp.width * at.bpp];
                switch (bmp.pixel_mode) {
                    ft.FT_PIXEL_MODE_BGRA => for (0..bmp.width) |x| {
                        const c = src[x * 4 ..][0..4];
                        dst[x * 4 ..][0..4].* = .{ c[2], c[1], c[0], c[3] };
                    },
                    ft.FT_PIXEL_MODE_GRAY => @memcpy(dst, src[0..bmp.width]),
                    ft.FT_PIXEL_MODE_MONO => for (0..bmp.width) |x| {
                        dst[x] = if ((src[x / 8] >> @intCast(7 - x % 8)) & 1 == 1) 255 else 0;
                    },
                    else => return error.BitmapFormat,
                }
            }
            e.version +%= 1;
        }
        try e.cache.put(e.a, key, g);
        return g;
    }
    pub fn prepare(e: *Engine, r: *R, s: *scene.Scene) !void {
        if (e.mask.dirty_count != 0 or e.color.dirty_count != 0) {
            errdefer if (r.cb != null) r.abandon();
            try e.mask.flush(r);
            try e.color.flush(r);
        }
        s.atlases = .{ .mask = e.mask.handle, .color = e.color.handle, .mask_size = .{ e.mask.width, e.mask.height }, .color_size = .{ e.color.width, e.color.height }, .mask_identity = e.mask.identity, .color_identity = e.color.identity };
        if (comptime @hasDecl(R, "supports_ca_layers")) {
            s.atlases.coverage = e.mask.pixels;
            s.atlases.rgba = e.color.pixels;
        }
    }
    /// Allocate an immutable R8 mask beside the font glyphs. Pixel coordinates
    /// stay valid when the backing texture grows. prepare() uploads dirty shelves.
    pub fn cacheMask(e: *Engine, size: u16, coverage: []const u8) !scene.Rect {
        return e.cacheMaskRect(size, size, coverage);
    }
    pub fn cacheMaskRect(e: *Engine, w: u16, h: u16, coverage: []const u8) !scene.Rect {
        if (w == 0 or h == 0 or coverage.len != @as(usize, w) * h) return error.InvalidMask;
        return e.cachePixelsRect(&e.mask, w, h, coverage);
    }
    pub fn cacheColorIcon(e: *Engine, size: u16, rgba: []const u8) !scene.Rect {
        return e.cacheColorRect(size, size, rgba);
    }
    pub fn cacheColorRect(e: *Engine, w: u16, h: u16, rgba: []const u8) !scene.Rect {
        if (w == 0 or h == 0 or rgba.len % 4 != 0 or rgba.len / 4 != @as(usize, w) * h) return error.InvalidColorIcon;
        return e.cachePixelsRect(&e.color, w, h, rgba);
    }
    fn cachePixelsRect(e: *Engine, atlas: *Atlas, w: u16, h: u16, src: []const u8) !scene.Rect {
        const pos = try atlas.reserve(e.a, w, h);
        const stride = @as(usize, w) * atlas.bpp;
        for (0..h) |row| {
            const offset = ((pos[1] + row) * atlas.width + pos[0]) * atlas.bpp;
            @memcpy(atlas.pixels[offset..][0..stride], src[row * stride ..][0..stride]);
        }
        e.version +%= 1;
        return .{ num(pos[0]), num(pos[1]), num(pos[0] + w), num(pos[1] + h) };
    }
    pub const CompositeAnchor = enum { start, middle, end };

    /// Composite a shaped single-line text run directly into a premultiplied RGBA
    /// pixel buffer (used to render `<text>` runs inside decoded SVG images).
    pub fn compositeIntoRgba(
        e: *Engine,
        dst: []u8,
        dst_w: u32,
        dst_h: u32,
        bytes: []const u8,
        spec: FontSpec,
        x: f32,
        baseline_y: f32,
        anchor: CompositeAnchor,
        premul_rgba: [4]u8,
        font_family: []const u8,
        target_width: f32,
    ) void {
        if (bytes.len == 0 or dst_w == 0 or dst_h == 0 or premul_rgba[3] == 0 or dst.len < @as(usize, dst_w) * dst_h * 4) return;
        const prev_sans = e.preferred_sans;
        if (font_family.len > 0) {
            var it = std.mem.splitScalar(u8, font_family, ',');
            while (it.next()) |raw_name| {
                const name = std.mem.trim(u8, raw_name, " \t\r\n'\"");
                if (name.len == 0 or
                    std.ascii.eqlIgnoreCase(name, "sans-serif") or
                    std.ascii.eqlIgnoreCase(name, "serif") or
                    std.ascii.eqlIgnoreCase(name, "monospace")) continue;
                if (e.familyIndex(name)) |idx| {
                    e.preferred_sans = idx;
                    break;
                }
            }
        }
        defer e.preferred_sans = prev_sans;
        var line = e.shapeSingleLine(bytes, spec) catch return;
        defer line.deinit();
        // Never stretch glyphs apart (which breaks Verdana badge spacing), but if a
        // fallback font shapes wider than SVG `textLength`, scale font size down gently
        // so middle-anchored labels never overflow their badge segment.
        if (target_width > 0 and line.width > target_width * 1.03) {
            const min_px = @min(spec.px, @as(f32, 4.0));
            const scaled_px = @max(min_px, spec.px * (target_width / line.width));
            if (scaled_px < spec.px) {
                var fit_spec = spec;
                fit_spec.px = scaled_px;
                if (e.shapeSingleLine(bytes, fit_spec)) |shrunk| {
                    line.deinit();
                    line = shrunk;
                } else |_| {}
            }
        }
        const origin_x: f32 = switch (anchor) {
            .start => x,
            .middle => x - line.width * 0.5,
            .end => x - line.width,
        };
        const iw: i32 = @intCast(dst_w);
        const ih: i32 = @intCast(dst_h);
        // Match the GPU fragment shader's DirectWrite 1.8 gamma + contrast curve
        // (`scene.zig:328` / `fast_ui.vert:71-76` / `fast_ui.frag:36-38`) so white text on
        // dark/colored badges and dark text on light lockups preserve full stroke weight.
        const a_u8: f32 = @floatFromInt(premul_rgba[3]);
        const r_s = @min(@as(f32, 1.0), @as(f32, @floatFromInt(premul_rgba[0])) / a_u8);
        const g_s = @min(@as(f32, 1.0), @as(f32, @floatFromInt(premul_rgba[1])) / a_u8);
        const b_s = @min(@as(f32, 1.0), @as(f32, @floatFromInt(premul_rgba[2])) / a_u8);
        const k_contrast = std.math.clamp(3.0 - 4.0 * (r_s * 0.3 + g_s * 0.59 + b_s * 0.11), 0.0, 1.0);
        const f_lum = r_s * 0.25 + g_s * 0.5 + b_s * 0.25;
        const c1 = 0.148054421 * f_lum - 0.894594550;
        const c0 = 1.47590804 * f_lum - 0.324668258;
        var gamma_lut: [256]u16 = undefined;
        gamma_lut[0] = 0;
        for (1..256) |idx| {
            const raw_a = @as(f32, @floatFromInt(idx)) / 255.0;
            const adj = raw_a * (k_contrast + 1.0) / (k_contrast * raw_a + 1.0);
            const corr = std.math.clamp(adj + adj * (1.0 - adj) * (c1 * adj + c0), 0.0, 1.0);
            gamma_lut[idx] = @intFromFloat(@round(corr * 255.0));
        }
        for (line.data.cells) |cell| {
            const g = cell.g;
            const gw = g.rect[2];
            const gh = g.rect[3];
            if (gw == 0 or gh == 0) continue;
            const gx0: i32 = @intFromFloat(@round(origin_x + cell.x + g.bearing[0]));
            const gy0: i32 = @intFromFloat(@round(baseline_y - g.bearing[1]));
            if (g.is_color) continue;
            if (e.mask.pixels.len == 0) continue;
            for (0..gh) |sy| {
                const dy = gy0 + @as(i32, @intCast(sy));
                if (dy < 0 or dy >= ih) continue;
                const mask_row = (g.rect[1] + sy) * e.mask.width + g.rect[0];
                const dst_row = @as(usize, @intCast(dy)) * dst_w;
                for (0..gw) |sx| {
                    const dx = gx0 + @as(i32, @intCast(sx));
                    if (dx < 0 or dx >= iw) continue;
                    const raw_cov = e.mask.pixels[mask_row + sx];
                    if (raw_cov == 0) continue;
                    const cov: u16 = gamma_lut[raw_cov];
                    if (cov == 0) continue;
                    const sr: u16 = (@as(u16, premul_rgba[0]) * cov + 127) / 255;
                    const sg: u16 = (@as(u16, premul_rgba[1]) * cov + 127) / 255;
                    const sb: u16 = (@as(u16, premul_rgba[2]) * cov + 127) / 255;
                    const sa: u16 = (@as(u16, premul_rgba[3]) * cov + 127) / 255;
                    const inv_a: u16 = 255 - sa;
                    const p = dst[(dst_row + @as(usize, @intCast(dx))) * 4 ..][0..4];
                    p[0] = @intCast(@min(@as(u16, 255), sr + (@as(u16, p[0]) * inv_a + 127) / 255));
                    p[1] = @intCast(@min(@as(u16, 255), sg + (@as(u16, p[1]) * inv_a + 127) / 255));
                    p[2] = @intCast(@min(@as(u16, 255), sb + (@as(u16, p[2]) * inv_a + 127) / 255));
                    p[3] = @intCast(@min(@as(u16, 255), sa + (@as(u16, p[3]) * inv_a + 127) / 255));
                }
            }
        }
    }

    /// Shape one styled span. Positions and metrics are in device pixels.
    /// The returned value owns a reference and remains valid across cache eviction.
    pub fn shapeRun(e: *Engine, bytes: []const u8, spec: FontSpec) !ShapedRun {
        return e.shapeSingleLine(bytes, spec);
    }
    pub fn shapeSingleLine(e: *Engine, bytes: []const u8, spec: FontSpec) !ShapedLine {
        return e.shaped(bytes, &.{.{ .end = bytes.len, .spec = spec }}, null);
    }
    /// Adjacent identical spans share a run. Bidi ordering covers the whole line.
    pub fn shapeInline(e: *Engine, spans: []const InlineSpan) !ShapedLine {
        if (spans.len == 0) return e.shapeSingleLine("", .{});
        if (spans.len == 1) {
            const span = spans[0];
            return e.shaped(span.text, &.{.{
                .end = span.text.len,
                .spec = span.spec,
                .color = span.color,
                .placeholder_advance = span.placeholder_advance,
                .no_break = span.no_break,
                .keep_trailing = span.keep_trailing,
                .break_before = span.break_before,
            }}, null);
        }
        e.inline_bytes.clearRetainingCapacity();
        e.inline_styles.clearRetainingCapacity();
        for (spans) |span| {
            if (span.text.len == 0) continue;
            try e.inline_bytes.appendSlice(e.a, span.text);
            try e.inline_styles.append(e.a, .{
                .end = e.inline_bytes.items.len,
                .spec = span.spec,
                .color = span.color,
                .placeholder_advance = span.placeholder_advance,
                .no_break = span.no_break,
                .keep_trailing = span.keep_trailing,
                .break_before = span.break_before,
            });
        }
        if (e.inline_styles.items.len == 0) return e.shapeSingleLine("", spans[0].spec);
        return e.shaped(e.inline_bytes.items, e.inline_styles.items, null);
    }
    fn attachColors(e: *Engine, data: *ShapeData, owned_data: bool, has_color: bool, color_runs: []const ColorRun) !ShapedLine {
        errdefer if (owned_data) data.release();
        if (!has_color) return if (owned_data) data.line(null) else data.retainWithColors(null);
        const overlay: *ColorOverlay = blk: {
            if (data.last_colors) |existing| {
                if (existing.matches(color_runs)) break :blk existing.retain();
            }
            const created = try ColorOverlay.create(e.a, color_runs);
            if (!owned_data) {
                const old_bytes = if (data.last_colors) |old| old.cacheBytes() else 0;
                const next_bytes = e.shapes.bytes - old_bytes + created.cacheBytes();
                if (next_bytes <= shape_budget) {
                    if (data.last_colors) |old| old.release();
                    data.last_colors = created.retain();
                    e.shapes.bytes = next_bytes;
                }
            }
            break :blk created;
        };
        return if (owned_data) data.line(overlay) else data.retainWithColors(overlay);
    }

    fn shaped(e: *Engine, bytes: []const u8, styles: []const Style, levels: ?[]const u8) !ShapedLine {
        if (bytes.len > std.math.maxInt(c_int)) return error.LineTooLong;
        e.scratch_shape_styles.clearRetainingCapacity();
        e.scratch_color_runs.clearRetainingCapacity();
        var has_color = false;
        for (styles) |style| {
            if (!std.math.isFinite(style.spec.px) or style.spec.px <= 0) return error.FontSize;
            const ss = ShapeStyle{
                .end = style.end,
                .spec = style.spec,
                .placeholder_advance = style.placeholder_advance,
                .no_break = style.no_break,
                .keep_trailing = style.keep_trailing,
                .break_before = style.break_before,
            };
            if (e.scratch_shape_styles.items.len > 0 and e.scratch_shape_styles.items[e.scratch_shape_styles.items.len - 1].canMerge(ss)) {
                e.scratch_shape_styles.items[e.scratch_shape_styles.items.len - 1].end = ss.end;
            } else {
                try e.scratch_shape_styles.append(e.a, ss);
            }
            if (style.color != null) has_color = true;
            if (e.scratch_color_runs.items.len > 0 and std.meta.eql(e.scratch_color_runs.items[e.scratch_color_runs.items.len - 1].color, style.color)) {
                e.scratch_color_runs.items[e.scratch_color_runs.items.len - 1].end = style.end;
            } else {
                try e.scratch_color_runs.append(e.a, .{ .end = style.end, .color = style.color });
            }
        }
        const shape_styles = e.scratch_shape_styles.items;
        const color_runs = e.scratch_color_runs.items;
        var hash = std.hash.Wyhash.init(0);
        hash.update(bytes);
        for (shape_styles) |style| {
            hash.update(std.mem.asBytes(&style.spec.px));
            hash.update(&.{
                @backingInt(style.spec.weight),
                @intFromBool(style.spec.italic),
                @intFromBool(style.spec.mono),
                @intFromBool(style.spec.tnum),
                @intFromBool(style.spec.liga),
                @intFromBool(style.no_break),
                @intFromBool(style.keep_trailing),
                @intFromBool(style.break_before),
            });
            hash.update(std.mem.asBytes(&style.end));
            if (style.placeholder_advance != 0) hash.update(std.mem.asBytes(&style.placeholder_advance));
        }
        const prefs = e.fontKeys();
        hash.update(std.mem.asBytes(&prefs));
        if (levels) |lev| hash.update(lev);
        const h = hash.final();
        const bucket = &e.shapes.buckets[h % e.shapes.buckets.len];
        e.shape_clock +%= 1;
        var replace = &bucket[0];
        for (bucket) |*slot| {
            const d = slot.* orelse {
                replace = slot;
                continue;
            };
            if (d.hash == h and std.meta.eql(d.prefs, prefs) and std.mem.eql(u8, d.text, bytes) and
                d.context_levels == (levels != null) and (levels == null or std.mem.eql(u8, levels.?, d.levels)) and
                shapeStylesEqual(d.styles, shape_styles))
            {
                d.used = e.shape_clock;
                d.recent = true;
                e.shape_hits +|= 1;
                return e.attachColors(d, false, has_color, color_runs);
            }
            if (replace.*) |old| if (d.used < old.used) {
                replace = slot;
            };
        }
        e.shape_misses +|= 1;

        var it = unicode.graphemes(bytes) catch {
            var tmp = std.heap.ArenaAllocator.init(e.a);
            defer tmp.deinit();
            const ta = tmp.allocator();
            var clean_buf: std.ArrayList(u8) = .empty;
            const clean_styles = try ta.alloc(Style, styles.len);
            var prev: usize = 0;
            for (styles, clean_styles) |st, *dst| {
                const seg_end = @min(st.end, bytes.len);
                if (seg_end > prev) try utf8.appendSanitized(ta, &clean_buf, bytes[prev..seg_end]);
                dst.* = st;
                dst.end = clean_buf.items.len;
                prev = @max(prev, seg_end);
            }
            if (prev < bytes.len) try utf8.appendSanitized(ta, &clean_buf, bytes[prev..]);
            if (clean_styles.len > 0) clean_styles[clean_styles.len - 1].end = clean_buf.items.len;
            return e.shaped(clean_buf.items, clean_styles, null);
        };
        try e.prepareRuns(&it, bytes, shape_styles, levels, .layout);
        const scratch_levels = e.scratch_levels.items;
        var metrics = ShapeMetrics{};
        // Start with the paragraph font even if every glyph needs a
        // fallback. A Chinese-only line and a mixed line share the baseline.
        if (e.scratch_runs.items.len == 0 or builtin.os.tag == .windows)
            try e.fontMetrics(&metrics, e.choose('M', shape_styles[0].spec));
        for (e.scratch_runs.items) |run| try e.shapeSegment(&metrics, bytes, run);
        metrics.line_height = @max(metrics.line_height, metrics.ascent + metrics.descent);
        const data = try packShapeData(e.a, .{
            .hash = h,
            .used = e.shape_clock,
            .prefs = prefs,
            .context_levels = levels != null,
            .metrics = metrics,
            .text = bytes,
            .styles = shape_styles,
            .levels = scratch_levels,
            .cells = e.scratch_cells.items,
            .stops = e.scratch_stops.items,
        });
        // Bound retained shape memory while avoiding thrashing across long timelines.
        if (data.backing.len <= 64 * 1024 and e.shapes.insert(replace, data)) {
            return e.attachColors(data, false, has_color, color_runs);
        }
        return e.attachColors(data, true, has_color, color_runs);
    }
    // Wrapping and final painting must choose the same fallback face and
    // inherit weak scripts (digits, spaces and punctuation) the same way.
    fn prepareRuns(e: *Engine, it: *unicode.Graphemes, bytes: []const u8, shape_styles: []const ShapeStyle, levels: ?[]const u8, comptime purpose: enum { layout, ltr_width }) !void {
        e.scratch_levels.clearRetainingCapacity();
        e.scratch_stops.clearRetainingCapacity();
        e.scratch_cells.clearRetainingCapacity();
        e.scratch_runs.clearRetainingCapacity();
        // hanMeasure has already excluded directional controls, emoji and
        // right-to-left scripts. Its width probes never consume break flags.
        if (purpose == .layout) {
            try e.scratch_levels.resize(e.a, bytes.len);
            const scratch_levels = e.scratch_levels.items;
            if (levels) |lev| @memcpy(scratch_levels, lev) else _ = unicode.bidi.levels(bytes, null, scratch_levels);
        }
        var style_idx: usize = 0;
        var next_break = if (purpose == .layout) unicode.line.next(bytes, 0).end else bytes.len;
        var at: usize = 0;
        while (it.next()) |cluster| {
            while (at >= shape_styles[style_idx].end) style_idx += 1;
            const style = shape_styles[style_idx];
            const span_start = if (style_idx == 0) 0 else shape_styles[style_idx - 1].end;
            if (style.break_before and at == span_start and e.scratch_stops.items.len > 0) {
                e.scratch_stops.items[e.scratch_stops.items.len - 1].legal = true;
            }
            const cp = scalar(cluster);
            var key = e.choose(cp, style.spec);
            // VS16 and joined pictographs request emoji presentation even when
            // the UI font has a monochrome outline for the first scalar.
            if (purpose == .layout and style.placeholder_advance == 0 and cluster.len > 1 and (std.mem.find(u8, cluster, "\u{fe0f}") != null or std.mem.find(u8, cluster, "\u{200d}") != null)) {
                if (e.fonts.familyIndex("Segoe UI Emoji")) |emoji| {
                    if (ft.FT_Get_Char_Index(e.faces.items[emoji].ptr, cp) != 0) {
                        key.face = emoji;
                        key.synth = false;
                        key.oblique = false;
                    }
                }
            }
            var script = hb.hb_unicode_script(hb.hb_unicode_funcs_get_default(), cp);
            const level: u8 = if (purpose == .layout) e.scratch_levels.items[at] else 0;
            const prev = e.scratch_runs.getLastOrNull();
            if (weakScript(script) and prev != null and prev.?.style.placeholder_advance == 0) script = prev.?.script;
            if (prev == null or prev.?.style.placeholder_advance != 0 or style.placeholder_advance != 0 or
                prev.?.key.face != key.face or prev.?.level != level or
                (!weakScript(prev.?.script) and prev.?.script != script) or
                !std.meta.eql(prev.?.style.spec, style.spec))
            {
                try e.scratch_runs.append(e.a, .{ .key = key, .level = level, .script = script, .first = e.scratch_stops.items.len, .end = 0, .style = style });
            }
            const run = &e.scratch_runs.items[e.scratch_runs.items.len - 1];
            if (weakScript(run.script)) run.script = script;
            run.end = e.scratch_stops.items.len + 1;
            const end = at + cluster.len;
            while (next_break < end) next_break = unicode.line.next(bytes, next_break).end;
            const legal = if (style.no_break)
                (if (end < style.end)
                    false
                else if (style.keep_trailing)
                    false
                else if (end < bytes.len and closing(scalar(bytes[end..])))
                    false
                else
                    true)
            else
                end == next_break;
            try e.scratch_stops.append(e.a, .{ .from = at, .to = end, .rtl = level & 1 != 0, .legal = legal });
            at = end;
        }
        reorder(e.scratch_runs.items);
    }

    const ShapeMetrics = struct {
        width: f32 = 0,
        ascent: f32 = 0,
        descent: f32 = 0,
        line_height: f32 = 0,
    };
    fn fontMetrics(e: *Engine, d: *ShapeMetrics, key: Key) !void {
        if (builtin.os.tag == .windows) if (e.faces.items[key.face].native) |native| {
            const m = native.metrics;
            const unit = num(key.size_64) / (64 * num(m.designUnitsPerEm));
            d.ascent = @max(d.ascent, num(m.ascent) * unit);
            d.descent = @max(d.descent, num(m.descent) * unit);
            d.line_height = @max(d.line_height, (num(m.ascent) + num(m.descent) + num(m.lineGap)) * unit);
            return;
        };
        const face = e.faces.items[key.face].ptr;
        const scale = try setSize(face, key.size_64);
        const m = face.*.size.*.metrics;
        d.ascent = @max(d.ascent, num(m.ascender) * scale / 64);
        d.descent = @max(d.descent, -num(m.descender) * scale / 64);
        d.line_height = @max(d.line_height, num(m.height) * scale / 64);
    }
    fn shapeBuffer(font: *hb.hb_font_t, buf: *hb.hb_buffer_t, dir: hb.hb_direction_t, script: hb.hb_script_t, spec: FontSpec) !void {
        hb.hb_buffer_set_direction(buf, dir);
        hb.hb_buffer_set_script(buf, script);
        hb.hb_buffer_guess_segment_properties(buf);
        const features = [_]hb.hb_feature_t{
            .{ .tag = 0x746e756d, .value = @intFromBool(spec.tnum), .start = 0, .end = std.math.maxInt(c_uint) },
            .{ .tag = 0x6c696761, .value = @intFromBool(spec.liga), .start = 0, .end = std.math.maxInt(c_uint) },
        };
        if (hb.hb_shape_full(font, buf, &features, features.len, null) == 0 or hb.hb_buffer_allocation_successful(buf) == 0) return error.ShapeFailed;
    }

    fn shapeSegment(e: *Engine, d: *ShapeMetrics, text_bytes: []const u8, r: Run) !void {
        if (r.style.placeholder_advance > 0) {
            try e.fontMetrics(d, e.choose('M', r.style.spec));
            const stops = e.scratch_stops.items[r.first..r.end];
            const from = stops[0].from;
            const end = stops[stops.len - 1].to;
            const first = e.scratch_cells.items.len;
            const g = Glyph{
                .face_idx = 0,
                .glyph_id = 0,
                .rect = .{ 0, 0, 0, 0 },
                .bearing = .{ 0, 0 },
                .advance = r.style.placeholder_advance,
                .scale = 1,
                .is_color = false,
            };
            try e.scratch_cells.append(e.a, .{
                .start = from,
                .end = end,
                .cp = scalar(text_bytes[from..]),
                .g = g,
                .x = d.width,
                .color = null,
            });
            d.width += g.advance;
            for (stops) |*stop| {
                stop.first = first;
                stop.last = first;
                stop.left = 0;
                stop.right = 1;
            }
            return;
        }
        try e.fontMetrics(d, r.key);
        const stops = e.scratch_stops.items[r.first..r.end];
        const from = stops[0].from;
        const end = stops[stops.len - 1].to;
        const font = e.faces.items[r.key.face].hb_font;
        // Keep native advances in design units until placement. Rounding
        // each glyph to 1/64 px (or a whole pixel) accumulates across a line.
        const native = builtin.os.tag == .windows and e.fonts.system != null and e.faces.items[r.key.face].native != null;
        const positions: u8 = if (native and !r.key.synth and !r.key.oblique)
            e.faces.items[r.key.face].native.?.positions(&e.fonts.system.?, num(r.key.size_64) / 64)
        else if (e.faces.items[r.key.face].ptr.*.face_flags &
            (ft.FT_FACE_FLAG_SCALABLE | ft.FT_FACE_FLAG_FIXED_WIDTH | ft.FT_FACE_FLAG_COLOR) == ft.FT_FACE_FLAG_SCALABLE)
            (if (r.key.size_64 <= 18 * 64) @as(u8, 8) else 4)
        else
            1;
        const scale: c_int = if (native) @intCast(hb.hb_face_get_upem(hb.hb_font_get_face(font)) * 64) else @intCast(r.key.size_64);
        const unit = num(r.key.size_64) / (64 * num(scale));
        hb.hb_font_set_scale(font, scale, scale);
        const buf = e.buffer;
        hb.hb_buffer_clear_contents(buf);
        hb.hb_buffer_add_utf8(buf, text_bytes.ptr, @intCast(text_bytes.len), @intCast(from), @intCast(end - from));
        // Preserve the surrounding segment context from add_utf8 while using
        // Unicode 17 extended graphemes as the smallest possible cluster.
        var input_count: c_uint = 0;
        const inputs = hb.hb_buffer_get_glyph_infos(buf, &input_count);
        var next_stop: usize = 1;
        for (inputs[0..input_count]) |*input| {
            while (next_stop < stops.len and stops[next_stop].from <= input.cluster) next_stop += 1;
            input.cluster = @intCast(stops[next_stop - 1].from);
        }
        const rtl = r.level & 1 != 0;
        const dir: hb.hb_direction_t = if (rtl) hb.HB_DIRECTION_RTL else hb.HB_DIRECTION_LTR;
        try shapeBuffer(font, buf, dir, r.script, r.style.spec);
        var count: c_uint = 0;
        const infos = hb.hb_buffer_get_glyph_infos(buf, &count);
        const pos = hb.hb_buffer_get_glyph_positions(buf, &count);
        // A fixed-pitch face can also be used for ordinary UI text.
        const fixed_hinted = !native and r.key.size_64 <= 18 * 64 and
            (e.faces.items[r.key.face].ptr.*.face_flags & ft.FT_FACE_FLAG_FIXED_WIDTH != 0);
        var i: usize = 0;
        var upper = end;
        while (i < count) {
            const cluster = infos[i].cluster;
            var j = i + 1;
            while (j < count and infos[j].cluster == cluster) j += 1;
            const limit = if (rtl) upper else if (j < count) infos[j].cluster else end;
            upper = cluster;
            const first = e.scratch_cells.items.len;
            const x = d.width;
            for (i..j) |n| {
                var key = r.key;
                key.glyph = infos[n].codepoint;
                const offset = num(pos[n].x_offset) * unit;
                key.phase = glyphPhase(d.width + offset, positions);
                var g = try e.raster(key);
                const hb_adv = num(pos[n].x_advance) * unit;
                // Keep hinted integer cell advances for small fixed-width monospace
                // faces so @round(x) in emitGlyph never squeezes adjacent glyphs together.
                g.advance = if (fixed_hinted and hb_adv > 0 and g.advance > 0) g.advance else hb_adv;
                g.bearing[0] += offset;
                g.bearing[1] += num(pos[n].y_offset) * unit;
                try e.scratch_cells.append(e.a, .{ .start = cluster, .end = limit, .cp = scalar(text_bytes[cluster..]), .g = g, .x = d.width, .color = null });
                d.width += g.advance;
            }
            const lo = stopAt(stops, cluster);
            const hi = stopAt(stops, limit);
            if (hi <= lo) return error.InvalidCluster;
            const group = stops[lo..hi];
            const width = d.width - x;
            var carets: [32]hb.hb_position_t = undefined;
            var ncarets: c_uint = @intCast(@min(group.len - 1, carets.len));
            if (group.len > 1 and j == i + 1)
                _ = hb.hb_ot_layout_get_ligature_carets(font, dir, infos[i].codepoint, 0, &ncarets, &carets)
            else
                ncarets = 0;
            var left: f32 = 0;
            for (0..group.len) |n| {
                const right = if (n + 1 == group.len) 1 else if (ncarets == group.len - 1 and width > 0)
                    std.math.clamp(num(carets[n]) * unit / width, left, 1)
                else
                    num(n + 1) / num(group.len);
                const stop = &group[if (rtl) group.len - 1 - n else n];
                stop.first = first;
                stop.last = e.scratch_cells.items.len - 1;
                stop.left = left;
                stop.right = right;
                left = right;
            }
            i = j;
        }
    }
    fn lookupOrInsertLayout(e: *Engine, field_id: ?u64, bytes: []const u8, spec: FontSpec, max_width: f32, wrap: Wrap, ellipsis: bool) !*CachedLayout {
        const sans, const mono = e.fontKeys();
        const key = LayoutKey{ .spec = spec, .width = max_width, .wrap = wrap, .ellipsis = ellipsis, .sans = sans, .mono = mono };
        const h = key.hash(field_id, bytes);
        const bucket = &e.layouts.buckets[h % e.layouts.buckets.len];
        e.layout_clock +%= 1;
        var replace = &bucket[0];
        var spare: ?*CachedLayout = null;
        for (bucket) |*slot| {
            const entry = slot.* orelse {
                replace = slot;
                continue;
            };
            const matches = entry.hash == h and std.meta.eql(entry.key, key);
            if (matches and std.mem.eql(u8, entry.text, bytes)) {
                entry.used = e.layout_clock;
                entry.recent = true;
                e.layout_hits +|= 1;
                return entry;
            }
            if (matches and field_id != null) {
                replace = slot;
                // Detach before changing capacities so a failed refresh leaves
                // no partial layout or outstanding bytes in the cache.
                if (entry.read_refs == 0 and entry.text.len == bytes.len) {
                    spare = e.layouts.detach(slot);
                    entry.canonical.clearRetainingCapacity();
                    entry.used = e.layout_clock;
                }
                break;
            }
            if (replace.*) |old| if (entry.used < old.used) {
                replace = slot;
            };
        }
        e.layout_misses +|= 1;
        const entry = spare orelse blk: {
            const new = try e.a.create(CachedLayout);
            errdefer e.a.destroy(new);
            new.* = .{
                .key = key,
                .hash = h,
                .text = try e.a.alloc(u8, bytes.len),
                .used = e.layout_clock,
                .canonical = Layout.empty(e.a),
            };
            break :blk new;
        };
        errdefer entry.evict();
        @memcpy(entry.text, bytes);
        try e.wrapInto(&entry.canonical, entry.text, spec, max_width, wrap, ellipsis);
        entry.retired = !e.layouts.insert(replace, entry);
        return entry;
    }

    pub fn layoutLines(e: *Engine, a: A, bytes: []const u8, spec: FontSpec, max_width: f32, wrap: Wrap, ellipsis: bool) !Layout {
        if (bytes.len > 16384) return e.wrapLines(a, bytes, spec, max_width, wrap, ellipsis);
        const entry = try e.lookupOrInsertLayout(null, bytes, spec, max_width, wrap, ellipsis);
        return entry.take(&e.layout_pool, a);
    }

    /// Borrow a cached layout without copying cells, lines, or stops.
    /// Ideal for read-only painting and measurement; survives cache eviction until `deinit()`.
    pub fn layoutLinesReadOnly(e: *Engine, a: A, bytes: []const u8, spec: FontSpec, max_width: f32, wrap: Wrap, ellipsis: bool) !LayoutRef {
        return e.layoutField(a, null, bytes, spec, max_width, wrap, ellipsis);
    }

    /// A stable field ID replaces older revisions with the same layout options.
    /// A null ID shares immutable text by content across the window.
    pub fn layoutField(e: *Engine, a: A, field_id: ?u64, bytes: []const u8, spec: FontSpec, max_width: f32, wrap: Wrap, ellipsis: bool) !LayoutRef {
        if (bytes.len > 16384) return .{ .owned = try e.wrapLines(a, bytes, spec, max_width, wrap, ellipsis) };
        const entry = try e.lookupOrInsertLayout(field_id, bytes, spec, max_width, wrap, ellipsis);
        return entry.borrow();
    }

    /// Owned layout for transient content that must bypass the retained text cache.
    pub fn wrapLines(e: *Engine, a: A, bytes: []const u8, spec: FontSpec, max_width: f32, wrap: Wrap, ellipsis: bool) !Layout {
        var out = Layout.empty(a);
        errdefer out.deinit();
        try e.wrapInto(&out, bytes, spec, max_width, wrap, ellipsis);
        return out;
    }

    fn wrapInto(e: *Engine, out: *Layout, bytes: []const u8, spec: FontSpec, max_width: f32, wrap: Wrap, ellipsis: bool) !void {
        if (!std.unicode.utf8ValidateSlice(bytes)) {
            const clean = try sanitizeUtf8Alloc(e.a, bytes);
            defer e.a.free(clean);
            return e.wrapInto(out, clean, spec, max_width, wrap, ellipsis);
        }
        const limit = if (max_width > 0) max_width else std.math.inf(f32);
        var start: usize = 0;
        while (true) {
            const br = utf8.nextLineBreak(bytes, start);
            const end = if (br) |sep| sep.start else bytes.len;
            var para = try e.shapeSingleLine(bytes[start..end], spec);
            defer para.deinit();
            const stops = para.data.stops;
            var first: usize = 0;
            while (true) {
                var last = stops.len;
                var dots: ?Glyph = null;
                const truncated = ellipsis and (para.width > limit or br != null);
                if (truncated) {
                    var dot = try e.shapeSingleLine("…", spec);
                    defer dot.deinit();
                    if (dot.width <= limit and dot.data.cells.len != 0) dots = dot.data.cells[0].g;
                }
                const available = limit - if (dots) |g| g.advance else 0;
                if ((wrap != .none or truncated) and para.width > available)
                    last = wrapEnd(para, first, available, wrap, truncated);
                const lo = if (first < stops.len) stops[first].from else 0;
                var hi = if (last > first) stops[last - 1].to else lo;
                var line = if (lo == 0 and hi == para.data.text.len) para.retain() else try e.shaped(para.data.text[lo..hi], &.{.{ .end = hi - lo, .spec = spec }}, para.data.levels[lo..hi]);
                defer line.deinit();
                // Joining and kerning can change at the actual line edge.
                while ((wrap != .none or truncated) and line.width > available and last > first + @as(usize, @intFromBool(!truncated))) {
                    const prev = previousBreak(para, first, last, wrap, truncated);
                    if (prev == last) break;
                    last = prev;
                    hi = if (last > first) stops[last - 1].to else lo;
                    const replacement = try e.shaped(para.data.text[lo..hi], &.{.{ .end = hi - lo, .spec = spec }}, para.data.levels[lo..hi]);
                    line.deinit();
                    line = replacement;
                }
                try out.appendLine(line, start + lo, dots);
                if (truncated or last == stops.len) break;
                first = last;
            }
            if (ellipsis) break;
            start = (br orelse break).end;
        }
        out.metrics.line_count = out.lines.items.len;
        out.line_height = @max(out.line_height, out.metrics.ascent + out.metrics.descent);
        out.metrics.height = out.line_height * num(out.metrics.line_count);
    }

    /// Multi-span wrapped paragraph layout with support for inline object
    /// placeholders and mixed ink/weight spans.
    pub fn layoutInlineLines(e: *Engine, a: A, spans: []const InlineSpan, base_spec: FontSpec, max_width: f32, wrap: Wrap) !Layout {
        e.inline_bytes.clearRetainingCapacity();
        e.inline_styles.clearRetainingCapacity();
        for (spans) |span| {
            if (span.text.len == 0) continue;
            try e.inline_bytes.appendSlice(e.a, span.text);
            try e.inline_styles.append(e.a, .{
                .end = e.inline_bytes.items.len,
                .spec = span.spec,
                .color = span.color,
                .placeholder_advance = span.placeholder_advance,
                .no_break = span.no_break,
                .keep_trailing = span.keep_trailing,
                .break_before = span.break_before,
            });
        }
        if (e.inline_bytes.items.len == 0) return e.layoutLines(a, "", base_spec, max_width, wrap, false);
        const bytes = e.inline_bytes.items;
        const styles = e.inline_styles.items;
        if (bytes.len <= 16384 and styles.len <= 256) {
            const sans, const mono = e.fontKeys();
            const key = LayoutKey{ .spec = base_spec, .width = max_width, .wrap = wrap, .ellipsis = false, .sans = sans, .mono = mono };
            var digest = std.hash.Wyhash.init(0x1f3a5b7c);
            digest.update(bytes);
            digest.update(std.mem.asBytes(&[2]f32{ base_spec.px, max_width }));
            digest.update(std.mem.asBytes(&[2]u16{ key.sans, key.mono }));
            digest.update(&.{ @backingInt(base_spec.weight), @intFromBool(base_spec.mono), @intFromBool(base_spec.italic), @intFromBool(base_spec.tnum), @intFromBool(base_spec.liga), @backingInt(wrap) });
            for (styles) |st| {
                digest.update(std.mem.asBytes(&st.end));
                digest.update(std.mem.asBytes(&st.spec.px));
                digest.update(&.{
                    @backingInt(st.spec.weight),
                    @intFromBool(st.spec.italic),
                    @intFromBool(st.spec.mono),
                    @intFromBool(st.spec.tnum),
                    @intFromBool(st.spec.liga),
                    @intFromBool(st.no_break),
                    @intFromBool(st.keep_trailing),
                    @intFromBool(st.break_before),
                });
                if (st.color) |col| digest.update(std.mem.asBytes(&col));
                if (st.placeholder_advance != 0) digest.update(std.mem.asBytes(&st.placeholder_advance));
            }
            const h = digest.final();
            const bucket = &e.inline_layouts.buckets[h % e.inline_layouts.buckets.len];
            e.layout_clock +%= 1;
            var replace = &bucket[0];
            for (bucket) |*slot| {
                const entry = slot.* orelse {
                    replace = slot;
                    continue;
                };
                if (entry.hash == h and std.meta.eql(entry.key, key) and std.mem.eql(u8, entry.text, bytes) and stylesEqual(entry.styles, styles)) {
                    entry.used = e.layout_clock;
                    entry.recent = true;
                    e.layout_hits +|= 1;
                    return entry.take(&e.layout_pool, a);
                }
                if (replace.*) |old| if (entry.used < old.used) {
                    replace = slot;
                };
            }
            e.layout_misses +|= 1;
            const entry = blk: {
                const new = try e.a.create(CachedLayout);
                errdefer e.a.destroy(new);
                const text_copy = try e.a.dupe(u8, bytes);
                errdefer e.a.free(text_copy);
                const styles_copy = try e.a.dupe(Style, styles);
                errdefer e.a.free(styles_copy);
                const canonical = try e.wrapInlineLines(e.a, text_copy, styles_copy, base_spec, max_width, wrap);
                new.* = .{
                    .key = key,
                    .hash = h,
                    .text = text_copy,
                    .styles = styles_copy,
                    .used = e.layout_clock,
                    .canonical = canonical,
                };
                break :blk new;
            };
            entry.retired = !e.inline_layouts.insert(replace, entry);
            return entry.take(&e.layout_pool, a);
        }
        return e.wrapInlineLines(a, bytes, styles, base_spec, max_width, wrap);
    }

    fn wrapInlineLines(e: *Engine, a: A, bytes: []const u8, styles: []const Style, base_spec: FontSpec, max_width: f32, wrap: Wrap) !Layout {
        var tmp = std.heap.ArenaAllocator.init(e.a);
        defer tmp.deinit();
        const ta = tmp.allocator();

        var out = Layout.empty(a);
        errdefer out.deinit();
        const limit = if (max_width > 0) max_width else std.math.inf(f32);
        var start: usize = 0;
        while (true) {
            const br = utf8.nextLineBreak(bytes, start);
            const end = if (br) |sep| sep.start else bytes.len;
            const para_styles = try sliceStyles(ta, styles, start, end, base_spec);
            var para = try e.shaped(bytes[start..end], para_styles, null);
            defer para.deinit();
            const stops = para.data.stops;
            var first: usize = 0;
            while (true) {
                var last = stops.len;
                if (wrap != .none and para.width > limit)
                    last = wrapEnd(para, first, limit, wrap, false);
                const lo = if (first < stops.len) stops[first].from else 0;
                var hi = if (last > first) stops[last - 1].to else lo;
                var line = if (lo == 0 and hi == para.data.text.len)
                    para.retain()
                else blk: {
                    const sub = try sliceStyles(ta, para_styles, lo, hi, base_spec);
                    break :blk try e.shaped(para.data.text[lo..hi], sub, para.data.levels[lo..hi]);
                };
                defer line.deinit();
                while (wrap != .none and line.width > limit and last > first + 1) {
                    const prev = previousBreak(para, first, last, wrap, false);
                    if (prev == last) break;
                    last = prev;
                    hi = if (last > first) stops[last - 1].to else lo;
                    const sub = try sliceStyles(ta, para_styles, lo, hi, base_spec);
                    const replacement = try e.shaped(para.data.text[lo..hi], sub, para.data.levels[lo..hi]);
                    line.deinit();
                    line = replacement;
                }
                try out.appendLine(line, start + lo, null);
                if (last == stops.len) break;
                first = last;
            }
            start = (br orelse break).end;
        }
        out.metrics.line_count = out.lines.items.len;
        out.line_height = @max(out.line_height, out.metrics.ascent + out.metrics.descent);
        out.metrics.height = out.line_height * num(out.metrics.line_count);
        return out;
    }
    pub fn measure(e: *Engine, bytes: []const u8, spec: FontSpec, max_width: f32) !Metrics {
        if (!std.unicode.utf8ValidateSlice(bytes)) {
            const clean = try sanitizeUtf8Alloc(e.a, bytes);
            defer e.a.free(clean);
            return e.measure(clean, spec, max_width);
        }
        if (utf8.nextLineBreak(bytes, 0) == null) {
            var line = try e.shapeSingleLine(bytes, spec);
            defer line.deinit();
            if (max_width <= 0 or line.width <= max_width) return .{
                .width = line.width,
                .height = line.line_height,
                .ascent = line.ascent,
                .descent = line.descent,
                .line_count = 1,
            };
        }
        var l = try e.layoutLinesReadOnly(e.a, bytes, spec, max_width, .word, false);
        defer l.deinit();
        return l.get().metrics;
    }
};
pub const Wrap = enum { none, word, character };
pub const Metrics = struct { width: f32 = 0, height: f32 = 0, line_count: usize = 0, ascent: f32, descent: f32 };
pub const InlineSpan = struct {
    text: []const u8,
    spec: FontSpec = .{},
    color: ?scene.Vec4 = null,
    placeholder_advance: f32 = 0,
    no_break: bool = false,
    keep_trailing: bool = false,
    break_before: bool = false,
};
const Style = struct {
    end: usize,
    spec: FontSpec,
    color: ?scene.Vec4 = null,
    placeholder_advance: f32 = 0,
    no_break: bool = false,
    keep_trailing: bool = false,
    break_before: bool = false,
};
const ShapeStyle = struct {
    end: usize,
    spec: FontSpec,
    placeholder_advance: f32 = 0,
    no_break: bool = false,
    keep_trailing: bool = false,
    break_before: bool = false,

    fn canMerge(a: ShapeStyle, b: ShapeStyle) bool {
        return a.placeholder_advance == 0 and b.placeholder_advance == 0 and
            !a.no_break and !b.no_break and
            !a.keep_trailing and !b.keep_trailing and
            !b.break_before and
            std.meta.eql(a.spec, b.spec);
    }
};
const ColorRun = struct {
    end: usize,
    color: ?scene.Vec4 = null,
};
const ColorOverlay = struct {
    a: A,
    refs: usize = 1,
    runs: []ColorRun,

    fn cacheBytes(o: *const ColorOverlay) usize {
        return @sizeOf(ColorOverlay) + o.runs.len * @sizeOf(ColorRun);
    }

    fn create(a: A, runs: []const ColorRun) !*ColorOverlay {
        const copy = try a.dupe(ColorRun, runs);
        errdefer a.free(copy);
        const self = try a.create(ColorOverlay);
        self.* = .{ .a = a, .runs = copy };
        return self;
    }
    fn retain(o: *ColorOverlay) *ColorOverlay {
        o.refs += 1;
        return o;
    }
    fn release(o: *ColorOverlay) void {
        o.refs -= 1;
        if (o.refs == 0) {
            if (o.runs.len > 0) o.a.free(o.runs);
            o.a.destroy(o);
        }
    }
    fn matches(o: *const ColorOverlay, runs: []const ColorRun) bool {
        if (o.runs.len != runs.len) return false;
        for (o.runs, runs) |x, y| if (!std.meta.eql(x, y)) return false;
        return true;
    }
    fn colorAt(o: *const ColorOverlay, byte: usize) ?scene.Vec4 {
        if (o.runs.len == 0) return null;
        var lo: usize = 0;
        var hi = o.runs.len - 1;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (byte < o.runs[mid].end) hi = mid else lo = mid + 1;
        }
        return o.runs[lo].color;
    }
};
fn shapeStylesEqual(a: []const ShapeStyle, b: []const ShapeStyle) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.meta.eql(x, y)) return false;
    return true;
}
fn sliceStyles(a: A, styles: []const Style, from: usize, to: usize, fallback_spec: FontSpec) ![]Style {
    if (to <= from) {
        const single = try a.alloc(Style, 1);
        single[0] = .{ .end = 0, .spec = fallback_spec };
        return single;
    }
    var out: std.ArrayList(Style) = .empty;
    var prev: usize = 0;
    for (styles) |st| {
        const seg_start = prev;
        const seg_end = st.end;
        prev = seg_end;
        const ov_start = @max(seg_start, from);
        const ov_end = @min(seg_end, to);
        if (ov_end <= ov_start) continue;
        var copy = st;
        copy.end = ov_end - from;
        if (ov_start != seg_start) copy.break_before = false;
        try out.append(a, copy);
    }
    if (out.items.len == 0) try out.append(a, .{ .end = to - from, .spec = fallback_spec });
    return out.items;
}
fn stylesEqual(a: []const Style, b: []const Style) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.meta.eql(x, y)) return false;
    return true;
}
const Cell = struct { cp: u21, start: usize, end: usize, g: Glyph, x: f32, color: ?scene.Vec4 = null };
const Stop = struct {
    from: usize,
    to: usize,
    rtl: bool,
    legal: bool,
    first: usize = 0,
    last: usize = 0,
    left: f32 = 0,
    right: f32 = 1,
    fn bounds(s: Stop, cells: []const Cell) [2]f32 {
        const x = cells[s.first].x;
        const width = cells[s.last].x + cells[s.last].g.advance - x;
        return .{ x + s.left * width, x + s.right * width };
    }
};
fn stopAt(stops: []const Stop, byte: usize) usize {
    var lo: usize = 0;
    var hi = stops.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (stops[mid].from < byte) lo = mid + 1 else hi = mid;
    }
    return lo;
}
fn offsetAt(stops: []const Stop, cells: []const Cell, x: f32, empty: usize) usize {
    var best: f32 = std.math.inf(f32);
    var byte = empty;
    for (stops) |stop| {
        const edges = stop.bounds(cells);
        const left = if (stop.rtl) stop.to else stop.from;
        const right = if (stop.rtl) stop.from else stop.to;
        if (x >= edges[0] and x < edges[1]) return if (x < (edges[0] + edges[1]) * 0.5) left else right;
        for (edges, [2]usize{ left, right }) |edge, off| {
            const distance = @abs(edge - x);
            if (distance < best) {
                best = distance;
                byte = off;
            }
        }
    }
    return byte;
}
fn xAt(stops: []const Stop, cells: []const Cell, byte: usize) f32 {
    if (stops.len == 0) return 0;
    var i = stopAt(stops, byte);
    if (i == stops.len or (i > 0 and stops[i].from > byte)) i -= 1;
    const stop = stops[i];
    return stop.bounds(cells)[@intFromBool((byte >= stop.to) != stop.rtl)];
}
const Run = struct { key: Key, level: u8, script: hb.hb_script_t, first: usize, end: usize, style: ShapeStyle };
fn weakScript(script: hb.hb_script_t) bool {
    return script == hb.HB_SCRIPT_COMMON or script == hb.HB_SCRIPT_INHERITED or script == hb.HB_SCRIPT_UNKNOWN;
}
// UAX #9 L2: reverse contiguous runs at each embedding level.
fn reorder(runs: []Run) void {
    var level: u8 = 0;
    for (runs) |r| level = @max(level, r.level);
    while (level != 0) : (level -= 1) {
        var first: usize = 0;
        for (0..runs.len + 1) |i| {
            if (i < runs.len and runs[i].level >= level) continue;
            std.mem.reverse(Run, runs[first..i]);
            first = i + 1;
        }
    }
}
fn sanitizeUtf8Alloc(a: A, bytes: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try utf8.appendSanitized(a, &out, bytes);
    return out.toOwnedSlice(a);
}
fn scalar(s: []const u8) u21 {
    return if (s.len == 0) 0xfffd else unicode.nextScalar(s).cp;
}
const shape_align = @max(@alignOf(ShapeStyle), @max(@alignOf(Cell), @alignOf(Stop)));

const PackShapeInput = struct {
    hash: u64,
    used: u64,
    prefs: [2]u16,
    context_levels: bool,
    metrics: Engine.ShapeMetrics,
    text: []const u8,
    styles: []const ShapeStyle,
    levels: []const u8,
    cells: []const Cell,
    stops: []const Stop,
};

fn packShapeData(a: A, in: PackShapeInput) !*ShapeData {
    const style_off: usize = 0;
    const cell_off = std.mem.alignForward(usize, style_off + in.styles.len * @sizeOf(ShapeStyle), @alignOf(Cell));
    const stop_off = std.mem.alignForward(usize, cell_off + in.cells.len * @sizeOf(Cell), @alignOf(Stop));
    const text_off = stop_off + in.stops.len * @sizeOf(Stop);
    const level_off = text_off + in.text.len;
    const total = level_off + in.levels.len;
    const backing: []align(shape_align) u8 = if (total > 0) try a.alignedAlloc(u8, .fromByteUnits(shape_align), total) else &.{};
    errdefer if (backing.len > 0) a.free(backing);
    const data = try a.create(ShapeData);
    const styles_dst: []ShapeStyle = if (in.styles.len > 0) @as([*]ShapeStyle, @ptrCast(@alignCast(backing.ptr + style_off)))[0..in.styles.len] else &.{};
    const cells_dst: []Cell = if (in.cells.len > 0) @as([*]Cell, @ptrCast(@alignCast(backing.ptr + cell_off)))[0..in.cells.len] else &.{};
    const stops_dst: []Stop = if (in.stops.len > 0) @as([*]Stop, @ptrCast(@alignCast(backing.ptr + stop_off)))[0..in.stops.len] else &.{};
    const text_dst: []u8 = if (in.text.len > 0) backing[text_off..][0..in.text.len] else &.{};
    const levels_dst: []u8 = if (in.levels.len > 0) backing[level_off..][0..in.levels.len] else &.{};
    if (in.styles.len > 0) @memcpy(styles_dst, in.styles);
    if (in.cells.len > 0) @memcpy(cells_dst, in.cells);
    if (in.stops.len > 0) @memcpy(stops_dst, in.stops);
    if (in.text.len > 0) @memcpy(text_dst, in.text);
    if (in.levels.len > 0) @memcpy(levels_dst, in.levels);
    data.* = .{
        .a = a,
        .backing = backing,
        .hash = in.hash,
        .used = in.used,
        .text = text_dst,
        .styles = styles_dst,
        .levels = levels_dst,
        .context_levels = in.context_levels,
        .prefs = in.prefs,
        .width = in.metrics.width,
        .ascent = in.metrics.ascent,
        .descent = in.metrics.descent,
        .line_height = in.metrics.line_height,
        .cells = cells_dst,
        .stops = stops_dst,
    };
    return data;
}

const ShapeData = struct {
    a: A,
    backing: []align(shape_align) u8 = &.{},
    refs: usize = 1,
    hash: u64 = 0,
    used: u64 = 0,
    recent: bool = false,
    text: []const u8 = "",
    styles: []const ShapeStyle = &.{},
    levels: []const u8 = &.{},
    context_levels: bool,
    prefs: [2]u16,
    width: f32 = 0,
    ascent: f32 = 0,
    descent: f32 = 0,
    line_height: f32 = 0,
    cells: []Cell = &.{},
    stops: []Stop = &.{},
    last_colors: ?*ColorOverlay = null,
    fn cacheBytes(d: *const ShapeData) usize {
        return @sizeOf(ShapeData) + d.backing.len + if (d.last_colors) |ov| ov.cacheBytes() else 0;
    }
    fn evict(d: *ShapeData) void {
        d.release();
    }
    fn line(d: *ShapeData, colors: ?*ColorOverlay) ShapedLine {
        return .{ .data = d, .colors = colors, .width = d.width, .ascent = d.ascent, .descent = d.descent, .line_height = d.line_height };
    }
    fn retainWithColors(d: *ShapeData, colors: ?*ColorOverlay) ShapedLine {
        d.refs += 1;
        return d.line(colors);
    }
    fn retain(d: *ShapeData) ShapedLine {
        return d.retainWithColors(null);
    }
    fn release(d: *ShapeData) void {
        d.refs -= 1;
        if (d.refs == 0) {
            if (d.last_colors) |ov| ov.release();
            if (d.backing.len > 0) d.a.free(d.backing);
            d.a.destroy(d);
        }
    }
};
pub const ShapedRun = ShapedLine;
pub const ShapedLine = struct {
    data: *ShapeData,
    colors: ?*ColorOverlay = null,
    width: f32,
    ascent: f32,
    descent: f32,
    line_height: f32,
    /// Charge each reference conservatively even if several text flows share
    /// one run. Exclude the mutable color cache owned by the text engine.
    pub fn retainedBytes(l: ShapedLine) usize {
        return @sizeOf(ShapeData) + l.data.backing.len + if (l.colors) |ov| ov.cacheBytes() else 0;
    }
    pub fn retain(l: ShapedLine) ShapedLine {
        return l.data.retainWithColors(if (l.colors) |ov| ov.retain() else null);
    }
    pub fn deinit(l: *ShapedLine) void {
        if (l.colors) |ov| ov.release();
        l.data.release();
        l.* = undefined;
    }
    pub fn emit(l: ShapedLine, s: *scene.Scene, x: f32, baseline: f32, color: scene.Vec4) !void {
        // Masks already encode the fractional positions relative to the run.
        const rx = @round(x);
        const rb = snapBaseline(baseline);
        if (l.colors) |ov| {
            for (l.data.cells) |c| try emitGlyph(s, c.g, rx + c.x, rb, ov.colorAt(c.start) orelse color);
        } else {
            for (l.data.cells) |c| try emitGlyph(s, c.g, rx + c.x, rb, color);
        }
    }
    pub fn byteOffsetAtX(l: ShapedLine, x: f32) usize {
        return offsetAt(l.data.stops, l.data.cells, x, 0);
    }
    pub fn xForByteOffset(l: ShapedLine, off: usize) f32 {
        return xAt(l.data.stops, l.data.cells, off);
    }
    pub fn selectionRects(l: ShapedLine, a: A, start: usize, end: usize) ![]scene.Rect {
        var rects: std.ArrayList(scene.Rect) = .empty;
        errdefer rects.deinit(a);
        try appendRects(&rects, a, l.data.stops, l.data.cells, start, end, 0, l.line_height);
        return rects.toOwnedSlice(a);
    }
};
fn closing(cp: u21) bool {
    return switch (cp) {
        '，', '。', '：', '；', '！', '？', '）', '》', '】', '、', '〉', '」', '』', '〕', '］', '｝', '．' => true,
        else => false,
    };
}
fn previousBreak(para: ShapedLine, first: usize, last: usize, wrap: Wrap, trunc: bool) usize {
    const stops = para.data.stops;
    var i = last - 1;
    if (trunc) return i;
    if (wrap == .word) {
        while (i > first) : (i -= 1) if (stops[i - 1].legal) return i;
    }
    i = last - 1;
    while (i > first and closing(scalar(para.data.text[stops[i].from..]))) i -= 1;
    return if (i == first) last else i;
}
fn wrapEnd(para: ShapedLine, first: usize, limit: f32, wrap: Wrap, trunc: bool) usize {
    const d = para.data;
    var i = first;
    var legal = first;
    var width: f32 = 0;
    while (i < d.stops.len) {
        const stop = d.stops[i];
        const edges = stop.bounds(d.cells);
        width += edges[1] - edges[0];
        if (width > limit) break;
        i += 1;
        if (stop.legal) legal = i;
    }
    if (trunc or i == d.stops.len) return i;
    if (wrap == .word and legal > first) return legal;
    i = @max(first + 1, i);
    // An oversized word can split at a grapheme. Keep closing punctuation
    // with its preceding grapheme even if that pair is wider than the viewport.
    while (i < d.stops.len and closing(scalar(d.text[d.stops[i].from..]))) i += 1;
    return i;
}
pub const Line = struct {
    first: usize,
    end: usize,
    from: usize,
    to: usize,
    width: f32,
    dots: ?Glyph,
    stop_first: usize = 0,
    stop_end: usize = 0,
};
const LayoutKey = struct {
    spec: FontSpec,
    width: f32,
    wrap: Wrap,
    ellipsis: bool,
    sans: u16,
    mono: u16,

    fn hash(key: LayoutKey, field_id: ?u64, bytes: []const u8) u64 {
        // Seed a single pass over the text with the layout options. Only
        // hash initialized fields, never the padding in FontSpec.
        const style = std.mem.toBytes([2]u16{ key.sans, key.mono }) ++ [_]u8{
            @backingInt(key.spec.weight), @intFromBool(key.spec.mono),    @intFromBool(key.spec.italic),
            @intFromBool(key.spec.tnum),  @intFromBool(key.spec.liga),    @backingInt(key.wrap),
            @intFromBool(key.ellipsis),   @intFromBool(field_id != null),
        };
        const seed = std.hash.Wyhash.hash(@bitCast([2]f32{ key.spec.px, key.width }), &style);
        // Route revisions of a live field to the same slot. A hit still
        // requires both key and text equality.
        return if (field_id) |id|
            std.hash.Wyhash.hash(seed, std.mem.asBytes(&id))
        else
            std.hash.Wyhash.hash(seed, bytes);
    }
};
const CachedLayout = struct {
    key: LayoutKey,
    hash: u64,
    text: []u8,
    styles: []const Style = &.{},
    used: u64,
    recent: bool = false,
    canonical: Layout,
    read_refs: usize = 0,
    retired: bool = false,

    fn cacheBytes(entry: *const CachedLayout) usize {
        return @sizeOf(CachedLayout) + entry.text.len + entry.styles.len * @sizeOf(Style) + entry.canonical.storageBytes();
    }

    fn evict(entry: *CachedLayout) void {
        entry.retired = true;
        if (entry.read_refs > 0) return;
        const a = entry.canonical.a;
        entry.canonical.deinit();
        if (entry.styles.len > 0) a.free(entry.styles);
        a.free(entry.text);
        a.destroy(entry);
    }
    fn borrow(entry: *CachedLayout) LayoutRef {
        entry.read_refs += 1;
        return .{ .entry = entry };
    }
    fn take(entry: *CachedLayout, pool: *LayoutPool, a: A) !Layout {
        // An oversized layout bypasses the cache. Transfer the only copy
        // directly to the caller instead of cloning all glyph positions.
        if (entry.retired) {
            std.debug.assert(entry.read_refs == 0);
            const owned = entry.canonical;
            entry.canonical = Layout.empty(owned.a);
            entry.evict();
            return owned;
        }
        return pool.copy(&entry.canonical, a);
    }
};

// A lease owns its arrays, so it can survive eviction of the canonical layout.
// The small heap slot remains valid even if an Engine is moved or destroyed.
const LayoutPool = struct {
    const max_bytes = 256 << 10;
    const Slot = struct {
        spare: ?Layout = null, // null while checked out
        retired: bool = false,
    };
    slots: [4]?*Slot = @splat(null),

    fn trim(pool: *LayoutPool, a: A, keep: usize) void {
        for (&pool.slots) |*place| {
            const slot = place.* orelse continue;
            if (slot.spare) |*spare| {
                if (keep != 0 and spare.storageBytes() <= keep) continue;
                spare.deinit();
                a.destroy(slot);
            } else {
                if (keep != 0) continue;
                slot.retired = true;
            }
            place.* = null;
        }
    }

    fn copy(pool: *LayoutPool, src: *const Layout, fallback: A) !Layout {
        var dst = Layout{ .a = fallback, .metrics = src.metrics, .line_height = src.line_height };
        if (src.storageBytes() <= max_bytes) {
            for (&pool.slots) |*place| {
                if (place.*) |slot| {
                    const spare = slot.spare orelse continue;
                    dst = spare;
                    dst.metrics = src.metrics;
                    dst.line_height = src.line_height;
                    slot.spare = null;
                } else {
                    const slot = try src.a.create(Slot);
                    slot.* = .{};
                    place.* = slot;
                    dst.a = src.a;
                }
                dst.owner = place.*;
                break;
            }
        }
        errdefer dst.deinit();
        inline for (.{ "cells", "lines", "stops" }) |field| {
            const list = &@field(dst, field);
            const items = @field(src, field).items;
            list.clearRetainingCapacity();
            try list.appendSlice(dst.a, items);
        }
        return dst;
    }
};

pub const LayoutRef = struct {
    entry: ?*CachedLayout = null,
    owned: ?Layout = null,

    pub fn get(r: *const LayoutRef) *const Layout {
        if (r.entry) |entry| return &entry.canonical;
        return &r.owned.?;
    }
    pub fn deinit(r: *LayoutRef) void {
        if (r.entry) |entry| {
            entry.read_refs -= 1;
            if (entry.retired and entry.read_refs == 0) entry.evict();
        } else if (r.owned) |*owned| {
            owned.deinit();
        }
        r.* = .{};
    }
};

pub const Layout = struct {
    owner: ?*LayoutPool.Slot = null,
    a: A,
    cells: std.ArrayList(Cell) = .empty,
    stops: std.ArrayList(Stop) = .empty,
    lines: std.ArrayList(Line) = .empty,
    metrics: Metrics,
    line_height: f32,
    fn empty(a: A) Layout {
        return .{ .a = a, .metrics = .{ .ascent = 0, .descent = 0 }, .line_height = 0 };
    }

    fn clearRetainingCapacity(l: *Layout) void {
        l.cells.clearRetainingCapacity();
        l.stops.clearRetainingCapacity();
        l.lines.clearRetainingCapacity();
        l.metrics = .{ .ascent = 0, .descent = 0 };
        l.line_height = 0;
    }

    fn storageBytes(l: *const Layout) usize {
        return l.cells.capacity * @sizeOf(Cell) + l.stops.capacity * @sizeOf(Stop) + l.lines.capacity * @sizeOf(Line);
    }

    pub fn deinit(l: *Layout) void {
        if (l.owner) |slot| {
            l.owner = null;
            if (!slot.retired) {
                if (l.storageBytes() > LayoutPool.max_bytes) {
                    l.cells.clearAndFree(l.a);
                    l.lines.clearAndFree(l.a);
                    l.stops.clearAndFree(l.a);
                }
                slot.spare = l.*;
                l.* = undefined;
                return;
            }
            l.a.destroy(slot);
        }
        l.cells.deinit(l.a);
        l.lines.deinit(l.a);
        l.stops.deinit(l.a);
    }
    fn appendLine(l: *Layout, shaped: ShapedLine, from: usize, dots: ?Glyph) !void {
        const d = shaped.data;
        const first = l.cells.items.len;
        const stop_first = l.stops.items.len;
        try l.cells.ensureUnusedCapacity(l.a, d.cells.len);
        try l.stops.ensureUnusedCapacity(l.a, d.stops.len);
        for (d.cells) |cell| {
            var c = cell;
            if (shaped.colors) |ov| c.color = ov.colorAt(cell.start);
            c.start += from;
            c.end += from;
            l.cells.appendAssumeCapacity(c);
        }
        for (d.stops) |stop| {
            var s = stop;
            s.from += from;
            s.to += from;
            s.first += first;
            s.last += first;
            l.stops.appendAssumeCapacity(s);
        }
        const width = shaped.width + if (dots) |g| g.advance else 0;
        try l.lines.append(l.a, .{ .from = from, .to = from + d.text.len, .first = first, .end = l.cells.items.len, .stop_first = stop_first, .stop_end = l.stops.items.len, .width = width, .dots = dots });
        l.metrics.width = @max(l.metrics.width, width);
        l.metrics.ascent = @max(l.metrics.ascent, shaped.ascent);
        l.metrics.descent = @max(l.metrics.descent, shaped.descent);
        l.line_height = @max(l.line_height, shaped.line_height);
    }
    pub fn caretIndexForX(l: Layout, row: usize, x: f32) usize {
        const line = l.lines.items[row];
        return offsetAt(l.stops.items[line.stop_first..line.stop_end], l.cells.items, x, line.from);
    }
    pub fn xForCaretIndex(l: Layout, row: usize, byte: usize) f32 {
        const line = l.lines.items[row];
        return xAt(l.stops.items[line.stop_first..line.stop_end], l.cells.items, byte);
    }
    pub fn selectionRects(l: Layout, a: A, start: usize, end: usize) ![]scene.Rect {
        var rects: std.ArrayList(scene.Rect) = .empty;
        errdefer rects.deinit(a);
        for (l.lines.items, 0..) |line, j| {
            if (@max(start, line.from) >= @min(end, line.to)) continue;
            try appendRects(&rects, a, l.stops.items[line.stop_first..line.stop_end], l.cells.items, start, end, num(j) * l.line_height, l.line_height);
        }
        return rects.toOwnedSlice(a);
    }
    pub fn emitGlyphs(l: Layout, s: *scene.Scene, left: f32, top: f32, ink: scene.Vec4) !void {
        for (l.lines.items, 0..) |line, j| {
            const baseline = snapBaseline(top + l.metrics.ascent + num(j) * l.line_height);
            for (l.cells.items[line.first..line.end]) |c| try emitGlyph(s, c.g, @round(left) + c.x, baseline, c.color orelse ink);
            if (line.dots) |g| try emitGlyph(s, g, @round(left) + line.width - g.advance, baseline, ink);
        }
    }
};
fn byX(_: void, a: scene.Rect, b: scene.Rect) bool {
    return a[0] < b[0];
}
fn appendRects(out: *std.ArrayList(scene.Rect), a: A, stops: []const Stop, cells: []const Cell, start: usize, end: usize, y: f32, height: f32) !void {
    const base = out.items.len;
    for (stops) |stop| {
        if (@max(start, stop.from) >= @min(end, stop.to)) continue;
        const edges = stop.bounds(cells);
        try out.append(a, .{ edges[0], y, edges[1] - edges[0], height });
    }
    std.mem.sort(scene.Rect, out.items[base..], {}, byX);
    var used = base;
    for (out.items[base..]) |r| {
        if (used > base) {
            const prev = &out.items[used - 1];
            if (r[0] <= prev[0] + prev[2] + 0.001) {
                prev[2] = @max(prev[2], r[0] + r[2] - prev[0]);
                continue;
            }
        }
        out.items[used] = r;
        used += 1;
    }
    out.shrinkRetainingCapacity(used);
}
// Keys use eighths of a pixel. Round directly to the font's grid, then
// encode the result. Rounding to eighths first can move a quarter-pixel mask.
fn glyphPhase(x: f32, positions: u8) u3 {
    if (positions <= 1) return 0;
    const snap: u8 = @intFromFloat(@round((x - @floor(x)) * num(positions)));
    return @truncate(snap * (8 / positions));
}

test "grayscale phases respect font grids and carry at the next whole pixel" {
    try std.testing.expectEqual(4, glyphPhase(24.609375, 4));
    try std.testing.expectEqual(5, glyphPhase(24.609375, 8));
    try std.testing.expectEqual(2, glyphPhase(7.32421875, 4));
    try std.testing.expectEqual(0, glyphPhase(3.96, 8));
    try std.testing.expectEqual(6, glyphPhase(-0.25, 4));
    try std.testing.expectEqual(0, glyphPhase(1.5, 1));
}
// A DIP -> pixel round trip at fractional scale can put the same half-pixel
// baseline on either side of a tie (e.g. 764.4999 vs 764.5). Snap with a
// 1/2048 px tolerance so cached scroll strips match newly shaped rows.
fn snapBaseline(y: f32) f32 {
    return @floor(y + (0.5 + 1.0 / 2048.0));
}

test "fractional scale keeps a half-pixel baseline aligned across scroll strips" {
    const t = std.testing;
    try t.expectEqual(785, snapBaseline(784.4999));
    try t.expectEqual(snapBaseline(784.4999) - 75, snapBaseline(709.5));
    try t.expectEqual(snapBaseline(709.5) - 710, snapBaseline(-0.5));
    try t.expectEqual(784, snapBaseline(784.499));
}

fn emitGlyph(s: *scene.Scene, g: Glyph, x: f32, baseline: f32, ink: scene.Vec4) !void {
    const q = g.rect;
    if (q[2] == 0 or q[3] == 0) return;
    try s.glyph(.{ @round(x + g.bearing[0]), @round(baseline - g.bearing[1]), num(q[2]) * g.scale, num(q[3]) * g.scale }, .{ num(q[0]), num(q[1]), num(q[0] + q[2]), num(q[1] + q[3]) }, ink, g.is_color);
}
test "system defaults and independent font overrides survive shaping and reset" {
    const t = std.testing;
    var e = try Engine.init(t.allocator);
    defer e.deinit();
    const spec = FontSpec{ .px = 12.5 };
    const code = FontSpec{ .px = spec.px, .mono = true };
    const sample = "Wi 0123";
    const jetbrains = e.familyIndex("JetBrains Mono") orelse return error.MissingBundledFace;
    try t.expectEqual(e.fonts.sans, e.choose('W', spec).face);
    try t.expectEqual(e.fonts.mono, e.choose('W', code).face);
    try t.expect(e.fonts.sans != jetbrains and e.fonts.mono != jetbrains);
    var initial = try e.layoutLines(t.allocator, sample, spec, 240, .none, false);
    defer initial.deinit();
    if (builtin.os.tag == .windows) {
        try t.expectEqualStrings("Segoe UI", e.faces.items[e.fonts.sans].name());
        try t.expect(e.choose('中', spec).glyph != 0);
    }
    e.preferred_sans = jetbrains;
    try t.expectEqual(jetbrains, e.choose('W', spec).face);
    try t.expectEqual(e.fonts.mono, e.choose('W', code).face);
    var custom = try e.layoutLines(t.allocator, sample, spec, 240, .none, false);
    defer custom.deinit();
    try t.expect(custom.metrics.width != initial.metrics.width);
    for ([_]FontWeight{ .regular, .medium, .semibold, .bold }) |weight| {
        for ([_]bool{ false, true }) |italic| {
            const key = e.choose('M', .{ .weight = weight, .italic = italic });
            const face = e.faces.items[key.face];
            try t.expect(std.mem.startsWith(u8, face.path, "embedded:JetBrains Mono"));
            try t.expectEqual(italic, face.italic());
            try t.expect(!key.synth and !key.oblique);
        }
    }
    e.preferred_mono = e.fonts.sans;
    try t.expectEqual(e.fonts.sans, e.choose('W', code).face);
    try t.expectEqual(jetbrains, e.choose('W', spec).face);
    e.preferred_sans = e.familyIndex("");
    e.preferred_mono = e.familyIndex("");
    try t.expectEqual(initial.metrics.width, (try e.measure(sample, spec, 240)).width);
    try t.expectEqual(e.fonts.mono, e.choose('W', code).face);
}

test "Windows natural metrics keep fractional code advances and primary line metrics on fallback" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const t = std.testing;
    var e = try Engine.init(t.allocator);
    defer e.deinit();
    const spec = FontSpec{ .px = 12.5, .mono = true };
    const code = "git status -sb";
    const face = e.faces.items[e.fonts.mono];
    try t.expect(face.native != null);
    const cell = try e.glyph('g', spec);
    const upem = num(face.native.?.metrics.designUnitsPerEm);
    // Compare against the font's design advance without relying on a
    // particular installed version of Cascadia Mono or Consolas.
    hb.hb_font_set_scale(face.hb_font, @intFromFloat(upem), @intFromFloat(upem));
    const advance = num(hb.hb_font_get_glyph_h_advance(face.hb_font, cell.glyph_id)) * spec.px / upem;
    try t.expectApproxEqAbs(advance, cell.advance, 0.001);
    var line = try e.shapeSingleLine(code, spec);
    defer line.deinit();
    try t.expectApproxEqAbs(advance * code.len, line.width, 0.001);
    for ([_]f32{ 1.25, 1.5 }) |zoom| {
        const scaled = try e.measure(code, .{ .px = spec.px * zoom, .mono = true }, 0);
        try t.expectApproxEqAbs(line.width * zoom, scaled.width, 0.001);
    }
    for (line.data.cells, 0..) |part, i| try t.expectApproxEqAbs(advance * num(i), part.x, 0.001);

    const text = FontSpec{ .px = 14 };
    const chinese = try e.measure("正在运行", text, 0);
    const mixed = try e.measure("正在运行 A", text, 0);
    try t.expectEqual(mixed.ascent, chinese.ascent);
    try t.expectEqual(mixed.descent, chinese.descent);
    try t.expectEqual(mixed.height, chinese.height);
    const cjk = e.choose('构', text);
    try t.expect(e.faces.items[cjk.face].native != null);
    const native = try e.nativeGlyph(cjk) orelse return error.MissingDirectWriteMask;
    try t.expect(native.rect[2] > 0 and native.rect[3] > 0);
    try t.expectEqual(maskHash(&e, native), maskHash(&e, try e.glyph('构', text)));
}

test "ASCII width probes match shaped metrics including kerning and ligatures" {
    const t = std.testing;
    var e = try Engine.init(t.allocator);
    defer e.deinit();
    for ([_]FontSpec{
        .{ .px = 29.5 },
        .{ .px = 13, .tnum = true, .liga = false, .weight = .semibold },
        .{ .px = 21.125, .italic = true },
    }) |spec| {
        const probe = e.asciiMeasure(spec) orelse continue;
        for ([_][]const u8{ "AVATAR V.W. ", "office flash fi ffi fl", "1234 5678 !? + 0 == 42", " (A.42) \"Example\" " }) |bytes| {
            const width = try probe.width(&e, bytes);
            var line = try e.shapeSingleLine(bytes, spec);
            defer line.deinit();
            try t.expectEqual(line.width, width);
            var window = Engine.ProseMeasure.Window{};
            for (0..bytes.len) |from| {
                for (from + 1..bytes.len + 1) |to| {
                    var part = try e.shapeSingleLine(bytes[from..to], spec);
                    defer part.deinit();
                    try t.expectEqual(part.width, try probe.rangeWidth(&e, &window, bytes, from, to));
                }
            }
        }
        const sample = "Testing fi 0.AV! ";
        var large: [4096]u8 = undefined;
        for (&large, 0..) |*ch, i| ch.* = sample[i % sample.len];
        var window = Engine.ProseMeasure.Window{};
        for ([_]usize{ 0, 1840, 2027, 2180, 32 }) |from| {
            var line = try e.shapeSingleLine(large[from..][0..113], spec);
            defer line.deinit();
            try t.expectEqual(line.width, try probe.rangeWidth(&e, &window, &large, from, from + 113));
        }
    }
    if (builtin.os.tag == .macos) try t.expect(e.asciiMeasure(.{ .px = 30 }) != null);
}

test "mixed Han advance windows match independent shaping at every legal byte boundary" {
    const t = std.testing;
    var e = try Engine.init(t.allocator);
    defer e.deinit();
    for ([_][]const u8{ "a\t字", "e\u{301}", "阿拉伯文العربية", "试试🌿", "字\u{fe0f}" }) |other| {
        try t.expect(Engine.hanMeasure(.{ .px = 16 }, other) == null);
    }
    const sample = "第29行：测试 AV fi。（ABC）「字体」A.中文、标点1！";
    var repeated: [sample.len * 48]u8 = undefined;
    for (0..48) |i| @memcpy(repeated[i * sample.len ..][0..sample.len], sample);
    const long: []const u8 = &repeated;
    for ([_]FontSpec{ .{ .px = 29.5 }, .{ .px = 13, .weight = .semibold }, .{ .px = 21, .italic = true } }) |spec| {
        const probe = Engine.hanMeasure(spec, long).?;
        var window = Engine.ProseMeasure.Window{};
        for ([_]usize{ 0, 1980, 2320, 52 }) |base| {
            for (base..base + sample.len) |from| {
                if (long[from] & 0xc0 == 0x80) continue;
                for (from + 1..from + sample.len) |end| {
                    if (long[end] & 0xc0 == 0x80) continue;
                    var line = try e.shapeSingleLine(long[from..end], spec);
                    defer line.deinit();
                    try t.expectEqual(line.width, try probe.rangeWidth(&e, &window, long, from, end));
                }
            }
        }
        if (builtin.os.tag == .macos and spec.px == 29.5) try t.expect(!window.fallback);
    }
}

test "macOS first pictograph uses one color face across text weights" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator);
    defer e.deinit();
    const first = try e.glyph('🌿', .{ .px = 30 });
    const next = try e.glyph('🍂', .{ .px = 30, .weight = .bold });
    try std.testing.expect(first.is_color and next.is_color);
    try std.testing.expect(first.glyph_id != 0 and next.glyph_id != 0);
    try std.testing.expectEqual(first.face_idx, next.face_idx);
    try std.testing.expectEqual(Family.emoji, e.faces.items[first.face_idx].family);
}

test "macOS a table check mark uses the color face on first lookup" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator);
    defer e.deinit();
    const check = try e.glyph('✅', .{ .px = 26 });
    try std.testing.expect(check.is_color and check.glyph_id != 0);
    try std.testing.expectEqual(Family.emoji, e.faces.items[check.face_idx].family);
    try std.testing.expectEqual(check.face_idx, (try e.glyph('🌿', .{ .px = 28, .weight = .bold })).face_idx);
    try std.testing.expectEqual(check.face_idx, (try e.glyph('❌', .{ .px = 26 })).face_idx);
}

test "explicit Segoe and YaHei preferences resolve real Windows weight siblings" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator);
    defer e.deinit();
    e.preferred_sans = e.familyIndex("Segoe UI") orelse return error.MissingSegoe;
    for ([_]FontWeight{ .semibold, .bold }, [_]Family{ .semibold, .bold }) |weight, family| {
        const latin = e.choose('M', .{ .weight = weight });
        try std.testing.expectEqual(family, e.faces.items[latin.face].family);
        try std.testing.expect(!latin.synth);
        const cjk = e.choose('设', .{ .weight = weight });
        try std.testing.expectEqual(Family.cjk_bold, e.faces.items[cjk.face].family);
        try std.testing.expect(!cjk.synth);
    }
    const base = e.faces.items[e.preferred_sans.?];
    if (base.variants.get(.medium)) |medium| try std.testing.expectEqual(medium, e.choose('M', .{ .weight = .medium }).face);
    e.preferred_sans = e.familyIndex("Microsoft YaHei") orelse return error.MissingYaHei;
    const chosen = e.choose('设', .{ .weight = .semibold });
    try std.testing.expectEqual(Family.cjk_bold, e.faces.items[chosen.face].family);
    try std.testing.expect(!chosen.synth);
}

test "DirectWrite opens installed families, resolves collection faces and uses real and simulated italics" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator);
    defer e.deinit();
    try std.testing.expect(e.fonts.system != null);
    e.preferred_sans = e.familyIndex("Times New Roman") orelse return error.MissingInstalledFont;
    const normal = try e.glyph('A', .{ .px = 32 });
    const italic = try e.glyph('A', .{ .px = 32, .italic = true });
    try std.testing.expect(normal.face_idx != italic.face_idx);
    try std.testing.expect(e.faces.items[italic.face_idx].italic());
    try std.testing.expect(maskHash(&e, normal) != maskHash(&e, italic));
    for ([_]u21{ '界', '😀' }) |cp| {
        const fallback = try e.glyph(cp, .{ .px = 32 });
        try std.testing.expect(fallback.glyph_id != 0 and fallback.face_idx != normal.face_idx);
    }
    e.preferred_sans = e.familyIndex("Microsoft YaHei") orelse return error.MissingYaHei;
    const upright = try e.glyph('界', .{ .px = 30 });
    const slant = e.choose('界', .{ .px = 30, .italic = true });
    try std.testing.expect(slant.oblique or e.faces.items[slant.face].italic());
    try std.testing.expect(maskHash(&e, upright) != maskHash(&e, try e.raster(slant)));
}
fn maskHash(e: *Engine, g: Glyph) u64 {
    var hash = std.hash.Wyhash.init(0);
    for (0..g.rect[3]) |row| {
        const pos = (g.rect[1] + row) * e.mask.width + g.rect[0];
        hash.update(e.mask.pixels[pos..][0..g.rect[2]]);
    }
    return hash.final();
}

test "OpenType kerning, tabular figures and ligature grapheme carets survive cache trimming" {
    var e = try Engine.init(std.testing.allocator);
    defer e.deinit();
    if (builtin.os.tag == .windows) e.preferred_sans = e.familyIndex("Times New Roman") orelse return error.MissingInstalledFont;
    const spec: FontSpec = .{ .px = 36 };
    for ([_][]const u8{ "AV", "To" }) |pair| {
        var shaped = try e.shapeRun(pair, spec);
        defer shaped.deinit();
        var a = try e.shapeRun(pair[0..1], spec);
        defer a.deinit();
        var b = try e.shapeRun(pair[1..2], spec);
        defer b.deinit();
        try std.testing.expect(shaped.width < a.width + b.width);
        var colored = try e.shapeInline(&.{ .{ .text = pair[0..1], .spec = spec }, .{ .text = pair[1..2], .spec = spec, .color = .{ 1, 0, 0, 1 } } });
        defer colored.deinit();
        try std.testing.expectEqual(shaped.width, colored.width);
    }
    e.preferred_sans = e.familyIndex("Segoe UI");
    var zero = try e.shapeSingleLine("0", .{ .px = 30, .tnum = true });
    defer zero.deinit();
    for ("123456789") |digit| {
        var line = try e.shapeSingleLine(&.{digit}, .{ .px = 30, .tnum = true });
        defer line.deinit();
        try std.testing.expectEqual(zero.width, line.width);
    }
    // Calibri exposes standard Latin ligatures. Segoe UI uses discretionary ligatures.
    if (builtin.os.tag == .windows) {
        e.preferred_sans = e.familyIndex("Calibri") orelse return error.MissingInstalledFont;
    } else if (builtin.os.tag == .macos) {
        e.preferred_sans = e.familyIndex("Palatino") orelse e.familyIndex("Times New Roman") orelse e.familyIndex("Georgia");
    } else {
        // The Linux default sans is Inter when installed, and Inter has no
        // standard fi ligature. DejaVu Sans and Noto Sans have one.
        e.preferred_sans = e.familyIndex("DejaVu Sans") orelse e.familyIndex("Noto Sans") orelse return error.MissingInstalledFont;
    }
    var fi = try e.shapeSingleLine("fi", spec);
    defer fi.deinit();
    var separate = try e.shapeSingleLine("fi", .{ .px = spec.px, .liga = false });
    defer separate.deinit();
    try std.testing.expect(fi.data.cells.len < separate.data.cells.len);
    var same = try e.shapeSingleLine("fi", spec);
    defer same.deinit();
    try std.testing.expect(same.data == fi.data);
    e.trimShapeCache();
    const middle = fi.xForByteOffset(1);
    try std.testing.expect(middle > 0 and middle < fi.width);
    try std.testing.expectEqual(@as(usize, 1), fi.byteOffsetAtX(middle));
}

test "Unicode wrapping keeps closing punctuation and extended graphemes intact at narrow widths" {
    const a = std.testing.allocator;
    var e = try Engine.init(a);
    defer e.deinit();
    const sample = "构建最新的zip包，请稍候。";
    for ([_]f32{ 1, 18, 25, 39, 50, 64, 91 }) |limit| {
        var layout = try e.layoutLines(a, sample, .{ .px = 18 }, limit, .word, false);
        defer layout.deinit();
        var consumed: usize = 0;
        for (layout.lines.items) |line| {
            try std.testing.expectEqual(consumed, line.from);
            try std.testing.expect(line.to > line.from and !closing(scalar(sample[line.from..])));
            consumed = line.to;
        }
        try std.testing.expectEqual(sample.len, consumed);
    }
    const sample2 = "é👩‍💻yx";
    var narrow = try e.layoutLines(a, sample2, .{}, 1, .word, false);
    defer narrow.deinit();
    var it = try unicode.graphemes(sample2);
    for (narrow.lines.items) |line| try std.testing.expectEqualStrings(it.next().?, sample2[line.from..line.to]);
    try std.testing.expect(it.next() == null);
    var breaks = try e.layoutLines(a, "a\r\nb\u{2028}", .{}, 0, .word, false);
    defer breaks.deinit();
    try std.testing.expectEqual(@as(usize, 3), breaks.lines.items.len);
    try std.testing.expectEqual(@as(usize, 3), breaks.lines.items[1].from);
}

test "visual bidi ordering, disjoint selection and grapheme offsets across styled spans" {
    const a = std.testing.allocator;
    var e = try Engine.init(a);
    defer e.deinit();
    var line = try e.shapeInline(&.{ .{ .text = "A " }, .{ .text = "אבג", .spec = .{ .weight = .bold } }, .{ .text = " X" } });
    defer line.deinit();
    try std.testing.expect(line.xForByteOffset(2) > line.xForByteOffset(4));
    try std.testing.expectEqual(@as(usize, 4), line.byteOffsetAtX(line.xForByteOffset(4)));
    const rects = try line.selectionRects(a, 0, 4);
    defer a.free(rects);
    try std.testing.expectEqual(@as(usize, 2), rects.len);
    try std.testing.expect(rects[0][0] + rects[0][2] < rects[1][0]);
    try std.testing.expectApproxEqAbs(line.width, line.xForByteOffset("A אבג X".len), 0.001);
}

test "Windows Fonts fallback retains CJK, emoji and real italic variants without a DirectWrite lookup" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator);
    defer e.deinit();
    const system = e.fonts.system;
    e.fonts.system = null;
    defer e.fonts.system = system;
    e.preferred_mono = e.familyIndex("Consolas") orelse return error.MissingConsolas;
    const italic = try e.glyph('a', .{ .mono = true, .italic = true });
    try std.testing.expect(e.faces.items[italic.face_idx].italic());
    for ([_]u21{ '界', '😀' }) |cp| {
        const g = try e.glyph(cp, .{});
        try std.testing.expect(g.glyph_id != 0);
    }
    e.preferred_sans = e.familyIndex("Segoe UI");
    const medium = e.choose('A', .{ .weight = .medium });
    if (std.ascii.endsWithIgnoreCase(e.faces.items[medium.face].path, "SegUIVar.ttf"))
        try std.testing.expectApproxEqAbs(@as(f32, 500), e.faces.items[medium.face].actual_weight, 1);
}

test "warm multi-span shaping reuses its buffers without allocating" {
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var e = try Engine.init(counter.allocator());
    defer e.deinit();
    const spans = [_]InlineSpan{ .{ .text = "Hello " }, .{ .text = "界", .spec = .{ .italic = true } } };
    var original = try e.shapeInline(&spans);
    defer original.deinit();
    counter.fail_index = counter.alloc_index;
    var replay = try e.shapeInline(&spans);
    defer replay.deinit();
    try std.testing.expect(original.data == replay.data and !counter.has_induced_failure);
}

test "warm wrapped layouts reuse storage and retain independent editable positions" {
    const a = std.testing.allocator;
    var e = try Engine.init(a);
    defer e.deinit();
    const bytes = "unchanged paragraph with several wrapped lines";
    var first = try e.layoutLines(a, bytes, .{}, 80, .word, false);
    const original = first.cells.items[0].x;
    const address = first.cells.items.ptr;
    first.cells.items[0].x += 12;
    first.deinit();
    var next = try e.layoutLines(std.testing.failing_allocator, bytes, .{}, 80, .word, false);
    defer next.deinit();
    try std.testing.expect(address == next.cells.items.ptr);
    try std.testing.expectEqual(original, next.cells.items[0].x);
    try std.testing.expect(next.lines.items.len > 1);
    e.trimShapeCache();
    try std.testing.expectEqual(original, next.cells.items[0].x);
}

test "mutable layouts share storage across different keys but never across live leases" {
    const t = std.testing;
    const a = t.allocator;
    var e = try Engine.init(a);
    var active = true;
    defer if (active) e.deinit();
    var first = try e.layoutLines(a, "first message", .{}, 90, .word, false);
    const ptr = first.cells.items.ptr;
    first.deinit();
    var second = try e.layoutLines(a, "two", .{}, 220, .word, false);
    defer second.deinit();
    try t.expectEqual(ptr, second.cells.items.ptr);
    var same = try e.layoutLines(a, "two", .{}, 220, .word, false);
    defer same.deinit();
    try t.expect(same.cells.items.ptr != second.cells.items.ptr);
    second.cells.items[0].x += 20;
    e.trimIdle();
    e.deinit();
    active = false;
    try t.expectEqual(same.cells.items[0].x + 20, second.cells.items[0].x);
}

test "byte eviction preserves a mutable lease and its independent read-only layout" {
    const t = std.testing;
    const a = t.allocator;
    var e = try Engine.init(a);
    defer e.deinit();
    var bytes: [1024]u8 = @splat('a');
    var borrowed = try e.layoutLinesReadOnly(a, &bytes, .{}, 120, .word, false);
    defer borrowed.deinit();
    var edited = try e.layoutLines(a, &bytes, .{}, 120, .word, false);
    defer edited.deinit();
    const origin = borrowed.get().cells.items[0].x;
    edited.cells.items[0].x += 9;
    for (0..64) |i| {
        _ = try std.fmt.bufPrint(&bytes, "line {d:0>3}", .{i});
        var other = try e.layoutLinesReadOnly(a, &bytes, .{}, 120, .word, false);
        other.deinit();
        try t.expect(e.layouts.bytes <= Engine.layout_budget);
        try t.expect(e.shapes.bytes <= Engine.shape_budget);
    }
    try t.expect(borrowed.entry.?.retired);
    try t.expectEqual(origin, borrowed.get().cells.items[0].x);
    try t.expectEqual(origin + 9, edited.cells.items[0].x);
    e.trimIdle();
    try t.expect(e.layouts.bytes <= Engine.layout_budget / 4);
}

test "plain and styled paragraphs share mandatory breaks and byte offsets" {
    const t = std.testing;
    const a = t.allocator;
    var e = try Engine.init(a);
    defer e.deinit();
    const part1 = "a\r";
    const part2 = "\n中\u{85}\u{2028}🌿\u{2029}";
    const bytes = part1 ++ part2;
    var plain = try e.wrapLines(a, bytes, .{}, 500, .word, false);
    defer plain.deinit();
    var styled = try e.layoutInlineLines(a, &.{
        .{ .text = part1, .spec = .{} },
        .{ .text = part2, .spec = .{ .weight = .bold } },
    }, .{}, 500, .word);
    defer styled.deinit();
    const parts = [_][]const u8{ "a", "中", "", "🌿", "" };
    try t.expectEqual(parts.len, (try e.measure(bytes, .{}, 500)).line_count);
    try t.expectEqual(parts.len, plain.lines.items.len);
    try t.expectEqual(parts.len, styled.lines.items.len);
    for (parts, plain.lines.items, styled.lines.items) |expected, line, span| {
        try t.expectEqualStrings(expected, bytes[line.from..line.to]);
        try t.expectEqual(line.from, span.from);
        try t.expectEqual(line.to, span.to);
    }
}

test "invalid and truncated UTF-8 bytes sanitize gracefully without failing shaping or wrapping" {
    const a = std.testing.allocator;
    var e = try Engine.init(a);
    defer e.deinit();
    const bad = "ok\xff\xfe\x80mid\xe4\xb8end";
    var single = try e.shapeSingleLine(bad, .{ .px = 14 });
    defer single.deinit();
    try std.testing.expect(single.width > 0);
    var multi = try e.shapeInline(&.{ .{ .text = "hi\xff" }, .{ .text = "\x80界\xe4", .spec = .{ .weight = .bold } } });
    defer multi.deinit();
    try std.testing.expect(multi.width > 0);
    var wrapped = try e.layoutLines(a, bad, .{ .px = 14 }, 60, .word, false);
    defer wrapped.deinit();
    try std.testing.expect(wrapped.lines.items.len >= 1);
    const metrics = try e.measure(bad, .{ .px = 14 }, 60);
    try std.testing.expect(metrics.width > 0 and metrics.line_count >= 1);
}

fn maskCenterX(e: *Engine, g: Glyph) f32 {
    var mass: f32 = 0;
    var moment: f32 = 0;
    for (0..g.rect[3]) |y| {
        const pos = (g.rect[1] + y) * e.mask.width + g.rect[0];
        for (e.mask.pixels[pos..][0..g.rect[2]], 0..) |alpha, x| {
            mass += num(alpha);
            moment += num(x) * num(alpha);
        }
    }
    return moment / mass;
}

test "small proportional labels preserve shaped letter and digit spacing at fractional origins" {
    const a = std.testing.allocator;
    var e = try Engine.init(a);
    defer e.deinit();
    // Exercise the FreeType path even on systems with native static fonts.
    const idx = e.choose('O', .{ .weight = .medium }).face;
    const saved = e.faces.items[idx].native;
    e.faces.items[idx].native = null;
    defer e.faces.items[idx].native = saved;
    for ([_][]const u8{ "OpenCode", "DigitalOcean", "GitLab Duo", "Kephal-Setup-windows-amd64.exe", "0123456789" }) |sample| {
        for ([_]f32{ 12.5, 15.625, 18.75 }) |px| {
            const spec = FontSpec{ .px = px, .weight = .medium };
            var line = try e.shapeSingleLine(sample, spec);
            defer line.deinit();
            var out = scene.Scene.init(a, 600, 50, .{ 0, 0, 0, 0 });
            defer out.deinit();
            try line.emit(&out, 10.49, 30, .{ 1, 1, 1, 1 });
            var i: usize = 0;
            for (line.data.cells) |cell| {
                if (cell.g.rect[2] == 0) continue;
                const base = try e.glyph(cell.cp, spec);
                const actual = out.items.items[i].i.rect[0] + maskCenterX(&e, cell.g);
                const expected = 10 + cell.x + base.bearing[0] + maskCenterX(&e, base);
                // Include quantization of the grayscale mask as well as the pen.
                try std.testing.expectApproxEqAbs(expected, actual, 0.2);
                i += 1;
            }
            try std.testing.expect(i > 0);
        }
    }
}

test "bundled small monospace keeps solid stems and integer non-overlapping advances" {
    const a = std.testing.allocator;
    var e = try Engine.init(a);
    defer e.deinit();
    e.preferred_mono = e.familyIndex("JetBrains Mono") orelse return error.MissingBundledFace;
    const mono_small = FontSpec{ .px = 11.5, .mono = true };
    const u_glyph = try e.glyph('u', mono_small);
    try std.testing.expect(u_glyph.rect[2] >= 4 and u_glyph.rect[3] >= 5);
    // Check both left and right vertical stems of 'u' at mid-height stay solid
    // (under vertical-only FT_LOAD_TARGET_LIGHT at 11.5px, the left stem faded out).
    const mid_y = u_glyph.rect[1] + u_glyph.rect[3] / 2;
    const row = e.mask.pixels[mid_y * e.mask.width + u_glyph.rect[0] ..][0..u_glyph.rect[2]];
    const half = row.len / 2;
    var left_peak: u8 = 0;
    var right_peak: u8 = 0;
    for (row[0..half]) |v| left_peak = @max(left_peak, v);
    for (row[half..]) |v| right_peak = @max(right_peak, v);
    try std.testing.expect(left_peak >= 170 and right_peak >= 170);

    // Shaped small monospace line uses exact uniform integer cell advances so
    // adjacent glyphs ('r'+'e', 'i'+'t', 'f'+'o') never collide on pixel rounding.
    var line = try e.shapeSingleLine("agy exited before returning a response.", mono_small);
    defer line.deinit();
    const first_adv = line.data.cells[0].g.advance;
    try std.testing.expectEqual(@round(first_adv), first_adv);
    for (line.data.cells) |cell| {
        try std.testing.expectEqual(first_adv, cell.g.advance);
    }
    // Verify consecutive non-space glyphs do not overlap horizontally on screen.
    var prev_right: f32 = -1e9;
    for (line.data.cells) |cell| {
        if (cell.g.rect[2] == 0) continue;
        const left = @round(cell.x + cell.g.bearing[0]);
        try std.testing.expect(left >= prev_right);
        prev_right = left + num(cell.g.rect[2]) * cell.g.scale;
    }

    // Small monospace ligatures and box-drawing characters shape cleanly.
    var liga = try e.shapeSingleLine("a -> b != c === d ┌─┐", .{ .px = 12, .mono = true });
    defer liga.deinit();
    try std.testing.expect(liga.width > 0);
}

test "layoutInlineLines reserves placeholder advance without drawing glyphs and keeps tokens together across wraps" {
    const a = std.testing.allocator;
    var e = try Engine.init(a);
    defer e.deinit();
    const spec = FontSpec{ .px = 14 };
    const blue: scene.Vec4 = .{ 0.14, 0.35, 0.82, 1 };
    const spans = [_]InlineSpan{
        .{ .text = "继续 ", .spec = spec },
        .{ .text = "\u{FFFC}", .spec = spec, .color = blue, .placeholder_advance = 20, .no_break = true, .keep_trailing = true, .break_before = true },
        .{ .text = "将客户端侧改为 Rust", .spec = .{ .px = 14, .weight = .medium }, .color = blue, .no_break = true },
        .{ .text = "\n下一行\n", .spec = spec },
    };
    var layout = try e.layoutInlineLines(a, &spans, spec, 400, .word);
    defer layout.deinit();
    // "继续 <icon>将客户端侧改为 Rust", "下一行", trailing empty line after '\n'.
    try std.testing.expectEqual(@as(usize, 3), layout.lines.items.len);
    const icon_byte = "继续 ".len;
    const icon_x = layout.xForCaretIndex(0, icon_byte);
    const title_x = layout.xForCaretIndex(0, icon_byte + "\u{FFFC}".len);
    try std.testing.expectApproxEqAbs(@as(f32, 20), title_x - icon_x, 0.01);

    // Narrow width that fits the token on its own line but not after the prefix:
    // wraps cleanly BEFORE the icon, keeping icon + title intact on line 2.
    const prefix_w = icon_x;
    const token_w = layout.lines.items[0].width - icon_x;
    var wrapped = try e.layoutInlineLines(a, &spans, spec, @max(token_w + 6, prefix_w + 10), .word);
    defer wrapped.deinit();
    try std.testing.expectEqual(@as(usize, 4), wrapped.lines.items.len);
    try std.testing.expectEqual(icon_byte, wrapped.lines.items[1].from);
    try std.testing.expectApproxEqAbs(@as(f32, 0), wrapped.xForCaretIndex(1, icon_byte), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 20), wrapped.xForCaretIndex(1, icon_byte + "\u{FFFC}".len), 0.01);

    // Placeholder emits zero glyph quads into the Scene while title glyphs carry the blue ink.
    var out = scene.Scene.init(a, 500, 120, .{ 1, 1, 1, 1 });
    defer out.deinit();
    try layout.emitGlyphs(&out, 0, 0, .{ 0, 0, 0, 1 });
    var blue_glyphs: usize = 0;
    for (out.items.items) |it| {
        if (@abs(it.i.color[2] - blue[2]) < 0.02 and @abs(it.i.color[0] - blue[0]) < 0.02) blue_glyphs += 1;
    }
    try std.testing.expect(blue_glyphs >= 8);
}

test "color-only span changes share ShapeData without re-shaping" {
    const a = std.testing.allocator;
    var e = try Engine.init(a);
    defer e.deinit();
    const spec = FontSpec{ .px = 14, .mono = true };
    const red: scene.Vec4 = .{ 1, 0, 0, 1 };
    const green: scene.Vec4 = .{ 0, 1, 0, 1 };
    const blue: scene.Vec4 = .{ 0, 0, 1, 1 };
    var plain = try e.shapeSingleLine("const x = 42;", spec);
    defer plain.deinit();
    var dark = try e.shapeInline(&.{
        .{ .text = "const", .spec = spec, .color = red },
        .{ .text = " x = ", .spec = spec },
        .{ .text = "42;", .spec = spec, .color = green },
    });
    defer dark.deinit();
    var light = try e.shapeInline(&.{
        .{ .text = "const", .spec = spec, .color = blue },
        .{ .text = " x = ", .spec = spec },
        .{ .text = "42;", .spec = spec, .color = red },
    });
    defer light.deinit();
    try std.testing.expect(plain.data == dark.data);
    try std.testing.expect(dark.data == light.data);
    var out = scene.Scene.init(a, 400, 40, .{ 0, 0, 0, 1 });
    defer out.deinit();
    try light.emit(&out, 0, 20, .{ 1, 1, 1, 1 });
    try std.testing.expect(out.items.items.len > 0);
    try std.testing.expectApproxEqAbs(blue[2], out.items.items[0].i.color[2], 0.01);
}

test "plain text and live fields retain independent layouts across width changes" {
    const t = std.testing;
    const a = t.allocator;
    var e = try Engine.init(a);
    defer e.deinit();
    const bytes = "one two three four five";
    var plain = try e.layoutLinesReadOnly(a, bytes, .{}, 800, .word, false);
    defer plain.deinit();
    var narrow = try e.layoutField(a, 10, bytes, .{}, 36, .word, false);
    defer narrow.deinit();
    var wide = try e.layoutField(a, 10, "first\nsecond", .{}, 800, .word, false);
    defer wide.deinit();
    try t.expectEqual(1, plain.get().lines.items.len);
    try t.expect(narrow.get().lines.items.len > 1);
    try t.expectEqual(2, wide.get().lines.items.len);
    var again = try e.layoutField(a, 10, bytes, .{}, 36, .word, false);
    defer again.deinit();
    try t.expect(again.get() == narrow.get());
}

test "replacing a live field preserves borrowed selection and survives trim" {
    const t = std.testing;
    const a = t.allocator;
    var e = try Engine.init(a);
    defer e.deinit();
    var old = try e.layoutField(a, 41, "abc\ndef", .{}, 800, .word, false);
    defer old.deinit();
    const rects = try old.get().selectionRects(a, 1, 6);
    defer a.free(rects);
    try t.expectEqual(2, rects.len);
    var next = try e.layoutField(a, 41, "1234567", .{}, 800, .word, false);
    defer next.deinit();
    try t.expectEqual(1, next.get().lines.items.len);
    var same = try e.layoutField(a, 41, "1234567", .{}, 800, .word, false);
    defer same.deinit();
    try t.expect(same.get() == next.get());
    e.trimShapeCache();
    try t.expectEqual(2, old.get().lines.items.len);
    try t.expectEqual(7, next.get().caretIndexForX(0, 1000));
    const after = try old.get().selectionRects(a, 1, 6);
    defer a.free(after);
    try t.expectEqualSlices(scene.Rect, rects, after);
}

test "a live field reuses warm layout buffers and retains only one revision" {
    const t = std.testing;
    var counter = t.FailingAllocator.init(t.allocator, .{});
    const a = counter.allocator();
    var e = try Engine.init(a);
    defer e.deinit();
    var first = try e.layoutField(a, 7, "case 001", .{}, 800, .word, false);
    const space = e.layouts.bytes;
    first.deinit();
    var shaped = try e.shapeSingleLine("case 002", .{});
    defer shaped.deinit();
    counter.fail_index = counter.alloc_index;
    var second = try e.layoutField(a, 7, "case 002", .{}, 800, .word, false);
    try t.expect(!counter.has_induced_failure);
    try t.expectEqual(space, e.layouts.bytes);
    try t.expectEqual(shaped.width, second.get().metrics.width);
    second.deinit();
    counter.fail_index = std.math.maxInt(usize);
    var larger = try e.layoutField(a, 7, "case 003\nsecond row", .{}, 800, .word, false);
    defer larger.deinit();
    try t.expectEqual(2, larger.get().lines.items.len);
    try t.expectEqual(larger.entry.?.cacheBytes(), e.layouts.bytes);
}

test "failed live layout refresh drops incomplete buffers and can retry" {
    const t = std.testing;
    var counter = t.FailingAllocator.init(t.allocator, .{});
    const a = counter.allocator();
    var e = try Engine.init(a);
    defer e.deinit();
    var first = try e.layoutField(a, 5, "ok", .{}, 800, .word, false);
    first.deinit();
    counter.fail_index = counter.alloc_index;
    try t.expectError(error.OutOfMemory, e.layoutField(a, 5, "x\xff", .{}, 800, .word, false));
    try t.expectEqual(0, e.layouts.bytes);
    counter.fail_index = std.math.maxInt(usize);
    var retry = try e.layoutField(a, 5, "x\xff", .{}, 800, .word, false);
    defer retry.deinit();
    try t.expectEqual(2, retry.get().stops.items.len);
}

test "layoutLinesReadOnly and layoutInlineLines hit cache without allocations and survive trimShapeCache" {
    const a = std.testing.allocator;
    var e = try Engine.init(a);
    defer e.deinit();
    const bytes = "read-only borrowed layout survives eviction without copying";
    var first = try e.layoutLinesReadOnly(a, bytes, .{ .px = 14 }, 120, .word, false);
    const addr = first.get().cells.items.ptr;
    const count = first.get().lines.items.len;
    try std.testing.expect(count > 1);
    var second = try e.layoutLinesReadOnly(std.testing.failing_allocator, bytes, .{ .px = 14 }, 120, .word, false);
    try std.testing.expectEqual(addr, second.get().cells.items.ptr);
    e.trimShapeCache();
    try std.testing.expectEqual(count, first.get().lines.items.len);
    first.deinit();
    second.deinit();

    const spec = FontSpec{ .px = 14 };
    const spans = [_]InlineSpan{
        .{ .text = "Hello ", .spec = spec },
        .{ .text = "world", .spec = .{ .px = 14, .weight = .bold }, .color = .{ 0.2, 0.5, 0.9, 1 } },
    };
    var in1 = try e.layoutInlineLines(a, &spans, spec, 200, .word);
    const in_ptr = in1.cells.items.ptr;
    in1.deinit();
    var in2 = try e.layoutInlineLines(std.testing.failing_allocator, &spans, spec, 200, .word);
    defer in2.deinit();
    try std.testing.expectEqual(in_ptr, in2.cells.items.ptr);
}

test "glyph atlases keep old coordinates and clear padding across height and width growth" {
    const t = std.testing;
    const a = t.allocator;
    try t.expectError(error.GlyphTooLarge, glyphRect(1, 16383));
    for ([_]u32{ 1, 4 }) |bpp| {
        var at = Atlas{ .width = 16, .bpp = bpp };
        defer at.releasePixels(a);
        const first = try at.reserve(a, 12, 4094);
        const mark = first[1] * at.width + first[0];
        at.pixels[mark * bpp] = 123;
        const second = try at.reserve(a, 12, 4100);
        try t.expect(at.height >= second[1] + 4101 and at.height <= 10240);
        try t.expectEqual(123, at.pixels[mark * bpp]);
        try t.expectEqual(0, at.pixels[at.pixels.len - 1]);
        at.pixels[(second[1] * at.width + second[0]) * bpp] = 234;
        _ = try at.reserve(a, 30, 4);
        try t.expectEqual(32, at.width);
        try t.expectEqual(123, at.pixels[(first[1] * at.width + first[0]) * bpp]);
        try t.expectEqual(234, at.pixels[(second[1] * at.width + second[0]) * bpp]);
        try t.expectEqual(0, at.pixels[(second[1] * at.width + 20) * bpp]);
        try t.expect(at.replace and at.dirty_count == 1);
        try t.expectEqual(at.width, at.dirty_rects[0].w);
        try t.expectEqual(at.height, at.dirty_rects[0].h);
    }
}

test "shared glyph storage survives resize and either owner releasing first" {
    if (comptime !Atlas.shared) return error.SkipZigTest;
    const t = std.testing;
    const r = try R.open(null, 64, 64, 1);
    defer r.close();
    for ([_]u32{ 1, 4 }) |bpp| {
        var at: Atlas = .{ .width = 16, .height = 16, .bpp = bpp };
        defer at.releasePixels(t.allocator);
        const first = try at.reserve(t.allocator, 3, 4);
        const pos = (first[0] + first[1] * at.width) * bpp;
        at.pixels[pos] = 91;
        try at.flush(r);
        const old = at.handle;
        const published = r.resources.textures.get(old).?;
        try t.expect(published.data.ptr == at.pixels.ptr);
        const next = try at.reserve(t.allocator, 4, 4);
        const off = (next[0] + next[1] * at.width) * bpp;
        at.pixels[off] = 127;
        try at.flush(r);
        try t.expectEqual(old, at.handle);
        try t.expectEqual(published.revision, r.resources.textures.get(old).?.revision);
        try t.expectEqual(127, published.data[off]);
        _ = try at.reserve(t.allocator, 8, 40);
        try t.expect(published.data.ptr != at.pixels.ptr);
        try t.expectEqual(91, published.data[pos]);
        try t.expectEqual(127, at.pixels[off]);
        try at.flush(r);
        try t.expect(at.handle != old and !r.resources.textures.contains(old));
        try t.expectEqual(old, at.storage.?.identity.?);
        if (bpp == 1) {
            try r.resources.drop(at.handle);
            try t.expectEqual(91, at.pixels[pos]);
        } else {
            at.releasePixels(t.allocator);
            try t.expectEqual(127, r.resources.textures.get(at.handle).?.data[off]);
        }
    }
}
