const std = @import("std");
const renderer = @import("vk_renderer.zig");
const pipes = @import("vk_shaders.zig");
test "ABI and fragment specialization" {
    try std.testing.expectEqual(224, @sizeOf(renderer.Instance));
    try std.testing.expectEqual(48, @sizeOf(renderer.VkPass));
    try std.testing.expectEqual(16, @sizeOf(renderer.VkScissor));
    try std.testing.expectEqual(renderer.translatedClass(4), renderer.translatedClass(2));
    try std.testing.expectEqual([8]u32{ 1, 0, 0, 1, 0, 0, 0, 0 }, pipes.constants(.{ .classes = renderer.translatedClass(2), .continuous = false, .mode = .over }));
    try std.testing.expectEqual([8]u32{ 1, 1, 0, 0, 0, 1, 0, 0 }, pipes.constants(.{ .classes = renderer.translatedClass(16), .continuous = true, .mode = .over }));
    try std.testing.expectEqual(@as([8]u32, @splat(1)), pipes.constants(.{ .classes = renderer.translatedClass(64), .continuous = false, .mode = .over }));
    try std.testing.expectEqual([8]u32{ 0, 1, 1, 0, 1, 0, 0, 1 }, pipes.constants(.{ .classes = 0b1001010, .continuous = true, .mode = .over }));
}

const R = renderer.Renderer;
const Inst = renderer.Instance;
const Batch = renderer.VkBatch;
const List = renderer.VkDrawList;
const Box = renderer.VkScissor;
const Backdrop = renderer.VkBackdrop;

test "opening a renderer leaves optional passes and effect variants uncompiled" {
    const r = try R.open(null, 64, 64, 1);
    defer r.close();
    const s = &r.shaders;
    try std.testing.expect(!s.cache_dirty);
    try std.testing.expect(s.down_pipe == null and s.blur_pipe == null and s.blit_pipe == null);
    try std.testing.expect(s.down_comp_pipe == null and s.blur_fused_pipe == null);
    const blit = try s.getPass(.blit);
    try std.testing.expect(blit != null and s.cache_dirty);
    try std.testing.expectEqual(blit, try s.getPass(.blit));
    try std.testing.expect(s.blur_pipe == null and s.blur_fused_pipe == null);

    // Use a non-default id to ensure shader selection follows the registered kind.
    try s.register(41, 1, &.{});
    const fast = try s.getFastEffect(41);
    try std.testing.expect(fast != null);
    try std.testing.expectEqual(fast, try s.getFastEffect(41));
    try std.testing.expect(s.effect_modules.get(41).?.module == null);
    try std.testing.expectEqual(0, s.effects.count());
    const masked = try s.getEffect(41, false, false);
    try std.testing.expect(masked != null);
    try std.testing.expectEqual(masked, try s.getEffect(41, false, false));
    try std.testing.expectEqual(1, s.effects.count());
    try std.testing.expectEqual(fast, try s.getFastEffect(41));
}

test "two accumulated 1080p swapchain regions share one transfer and incremental present list" {
    const vk = @import("vulkan");
    const w = 1920;
    const h = 1080;
    const r = try R.open(null, w, h, 1);
    defer r.close();
    var clear = list(w, h, &.{}, &.{}, &.{});
    clear.clear_rgba = .{ 0, 0, 0, 1 };
    try r.begin();
    try r.submitFrame(2, &clear, null, &.{}, false);
    const state = &r.present_images[0];
    state.* = .{ .full = false };
    const boxes = [_]Box{
        .{ .left = 8, .top = 8, .right = 24, .bottom = 24 },
        .{ .left = 1880, .top = 1040, .right = 1896, .bottom = 1056 },
    };
    clear.clear_rgba = .{ 1, 0, 0, 1 };
    // The first image misses two presentations. The second misses only one.
    for (boxes, 0..) |box, i| {
        if (i == 1) r.present_images[1] = .{ .full = false };
        try r.begin();
        try r.submitFrame(1, &clear, null, &.{box}, false);
    }
    try std.testing.expectEqualSlices(Box, &boxes, state.rects[0..state.count]);
    try std.testing.expectEqualSlices(Box, boxes[1..], r.present_images[1].rects[0..r.present_images[1].count]);
    try r.begin();
    var shown: [8]vk.VkRectLayerKHR = undefined;
    const image = &r.resources.backdrop_image;
    const rects = try state.copyTo(r, image, &shown);
    try std.testing.expectEqual(boxes.len, rects.len);
    try std.testing.expectEqual(boxes.len, r.copy_regions.items.len);
    for (rects, boxes, r.copy_regions.items) |rect, box, region| {
        try std.testing.expectEqual(box.left, rect.offset.x);
        try std.testing.expectEqual(box.top, region.dstOffset.y);
        try std.testing.expectEqual(16, rect.extent.width);
        try std.testing.expectEqual(16, region.extent.height);
    }
    // Read the simulated swapchain image back without redrawing it.
    const surface = r.resources.surfaceImage();
    std.mem.swap(@TypeOf(image.*), surface, image);
    try r.submitFrame(1, &clear, null, &.{}, false);
    const pixels = try std.testing.allocator.alloc(u8, w * h * 4);
    defer std.testing.allocator.free(pixels);
    try r.readback(pixels, w * 4);
    const expected = try std.testing.allocator.alloc(u8, pixels.len);
    defer std.testing.allocator.free(expected);
    const patches = [_]Inst{ shape(.{ 8, 8, 16, 16 }, clear.clear_rgba), shape(.{ 1880, 1040, 16, 16 }, clear.clear_rgba) };
    var whole = list(w, h, &patches, &.{batch(w, h, 0, 2, 2)}, &.{});
    whole.clear_rgba = .{ 0, 0, 0, 1 };
    try draw(r, &whole);
    try r.readback(expected, w * 4);
    try std.testing.expectEqualSlices(u8, expected, pixels);
}

fn shape(rect: [4]f32, color: [4]f32) Inst {
    var i = std.mem.zeroes(Inst);
    i.rect = rect;
    i.color = color;
    i.params[3] = 1;
    i.transform0 = .{ 1, 0, 0, 0 };
    i.transform1 = .{ 0, 1, 0, 3 };
    return i;
}
fn batch(w: u32, h: u32, first: u32, count: u32, classes: u32) Batch {
    var b = std.mem.zeroes(Batch);
    b.start = first;
    b.count = count;
    b.classes = classes;
    b.scissor = Box.full(w, h);
    return b;
}
fn list(w: u32, h: u32, instances: []const Inst, batches: []const Batch, bk: []const Backdrop) List {
    var l = std.mem.zeroes(List);
    l.width = w;
    l.height = h;
    l.instances = @ptrCast(instances.ptr);
    l.instance_count = @intCast(instances.len);
    l.batches = batches.ptr;
    l.batch_count = @intCast(batches.len);
    l.backdrops = bk.ptr;
    l.backdrop_count = @intCast(bk.len);
    l.clear_rgba = .{ 0, 0, 0, 1 };
    return l;
}
fn pixel(data: []const u8, w: usize, x: usize, y: usize) [4]u8 {
    return data[(y * w + x) * 4 ..][0..4].*;
}
fn draw(r: *R, l: *const List) !void {
    try r.begin();
    try r.submitFrame(0, l, null, &.{}, false);
}
test "projective row shortens the right edge of the second instance" {
    const w = 64;
    const h = 48;
    const r = try R.open(null, w, h, 1);
    defer r.close();
    var ops = [_]Inst{
        shape(.{ 0, 0, w, h }, .{ 0, 1, 0, 1 }),
        shape(.{ 0, 0, w, h }, .{ 1, 0, 0, 1 }),
    };
    ops[1].transform2 = .{ 1.0 / 64.0, 0, 0, 0 };
    try draw(r, &list(w, h, &ops, &.{batch(w, h, 0, 2, 2)}, &.{}));
    var out: [w * h * 4]u8 = undefined;
    try r.readback(&out, w * 4);
    try std.testing.expectEqual([4]u8{ 0, 0, 255, 255 }, pixel(&out, w, 16, 8));
    try std.testing.expectEqual([4]u8{ 0, 255, 0, 255 }, pixel(&out, w, 40, 8));
}
test "solid, rounded, continuous and shadow instances produce BGRA coverage" {
    const w = 128;
    const h = 48;
    const r = try R.open(null, w, h, 1);
    defer r.close();
    var ops = [_]Inst{
        shape(.{ 2, 2, 20, 20 }, .{ 1, 0, 0, 1 }),
        shape(.{ 27, 2, 32, 32 }, .{ 0, 1, 0, 1 }),
        shape(.{ 63, 2, 32, 32 }, .{ 0, 0, 1, 1 }),
        shape(.{ 101, 10, 16, 16 }, .{ 1, 1, 1, 1 }),
    };
    ops[1].radii = @splat(14);
    ops[2].radii = @splat(-14);
    ops[3].params = .{ 1, 0, 3, 1 };
    var batches = [_]Batch{ batch(w, h, 0, 3, 2), batch(w, h, 3, 1, 8) };
    batches[0].flags = 1;
    const l = list(w, h, &ops, &batches, &.{});
    try draw(r, &l);
    var out: [w * h * 4]u8 = undefined;
    try r.readback(&out, w * 4);
    try std.testing.expectEqual([4]u8{ 0, 0, 255, 255 }, pixel(&out, w, 4, 4));
    try std.testing.expectEqual([4]u8{ 0, 255, 0, 255 }, pixel(&out, w, 43, 18));
    try std.testing.expectEqual([4]u8{ 255, 0, 0, 255 }, pixel(&out, w, 79, 18));
    try std.testing.expectEqual([4]u8{ 0, 0, 0, 255 }, pixel(&out, w, 27, 2));
    try std.testing.expectEqual([4]u8{ 0, 0, 0, 255 }, pixel(&out, w, 63, 2));
    var different = false;
    for (0..14) |y| for (0..14) |x| {
        if (pixel(&out, w, 27 + x, 2 + y)[1] != pixel(&out, w, 63 + x, 2 + y)[0]) different = true;
    };
    try std.testing.expect(different);
    const center = pixel(&out, w, 109, 18)[0];
    const edge = pixel(&out, w, 99, 17)[0];
    try std.testing.expect(center > 220 and edge > 5 and edge < 100);
}

fn backdrop(w: u32, h: u32, down: u32, radius: i32) Backdrop {
    var bk = std.mem.zeroes(Backdrop);
    bk.width = w / down;
    bk.height = h / down;
    bk.down.down = @intCast(down);
    bk.down.limit = .{ @intCast(w - 1), @intCast(h - 1) };
    bk.blur_h.limit = .{ @intCast(bk.width - 1), @intCast(bk.height - 1) };
    bk.blur_h.radius = radius;
    bk.blur_h.sigma = @as(f32, @floatFromInt(radius)) / 2.5;
    bk.blur_h.dir = .{ 1, 0 };
    bk.blur_v = bk.blur_h;
    bk.blur_v.dir = .{ 0, 1 };
    bk.has_blur = @intFromBool(radius > 0);
    return bk;
}
fn glass(rect: [4]f32, bk: Backdrop) Inst {
    var i = shape(rect, .{ 0.25, 0.6, 0.95, 0.25 });
    i.params = .{ 6, 0, @floatFromInt(bk.down.down), 1 };
    i.radii = @splat(8);
    i.uv = .{ 0, 0, @floatFromInt(bk.width), @floatFromInt(bk.height) };
    i.inner = .{ 20, 22, 0.8, 2.5 };
    i.color2 = .{ 0.05, 0.9, 1, 1 };
    i.border = .{ 1, 0, 0, 0 };
    return i;
}
fn effectBatch(w: u32, h: u32, start: u32) Batch {
    var b = batch(w, h, start, 1, 1);
    b.effect_id = 1;
    b.backdrop_index = 1;
    return b;
}

test "repeated glass batches share the frame slot scene descriptor" {
    const r = try R.open(null, 64, 64, 1);
    defer r.close();
    try r.shaders.register(1, 1, &.{});
    try r.reserveSamples(1);
    const bk = backdrop(64, 64, 2, 4);
    const ops = [_]Inst{glass(.{ 0, 0, 64, 64 }, bk)};
    var b = effectBatch(64, 64, 0);
    b.flags |= renderer.retained_sample;
    b.shader_textures[1] = 42;
    // The caller explicitly reuses one sample for all three glass draws.
    const batches = [_]Batch{ b, b, b };
    const l = list(64, 64, &ops, &batches, &.{bk});
    try draw(r, &l);
    try std.testing.expectEqual(1, r.stats.blur_passes);
    try draw(r, &l);
    try std.testing.expectEqual(0, r.stats.blur_passes);
    try std.testing.expectEqual(2, r.resources.slot().scene_sets.count());
}

test "glass samples a blurred backdrop, bends an edge and lights its rim" {
    const w = 128;
    const h = 96;
    const r = try R.open(null, w, h, 1);
    defer r.close();
    try r.shaders.register(1, 1, &.{});
    const bk = backdrop(w, h, 1, 5);
    var ops = [_]Inst{ shape(.{ 0, 0, 128, 96 }, .{ 0, 0, 1, 1 }), shape(.{ 22, 0, 52, 96 }, .{ 1, 0, 0, 1 }), glass(.{ 16, 12, 96, 72 }, bk) };
    const batches = [_]Batch{ batch(w, h, 0, 2, 2), effectBatch(w, h, 2) };
    const l = list(w, h, &ops, &batches, &.{bk});
    var lit: [w * h * 4]u8 = undefined;
    var flat: [w * h * 4]u8 = undefined;
    try draw(r, &l);
    try r.readback(&lit, w * 4);
    try std.testing.expectEqual(@as(u32, 1), r.stats.blur_passes);
    try std.testing.expectEqual([4]u8{ 255, 0, 0, 255 }, pixel(&lit, w, 4, 48));
    const tinted = pixel(&lit, w, 45, 48);
    try std.testing.expect(tinted[0] > 20 and tinted[1] > 15 and tinted[2] > 100);
    // Opposite sides of the internal red-blue boundary both contain the other color.
    try std.testing.expect(pixel(&lit, w, 73, 48)[0] > tinted[0] + 15);
    try std.testing.expect(pixel(&lit, w, 74, 48)[2] > pixel(&lit, w, 90, 48)[2] + 15);
    ops[2].inner[2] = 0;
    try draw(r, &l);
    try r.readback(&flat, w * 4);
    try std.testing.expect(pixel(&lit, w, 16, 48)[1] > pixel(&flat, w, 16, 48)[1] + 40);
    const refracted = pixel(&flat, w, 17, 48);
    ops[2].inner[1] = 0;
    try draw(r, &l);
    try r.readback(&flat, w * 4);
    try std.testing.expect(refracted[2] > pixel(&flat, w, 17, 48)[2] + 30);
}

test "1920x1080 retained backdrop cache hit is identical to whole and skips the blur" {
    const w = 1920;
    const h = 1080;
    const size = w * h * 4;
    const r = try R.open(null, w, h, 1);
    defer r.close();
    try r.shaders.register(1, 1, &.{});
    const bk = backdrop(w, h, 2, 18);
    var ops = [_]Inst{
        shape(.{ 0, 0, w, h }, .{ 0.13, 0.22, 0.56, 1 }), shape(.{ 720, 0, 440, h }, .{ 0.95, 0.27, 0.11, 1 }),
        glass(.{ 48, 40, 1824, 1000 }, bk),               shape(.{ 820, 520, 180, 44 }, .{ 1, 0.9, 0.5, 0.8 }),
    };
    ops[2].radii = @splat(36);
    ops[3].radii = @splat(22);
    const prefix_batches = [_]Batch{ batch(w, h, 0, 2, 2), effectBatch(w, h, 2) };
    const prefix = list(w, h, ops[0..3], &prefix_batches, &.{bk});
    const pill_batch = batch(w, h, 0, 1, 2);
    const suffix = list(w, h, ops[3..4], &.{pill_batch}, &.{});
    const hovered = [4]f32{ 0.25, 0.92, 0.8, 0.72 };
    const normal = ops[3].color;
    const dirty = [_]Box{ .{ .left = 815, .top = 515, .right = 950, .bottom = 570 }, .{ .left = 935, .top = 515, .right = 1010, .bottom = 570 } };
    const whole_batches = prefix_batches ++ [_]Batch{batch(w, h, 3, 1, 2)};
    const whole = list(w, h, &ops, &whole_batches, &.{bk});
    const cached = try std.testing.allocator.alloc(u8, size);
    defer std.testing.allocator.free(cached);
    const expected = try std.testing.allocator.alloc(u8, size);
    defer std.testing.allocator.free(expected);
    var misses: [7]u64 = undefined;
    var hits: [7]u64 = undefined;
    // A virtual Mac has no usable GPU timestamps. Amortize the host's
    // submission and fence costs over equal batches in one command buffer.
    // An odd count leaves the same normal/hovered pair for pixel comparison.
    const frames = if (@import("builtin").os.tag == .macos) 25 else 1;
    for (0..8) |i| {
        try r.begin();
        const miss_timer = renderer.FrameTimer.start();
        for (0..frames) |j| {
            ops[3].color = if (j % 2 == 0) normal else hovered;
            if (j + 1 == frames)
                try r.submitFrame(2, &prefix, &suffix, &.{}, false)
            else
                try r.recordOffscreen(2, &prefix, &suffix, &.{});
            try std.testing.expectEqual(3 * (j + 1), r.current.blur_passes);
        }
        const miss = (try miss_timer.finish(r)) / frames;
        try r.begin();
        const hit_timer = renderer.FrameTimer.start();
        for (0..frames) |j| {
            ops[3].color = if (j % 2 == 0) hovered else normal;
            if (j + 1 == frames)
                try r.submitFrame(3, null, &suffix, &dirty, false)
            else
                try r.recordOffscreen(3, null, &suffix, &dirty);
            try std.testing.expectEqual(@as(u32, 0), r.current.blur_passes);
        }
        const hit = (try hit_timer.finish(r)) / frames;
        if (i != 0) {
            misses[i - 1] = miss;
            hits[i - 1] = hit;
        }
    }
    try r.readback(cached, w * 4);
    try draw(r, &whole);
    try r.readback(expected, w * 4);
    try std.testing.expectEqualSlices(u8, expected, cached);
    try std.testing.expect(pixel(cached, w, 900, 542)[1] > 150);
    std.mem.sort(u64, &misses, {}, std.sort.asc(u64));
    std.mem.sort(u64, &hits, {}, std.sort.asc(u64));
    const adapter = std.mem.sliceTo(&r.stats.adapter_name, 0);
    std.debug.print("{s} | 1920x1080 | median of 7 {s} pairs, {d} draws per submission, time per draw\nbackdrop_miss {d} ns | backdrop_hit {d} ns | hit blur_passes 0\nbit-for-bit BGRA match | {d}/{d} bytes\n", .{ adapter, renderer.FrameTimer.source, frames, misses[3], hits[3], size, size });
    const min_speedup: u64 = if (std.ascii.findIgnoreCase(adapter, "paravirtual") != null) 2 else 3;
    try std.testing.expect(hits[3] * min_speedup < misses[3]);
}

fn textured(rect: [4]f32) Inst {
    var i = shape(rect, @splat(1));
    i.uv = .{ 0, 0, 1, 1 };
    i.params[0] = 4;
    return i;
}

test "four texture formats, strided subrects, retained canvas, image blur and partial clear" {
    const w = 8;
    const h = 4;
    const r = try R.open(null, w, h, 1);
    defer r.close();
    const resources = &r.resources;
    try r.begin();
    var handles: [4]u64 = undefined;
    const bytes = [4]u8{ 17, 43, 191, 255 };
    const unit = renderer.UploadRect{ .x = 0, .y = 0, .w = 1, .h = 1 };
    for (&handles, 0..) |*handle, fmt| handle.* = try resources.uploadImage(0, 1, 1, @intCast(fmt), unit, &bytes, 4);
    var ops: [4]Inst = undefined;
    var batches: [4]Batch = undefined;
    for (0..4) |i| {
        ops[i] = textured(.{ @floatFromInt(i * 2), 0, 2, 4 });
        batches[i] = batch(w, h, @intCast(i), 1, 64);
        batches[i].image = handles[i];
    }
    const layer = try r.drawCanvas(77, &list(w, h, &ops, &batches, &.{}));
    const blurred = try r.blurImage(layer, &backdrop(w, h, 1, 0));
    var image_batch = batch(w, h, 0, 1, 64);
    image_batch.image = blurred;
    const one = [_]Inst{textured(.{ 0, 0, w, h })};
    var scene = list(w, h, &one, &.{image_batch}, &.{});
    try r.submitFrame(0, &scene, null, &.{}, false);
    var out: [w * h * 4]u8 = undefined;
    try r.readback(&out, w * 4);
    for ([4][4]u8{ .{ 0, 0, 17, 255 }, .{ 0, 43, 17, 255 }, .{ 191, 43, 17, 255 }, .{ 17, 43, 191, 255 } }, 0..) |expected, i| {
        try std.testing.expectEqual(expected, pixel(&out, w, i * 2, 2));
    }
    try r.begin();
    // Two rows of two BGRA pixels, with padding between rows only.
    const source = [_]u8{ 1, 2, 3, 255, 4, 5, 6, 255, 199, 199, 199, 199, 7, 8, 9, 255, 10, 11, 12, 255 };
    const box = renderer.UploadRect{ .x = 2, .y = 1, .w = 2, .h = 2 };
    const texture = try resources.uploadImage(0, w, h, 3, box, &source, 12);
    image_batch.image = texture;
    scene.batches = @ptrCast(&image_batch);
    const canvas = try r.drawCanvas(77, &scene);
    try std.testing.expectEqual(layer, canvas);
    // Draw an old view, then destroy its public handle before submitting the commands.
    try resources.drop(texture);
    image_batch.image = canvas;
    const dirty = [_]Box{ .{ .left = -5, .top = 0, .right = 5, .bottom = 10 }, .{ .left = 12, .top = 0, .right = 16, .bottom = 2 } };
    scene.clear_rgba = .{ 0, 1, 0, 1 };
    try r.submitFrame(1, &scene, null, &dirty, false);
    try r.readback(&out, w * 4);
    try std.testing.expectEqual([4]u8{ 1, 2, 3, 255 }, pixel(&out, w, 2, 1));
    try std.testing.expectEqual([4]u8{ 10, 11, 12, 255 }, pixel(&out, w, 3, 2));
    try std.testing.expectEqual([4]u8{ 0, 0, 0, 255 }, pixel(&out, w, 0, 0));
    try std.testing.expectEqual([4]u8{ 17, 43, 191, 255 }, pixel(&out, w, 7, 3));

    try r.begin();
    try resources.sweepCanvases(0);
    try std.testing.expect(resources.canvases.get(77) == null);
    _ = try resources.resolve(handles[1]);
    try resources.sweep(0);
    try std.testing.expectError(error.InvalidHandle, resources.resolve(handles[0]));
    const clear = list(w, h, &.{}, &.{}, &.{});
    var green = clear;
    green.clear_rgba = .{ 0, 1, 0, 1 };
    try r.submitFrame(1, &green, null, &dirty, false);
    try r.readback(&out, w * 4);
    try std.testing.expectEqual([4]u8{ 0, 255, 0, 255 }, pixel(&out, w, 4, 3));
    try std.testing.expectEqual([4]u8{ 17, 43, 191, 255 }, pixel(&out, w, 7, 3));
    try r.resize(16, 8, 1);
    try r.begin();
    try std.testing.expectError(error.MissingBackdrop, r.submitFrame(3, null, null, &.{}, false));
    try draw(r, &list(16, 8, &.{}, &.{}, &.{}));
}

test "custom SPIR-V, shader descriptors, growing scratch and descriptor pool reuse" {
    const w = 32;
    const h = 32;
    const r = try R.open(null, w, h, 1);
    defer r.close();
    try r.shaders.register(7, 0, @embedFile("shaders/glass.spv"));
    try r.shaders.register(8, 2, &.{});
    try std.testing.expectError(error.InvalidShader, r.shaders.register(9, 0, &.{ 1, 2, 3 }));
    const bk = backdrop(w, h, 2, 2);
    var effect = glass(.{ 0, 0, w, h }, bk);
    effect.radii = @splat(0);
    var b = effectBatch(w, h, 0);
    b.effect_id = 7;
    b.flags = 8;
    b.uniform_offset = 1;
    b.uniform_len = 17;
    var l = list(w, h, &.{effect}, &.{b}, &.{bk});
    l.clear_rgba = .{ 1, 0, 0, 1 };
    const uniforms: [18]u8 = @splat(0);
    l.uniform_data = &uniforms;
    l.uniform_data_len = uniforms.len;
    for (0..4) |_| {
        try r.begin();
        // Force a second pool and a second mapped buffer on both command slots.
        for (0..130) |_| _ = try r.drawCanvas(44, &l);
        try r.submitFrame(0, &l, null, &.{}, false);
    }
    var out: [w * h * 4]u8 = undefined;
    try r.readback(&out, w * 4);
    try std.testing.expect(pixel(&out, w, 16, 16)[2] > 150);
    try std.testing.expect(r.resources.slots[0].pools.items.len > 1);
    try std.testing.expect(r.resources.slots[1].pools.items.len > 1);
}

test "image Gaussian blur and full-strength ScrollEdge sample the same pixels" {
    const w = 32;
    const h = 16;
    const r = try R.open(null, w, h, 1);
    defer r.close();
    try r.shaders.register(2, 2, &.{});
    const bk = backdrop(w, h, 1, 4);
    const colors = [_]Inst{ shape(.{ 0, 0, 16, 16 }, .{ 1, 0, 0, 1 }), shape(.{ 16, 0, 16, 16 }, .{ 0, 0, 1, 1 }) };
    const bg = batch(w, h, 0, 2, 2);
    try r.begin();
    const canvas = try r.drawCanvas(1, &list(w, h, &colors, &.{bg}, &.{}));
    const blurred = try r.blurImage(canvas, &bk);
    var image = batch(w, h, 0, 1, 64);
    image.image = blurred;
    const sampled = list(w, h, &.{textured(.{ 0, 0, w, h })}, &.{image}, &.{});
    try r.submitFrame(0, &sampled, null, &.{}, false);
    var reference: [w * h * 4]u8 = undefined;
    try r.readback(&reference, w * 4);
    try std.testing.expectEqual(@as(u32, 1), r.stats.blur_passes);
    const edge = pixel(&reference, w, 15, 8);
    try std.testing.expect(edge[0] > 45 and edge[2] > edge[0]);
    var effect = glass(.{ 0, 0, w, h }, bk);
    effect.inner = @splat(0);
    effect.color = .{ 1, 1, 0, 1 };
    effect.color2 = @splat(0);
    effect.border = @splat(0);
    effect.radii = @splat(0);
    var eb = effectBatch(w, h, 2);
    eb.effect_id = 2;
    const all = colors ++ [_]Inst{effect};
    const scene = list(w, h, &all, &.{ bg, eb }, &.{bk});
    try draw(r, &scene);
    var result: [w * h * 4]u8 = undefined;
    try r.readback(&result, w * 4);
    try std.testing.expectEqualSlices(u8, &reference, &result);
}

test "trimIdle and reclaimBackground free scroll layers, blur scratch, and oversized host buffers while preserving owned textures" {
    const w = 64;
    const h = 64;
    const r = try R.open(null, w, h, 1);
    defer r.close();
    const colors = [_]Inst{shape(.{ 0, 0, w, h }, .{ 0.2, 0.4, 0.8, 1 })};
    const bg = batch(w, h, 0, 1, 2);
    const scene = list(w, h, &colors, &.{bg}, &.{});
    const bk = backdrop(w, h, 1, 4);

    // Seed an owned texture (e.g. glyph atlas), a scroll layer, blur scratch, and a 6 MiB upload buffer.
    const big = try std.testing.allocator.alloc(u8, 6 << 20);
    defer std.testing.allocator.free(big);
    @memset(big, 0);
    try r.begin();
    const owned_tex = try r.uploadImage(0, 1, 1, 2, .{ .x = 0, .y = 0, .w = 1, .h = 1 }, &.{ 255, 0, 0, 255 }, 4);
    _ = try r.resources.slot().reserve(r.backend.device, big.len, 16);
    _ = try r.updateScrollLayer(w, h, 0, &scene, &.{}, true);
    const c_handle = try r.drawCanvas(99, &scene);
    _ = try r.blurImage(c_handle, &bk);
    try r.submitFrame(2, &scene, &scene, &.{}, false);

    try std.testing.expect(r.hasScrollLayer());
    try std.testing.expect(r.hasTransientMemory());
    try std.testing.expect(r.resources.backdrop_image.handle != null);
    try std.testing.expect(r.resources.textures.contains(owned_tex));

    // Settle GPU and trim idle scratch: scroll layers, blur scratch, and oversized staging buffer are reclaimed,
    // while the caller-owned texture and backdrop_image stay intact.
    r.backend.target.settle();
    r.trimIdle(0, true);
    try std.testing.expect(!r.hasScrollLayer());
    try std.testing.expectEqual(@as(usize, 0), r.resources.blurred.items.len);
    for (r.resources.slots) |slot_item| {
        var total: usize = 0;
        for (slot_item.hosts.items) |buf| total += buf.size;
        try std.testing.expect(total <= 2 << 20);
    }
    try std.testing.expect(r.resources.textures.contains(owned_tex));
    try std.testing.expect(r.resources.backdrop_image.handle != null);

    // Idle backdrop release frees backdrop_image while preserving surface and owned textures.
    r.releaseIdleBackdrop();
    try std.testing.expect(!r.hasBackdropImage());
    try std.testing.expect(!r.valid_backdrop and r.valid_surface);
    try std.testing.expect(r.resources.textures.contains(owned_tex));

    // Re-capture works cleanly after idle backdrop release.
    try r.begin();
    try r.submitFrame(2, &scene, &scene, &.{}, false);
    try std.testing.expect(r.hasBackdropImage());
    try std.testing.expect(r.valid_backdrop);

    // Background reclamation also frees backdrop_image and surface while preserving owned textures.
    r.reclaimBackground();
    try std.testing.expect(r.resources.backdrop_image.handle == null);
    try std.testing.expect(r.resources.surfaceImage().handle == null);
    try std.testing.expect(r.resources.textures.contains(owned_tex));
    try std.testing.expect(!r.valid_backdrop and !r.valid_surface);
}

test "no_cdm graphics path handles host_image_copy subrects, render-pass scroll copy, and fragment blur" {
    const w = 16;
    const h = 16;
    const r = try R.open(null, w, h, 1);
    defer r.close();
    const can_hic = r.backend.extra.vkTransitionImageLayoutEXT != null and r.backend.extra.vkCopyMemoryToImageEXT != null;
    r.backend.no_cdm = true;
    r.backend.host_copy = can_hic;

    // 1) Partial subrect upload via host_image_copy (with strided rows) leaves outer pixels zeroed.
    try r.begin();
    const src_bytes = [_]u8{
        0, 255, 0, 255, 0, 255, 0, 255, 255, 0, 0, 255, // row 0 (3rd texel is stride padding)
        0, 255, 0, 255, 0, 255, 0, 255, 255, 0, 0, 255, // row 1
    };
    const tex = try r.uploadImage(0, 8, 8, 2, .{ .x = 2, .y = 3, .w = 2, .h = 2 }, &src_bytes, 12);
    const quad = textured(.{ 0, 0, 8, 8 });
    var b = batch(w, h, 0, 1, 64);
    b.image = tex;
    const l = list(w, h, &.{quad}, &.{b}, &.{});
    try r.submitFrame(0, &l, null, &.{}, false);
    var out: [w * h * 4]u8 = undefined;
    try r.readback(&out, w * 4);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 255 }, &pixel(&out, w, 0, 0));
    try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0, 255 }, &pixel(&out, w, 2, 3));
    try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0, 255 }, &pixel(&out, w, 3, 4));
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 255 }, &pixel(&out, w, 4, 4));

    // 2) Render-pass scroll copy shifts previous content down by dy_px=4 without vkCmdCopyImage.
    try r.begin();
    const top_band = [_]Inst{
        shape(.{ 0, 0, w, 4 }, .{ 1, 0, 0, 1 }),
        shape(.{ 0, 4, w, h - 4 }, .{ 0, 0, 1, 1 }),
    };
    const seed = list(w, h, &top_band, &.{batch(w, h, 0, 2, 2)}, &.{});
    _ = try r.updateScrollLayer(w, h, 0, &seed, &.{}, true);
    const exposed = [_]Inst{shape(.{ 0, 0, w, 4 }, .{ 0, 1, 0, 1 })};
    const strip = list(w, h, &exposed, &.{batch(w, h, 0, 1, 2)}, &.{});
    const scrolled = try r.updateScrollLayer(w, h, 4, &strip, &.{.{ .left = 0, .top = 0, .right = w, .bottom = 4 }}, false);
    const sq = textured(.{ 0, 0, w, h });
    var sb = batch(w, h, 0, 1, 64);
    sb.image = scrolled.handle;
    const show = list(w, h, &.{sq}, &.{sb}, &.{});
    try r.submitFrame(0, &show, null, &.{}, false);
    try r.readback(&out, w * 4);
    try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0, 255 }, &pixel(&out, w, 2, 1)); // newly exposed green strip
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, &pixel(&out, w, 2, 5)); // old red band shifted to y=4..7 (BGRA)
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, &pixel(&out, w, 2, 10)); // old blue shifted to y=8..15 (BGRA)

    // 3) Fragment blur path runs cleanly without compiling compute shaders.
    try r.begin();
    const bk = backdrop(w, h, 1, 4);
    _ = try r.blurImage(scrolled.handle, &bk);
    try r.submitFrame(2, &show, null, &.{}, false);
    try std.testing.expect(r.shaders.down_comp_pipe == null and r.shaders.blur_fused_pipe == null);
}
