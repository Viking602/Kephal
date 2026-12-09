const std = @import("std");
const vk = @import("vulkan");
const zui = @import("zui");
const ext = @import("vk_ext.zig");
const res = @import("vk_resources.zig");
const pipes = @import("vk_shaders.zig");
const alloc = ext.alloc;
const Image = ext.Image;
pub const UploadRect = res.UploadRect;
pub const theme_wave_shader = @embedFile("shaders/theme_wave.spv");

pub const Instance = extern struct {
    rect: [4]f32,
    radii: [4]f32,
    inner: [4]f32,
    color: [4]f32,
    color2: [4]f32,
    border: [4]f32,
    grad: [4]f32,
    uv: [4]f32,
    clip: [4]f32,
    clip_radii: [4]f32,
    params: [4]f32,
    transform0: [4]f32,
    transform1: [4]f32,
    transform2: [4]f32,
};
pub const VkScissor = extern struct {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,
    pub fn full(w: u32, h: u32) VkScissor {
        return .{ .left = 0, .top = 0, .right = @intCast(w), .bottom = @intCast(h) };
    }
    pub fn intersect(a: VkScissor, b: VkScissor) VkScissor {
        return .{
            .left = @max(a.left, b.left),
            .top = @max(a.top, b.top),
            .right = @min(a.right, b.right),
            .bottom = @min(a.bottom, b.bottom),
        };
    }
    pub fn empty(a: VkScissor) bool {
        return a.left >= a.right or a.top >= a.bottom;
    }
    fn rect(a: VkScissor) vk.VkRect2D {
        return .{
            .offset = .{ .x = a.left, .y = a.top },
            .extent = .{ .width = @intCast(a.right - a.left), .height = @intCast(a.bottom - a.top) },
        };
    }
};
pub const VkPass = extern struct { origin: [2]i32, limit: [2]i32, shift: [2]i32, dir: [2]i32, down: i32, radius: i32, sigma: f32, mode: i32 };
pub const VkBackdrop = extern struct { down: VkPass, blur_h: VkPass, blur_v: VkPass, width: u32, height: u32, has_blur: u32 };
pub const VkBatch = extern struct {
    start: u32,
    count: u32,
    scissor: VkScissor,
    bounds: VkScissor,
    image: u64,
    chroma: u64,
    clip_mask: u64,
    effect_id: u64,
    backdrop_index: u32,
    classes: u32,
    flags: u32,
    uniform_offset: u32,
    uniform_len: u32,
    shader_textures: [4]u64,
};
pub const VkDrawList = extern struct {
    width: u32,
    height: u32,
    clear_rgba: [4]f32,
    mask_atlas: u64,
    color_atlas: u64,
    instances: ?[*]const u8,
    instance_count: u32,
    stops: ?[*]const f32,
    stop_float_count: u32,
    batches: ?[*]const VkBatch,
    batch_count: u32,
    backdrops: ?[*]const VkBackdrop,
    backdrop_count: u32,
    uniform_data: ?[*]const u8,
    uniform_data_len: u32,
};
pub const FrameStats = extern struct { gpu_ns: u64, draw_calls: u32, instances: u32, blur_passes: u32, mode: u32, adapter_name: [128]u8 };
comptime {
    if (@sizeOf(Instance) != 224 or @sizeOf(VkScissor) != 16 or @sizeOf(VkPass) != 48 or @sizeOf(VkBackdrop) != 156 or
        @sizeOf(UploadRect) != 16 or @sizeOf(VkBatch) != 128 or @offsetOf(VkBatch, "shader_textures") != 96 or @sizeOf(FrameStats) != 152)
        @compileError("unexpected Vulkan ABI layout");
    if (@sizeOf(usize) == 8 and (@sizeOf(VkDrawList) != 120 or @offsetOf(VkDrawList, "instances") != 40)) @compileError("unexpected draw list ABI layout");
}

const ClearMode = enum { clear_whole, clear_areas, load_keep };
const Buf = struct { binding: u32, info: vk.VkDescriptorBufferInfo };
pub fn slice(comptime T: type, ptr: ?[*]const T, n: usize) ![]const T {
    if (n == 0) return &.{};
    return (ptr orelse return error.NullData)[0..n];
}

pub const Renderer = struct {
    backend: ext.VkBackend,
    shaders: pipes.Shaders,
    resources: res.Resources,
    cb: vk.VkCommandBuffer = null,
    drawing: vk.VkImage = null,
    valid_surface: bool = false,
    valid_backdrop: bool = false,
    present_whole: bool = true,
    present_deferred: bool = false,
    submission_id: u64 = 0,
    measured: ?usize = null,
    stats: FrameStats,
    current: FrameStats,
    damage: std.ArrayList(VkScissor) = .empty,
    fragments: std.ArrayList(VkScissor) = .empty,

    pub fn open(surface: ?zui.Surface, w: u32, h: u32, scale: f32) !*Renderer {
        var backend = try ext.VkBackend.open(surface, w, h, scale);
        errdefer backend.close();
        if (!validExtent(&backend, w, h)) return error.InvalidExtent;
        var shaders = try pipes.Shaders.init(backend.device);
        errdefer shaders.deinit();
        const r = try alloc.create(Renderer);
        var stats = std.mem.zeroes(FrameStats);
        const name = std.mem.sliceTo(&backend.props.deviceName, 0);
        const len = @min(name.len, stats.adapter_name.len - 1);
        @memcpy(stats.adapter_name[0..len], name[0..len]);
        r.* = .{
            .backend = backend,
            .shaders = shaders,
            .resources = .{
                .t = backend.target,
                .max_dim = backend.props.limits.maxImageDimension2D,
            },
            .stats = stats,
            .current = stats,
        };
        return r;
    }
    pub fn close(r: *Renderer) void {
        r.backend.target.settle();
        _ = r.backend.device.d.vkDeviceWaitIdle(r.backend.device.handle);
        r.resources.deinit();
        r.shaders.deinit();
        r.backend.close();
        r.damage.deinit(alloc);
        r.fragments.deinit(alloc);
        alloc.destroy(r);
    }
    fn validExtent(b: *const ext.VkBackend, w: u32, h: u32) bool {
        const lim = b.props.limits;
        return w > 0 and h > 0 and w <= @min(lim.maxImageDimension2D, lim.maxFramebufferWidth) and h <= @min(lim.maxImageDimension2D, lim.maxFramebufferHeight);
    }
    pub fn resize(r: *Renderer, w: u32, h: u32, scale: f32) !void {
        if (r.cb != null or !validExtent(&r.backend, w, h)) return error.InvalidResize;
        if (w != r.backend.target.width or h != r.backend.target.height) r.invalidate();
        if (r.backend.canvas) |c| c.resize(.{ .width = w, .height = h, .scale = scale }) else r.backend.target.resize(w, h);
    }
    fn invalidate(r: *Renderer) void {
        r.valid_surface = false;
        r.valid_backdrop = false;
        r.present_whole = true;
    }

    pub fn gpuTime(r: *Renderer, wait: bool) u64 {
        if (r.measured) |idx| {
            const t = r.backend.target;
            const s = &t.slots[idx];
            if (s.pending and t.device.d.vkWaitForFences(t.device.handle, 1, &s.fence, 1, if (wait) std.math.maxInt(u64) else 0) != vk.VK_SUCCESS) return 0;
            r.stats.gpu_ns = r.backend.time(idx, wait) orelse return 0;
            r.measured = null;
        }
        return r.stats.gpu_ns;
    }
    pub fn begin(r: *Renderer) !void {
        if (r.cb != null) return error.FrameActive;
        const t = r.backend.target;
        const next = if (t.recording) t.slot else (t.slot + 1) % t.slots.len;
        _ = r.gpuTime(r.measured == next);
        r.cb = try r.backend.commands();
        errdefer r.abandon();
        try r.resources.begin(&r.backend);
        r.current = std.mem.zeroes(FrameStats);
        r.current.adapter_name = r.stats.adapter_name;
    }
    // Submit already recorded uploads and layout transitions on failure. The
    // next whole/miss reconstructs retained contents after an incomplete draw.
    pub fn abandon(r: *Renderer) void {
        r.invalidate();
        r.backend.target.send() catch {};
        r.cb = null;
    }

    fn writeSet(r: *Renderer, desc: vk.VkDescriptorSet, first: u32, views: []const vk.VkImageView, buffers: []const Buf, typ: vk.VkDescriptorType) void {
        var writes: [6]vk.VkWriteDescriptorSet = undefined;
        var images: [4]vk.VkDescriptorImageInfo = undefined;
        for (views, 0..) |image_view, i| {
            images[i] = .{ .imageView = image_view, .imageLayout = res.read };
            writes[i] = .{
                .sType = vk.VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
                .dstSet = desc,
                .dstBinding = first + @as(u32, @intCast(i)),
                .descriptorCount = 1,
                .descriptorType = vk.VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
                .pImageInfo = &images[i],
            };
        }
        for (buffers, 0..) |*buf, i| writes[views.len + i] = .{
            .sType = vk.VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
            .dstSet = desc,
            .dstBinding = buf.binding,
            .descriptorCount = 1,
            .descriptorType = typ,
            .pBufferInfo = &buf.info,
        };
        const d = r.backend.device;
        d.d.vkUpdateDescriptorSets(d.handle, @intCast(buffers.len + views.len), &writes, 0, null);
    }
    fn set(r: *Renderer, layout: vk.VkDescriptorSetLayout) !vk.VkDescriptorSet {
        return r.resources.slot().descriptor(r.backend.device, layout);
    }
    fn bind(r: *Renderer, layout: vk.VkPipelineLayout, index: u32, desc: vk.VkDescriptorSet) void {
        r.backend.device.d.vkCmdBindDescriptorSets(r.cb, vk.VK_PIPELINE_BIND_POINT_GRAPHICS, layout, index, 1, &desc, 0, null);
    }
    fn view(r: *Renderer, handle: u64) !vk.VkImageView {
        const im = try r.resources.resolve(handle);
        if (im.handle == r.drawing or im.layout != res.read) return error.UnsampleableImage;
        return im.view;
    }
    fn backdropView(r: *Renderer) vk.VkImageView {
        const im = &r.resources.backdrop[0];
        return if (im.layout == res.read) im.view else r.resources.dummy.view;
    }

    fn sceneSet(r: *Renderer, list: *const VkDrawList) !vk.VkDescriptorSet {
        const limits = r.backend.props.limits;
        const instances = try slice(u8, list.instances, @as(usize, list.instance_count) * @sizeOf(Instance));
        const stops = std.mem.sliceAsBytes(try slice(f32, list.stops, list.stop_float_count));
        if (@max(instances.len, stops.len) > limits.maxStorageBufferRange) return error.StorageRange;
        const s = r.resources.slot();
        const alignment: usize = @intCast(limits.minStorageBufferOffsetAlignment);
        const buffers = [_]Buf{
            .{ .binding = 0, .info = try s.upload(r.backend.device, instances, alignment) },
            .{ .binding = 4, .info = try s.upload(r.backend.device, stops, alignment) },
        };
        const desc = try r.set(r.shaders.set_layouts[0]);
        r.writeSet(desc, 1, &.{ try r.view(list.mask_atlas), try r.view(list.color_atlas), r.backdropView() }, &buffers, vk.VK_DESCRIPTOR_TYPE_STORAGE_BUFFER);
        return desc;
    }
    fn batchSet(r: *Renderer, b: *const VkBatch) !vk.VkDescriptorSet {
        const views = [_]vk.VkImageView{ try r.view(b.image), try r.view(b.chroma), try r.view(b.clip_mask) };
        const key = [3]u64{ @intFromPtr(views[0]), @intFromPtr(views[1]), @intFromPtr(views[2]) };
        const sets = &r.resources.slot().batch_sets;
        if (sets.get(key)) |desc| return desc;
        const desc = try r.set(r.shaders.set_layouts[2]);
        r.writeSet(desc, 0, &views, &.{}, 0);
        try sets.put(alloc, key, desc);
        return desc;
    }
    fn shaderSet(r: *Renderer, b: *const VkBatch, uniforms: []const u8) !vk.VkDescriptorSet {
        const off = b.uniform_offset;
        if (off > uniforms.len or b.uniform_len > uniforms.len - off or b.uniform_len > r.backend.props.limits.maxUniformBufferRange) return error.UniformRange;
        const buf = try r.resources.slot().upload(r.backend.device, uniforms[off..][0..b.uniform_len], @intCast(@max(256, r.backend.props.limits.minUniformBufferOffsetAlignment)));
        var views: [4]vk.VkImageView = undefined;
        for (b.shader_textures, 0..) |handle, i| views[i] = if (i == 2 and b.backdrop_index != 0) r.backdropView() else try r.view(handle);
        const desc = try r.set(r.shaders.set_layouts[1]);
        r.writeSet(desc, 1, &views, &.{.{ .binding = 0, .info = buf }}, vk.VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER);
        return desc;
    }

    fn rendering(r: *Renderer, im: *Image, w: u32, h: u32, load_op: vk.VkAttachmentLoadOp, clear: [4]f32) void {
        const d = &r.backend.device.d;
        const att = vk.VkRenderingAttachmentInfo{
            .sType = vk.VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO,
            .imageView = im.view,
            .imageLayout = res.color,
            .loadOp = load_op,
            .storeOp = vk.VK_ATTACHMENT_STORE_OP_STORE,
            .clearValue = .{ .color = .{ .float32 = clear } },
        };
        d.vkCmdBeginRendering(r.cb, &.{
            .sType = vk.VK_STRUCTURE_TYPE_RENDERING_INFO,
            .renderArea = .{ .extent = .{ .width = w, .height = h } },
            .layerCount = 1,
            .colorAttachmentCount = 1,
            .pColorAttachments = &att,
        });
        d.vkCmdSetViewport(r.cb, 0, 1, &.{ .width = @floatFromInt(im.width), .height = @floatFromInt(im.height), .maxDepth = 1 });
    }
    fn mainRendering(r: *Renderer, im: *Image, list: *const VkDrawList, desc: vk.VkDescriptorSet, mode: ClearMode) !void {
        try res.move(r.backend.target, im, res.color);
        r.rendering(im, list.width, list.height, if (mode == .clear_whole) vk.VK_ATTACHMENT_LOAD_OP_CLEAR else vk.VK_ATTACHMENT_LOAD_OP_LOAD, list.clear_rgba);
        const globals = [4]f32{ @floatFromInt(list.width), @floatFromInt(list.height), 0, 0 };
        r.backend.device.d.vkCmdPushConstants(r.cb, r.shaders.main_layout, pipes.stages, 0, 16, &globals);
        r.bind(r.shaders.main_layout, 0, desc);
    }

    fn pass(r: *Renderer, from: *Image, to: *Image, w: u32, h: u32, p: *const VkPass, pipeline: vk.VkPipeline) !void {
        const d = &r.backend.device.d;
        try res.move(r.backend.target, from, res.read);
        const desc = try r.set(r.shaders.pass_set_layout);
        r.writeSet(desc, 0, &.{from.view}, &.{}, 0);
        try res.move(r.backend.target, to, res.color);
        r.rendering(to, w, h, vk.VK_ATTACHMENT_LOAD_OP_DONT_CARE, @splat(0));
        d.vkCmdSetScissor(r.cb, 0, 1, &VkScissor.full(w, h).rect());
        d.vkCmdBindPipeline(r.cb, vk.VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline);
        r.bind(r.shaders.pass_layout, 0, desc);
        d.vkCmdPushConstants(r.cb, r.shaders.pass_layout, vk.VK_SHADER_STAGE_FRAGMENT_BIT, 0, 48, p);
        d.vkCmdDraw(r.cb, 4, 1, 0, 0);
        d.vkCmdEndRendering(r.cb);
        r.current.blur_passes += 1;
        try res.move(r.backend.target, to, res.read);
    }
    fn readBackdrop(r: *Renderer, target: *Image, bk: *const VkBackdrop) !void {
        const pair = &r.resources.backdrop;
        try r.pass(target, &pair[0], bk.width, bk.height, &bk.down, r.shaders.down_pipe);
        if (bk.has_blur != 0) {
            try r.pass(&pair[0], &pair[1], bk.width, bk.height, &bk.blur_h, r.shaders.blur_pipe);
            try r.pass(&pair[1], &pair[0], bk.width, bk.height, &bk.blur_v, r.shaders.blur_pipe);
        }
    }
    pub fn uploadImage(r: *Renderer, old: u64, width: u32, height: u32, format: u32, rect: UploadRect, bytes: []const u8, stride: usize) !u64 {
        if (r.cb == null) return error.NoFrame;
        return r.resources.uploadImage(old, width, height, format, rect, bytes, stride);
    }

    pub fn blurImage(r: *Renderer, input: u64, bk: *const VkBackdrop) !u64 {
        if (r.cb == null or !validExtent(&r.backend, bk.width, bk.height)) return error.InvalidBlur;
        const handle = try r.resources.blurOutput(bk.width, bk.height);
        if (input == handle) return error.FeedbackLoop;
        const out = try r.resources.resolve(handle);
        const im = try r.resources.resolve(input);
        if (bk.has_blur == 0) {
            try r.pass(im, out, bk.width, bk.height, &bk.down, r.shaders.down_pipe);
        } else {
            const tmp = &r.resources.blur_tmp;
            try r.resources.fitPair(tmp, bk.width, bk.height, false);
            try r.pass(im, &tmp[0], bk.width, bk.height, &bk.down, r.shaders.down_pipe);
            try r.pass(&tmp[0], &tmp[1], bk.width, bk.height, &bk.blur_h, r.shaders.blur_pipe);
            try r.pass(&tmp[1], out, bk.width, bk.height, &bk.blur_v, r.shaders.blur_pipe);
        }
        r.resources.textures.getPtr(handle).?.revision +%= 1;
        return handle;
    }

    fn drawBuilt(r: *Renderer, im: *Image, list: *const VkDrawList, areas: []const VkScissor, mode: ClearMode, foreground: bool) !void {
        if (im.width != list.width or im.height != list.height) return error.ExtentMismatch;
        if (areas.len == 0) return;
        r.drawing = im.handle;
        defer r.drawing = null;
        const backdrops = try slice(VkBackdrop, list.backdrops, list.backdrop_count);
        const batches = try slice(VkBatch, list.batches, list.batch_count);
        const uniforms = try slice(u8, list.uniform_data, list.uniform_data_len);
        var w: u32 = 0;
        var h: u32 = 0;
        for (backdrops) |bk| {
            if (!validExtent(&r.backend, bk.width, bk.height)) return error.InvalidBackdrop;
            w = @max(w, bk.width);
            h = @max(h, bk.height);
        }
        if (w != 0) {
            try r.resources.fitPair(&r.resources.backdrop, w, h, true);
            try res.move(r.backend.target, &r.resources.backdrop[0], res.read);
        }
        const scene = try r.sceneSet(list);
        const d = &r.backend.device.d;
        try r.mainRendering(im, list, scene, mode);
        var rendering_active = true;
        defer if (rendering_active) d.vkCmdEndRendering(r.cb);
        if (mode == .clear_areas) {
            const att = vk.VkClearAttachment{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .clearValue = .{ .color = .{ .float32 = list.clear_rgba } } };
            for (areas) |a| r.backend.extra.vkCmdClearAttachments(r.cb, 1, &att, 1, &.{ .rect = a.rect(), .layerCount = 1 });
        }
        const full = VkScissor.full(list.width, list.height);
        const partial = areas.len != 1 or !std.meta.eql(areas[0], full);
        var pipeline: vk.VkPipeline = null;
        var prev_set: vk.VkDescriptorSet = null;
        var prev_scissor = std.mem.zeroes(VkScissor);
        for (batches) |*b| {
            var sc = b.scissor.intersect(full);
            if (partial and !b.bounds.empty()) sc = sc.intersect(b.bounds);
            if (b.count == 0 or sc.empty()) continue;
            for (areas) |a| {
                if (!sc.intersect(a).empty()) break;
            } else continue;
            if (b.start > list.instance_count or b.count > list.instance_count - b.start) return error.InstanceRange;
            if (b.backdrop_index != 0) {
                if (foreground or b.backdrop_index > backdrops.len) return error.InvalidBackdrop;
                d.vkCmdEndRendering(r.cb);
                rendering_active = false;
                try r.readBackdrop(im, &backdrops[b.backdrop_index - 1]);
                try r.mainRendering(im, list, scene, .load_keep);
                rendering_active = true;
                pipeline = null;
                prev_set = null;
                prev_scissor = std.mem.zeroes(VkScissor);
            }
            const p = if (b.effect_id != 0) r.shaders.effects.get(b.effect_id) orelse return error.UnknownEffect else try r.shaders.get(.{
                .classes = b.classes,
                .continuous = b.flags & 1 != 0,
                .mode = if (b.flags & 2 != 0) .hole else if (b.flags & 4 != 0) .none else .over,
            });
            if (pipeline != p) {
                d.vkCmdBindPipeline(r.cb, vk.VK_PIPELINE_BIND_POINT_GRAPHICS, p);
                pipeline = p;
            }
            const batch = try r.batchSet(b);
            if (prev_set != batch) {
                r.bind(r.shaders.main_layout, 2, batch);
                prev_set = batch;
            }
            if (b.flags & 8 != 0) r.bind(r.shaders.main_layout, 1, try r.shaderSet(b, uniforms));
            for (areas) |a| {
                const hit = sc.intersect(a);
                if (hit.empty()) continue;
                if (!std.meta.eql(hit, prev_scissor)) {
                    d.vkCmdSetScissor(r.cb, 0, 1, &hit.rect());
                    prev_scissor = hit;
                }
                d.vkCmdDraw(r.cb, 4, b.count, 0, b.start);
                r.current.draw_calls += 1;
                r.current.instances += b.count;
            }
        }
    }
    pub fn drawCanvas(r: *Renderer, id: u64, list: *const VkDrawList) !u64 {
        if (r.cb == null or !validExtent(&r.backend, list.width, list.height)) return error.InvalidCanvas;
        const handle = try r.resources.canvas(id, list.width, list.height);
        const im = try r.resources.resolve(handle);
        try r.drawBuilt(im, list, &.{VkScissor.full(im.width, im.height)}, .clear_whole, false);
        try res.move(r.backend.target, im, res.read);
        r.resources.textures.getPtr(handle).?.revision +%= 1;
        return handle;
    }

    // Subtract previously covered rectangles before drawing translucent batches.
    fn dirty(r: *Renderer, boxes: []const VkScissor, full: VkScissor) ![]const VkScissor {
        r.damage.clearRetainingCapacity();
        for (boxes) |box| {
            const clipped = box.intersect(full);
            if (clipped.empty()) continue;
            const f = &r.fragments;
            f.clearRetainingCapacity();
            try f.append(alloc, clipped);
            for (r.damage.items) |existing| {
                var i = f.items.len;
                while (i > 0) {
                    i -= 1;
                    const a = f.items[i];
                    const hit = a.intersect(existing);
                    if (hit.empty()) continue;
                    _ = f.swapRemove(i);
                    const pieces = [_]VkScissor{
                        .{ .left = a.left, .right = a.right, .top = a.top, .bottom = hit.top },
                        .{ .left = a.left, .right = a.right, .top = hit.bottom, .bottom = a.bottom },
                        .{ .left = a.left, .right = hit.left, .top = hit.top, .bottom = hit.bottom },
                        .{ .left = hit.right, .right = a.right, .top = hit.top, .bottom = hit.bottom },
                    };
                    for (pieces) |piece| if (!piece.empty()) {
                        try f.append(alloc, piece);
                    };
                }
            }
            try r.damage.appendSlice(alloc, f.items);
        }
        return r.damage.items;
    }
    fn copy(r: *Renderer, from: *Image, to: *Image, boxes: []const VkScissor) !void {
        if (boxes.len == 0) return;
        try res.move(r.backend.target, from, res.src);
        try res.move(r.backend.target, to, res.dst);
        for (boxes) |a| {
            const offset = vk.VkOffset3D{ .x = a.left, .y = a.top };
            r.backend.device.d.vkCmdCopyImage(r.cb, from.handle, res.src, to.handle, res.dst, 1, &.{
                .srcSubresource = res.layers,
                .dstSubresource = res.layers,
                .srcOffset = offset,
                .dstOffset = offset,
                .extent = .{
                    .width = @intCast(a.right - a.left),
                    .height = @intCast(a.bottom - a.top),
                    .depth = 1,
                },
            });
        }
    }

    pub fn submitFrame(r: *Renderer, mode: u32, prefix: ?*const VkDrawList, suffix: ?*const VkDrawList, boxes: []const VkScissor, present: bool) !void {
        r.present_deferred = false;
        if (r.cb == null) return error.NoFrame;
        errdefer if (r.cb != null) r.abandon();
        const t = r.backend.target;
        if (present and r.backend.canvas == null) return error.NoWindow;
        const full = [1]VkScissor{VkScissor.full(t.width, t.height)};
        const areas: []const VkScissor = if (mode == 1 or mode == 3) try r.dirty(boxes, full[0]) else &full;
        const surface_image = r.resources.surfaceImage();
        const backdrop_image = &r.resources.backdrop_image;
        switch (mode) {
            0, 1 => {
                if (mode == 1 and !r.valid_surface) return error.MissingSurface;
                try r.drawBuilt(surface_image, prefix orelse return error.MissingList, areas, if (mode == 0) .clear_whole else .clear_areas, false);
                r.valid_backdrop = false;
            },
            2, 3 => {
                if (mode == 2) {
                    try r.resources.fit(backdrop_image, t.width, t.height, res.retained);
                    try r.drawBuilt(backdrop_image, prefix orelse return error.MissingList, areas, .clear_whole, false);
                } else if (!r.valid_backdrop) return error.MissingBackdrop;
                try r.copy(backdrop_image, surface_image, areas);
                if (suffix) |list| if (list.batch_count > 0) try r.drawBuilt(surface_image, list, areas, .load_keep, true);
                r.valid_backdrop = true;
            },
            else => return error.InvalidMode,
        }
        r.valid_surface = true;
        const acquired = if (present) try r.backend.acquire() else ext.VkBackend.Acquired.busy;
        if (acquired != .busy) {
            t.damaged = 0;
            t.whole = r.present_whole or acquired == .rebuilt or mode == 0 or mode == 2;
            const frame = t.frames[t.current.?];
            const visible = VkScissor.full(frame.width, frame.height);
            for (areas) |area| {
                const a = area.intersect(visible);
                if (!a.empty()) t.addDamage(.{ a.left, a.top, a.right, a.bottom });
            }
            try t.present();
            r.present_whole = false;
        } else {
            try t.send();
            r.present_whole = true;
        }
        r.cb = null;
        r.submission_id +%= 1;
        r.current.mode = mode;
        r.stats = r.current;
        r.measured = t.slot;
        r.present_deferred = present and acquired == .busy;
        if (r.present_deferred) return error.SwapchainBusy;
    }

    pub fn readback(r: *Renderer, out: []u8, stride: usize) !void {
        const t = r.backend.target;
        const row = @as(usize, t.width) * 4;
        if (r.cb != null or !r.valid_surface or stride < row or out.len < row or t.height - 1 > (out.len - row) / stride) return error.InvalidReadback;
        _ = r.gpuTime(true);
        const cb = try r.backend.commands();
        const im = r.resources.surfaceImage();
        try res.move(t, im, res.src);
        const retired = &r.resources.slot().retired_buffers;
        try retired.ensureUnusedCapacity(alloc, 1);
        var buffer = try res.Buffer.create(t.device, row * t.height, vk.VK_BUFFER_USAGE_TRANSFER_DST_BIT, false);
        // A failed submission or fence wait cannot establish host ownership.
        errdefer retired.appendAssumeCapacity(buffer);
        t.device.d.vkCmdCopyImageToBuffer(cb, im.handle, res.src, buffer.handle, 1, &.{
            .imageSubresource = res.layers,
            .imageExtent = .{ .width = t.width, .height = t.height, .depth = 1 },
        });
        const barrier = vk.VkMemoryBarrier{
            .sType = vk.VK_STRUCTURE_TYPE_MEMORY_BARRIER,
            .srcAccessMask = vk.VK_ACCESS_TRANSFER_WRITE_BIT,
            .dstAccessMask = vk.VK_ACCESS_HOST_READ_BIT,
        };
        t.device.d.vkCmdPipelineBarrier(cb, vk.VK_PIPELINE_STAGE_TRANSFER_BIT, vk.VK_PIPELINE_STAGE_HOST_BIT, 0, 1, &barrier, 0, null, 0, null);
        try t.send();
        try ext.check(t.device.d.vkWaitForFences(t.device.handle, 1, &t.slots[t.slot].fence, 1, std.math.maxInt(u64)));
        for (0..t.height) |y| @memcpy(out[y * stride ..][0..row], buffer.bytes[y * row ..][0..row]);
        buffer.destroy(t.device);
    }
};

test {
    _ = @import("vk_tests.zig");
}
