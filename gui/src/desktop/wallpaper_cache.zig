//! Bounded wallpaper pipeline. Only the UI thread owns texture handles.
//! One worker owns the decoded source during a rebuild, so further changes
//! replace the desired key without queueing more decodes.
const std = @import("std");
const ui = @import("ui");
const decoder = @import("rich").image_decode;
const art = @import("wallpapers.zig");
const Image = decoder.DecodedImage;
const Renderer = ui.gpu.Renderer;
const wp = ui.wallpaper;
const alloc = std.heap.page_allocator;
const Rect = ui.widgets.Rect;
const Vec = @Vector(4, u32);
const Pixel = @Vector(4, u8);

fn number(v: anytype) f32 {
    return @floatFromInt(v);
}

fn create(w: u32, h: u32) !Image {
    return .{ .width = w, .height = h, .pixels = try alloc.alloc(u8, @as(usize, w) * h * 4) };
}

fn read(bytes: []const u8, index: usize) Vec {
    const rgba: Pixel = bytes[index * 4 ..][0..4].*;
    return @intCast(rgba);
}
fn write(bytes: []u8, index: usize, sum: Vec, count: u32) void {
    const px: Pixel = @intCast((sum + @as(Vec, @splat(count / 2))) / @as(Vec, @splat(count)));
    bytes[index * 4 ..][0..4].* = px;
}

fn downsample(src: Image, factor: u32) !Image {
    const w = (src.width + factor - 1) / factor;
    const h = (src.height + factor - 1) / factor;
    const out = try create(w, h);
    if (factor == 1) {
        @memcpy(out.pixels, src.pixels);
        return out;
    }
    for (0..h) |y| {
        const y0 = y * factor;
        const y1 = @min(y0 + factor, src.height);
        for (0..w) |x| {
            const x0 = x * factor;
            const x1 = @min(x0 + factor, src.width);
            var sum: Vec = @splat(0);
            for (y0..y1) |j| {
                for (x0..x1) |i| sum += read(src.pixels, j * src.width + i);
            }
            write(out.pixels, y * w + x, sum, @intCast((x1 - x0) * (y1 - y0)));
        }
    }
    return out;
}

// Sliding box with clamped edges. Transpose on output so the second pass
// also reads contiguous rows. RGB stays premultiplied throughout.
fn pass(src: []const u8, dst: []u8, w: usize, h: usize, radius: usize) void {
    const count: u32 = @intCast(radius * 2 + 1);
    for (0..h) |y| {
        const row = y * w;
        var sum = read(src, row) * @as(Vec, @splat(@intCast(radius + 1)));
        for (1..radius + 1) |x| sum += read(src, row + @min(x, w - 1));
        for (0..w) |x| {
            write(dst, x * h + y, sum, count);
            sum -= read(src, row + (x -| radius));
            sum += read(src, row + @min(x + radius + 1, w - 1));
        }
    }
}

fn frost(src: Image, sigma: f32) !Image {
    var factor: u32 = 1;
    while (factor < 16 and sigma >= 3.5 * number(factor)) factor *= 2;
    var out = try downsample(src, factor);
    errdefer out.deinit(alloc);
    const work = try alloc.alloc(u8, out.pixels.len);
    defer alloc.free(work);
    // Three boxes approximate a Gaussian. Account for the area filter above.
    const variance = @max(0, sigma * sigma - (number(factor * factor) - 1) / 12) / number(factor * factor);
    const small: usize = @intFromFloat(@min(64, (@sqrt(4 * variance + 1) - 1) / 2));
    const extra = std.math.clamp((variance - number(small * (small + 1))) * 1.5 / number(small + 1), 0, 3);
    for (0..3) |i| {
        const r = small + @as(usize, @intFromBool(number(i) < @round(extra)));
        if (r == 0) break;
        pass(out.pixels, work, out.width, out.height, r);
        pass(work, out.pixels, out.height, out.width, r);
    }
    return out;
}

const Key = struct {
    source: u64,
    blur: f32,
    extent: [2]f32,
    contain: bool,
    dark: bool,
    fn equal(a: Key, b: ?Key) bool {
        return b != null and std.meta.eql(a, b.?);
    }
};

const Job = struct {
    io: std.Io,
    window: ?*ui.platform.Window,
    path: []u8,
    key: Key,
    viewport: Rect,
    source: ?Image,
    base: ?Image = null,
    panel: ?Image = null,
    grid: wp.Grid = .{},
    failure: ?anyerror = null,
    ready: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    fn run(self: *Job) void {
        self.prepare() catch |err| {
            self.failure = err;
        };
        self.ready.store(true, .release);
        if (self.window) |wnd| wnd.postWake();
    }
    fn prepare(self: *Job) !void {
        if (self.source == null) {
            if (art.matchPreset(self.path)) |id| {
                const img = try art.generatePreset(alloc, id, self.key.dark, 1280, 800);
                self.source = .{ .pixels = img.rgba, .width = img.width, .height = img.height };
            } else {
                const bytes = try std.Io.Dir.cwd().readFileAlloc(self.io, self.path, alloc, .limited(256 << 20));
                defer alloc.free(bytes);
                self.source = try decoder.decodeToFit(alloc, bytes, 2560, 2560, null);
            }
        }
        const src = self.source.?;
        const area = wp.fit(self.viewport, number(src.width), number(src.height), self.key.contain);
        const scale = number(src.width) / @max(1, area.w);
        const b = self.key.blur;
        const base = 26 * std.math.pow(f32, b, 1.15);
        const panel = @sqrt(base * base + 100 * b * b);
        if (base * scale >= 0.5) self.base = try frost(src, base * scale);
        if (panel * scale >= 0.5 and (self.base == null or (panel - base) * scale > 0.15))
            self.panel = try frost(src, panel * scale);
        const visible = self.panel orelse self.base orelse src;
        self.grid.scan(visible.pixels, visible.width, visible.height);
    }
    fn destroy(self: *Job) void {
        if (self.thread) |thread| thread.join();
        if (self.source) |*im| im.deinit(alloc);
        if (self.base) |*im| im.deinit(alloc);
        if (self.panel) |*im| im.deinit(alloc);
        alloc.free(self.path);
        alloc.destroy(self);
    }
};

fn upload(r: *Renderer, im: Image) !u64 {
    if (r.cb == null) try r.begin();
    return r.uploadImage(0, im.width, im.height, 2, .{ .x = 0, .y = 0, .w = im.width, .h = im.height }, im.pixels, @as(usize, im.width) * 4);
}

pub const Cache = struct {
    job: ?*Job = null,
    source: ?Image = null,
    source_key: ?u64 = null,
    published: ?Key = null,
    failed: ?Key = null,
    file_key: ?u64 = null,
    version: u64 = 0,
    generation: u64 = 0,
    check_file: bool = true,
    grid: wp.Grid = .{},
    frame: wp.Frame = .{},
    aspect: f32 = 1,

    pub fn ready(self: *const Cache) bool {
        return if (self.job) |job| job.ready.load(.acquire) else false;
    }
    fn drop(self: *Cache, r: *Renderer) void {
        if (self.frame.base != 0) r.resources.drop(self.frame.base) catch {};
        if (self.frame.panel != 0 and self.frame.panel != self.frame.base) r.resources.drop(self.frame.panel) catch {};
        self.frame = .{};
        self.published = null;
    }
    pub fn deinit(self: *Cache, r: ?*Renderer) void {
        if (self.job) |job| job.destroy();
        if (self.source) |*src| src.deinit(alloc);
        if (r) |renderer| self.drop(renderer);
        self.* = .{};
    }
    pub fn invalidate(self: *Cache) void {
        self.check_file = true;
        self.failed = null;
    }
    fn fileVersion(self: *Cache, io: std.Io, path: []const u8, dark: bool) u64 {
        const key = std.hash.Wyhash.hash(@intFromBool(dark), path);
        if (self.check_file or self.file_key != key) {
            self.check_file = false;
            self.file_key = key;
            self.version = key;
            if (art.matchPreset(path) == null) {
                if (std.Io.Dir.cwd().statFile(io, path, .{})) |stat| {
                    var hash = std.hash.Wyhash.init(key);
                    hash.update(std.mem.asBytes(&stat.size));
                    hash.update(std.mem.asBytes(&stat.mtime.nanoseconds));
                    self.version = hash.final();
                } else |_| {}
            }
        }
        return self.version;
    }
    fn publish(self: *Cache, r: *Renderer, job: *Job) !void {
        if (job.failure) |err| return err;
        const src = self.source.?;
        const base = try upload(r, job.base orelse src);
        errdefer r.resources.drop(base) catch {};
        const panel = if (job.panel) |im| try upload(r, im) else base;
        self.drop(r);
        self.grid = job.grid;
        self.aspect = number(src.width) / number(src.height);
        self.generation +%= 1;
        self.frame = .{ .base = base, .panel = panel, .revision = self.generation, .grid = &self.grid };
        self.published = job.key;
        self.failed = null;
    }

    pub fn update(self: *Cache, io: std.Io, c: *ui.widgets.UiContext, path: []const u8, contain: bool) !wp.Frame {
        const r = c.renderer orelse return .{};
        const p = c.palette;
        const visible = path.len > 0 and p.glass_level > 0.005 and !ui.theme.system_high_contrast;
        const viewport = c.viewport;
        const want: Key = .{ .source = if (visible) self.fileVersion(io, path, p.dark) else 0, .blur = p.wallpaper_blur, .extent = if (p.wallpaper_blur == 0) .{ 0, 0 } else .{ viewport.w, viewport.h }, .contain = contain, .dark = p.dark };
        if (self.published) |k| {
            if (!visible or k.source != want.source) self.drop(r);
        }
        if (!visible and self.source != null) {
            self.source.?.deinit(alloc);
            self.source = null;
        }
        while (true) {
            if (self.job) |job| {
                if (!self.ready()) break;
                if (job.thread) |thread| thread.join();
                job.thread = null;
                self.job = null;
                defer job.destroy();
                if (visible and want.source == job.key.source) {
                    self.source = job.source;
                    job.source = null;
                    self.source_key = want.source;
                    if (want.equal(job.key)) {
                        self.publish(r, job) catch |err| {
                            self.drop(r);
                            self.failed = want;
                            return err;
                        };
                    }
                }
            }
            if (!visible or want.equal(self.published) or want.equal(self.failed)) break;
            if (self.source_key != want.source) {
                if (self.source) |*old| old.deinit(alloc);
                self.source = null;
            }
            const job = try alloc.create(Job);
            errdefer alloc.destroy(job);
            const name = try alloc.dupe(u8, path);
            errdefer alloc.free(name);
            job.* = .{ .io = io, .window = c.window, .path = name, .key = want, .viewport = viewport, .source = self.source };
            if (c.window != null) {
                job.thread = try std.Thread.spawn(.{}, Job.run, .{job});
            } else job.run();
            self.source = null;
            self.job = job;
            if (job.thread != null) break;
        }
        if (!visible or self.frame.base == 0) return .{};
        self.frame.bounds = wp.fit(viewport, self.aspect, 1, contain);
        self.frame.reference_ink = p.text_subtle;
        return self.frame;
    }
};

test "preprocessed wallpaper keeps a constant premultiplied colour and handles narrow edges" {
    for ([_]u32{ 1, 17, 64 }) |width| {
        var src = try create(width, 33);
        defer src.deinit(alloc);
        @memset(src.pixels, 111);
        for ([_]f32{ 0.6, 2.5, 13, 52 }) |sigma| {
            var filtered = try frost(src, sigma);
            defer filtered.deinit(alloc);
            for (filtered.pixels) |v| try std.testing.expectEqual(@as(u8, 111), v);
        }
    }
}

test "prefixes, dark mode and gallery choices resolve to the same artwork" {
    try std.testing.expectEqual(art.PresetId.silk_dusk, art.matchPreset("preset:alpine-dusk").?);
    try std.testing.expectEqual(art.PresetId.graphite_wave, art.matchPreset("preset:prism-waves").?);
    try std.testing.expectEqual(art.PresetId.solar_sand, art.matchPreset("preset:celestial-bloom").?);
    for (art.presets) |spec| try std.testing.expectEqual(spec.preset, art.matchPreset(spec.id).?);
}
