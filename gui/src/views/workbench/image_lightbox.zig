//! Renderer-owned textures for local attachments + full gallery image/Mermaid lightbox.
//! Destroy the cache before its renderer.
const std = @import("std");
const b = @import("mod.zig");
const Renderer = b.ui.scene.gpu.Renderer;
const decode = b.rich.image_decode;
const rect = b.rect;
const remote = @import("remote_image.zig");
const HttpClient = @import("app").http.Client;

pub const ImageSize = enum {
    thumbnail,
    full,
    inline_view,
    inline_group,
    video_poster,

    // A grouped image and a standalone image share one slot. Upgrade in
    // place if a standalone view later asks for a larger raster.
    fn slot(size: ImageSize) usize {
        return @backingInt(switch (size) {
            .inline_group => ImageSize.inline_view,
            .video_poster => ImageSize.thumbnail,
            else => size,
        });
    }
};
pub const Texture = struct {
    handle: u64,
    width: u32,
    height: u32,
    original_width: u32,
    original_height: u32,
    size_bytes: i64 = 0,
    video_seconds: u32 = 0,
    is_svg: bool = false,
    svg_scale: f32 = 0,
    /// True when this texture arrived asynchronously from `AsyncDecoder`
    /// into a previously empty slot (excluding synchronous headless decodes
    /// and DPI resolution upgrades over an already-visible texture).
    async_loaded: bool = false,
    loaded_at: f64 = 0,
};
const Entry = struct {
    project_root_len: usize = 0,
    original: ?[2]u32 = null,
    local_inline: bool = false,
    textures: [3]?Texture = .{ null, null, null },
    last_used: [3]u64 = .{ 0, 0, 0 },
    last_serial: [3]u64 = .{ 0, 0, 0 },
    in_flight: [3]bool = .{ false, false, false },
    retry_after: f64 = 0,
    remote_retry_delay: f64 = 8,
};

const DecodeJob = struct {
    path: []u8,
    project_root_len: usize = 0,
    size: ImageSize,
    dpi_scale: f32 = 1.0,
};

fn readLocalImage(a: std.mem.Allocator, io: std.Io, path: []const u8, project_root_len: usize) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const file = b.markdown_view.ExternalFile{ .path = path, .project_root_len = project_root_len };
    const target = try file.checkedPath(arena.allocator(), io);
    return std.Io.Dir.cwd().readFileAlloc(io, target, a, .limited(128 << 20));
}

const DecodedResult = struct {
    path: []u8,
    size: ImageSize,
    ok: bool = false,
    size_bytes: i64 = 0,
    video_seconds: u32 = 0,
    is_svg: bool = false,
    svg_scale: f32 = 0,
    pixels: []u8 = &.{},
    svg_texts: []const b.rich.svg.TextRun = &.{},
    width: u32 = 0,
    height: u32 = 0,
    original_width: u32 = 0,
    original_height: u32 = 0,

    fn deinit(self: *DecodedResult, a: std.mem.Allocator) void {
        a.free(self.path);
        if (self.pixels.len > 0) a.free(self.pixels);
        b.rich.svg.freeTextRuns(a, self.svg_texts);
    }
};

pub fn isSvgPath(path: []const u8) bool {
    return std.ascii.eqlIgnoreCase(std.fs.path.extension(path[0 .. std.mem.indexOfAny(u8, path, "?#") orelse path.len]), ".svg");
}

// Read intrinsic SVG dimensions before choosing the thumbnail or full-resolution raster.
fn svgSize(bytes: []const u8) [2]u32 {
    const start = std.mem.indexOf(u8, bytes, "<svg") orelse return .{ 24, 24 };
    var tag = bytes[start + 4 ..];
    var width: ?f64 = null;
    var height: ?f64 = null;
    var intrinsic = [2]f64{ 24, 24 };
    while (true) {
        tag = std.mem.trimStart(u8, tag, " \t\r\n");
        if (tag.len == 0 or tag[0] == '>' or tag[0] == '/') break;
        const eq = std.mem.indexOfScalar(u8, tag, '=') orelse break;
        const name = std.mem.trimEnd(u8, tag[0..eq], " \t\r\n");
        tag = std.mem.trimStart(u8, tag[eq + 1 ..], " \t\r\n");
        if (tag.len == 0 or (tag[0] != '\'' and tag[0] != '"')) break;
        const end = std.mem.indexOfScalarPos(u8, tag, 1, tag[0]) orelse break;
        const raw = tag[1..end];
        tag = tag[end + 1 ..];
        if (b.same(name, "viewBox")) {
            var parts = std.mem.tokenizeAny(u8, raw, " ,\t\r\n");
            _ = parts.next();
            _ = parts.next();
            const w = std.fmt.parseFloat(f64, parts.next() orelse continue) catch continue;
            const h = std.fmt.parseFloat(f64, parts.next() orelse continue) catch continue;
            if (std.math.isFinite(w) and w > 0 and std.math.isFinite(h) and h > 0) intrinsic = .{ std.math.clamp(w, 0.000001, std.math.maxInt(u32)), std.math.clamp(h, 0.000001, std.math.maxInt(u32)) };
        } else if (b.same(name, "width") or b.same(name, "height")) {
            const px = if (std.mem.endsWith(u8, raw, "px")) raw[0 .. raw.len - 2] else raw;
            const n = std.fmt.parseFloat(f64, px) catch continue;
            if (std.math.isFinite(n) and n > 0) {
                if (b.same(name, "width")) width = n else height = n;
            }
        }
    }
    const ratio = intrinsic[0] / intrinsic[1];
    const w = width orelse if (height) |h| h * ratio else intrinsic[0];
    const h = height orelse w / ratio;
    return .{ @intFromFloat(std.math.clamp(@round(w), 1, std.math.maxInt(u32))), @intFromFloat(std.math.clamp(@round(h), 1, std.math.maxInt(u32))) };
}

fn compositeSvgTexts(a: std.mem.Allocator, c: *b.C, pixels: []u8, w: u32, h: u32, runs: []const b.rich.svg.TextRun) void {
    const byte_len = @as(usize, w) * h * 4;
    if (pixels.len < byte_len) return;
    for (runs) |run| {
        const anchor: b.ui.text.Engine.CompositeAnchor = switch (run.anchor) {
            .start => .start,
            .middle => .middle,
            .end => .end,
        };
        const spec = b.ui.text.FontSpec{
            .px = run.px,
            .weight = if (run.bold) .bold else .regular,
        };
        if (run.blur_sigma > 0.1) {
            const tmp = a.alloc(u8, byte_len) catch continue;
            defer a.free(tmp);
            @memset(tmp, 0);
            c.text.compositeIntoRgba(tmp, w, h, run.text, spec, run.x, run.y, anchor, run.color, run.font_family, run.text_length);
            b.rich.svg.blurPremulRgba(a, tmp, w, h, run.blur_sigma);
            var i: usize = 0;
            while (i < byte_len) : (i += 4) {
                const sa: u16 = tmp[i + 3];
                if (sa == 0) continue;
                const inv_a: u16 = 255 - sa;
                pixels[i + 0] = @intCast(@min(@as(u16, 255), @as(u16, tmp[i + 0]) + (@as(u16, pixels[i + 0]) * inv_a + 127) / 255));
                pixels[i + 1] = @intCast(@min(@as(u16, 255), @as(u16, tmp[i + 1]) + (@as(u16, pixels[i + 1]) * inv_a + 127) / 255));
                pixels[i + 2] = @intCast(@min(@as(u16, 255), @as(u16, tmp[i + 2]) + (@as(u16, pixels[i + 2]) * inv_a + 127) / 255));
                pixels[i + 3] = @intCast(@min(@as(u16, 255), sa + (@as(u16, pixels[i + 3]) * inv_a + 127) / 255));
            }
        } else {
            c.text.compositeIntoRgba(pixels, w, h, run.text, spec, run.x, run.y, anchor, run.color, run.font_family, run.text_length);
        }
    }
}

fn quantizedDpiScale(scale: f32) f32 {
    if (!std.math.isFinite(scale) or scale <= 1.0) return 1.0;
    return std.math.clamp(@round(scale * 4.0) / 4.0, 1.0, 4.0);
}

fn rasterLimit(size: ImageSize, dpi_scale: f32) [2]u32 {
    // Both Markdown views cap inline images at 480 x 320 DIP. Keep some
    // oversampling at 1x, but reserve the 2048px decode for the zoom view.
    const scale = @max(1.5, quantizedDpiScale(dpi_scale));
    return switch (size) {
        .thumbnail => .{ 256, 256 },
        .video_poster => .{ 640, 400 },
        .inline_group => .{ @intFromFloat(260 * scale), @intFromFloat(200 * scale) },
        .inline_view => .{ @intFromFloat(480 * scale), @intFromFloat(320 * scale) },
        .full => .{ 2048, 2048 },
    };
}

fn needsHigherResolution(tex: Texture, size: ImageSize, dpi_scale: f32) bool {
    if (tex.is_svg) return tex.svg_scale > 0 and @abs(tex.svg_scale - dpi_scale) > 0.05;
    if ((size != .inline_view and size != .inline_group) or (tex.width == tex.original_width and tex.height == tex.original_height)) return false;
    const target = rasterLimit(size, dpi_scale);
    return tex.width < target[0] and tex.height < target[1];
}

fn decodeFileBytes(a: std.mem.Allocator, path: []const u8, bytes: []const u8, size: ImageSize, dpi_scale: f32) !struct { pixels: []u8, svg_texts: []const b.rich.svg.TextRun = &.{}, width: u32, height: u32, original_width: u32, original_height: u32, is_svg: bool, svg_scale: f32 = 0 } {
    const header = std.mem.trimStart(u8, bytes[0..@min(256, bytes.len)], " \t\r\n");
    if (isSvgPath(path) or std.mem.startsWith(u8, header, "<svg") or (std.mem.startsWith(u8, header, "<?xml") and std.mem.indexOf(u8, header, "<svg") != null)) {
        const natural = svgSize(bytes);
        const max_nat = b.num(@max(natural[0], natural[1]));
        // Inline badges and brand lockups paint at 1:1 DIP on screen; rasterize inline/thumbnail
        // slots at the window's exact physical DPI scale so text stems grid-fit 1:1 to screen pixels,
        // while keeping `.full` high-resolution for lightbox zoom.
        const is_small_inline = natural[1] <= 72 and natural[0] <= 480;
        const use_inline_dpi = is_small_inline and size != .full;
        const factor: f32 = if (use_inline_dpi)
            quantizedDpiScale(dpi_scale)
        else blk: {
            const target_max: f32 = if (size == .thumbnail) 256.0 else 1024.0;
            break :blk @min(4.0, target_max / max_nat);
        };
        const width: u16 = @intFromFloat(@max(1, @round(b.num(natural[0]) * factor)));
        const height: u16 = @intFromFloat(@max(1, @round(b.num(natural[1]) * factor)));
        const rgba = try b.rich.svg.rasterizeRgba(a, bytes, width, height, .{ 255, 255, 255, 255 }, true);
        errdefer a.free(rgba);
        const texts = b.rich.svg.extractTextRuns(a, bytes, width, height, .{ 255, 255, 255, 255 }, true) catch &.{};
        return .{
            .pixels = rgba,
            .svg_texts = texts,
            .width = width,
            .height = height,
            .original_width = natural[0],
            .original_height = natural[1],
            .is_svg = true,
            .svg_scale = if (use_inline_dpi) factor else 0,
        };
    }
    const limit = rasterLimit(size, dpi_scale);
    var original: [2]u32 = undefined;
    const img = try decode.decodeToFit(a, bytes, limit[0], limit[1], &original);
    return .{
        .pixels = img.pixels,
        .width = img.width,
        .height = img.height,
        .original_width = original[0],
        .original_height = original[1],
        .is_svg = false,
    };
}

fn decodeVideoPoster(a: std.mem.Allocator, io: std.Io, job: DecodeJob, res: *DecodedResult) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const local = b.markdown_view.ExternalFile{ .path = job.path, .project_root_len = job.project_root_len };
    const path = try local.checkedPath(arena.allocator(), io);
    if (!std.fs.path.isAbsolute(path) or (try std.Io.Dir.cwd().statFile(io, path, .{})).kind != .file) return error.InvalidFilePath;
    const poster = try b.ui.platform.videoPoster(a, path);
    res.pixels = poster.pixels;
    res.width = poster.width;
    res.height = poster.height;
    res.original_width = poster.width;
    res.original_height = poster.height;
    if (poster.duration > 0) res.video_seconds = @intFromFloat(std.math.clamp(@round(poster.duration), 1, std.math.maxInt(u32)));
    res.ok = true;
}

// Keep large local attachments on disk while resizing. PNG uses
// the row decoder, JPEG uses ImageIO on the same checked descriptor.
fn streamLocalPreview(a: std.mem.Allocator, io: std.Io, job: DecodeJob, res: *DecodedResult) !bool {
    if (job.size != .inline_view and job.size != .inline_group) return false;
    const jpeg = std.ascii.endsWithIgnoreCase(job.path, ".jpg") or std.ascii.endsWithIgnoreCase(job.path, ".jpeg");
    if (!jpeg and !std.ascii.endsWithIgnoreCase(job.path, ".png")) return false;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const local = b.markdown_view.ExternalFile{ .path = job.path, .project_root_len = job.project_root_len };
    const target = try local.checkedPath(arena.allocator(), io);
    const file = try std.Io.Dir.cwd().openFile(io, target, .{ .allow_directory = false });
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.size > 128 << 20) return error.InvalidImage;
    var buf: [32768]u8 = undefined;
    var reader = file.reader(io, &buf);
    const limit = rasterLimit(job.size, job.dpi_scale);
    var original: [2]u32 = undefined;
    const img = (if (jpeg)
        decode.decodeJpegFilePreview(a, io, file, @intCast(stat.size), limit[0], limit[1], &original)
    else
        decode.decodePngPreview(a, &reader.interface, @intCast(stat.size), limit[0], limit[1], &original)) catch |err| switch (err) {
        error.UnsupportedImage => return false,
        else => return err,
    };
    res.ok = true;
    res.size_bytes = @intCast(stat.size);
    res.pixels = img.pixels;
    res.width = img.width;
    res.height = img.height;
    res.original_width = original[0];
    res.original_height = original[1];
    return true;
}

const AsyncDecoder = struct {
    const Batch = struct {
        slots: [32]DecodedResult = undefined,
        len: usize = 0,

        fn deinit(batch: *Batch, a: std.mem.Allocator) void {
            for (batch.slots[0..batch.len]) |*item| item.deinit(a);
            batch.len = 0;
        }
    };
    allocator: std.mem.Allocator,
    io: std.Io,
    http: HttpClient,
    window: ?*b.ui.platform.Window,
    mutex: std.Io.Mutex = .init,
    cv: std.Io.Condition = .init,
    pending: std.ArrayList(DecodeJob) = .empty,
    ready: Batch = .{},
    ready_bytes: usize = 0,
    ready_limit: usize = 8 << 20,
    stream_previews: bool = false,
    redraw: bool = false,
    stopping: bool = false,
    thread: std.Thread,

    fn start(a: std.mem.Allocator, io: std.Io, window: ?*b.ui.platform.Window, compact: bool) !*AsyncDecoder {
        const self = try a.create(AsyncDecoder);
        errdefer a.destroy(self);
        self.* = .{ .allocator = a, .io = io, .http = .init(a, io, .{ .max_idle = 8 }), .window = window, .thread = undefined };
        if (compact) {
            self.ready_limit = 512 << 10;
            self.stream_previews = true;
        }
        self.thread = try std.Thread.spawn(@import("app").worker_thread, workerLoop, .{self});
        return self;
    }

    fn destroy(self: *AsyncDecoder) void {
        self.mutex.lockUncancelable(self.io);
        self.stopping = true;
        self.cv.broadcast(self.io);
        self.mutex.unlock(self.io);
        self.thread.join();
        self.http.deinit();
        for (self.pending.items) |job| self.allocator.free(job.path);
        self.pending.deinit(self.allocator);
        self.ready.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    fn enqueue(self: *AsyncDecoder, path: []const u8, size: ImageSize, dpi_scale: f32, project_root_len: usize) !void {
        const duped = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(duped);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.stopping) return error.DecoderStopped;
        try self.pending.append(self.allocator, .{ .path = duped, .size = size, .dpi_scale = dpi_scale, .project_root_len = project_root_len });
        self.cv.broadcast(self.io);
    }

    fn takeReady(self: *AsyncDecoder) Batch {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var batch: Batch = .{ .len = self.ready.len };
        @memcpy(batch.slots[0..batch.len], self.ready.slots[0..batch.len]);
        self.ready.len = 0;
        self.ready_bytes = 0;
        self.redraw = false;
        if (batch.len != 0) self.cv.broadcast(self.io);
        return batch;
    }

    // A window may stop painting while an image-heavy conversation is loading.
    // Bound CPU copies until the UI consumes the batch. A single large decode
    // can cross the byte threshold; shutdown must still wake a blocked worker.
    fn canDecode(self: *const AsyncDecoder) bool {
        return self.pending.items.len != 0 and self.ready.len < self.ready.slots.len and self.ready_bytes < self.ready_limit;
    }

    fn workerLoop(self: *AsyncDecoder) void {
        const a = self.allocator;
        while (true) {
            self.mutex.lockUncancelable(self.io);
            while (!self.canDecode() and !self.stopping) self.cv.waitUncancelable(self.io, &self.mutex);
            if (self.stopping) {
                self.mutex.unlock(self.io);
                return;
            }
            const job = self.pending.orderedRemove(0);
            self.mutex.unlock(self.io);

            var res = DecodedResult{ .path = job.path, .size = job.size };
            blk: {
                // Never pass a movie to an image decoder or read it into a byte slice.
                if (job.size == .video_poster) {
                    decodeVideoPoster(a, self.io, job, &res) catch {};
                    break :blk;
                }
                const is_favicon = std.mem.startsWith(u8, job.path, "favicon://");
                const is_https = std.ascii.startsWithIgnoreCase(job.path, "https://");
                if (self.stream_previews and !is_favicon and !is_https and (streamLocalPreview(a, self.io, job, &res) catch break :blk)) break :blk;
                // Local attachments can be up to 128 MiB. Return their input
                // pages immediately after decoding, independently of the preview.
                const source = if (is_favicon or is_https) a else std.heap.page_allocator;
                const bytes = (if (is_favicon)
                    remote.fetchFavicon(a, &self.http, job.path["favicon://".len..])
                else if (is_https)
                    remote.fetch(a, &self.http, job.path)
                else
                    readLocalImage(source, self.io, job.path, job.project_root_len)) catch break :blk;
                defer source.free(bytes);
                const img = decodeFileBytes(a, job.path, bytes, job.size, job.dpi_scale) catch break :blk;
                res.ok = true;
                res.size_bytes = @intCast(bytes.len);
                res.is_svg = img.is_svg;
                res.svg_scale = img.svg_scale;
                res.pixels = img.pixels;
                res.svg_texts = img.svg_texts;
                res.width = img.width;
                res.height = img.height;
                res.original_width = img.original_width;
                res.original_height = img.original_height;
            }

            self.mutex.lockUncancelable(self.io);
            // The sole producer reserved this slot in canDecode(). Publishing
            // never allocates, including for a failed decode. Losing a result
            // would leave that cache entry permanently marked in flight.
            self.ready.slots[self.ready.len] = res;
            self.ready.len += 1;
            self.ready_bytes += res.pixels.len;
            const win = self.window;
            self.redraw = true;
            self.mutex.unlock(self.io);
            if (win) |w| w.postWake();
        }
    }
};

pub const ImageCache = struct {
    pub const default_max_gpu_bytes: usize = 32 * 1024 * 1024;

    allocator: std.mem.Allocator,
    io: std.Io,
    entries: std.StringHashMapUnmanaged(Entry) = .empty,
    decoder: ?*AsyncDecoder = null,
    gallery_storage: std.heap.ArenaAllocator.State = .{},
    max_gpu_bytes: usize = default_max_gpu_bytes,
    gpu_bytes: usize = 0,
    compact_local: bool = false,
    local_bytes: usize = 0,
    local_serial: ?u64 = null,
    pinned_bytes: usize = 0,
    access_clock: u64 = 0,
    drained_serial: ?u64 = null,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) ImageCache {
        return .{ .allocator = allocator, .io = io };
    }
    fn textureGpuBytes(tex: Texture) usize {
        return @as(usize, tex.width) * @as(usize, tex.height) * 4;
    }
    fn storeTexture(self: *ImageCache, c: *b.C, r: *Renderer, entry: *Entry, idx: usize, tex: Texture) void {
        self.removeTexture(r, entry, idx);
        entry.original = .{ tex.original_width, tex.original_height };
        entry.textures[idx] = tex;
        self.touch(c, entry, idx);
        self.gpu_bytes +|= textureGpuBytes(tex);
        if (entry.local_inline and idx == ImageSize.inline_view.slot()) self.local_bytes +|= textureGpuBytes(tex);
        self.enforceBudget(r, c);
    }
    fn touch(self: *ImageCache, c: *const b.C, entry: *Entry, idx: usize) void {
        self.access_clock +%= 1;
        if (entry.local_inline and idx == ImageSize.inline_view.slot()) {
            if (self.local_serial != c.serial) {
                self.local_serial = c.serial;
                self.pinned_bytes = 0;
            }
            if (entry.last_used[idx] == 0 or entry.last_serial[idx] != c.serial) self.pinned_bytes += textureGpuBytes(entry.textures[idx].?);
        }
        entry.last_used[idx] = self.access_clock;
        entry.last_serial[idx] = c.serial;
    }

    /// Dimensions survive eviction, so an off-screen block never needs a
    /// texture just to maintain its height and scroll anchor.
    pub fn originalSize(self: *const ImageCache, path: []const u8) ?[2]u32 {
        return (self.entries.getPtr(path) orelse return null).original;
    }

    fn removeTexture(self: *ImageCache, r: *Renderer, entry: *Entry, idx: usize) void {
        const tex = entry.textures[idx] orelse return;
        r.resources.drop(tex.handle) catch {};
        self.gpu_bytes -|= textureGpuBytes(tex);
        if (entry.local_inline and idx == ImageSize.inline_view.slot()) {
            self.local_bytes -= textureGpuBytes(tex);
            if (self.local_serial == entry.last_serial[idx]) self.pinned_bytes -= textureGpuBytes(tex);
        }
        entry.textures[idx] = null;
        entry.last_used[idx] = 0;
        entry.last_serial[idx] = 0;
    }

    fn evictOldest(self: *ImageCache, r: *Renderer, c: *const b.C, idx: usize, local_only: bool) bool {
        var oldest: ?*Entry = null;
        var it = self.entries.valueIterator();
        while (it.next()) |entry| {
            if ((local_only and !entry.local_inline) or entry.last_serial[idx] == c.serial) continue;
            const tex = entry.textures[idx] orelse continue;
            if (c.islandUsesTexture(tex.handle)) {
                self.touch(c, entry, idx);
                continue;
            }
            if (oldest == null or entry.last_used[idx] < oldest.?.last_used[idx]) oldest = entry;
        }
        self.removeTexture(r, oldest orelse return false, idx);
        return true;
    }

    // Uploads are drained before drawing. Wait until the last paint to see
    // which previews are on screen. Skip the map walk if every local texture
    // was painted. Remote images keep their budget to avoid refetching.
    pub fn trimLocal(self: *ImageCache, r: *Renderer, c: *const b.C) void {
        if (!self.compact_local) return;
        while (self.local_bytes > 2 << 20) {
            if (self.local_serial == c.serial and self.local_bytes == self.pinned_bytes) break;
            if (!self.evictOldest(r, c, ImageSize.inline_view.slot(), true)) break;
        }
    }
    pub fn trim(self: *ImageCache, r: *Renderer, c: *const b.C) void {
        // Only sweep after painting. A full image can still be needed by
        // the lightbox transition or by a replayed island later in the frame.
        // Local files and CUA screenshots have a source for a fresh decode.
        if (self.compact_local and self.gpu_bytes > 2 << 20) {
            const idx = ImageSize.full.slot();
            var it = self.entries.iterator();
            while (it.next()) |item| {
                const entry = item.value_ptr;
                const tex = entry.textures[idx] orelse continue;
                if (entry.last_serial[idx] == c.serial or textureGpuBytes(tex) <= 2 << 20) continue;
                if (!entry.local_inline and !std.mem.startsWith(u8, item.key_ptr.*, "mem://cua/")) continue;
                if (c.islandUsesTexture(tex.handle)) continue;
                self.removeTexture(r, entry, idx);
            }
        }
        self.enforceBudget(r, c);
    }
    fn enforceBudget(self: *ImageCache, r: *Renderer, c: *const b.C) void {
        while (self.gpu_bytes > self.max_gpu_bytes) {
            // Prefer stale lightbox textures before inline and thumbnail slots.
            for ([_]ImageSize{ .full, .inline_view, .thumbnail }) |size| {
                if (self.evictOldest(r, c, size.slot(), false)) break;
            } else break;
        }
    }
    pub fn deinit(self: *ImageCache, renderer: *Renderer) !void {
        if (self.decoder) |dec| {
            dec.destroy();
            self.decoder = null;
        }
        self.gallery_storage.promote(self.allocator).deinit();
        self.gallery_storage = .{};
        var failure: ?anyerror = null;
        var it = self.entries.iterator();
        while (it.next()) |kv| for (&kv.value_ptr.textures) |*slot| {
            if (slot.*) |texture| {
                renderer.resources.drop(texture.handle) catch |err| {
                    failure = err;
                };
                slot.* = null;
            }
        };
        var paths = self.entries.keyIterator();
        while (paths.next()) |path| self.allocator.free(path.*);
        self.entries.deinit(self.allocator);
        self.entries = .empty;
        self.gpu_bytes = 0;
        self.local_bytes = 0;
        self.pinned_bytes = 0;
        self.local_serial = null;
        if (failure) |err| return err;
    }

    pub fn drainDecoded(self: *ImageCache, c: *b.C, r: *Renderer) !void {
        const dec = self.decoder orelse return;
        // A later completion must not replace a texture already referenced
        // by this frame's draw list (for instance during a DPI change).
        if (self.drained_serial == c.serial) return;
        self.drained_serial = c.serial;
        var batch = dec.takeReady();
        defer batch.deinit(self.allocator);
        for (batch.slots[0..batch.len]) |*item| {
            const entry = self.entries.getPtr(item.path) orelse continue;
            const idx = item.size.slot();
            entry.in_flight[idx] = false;
            if (!item.ok) {
                if (std.mem.startsWith(u8, item.path, "favicon://")) {
                    // Missing favicons fall back cleanly to the default globe icon without frequent retries.
                    entry.retry_after = c.now + 300;
                } else if (std.ascii.startsWithIgnoreCase(item.path, "https://")) {
                    // Only a subsequent visible paint can retry. A network
                    // failure never keeps the renderer awake on its own.
                    entry.retry_after = c.now + entry.remote_retry_delay;
                    entry.remote_retry_delay = @min(300, entry.remote_retry_delay * 2);
                } else entry.retry_after = c.now + if (item.size == .video_poster) @as(f64, 60) else 2;
                continue;
            }
            if (item.width == 0 or item.height == 0) {
                entry.retry_after = c.now + 5;
                continue;
            }
            if (item.svg_texts.len > 0) compositeSvgTexts(self.allocator, c, item.pixels, item.width, item.height, item.svg_texts);
            const preview_id = if (@hasDecl(Renderer, "storeInlinePreview") and idx == ImageSize.inline_view.slot()) r.storeInlinePreview(item.width, item.height, self.allocator, &item.pixels) else null;
            if (preview_id == null and r.cb == null) r.begin() catch {
                entry.retry_after = c.now + 2;
                continue;
            };
            const handle = preview_id orelse r.uploadImage(0, item.width, item.height, 2, .{ .x = 0, .y = 0, .w = item.width, .h = item.height }, item.pixels, @as(usize, item.width) * 4) catch {
                entry.retry_after = c.now + 5;
                continue;
            };
            entry.remote_retry_delay = 8;
            entry.retry_after = 0;
            const was_empty = entry.textures[idx] == null;
            self.storeTexture(c, r, entry, idx, .{
                .handle = handle,
                .width = item.width,
                .height = item.height,
                .original_width = item.original_width,
                .original_height = item.original_height,
                .is_svg = item.is_svg,
                .svg_scale = item.svg_scale,
                .size_bytes = item.size_bytes,
                .video_seconds = item.video_seconds,
                .async_loaded = was_empty,
                .loaded_at = c.now,
            });
        }
    }

    /// A decoder wake can arrive after the last interactive frame.
    pub fn takeRedraw(self: *const ImageCache) bool {
        const dec = self.decoder orelse return false;
        dec.mutex.lockUncancelable(dec.io);
        defer dec.mutex.unlock(dec.io);
        const dirty = dec.redraw;
        dec.redraw = false;
        return dirty;
    }

    pub fn isInFlight(self: *const ImageCache, path: []const u8, size: ImageSize) bool {
        const entry = self.entries.getPtr(path) orelse return false;
        return entry.in_flight[size.slot()];
    }

    pub fn get(self: *ImageCache, c: *b.C, path: []const u8, size: ImageSize) !?Texture {
        return self.getScoped(c, path, size, 0);
    }

    fn cachedPreview(self: *ImageCache, c: *b.C, path: []const u8) !?Texture {
        if (c.renderer) |r| try self.drainDecoded(c, r);
        const entry = self.entries.getPtr(path) orelse return null;
        if (std.mem.startsWith(u8, path, "mem://")) {
            const full_idx = ImageSize.full.slot();
            if (entry.textures[full_idx]) |tex| {
                self.touch(c, entry, full_idx);
                return tex;
            }
        }
        for ([_]ImageSize{ .thumbnail, .inline_view }) |size| {
            const idx = size.slot();
            if (entry.textures[idx]) |tex| {
                self.touch(c, entry, idx);
                return tex;
            }
        }
        return null;
    }

    pub fn getScoped(self: *ImageCache, c: *b.C, path: []const u8, size: ImageSize, root_len: usize) !?Texture {
        const r = c.renderer orelse return null;
        if (path.len == 0) return null;
        if (size == .video_poster and (!b.ui.platform.supports_video_posters or c.window == null or !std.fs.path.isAbsolute(path))) return null;
        if (std.mem.startsWith(u8, path, "mem://")) {
            const entry = self.entries.getPtr(path) orelse return null;
            for ([_]ImageSize{ .full, .inline_view, .thumbnail }) |slot_size| {
                const slot_idx = slot_size.slot();
                if (entry.textures[slot_idx]) |tex| {
                    self.touch(c, entry, slot_idx);
                    return tex;
                }
            }
            return null;
        }
        try self.drainDecoded(c, r);
        const entry = self.entries.getPtr(path) orelse fresh: {
            const key = try self.allocator.dupe(u8, path);
            errdefer self.allocator.free(key);
            const kv = try self.entries.getOrPut(self.allocator, key);
            kv.value_ptr.* = .{ .local_inline = !std.ascii.startsWithIgnoreCase(path, "https://") and !std.mem.startsWith(u8, path, "favicon://") };
            break :fresh kv.value_ptr;
        };
        // Keep the same boundary if the lightbox needs a fresh full-size decode.
        if (root_len != 0) entry.project_root_len = root_len;
        const project_root_len = entry.project_root_len;
        const idx = size.slot();
        const dpi = quantizedDpiScale(c.scale);
        const slot = &entry.textures[idx];
        // A placeholder or a lower-resolution image with an outstanding
        // decode must be painted again when the decoder signals completion.
        defer if (c.island_recording and (slot.* == null or entry.in_flight[idx])) {
            c.island_image_pending = true;
        };
        if (slot.*) |image| {
            self.touch(c, entry, idx);
            if (needsHigherResolution(image, size, dpi) and !entry.in_flight[idx] and c.now >= entry.retry_after) {
                if (c.window != null or std.ascii.startsWithIgnoreCase(path, "https://")) {
                    if (self.decoder == null) self.decoder = try AsyncDecoder.start(self.allocator, self.io, c.window, self.compact_local);
                    entry.in_flight[idx] = true;
                    self.decoder.?.enqueue(path, size, dpi, project_root_len) catch {
                        entry.in_flight[idx] = false;
                    };
                }
            }
            return image;
        }
        // Reuse an inline image only if this preserves the lightbox resolution.
        if (size == .full) {
            const inline_idx = @backingInt(ImageSize.inline_view);
            if (entry.textures[inline_idx]) |inline_tex| {
                const full_resolution = if (inline_tex.is_svg)
                    inline_tex.svg_scale == 0
                else
                    inline_tex.width == inline_tex.original_width and inline_tex.height == inline_tex.original_height;
                if (full_resolution) {
                    self.touch(c, entry, inline_idx);
                    return inline_tex;
                }
            }
        }
        if (c.now < entry.retry_after) return null;
        if (c.window == null and std.mem.startsWith(u8, path, "favicon://")) return null;
        if (c.window != null or std.ascii.startsWithIgnoreCase(path, "https://")) {
            if (!entry.in_flight[idx]) {
                if (self.decoder == null) self.decoder = try AsyncDecoder.start(self.allocator, self.io, c.window, self.compact_local);
                entry.in_flight[idx] = true;
                self.decoder.?.enqueue(path, size, dpi, project_root_len) catch {
                    entry.in_flight[idx] = false;
                };
            }
            return null;
        }
        const bytes = readLocalImage(self.allocator, self.io, path, project_root_len) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                entry.retry_after = c.now + 2;
                return null;
            },
        };
        defer self.allocator.free(bytes);
        const img = decodeFileBytes(self.allocator, path, bytes, size, dpi) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                entry.retry_after = c.now + 2;
                return null;
            },
        };
        defer self.allocator.free(img.pixels);
        defer b.rich.svg.freeTextRuns(self.allocator, img.svg_texts);
        if (img.svg_texts.len > 0) compositeSvgTexts(self.allocator, c, img.pixels, img.width, img.height, img.svg_texts);
        if (r.cb == null) try r.begin();
        const handle = try r.uploadImage(0, img.width, img.height, 2, .{ .x = 0, .y = 0, .w = img.width, .h = img.height }, img.pixels, @as(usize, img.width) * 4);
        const tex = Texture{
            .handle = handle,
            .width = img.width,
            .height = img.height,
            .original_width = img.original_width,
            .original_height = img.original_height,
            .is_svg = img.is_svg,
            .svg_scale = img.svg_scale,
            .size_bytes = @intCast(bytes.len),
        };
        self.storeTexture(c, r, entry, idx, tex);
        return tex;
    }

    pub fn getFavicon(self: *ImageCache, c: *b.C, host: []const u8) !?Texture {
        if (host.len == 0 or host.len > 253) return null;
        var key_buf: [280]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buf, "favicon://{s}", .{host}) catch return null;
        return self.get(c, key, .thumbnail);
    }

    /// Upload image bytes directly into the favicon cache slot (used by offscreen GPU tests).
    pub fn putFaviconBytes(self: *ImageCache, c: *b.C, host: []const u8, bytes: []const u8) !?Texture {
        const r = c.renderer orelse return null;
        if (host.len == 0 or host.len > 253) return null;
        var key_buf: [280]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buf, "favicon://{s}", .{host}) catch return null;
        const dpi = quantizedDpiScale(c.scale);
        const img = try decodeFileBytes(self.allocator, key, bytes, .thumbnail, dpi);
        defer self.allocator.free(img.pixels);
        defer b.rich.svg.freeTextRuns(self.allocator, img.svg_texts);
        if (img.svg_texts.len > 0) compositeSvgTexts(self.allocator, c, img.pixels, img.width, img.height, img.svg_texts);
        if (r.cb == null) try r.begin();
        const handle = try r.uploadImage(0, img.width, img.height, 2, .{ .x = 0, .y = 0, .w = img.width, .h = img.height }, img.pixels, @as(usize, img.width) * 4);
        const entry = self.entries.getPtr(key) orelse fresh: {
            const duped = try self.allocator.dupe(u8, key);
            errdefer self.allocator.free(duped);
            const kv = try self.entries.getOrPut(self.allocator, duped);
            kv.value_ptr.* = .{};
            break :fresh kv.value_ptr;
        };
        const tex = Texture{
            .handle = handle,
            .width = img.width,
            .height = img.height,
            .original_width = img.original_width,
            .original_height = img.original_height,
            .is_svg = img.is_svg,
            .svg_scale = img.svg_scale,
            .size_bytes = @intCast(bytes.len),
        };
        self.storeTexture(c, r, entry, @backingInt(ImageSize.thumbnail), tex);
        return tex;
    }

    /// Look up an already-uploaded in-memory screenshot texture (`mem://...`) without decoding.
    pub fn getMemoryImage(self: *ImageCache, c: *b.C, key: []const u8) ?Texture {
        if (key.len == 0 or c.renderer == null) return null;
        const entry = self.entries.getPtr(key) orelse return null;
        const idx = ImageSize.full.slot();
        if (entry.textures[idx]) |tex| {
            self.touch(c, entry, idx);
            return tex;
        }
        return null;
    }

    /// Decode raw PNG/JPEG/WebP bytes from memory and cache under a `mem://...` key so
    /// both inline tool previews and the full-screen lightbox share one GPU texture.
    pub fn putMemoryImageBytes(self: *ImageCache, c: *b.C, key: []const u8, bytes: []const u8) !?Texture {
        const r = c.renderer orelse return null;
        if (key.len == 0 or bytes.len == 0) return null;
        if (self.getMemoryImage(c, key)) |existing| return existing;
        const entry = self.entries.getPtr(key) orelse fresh: {
            const duped = try self.allocator.dupe(u8, key);
            errdefer self.allocator.free(duped);
            const kv = try self.entries.getOrPut(self.allocator, duped);
            kv.value_ptr.* = .{};
            break :fresh kv.value_ptr;
        };
        if (c.now < entry.retry_after) return null;
        const dpi = quantizedDpiScale(c.scale);
        const img = decodeFileBytes(self.allocator, key, bytes, .full, dpi) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                entry.retry_after = c.now + 10;
                return null;
            },
        };
        defer self.allocator.free(img.pixels);
        defer b.rich.svg.freeTextRuns(self.allocator, img.svg_texts);
        if (img.width == 0 or img.height == 0) {
            entry.retry_after = c.now + 10;
            return null;
        }
        if (img.svg_texts.len > 0) compositeSvgTexts(self.allocator, c, img.pixels, img.width, img.height, img.svg_texts);
        if (r.cb == null) try r.begin();
        const handle = try r.uploadImage(0, img.width, img.height, 2, .{ .x = 0, .y = 0, .w = img.width, .h = img.height }, img.pixels, @as(usize, img.width) * 4);
        const tex = Texture{
            .handle = handle,
            .width = img.width,
            .height = img.height,
            .original_width = img.original_width,
            .original_height = img.original_height,
            .is_svg = img.is_svg,
            .svg_scale = img.svg_scale,
            .size_bytes = @intCast(bytes.len),
        };
        entry.retry_after = 0;
        self.storeTexture(c, r, entry, ImageSize.full.slot(), tex);
        return tex;
    }
};

pub fn isImage(file: b.p.Attachment) bool {
    if (isVideo(file)) return false;
    if (std.ascii.startsWithIgnoreCase(file.mimeType, "image/")) return true;
    const ext = std.fs.path.extension(b.fallback(file.path, file.name));
    for ([_][]const u8{ ".png", ".jpg", ".jpeg", ".webp", ".gif", ".bmp", ".svg", ".ico" }) |s| if (std.ascii.eqlIgnoreCase(ext, s)) return true;
    return false;
}

pub fn isVideo(file: b.p.Attachment) bool {
    return std.ascii.startsWithIgnoreCase(file.mimeType, "video/") or
        b.app.attachment.videoMimeType(file.path).len != 0 or
        b.app.attachment.videoMimeType(file.name).len != 0;
}

pub fn hasPreview(f: *const b.Frame, file: b.p.Attachment) bool {
    return isVideo(file) or (f.s.images != null and isImage(file));
}

pub const AttachmentLayout = struct {
    area: b.R,
    x: f32 = 0,
    y: f32 = 0,
    row_height: f32 = 0,

    pub fn next(self: *AttachmentLayout, f: *const b.Frame, file: b.p.Attachment) b.R {
        if (isVideo(file)) return self.place(96, 54);
        const image = f.s.images != null and isImage(file);
        const width = @min(self.area.w, if (image) @as(f32, 48) else 135);
        const height: f32 = if (image) 48 else 24;
        return self.place(width, height);
    }

    pub fn video(self: *AttachmentLayout, single: bool) b.R {
        // Reserve the poster and caption before the decoder wakes the frame.
        const width = @min(self.area.w, if (single) @as(f32, 288) else 160);
        return self.place(width, width * 9 / 16 + 24);
    }

    pub fn place(self: *AttachmentLayout, tile_width: f32, tile_height: f32) b.R {
        const width = @min(self.area.w, tile_width);
        const height = tile_height * width / @max(1, tile_width);
        if (self.x > 0 and self.x + width > self.area.w) {
            self.y += self.row_height + 6;
            self.x = 0;
            self.row_height = 0;
        }
        const tile = rect(self.area.x + self.x, self.area.y + self.y, width, height);
        self.x += width + 6;
        self.row_height = @max(self.row_height, height);
        return tile;
    }
    pub fn heightUsed(self: AttachmentLayout) f32 {
        return self.y + self.row_height;
    }
};

pub fn attachmentPath(f: *b.Frame, file: b.p.Attachment) ![]const u8 {
    const root = b.fallback(f.thread.Worktree, f.project.Path);
    if (file.path.len > 0 and !std.fs.path.isAbsolute(file.path) and root.len > 0)
        return std.fs.path.join(f.c.temp(), &.{ root, file.path });
    return file.path;
}

pub const GalleryItem = struct {
    path: []const u8,
    title: []const u8,
    tile: b.R,
    key: u64,
    size: i64,
    radius: f32 = 10,
    contain_extreme: bool = false,
};

pub fn openAttachmentGallery(f: *b.Frame, items: []const GalleryItem, index: usize) !void {
    const item = items[index];
    const lb = &f.s.lightbox;
    if (items.len == 1) {
        lb.openImageFrom(item.path, item.title, item.tile, item.radius, item.key, item.size);
        lb.origin_contain_extreme = item.contain_extreme;
    } else {
        // Paths and tile bounds are assembled during layout. Own the gallery across frames.
        const cache = &f.s.images.?;
        var arena = std.heap.ArenaAllocator.init(cache.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const saved = try a.dupe(GalleryItem, items);
        const paths = try a.alloc([]const u8, items.len);
        for (saved, paths) |*it, *path| {
            it.path = try a.dupe(u8, it.path);
            it.title = try a.dupe(u8, it.title);
            path.* = it.path;
        }
        lb.openGalleryFrom(paths, index, item.title, item.tile, item.radius, item.key, item.size);
        lb.origin_contain_extreme = item.contain_extreme;
        lb.gallery_items = saved;
        cache.gallery_storage.promote(cache.allocator).deinit();
        cache.gallery_storage = arena.state;
    }
    lb.setOpenInput(f.c.focus_visible);
    f.c.requestFrame();
}

pub fn attachmentThumbnail(f: *b.Frame, key: u64, r: b.R, file: b.p.Attachment) !void {
    const path = try attachmentPath(f, file);
    if (isVideo(file)) return videoThumbnail(f, key, r, path, file, false);
    if (try sourceThumbnail(f, key, r, path, file.name, false)) {
        f.s.lightbox.openImageFrom(path, file.name, r, 10, key, file.sizeBytes);
        f.s.lightbox.setOpenInput(f.c.focus_visible);
        f.c.requestFrame();
    }
}

fn videoTime(a: std.mem.Allocator, seconds: u32) ![]const u8 {
    if (seconds >= 3600) return std.fmt.allocPrint(a, "{d}:{d:0>2}:{d:0>2}", .{ seconds / 3600, seconds / 60 % 60, seconds % 60 });
    return std.fmt.allocPrint(a, "{d}:{d:0>2}", .{ seconds / 60, seconds % 60 });
}

fn videoFrame(box: b.R, w: u32, h: u32) b.R {
    const factor = @min(box.w / b.num(w), box.h / b.num(h));
    const width = b.num(w) * factor;
    const height = b.num(h) * factor;
    return rect(box.x + (box.w - width) / 2, box.y + (box.h - height) / 2, width, height);
}

pub fn videoThumbnail(f: *b.Frame, key: u64, r: b.R, path: []const u8, file: b.p.Attachment, caption: bool) !void {
    const c = f.c;
    if (r.intersect(c.layer.clip).isEmpty()) return;
    const p = c.palette;
    const title = b.fallback(file.name, std.fs.path.basename(path));
    const local = !f.remote_chat and std.fs.path.isAbsolute(path) and
        std.mem.indexOf(u8, file.path, "://") == null and std.mem.indexOfScalar(u8, path, 0) == null;
    const root_len = if (std.fs.path.isAbsolute(file.path)) 0 else b.fallback(f.thread.Worktree, f.project.Path).len;
    const hit = try c.control(key, r, local);
    const poster = if (local and f.s.images != null)
        try f.s.images.?.getScoped(c, path, .video_poster, root_len)
    else
        null;
    const box = rect(r.x, r.y, r.w, r.h - @as(f32, if (caption) 24 else 0));
    const focus = hit.hovered or (hit.focused and c.focus_visible);
    try c.box(box, 10, p.surface_raised);
    var play_height = box.h;
    if (poster) |tex| {
        // Phone recordings and wide displays need the whole frame, including the edges.
        const dest = videoFrame(box, tex.width, tex.height);
        try c.scene.pushClip(c.pixels(box), 10 * c.scale);
        defer c.scene.popClip() catch unreachable;
        try c.scene.image(c.pixels(dest), 0, tex.handle, .{ 0, 0, 1, 1 }, tex.handle);
        if (tex.video_seconds != 0 and box.w >= 80) {
            const time = try videoTime(c.temp(), tex.video_seconds);
            const w = b.num(time.len) * 6 + 10;
            const badge = rect(box.right() - w - 5, box.bottom() - 21, w, 16);
            if (w + 5 > box.w / 2 - 8) play_height -= 21;
            try c.box(badge, 5, p.panel_opaque);
            try c.labelWeight(badge, time, 10, .medium, p.text, true);
        }
    }
    const side = @min(if (caption) @as(f32, 40) else 24, box.h * 0.50);
    const play = rect(box.x + (box.w - side) / 2, box.y + (play_height - side) / 2, side, side);
    try c.box(play, side / 2, if (focus) p.primary else p.panel_opaque);
    try c.icon(if (local) .play else .file_video, play.inset(.all(side * 0.19)), if (focus) p.primary_fg else p.text);
    try c.border(box, 10, .{ 0, 0, 0, 0 }, if (focus) p.accent else p.border_subtle, 1);
    if (caption) {
        try c.fileIcon(b.fallback(file.name, path), rect(r.x + 1, box.bottom() + 5, 14, 14));
        try c.label(rect(r.x + 20, box.bottom(), @max(0, r.w - 20), 24), title, 12, p.text, false);
    }
    if (focus) {
        const elapsed = c.now - c.hover_since;
        if (elapsed >= 0.5) {
            const tip = try std.fmt.allocPrint(c.temp(), "{s}  {s}", .{ f.s.tr("Play video", "播放视频"), title });
            try b.w.tooltip(c, r, tip);
        } else c.scheduleWake(0.5 - elapsed);
    }
    if (hit.clicked and local) try f.emit(.{ .play_video = .{ .file = .{ .path = path, .project_root_len = root_len }, .title = title } });
}

pub fn sourceThumbnail(f: *b.Frame, key: u64, r: b.R, path: []const u8, title: []const u8, message: bool) !bool {
    const lb = &f.s.lightbox;
    if (lb.open and lb.origin_key == key) {
        lb.origin_rect = r;
        lb.origin_contain_extreme = message;
    } else if (lb.closing_active and lb.closing_origin_key == key and lb.closing_origin_rect != null) {
        lb.closing_origin_rect = r;
        lb.closing_origin_contain_extreme = message;
    }
    if (lb.isOriginHidden(key, f.c.scheduler.reduce_motion))
        return (try f.c.control(key, r, true)).clicked;
    const first = f.c.scene.items.items.len;
    const clicked = try drawThumbnail(f.c, &f.s.images.?, key, r, path, title, message);
    if (clicked and !f.c.scheduler.reduce_motion) {
        f.c.scene.applyPoseAndOpacity(first, f.c.scene.clips.items.len, 0, 0, 1, 1, 0, 0, 0);
    }
    return clicked;
}

pub fn paintThumbnail(c: *b.C, cache: *ImageCache, key: u64, r: b.R, path: []const u8, label: []const u8) !bool {
    return drawThumbnail(c, cache, key, r, path, label, false);
}

pub const ImageReveal = struct {
    opacity: f32 = 1.0,
    scale: f32 = 1.0,
    animating: bool = false,
};

/// Records that a visible image slot is currently decoding so its reveal
/// transitions smoothly out of the placeholder once pixels arrive.
pub fn markImageLoading(c: *b.C, key: u64) !void {
    const m = try c.memory(b.keyId(key, "img.reveal"));
    m.flag = true;
    m.index = 0;
    m.tween = null;
}

/// Paints a soft diagonal Atelier optical sheen over an in-flight image
/// placeholder at the subtle 24 Hz cadence (<= 30 FPS). Strictly 0 FPS when
/// inactive, paused, or under Reduce Motion.
pub fn paintLoadingSheen(c: *b.C, r: b.R, radius: f32, active: bool) !void {
    if (!active or r.w <= 1 or r.h <= 1 or r.intersect(c.layer.clip).isEmpty()) return;
    if (c.scheduler.reduce_motion or c.instant_transition or c.paused()) return;
    c.animateSubtle();
    const phase: f32 = @floatCast(@mod(@max(0.0, c.now), 1.35) / 1.35);
    const pos = -0.35 + phase * 1.70;
    const half_band: f32 = 0.30;
    const q = c.pixels(r);
    const base_tint = if (c.palette.dark)
        b.ui.theme.mix(.{ 1, 1, 1, 1 }, c.palette.accent, 0.14)
    else
        b.ui.theme.mix(c.palette.text, c.palette.accent, 0.22);
    const peak_a: f32 = if (c.palette.dark) 0.09 else 0.065;
    const clear = b.ui.theme.withAlpha(base_tint, 0);
    const peak = b.ui.theme.withAlpha(base_tint, peak_a);
    try c.scene.gradient(
        q,
        radius * c.scale,
        false,
        .{
            q[0] + (pos - half_band) * q[2],
            q[1],
            q[0] + (pos + half_band) * q[2],
            q[1] + q[3] * 0.35,
        },
        &.{
            .{ .at = 0, .color = clear },
            .{ .at = 0.5, .color = peak },
            .{ .at = 1, .color = clear },
        },
    );
}

/// Drives a smooth fade-in (and subtle clipped optical de-zoom) when an
/// asynchronously decoded image arrives, settling cleanly to 0 FPS at rest.
/// Already-loaded cached images and DPI upgrades render immediately at 1.0.
pub fn stepImageReveal(c: *b.C, key: u64, tex: Texture) !ImageReveal {
    const m = try c.memory(b.keyId(key, "img.reveal"));
    const handle_id: usize = @truncate(tex.handle);
    if (c.instant_transition) {
        m.flag = false;
        m.index = handle_id;
        m.tween = null;
        return .{};
    }
    const fresh_async = tex.async_loaded and c.now >= tex.loaded_at and (c.now - tex.loaded_at) < 0.5;
    const should_start = m.index != handle_id and (m.flag or fresh_async);
    if (should_start) {
        m.flag = false;
        m.index = handle_id;
        const dur: f64 = if (c.scheduler.reduce_motion) 0.14 else 0.24;
        m.tween = b.core.motion.Tween.init(0, 1, dur, .disclosureOpen);
    } else if (m.index == 0) {
        m.index = handle_id;
    }

    if (m.tween) |*tw| {
        const can_step = if (c.scheduler.reduce_motion)
            !(c.layer.motion_layer == .workbench and c.scheduler.modal_occludes_workbench)
        else
            !c.paused();
        if (can_step) {
            const dt = if (should_start) @min(c.dt, 1.0 / 60.0) else c.dt;
            _ = tw.step(dt);
        }
        const p: f32 = @floatCast(std.math.clamp(tw.value, 0, 1));
        if (tw.active) {
            if (can_step) {
                if (c.scheduler.reduce_motion) c.animateAmbient() else c.animate();
            }
            return .{
                .opacity = p,
                .scale = if (c.scheduler.reduce_motion) 1.0 else 1.0 + 0.022 * (1.0 - p),
                .animating = true,
            };
        }
        m.tween = null;
    }
    return .{};
}

/// Applies the reveal opacity and optional optical de-zoom around `box` center.
/// Call with `first_clip` captured AFTER any outer rounded frame clip so the
/// frame bounds stay fixed while the image settles smoothly inside it.
pub fn applyImageReveal(c: *b.C, first_item: usize, first_clip: usize, box: b.R, rev: ImageReveal, allow_scale: bool) void {
    if (!rev.animating and rev.opacity >= 0.9999) return;
    const sc: f32 = if (allow_scale) rev.scale else 1.0;
    const px = (box.x + box.w * 0.5) * c.scale;
    const py = (box.y + box.h * 0.5) * c.scale;
    c.scene.applyPoseAndOpacity(first_item, first_clip, 0, 0, sc, sc, px, py, rev.opacity);
}

fn drawThumbnail(c: *b.C, cache: *ImageCache, key: u64, r: b.R, path: []const u8, label: []const u8, contain_extreme: bool) !bool {
    if (r.intersect(c.layer.clip).isEmpty()) return false;
    const img = try cache.get(c, path, .thumbnail);
    const v = try c.control(key, r, img != null);
    try c.box(r, 10, c.palette.surface_raised);
    if (img) |i| {
        const rev = try stepImageReveal(c, key, i);
        const ratio = r.w / r.h;
        const native = b.num(i.original_width) / b.num(i.original_height);
        const u = @min(1, ratio / native);
        const vv = @min(1, native / ratio);
        const scale_active = rev.scale > 1.0005;
        if (contain_extreme and (native > 2.5 or native < 0.45)) {
            const dest = rect(r.x + (1 - vv) * r.w / 2, r.y + (1 - u) * r.h / 2, vv * r.w, u * r.h);
            try c.scene.pushClip(c.pixels(r), 10 * c.scale);
            defer c.scene.popClip() catch unreachable;
            const img_first = c.scene.items.items.len;
            const img_clip = c.scene.clips.items.len;
            try c.scene.image(c.pixels(dest), 0, i.handle, .{ 0, 0, 1, 1 }, i.handle);
            applyImageReveal(c, img_first, img_clip, r, rev, true);
        } else if (scale_active) {
            try c.scene.pushClip(c.pixels(r), 10 * c.scale);
            defer c.scene.popClip() catch unreachable;
            const img_first = c.scene.items.items.len;
            const img_clip = c.scene.clips.items.len;
            try c.scene.image(c.pixels(r), 0, i.handle, .{ (1 - u) / 2, (1 - vv) / 2, (1 + u) / 2, (1 + vv) / 2 }, i.handle);
            applyImageReveal(c, img_first, img_clip, r, rev, true);
        } else {
            const img_first = c.scene.items.items.len;
            const img_clip = c.scene.clips.items.len;
            try c.scene.image(c.pixels(r), 10 * c.scale, i.handle, .{ (1 - u) / 2, (1 - vv) / 2, (1 + u) / 2, (1 + vv) / 2 }, i.handle);
            applyImageReveal(c, img_first, img_clip, r, rev, false);
        }
        if (v.hovered or (v.focused and c.focus_visible)) {
            const side = @min(28, @min(r.w, r.h));
            const lens = rect(r.x + (r.w - side) / 2, r.y + (r.h - side) / 2, side, side);
            try c.box(lens, side / 2, .{ 0, 0, 0, 0.56 });
            try c.icon(.zoom_in, lens.inset(.all(side * 0.20)), .{ 1, 1, 1, 1 });
        }
    } else {
        const loading = cache.isInFlight(path, .thumbnail);
        if (loading) try markImageLoading(c, key);
        const side = @min(24, @min(r.w, r.h));
        const caption = label.len != 0 and r.h > side + 26;
        try c.fileIcon(path, rect(r.x + (r.w - side) / 2, r.y + (r.h - side) / 2 - if (caption) @as(f32, 8) else 0, side, side));
        if (caption) try c.label(rect(r.x + 4, r.bottom() - 22, r.w - 8, 19), label, 11, c.palette.text_muted, true);
        if (loading) try paintLoadingSheen(c, r, 10, true);
    }
    try c.border(r, 10, .{ 0, 0, 0, 0 }, if (v.hovered) c.palette.accent else c.palette.border_subtle, 1);
    return img != null and v.clicked;
}

pub const LightboxState = struct {
    open: bool = false,
    path_buf: [512]u8 = undefined,
    path_len: usize = 0,
    title_buf: [128]u8 = undefined,
    title_len: usize = 0,
    mermaid_buf: [4096]u8 = undefined,
    mermaid_len: usize = 0,
    gallery: []const []const u8 = &.{},
    gallery_index: usize = 0,
    gallery_items: []const GalleryItem = &.{},
    gallery_source: ?struct { index: usize, tile: b.R, key: u64, size: i64 } = null,
    origin_rect: ?b.R = null,
    origin_radius: f32 = 10,
    origin_key: u64 = 0,
    origin_contain_extreme: bool = false,
    file_size_bytes: i64 = 0,
    closing_active: bool = false,
    closing_path: [512]u8 = undefined,
    closing_title: [128]u8 = undefined,
    closing_origin_rect: ?b.R = null,
    closing_origin_radius: f32 = 10,
    closing_origin_key: u64 = 0,
    closing_origin_contain_extreme: bool = false,
    closing_zoom: f32 = 1,
    closing_pan_x: f32 = 0,
    closing_pan_y: f32 = 0,
    closing_rotation: u2 = 0,
    morph_started: bool = false,
    slide_started: bool = false,
    morph: b.core.motion.Tween = .init(0, 0, 0, .linear),
    gallery_slide_dir: f32 = 0,
    gallery_slide_tween: b.core.motion.Tween = .init(1, 1, 0, .softEase),
    last_click_at: f64 = -1,
    last_click_pos: b.Point = .{},
    drag_start: ?b.Point = null,
    drag_moved: bool = false,
    rotation: u2 = 0,
    actual_size: bool = false,
    natural_zoom: f32 = 1,
    zoom: f32 = 1,
    pan_x: f32 = 0,
    pan_y: f32 = 0,
    drag_at: ?b.Point = null,

    fn setActivePath(lb: *LightboxState, path: []const u8, title: []const u8) void {
        if (path.len == 0 or path.len > lb.path_buf.len) return;
        @memcpy(lb.path_buf[0..path.len], path);
        lb.path_len = path.len;
        const name = b.fallback(title, std.fs.path.basename(path));
        var n = @min(name.len, lb.title_buf.len);
        while (n < name.len and n > 0 and name[n] & 0xc0 == 0x80) n -= 1;
        @memcpy(lb.title_buf[0..n], name[0..n]);
        lb.title_len = n;
    }

    fn clearContent(lb: *LightboxState) void {
        lb.* = .{};
    }

    pub fn openImage(lb: *LightboxState, path: []const u8, title: []const u8) void {
        lb.openImageFrom(path, title, null, 10, 0, 0);
    }

    pub fn openImageFrom(lb: *LightboxState, path: []const u8, title: []const u8, origin_rect: ?b.R, origin_radius: f32, origin_key: u64, size_bytes: i64) void {
        const start = if (lb.closing_active and origin_key == lb.closing_origin_key and b.same(path, lb.closing_path[0..lb.path_len])) lb.morph.value else 0;
        lb.clearContent();
        lb.setActivePath(path, title);
        if (lb.path_len == 0) return;
        lb.open = true;
        lb.origin_rect = origin_rect;
        lb.origin_radius = origin_radius;
        lb.origin_key = origin_key;
        lb.file_size_bytes = size_bytes;
        lb.morph = .init(start, 1, 0.320 * @max(0.35, 1 - start), .softEase);
    }

    pub fn setOpenInput(lb: *LightboxState, keyboard: bool) void {
        const duration: f64 = if (keyboard) 0.230 else 0.320;
        lb.morph.duration = duration * @max(0.35, 1 - lb.morph.from);
    }

    pub fn openGallery(lb: *LightboxState, paths: []const []const u8, index: usize, title: []const u8) void {
        lb.openGalleryFrom(paths, index, title, null, 10, 0, 0);
    }

    pub fn openGalleryFrom(lb: *LightboxState, paths: []const []const u8, index: usize, title: []const u8, origin_rect: ?b.R, origin_radius: f32, origin_key: u64, size_bytes: i64) void {
        if (paths.len == 0) return lb.clearContent();
        const idx = @min(index, paths.len - 1);
        lb.openImageFrom(paths[idx], title, origin_rect, origin_radius, origin_key, size_bytes);
        lb.gallery = paths;
        lb.gallery_index = idx;
        if (origin_rect) |tile| lb.gallery_source = .{ .index = idx, .tile = tile, .key = origin_key, .size = size_bytes };
    }

    pub fn isOriginHidden(lb: *const LightboxState, key: u64, reduce_motion: bool) bool {
        if (reduce_motion or key == 0) return false;
        if (lb.open) return lb.origin_key == key and lb.rotation == 0 and lb.zoom <= 1.05 and validOrigin(lb.origin_rect);
        return lb.closing_active and lb.closing_origin_key == key and validOrigin(lb.closing_origin_rect);
    }

    pub fn openMermaid(lb: *LightboxState, source: []const u8, title: []const u8) void {
        lb.clearContent();
        if (source.len == 0 or source.len > lb.mermaid_buf.len) return;
        @memcpy(lb.mermaid_buf[0..source.len], source);
        lb.mermaid_len = source.len;
        const name = b.fallback(title, "Mermaid");
        const n = @min(name.len, lb.title_buf.len);
        @memcpy(lb.title_buf[0..n], name[0..n]);
        lb.title_len = n;
        lb.open = true;
        lb.morph = .init(0, 1, 0.320, .softEase);
    }

    pub fn stepGallery(lb: *LightboxState, delta: i32) void {
        lb.stepGalleryInput(delta, false);
    }

    fn stepGalleryInput(lb: *LightboxState, delta: i32, keyboard: bool) void {
        if (lb.gallery.len <= 1) return;
        const len: i64 = @intCast(lb.gallery.len);
        const cur: i64 = @intCast(lb.gallery_index);
        const next: usize = @intCast(@mod(cur + delta, len));
        if (next == lb.gallery_index or lb.gallery[next].len == 0 or lb.gallery[next].len > lb.path_buf.len) return;
        lb.gallery_index = next;
        lb.slide_started = false;
        lb.gallery_slide_dir = if (delta < 0) -1 else 1;
        lb.gallery_slide_tween = .init(0, 1, if (keyboard) 0.155 else 0.200, .softEase);
        lb.morph.snap();
        lb.last_click_at = -1;
        lb.reset();
        const item = if (next < lb.gallery_items.len) lb.gallery_items[next] else null;
        lb.origin_radius = if (item) |it| it.radius else lb.origin_radius;
        lb.origin_rect = if (item) |it| it.tile else null;
        lb.origin_key = if (item) |it| it.key else 0;
        lb.origin_contain_extreme = if (item) |it| it.contain_extreme else false;
        lb.file_size_bytes = if (item) |it| it.size else 0;
        if (item == null) if (lb.gallery_source) |source| {
            if (source.index == next) {
                lb.origin_rect = source.tile;
                lb.origin_key = source.key;
                lb.file_size_bytes = source.size;
            }
        };
        lb.setActivePath(lb.gallery[next], if (item) |it| it.title else "");
    }

    pub fn rotate90(lb: *LightboxState) void {
        lb.rotation +%= 1;
        lb.fit();
    }

    pub fn close(lb: *LightboxState) void {
        lb.closeInput(false);
    }

    fn closeInput(lb: *LightboxState, keyboard: bool) void {
        if (!lb.open) return;
        lb.closing_active = true;
        lb.closing_path = lb.path_buf;
        lb.closing_title = lb.title_buf;
        lb.closing_origin_rect = if (lb.rotation == 0 and lb.zoom <= 1.05) lb.origin_rect else null;
        lb.closing_origin_radius = lb.origin_radius;
        lb.closing_origin_key = lb.origin_key;
        lb.closing_origin_contain_extreme = lb.origin_contain_extreme;
        lb.closing_rotation = lb.rotation;
        lb.closing_zoom = lb.zoom;
        lb.closing_pan_x = lb.pan_x;
        lb.closing_pan_y = lb.pan_y;
        lb.morph_started = false;
        const duration: f64 = if (keyboard) 0.200 else 0.260;
        lb.morph.retargetProportional(0, duration, duration * 0.35, .softEase);
        lb.gallery_slide_tween.snap();
        lb.open = false;
        lb.drag_at = null;
    }

    pub fn reset(lb: *LightboxState) void {
        lb.rotation = 0;
        lb.fit();
    }

    fn fit(lb: *LightboxState) void {
        lb.zoom = 1;
        lb.actual_size = false;
        lb.pan_x = 0;
        lb.pan_y = 0;
    }

    fn zoomAt(lb: *LightboxState, factor: f32, x: f32, y: f32) void {
        const zoom = std.math.clamp(lb.zoom * factor, 0.25, 8);
        const ratio = zoom / lb.zoom;
        lb.pan_x = x - ratio * (x - lb.pan_x);
        lb.pan_y = y - ratio * (y - lb.pan_y);
        lb.zoom = zoom;
        lb.actual_size = false;
    }
};

const modal_id = b.id("lightbox");
const image_id = b.id("lightbox.image");
const close_id = b.id("lightbox.close");
const step: f32 = 1.35;

fn dismiss(c: *b.C, lb: *LightboxState) void {
    lb.closeInput(c.focus_visible);
    c.requestFrame();
}

fn copyPathToClipboard(c: *b.C, path: []const u8) !void {
    if (path.len == 0) return;
    if (c.clipboard) |cb| {
        cb.write(cb.context, path) catch {};
    } else if (c.window) |win| {
        win.clipboardWrite(path) catch {};
    } else {
        c.copy_request = try c.temp().dupe(u8, path);
    }
}

fn validOrigin(origin: ?b.R) bool {
    const r = origin orelse return false;
    return r.w > 0 and r.h > 0;
}

fn unit(v: f32) f32 {
    return std.math.clamp(v, 0, 1);
}

fn lightboxInput(c: *b.C, lb: *LightboxState, cx: f32, cy: f32) void {
    var zoom_moved = false;
    var zoom_trackpad = false;
    var zoom_ended = false;
    for (c.events.items) |e| switch (e.input) {
        .key => |key| {
            if (c.layout.focus_trap != modal_id) continue;
            if (e.target == close_id and (key.code == .enter or key.code == .space)) return dismiss(c, lb);
            switch (@backingInt(key.code)) {
                27 => return dismiss(c, lb),
                37 => if (lb.gallery_index > 0) lb.stepGalleryInput(-1, true),
                39 => if (lb.gallery_index + 1 < lb.gallery.len) lb.stepGalleryInput(1, true),
                'R', 'r' => if (lb.path_len != 0) lb.rotate90(),
                187, 107, 43 => lb.zoomAt(step, 0, 0),
                189, 109, 45 => lb.zoomAt(1 / step, 0, 0),
                48, 96 => lb.fit(),
                49, 97 => toggleActual(lb),
                else => {},
            }
        },
        .scroll => |w| if (e.target == image_id) {
            const prev_zoom = lb.zoom;
            lb.zoomAt(std.math.pow(f32, step, std.math.clamp(-w.dy / 100, -4, 4)), w.at.x - cx, w.at.y - cy);
            if (@abs(lb.zoom - prev_zoom) > 0.0001) zoom_moved = true;
            if (w.source == .trackpad) zoom_trackpad = true;
        },
        .end_trackpad => if (e.target == image_id) {
            zoom_ended = true;
        },
        .down => |p| if (e.target == image_id) {
            lb.drag_at = p;
            lb.drag_start = p;
            lb.drag_moved = false;
        },
        .move => |p| if (e.target == image_id and e.dragging) {
            if (lb.drag_at) |last| {
                const dx = p.x - lb.drag_start.?.x;
                const dy = p.y - lb.drag_start.?.y;
                lb.drag_moved = lb.drag_moved or dx * dx + dy * dy > 16;
                if (lb.drag_moved) {
                    lb.pan_x += p.x - last.x;
                    lb.pan_y += p.y - last.y;
                    lb.drag_at = p;
                }
            }
        },
        .up => |p| {
            lb.drag_at = null;
            if (!e.clicked) continue;
            if (e.target == modal_id or e.target == close_id) return dismiss(c, lb);
            if (e.target == image_id and !lb.drag_moved) {
                const dx = p.x - lb.last_click_pos.x;
                const dy = p.y - lb.last_click_pos.y;
                if (c.now - lb.last_click_at <= 0.45 and dx * dx + dy * dy <= 16) {
                    if (lb.zoom > 1.05) lb.fit() else lb.zoomAt(@max(2, lb.natural_zoom) / lb.zoom, p.x - cx, p.y - cy);
                    lb.last_click_at = -1;
                } else {
                    lb.last_click_at = c.now;
                    lb.last_click_pos = p;
                }
            }
        },
        .blur => lb.drag_at = null,
        else => {},
    };
    c.holdScrollCadence(image_id, zoom_moved, zoom_trackpad, zoom_ended) catch {};
}

fn toggleActual(lb: *LightboxState) void {
    if (lb.actual_size) return lb.fit();
    lb.zoomAt(lb.natural_zoom / lb.zoom, 0, 0);
    lb.actual_size = true;
}

fn glassPill(c: *b.C, key: u64, r: b.R) !void {
    try c.region(key, r, false, .default);
    const rad = r.h * 0.5;
    if (c.palette.glass_level <= 0.005 or b.ui.theme.system_high_contrast) {
        try c.border(r, rad, b.ui.theme.hex(0x14102c), b.ui.theme.rgba(186, 178, 245, if (b.ui.theme.system_high_contrast) 0.85 else 0.24), 1);
        return;
    }
    const q = c.pixels(r);
    var sh = q;
    sh[1] += 6 * c.scale;
    try c.scene.shadow(sh, rad * c.scale, b.ui.theme.rgba(0, 0, 0, 0.36), 14 * c.scale, q, false);
    var dark_pal = b.ui.glass.overlayPalette(c.palette);
    dark_pal.dark = true;
    const fill = b.ui.theme.withAlpha(b.ui.theme.hex(0x14102c), b.ui.theme.glassTint(0.56, dark_pal.glass_level));
    var lens = b.ui.theme.regularGlass(dark_pal, @min(q[2], q[3]), c.scale, fill, 0.52, @splat(0));
    b.ui.glass.shapeOverlayLens(&lens, dark_pal, rad, 1.75);
    try c.scene.backdropGlassLens(q, rad * c.scale, lens);
}

fn chromeButton(c: *b.C, lb: *const LightboxState, key: u64, r: b.R, icon: ?b.w.IconId, label: []const u8) !bool {
    const hit = try c.control(key, r, lb.open);
    if (hit.hovered or (hit.focused and c.focus_visible)) try c.box(r, r.h / 2, .{ 1, 1, 1, 0.13 });
    if (icon) |id| {
        try c.icon(id, rect(r.x + (r.w - 16.5) / 2, r.y + (r.h - 16.5) / 2, 16.5, 16.5), .{ 1, 1, 1, 1 });
    } else try c.labelWeight(r, label, 12, .medium, .{ 1, 1, 1, 1 }, true);
    if (hit.hovered and lb.open) {
        const tip = if (icon) |mark| switch (mark) {
            .rotate_ccw => "Rotate left",
            .rotate_cw => "Rotate right (R)",
            .zoom_out => "Zoom out (−)",
            .zoom_in => "Zoom in (+)",
            .copy => "Copy path",
            .folder_open => "Reveal in folder",
            .external_link => "Open with system app",
            .x => "Close (Esc)",
            .chevron_left => "Previous image (←)",
            .chevron_right => "Next image (→)",
            else => "",
        } else if (key == b.id("lightbox.reset")) "Fit to screen" else "Actual size / Fit";
        const elapsed = c.now - c.hover_since;
        if (elapsed >= 0.5) try b.w.tooltip(c, r, tip) else c.scheduleWake(0.5 - elapsed);
    }
    if (hit.clicked) c.requestFrame();
    return hit.clicked;
}

fn metadata(c: *b.C, image: ?Texture, size: i64) ![]const u8 {
    const img = image orelse return "";
    const n = if (size > 0) size else img.size_bytes;
    const bytes = if (n >= 1 << 20)
        try std.fmt.allocPrint(c.temp(), " · {d:.1} MB", .{@as(f64, @floatFromInt(n)) / (1 << 20)})
    else if (n >= 1 << 10)
        try std.fmt.allocPrint(c.temp(), " · {d:.0} KB", .{@as(f64, @floatFromInt(n)) / (1 << 10)})
    else if (n > 0)
        try std.fmt.allocPrint(c.temp(), " · {d} B", .{n})
    else
        "";
    return std.fmt.allocPrint(c.temp(), "· {d} × {d}{s}", .{ img.original_width, img.original_height, bytes });
}

fn paintChrome(c: *b.C, lb: *LightboxState, vp: b.R, image: ?Texture, path: []const u8, title: []const u8, cy: f32) !void {
    const is_mem = std.mem.startsWith(u8, path, "mem://");
    const file = path.len > 0 and !is_mem;
    const is_remote = std.ascii.startsWithIgnoreCase(path, "https://");
    const has_mermaid = !file and !is_mem and lb.mermaid_len > 0;
    const top_w: f32 = if (is_remote) 119 else if (file) 153 else if (has_mermaid) 85 else 42;
    const insets = if (c.window) |win| win.titlebarInsets() else b.ui.platform.TitlebarInsets{};
    const info_x = vp.x + @max(20, insets.left + 16);
    const tools = rect(vp.right() - @max(20, insets.right + 16) - top_w, vp.y + 16, top_w, 38);
    try glassPill(c, b.id("lightbox.actions"), tools);
    var x = tools.x + 5;
    const y = tools.y + 3;
    if (file) {
        if (try chromeButton(c, lb, b.id("lightbox.copy_path"), rect(x, y, 32, 32), .copy, "")) try copyPathToClipboard(c, path);
        x += 34;
        if (!is_remote) {
            if (try chromeButton(c, lb, b.id("lightbox.reveal"), rect(x, y, 32, 32), .folder_open, "")) b.ui.platform.revealPath(c.temp(), path) catch {};
            x += 34;
        }
        if (try chromeButton(c, lb, b.id("lightbox.open_ext"), rect(x, y, 32, 32), .external_link, "")) b.ui.platform.openPath(c.temp(), path) catch {};
        x += 37;
        try c.box(rect(x, y + 7, 1, 18), 0, b.ui.theme.rgba(186, 178, 245, 0.24));
        x += 6;
    } else if (has_mermaid) {
        if (try chromeButton(c, lb, b.id("lightbox.copy_source"), rect(x, y, 32, 32), .copy, "")) try copyPathToClipboard(c, lb.mermaid_buf[0..lb.mermaid_len]);
        x += 37;
        try c.box(rect(x, y + 7, 1, 18), 0, b.ui.theme.rgba(186, 178, 245, 0.24));
        x += 6;
    }
    _ = try chromeButton(c, lb, close_id, rect(x, y, 32, 32), .x, "");

    const dimensions = try metadata(c, image, lb.file_size_bytes);
    const details = if (lb.gallery.len > 1)
        try std.fmt.allocPrint(c.temp(), "{s} · {d} / {d}", .{ dimensions, lb.gallery_index + 1, lb.gallery.len })
    else
        dimensions;
    const title_w = try b.textWidth(c, title, 12.5, b.weight(580));
    const meta_metrics = try c.text.measure(details, .{ .px = 11.5 * c.scale, .mono = true, .tnum = true }, 0);
    const meta_w = @ceil(meta_metrics.width / c.scale);
    const info = rect(info_x, tools.y, @max(0, @min(560, tools.x - info_x - 12, 58.5 + title_w + meta_w)), 38);
    if (info.w >= 40) {
        try glassPill(c, b.id("lightbox.info"), info);
        const mark = rect(info.x + 14, info.y + 11.75, 14.5, 14.5);
        if (is_mem) try c.icon(.camera, mark, .{ 1, 1, 1, 1 }) else if (file) try c.fileIcon(path, mark) else try c.icon(.workflow_dag, mark, .{ 1, 1, 1, 1 });
        const mw = @min(meta_w, @max(0, info.w - 58.5 - @min(title_w, 60)));
        try c.labelWeight(rect(info.x + 36.5, info.y, @max(0, info.w - 58.5 - mw), 38), title, 12.5, b.weight(580), b.ui.theme.hex(0xf4f6fa), false);
        try b.composer.drawTnumLabel(c, rect(info.right() - mw - 14, info.y, mw, 38), details, 11.5, .regular, true, b.ui.theme.rgba(226, 232, 240, 0.72));
    }
    if (image != null or lb.mermaid_len != 0) {
        const width: f32 = if (file or is_mem) 245 else 172;
        const bar = rect(vp.x + (vp.w - width) / 2, vp.bottom() - 62, width, 42);
        try glassPill(c, b.id("lightbox.tools"), bar);
        x = bar.x + 4;
        const by = bar.y + 5;
        if (file or is_mem) {
            if (try chromeButton(c, lb, b.id("lightbox.rotate_ccw"), rect(x, by, 32, 32), .rotate_ccw, "")) {
                lb.rotation -%= 1;
                lb.fit();
            }
            if (try chromeButton(c, lb, b.id("lightbox.rotate"), rect(x + 32, by, 32, 32), .rotate_cw, "")) lb.rotate90();
            try c.box(rect(x + 68, by + 7, 1, 18), 0, .{ 1, 1, 1, 0.18 });
            x += 73;
        }
        if (try chromeButton(c, lb, b.id("lightbox.minus"), rect(x, by, 32, 32), .zoom_out, "")) lb.zoomAt(1 / step, 0, 0);
        const pct = try std.fmt.allocPrint(c.temp(), "{d}%", .{@as(u32, @intFromFloat(@round(lb.zoom / @max(0.001, lb.natural_zoom) * 100)))});
        if (try chromeButton(c, lb, b.id("lightbox.reset"), rect(x + 32, by, 54, 32), null, pct)) lb.fit();
        if (try chromeButton(c, lb, b.id("lightbox.plus"), rect(x + 86, by, 32, 32), .zoom_in, "")) lb.zoomAt(step, 0, 0);
        if (try chromeButton(c, lb, b.id("lightbox.actual"), rect(x + 118, by, 46, 32), null, if (lb.actual_size) "Fit" else "1:1")) toggleActual(lb);
    }
    if (lb.gallery.len > 1) {
        for ([_]i32{ -1, 1 }) |dir| {
            const left = dir < 0;
            if ((left and lb.gallery_index == 0) or (!left and lb.gallery_index + 1 == lb.gallery.len)) continue;
            const r = rect(if (left) vp.x + 20 else vp.right() - 60, cy - 20, 40, 40);
            const id = if (left) b.id("lightbox.prev") else b.id("lightbox.next");
            try glassPill(c, b.w.childId(id, 1), r);
            if (try chromeButton(c, lb, id, r.inset(.all(4)), if (left) .chevron_left else .chevron_right, "")) lb.stepGalleryInput(dir, c.focus_visible);
        }
    }
}

pub fn paintLightbox(c: *b.C, cache: *ImageCache, lb: *LightboxState, viewport: b.R) !void {
    if (!lb.open and !lb.closing_active) return;
    const stage = viewport.inset(.{ .top = 68, .bottom = 76, .left = 32, .right = 32 });
    const cx = stage.x + stage.w / 2;
    const cy = stage.y + stage.h / 2;
    if (lb.open) lightboxInput(c, lb, cx, cy);

    const rm = c.scheduler.reduce_motion;
    if (rm) {
        lb.morph.duration = 0.15;
        lb.morph.easing = .easeOut;
        lb.gallery_slide_tween.duration = 0.15;
        lb.gallery_slide_tween.easing = .easeOut;
    }
    if (c.instant_transition) {
        lb.morph.snap();
        lb.gallery_slide_tween.snap();
    } else {
        // The first paint can follow a long idle period. Start each clock on that paint.
        if (lb.morph_started) _ = lb.morph.step(c.dt);
        if (lb.slide_started) _ = lb.gallery_slide_tween.step(c.dt);
        lb.morph_started = true;
        lb.slide_started = true;
    }
    const closing = lb.closing_active;
    const closing_done = closing and !lb.morph.active;
    if (lb.morph.active or lb.gallery_slide_tween.active) c.active[1] = true;
    const k: f32 = if (closing_done) 0 else @floatCast(lb.morph.value);
    const u: f32 = if (closing_done) 1 else @floatCast(lb.morph.elapsed / @max(0.001, lb.morph.duration));
    const backdrop = if (closing_done) @as(f32, 0) else if (rm or !closing) k else unit(1 - u / 0.72);
    const chrome = if (closing_done) @as(f32, 0) else if (rm) k else if (closing) unit(1 - u / 0.30) else unit((k - 0.48) / 0.52);

    const path = if (closing) lb.closing_path[0..lb.path_len] else lb.path_buf[0..lb.path_len];
    const title = if (closing) lb.closing_title[0..lb.title_len] else lb.title_buf[0..lb.title_len];
    const thumb_cached = try cache.cachedPreview(c, path);
    // Paint the cached thumbnail at full geometry while the full resolution upload is in flight,
    // and hand off directly to the thumbnail texture on the final resting close frame (`k == 0`)
    // so the frame-N -> frame-N+1 transition back to `sourceThumbnail` is bit-for-bit identical.
    const image = if (closing_done)
        (thumb_cached orelse try cache.get(c, path, .full))
    else
        (try cache.get(c, path, .full)) orelse thumb_cached;
    const origin = if (closing) lb.closing_origin_rect else lb.origin_rect;
    const origin_contain = if (closing) lb.closing_origin_contain_extreme else lb.origin_contain_extreme;
    const hero = !rm and validOrigin(origin) and !origin.?.intersect(viewport).isEmpty() and image != null and lb.mermaid_len == 0;

    // On the final closing frame, `sourceThumbnail` has already skipped painting the
    // underlying tile because `closing_active` was still true during timeline layout.
    // For hero transitions we MUST paint the resting `k == 0` tile in this frame before
    // clearing lightbox state, avoiding a 1-frame blank hole flash.
    if (closing_done and !hero) {
        lb.clearContent();
        c.requestFrame();
        return;
    }

    try c.pushOverlay(if (lb.open) modal_id else null, lb.open);
    defer c.popOverlay();
    c.layer.topmost = true;
    c.layer.interactive = lb.open;
    c.layer.motion_layer = .overlay;
    c.layer.wheel = if (lb.open) image_id else null;
    if (lb.open) {
        try c.region(modal_id, viewport, false, .default);
        if (c.layout.focus_trap != modal_id) c.layer.initial_focus = close_id;
    }
    if (backdrop > 0) {
        try c.box(viewport, 0, b.ui.theme.rgba(6, 4, 16, 0.86 * backdrop));
    }
    const slide: f32 = @floatCast(lb.gallery_slide_tween.value);
    const alpha = (if (hero) @as(f32, 1) else if (closing or rm) k else unit(u / 0.35)) * (if (rm) slide else 0.25 + 0.75 * slide);
    const zoom = if (closing) lb.closing_zoom else lb.zoom;
    const rotation = if (closing) lb.closing_rotation else lb.rotation;
    var pan_x = if (closing) lb.closing_pan_x else lb.pan_x;
    var pan_y = if (closing) lb.closing_pan_y else lb.pan_y;
    const first = c.scene.items.items.len;
    const clips = c.scene.clips.items.len;
    const fallback_scale: f32 = if (rm) 1 else 0.94 + 0.06 * k;
    if (lb.mermaid_len > 0) {
        var layout: b.mermaid_view.Layout = undefined;
        if (try layout.prepare(c, lb.mermaid_buf[0..lb.mermaid_len])) {
            const fit = @min(stage.w / @max(1, layout.extent.w), stage.h / @max(1, layout.extent.h));
            lb.natural_zoom = 1 / @max(0.01, fit);
            const width = layout.extent.w * fit * zoom * fallback_scale;
            const height = layout.extent.h * fit * zoom * fallback_scale;
            const mx = @max(0, (width - stage.w) / 2);
            const my = @max(0, (height - stage.h) / 2);
            pan_x = std.math.clamp(pan_x, -mx, mx);
            pan_y = std.math.clamp(pan_y, -my, my);
            const dest = rect(cx - width / 2 + pan_x, cy - height / 2 + pan_y, width, height);
            try c.region(image_id, dest.intersect(stage), false, .grab);
            try c.scene.pushClip(c.pixels(stage), 0);
            defer c.scene.popClip() catch unreachable;
            try c.border(dest.outset(.all(12)), 12, c.palette.panel_opaque, c.palette.border_subtle, 1);
            try layout.draw(c, dest);
        }
    } else if (image) |img| {
        const swapped = rotation % 2 != 0;
        const w = b.num(if (swapped) img.original_height else img.original_width);
        const h = b.num(if (swapped) img.original_width else img.original_height);
        const fit = @max(0.001, @min(1, @min(stage.w / w, stage.h / h)));
        lb.natural_zoom = 1 / fit;
        const fit_w = w * fit;
        const fit_h = h * fit;
        const mx = @max(0, (fit_w * zoom - stage.w) / 2);
        const my = @max(0, (fit_h * zoom - stage.h) / 2);
        pan_x = std.math.clamp(pan_x, -mx, mx);
        pan_y = std.math.clamp(pan_y, -my, my);
        const target_w = fit_w * zoom;
        const target_h = fit_h * zoom;
        var x = cx + pan_x;
        var y = cy + pan_y;
        var width = target_w * fallback_scale;
        var height = target_h * fallback_scale;
        var radius: f32 = 6;
        var uv: [4]f32 = .{ 0, 0, 1, 1 };
        const native = w / @max(0.001, h);
        var contain_bg_rect: ?b.R = null;
        if (hero) {
            const o_raw = origin.?;
            const is_extreme = origin_contain and (native > 2.5 or native < 0.45);
            const o = if (is_extreme) blk: {
                const r_ratio = o_raw.w / @max(0.001, o_raw.h);
                const uu = @min(@as(f32, 1), r_ratio / native);
                const vv = @min(@as(f32, 1), native / r_ratio);
                contain_bg_rect = o_raw;
                break :blk rect(o_raw.x + (1 - vv) * o_raw.w / 2, o_raw.y + (1 - uu) * o_raw.h / 2, vv * o_raw.w, uu * o_raw.h);
            } else o_raw;
            width = o.w + (target_w - o.w) * k;
            height = o.h + (target_h - o.h) * k;
            x = o.x + o.w / 2 + (cx + pan_x - (o.x + o.w / 2)) * k;
            y = o.y + o.h / 2 + (cy + pan_y - (o.y + o.h / 2)) * k;
            const origin_radius = if (closing) lb.closing_origin_radius else lb.origin_radius;
            radius = if (is_extreme) 6 * k else origin_radius + (6 - origin_radius) * k;
            if (!is_extreme and rotation == 0) {
                // Compute distortion-free cover UV for the intermediate box so square/cropped
                // thumbnails smoothly un-crop on open and re-crop on close without jumping.
                const cur_ratio = width / @max(0.001, height);
                const u_span = @min(@as(f32, 1), cur_ratio / native);
                const v_span = @min(@as(f32, 1), native / cur_ratio);
                uv = .{ (1 - u_span) / 2, (1 - v_span) / 2, (1 + u_span) / 2, (1 + v_span) / 2 };
            }
        }
        if (!rm) x += (1 - slide) * 32 * lb.gallery_slide_dir;
        const frame = rect(x - width / 2, y - height / 2, width, height);
        const dw = if (swapped) height else width;
        const dh = if (swapped) width else height;
        const dest = rect(x - dw / 2, y - dh / 2, dw, dh);
        if (!closing_done) {
            try c.region(image_id, frame.intersect(viewport), false, if (lb.drag_at == null) .grab else .grabbing);
        }
        const q = c.pixels(frame);
        if (k > 0.001) {
            try c.scene.shadow(.{ q[0], q[1] + 14 * c.scale, q[2], q[3] }, radius * c.scale, .{ 0, 0, 0, 0.48 * k }, 22 * c.scale, q, false);
        }
        if (contain_bg_rect) |bg_r| {
            const bg_alpha = (1 - k);
            if (bg_alpha > 0.001) {
                const origin_radius = if (closing) lb.closing_origin_radius else lb.origin_radius;
                try c.box(bg_r, origin_radius, b.ui.theme.withAlpha(c.palette.surface_raised, c.palette.surface_raised[3] * bg_alpha));
            }
        } else if (hero and k < 0.999) {
            // Preserve the thumbnail's `surface_raised` backing for transparent PNGs as `k -> 0`.
            try c.box(frame, radius, b.ui.theme.withAlpha(c.palette.surface_raised, c.palette.surface_raised[3] * (1 - k)));
        }
        try c.scene.image(c.pixels(dest), radius * c.scale, img.handle, uv, img.handle);
        if (rotation != 0) {
            const angle = b.num(rotation) * (std.math.pi / 2.0);
            const cs = @cos(angle);
            const sn = @sin(angle);
            const px = x * c.scale;
            const py = y * c.scale;
            c.scene.transformLast(.{ cs, -sn, px - cs * px + sn * py }, .{ sn, cs, py - sn * px - cs * py });
        }
        const rim: b.w.Color = if (hero)
            b.ui.theme.mix(c.palette.border_subtle, .{ 1, 1, 1, 0.12 }, k)
        else
            .{ 1, 1, 1, 0.12 * k };
        if (contain_bg_rect) |bg_r| {
            const origin_radius = if (closing) lb.closing_origin_radius else lb.origin_radius;
            if (1 - k > 0.001) try c.border(bg_r, origin_radius, .{ 0, 0, 0, 0 }, b.ui.theme.withAlpha(c.palette.border_subtle, c.palette.border_subtle[3] * (1 - k)), 1);
            if (k > 0.001) try c.border(frame, radius, .{ 0, 0, 0, 0 }, .{ 1, 1, 1, 0.12 * k }, 1);
        } else {
            try c.border(frame, radius, .{ 0, 0, 0, 0 }, rim, 1);
        }
    } else try c.icon(.image_off, rect(cx - 18, cy - 18, 36, 36), .{ 1, 1, 1, 0.8 });
    if (!closing) {
        lb.pan_x = pan_x;
        lb.pan_y = pan_y;
    }
    c.scene.applyPoseAndOpacity(first, clips, 0, 0, 1, 1, 0, 0, alpha);
    if (!closing_done) {
        const chrome_first = c.scene.items.items.len;
        try paintChrome(c, lb, viewport, image, path, title, viewport.y + viewport.h / 2);
        c.scene.applyPoseAndOpacity(chrome_first, c.scene.clips.items.len, 0, 0, 1, 1, 0, 0, chrome);
    }
    if (closing_done) {
        lb.clearContent();
        c.requestFrame();
    }
}

test "video attachments recognize persisted paths and MIME hints and reserve space before decoding" {
    const t = std.testing;
    try t.expect(isVideo(.{ .path = "capture.MP4" }));
    try t.expect(isVideo(.{ .path = "stored", .name = "camera.mov" }));
    try t.expect(isVideo(.{ .path = "stored", .mimeType = "VIDEO/webm" }));
    try t.expect(!isVideo(.{ .path = "capture.mp4.png" }));
    try t.expect(!isVideo(.{ .mimeType = "audio/mp4" }));
    try t.expect(!isImage(.{ .mimeType = "image/png", .path = "screen.mp4" }));
    const portrait = videoFrame(rect(0, 0, 288, 162), 1080, 1920);
    try t.expectApproxEqAbs(@as(f32, 162), portrait.h, 0.001);
    try t.expectApproxEqAbs(@as(f32, 144), portrait.x + portrait.w / 2, 0.001);
    try t.expectApproxEqAbs(@as(f32, 9.0 / 16.0), portrait.w / portrait.h, 0.001);
    var flow = AttachmentLayout{ .area = rect(0, 0, 198, 0) };
    const first = flow.video(false);
    const second = flow.video(false);
    try t.expectEqual(first.bottom() + 6, second.y);
    try t.expectEqual(second.bottom(), flow.heightUsed());
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    try t.expectEqualStrings("0:04", try videoTime(arena.allocator(), 4));
    try t.expectEqualStrings("1:01:02", try videoTime(arena.allocator(), 3662));
}

test "a video can start before decoding finishes without opening the image gallery or reading a remote path" {
    const t = std.testing;
    var store = try b.Store.init(t.allocator, "");
    defer store.deinit();
    var work = try b.WorkbenchState.init(t.allocator);
    defer work.deinit();
    const tester = try b.ui.tester.Tester.init(t.allocator, 400, 300, false);
    defer tester.deinit();
    const root = if (std.fs.path.sep == '/') "/work" else "C:\\work";
    var f = b.Frame{ .c = tester.ctx, .s = &work, .store = &store, .snap = .{}, .project = .{ .Path = root } };
    const View = struct {
        fn draw(c: *b.C, area: b.R) !void {
            const frame = b.Frame.get(c);
            frame.actions = .empty;
            const file = b.p.Attachment{ .path = "clip.MP4", .name = "Screen recording.mp4" };
            var flow = AttachmentLayout{ .area = area };
            try attachmentThumbnail(frame, 77, flow.next(frame, file), file);
        }
    };
    tester.setView(View.draw, &f);
    try tester.frame();
    try tester.click(44, 26);
    try tester.frame();
    try t.expectEqual(1, f.actions.items.len);
    const play = f.actions.items[0].play_video;
    try t.expectEqualStrings("Screen recording.mp4", play.title);
    try t.expectEqualStrings(root ++ std.fs.path.sep_str ++ "clip.MP4", play.file.path);
    try t.expectEqual(root.len, play.file.project_root_len);
    try t.expect(!work.lightbox.open);
    f.remote_chat = true;
    tester.ctx.requestFrame();
    try tester.frame();
    try tester.click(44, 26);
    try tester.frame();
    try t.expectEqual(0, f.actions.items.len);
}

test "cached surfaces pin replayed images and repaint missing or pending textures" {
    const t = std.testing;
    const a = t.allocator;
    const c = try b.C.init(a, null);
    defer c.deinit();
    // Only the handle registry is consulted. No device or uploads are needed.
    const renderer = try a.create(Renderer);
    defer a.destroy(renderer);
    renderer.resources.textures = .empty;
    defer renderer.resources.textures.deinit(a);
    const handle = 37;
    try renderer.resources.textures.put(a, handle, undefined);
    const idx = @backingInt(ImageSize.inline_view);
    var cache = ImageCache.init(a, t.io);
    defer cache.entries.deinit(a);
    try cache.entries.put(a, "fixture", .{});
    const entry = cache.entries.getPtr("fixture").?;
    const bounds = rect(10, 10, 200, 150);
    try c.beginFrame(640, 480, 1, 1);
    const pending = c.beginIslandRecord(101, bounds, 42);
    entry.in_flight[idx] = true;
    {
        c.renderer = renderer;
        defer c.renderer = null;
        try t.expect(try cache.get(c, "fixture", .inline_view) == null);
    }
    try c.finishIslandRecord(pending);
    try t.expect(!c.islands.contains(101));
    entry.in_flight[idx] = false;
    cache.storeTexture(c, renderer, entry, idx, .{ .handle = handle, .width = 2, .height = 2, .original_width = 2, .original_height = 2 });
    const ready = c.beginIslandRecord(101, bounds, 42);
    try c.scene.image(.{ 20, 20, 30, 30 }, 0, handle, .{ 0, 0, 1, 1 }, 1);
    try c.finishIslandRecord(ready);
    _ = try c.finishFrame(false);

    try c.beginFrame(640, 480, 1, 2);
    {
        c.renderer = renderer;
        defer c.renderer = null;
        try t.expect(try c.tryReplayIsland(101, bounds, 42));
        cache.max_gpu_bytes = 1;
        cache.trim(renderer, c);
        try t.expectEqual(c.serial, entry.last_serial[idx]);
        try t.expectEqual(handle, entry.textures[idx].?.handle);
    }
    _ = try c.finishFrame(false);
    try c.beginFrame(640, 480, 1, 3);
    try t.expect(!c.islandUsesTexture(handle));
    _ = renderer.resources.textures.remove(handle);
    {
        c.renderer = renderer;
        defer c.renderer = null;
        try t.expect(!try c.tryReplayIsland(101, bounds, 42));
        try t.expectEqual(0, c.scene.items.items.len);
    }
    _ = try c.finishFrame(false);
}

test "an asynchronous image completion requests just one redraw" {
    const t = std.testing;
    var cache = ImageCache.init(t.allocator, t.io);
    try t.expect(!cache.takeRedraw());
    var decoder = AsyncDecoder{ .allocator = t.allocator, .io = t.io, .http = .init(t.allocator, t.io, .{}), .window = null, .thread = undefined, .redraw = true };
    defer decoder.http.deinit();
    cache.decoder = &decoder;
    try t.expect(cache.takeRedraw());
    try t.expect(!cache.takeRedraw());
    decoder.redraw = true;
    _ = decoder.takeReady();
    try t.expect(!cache.takeRedraw());
}

test "inline images follow DPI and retain full lightbox resolution" {
    const t = std.testing;
    try t.expectEqual([2]u32{ 720, 480 }, rasterLimit(.inline_view, 1));
    try t.expectEqual([2]u32{ 960, 640 }, rasterLimit(.inline_view, 2));
    try t.expectEqual([2]u32{ 520, 400 }, rasterLimit(.inline_group, 2));
    try t.expectEqual(ImageSize.inline_view.slot(), ImageSize.inline_group.slot());
    try t.expectEqual([2]u32{ 2048, 2048 }, rasterLimit(.full, 1));
    const tex: Texture = .{ .handle = 1, .width = 720, .height = 405, .original_width = 3840, .original_height = 2160 };
    try t.expect(needsHigherResolution(tex, .inline_view, 2));
    try t.expect(!needsHigherResolution(tex, .inline_view, 1));
    try t.expect(!needsHigherResolution(tex, .thumbnail, 2));
    try t.expect(!needsHigherResolution(tex, .inline_group, 2));
}

test "a backlogged image decoder resumes after handing off its ready pixels" {
    const t = std.testing;
    var dec = AsyncDecoder{ .allocator = t.allocator, .io = t.io, .http = .init(t.allocator, t.io, .{}), .window = null, .thread = undefined };
    defer dec.http.deinit();
    try t.expect(!dec.canDecode());
    try dec.enqueue("test", .full, 1, 0);
    defer {
        for (dec.pending.items) |job| t.allocator.free(job.path);
        dec.pending.deinit(t.allocator);
    }
    try t.expect(dec.canDecode());
    dec.ready_bytes = 8 * 1024 * 1024;
    try t.expect(!dec.canDecode());
    _ = dec.takeReady();
    try t.expect(dec.canDecode());
    defer dec.ready.deinit(t.allocator);
    for (&dec.ready.slots) |*slot| {
        slot.* = .{ .path = try t.allocator.dupe(u8, "failed.png"), .size = .thumbnail };
        dec.ready.len += 1;
    }
    try t.expect(!dec.canDecode());
    var batch = dec.takeReady();
    defer batch.deinit(t.allocator);
    try t.expectEqual(32, batch.len);
    try t.expect(dec.canDecode());
    try t.expectEqualStrings("failed.png", batch.slots[31].path);
}

test "lightbox durations follow activation source and remaining travel" {
    var lb = LightboxState{};
    lb.openImage("cat.png", "Cat");
    try std.testing.expectEqual(@as(f64, 0.320), lb.morph.duration);
    lb.setOpenInput(true);
    try std.testing.expectEqual(@as(f64, 0.230), lb.morph.duration);
    lb.morph.value = 0.25;
    lb.closeInput(false);
    try std.testing.expectApproxEqAbs(@as(f64, 0.260 * 0.35), lb.morph.duration, 1e-8);
    lb.openImage("cat.png", "Cat");
    try std.testing.expectApproxEqAbs(@as(f64, 0.320 * 0.75), lb.morph.duration, 1e-8);
    try std.testing.expectEqual(b.core.motion.Easing.softEase, lb.morph.easing);
    const paths = [_][]const u8{ "cat.png", "dog.png" };
    lb.openGallery(&paths, 0, "Cat");
    lb.stepGalleryInput(1, true);
    try std.testing.expectEqual(@as(f64, 0.155), lb.gallery_slide_tween.duration);
    lb.stepGallery(-1);
    try std.testing.expectEqual(@as(f64, 0.2), lb.gallery_slide_tween.duration);
    lb.closeInput(true);
    try std.testing.expectEqual(@as(f64, 0.2), lb.morph.duration);
}

test "compact full images keep visible and remote textures and release stale local pixels" {
    const t = std.testing;
    const a = t.allocator;
    const c = try b.C.init(a, null);
    defer c.deinit();
    const r = try a.create(Renderer);
    defer a.destroy(r);
    r.resources.textures = .empty;
    defer r.resources.textures.deinit(a);
    var cache = ImageCache.init(a, t.io);
    defer cache.entries.deinit(a);
    const idx = ImageSize.full.slot();
    const paths = [_][]const u8{ "closed.png", "mem://cua/shot.png", "https://example.org/photo", "visible.png" };
    try c.beginFrame(640, 480, 1, 1);
    for (paths, 1..) |path, i| {
        try cache.entries.put(a, path, .{ .local_inline = i == 1 or i == 4 });
        cache.storeTexture(c, r, cache.entries.getPtr(path).?, idx, .{ .handle = i, .width = 1024, .height = 1024, .original_width = 2048, .original_height = 2048 });
    }
    _ = try c.finishFrame(false);
    try c.beginFrame(640, 480, 1, 2);
    cache.touch(c, cache.entries.getPtr(paths[3]).?, idx);
    cache.trim(r, c);
    try t.expectEqual(16 << 20, cache.gpu_bytes);
    cache.compact_local = true;
    cache.trim(r, c);
    try t.expectEqual(8 << 20, cache.gpu_bytes);
    for (paths[0..2]) |path| {
        try t.expect(cache.entries.getPtr(path).?.textures[idx] == null);
        try t.expectEqual([2]u32{ 2048, 2048 }, cache.originalSize(path).?);
    }
    for (paths[2..]) |path| try t.expect(cache.entries.getPtr(path).?.textures[idx] != null);
    _ = try c.finishFrame(false);
}

test "compact previews evict only unpinned local pixels and retain dimensions" {
    const t = std.testing;
    const a = t.allocator;
    const c = try b.C.init(a, null);
    defer c.deinit();
    const r = try a.create(Renderer);
    defer a.destroy(r);
    r.resources.textures = .empty;
    defer r.resources.textures.deinit(a);
    var cache = ImageCache.init(a, t.io);
    defer cache.entries.deinit(a);
    const idx = ImageSize.inline_view.slot();
    const paths = [_][]const u8{ "old.png", "new.png", "visible.png", "https://example.org/photo" };
    try c.beginFrame(640, 480, 1, 1);
    for (paths, 1..) |path, i| {
        try cache.entries.put(a, path, .{ .local_inline = i < paths.len });
        cache.storeTexture(c, r, cache.entries.getPtr(path).?, idx, .{ .handle = i, .width = 512, .height = 512, .original_width = 2050, .original_height = 2050 });
    }
    try t.expectEqual(3 << 20, cache.local_bytes);
    try t.expectEqual(cache.local_bytes, cache.pinned_bytes);
    cache.compact_local = true;
    cache.trimLocal(r, c);
    try t.expectEqual(4 << 20, cache.gpu_bytes);
    _ = try c.finishFrame(false);
    try c.beginFrame(640, 480, 1, 2);
    const visible = cache.entries.getPtr(paths[2]).?;
    for (0..2) |_| cache.touch(c, visible, idx);
    try t.expectEqual(1 << 20, cache.pinned_bytes);
    cache.compact_local = false;
    cache.trimLocal(r, c);
    try t.expectEqual(3 << 20, cache.local_bytes);
    cache.compact_local = true;
    cache.trimLocal(r, c);
    try t.expectEqual(2 << 20, cache.local_bytes);
    try t.expectEqual(3 << 20, cache.gpu_bytes);
    try t.expect(cache.entries.getPtr(paths[0]).?.textures[idx] == null);
    try t.expectEqual([2]u32{ 2050, 2050 }, cache.originalSize(paths[0]).?);
    for (paths[1..]) |path| try t.expect(cache.entries.getPtr(path).?.textures[idx] != null);
    cache.storeTexture(c, r, visible, idx, .{ .handle = 37, .width = 900, .height = 600, .original_width = 2050, .original_height = 2050 });
    cache.trimLocal(r, c);
    try t.expectEqual(900 * 600 * 4, cache.local_bytes);
    try t.expectEqual(cache.local_bytes, cache.pinned_bytes);
    try t.expectEqual(37, visible.textures[idx].?.handle);
    try t.expectEqual(4, cache.entries.getPtr(paths[3]).?.textures[idx].?.handle);
    _ = try c.finishFrame(false);
}

test "async image loading sheen and reveal settle cleanly to 0 FPS" {
    const t = std.testing;
    const a = t.allocator;
    const c = try b.C.init(a, null);
    defer c.deinit();
    c.scheduler.reduce_motion = false;

    const key = b.id("session.img.reveal.test");
    const box = rect(20, 20, 240, 160);

    // 1. In-flight placeholder requests subtle (<= 30 FPS) cadence; inactive placeholder stays at 0 FPS.
    try c.beginFrame(640, 480, 2, 1.0);
    try paintLoadingSheen(c, box, 10, false);
    try t.expectEqual(@as(u32, 0), c.animationRate());
    try markImageLoading(c, key);
    try paintLoadingSheen(c, box, 10, true);
    const subtle_hz = c.animationRate();
    try t.expect(subtle_hz > 0 and subtle_hz <= 30);
    _ = try c.finishFrame(false);

    // 2. Async decode arrives after an idle gap (dt = 4.0s): reveal starts gently (does not pop to 1.0).
    const tex = Texture{
        .handle = 42,
        .width = 240,
        .height = 160,
        .original_width = 480,
        .original_height = 320,
        .async_loaded = true,
        .loaded_at = 5.0,
    };
    try c.beginFrame(640, 480, 2, 5.0);
    const rev0 = try stepImageReveal(c, key, tex);
    try t.expect(rev0.animating);
    try t.expect(rev0.opacity > 0.0 and rev0.opacity < 0.45);
    try t.expect(rev0.scale > 1.005 and rev0.scale <= 1.022);
    try t.expect(c.animationRate() >= 60);
    _ = try c.finishFrame(false);

    // 3. Stepping past 0.24s completes the reveal and returns strictly to 0 FPS at rest.
    var now: f64 = 5.0;
    var settled = false;
    for (0..30) |_| {
        now += 1.0 / 60.0;
        try c.beginFrame(640, 480, 2, now);
        const rev = try stepImageReveal(c, key, tex);
        if (!rev.animating and rev.opacity == 1.0 and rev.scale == 1.0 and c.animationRate() == 0) {
            settled = true;
            _ = try c.finishFrame(false);
            break;
        }
        _ = try c.finishFrame(false);
    }
    try t.expect(settled);

    // 4. Already-loaded texture stays instant (0 FPS) even if memory is pruned after > 0.5s scroll-away.
    _ = c.state.remove(b.keyId(key, "img.reveal"));
    try c.beginFrame(640, 480, 2, 7.0);
    const rev_scroll = try stepImageReveal(c, key, tex);
    try t.expect(!rev_scroll.animating);
    try t.expectEqual(@as(f32, 1.0), rev_scroll.opacity);
    try t.expectEqual(@as(u32, 0), c.animationRate());
    _ = try c.finishFrame(false);

    // 5. Reduce Motion keeps loading sheen at 0 FPS and fades opacity without scale motion.
    c.scheduler.reduce_motion = true;
    const rm_key = b.id("session.img.reveal.rm");
    try c.beginFrame(640, 480, 2, 8.0);
    try markImageLoading(c, rm_key);
    try paintLoadingSheen(c, box, 10, true);
    try t.expectEqual(@as(u32, 0), c.animationRate());
    _ = try c.finishFrame(false);

    const rm_tex = Texture{
        .handle = 43,
        .width = 240,
        .height = 160,
        .original_width = 480,
        .original_height = 320,
        .async_loaded = true,
        .loaded_at = 8.1,
    };
    try c.beginFrame(640, 480, 2, 8.1);
    const rev_rm = try stepImageReveal(c, rm_key, rm_tex);
    try t.expect(rev_rm.animating);
    try t.expectEqual(@as(f32, 1.0), rev_rm.scale);
    try t.expect(rev_rm.opacity < 0.6);
    _ = try c.finishFrame(false);

    // 6. DPI upgrade over an already-visible texture (`async_loaded = false`) never re-fades.
    c.scheduler.reduce_motion = false;
    const hi_tex = Texture{
        .handle = 44,
        .width = 480,
        .height = 320,
        .original_width = 480,
        .original_height = 320,
        .async_loaded = false,
        .loaded_at = 8.2,
    };
    try c.beginFrame(640, 480, 2, 8.2);
    const rev_dpi = try stepImageReveal(c, key, hi_tex);
    try t.expect(!rev_dpi.animating);
    try t.expectEqual(@as(f32, 1.0), rev_dpi.opacity);
    try t.expectEqual(@as(u32, 0), c.animationRate());
    _ = try c.finishFrame(false);
}
