const builtin = @import("builtin");
const vk = @import("vulkan");
const std = @import("std");
const zui = @import("zui");

export fn kephal_canvas_open(display: *anyopaque, window: *anyopaque, width: u32, height: u32, scale: f32) ?*zui.Canvas {
    const canvas = zui.Canvas.open(std.heap.c_allocator, .{ .display = display, .window = window }, .{ .width = width, .height = height, .scale = scale }) catch return null;
    // Keep a drawable available while the compositor scans out the previous
    // one. The target still limits GPU submissions to two command slots.
    canvas.target.images = 3;
    if (builtin.os.tag == .windows) {
        // On Windows the host paces frames off the main thread to DWM
        // composition; MAILBOX avoids FIFO queue backpressure stalls while
        // staying tear-free (zui falls back to FIFO when unavailable).
        canvas.target.mailbox = true;
    }
    return canvas;
}

export fn kephal_canvas_slot_ready(canvas: *zui.Canvas) bool {
    const target = canvas.target;
    if (target.recording) return true;
    const next = (target.slot + 1) % target.slots.len;
    const slot = &target.slots[next];
    if (!slot.pending) return true;
    return target.device.d.vkWaitForFences(target.device.handle, 1, &slot.fence, 1, 0) == vk.VK_SUCCESS;
}

export fn kephal_canvas_resize(canvas: *zui.Canvas, width: u32, height: u32, scale: f32) void {
    canvas.resize(.{ .width = width, .height = height, .scale = scale });
}

export fn kephal_canvas_begin(canvas: *zui.Canvas) void {
    canvas.scene(0).begin();
}

export fn kephal_canvas_box(canvas: *zui.Canvas, tag: u32, x: f32, y: f32, w: f32, h: f32, radius: f32, color: *const [4]f32) void {
    canvas.scene(0).item(tag, .{ .box = .{
        .rect = .{ .x = x, .y = y, .w = w, .h = h },
        .radii = @splat(radius),
        .fill = .{ .color = color.* },
    } });
}

export fn kephal_canvas_present(canvas: *zui.Canvas, now_ns: u64, background: *const [4]f32) bool {
    canvas.scene(0).end();
    return canvas.frame(now_ns, background.*).more;
}

export fn kephal_canvas_close(canvas: *zui.Canvas) void {
    canvas.close();
}

export fn kephal_page_new(canvas: *zui.Canvas, page: *u32) bool {
    page.* = canvas.atlas.glyphPage(true) orelse return false;
    return true;
}

export fn kephal_page_drop(canvas: *zui.Canvas, page: u32) void {
    canvas.atlas.glyphDrop(page);
}

const PixelRegion = extern struct {
    x: u32,
    y: u32,
    w: u32,
    h: u32,
    dest_x: u32,
    dest_y: u32,
    stride: u32,
};

// Write straight into the current fenced transfer buffer on established pages.
// First-use clears and busy slots keep the atlas's normal queued upload order.
fn stageTile(canvas: *zui.Canvas, page: u32, region: *const PixelRegion) !?[*]u8 {
    const atlas = canvas.atlas;
    const place = atlas.textures.glyph(page) orelse return null;
    if (atlas.held[place.texture] != atlas.textures.slots[place.texture].class) return null;
    for (atlas.textures.uploads.items) |pending| {
        if (pending.texture == place.texture and pending.layer == place.layer) return null;
    }
    const target = canvas.target;
    const img = &atlas.arrays[place.texture];
    const layout = vk.VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
    const span = try target.reserve(@as(usize, region.w) * region.h * 4, 16);
    try target.move(img, layout);
    const copy = vk.VkBufferImageCopy{
        .bufferOffset = span.offset,
        .imageSubresource = .{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .baseArrayLayer = place.layer, .layerCount = 1 },
        .imageOffset = .{ .x = @intCast(region.x), .y = @intCast(region.y) },
        .imageExtent = .{ .width = region.w, .height = region.h, .depth = 1 },
    };
    target.device.d.vkCmdCopyBufferToImage(try target.commands(), span.buffer, img.handle, layout, 1, &copy);
    return span.bytes;
}

export fn kephal_page_update_bgra(canvas: *zui.Canvas, page: u32, region: *const PixelRegion, source: [*]const u8, scratch: [*]u8) void {
    const row: usize = @as(usize, region.w) * 4;
    const staging = stageTile(canvas, page, region) catch null;
    const pixels = staging orelse scratch;
    for (0..region.h) |y| {
        const src = source + y * region.stride;
        const dst = pixels + y * row;
        var i: usize = 0;
        while (i + 16 <= row) : (i += 16) {
            const v: @Vector(16, u8) = src[i..][0..16].*;
            dst[i..][0..16].* = @shuffle(u8, v, undefined, [16]i32{ 2, 1, 0, 3, 6, 5, 4, 7, 10, 9, 8, 11, 14, 13, 12, 15 });
        }
        while (i < row) : (i += 4) dst[i..][0..4].* = .{ src[i + 2], src[i + 1], src[i], src[i + 3] };
    }
    if (staging == null) canvas.atlas.glyphUpdate(page, region.x, region.y, region.w, region.h, scratch[0 .. row * region.h], @intCast(row));
    canvas.damage(.{ .x = @floatFromInt(region.dest_x), .y = @floatFromInt(region.dest_y), .w = @floatFromInt(region.w), .h = @floatFromInt(region.h) });
}

export fn kephal_page_draw(canvas: *zui.Canvas, page: u32, tag: u32, x: f32, y: f32, w: f32, h: f32) void {
    const bounds: zui.Rect = .{ .x = x, .y = y, .w = w, .h = h };
    const q = zui.Quad{ .dest = bounds, .source = .{ .x = 0, .y = 0, .w = w, .h = h } };
    canvas.scene(0).item(tag, .{ .glyphs = .{ .page = page, .quads = &.{q}, .color = @splat(1) } });
}

const DrawCommand = extern struct {
    kind: u32,
    tag: u32,
    page: u32,
    dirty: u32,
    bounds: [4]f32,
    source: [4]f32,
    radii: [4]f32,
    fill: [4]f32,
    edge: [4]f32,
    border: f32,
};

fn commandRect(v: [4]f32) zui.Rect {
    return .{ .x = v[0], .y = v[1], .w = v[2], .h = v[3] };
}

export fn kephal_commands(canvas: *zui.Canvas, commands: [*]const DrawCommand, count: usize) void {
    const scene = canvas.scene(0);
    for (commands[0..count]) |cmd| {
        const bounds = commandRect(cmd.bounds);
        switch (cmd.kind) {
            0 => scene.item(cmd.tag, .{ .box = .{
                .rect = bounds,
                .radii = cmd.radii,
                .fill = .{ .color = cmd.fill },
                .edge = if (cmd.border > 0) .{ .width = cmd.border, .color = cmd.edge } else null,
            } }),
            1 => scene.push(cmd.tag, .{ .clip = .{ .rect = bounds, .radius = cmd.radii[0] } }),
            2 => scene.pop(),
            3 => {
                if (cmd.dirty != 0) canvas.damage(bounds);
                scene.item(cmd.tag, .{ .glyphs = .{
                    .page = cmd.page,
                    .quads = &.{.{ .dest = bounds, .source = commandRect(cmd.source) }},
                    .color = cmd.fill,
                } });
            },
            4 => scene.item(cmd.tag, .{ .box = .{
                .rect = bounds,
                .radii = cmd.radii,
                .fill = .{ .gradient = .{ .linear = .{
                    .angle_degrees = cmd.source[0],
                    .stops = &.{ .{ .position = cmd.source[1], .color = cmd.fill }, .{ .position = cmd.source[2], .color = cmd.edge } },
                } } },
            } }),
            else => unreachable,
        }
    }
}

export fn kephal_glyph_page(canvas: *zui.Canvas, colored: bool, page: *u32) bool {
    page.* = canvas.atlas.glyphPage(colored) orelse return false;
    return true;
}

export fn kephal_glyph_upload(canvas: *zui.Canvas, page: u32, width: u32, height: u32, row: u32, bytes: [*]const u8, length: usize) void {
    canvas.atlas.glyphUpdate(page, 0, 0, width, height, bytes[0..length], row);
}

export fn kephal_canvas_continue(canvas: *zui.Canvas, now_ns: u64, background: *const [4]f32) bool {
    return canvas.frame(now_ns, background.*).more;
}

const FrameTransfer = extern struct { buffer: usize, offset: usize, queue: usize };

// The buffer belongs to the current command slot until its fence signals.
// The producer orders its Metal writes before the Vulkan copies on the shared queue.
export fn kephal_frame_reserve(c: *zui.Canvas, bytes: usize, pages: [*]const u32, count: usize, out: *FrameTransfer) bool {
    for (pages[0..count]) |page| {
        const place = c.atlas.textures.glyph(page) orelse return false;
        if (c.atlas.held[place.texture] != c.atlas.textures.slots[place.texture].class) return false;
        for (c.atlas.textures.uploads.items) |u| {
            if (u.texture == place.texture and u.layer == place.layer) return false;
        }
    }
    const span = c.target.reserve(bytes, 256) catch return false;
    out.* = .{ .buffer = @intFromPtr(span.buffer), .offset = span.offset, .queue = @intFromPtr(c.atlas.device.queue) };
    return true;
}

export fn kephal_frame_copy(c: *zui.Canvas, transfer: *const FrameTransfer, page: u32, region: *const PixelRegion) bool {
    const place = c.atlas.textures.glyph(page) orelse return false;
    const img = &c.atlas.arrays[place.texture];
    const layout = vk.VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
    c.target.move(img, layout) catch return false;
    const copy = vk.VkBufferImageCopy{
        .bufferOffset = transfer.offset + @as(usize, region.dest_y) * region.stride + @as(usize, region.dest_x) * 4,
        .bufferRowLength = region.stride / 4,
        .imageSubresource = .{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .baseArrayLayer = place.layer, .layerCount = 1 },
        .imageOffset = .{ .x = @intCast(region.x), .y = @intCast(region.y) },
        .imageExtent = .{ .width = region.w, .height = region.h, .depth = 1 },
    };
    const buffer = c.target.commands() catch return false;
    c.target.device.d.vkCmdCopyBufferToImage(buffer, @ptrFromInt(transfer.buffer), img.handle, layout, 1, &copy);
    c.damage(.{ .x = @floatFromInt(region.dest_x), .y = @floatFromInt(region.dest_y), .w = @floatFromInt(region.w), .h = @floatFromInt(region.h) });
    return true;
}

const native = @import("vk_renderer.zig");
const Renderer = native.Renderer;

export fn kephal_vk_open(display: *anyopaque, window: *anyopaque, width: u32, height: u32, scale: f32) ?*Renderer {
    return Renderer.open(.{ .display = display, .window = window }, width, height, scale) catch null;
}
export fn kephal_vk_open_headless(width: u32, height: u32) ?*Renderer {
    return Renderer.open(null, width, height, 1) catch null;
}
export fn kephal_vk_close(r: *Renderer) void {
    r.close();
}
export fn kephal_vk_resize(r: *Renderer, width: u32, height: u32, scale: f32) bool {
    r.resize(width, height, scale) catch return false;
    return true;
}
export fn kephal_vk_slot_ready(r: *Renderer) bool {
    return r.backend.ready();
}
export fn kephal_vk_gpu_time_ns(r: *Renderer) u64 {
    return r.gpuTime(false);
}
export fn kephal_vk_wait_gpu_time_ns(r: *Renderer) u64 {
    return r.gpuTime(true);
}
export fn kephal_vk_is_software(r: *Renderer) bool {
    return r.backend.props.deviceType == vk.VK_PHYSICAL_DEVICE_TYPE_CPU;
}
export fn kephal_vk_stats(r: *Renderer, out: *native.FrameStats) void {
    _ = r.gpuTime(false);
    out.* = r.stats;
}
export fn kephal_vk_begin_frame(r: *Renderer) bool {
    r.begin() catch return false;
    return true;
}
export fn kephal_vk_abandon_frame(r: *Renderer) void {
    if (r.cb != null) r.abandon();
}
export fn kephal_vk_upload_image(r: *Renderer, handle: u64, width: u32, height: u32, format: u32, rect: *const native.UploadRect, pixels: ?[*]const u8, length: usize, stride: usize) u64 {
    if (r.cb == null or width > r.backend.props.limits.maxImageDimension2D or height > r.backend.props.limits.maxImageDimension2D) return 0;
    return r.resources.uploadImage(handle, width, height, format, rect.*, native.slice(u8, pixels, length) catch return 0, stride) catch 0;
}
export fn kephal_vk_destroy_image(r: *Renderer, handle: u64) bool {
    // Retirement belongs to the current (or last submitted) fenced slot.
    r.resources.drop(handle) catch return false;
    return true;
}
export fn kephal_vk_has_image(r: *Renderer, handle: u64) bool {
    return r.resources.textures.contains(handle);
}
export fn kephal_vk_blur_image(r: *Renderer, image: u64, backdrop: *const native.VkBackdrop) u64 {
    return r.blurImage(image, backdrop) catch 0;
}
export fn kephal_vk_register_effect(r: *Renderer, id: u64, builtin_kind: u32, spirv: ?[*]const u8, length: usize) bool {
    r.shaders.register(id, builtin_kind, native.slice(u8, spirv, length) catch return false) catch return false;
    return true;
}
export fn kephal_vk_draw_canvas(r: *Renderer, id: u64, list: *const native.VkDrawList) u64 {
    return r.drawCanvas(id, list) catch 0;
}
export fn kephal_vk_submit_frame(r: *Renderer, mode: u32, prefix: ?*const native.VkDrawList, suffix: ?*const native.VkDrawList, dirty_rects: ?[*]const native.VkScissor, count: u32, present: u32) bool {
    const areas = native.slice(native.VkScissor, dirty_rects, count) catch {
        if (r.cb != null) r.abandon();
        return false;
    };
    r.submitFrame(mode, prefix, suffix, areas, present != 0) catch return false;
    return true;
}
export fn kephal_vk_readback(r: *Renderer, bgra: [*]u8, length: usize, stride: usize) bool {
    r.readback(bgra[0..length], stride) catch return false;
    return true;
}
export fn kephal_vk_present_deferred(r: *Renderer) bool {
    return r.present_deferred;
}
export fn kephal_vk_sweep(r: *Renderer, max_idle_frames: u64) bool {
    if (r.cb == null) return false;
    r.resources.sweep(max_idle_frames) catch return false;
    return true;
}

test "public C ABI matches Zig and renders a frame" {
    _ = @import("vk_tests.zig");
    const c = @import("kephal_abi");
    try std.testing.expectEqual(224, @sizeOf(c.KephalVkInstance));
    try std.testing.expectEqual(208, @offsetOf(c.KephalVkInstance, "transform2"));
    inline for (.{ native.Instance, native.VkPass, native.VkBackdrop, native.VkScissor, native.UploadRect, native.VkBatch, native.VkDrawList, native.FrameStats }, .{ c.KephalVkInstance, c.KephalVkPass, c.KephalVkBackdrop, c.KephalVkScissor, c.KephalVkUploadRect, c.KephalVkBatch, c.KephalVkDrawList, c.KephalVkFrameStats }) |Z, C| {
        try std.testing.expectEqual(@sizeOf(Z), @sizeOf(C));
        inline for (@typeInfo(Z).@"struct".field_names) |field| try std.testing.expectEqual(@offsetOf(Z, field), @offsetOf(C, field));
    }
    const r = c.kephal_vk_open_headless(4, 2) orelse return error.OpenFailed;
    defer c.kephal_vk_close(r);
    try std.testing.expect(c.kephal_vk_begin_frame(r));
    const list = c.KephalVkDrawList{ .width = 4, .height = 2, .clear_rgba = .{ 1, 1, 0, 1 } };
    try std.testing.expect(c.kephal_vk_submit_frame(r, c.KEPHAL_VK_WHOLE, &list, null, null, 0, 0));
    var pixels: [32]u8 = undefined;
    try std.testing.expect(c.kephal_vk_readback(r, &pixels, pixels.len, 16));
    try std.testing.expectEqual([4]u8{ 0, 255, 255, 255 }, pixels[0..4].*);
    var stats: c.KephalVkFrameStats = undefined;
    c.kephal_vk_stats(r, &stats);
    try std.testing.expect(stats.gpu_ns != 0 and stats.adapter_name[0] != 0);
}
