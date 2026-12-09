//! Renderer-owned textures for local attachments + full gallery image/Mermaid lightbox.
//! Destroy the cache before its renderer.
const std = @import("std");
const b = @import("mod.zig");
const Renderer = b.ui.scene.vk.Renderer;
const decode = b.rich.image_decode;
const rect = b.rect;

pub const ImageSize = enum { thumbnail, full };
pub const Texture = struct {
    handle: u64,
    width: u32,
    height: u32,
    original_width: u32,
    original_height: u32,
    is_svg: bool = false,
};
const Entry = struct {
    textures: [2]?Texture = .{ null, null },
    in_flight: [2]bool = .{ false, false },
    retry_after: f64 = 0,
};

const DecodeJob = struct {
    path: []u8,
    size: ImageSize,
};

const DecodedResult = struct {
    path: []u8,
    size: ImageSize,
    ok: bool = false,
    is_svg: bool = false,
    pixels: []u8 = &.{},
    width: u32 = 0,
    height: u32 = 0,
    original_width: u32 = 0,
    original_height: u32 = 0,

    fn deinit(self: *DecodedResult, a: std.mem.Allocator) void {
        a.free(self.path);
        if (self.pixels.len > 0) a.free(self.pixels);
    }
};

pub fn isSvgPath(path: []const u8) bool {
    return std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".svg");
}

fn decodeFileBytes(a: std.mem.Allocator, path: []const u8, bytes: []const u8, size: ImageSize) !struct { pixels: []u8, width: u32, height: u32, original_width: u32, original_height: u32, is_svg: bool } {
    if (isSvgPath(path)) {
        const px: u16 = if (size == .thumbnail) 256 else 1024;
        const rgba = try b.rich.svg.rasterizeRgba(a, bytes, px, px, .{ 255, 255, 255, 255 }, true);
        return .{
            .pixels = rgba,
            .width = px,
            .height = px,
            .original_width = px,
            .original_height = px,
            .is_svg = true,
        };
    }
    var img = try decode.decode(a, bytes);
    errdefer img.deinit(a);
    const ow = img.width;
    const oh = img.height;
    const limit: u32 = if (size == .thumbnail) 256 else 2048;
    try decode.downscaleToFit(a, &img, limit, limit);
    return .{
        .pixels = img.pixels,
        .width = img.width,
        .height = img.height,
        .original_width = ow,
        .original_height = oh,
        .is_svg = false,
    };
}

const AsyncDecoder = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    window: ?*b.ui.platform.Window,
    mutex: std.Io.Mutex = .init,
    cv: std.Io.Condition = .init,
    pending: std.ArrayList(DecodeJob) = .empty,
    ready: std.ArrayList(DecodedResult) = .empty,
    stopping: bool = false,
    thread: std.Thread,

    fn start(a: std.mem.Allocator, io: std.Io, window: ?*b.ui.platform.Window) !*AsyncDecoder {
        const self = try a.create(AsyncDecoder);
        errdefer a.destroy(self);
        self.* = .{ .allocator = a, .io = io, .window = window, .thread = undefined };
        self.thread = try std.Thread.spawn(.{}, workerLoop, .{self});
        return self;
    }

    fn destroy(self: *AsyncDecoder) void {
        self.mutex.lockUncancelable(self.io);
        self.stopping = true;
        self.cv.broadcast(self.io);
        self.mutex.unlock(self.io);
        self.thread.join();
        for (self.pending.items) |job| self.allocator.free(job.path);
        self.pending.deinit(self.allocator);
        for (self.ready.items) |*res| res.deinit(self.allocator);
        self.ready.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    fn enqueue(self: *AsyncDecoder, path: []const u8, size: ImageSize) !void {
        const duped = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(duped);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.stopping) return;
        try self.pending.append(self.allocator, .{ .path = duped, .size = size });
        self.cv.broadcast(self.io);
    }

    fn takeReady(self: *AsyncDecoder) std.ArrayList(DecodedResult) {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const batch = self.ready;
        self.ready = .empty;
        return batch;
    }

    fn workerLoop(self: *AsyncDecoder) void {
        const a = self.allocator;
        while (true) {
            self.mutex.lockUncancelable(self.io);
            while (self.pending.items.len == 0 and !self.stopping) self.cv.waitUncancelable(self.io, &self.mutex);
            if (self.stopping) {
                self.mutex.unlock(self.io);
                return;
            }
            const job = self.pending.orderedRemove(0);
            self.mutex.unlock(self.io);

            var res = DecodedResult{ .path = job.path, .size = job.size };
            blk: {
                const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, job.path, a, .limited(128 << 20)) catch break :blk;
                defer a.free(bytes);
                const img = decodeFileBytes(a, job.path, bytes, job.size) catch break :blk;
                res.ok = true;
                res.is_svg = img.is_svg;
                res.pixels = img.pixels;
                res.width = img.width;
                res.height = img.height;
                res.original_width = img.original_width;
                res.original_height = img.original_height;
            }

            self.mutex.lockUncancelable(self.io);
            self.ready.append(a, res) catch {
                var tmp = res;
                tmp.deinit(a);
            };
            const win = self.window;
            self.mutex.unlock(self.io);
            if (win) |w| w.postWake();
        }
    }
};

pub const ImageCache = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    entries: std.StringHashMapUnmanaged(Entry) = .empty,
    decoder: ?*AsyncDecoder = null,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) ImageCache {
        return .{ .allocator = allocator, .io = io };
    }
    pub fn deinit(self: *ImageCache, renderer: *Renderer) !void {
        if (self.decoder) |dec| {
            dec.destroy();
            self.decoder = null;
        }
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
        if (failure) |err| return err;
    }

    fn drainDecoded(self: *ImageCache, c: *b.C, r: *Renderer) !void {
        const dec = self.decoder orelse return;
        var batch = dec.takeReady();
        defer {
            for (batch.items) |*item| item.deinit(self.allocator);
            batch.deinit(self.allocator);
        }
        for (batch.items) |item| {
            const entry = self.entries.getPtr(item.path) orelse continue;
            const idx = @backingInt(item.size);
            entry.in_flight[idx] = false;
            if (!item.ok) {
                entry.retry_after = c.now + 2;
                continue;
            }
            if (r.cb == null) try r.begin();
            const handle = try r.uploadImage(0, item.width, item.height, 2, .{ .x = 0, .y = 0, .w = item.width, .h = item.height }, item.pixels, @as(usize, item.width) * 4);
            entry.textures[idx] = .{
                .handle = handle,
                .width = item.width,
                .height = item.height,
                .original_width = item.original_width,
                .original_height = item.original_height,
                .is_svg = item.is_svg,
            };
        }
    }

    pub fn get(self: *ImageCache, c: *b.C, path: []const u8, size: ImageSize) !?Texture {
        const r = c.renderer orelse return null;
        if (path.len == 0) return null;
        try self.drainDecoded(c, r);
        const entry = self.entries.getPtr(path) orelse fresh: {
            const key = try self.allocator.dupe(u8, path);
            errdefer self.allocator.free(key);
            const kv = try self.entries.getOrPut(self.allocator, key);
            kv.value_ptr.* = .{};
            break :fresh kv.value_ptr;
        };
        const idx = @backingInt(size);
        const slot = &entry.textures[idx];
        if (slot.*) |image| return image;
        if (c.now < entry.retry_after) return null;
        if (c.window) |win| {
            if (!entry.in_flight[idx]) {
                if (self.decoder == null) self.decoder = try AsyncDecoder.start(self.allocator, self.io, win);
                entry.in_flight[idx] = true;
                self.decoder.?.enqueue(path, size) catch {
                    entry.in_flight[idx] = false;
                };
            }
            return null;
        }
        const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(128 << 20)) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                entry.retry_after = c.now + 2;
                return null;
            },
        };
        defer self.allocator.free(bytes);
        const img = decodeFileBytes(self.allocator, path, bytes, size) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                entry.retry_after = c.now + 2;
                return null;
            },
        };
        defer self.allocator.free(img.pixels);
        if (r.cb == null) try r.begin();
        const handle = try r.uploadImage(0, img.width, img.height, 2, .{ .x = 0, .y = 0, .w = img.width, .h = img.height }, img.pixels, @as(usize, img.width) * 4);
        slot.* = .{
            .handle = handle,
            .width = img.width,
            .height = img.height,
            .original_width = img.original_width,
            .original_height = img.original_height,
            .is_svg = img.is_svg,
        };
        return slot.*;
    }
};

pub fn isImage(file: b.p.Attachment) bool {
    if (std.ascii.startsWithIgnoreCase(file.mimeType, "image/")) return true;
    const ext = std.fs.path.extension(b.fallback(file.path, file.name));
    for ([_][]const u8{ ".png", ".jpg", ".jpeg", ".webp", ".gif", ".bmp", ".svg" }) |s| if (std.ascii.eqlIgnoreCase(ext, s)) return true;
    return false;
}

pub const AttachmentLayout = struct {
    area: b.R,
    x: f32 = 0,
    y: f32 = 0,
    row_height: f32 = 0,

    pub fn next(self: *AttachmentLayout, image: bool) b.R {
        const width = @min(self.area.w, if (image) @as(f32, 48) else 135);
        const height: f32 = if (image) 48 else 24;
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

pub fn attachmentThumbnail(f: *b.Frame, key: u64, r: b.R, file: b.p.Attachment) !void {
    var path = file.path;
    const root = b.fallback(f.thread.Worktree, f.project.Path);
    if (path.len > 0 and !std.fs.path.isAbsolute(path) and root.len > 0)
        path = try std.fs.path.join(f.c.temp(), &.{ root, path });
    if (try paintThumbnail(f.c, &f.s.images.?, key, r, path, file.name)) {
        f.s.lightbox.openImage(path, file.name);
        f.c.requestFrame();
    }
}

pub fn paintThumbnail(c: *b.C, cache: *ImageCache, key: u64, r: b.R, path: []const u8, label: []const u8) !bool {
    if (r.intersect(c.layer.clip).isEmpty()) return false;
    const img = try cache.get(c, path, .thumbnail);
    const v = try c.control(key, r, img != null);
    try c.box(r, 8, c.palette.surface_raised);
    if (img) |i| {
        const ratio = r.w / r.h;
        const native = b.num(i.width) / b.num(i.height);
        const u = @min(1, ratio / native);
        const vv = @min(1, native / ratio);
        try c.scene.image(c.pixels(r), 8 * c.scale, i.handle, .{ (1 - u) / 2, (1 - vv) / 2, (1 + u) / 2, (1 + vv) / 2 }, i.handle);
        if (v.hovered or (v.focused and c.focus_visible)) {
            const side = @min(28, @min(r.w, r.h));
            const lens = rect(r.x + (r.w - side) / 2, r.y + (r.h - side) / 2, side, side);
            try c.box(lens, side / 2, .{ 0, 0, 0, 0.56 });
            try c.icon(.zoom_in, lens.inset(.all(side * 0.20)), .{ 1, 1, 1, 1 });
        }
    } else {
        const side = @min(24, @min(r.w, r.h));
        const caption = label.len != 0 and r.h > side + 26;
        try c.fileIcon(path, rect(r.x + (r.w - side) / 2, r.y + (r.h - side) / 2 - if (caption) @as(f32, 8) else 0, side, side));
        if (caption) try c.label(rect(r.x + 4, r.bottom() - 22, r.w - 8, 19), label, 11, c.palette.text_muted, true);
    }
    try c.border(r, 8, .{ 0, 0, 0, 0 }, if (v.hovered) c.palette.accent else c.palette.border_subtle, 1);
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
    rotation: u2 = 0,
    actual_size: bool = false,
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
        lb.clearContent();
        if (path.len == 0 or path.len > lb.path_buf.len) return;
        lb.setActivePath(path, title);
        lb.open = true;
    }

    pub fn openGallery(lb: *LightboxState, paths: []const []const u8, index: usize, title: []const u8) void {
        lb.clearContent();
        if (paths.len == 0) return;
        const idx = @min(index, paths.len - 1);
        lb.gallery = paths;
        lb.gallery_index = idx;
        lb.setActivePath(paths[idx], title);
        if (lb.path_len > 0) lb.open = true;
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
    }

    pub fn stepGallery(lb: *LightboxState, delta: i32) void {
        if (lb.gallery.len <= 1) return;
        const len: i64 = @intCast(lb.gallery.len);
        const cur: i64 = @intCast(lb.gallery_index);
        const next: usize = @intCast(@mod(cur + delta, len));
        lb.gallery_index = next;
        lb.reset();
        lb.setActivePath(lb.gallery[next], "");
    }

    pub fn rotate90(lb: *LightboxState) void {
        lb.rotation +%= 1;
        lb.pan_x = 0;
        lb.pan_y = 0;
    }

    pub fn close(lb: *LightboxState) void {
        lb.open = false;
        lb.drag_at = null;
    }

    pub fn reset(lb: *LightboxState) void {
        lb.zoom = 1;
        lb.actual_size = false;
        lb.rotation = 0;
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
    lb.close();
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

pub fn paintLightbox(c: *b.C, cache: *ImageCache, lb: *LightboxState, viewport: b.R) !void {
    const stage = viewport.inset(.{ .top = 64, .bottom = 78, .left = 24, .right = 24 });
    const cx = stage.x + stage.w / 2;
    const cy = stage.y + stage.h / 2;
    if (lb.open) {
        events: for (c.events.items) |e| switch (e.input) {
            .key => |key| {
                if (c.layout.focus_trap != modal_id) continue;
                if (e.target == close_id and (key.code == .enter or key.code == .space)) {
                    dismiss(c, lb);
                    break :events;
                }
                switch (@backingInt(key.code)) {
                    27 => {
                        dismiss(c, lb);
                        break :events;
                    },
                    37 => lb.stepGallery(-1), // Left arrow
                    39 => lb.stepGallery(1), // Right arrow
                    'R', 'r' => lb.rotate90(),
                    187, 107, 43 => lb.zoomAt(step, 0, 0),
                    189, 109, 45 => lb.zoomAt(1 / step, 0, 0),
                    48, 96 => lb.reset(),
                    else => {},
                }
            },
            .scroll => |w| if (e.target == image_id) {
                lb.zoomAt(std.math.pow(f32, step, std.math.clamp(-w.dy / 100, -4, 4)), w.at.x - cx, w.at.y - cy);
            },
            .down => |p| if (e.target == image_id) {
                lb.drag_at = p;
            },
            .move => |p| if (e.target == image_id and e.dragging) {
                if (lb.drag_at) |last| {
                    lb.pan_x += p.x - last.x;
                    lb.pan_y += p.y - last.y;
                    lb.drag_at = p;
                }
            },
            .up => {
                lb.drag_at = null;
                if (e.clicked and (e.target == modal_id or e.target == close_id)) {
                    dismiss(c, lb);
                    break :events;
                }
            },
            .blur => lb.drag_at = null,
            else => {},
        };
    }

    const anim_id = b.w.childId(modal_id, std.math.maxInt(usize) - 2);
    const mem = try c.memory(anim_id);
    if (!mem.flag and !lb.open) return;

    const rm = c.scheduler.reduce_motion;
    const instant = c.instant_transition;
    if (mem.tween == null) {
        const start_v: f64 = if (instant or c.serial <= 1) 1.0 else 0.0;
        const enter_dur: f64 = if (start_v >= 1.0) 0 else if (rm) 0.15 else 0.22;
        mem.tween = b.core.motion.Tween.init(start_v, 1.0, enter_dur, if (rm) .easeOut else .softEase);
        mem.tween2 = b.core.motion.Tween.init(start_v, 1.0, if (start_v >= 1.0) 0 else if (rm) 0.15 else 0.16, .easeOut);
        mem.flag = true;
    }
    const panel_tw = &mem.tween.?;
    const scrim_tw = &mem.tween2.?;
    const target: f64 = if (lb.open) 1.0 else 0.0;
    if (panel_tw.to != target) {
        if (instant) {
            panel_tw.* = b.core.motion.Tween.init(target, target, 0, .linear);
            scrim_tw.* = b.core.motion.Tween.init(target, target, 0, .linear);
        } else if (lb.open) {
            panel_tw.retargetProportional(1.0, if (rm) 0.15 else 0.22, 0.06, if (rm) .easeOut else .softEase);
            scrim_tw.retargetProportional(1.0, if (rm) 0.15 else 0.16, 0.05, .easeOut);
        } else {
            panel_tw.retargetProportional(0.0, if (rm) 0.15 else 0.12, 0.05, if (rm) .easeOut else .exitEase);
            scrim_tw.retargetProportional(0.0, if (rm) 0.15 else 0.12, 0.05, .easeIn);
        }
    }
    if (instant) {
        panel_tw.snap();
        scrim_tw.snap();
    } else {
        _ = panel_tw.step(c.dt);
        _ = scrim_tw.step(c.dt);
    }
    const p: f32 = @floatCast(panel_tw.value);
    const sp: f32 = @floatCast(scrim_tw.value);
    if (!lb.open and p <= 0.002 and sp <= 0.002) {
        mem.flag = false;
        mem.tween = null;
        mem.tween2 = null;
        lb.clearContent();
        return;
    }
    if (panel_tw.active or scrim_tw.active) c.active[1] = true;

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
    if (sp > 0.01) {
        try c.scene.backdropBlur(c.pixels(viewport), 0, 9 * sp * c.scale);
        try c.box(viewport, 0, .{ 0.055, 0.071, 0.11, 0.82 * sp });
    }

    const content_first_item = c.scene.items.items.len;
    const content_first_clip = c.scene.clips.items.len;
    defer if (p < 0.999) {
        const min_sc: f32 = if (lb.open) 0.97 else 0.98;
        const sc: f32 = if (rm) 1.0 else min_sc + (1.0 - min_sc) * p;
        c.scene.applyPoseAndOpacity(content_first_item, content_first_clip, 0, 0, sc, sc, cx * c.scale, cy * c.scale, p);
    };

    const is_mermaid_preview = lb.mermaid_len > 0 and lb.path_len == 0;
    const path = lb.path_buf[0..lb.path_len];
    const image = if (!is_mermaid_preview) try cache.get(c, path, .full) else null;
    const bar = rect(viewport.x + 16, viewport.y + 14, viewport.w - 32, 36);
    const close = rect(bar.right() - 70, bar.y, 70, bar.h);
    const info = rect(bar.x, bar.y, @min(580, bar.w - 82), bar.h);

    // Compute natural fit ratio before toolbar so 1:1 Actual Size toggle works identically on click
    var fit_scale: f32 = 1;
    if (image) |i| {
        const swapped = (lb.rotation % 2) == 1;
        const ow = b.num(if (swapped) i.original_height else i.original_width);
        const oh = b.num(if (swapped) i.original_width else i.original_height);
        fit_scale = @min(1, @min(stage.w / @max(1, ow), stage.h / @max(1, oh)));
    }

    // Bottom floating toolbar: zoom-, reset/fit, zoom+, 1:1, rotate, copy path, reveal, open external
    const has_file = !is_mermaid_preview and path.len > 0;
    const tools_w: f32 = if (has_file) @min(viewport.w - 32, 384) else 196;
    const controls = rect(cx - tools_w / 2, viewport.bottom() - 57, tools_w, 38);
    if (image != null or is_mermaid_preview) {
        try c.border(controls, 19, c.palette.panel_opaque, c.palette.border_subtle, 1);
        try c.region(b.id("lightbox.tools"), controls, false, .default);
        var tx = controls.x + 4;
        if ((try b.w.button(c, b.id("lightbox.minus"), rect(tx, controls.y + 3, 32, 32), .{ .leading = .zoom_out, .variant = .ghost })).clicked) lb.zoomAt(1 / step, 0, 0);
        tx += 34;
        const pct_str = try std.fmt.allocPrint(c.temp(), "{d}%", .{@as(u32, @intFromFloat(@round(lb.zoom * 100)))});
        if ((try b.w.button(c, b.id("lightbox.reset"), rect(tx, controls.y + 3, 62, 32), .{ .label = pct_str, .variant = .ghost })).clicked) lb.reset();
        tx += 64;
        if ((try b.w.button(c, b.id("lightbox.plus"), rect(tx, controls.y + 3, 32, 32), .{ .leading = .zoom_in, .variant = .ghost })).clicked) lb.zoomAt(step, 0, 0);
        tx += 36;
        if (tx + 44 <= controls.right() - 4) {
            const actual_hit = try b.w.button(c, b.id("lightbox.actual"), rect(tx, controls.y + 3, 44, 32), .{
                .label = "1:1",
                .variant = if (lb.actual_size) .accent_pill else .ghost,
            });
            if (actual_hit.clicked) {
                if (lb.actual_size) {
                    lb.zoom = 1;
                    lb.actual_size = false;
                } else {
                    lb.zoom = std.math.clamp(1.0 / @max(0.05, fit_scale), 0.25, 8);
                    lb.actual_size = true;
                }
                lb.pan_x = 0;
                lb.pan_y = 0;
            }
            tx += 46;
        }
        if (has_file and tx + 34 <= controls.right() - 4) {
            if ((try b.w.iconButton(c, b.id("lightbox.rotate"), rect(tx, controls.y + 3, 32, 32), .rotate_cw, .{ .tooltip = "Rotate 90° (R)" })).clicked) lb.rotate90();
            tx += 34;
        }
        if (has_file and tx + 34 <= controls.right() - 4) {
            if ((try b.w.iconButton(c, b.id("lightbox.copy_path"), rect(tx, controls.y + 3, 32, 32), .copy, .{ .tooltip = "Copy path" })).clicked) try copyPathToClipboard(c, path);
            tx += 34;
        }
        if (has_file and tx + 34 <= controls.right() - 4) {
            if ((try b.w.iconButton(c, b.id("lightbox.reveal"), rect(tx, controls.y + 3, 32, 32), .folder_open, .{ .tooltip = "Reveal in Finder" })).clicked) b.ui.platform.revealPath(c.temp(), path) catch {};
            tx += 34;
        }
        if (has_file and tx + 34 <= controls.right() - 4) {
            if ((try b.w.iconButton(c, b.id("lightbox.open_ext"), rect(tx, controls.y + 3, 32, 32), .external_link, .{ .tooltip = "Open externally" })).clicked) b.ui.platform.openPath(c.temp(), path) catch {};
        }
    }

    // Main stage: Mermaid vector preview OR local image (with rotation & zoom/pan)
    if (is_mermaid_preview) {
        var layout: b.mermaid_view.Layout = undefined;
        if (try layout.prepare(c, lb.mermaid_buf[0..lb.mermaid_len])) {
            const fit = @min(stage.w / @max(1, layout.extent.w), stage.h / @max(1, layout.extent.h));
            const width = layout.extent.w * fit * lb.zoom;
            const height = layout.extent.h * fit * lb.zoom;
            const mx = @max(0, (width - stage.w) / 2);
            const my = @max(0, (height - stage.h) / 2);
            lb.pan_x = std.math.clamp(lb.pan_x, -mx, mx);
            lb.pan_y = std.math.clamp(lb.pan_y, -my, my);
            const dest = rect(cx - width / 2 + lb.pan_x, cy - height / 2 + lb.pan_y, width, height);
            try c.region(image_id, dest.intersect(stage), false, if (lb.drag_at == null) .grab else .grabbing);
            try c.scene.pushClip(c.pixels(stage), 0);
            defer c.scene.popClip() catch unreachable;
            try c.border(dest.outset(.all(12)), 12, c.palette.panel_opaque, c.palette.border_subtle, 1);
            try layout.draw(c, dest);
        }
    } else if (image) |i| {
        const swapped = (lb.rotation % 2) == 1;
        const ow = b.num(i.original_width);
        const oh = b.num(i.original_height);
        const eff_w = (if (swapped) oh else ow) * fit_scale * lb.zoom;
        const eff_h = (if (swapped) ow else oh) * fit_scale * lb.zoom;
        const mx = @max(0, (eff_w - stage.w) / 2);
        const my = @max(0, (eff_h - stage.h) / 2);
        lb.pan_x = std.math.clamp(lb.pan_x, -mx, mx);
        lb.pan_y = std.math.clamp(lb.pan_y, -my, my);
        const draw_w = ow * fit_scale * lb.zoom;
        const draw_h = oh * fit_scale * lb.zoom;
        const dest = rect(cx - draw_w / 2 + lb.pan_x, cy - draw_h / 2 + lb.pan_y, draw_w, draw_h);
        const hit_r = rect(cx - eff_w / 2 + lb.pan_x, cy - eff_h / 2 + lb.pan_y, eff_w, eff_h);
        try c.region(image_id, hit_r.intersect(stage), false, if (lb.drag_at == null) .grab else .grabbing);
        try c.scene.pushClip(c.pixels(stage), 0);
        defer c.scene.popClip() catch unreachable;
        try c.scene.image(c.pixels(dest), 4 * c.scale, i.handle, .{ 0, 0, 1, 1 }, i.handle);
        if (lb.rotation != 0) {
            const angle = @as(f32, @floatFromInt(lb.rotation)) * (std.math.pi / 2.0);
            const cs = @cos(angle);
            const sn = @sin(angle);
            const px = (cx + lb.pan_x) * c.scale;
            const py = (cy + lb.pan_y) * c.scale;
            c.scene.transformLast(.{ cs, -sn, px - cs * px + sn * py }, .{ sn, cs, py - sn * px - cs * py });
        }
    } else try c.icon(.image_off, rect(cx - 18, cy - 18, 36, 36), .{ 1, 1, 1, 0.8 });

    // Gallery prev / next navigation buttons
    if (lb.gallery.len > 1) {
        const prev_r = rect(viewport.x + 18, cy - 20, 40, 40);
        const next_r = rect(viewport.right() - 58, cy - 20, 40, 40);
        try c.border(prev_r, 20, c.palette.panel_opaque, c.palette.border_subtle, 1);
        try c.border(next_r, 20, c.palette.panel_opaque, c.palette.border_subtle, 1);
        if ((try b.w.iconButton(c, b.id("lightbox.prev"), prev_r, .chevron_left, .{ .pill = true, .tooltip = "Previous (←)" })).clicked) {
            lb.stepGallery(-1);
            c.requestFrame();
        }
        if ((try b.w.iconButton(c, b.id("lightbox.next"), next_r, .chevron_right, .{ .pill = true, .tooltip = "Next (→)" })).clicked) {
            lb.stepGallery(1);
            c.requestFrame();
        }
    }

    // Top info pill + gallery counter + SVG badge + Close button
    try c.region(b.id("lightbox.info"), info, false, .default);
    try c.border(info, 18, c.palette.panel_opaque, c.palette.border_subtle, 1);
    if (is_mermaid_preview) try c.icon(.workflow_dag, rect(info.x + 12, info.y + 10, 16, 16), c.palette.accent) else try c.fileIcon(path, rect(info.x + 12, info.y + 10, 16, 16));
    const gallery_part = if (lb.gallery.len > 1) try std.fmt.allocPrint(c.temp(), "{d}/{d}   ", .{ lb.gallery_index + 1, lb.gallery.len }) else "";
    const svg_part = if (image != null and image.?.is_svg) "SVG   " else "";
    const rot_part = if (lb.rotation != 0) try std.fmt.allocPrint(c.temp(), "{d}°   ", .{@as(u32, lb.rotation) * 90}) else "";
    const metadata = if (image) |i|
        try std.fmt.allocPrint(c.temp(), "{s}{s}{s}{d} × {d}   {d}%", .{ gallery_part, svg_part, rot_part, i.original_width, i.original_height, @as(u32, @intFromFloat(@round(lb.zoom * 100))) })
    else if (is_mermaid_preview)
        try std.fmt.allocPrint(c.temp(), "Vector   {d}%", .{@as(u32, @intFromFloat(@round(lb.zoom * 100)))})
    else
        gallery_part;
    const meta_w = @min(info.w * 0.62, (try b.textWidth(c, metadata, 12, .regular)) + 14);
    try c.labelStyled(rect(info.x + 36, info.y, @max(0, info.w - meta_w - 44), info.h), lb.title_buf[0..lb.title_len], .{ .px = 13, .weight = .semibold });
    try c.labelStyled(rect(info.right() - meta_w - 10, info.y, meta_w, info.h), metadata, .{ .px = 12, .align_x = .right, .color = c.palette.text_muted });
    _ = try b.w.button(c, close_id, close, .{ .label = "Esc", .trailing = .x, .variant = .secondary });
}
