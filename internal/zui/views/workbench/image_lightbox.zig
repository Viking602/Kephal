//! Renderer-owned textures for local attachments. Destroy the cache before its renderer.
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
};
const Entry = struct {
    textures: [2]?Texture = .{ null, null },
    retry_after: f64 = 0,
};
pub const ImageCache = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    entries: std.StringHashMapUnmanaged(Entry) = .empty,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) ImageCache {
        return .{ .allocator = allocator, .io = io };
    }
    pub fn deinit(self: *ImageCache, renderer: *Renderer) !void {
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
    /// Returns original dimensions as well as the dimensions of the sampled Vulkan image.
    pub fn get(self: *ImageCache, c: *b.C, path: []const u8, size: ImageSize) !?Texture {
        const r = c.renderer orelse return null;
        if (path.len == 0) return null;
        const entry = self.entries.getPtr(path) orelse fresh: {
            const key = try self.allocator.dupe(u8, path);
            errdefer self.allocator.free(key);
            const kv = try self.entries.getOrPut(self.allocator, key);
            kv.value_ptr.* = .{};
            break :fresh kv.value_ptr;
        };
        const slot = &entry.textures[@backingInt(size)];
        if (slot.*) |image| return image;
        if (c.now < entry.retry_after) return null;
        const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(128 << 20)) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                entry.retry_after = c.now + 2;
                return null;
            },
        };
        defer self.allocator.free(bytes);
        var img = decode.decode(self.allocator, bytes) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                entry.retry_after = c.now + 2;
                return null;
            },
        };
        defer img.deinit(self.allocator);
        const ow = img.width;
        const oh = img.height;
        const limit: u32 = if (size == .thumbnail) 256 else 2048;
        try decode.downscaleToFit(self.allocator, &img, limit, limit);
        if (r.cb == null) try r.begin();
        const handle = try r.uploadImage(0, img.width, img.height, 2, .{ .x = 0, .y = 0, .w = img.width, .h = img.height }, img.pixels, @as(usize, img.width) * 4);
        slot.* = .{ .handle = handle, .width = img.width, .height = img.height, .original_width = ow, .original_height = oh };
        return slot.*;
    }
};
pub fn isImage(file: b.p.Attachment) bool {
    if (std.ascii.startsWithIgnoreCase(file.mimeType, "image/")) return true;
    const ext = std.fs.path.extension(b.fallback(file.path, file.name));
    for ([_][]const u8{ ".png", ".jpg", ".jpeg", ".webp", ".gif", ".bmp" }) |s| if (std.ascii.eqlIgnoreCase(ext, s)) return true;
    return false;
}
/// Measure and place attachments with the same wrapping rules in drafts and messages.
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
    zoom: f32 = 1,
    pan_x: f32 = 0,
    pan_y: f32 = 0,
    drag_at: ?b.Point = null,

    pub fn openImage(lb: *LightboxState, path: []const u8, title: []const u8) void {
        lb.close();
        if (path.len == 0 or path.len > lb.path_buf.len) return;
        @memcpy(lb.path_buf[0..path.len], path);
        lb.path_len = path.len;
        const name = b.fallback(title, std.fs.path.basename(path));
        var n = @min(name.len, lb.title_buf.len);
        while (n < name.len and n > 0 and name[n] & 0xc0 == 0x80) n -= 1;
        @memcpy(lb.title_buf[0..n], name[0..n]);
        lb.title_len = n;
        lb.open = true;
    }
    pub fn close(lb: *LightboxState) void {
        lb.* = .{};
    }
    fn reset(lb: *LightboxState) void {
        lb.zoom = 1;
        lb.pan_x = 0;
        lb.pan_y = 0;
    }
    fn zoomAt(lb: *LightboxState, factor: f32, x: f32, y: f32) void {
        const zoom = std.math.clamp(lb.zoom * factor, 0.25, 8);
        const ratio = zoom / lb.zoom;
        lb.pan_x = x - ratio * (x - lb.pan_x);
        lb.pan_y = y - ratio * (y - lb.pan_y);
        lb.zoom = zoom;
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

pub fn paintLightbox(c: *b.C, cache: *ImageCache, lb: *LightboxState, viewport: b.R) !void {
    if (!lb.open) return;
    const stage = viewport.inset(.{ .top = 64, .bottom = 78, .left = 24, .right = 24 });
    const cx = stage.x + stage.w / 2;
    const cy = stage.y + stage.h / 2;
    for (c.events.items) |e| switch (e.input) {
        .key => |key| {
            if (c.layout.focus_trap != modal_id) continue;
            if (e.target == close_id and (key.code == .enter or key.code == .space)) {
                dismiss(c, lb);
                return;
            }
            switch (@backingInt(key.code)) {
                27 => {
                    dismiss(c, lb);
                    return;
                },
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
                return;
            }
        },
        .blur => lb.drag_at = null,
        else => {},
    };
    try c.pushOverlay(modal_id, true);
    defer c.popOverlay();
    c.layer.topmost = true;
    c.layer.wheel = image_id;
    try c.region(modal_id, viewport, false, .default);
    if (c.layout.focus_trap != modal_id) c.layer.initial_focus = close_id;
    try c.scene.backdropBlur(c.pixels(viewport), 0, 9 * c.scale);
    try c.box(viewport, 0, .{ 0.055, 0.071, 0.11, 0.82 });

    const path = lb.path_buf[0..lb.path_len];
    const image = try cache.get(c, path, .full);
    const bar = rect(viewport.x + 16, viewport.y + 14, viewport.w - 32, 36);
    const close = rect(bar.right() - 70, bar.y, 70, bar.h);
    const info = rect(bar.x, bar.y, @min(550, bar.w - 82), bar.h);
    const controls = rect(cx - 75, viewport.bottom() - 57, 150, 38);
    // Resolve the toolbar before placing the image so zoom and reset paint in this frame.
    if (image != null) {
        try c.border(controls, 19, c.palette.panel_opaque, c.palette.border_subtle, 1);
        try c.region(b.id("lightbox.tools"), controls, false, .default);
        if ((try b.w.button(c, b.id("lightbox.minus"), rect(controls.x + 4, controls.y + 3, 32, 32), .{ .leading = .zoom_out, .variant = .ghost })).clicked) lb.zoomAt(1 / step, 0, 0);
        if ((try b.w.button(c, b.id("lightbox.reset"), rect(controls.x + 38, controls.y + 3, 74, 32), .{ .label = "100%", .variant = .ghost })).clicked) lb.reset();
        if ((try b.w.button(c, b.id("lightbox.plus"), rect(controls.right() - 36, controls.y + 3, 32, 32), .{ .leading = .zoom_in, .variant = .ghost })).clicked) lb.zoomAt(step, 0, 0);
    }
    if (image) |i| {
        const ow = b.num(i.original_width);
        const oh = b.num(i.original_height);
        const fit = @min(1, @min(stage.w / ow, stage.h / oh));
        const width = ow * fit * lb.zoom;
        const height = oh * fit * lb.zoom;
        const mx = @max(0, (width - stage.w) / 2);
        const my = @max(0, (height - stage.h) / 2);
        lb.pan_x = std.math.clamp(lb.pan_x, -mx, mx);
        lb.pan_y = std.math.clamp(lb.pan_y, -my, my);
        const dest = rect(cx - width / 2 + lb.pan_x, cy - height / 2 + lb.pan_y, width, height);
        try c.region(image_id, dest.intersect(stage), false, if (lb.drag_at == null) .grab else .grabbing);
        try c.scene.pushClip(c.pixels(stage), 0);
        defer c.scene.popClip() catch unreachable;
        try c.scene.image(c.pixels(dest), 4 * c.scale, i.handle, .{ 0, 0, 1, 1 }, i.handle);
    } else try c.icon(.image_off, rect(cx - 18, cy - 18, 36, 36), .{ 1, 1, 1, 0.8 });
    try c.region(b.id("lightbox.info"), info, false, .default);
    try c.border(info, 18, c.palette.panel_opaque, c.palette.border_subtle, 1);
    try c.fileIcon(path, rect(info.x + 12, info.y + 10, 16, 16));
    const metadata = if (image) |i| try std.fmt.allocPrint(c.temp(), "{d} × {d}   {d}%", .{ i.original_width, i.original_height, @as(u32, @intFromFloat(@round(lb.zoom * 100))) }) else "";
    const meta_w = @min(info.w * 0.57, (try b.textWidth(c, metadata, 12, .regular)) + 12);
    try c.labelStyled(rect(info.x + 36, info.y, info.w - meta_w - 44, info.h), lb.title_buf[0..lb.title_len], .{ .px = 13, .weight = .semibold });
    try c.labelStyled(rect(info.right() - meta_w - 10, info.y, meta_w, info.h), metadata, .{ .px = 12, .align_x = .right, .color = c.palette.text_muted });
    _ = try b.w.button(c, close_id, close, .{ .label = "Esc", .trailing = .x, .variant = .secondary });
}
