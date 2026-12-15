const std = @import("std");
pub const FrameTimer = @import("frame_timer.zig");
const builtin = @import("builtin");
const vk = @import("vulkan");
const zui = @import("zui");
const ext = @import("vk_ext.zig");
const res = @import("vk_resources.zig");
const pipes = @import("vk_shaders.zig");
const alloc = ext.alloc;
const Image = ext.Image;
pub const UploadRect = res.UploadRect;
pub const translatedClass = pipes.translatedClass;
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
    pub fn pixels(a: VkScissor) i64 {
        if (a.empty()) return 0;
        return (@as(i64, a.right) - a.left) * (@as(i64, a.bottom) - a.top);
    }
    pub fn mergeWaste(a: VkScissor, b: VkScissor, both: VkScissor) i64 {
        return both.pixels() - a.pixels() - b.pixels() + a.intersect(b).pixels();
    }
    fn large(a: VkScissor) bool {
        return !a.empty() and @as(i64, a.right - a.left) * (a.bottom - a.top) >= 20_000;
    }
    fn combine(a: VkScissor, b: VkScissor) VkScissor {
        return .{ .left = @min(a.left, b.left), .top = @min(a.top, b.top), .right = @max(a.right, b.right), .bottom = @max(a.bottom, b.bottom) };
    }
    pub fn enclosing(boxes: []const VkScissor, limit: VkScissor) VkScissor {
        var bounds = std.mem.zeroes(VkScissor);
        for (boxes) |box| {
            const clipped = box.intersect(limit);
            if (!clipped.empty()) bounds = if (bounds.empty()) clipped else bounds.combine(clipped);
        }
        return bounds;
    }
    // hit is the nonempty intersection to remove. The strips are disjoint.
    pub fn outside(a: VkScissor, hit: VkScissor) [4]VkScissor {
        return .{
            .{ .left = a.left, .right = a.right, .top = a.top, .bottom = hit.top },
            .{ .left = a.left, .right = a.right, .top = hit.bottom, .bottom = a.bottom },
            .{ .left = a.left, .right = hit.left, .top = hit.top, .bottom = hit.bottom },
            .{ .left = hit.right, .right = a.right, .top = hit.top, .bottom = hit.bottom },
        };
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
pub fn backdropSig(bk: *const VkBackdrop) u64 {
    const key = struct {
        width: u32,
        height: u32,
        has_blur: u32,
        origin: [2]i32,
        limit: [2]i32,
        down: i32,
        radius: i32,
        sigma_bits: u32,
    }{
        .width = bk.width,
        .height = bk.height,
        .has_blur = bk.has_blur,
        .origin = bk.down.origin,
        .limit = bk.down.limit,
        .down = bk.down.down,
        .radius = bk.blur_h.radius,
        .sigma_bits = @bitCast(bk.blur_h.sigma),
    };
    return std.hash.Wyhash.hash(0xb4c4d209, std.mem.asBytes(&key));
}
// Work backwards from the changed output texels. The vertical pass reads
// neighbouring rows, and the horizontal pass reads neighbouring columns.
// Keep the original viewport, texel phase and clamp limits for all passes.
pub const SampleRegion = struct {
    input: VkScissor,
    down: VkScissor,
    horizontal: VkScissor,
    output: VkScissor,

    pub fn compute(bk: *const VkBackdrop, changed: ?VkScissor) SampleRegion {
        const full = VkScissor.full(bk.width, bk.height);
        const src = VkScissor{ .left = bk.down.origin[0], .top = bk.down.origin[1], .right = bk.down.limit[0] + 1, .bottom = bk.down.limit[1] + 1 };
        const whole = SampleRegion{ .input = src, .down = full, .horizontal = full, .output = full };
        const box = (changed orelse return whole).intersect(src);
        const d = bk.down.down;
        if (box.empty() or d <= 0) return whole;
        const radius = bk.blur_h.radius + 1;
        const output = full.intersect(.{
            .left = @divFloor(box.left - src.left, d) - radius - 1,
            .top = @divFloor(box.top - src.top, d) - radius - 1,
            .right = @divFloor(box.right - src.left + d - 1, d) + radius + 1,
            .bottom = @divFloor(box.bottom - src.top + d - 1, d) + radius + 1,
        });
        const horizontal = full.intersect(.{ .left = output.left, .top = output.top - radius, .right = output.right, .bottom = output.bottom + radius });
        const down = full.intersect(.{ .left = horizontal.left - radius, .top = horizontal.top, .right = horizontal.right + radius, .bottom = horizontal.bottom });
        const input = src.intersect(.{ .left = src.left + (down.left - 1) * d, .top = src.top + (down.top - 1) * d, .right = src.left + (down.right + 1) * d, .bottom = src.top + (down.bottom + 1) * d });
        return .{ .input = input, .down = down, .horizontal = horizontal, .output = output };
    }
};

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

const ClearMode = enum { clear_whole, clear_areas, load_keep, sample_input, direct };
const Buf = struct { binding: u32, info: vk.VkDescriptorBufferInfo };
const FusedBlurPush = extern struct {
    origin: [2]i32,
    src_limit: [2]i32,
    dst_limit: [2]i32,
    out_origin: [2]i32,
    out_end: [2]i32,
    down: i32,
    radius: i32,
    sigma: f32,
    pad0: i32 = 0,
};
comptime {
    if (@sizeOf(FusedBlurPush) != 56) @compileError("unexpected FusedBlurPush size");
}
pub fn slice(comptime T: type, ptr: ?[*]const T, n: usize) ![]const T {
    if (n == 0) return &.{};
    return (ptr orelse return error.NullData)[0..n];
}

pub const retained_sample: u32 = 16;
pub const uniform_sample: u32 = 32;
pub const partial_sample: u32 = 64;
pub const fast_ui_batch: u32 = 128;
pub const fast_grad_batch: u32 = 256;
pub const fast_shadow_batch: u32 = 512;

fn sampleRegion(bk: *const VkBackdrop, b: *const VkBatch) SampleRegion {
    if (b.flags & partial_sample == 0) return SampleRegion.compute(bk, null);
    const rect: [4]i32 = @bitCast(b.shader_textures[2..4].*);
    return SampleRegion.compute(bk, .{ .left = rect[0], .top = rect[1], .right = rect[2], .bottom = rect[3] });
}
pub const Renderer = struct {
    const PresentImage = struct {
        rects: [8]VkScissor = undefined,
        count: u8 = 0,
        full: bool = true,

        fn add(state: *PresentImage, box: VkScissor) void {
            if (state.full or box.empty()) return;
            var merged = box;
            var best: usize = 0;
            var cost: i64 = std.math.maxInt(i64);
            var i: usize = 0;
            while (i < state.count) {
                const other = state.rects[i];
                const both = merged.combine(other);
                const extra = merged.mergeWaste(other, both);
                const apart = merged.left > other.right +| 16 or other.left > merged.right +| 16 or
                    merged.top > other.bottom +| 16 or other.top > merged.bottom +| 16;
                if (apart or extra > @max(512, @divTrunc(both.pixels(), 10))) {
                    if (extra < cost) {
                        cost = extra;
                        best = i;
                    }
                    i += 1;
                    continue;
                }
                merged = both;
                state.count -= 1;
                state.rects[i] = state.rects[state.count];
                cost = std.math.maxInt(i64);
                i = 0;
            }
            if (state.count == state.rects.len) {
                // Keep widely separated indicators separate from the chat.
                // Only expand one region when this image has missed many frames.
                var all = merged;
                for (state.rects) |rect| all = all.combine(rect);
                if (all.large()) {
                    state.rects[best] = merged.combine(state.rects[best]);
                } else {
                    state.rects[0] = all;
                    state.count = 1;
                }
                return;
            }
            state.rects[state.count] = merged;
            state.count += 1;
        }

        // Clip the same list for the transfer and the presentation engine.
        pub fn copyTo(state: *const PresentImage, r: *Renderer, im: *Image, shown: *[8]vk.VkRectLayerKHR) ![]const vk.VkRectLayerKHR {
            std.debug.assert(!state.full);
            const surface = r.resources.surfaceImage();
            const visible = VkScissor.full(@min(surface.width, im.width), @min(surface.height, im.height));
            var boxes: [8]VkScissor = undefined;
            var n: usize = 0;
            for (state.rects[0..state.count]) |box| {
                const clipped = box.intersect(visible);
                if (clipped.empty()) continue;
                boxes[n] = clipped;
                const rect = clipped.rect();
                shown[n] = .{ .offset = rect.offset, .extent = rect.extent, .layer = 0 };
                n += 1;
            }
            // A window image may accumulate partially overlapping bands from
            // several frames. Transfer each destination pixel just once.
            const unique = try r.disjoint(&r.present_damage, boxes[0..n], visible, &.{});
            try r.copy(surface, im, unique);
            return shown[0..n];
        }
    };
    const Sample = struct { key: ?u64 = null, backdrop_sig: u64 = 0, is_uniform: bool = false, last_frame: u64 = 0, image: Image = .{} };
    samples: std.ArrayList(Sample) = .empty,
    backend: ext.VkBackend,
    shaders: pipes.Shaders,
    resources: res.Resources,
    cb: vk.VkCommandBuffer = null,
    drawing: vk.VkImage = null,
    valid_surface: bool = false,
    valid_backdrop: bool = false,
    present_whole: bool = true,
    present_deferred: bool = false,
    // Desktop-only opt-in. Offscreen users retain synchronous readback.
    direct_window: bool = false,
    pending_surface: [24]VkScissor = undefined,
    pending_count: usize = 0,
    submission_id: u64 = 0,
    queue_submissions: u64 = 0,
    deferred_gpu_ns: u64 = 0,
    // Each image accumulates changes until it is acquired again.
    present_images: [16]PresentImage = @splat(.{}),
    measured: ?usize = null,
    stats: FrameStats,
    current: FrameStats,
    damage: std.ArrayList(VkScissor) = .empty,
    present_damage: std.ArrayList(VkScissor) = .empty,
    fragments: std.ArrayList(VkScissor) = .empty,
    copy_regions: std.ArrayList(vk.VkImageCopy) = .empty,

    pub fn open(surface: ?zui.Surface, w: u32, h: u32, scale: f32) !*Renderer {
        return openWithCache(surface, w, h, scale, null);
    }
    pub fn openWithCache(surface: ?zui.Surface, w: u32, h: u32, scale: f32, cache_bytes: ?[]const u8) !*Renderer {
        var backend = try ext.VkBackend.open(surface, w, h, scale);
        errdefer backend.close();
        if (!validExtent(&backend, w, h)) return error.InvalidExtent;
        var shaders = try pipes.Shaders.init(backend.device, backend.extra, cache_bytes);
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
                .no_cdm = backend.no_cdm,
                .host_copy = backend.host_copy,
                .transition_layout = backend.extra.vkTransitionImageLayoutEXT,
                .copy_memory_to_image = backend.extra.vkCopyMemoryToImageEXT,
            },
            .stats = stats,
            .current = stats,
        };
        return r;
    }
    pub fn savePipelineCache(r: *Renderer, a: std.mem.Allocator, io: std.Io, dir: []const u8) void {
        if (!r.shaders.cache_dirty or dir.len == 0) return;
        const bytes = r.shaders.exportCache(a) catch return;
        defer if (bytes.len > 0) a.free(bytes);
        if (bytes.len == 0) return;
        const tmp_path = std.fs.path.join(a, &.{ dir, "vk-pipeline-cache.bin.tmp" }) catch return;
        defer a.free(tmp_path);
        const dst_path = std.fs.path.join(a, &.{ dir, "vk-pipeline-cache.bin" }) catch return;
        defer a.free(dst_path);
        std.Io.Dir.cwd().createDirPath(io, dir) catch return;
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp_path, .data = bytes }) catch return;
        std.Io.Dir.cwd().rename(tmp_path, std.Io.Dir.cwd(), dst_path, io) catch {
            std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
            return;
        };
        r.shaders.cache_dirty = false;
    }
    /// Pre-compile the transformed glass & UI shader pipelines used by popovers
    /// and modals during post-Frame-1 warmup so the first popover animation
    /// never stalls on MoltenVK/driver PSO creation.
    pub fn prewarmOverlayPipelines(r: *Renderer) void {
        r.shaders.register(1, 1, &.{}) catch {};
        _ = r.shaders.getFastEffect(1) catch {};
        _ = r.shaders.getEffect(1, false, true) catch {};
        for ([_]u32{ 1, 1 | 4, 1 | 8, 1 | 16, 1 | 32 }) |classes| {
            _ = r.shaders.get(.{ .classes = classes, .continuous = false, .mode = .over }) catch {};
        }
    }
    pub fn close(r: *Renderer) void {
        r.backend.settle();
        _ = r.backend.device.d.vkDeviceWaitIdle(r.backend.device.handle);
        for (r.samples.items) |*sample| sample.image.destroy(r.backend.device);
        r.samples.deinit(alloc);
        r.resources.deinit();
        r.shaders.deinit();
        r.backend.close();
        r.damage.deinit(alloc);
        r.present_damage.deinit(alloc);
        r.fragments.deinit(alloc);
        r.copy_regions.deinit(alloc);
        alloc.destroy(r);
    }
    fn validExtent(b: *const ext.VkBackend, w: u32, h: u32) bool {
        const lim = b.props.limits;
        return w > 0 and h > 0 and w <= @min(lim.maxImageDimension2D, lim.maxFramebufferWidth) and h <= @min(lim.maxImageDimension2D, lim.maxFramebufferHeight);
    }
    pub fn resize(r: *Renderer, w: u32, h: u32, scale: f32) !void {
        if (!validExtent(&r.backend, w, h)) return error.InvalidResize;
        if (r.cb != null or r.backend.target.recording) r.abandon();
        r.present_deferred = false;
        if (w != r.backend.target.width or h != r.backend.target.height) r.invalidate();
        if (r.backend.canvas) |c| c.resize(.{ .width = w, .height = h, .scale = scale }) else r.backend.target.resize(w, h);
    }
    pub fn reserveSamples(r: *Renderer, count: usize) !void {
        if (r.samples.items.len >= count) return;
        const old = r.samples.items.len;
        try r.samples.resize(alloc, count);
        @memset(r.samples.items[old..], .{});
    }
    pub fn touchSample(r: *Renderer, index: usize) void {
        if (index < r.samples.items.len) r.samples.items[index].last_frame = r.resources.frame;
    }
    pub fn hasScrollLayer(r: *const Renderer) bool {
        return r.resources.hasScrollLayer();
    }
    pub fn hasBackdropImage(r: *const Renderer) bool {
        return r.resources.backdrop_image.handle != null;
    }
    pub fn hasTransientMemory(r: *const Renderer) bool {
        if (r.resources.hasTransientMemory()) return true;
        if (r.resources.backdrop_image.handle != null) return true;
        for (r.samples.items) |sample| {
            if (sample.image.handle != null and r.resources.frame -| sample.last_frame > 30) return true;
        }
        return false;
    }
    /// Release the full-window frozen backdrop image when the UI goes idle.
    /// `Scene.render` detects `!r.hasBackdropImage()` and re-captures cleanly on the next frame.
    pub fn releaseIdleBackdrop(r: *Renderer) void {
        if (r.cb != null or r.backend.target.recording) return;
        if (r.resources.backdrop_image.handle == null) return;
        const gpu_idle = r.backend.trim();
        r.resources.releaseBackdropImage(gpu_idle) catch {};
        r.valid_backdrop = false;
    }
    /// Reclaim idle transient GPU targets without stalling in-flight GPU work.
    pub fn trimIdle(r: *Renderer, max_idle: u64, force_scratch: bool) void {
        if (r.cb != null or r.backend.target.recording) return;
        const gpu_idle = r.backend.trim();
        const d = r.backend.device;
        if (!r.valid_backdrop and r.resources.backdrop_image.handle != null) {
            r.resources.releaseBackdropImage(gpu_idle) catch {};
        }
        for (r.samples.items) |*sample| {
            if (sample.image.handle == null) continue;
            if (r.resources.frame -| sample.last_frame > max_idle) {
                sample.key = null;
                sample.backdrop_sig = 0;
                sample.is_uniform = false;
                if (gpu_idle) {
                    sample.image.destroy(d);
                } else {
                    const retired = &r.resources.slot().retired_images;
                    retired.append(alloc, sample.image) catch continue;
                    sample.image = .{};
                }
            }
        }
        r.resources.trimTransient(max_idle, force_scratch, false, gpu_idle) catch {};
    }
    /// Mark the window surface invalidated (e.g. after display hot-unplug,
    /// screen switch, or wake) so the next frame abandons any pending recording
    /// and cleanly recreates the swapchain/surface.
    pub fn markSurfaceInvalidated(r: *Renderer) void {
        if (r.cb != null or r.backend.target.recording) r.abandon();
        r.present_deferred = false;
        r.present_whole = true;
        r.backend.markSurfaceLost();
    }
    /// Reclaim all recreatable GPU surfaces when the window is hidden, minimized,
    /// occluded, or screen-locked. Caller-owned `.texture` handles stay alive.
    pub fn reclaimBackground(r: *Renderer) void {
        if (r.cb != null or r.backend.target.recording) r.abandon();
        r.present_deferred = false;
        const idle = r.backend.settleBounded(500 * std.time.ns_per_ms);
        if (!idle) {
            // Never destroy GPU resources still referenced by an in-flight frame
            // (or hang the UI thread forever on a wedged display fence).
            r.invalidate();
            r.backend.markSurfaceLost();
            return;
        }
        _ = r.backend.trim();
        const d = r.backend.device;
        r.resources.backdrop_image.destroy(d);
        r.resources.surfaceImage().destroy(d);
        for (r.samples.items) |*sample| {
            sample.image.destroy(d);
            sample.key = null;
            sample.backdrop_sig = 0;
            sample.is_uniform = false;
        }
        r.resources.trimTransient(0, true, true, true) catch {};
        r.backend.destroySwapchain();
        r.invalidate();
        r.backend.target.stale = true;
    }
    fn invalidate(r: *Renderer) void {
        for (r.samples.items) |*sample| {
            sample.key = null;
            sample.backdrop_sig = 0;
            sample.is_uniform = false;
        }
        r.present_images = @splat(.{});
        r.pending_count = 0;
        r.valid_surface = false;
        r.valid_backdrop = false;
        r.present_whole = true;
    }

    pub fn gpuTime(r: *Renderer, wait: bool) u64 {
        if (r.measured) |idx| {
            const t = r.backend.target;
            const s = &t.slots[idx];
            const timeout: u64 = if (!wait) 0 else if (r.backend.has_window) 2 * std.time.ns_per_s else std.math.maxInt(u64);
            if (s.pending and t.device.d.vkWaitForFences(t.device.handle, 1, &s.fence, 1, timeout) != vk.VK_SUCCESS) return 0;
            r.stats.gpu_ns = (r.backend.time(idx, wait) orelse return 0) + r.deferred_gpu_ns;
            r.deferred_gpu_ns = 0;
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
        r.copy_regions.clearRetainingCapacity();
        r.current = std.mem.zeroes(FrameStats);
        r.current.adapter_name = r.stats.adapter_name;
    }
    // Submit already recorded uploads and layout transitions on failure. The
    // next whole/miss reconstructs retained contents after an incomplete draw.
    pub fn abandon(r: *Renderer) void {
        r.invalidate();
        r.backend.send() catch {};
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

    fn sceneBuffers(r: *Renderer, list: *const VkDrawList) ![2]Buf {
        const limits = r.backend.props.limits;
        const instances = try slice(u8, list.instances, @as(usize, list.instance_count) * @sizeOf(Instance));
        const stops = std.mem.sliceAsBytes(try slice(f32, list.stops, list.stop_float_count));
        if (@max(instances.len, stops.len) > limits.maxStorageBufferRange) return error.StorageRange;
        const s = r.resources.slot();
        const alignment: usize = @intCast(limits.minStorageBufferOffsetAlignment);
        return .{
            .{ .binding = 0, .info = try s.upload(r.backend.device, instances, alignment) },
            .{ .binding = 4, .info = try s.upload(r.backend.device, stops, alignment) },
        };
    }
    fn sceneSet(r: *Renderer, list: *const VkDrawList, buffers: *const [2]Buf, view_handle: vk.VkImageView) !vk.VkDescriptorSet {
        const views = [_]vk.VkImageView{ try r.view(list.mask_atlas), try r.view(list.color_atlas), view_handle };
        const key = [9]u64{
            @intFromPtr(buffers[0].info.buffer), buffers[0].info.offset, buffers[0].info.range,
            @intFromPtr(buffers[1].info.buffer), buffers[1].info.offset, buffers[1].info.range,
            @intFromPtr(views[0]),               @intFromPtr(views[1]),  @intFromPtr(view_handle),
        };
        const sets = &r.resources.slot().scene_sets;
        if (sets.get(key)) |desc| return desc;
        const desc = try r.set(r.shaders.set_layouts[0]);
        r.writeSet(desc, 1, &views, buffers, vk.VK_DESCRIPTOR_TYPE_STORAGE_BUFFER);
        try sets.put(alloc, key, desc);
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

    fn passSet(r: *Renderer, im_view: vk.VkImageView) !vk.VkDescriptorSet {
        const key: u64 = @intFromPtr(im_view);
        const sets = &r.resources.slot().pass_sets;
        if (sets.get(key)) |desc| return desc;
        const desc = try r.set(r.shaders.pass_set_layout);
        r.writeSet(desc, 0, &.{im_view}, &.{}, 0);
        try sets.put(alloc, key, desc);
        return desc;
    }

    fn computeSet(r: *Renderer, src_view: vk.VkImageView, dst_view: vk.VkImageView) !vk.VkDescriptorSet {
        const key = [2]u64{ @intFromPtr(src_view), @intFromPtr(dst_view) };
        const sets = &r.resources.slot().compute_sets;
        if (sets.get(key)) |desc| return desc;
        const desc = try r.set(r.shaders.compute_set_layout);
        var images = [2]vk.VkDescriptorImageInfo{
            .{ .imageView = src_view, .imageLayout = res.read },
            .{ .imageView = dst_view, .imageLayout = res.general },
        };
        var writes = [2]vk.VkWriteDescriptorSet{
            .{
                .sType = vk.VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
                .dstSet = desc,
                .dstBinding = 0,
                .descriptorCount = 1,
                .descriptorType = vk.VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
                .pImageInfo = &images[0],
            },
            .{
                .sType = vk.VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
                .dstSet = desc,
                .dstBinding = 1,
                .descriptorCount = 1,
                .descriptorType = vk.VK_DESCRIPTOR_TYPE_STORAGE_IMAGE,
                .pImageInfo = &images[1],
            },
        };
        const d = r.backend.device;
        d.d.vkUpdateDescriptorSets(d.handle, 2, &writes, 0, null);
        try sets.put(alloc, key, desc);
        return desc;
    }

    fn renderingView(r: *Renderer, im_view: vk.VkImageView, width: u32, height: u32, area: VkScissor, load_op: vk.VkAttachmentLoadOp, clear: [4]f32) void {
        const d = &r.backend.device.d;
        const att = vk.VkRenderingAttachmentInfo{
            .sType = vk.VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO,
            .imageView = im_view,
            .imageLayout = res.color,
            .loadOp = load_op,
            .storeOp = vk.VK_ATTACHMENT_STORE_OP_STORE,
            .clearValue = .{ .color = .{ .float32 = clear } },
        };
        d.vkCmdBeginRendering(r.cb, &.{
            .sType = vk.VK_STRUCTURE_TYPE_RENDERING_INFO,
            .renderArea = area.rect(),
            .layerCount = 1,
            .colorAttachmentCount = 1,
            .pColorAttachments = &att,
        });
        d.vkCmdSetViewport(r.cb, 0, 1, &.{ .width = @floatFromInt(width), .height = @floatFromInt(height), .maxDepth = 1 });
    }
    fn rendering(r: *Renderer, im: *Image, area: VkScissor, load_op: vk.VkAttachmentLoadOp, clear: [4]f32) void {
        r.renderingView(im.view, im.width, im.height, area, load_op, clear);
    }
    fn mainRendering(r: *Renderer, im: *Image, list: *const VkDrawList, desc: vk.VkDescriptorSet, area: VkScissor, clear: bool, restore: []const VkScissor, skip_restore_inside: ?VkScissor) !void {
        const d = &r.backend.device.d;
        var source: vk.VkDescriptorSet = null;
        var blit: vk.VkPipeline = null;
        if (restore.len != 0) {
            blit = try r.shaders.getPass(.blit);
            const saved = &r.resources.backdrop_image;
            try res.move(r.backend.target, saved, res.read);
            source = try r.passSet(saved.view);
        }
        try res.move(r.backend.target, im, res.color);
        // When a single non-blended 1:1 restore covers the entire render area
        // (e.g. scrolling the chat column), skip loading previous VRAM contents.
        const full_restore = restore.len == 1 and skip_restore_inside == null and std.meta.eql(restore[0], area);
        const load_op: vk.VkAttachmentLoadOp = if (clear)
            vk.VK_ATTACHMENT_LOAD_OP_CLEAR
        else if (full_restore)
            vk.VK_ATTACHMENT_LOAD_OP_DONT_CARE
        else
            vk.VK_ATTACHMENT_LOAD_OP_LOAD;
        r.rendering(im, area, load_op, list.clear_rgba);
        // Restore the dirty pixels as the first layer of this render pass
        // using the loop-free 1:1 blit shader with blending off.
        if (restore.len != 0) {
            d.vkCmdBindPipeline(r.cb, vk.VK_PIPELINE_BIND_POINT_GRAPHICS, blit);
            r.bind(r.shaders.pass_layout, 0, source);
            for (restore) |box| {
                const clipped = box.intersect(area);
                if (clipped.empty()) continue;
                if (skip_restore_inside) |occluder| {
                    const hit = clipped.intersect(occluder);
                    if (std.meta.eql(hit, clipped)) continue;
                    if (hit.large()) {
                        for (clipped.outside(hit)) |strip| {
                            if (!strip.empty()) {
                                d.vkCmdSetScissor(r.cb, 0, 1, &strip.rect());
                                d.vkCmdDraw(r.cb, 4, 1, 0, 0);
                                r.current.draw_calls += 1;
                            }
                        }
                        continue;
                    }
                }
                d.vkCmdSetScissor(r.cb, 0, 1, &clipped.rect());
                d.vkCmdDraw(r.cb, 4, 1, 0, 0);
                r.current.draw_calls += 1;
            }
        }
        const globals = [4]f32{ @floatFromInt(list.width), @floatFromInt(list.height), 0, 0 };
        d.vkCmdPushConstants(r.cb, r.shaders.main_layout, pipes.stages, 0, 16, &globals);
        r.bind(r.shaders.main_layout, 0, desc);
    }

    fn canUseFusedBlur(bk: *const VkBackdrop) bool {
        return bk.has_blur != 0 and
            bk.blur_h.radius > 0 and bk.blur_h.radius <= 12 and
            bk.blur_h.sigma > 0 and
            bk.blur_h.radius == bk.blur_v.radius and
            bk.blur_h.sigma == bk.blur_v.sigma and
            bk.down.mode == 0 and bk.blur_h.mode == 0 and bk.blur_v.mode == 0 and
            bk.down.shift[0] == 0 and bk.down.shift[1] == 0 and
            bk.down.down >= 1;
    }

    /// Single-pass Compute Shader fusing downsample + separable H/V Gaussian blur in LDS.
    /// Zero intermediate VRAM textures, zero exp()/fdiv in loops, 1 dispatch instead of 3 passes.
    fn fusedBlur(r: *Renderer, from: *Image, to: *Image, bk: *const VkBackdrop, out_area: VkScissor) !void {
        if (out_area.empty()) return;
        const d = &r.backend.device.d;
        try res.move(r.backend.target, from, res.read);
        try res.move(r.backend.target, to, res.general);
        const desc = try r.computeSet(from.view, to.view);
        d.vkCmdBindPipeline(r.cb, vk.VK_PIPELINE_BIND_POINT_COMPUTE, try r.shaders.getPass(.blur_fused));
        d.vkCmdBindDescriptorSets(r.cb, vk.VK_PIPELINE_BIND_POINT_COMPUTE, r.shaders.compute_layout, 0, 1, &desc, 0, null);
        const push = FusedBlurPush{
            .origin = bk.down.origin,
            .src_limit = bk.down.limit,
            .dst_limit = bk.blur_h.limit,
            .out_origin = .{ out_area.left, out_area.top },
            .out_end = .{ out_area.right, out_area.bottom },
            .down = bk.down.down,
            .radius = bk.blur_h.radius,
            .sigma = bk.blur_h.sigma,
        };
        d.vkCmdPushConstants(r.cb, r.shaders.compute_layout, vk.VK_SHADER_STAGE_COMPUTE_BIT, 0, @sizeOf(FusedBlurPush), &push);
        const out_w: u32 = @intCast(out_area.right - out_area.left);
        const out_h: u32 = @intCast(out_area.bottom - out_area.top);
        r.backend.extra.vkCmdDispatch(r.cb, (out_w + 15) / 16, (out_h + 7) / 8, 1);
        r.current.blur_passes += 1;
        try res.move(r.backend.target, to, res.read);
    }

    fn pass(r: *Renderer, from: *Image, to: *Image, w: u32, h: u32, p: *const VkPass, pipeline: vk.VkPipeline) !void {
        try r.passRegion(from, to, VkScissor.full(w, h), p, pipeline);
    }
    fn passRegion(r: *Renderer, from: *Image, to: *Image, area: VkScissor, p: *const VkPass, pipeline: vk.VkPipeline) !void {
        return r.passRegionLoad(from, to, area, p, pipeline, false);
    }
    fn passRegionLoad(r: *Renderer, from: *Image, to: *Image, area: VkScissor, p: *const VkPass, pipeline: vk.VkPipeline, preserve_outside: bool) !void {
        const d = &r.backend.device.d;
        try res.move(r.backend.target, from, res.read);
        const desc = try r.passSet(from.view);
        try res.move(r.backend.target, to, res.color);
        const partial_dst = preserve_outside and !std.meta.eql(area, VkScissor.full(to.width, to.height));
        r.rendering(to, area, if (partial_dst) vk.VK_ATTACHMENT_LOAD_OP_LOAD else vk.VK_ATTACHMENT_LOAD_OP_DONT_CARE, @splat(0));
        d.vkCmdSetScissor(r.cb, 0, 1, &area.rect());
        d.vkCmdBindPipeline(r.cb, vk.VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline);
        r.bind(r.shaders.pass_layout, 0, desc);
        d.vkCmdPushConstants(r.cb, r.shaders.pass_layout, vk.VK_SHADER_STAGE_FRAGMENT_BIT, 0, 48, p);
        d.vkCmdDraw(r.cb, 4, 1, 0, 0);
        d.vkCmdEndRendering(r.cb);
        r.current.blur_passes += 1;
        try res.move(r.backend.target, to, res.read);
    }
    fn canUseFusedDirect(bk: *const VkBackdrop) bool {
        return bk.down.down <= 2 and bk.blur_h.radius <= 8 and canUseFusedBlur(bk);
    }

    fn fusedBlurHV(r: *Renderer, from: *Image, to: *Image, bk: *const VkBackdrop, out_area: VkScissor) !void {
        if (out_area.empty()) return;
        const d = &r.backend.device.d;
        try res.move(r.backend.target, from, res.read);
        try res.move(r.backend.target, to, res.general);
        const desc = try r.computeSet(from.view, to.view);
        d.vkCmdBindPipeline(r.cb, vk.VK_PIPELINE_BIND_POINT_COMPUTE, try r.shaders.getPass(.blur_fused));
        d.vkCmdBindDescriptorSets(r.cb, vk.VK_PIPELINE_BIND_POINT_COMPUTE, r.shaders.compute_layout, 0, 1, &desc, 0, null);
        const push = FusedBlurPush{
            .origin = .{ 0, 0 },
            .src_limit = bk.blur_h.limit,
            .dst_limit = bk.blur_h.limit,
            .out_origin = .{ out_area.left, out_area.top },
            .out_end = .{ out_area.right, out_area.bottom },
            .down = 1,
            .radius = bk.blur_h.radius,
            .sigma = bk.blur_h.sigma,
        };
        d.vkCmdPushConstants(r.cb, r.shaders.compute_layout, vk.VK_SHADER_STAGE_COMPUTE_BIT, 0, @sizeOf(FusedBlurPush), &push);
        const out_w: u32 = @intCast(out_area.right - out_area.left);
        const out_h: u32 = @intCast(out_area.bottom - out_area.top);
        r.backend.extra.vkCmdDispatch(r.cb, (out_w + 15) / 16, (out_h + 7) / 8, 1);
        r.current.blur_passes += 1;
        try res.move(r.backend.target, to, res.read);
    }

    fn downCompute(r: *Renderer, from: *Image, to: *Image, bk: *const VkBackdrop, out_area: VkScissor) !void {
        if (out_area.empty()) return;
        const d = &r.backend.device.d;
        try res.move(r.backend.target, from, res.read);
        try res.move(r.backend.target, to, res.general);
        const desc = try r.computeSet(from.view, to.view);
        d.vkCmdBindPipeline(r.cb, vk.VK_PIPELINE_BIND_POINT_COMPUTE, try r.shaders.getPass(.down_comp));
        d.vkCmdBindDescriptorSets(r.cb, vk.VK_PIPELINE_BIND_POINT_COMPUTE, r.shaders.compute_layout, 0, 1, &desc, 0, null);
        const push = FusedBlurPush{
            .origin = bk.down.origin,
            .src_limit = bk.down.limit,
            .dst_limit = bk.blur_h.limit,
            .out_origin = .{ out_area.left, out_area.top },
            .out_end = .{ out_area.right, out_area.bottom },
            .down = bk.down.down,
            .radius = 0,
            .sigma = 0,
        };
        d.vkCmdPushConstants(r.cb, r.shaders.compute_layout, vk.VK_SHADER_STAGE_COMPUTE_BIT, 0, @sizeOf(FusedBlurPush), &push);
        const out_w: u32 = @intCast(out_area.right - out_area.left);
        const out_h: u32 = @intCast(out_area.bottom - out_area.top);
        r.backend.extra.vkCmdDispatch(r.cb, (out_w + 15) / 16, (out_h + 7) / 8, 1);
        r.current.blur_passes += 1;
        try res.move(r.backend.target, to, res.read);
    }

    fn readBackdrop(r: *Renderer, target: *Image, bk: *const VkBackdrop) !void {
        const pair = &r.resources.backdrop;
        r.resources.backdrop_frame = r.resources.frame;
        if (!r.backend.no_cdm and canUseFusedDirect(bk)) {
            try r.resources.fitFormat(&pair[0], bk.width, bk.height, res.rgba, r.resources.attachmentUsage());
            try r.fusedBlur(target, &pair[0], bk, VkScissor.full(bk.width, bk.height));
            return;
        }
        try r.resources.fitPair(pair, bk.width, bk.height, false);
        if (!r.backend.no_cdm and canUseFusedBlur(bk)) {
            const full_bk = VkScissor.full(bk.width, bk.height);
            try r.downCompute(target, &pair[1], bk, full_bk);
            try r.fusedBlurHV(&pair[1], &pair[0], bk, full_bk);
            return;
        }
        try r.pass(target, &pair[0], bk.width, bk.height, &bk.down, try r.shaders.getPass(.down));
        if (bk.has_blur != 0) {
            try r.pass(&pair[0], &pair[1], bk.width, bk.height, &bk.blur_h, try r.shaders.getPass(.blur));
            try r.pass(&pair[1], &pair[0], bk.width, bk.height, &bk.blur_v, try r.shaders.getPass(.blur));
        }
    }
    fn retainedSample(r: *Renderer, b: *const VkBatch) ?*Sample {
        if (b.flags & retained_sample == 0 or b.shader_textures[0] >= r.samples.items.len) return null;
        return &r.samples.items[b.shader_textures[0]];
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
            try r.pass(im, out, bk.width, bk.height, &bk.down, try r.shaders.getPass(.down));
        } else if (!r.backend.no_cdm and canUseFusedDirect(bk)) {
            try r.fusedBlur(im, out, bk, VkScissor.full(bk.width, bk.height));
        } else if (!r.backend.no_cdm and canUseFusedBlur(bk)) {
            const tmp = &r.resources.blur_tmp;
            r.resources.blur_tmp_frame = r.resources.frame;
            try r.resources.fitSingleStorage(&tmp[0], bk.width, bk.height, false);
            const full_bk = VkScissor.full(bk.width, bk.height);
            try r.downCompute(im, &tmp[0], bk, full_bk);
            try r.fusedBlurHV(&tmp[0], out, bk, full_bk);
        } else {
            const tmp = &r.resources.blur_tmp;
            r.resources.blur_tmp_frame = r.resources.frame;
            try r.resources.fitPair(tmp, bk.width, bk.height, false);
            try r.pass(im, &tmp[0], bk.width, bk.height, &bk.down, try r.shaders.getPass(.down));
            try r.pass(&tmp[0], &tmp[1], bk.width, bk.height, &bk.blur_h, try r.shaders.getPass(.blur));
            try r.pass(&tmp[1], out, bk.width, bk.height, &bk.blur_v, try r.shaders.getPass(.blur));
        }
        r.resources.textures.getPtr(handle).?.revision +%= 1;
        return handle;
    }

    fn instanceTransparentCenter(i: *align(1) const Instance, shadow: bool) ?VkScissor {
        if (i.transform0[3] != 0) return null;
        if (shadow) {
            if (i.params[0] != 1 or i.params[1] != 0) return null;
        } else {
            // Unfilled solid, dashed (params[1]=1), or Oklab conic (params[1]=2, params[2]=6) borders.
            const conic = i.params[1] == 2 and i.params[2] == 6;
            const plain_or_dashed = (i.params[1] == 0 or i.params[1] == 1) and i.params[2] == 0;
            if (i.params[0] != 0 or i.color[3] != 0 or (!plain_or_dashed and !conic)) return null;
        }
        const q = if (shadow) i.uv else i.rect;
        var radius: f32 = 0;
        var width: f32 = 0;
        for (0..4) |j| {
            radius = @max(radius, @abs(i.inner[j]), @abs(i.radii[j]));
            if (!shadow) width = @max(width, @abs(i.uv[j]));
        }
        const pad = width + radius + 2;
        if (q[2] <= 2 * pad or q[3] <= 2 * pad) return null;
        return .{
            .left = @intFromFloat(@ceil(q[0] + pad)),
            .top = @intFromFloat(@ceil(q[1] + pad)),
            .right = @intFromFloat(@floor(q[0] + q[2] - pad)),
            .bottom = @intFromFloat(@floor(q[1] + q[3] - pad)),
        };
    }

    // The cutout of an outer shadow, and the unfilled center of an outline (including
    // stacked concentric conic marquee rings), contribute zero under source-over.
    fn transparentCenter(list: *const VkDrawList, b: *const VkBatch) ?VkScissor {
        if (b.count == 0 or b.effect_id != 0 or (b.flags & ~@as(u32, 1 | fast_ui_batch | fast_grad_batch | fast_shadow_batch)) != 0 or (b.classes != 8 and b.classes != 4)) return null;
        const shadow = b.classes == 8;
        const instances = @as([*]align(1) const Instance, @ptrCast(list.instances.?));
        var common = instanceTransparentCenter(&instances[b.start], shadow) orelse return null;
        for (1..b.count) |offset| {
            const next = instanceTransparentCenter(&instances[b.start + offset], shadow) orelse return null;
            common = common.intersect(next);
            if (common.empty()) return null;
        }
        return common;
    }

    /// Opaque interior core of a non-transformed glass lens (opacity == 1, no rounded clip).
    /// Used in direct-scroll mode to skip drawing pre-glass rows underneath the Composer twice.
    fn directGlassOccluder(list: *const VkDrawList, batches: []const VkBatch) ?struct { batch_index: usize, core: VkScissor } {
        const instances = @as([*]align(1) const Instance, @ptrCast(list.instances orelse return null));
        for (batches, 0..) |*b, idx| {
            if (b.backdrop_index == 0 or b.effect_id != 1 or b.count != 1 or b.clip_mask != 0) continue;
            const i = &instances[b.start];
            if (i.transform0[3] != 0 or i.params[3] < 0.9999 or i.transform1[3] != 3) continue;
            var radius: f32 = 0;
            for (0..4) |j| radius = @max(radius, @abs(i.radii[j]));
            const pad = radius + 2;
            const q = i.rect;
            if (q[2] <= 2 * pad or q[3] <= 2 * pad) continue;
            const core = VkScissor{
                .left = @intFromFloat(@ceil(q[0] + pad)),
                .top = @intFromFloat(@ceil(q[1] + pad)),
                .right = @intFromFloat(@floor(q[0] + q[2] - pad)),
                .bottom = @intFromFloat(@floor(q[1] + q[3] - pad)),
            };
            const clipped = core.intersect(b.scissor);
            if (clipped.large()) return .{ .batch_index = idx, .core = clipped };
        }
        return null;
    }
    fn drawBatch(r: *Renderer, b: *const VkBatch, hit: VkScissor, previous: *VkScissor) void {
        const d = &r.backend.device.d;
        if (!std.meta.eql(hit, previous.*)) {
            d.vkCmdSetScissor(r.cb, 0, 1, &hit.rect());
            previous.* = hit;
        }
        d.vkCmdDraw(r.cb, 4, b.count, 0, b.start);
        r.current.draw_calls += 1;
        r.current.instances += b.count;
    }
    const max_tight_areas = 16;
    const TightCluster = struct {
        bounds: VkScissor,
        mask: u16,
    };

    /// Greedily merge nearby damage boxes into tight render-pass clusters so TBDR GPUs
    /// skip millions of untouched tiles without paying per-encoder overhead for adjacent
    /// strips (such as the 4 perimeter strips of a hollow focus border).
    fn buildTightClusters(areas: []const VkScissor, full: VkScissor, waste_limit: i64, out: *[max_tight_areas]TightCluster) usize {
        if (areas.len <= 1 or areas.len > max_tight_areas) return 0;
        var count: usize = 0;
        for (areas, 0..) |a, ai| {
            const clipped = a.intersect(full);
            if (clipped.empty()) continue;
            out[count] = .{ .bounds = clipped, .mask = @as(u16, 1) << @intCast(ai) };
            count += 1;
        }
        if (count <= 1) return count;
        while (count > 1) {
            var best_i: usize = 0;
            var best_j: usize = 0;
            var best_waste: i64 = std.math.maxInt(i64);
            var best_box: VkScissor = undefined;
            for (0..count) |i| {
                for (i + 1..count) |j| {
                    const merged = VkScissor{
                        .left = @min(out[i].bounds.left, out[j].bounds.left),
                        .top = @min(out[i].bounds.top, out[j].bounds.top),
                        .right = @max(out[i].bounds.right, out[j].bounds.right),
                        .bottom = @max(out[i].bounds.bottom, out[j].bounds.bottom),
                    };
                    const waste = merged.pixels() - out[i].bounds.pixels() - out[j].bounds.pixels();
                    if (waste < best_waste) {
                        best_waste = waste;
                        best_i = i;
                        best_j = j;
                        best_box = merged;
                    }
                }
            }
            if (best_waste > waste_limit) break;
            out[best_i].bounds = best_box;
            out[best_i].mask |= out[best_j].mask;
            var k = best_j;
            while (k + 1 < count) : (k += 1) out[k] = out[k + 1];
            count -= 1;
        }
        return count;
    }

    /// True when splitting `areas` into the clustered render passes `clusters` preserves
    /// exact backdrop semantics: every backdrop batch is either already cached in its
    /// retained sample slot, a uniform clear, or its required sample input is completely
    /// contained inside a single box of one cluster that runs before (or is) any cluster
    /// intersecting the backdrop's visible output.
    fn canSplitTightClusters(r: *Renderer, list: *const VkDrawList, areas: []const VkScissor, clusters: []const TightCluster, full: VkScissor) bool {
        if (list.backdrop_count == 0) return true;
        const batches = slice(VkBatch, list.batches, list.batch_count) catch return false;
        const backdrops = slice(VkBackdrop, list.backdrops, list.backdrop_count) catch return false;
        for (batches) |*b| {
            if (b.backdrop_index == 0 or b.count == 0) continue;
            var b_vis = b.scissor.intersect(full);
            if (!b.bounds.empty()) b_vis = b_vis.intersect(b.bounds);
            if (b_vis.empty()) continue;
            const sample = r.retainedSample(b) orelse return false;
            if (sample.key == b.shader_textures[1]) continue;
            if (b.flags & uniform_sample != 0) continue;
            if (b.backdrop_index > backdrops.len) return false;
            const bk = &backdrops[b.backdrop_index - 1];
            const can_partial = (b.flags & partial_sample != 0) and sample.key != null and !sample.is_uniform and
                sample.backdrop_sig == backdropSig(bk) and sample.image.handle != null and
                sample.image.width == bk.width and sample.image.height == bk.height;
            const req = (if (can_partial) sampleRegion(bk, b) else SampleRegion.compute(bk, null)).input.intersect(full);
            var req_owner: ?usize = null;
            for (clusters, 0..) |cl, ci| {
                var hits_req = false;
                var contains_req = false;
                for (areas, 0..) |a, ai| {
                    if ((cl.mask & (@as(u16, 1) << @intCast(ai))) == 0) continue;
                    const clipped = a.intersect(full);
                    const hit = clipped.intersect(req);
                    if (!hit.empty()) {
                        hits_req = true;
                        if (std.meta.eql(hit, req)) contains_req = true;
                    }
                }
                if (hits_req) {
                    if (req_owner != null or !contains_req) return false;
                    req_owner = ci;
                }
            }
            for (clusters, 0..) |cl, ci| {
                var hits_vis = false;
                for (areas, 0..) |a, ai| {
                    if ((cl.mask & (@as(u16, 1) << @intCast(ai))) == 0) continue;
                    if (!a.intersect(full).intersect(b_vis).empty()) {
                        hits_vis = true;
                        break;
                    }
                }
                if (hits_vis) {
                    const owner = req_owner orelse return false;
                    if (ci < owner) return false;
                }
            }
        }
        return true;
    }

    fn drawBuilt(r: *Renderer, im: *Image, list: *const VkDrawList, areas: []const VkScissor, mode: ClearMode, foreground: bool) !void {
        const buffers = try r.sceneBuffers(list);
        if (mode == .direct) {
            // Swapchain images cannot be sampled. Replay only what feeds the
            // moving glass on the retained canvas and stop at the lens. Both
            // draws use a single upload of the text and geometry.
            const batches = try slice(VkBatch, list.batches, list.batch_count);
            const backdrops = try slice(VkBackdrop, list.backdrops, list.backdrop_count);
            for (batches) |*batch| {
                if (batch.backdrop_index == 0) continue;
                if (batch.backdrop_index > backdrops.len) return error.InvalidBackdrop;
                const slot = r.retainedSample(batch) orelse return error.InvalidBackdrop;
                if (slot.key == batch.shader_textures[1]) continue;
                const bk = &backdrops[batch.backdrop_index - 1];
                const can_partial = (batch.flags & partial_sample != 0) and slot.key != null and !slot.is_uniform and
                    slot.backdrop_sig == backdropSig(bk) and slot.image.handle != null and
                    slot.image.width == bk.width and slot.image.height == bk.height;
                const footprint = (if (can_partial) sampleRegion(bk, batch) else SampleRegion.compute(bk, null)).input;
                try r.drawPrepared(r.resources.surfaceImage(), list, &.{footprint}, .sample_input, true, buffers);
                if (slot.key != batch.shader_textures[1]) return error.InvalidBackdrop;
            }
        }
        // On TBDR / integrated GPUs (Apple Silicon, Intel Xe/Iris, mobile, APUs),
        // split widely separated damage clusters into tight render passes so the
        // tile engine never loads/stores millions of untouched tiles across the
        // full screen bounding box, while keeping nearby boxes (e.g. hollow border
        // strips) in a single render pass to avoid extra Metal encoder overhead.
        const prefer_tight_passes = builtin.os.tag == .macos or
            r.backend.props.deviceType != vk.VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU;
        const full = VkScissor.full(list.width, list.height);
        if (prefer_tight_passes and mode != .clear_whole and areas.len > 1) {
            const waste_limit: i64 = if (builtin.os.tag == .macos) 786_432 else 65_536;
            var clusters: [max_tight_areas]TightCluster = undefined;
            const cluster_count = buildTightClusters(areas, full, waste_limit, &clusters);
            if (cluster_count > 1 and r.canSplitTightClusters(list, areas, clusters[0..cluster_count], full)) {
                var group: [max_tight_areas]VkScissor = undefined;
                for (clusters[0..cluster_count]) |cl| {
                    var gn: usize = 0;
                    for (areas, 0..) |a, ai| {
                        if ((cl.mask & (@as(u16, 1) << @intCast(ai))) == 0) continue;
                        const clipped = a.intersect(full);
                        if (!clipped.empty()) {
                            group[gn] = clipped;
                            gn += 1;
                        }
                    }
                    if (gn > 0) try r.drawPrepared(im, list, group[0..gn], mode, foreground, buffers);
                }
                return;
            }
        }
        try r.drawPrepared(im, list, areas, mode, foreground, buffers);
    }

    fn drawPrepared(r: *Renderer, im: *Image, list: *const VkDrawList, areas: []const VkScissor, mode: ClearMode, foreground: bool, buffers: [2]Buf) !void {
        if (im.width != list.width or im.height != list.height) return error.ExtentMismatch;
        const full = VkScissor.full(list.width, list.height);
        const render_area = if (mode == .clear_whole) full else VkScissor.enclosing(areas, full);
        if (render_area.empty()) return;
        r.drawing = im.handle;
        defer r.drawing = null;
        const backdrops = try slice(VkBackdrop, list.backdrops, list.backdrop_count);
        const batches = try slice(VkBatch, list.batches, list.batch_count);
        const uniforms = try slice(u8, list.uniform_data, list.uniform_data_len);
        const direct_occluder = if (mode == .direct) directGlassOccluder(list, batches) else null;
        var scene = try r.sceneSet(list, &buffers, r.backdropView());
        const d = &r.backend.device.d;
        const clear = mode == .clear_whole or (mode == .clear_areas and areas.len == 1);
        // A small hover/animation update doesn't justify setting up a full-screen pipeline.
        var restore: []const VkScissor = &.{};
        if (foreground) {
            if (r.backend.no_cdm) {
                restore = areas;
            } else {
                for (areas) |box| {
                    if (box.large()) {
                        restore = areas;
                        break;
                    }
                } else try r.copy(&r.resources.backdrop_image, im, areas);
            }
        }
        try r.mainRendering(im, list, scene, render_area, clear, restore, if (direct_occluder) |o| o.core else null);
        var rendering_active = true;
        defer if (rendering_active) d.vkCmdEndRendering(r.cb);
        if (mode == .clear_areas and !clear) {
            const att = vk.VkClearAttachment{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .clearValue = .{ .color = .{ .float32 = list.clear_rgba } } };
            for (areas) |a| {
                const clipped = a.intersect(render_area);
                if (!clipped.empty()) r.backend.extra.vkCmdClearAttachments(r.cb, 1, &att, 1, &.{ .rect = clipped.rect(), .layerCount = 1 });
            }
        }
        var active_render_area = render_area;
        const partial = areas.len != 1 or !std.meta.eql(areas[0], full);
        var pipeline: vk.VkPipeline = null;
        var prev_set: vk.VkDescriptorSet = null;
        var prev_scissor = std.mem.zeroes(VkScissor);
        for (batches, 0..) |*b, batch_idx| {
            var sc = b.scissor.intersect(active_render_area);
            if (partial and !b.bounds.empty()) sc = sc.intersect(b.bounds);
            if (b.count == 0 or sc.empty()) continue;
            for (areas) |a| {
                if (!sc.intersect(a).empty()) break;
            } else continue;
            if (b.start > list.instance_count or b.count > list.instance_count - b.start) return error.InstanceRange;
            if (b.backdrop_index != 0) {
                if (b.backdrop_index > backdrops.len) return error.InvalidBackdrop;
                const bk = &backdrops[b.backdrop_index - 1];
                if (!validExtent(&r.backend, bk.width, bk.height)) return error.InvalidBackdrop;
                const sample = r.retainedSample(b);
                // Scene.render restores the complete, padded input for retained
                // samples in the foreground, including glass above a moving list.
                if (foreground and sample == null) return error.InvalidBackdrop;
                if (sample == null or sample.?.key != b.shader_textures[1]) {
                    if (mode == .direct) return error.InvalidBackdrop;
                    d.vkCmdEndRendering(r.cb);
                    rendering_active = false;
                    if (sample) |slot| {
                        slot.last_frame = r.resources.frame;
                        const sig = backdropSig(bk);
                        const can_partial = (b.flags & partial_sample != 0) and slot.key != null and !slot.is_uniform and
                            slot.backdrop_sig == sig and slot.image.handle != null and
                            slot.image.width == bk.width and slot.image.height == bk.height;
                        try r.resources.fitFormat(&slot.image, bk.width, bk.height, res.rgba, r.resources.sampleUsage());
                        if (b.flags & uniform_sample != 0) {
                            // Clear via render pass instead of vkCmdClearColorImage so Apple Silicon
                            // never spawns an MTLBlitCommandEncoder / AGX CDM context.
                            try res.move(r.backend.target, &slot.image, res.color);
                            r.rendering(&slot.image, VkScissor.full(bk.width, bk.height), vk.VK_ATTACHMENT_LOAD_OP_CLEAR, @bitCast(b.shader_textures[2..4].*));
                            d.vkCmdEndRendering(r.cb);
                            try res.move(r.backend.target, &slot.image, res.read);
                        } else if (bk.has_blur == 0) {
                            try r.pass(im, &slot.image, bk.width, bk.height, &bk.down, try r.shaders.getPass(.down));
                        } else if (!r.backend.no_cdm and canUseFusedDirect(bk)) {
                            const region = if (can_partial) sampleRegion(bk, b) else SampleRegion.compute(bk, null);
                            try r.fusedBlur(im, &slot.image, bk, region.output);
                        } else if (!r.backend.no_cdm and canUseFusedBlur(bk)) {
                            const pair = &r.resources.backdrop;
                            r.resources.backdrop_frame = r.resources.frame;
                            try r.resources.fitSingleStorage(&pair[0], bk.width, bk.height, true);
                            const region = if (can_partial) sampleRegion(bk, b) else SampleRegion.compute(bk, null);
                            try r.downCompute(im, &pair[0], bk, region.down);
                            try r.fusedBlurHV(&pair[0], &slot.image, bk, region.output);
                        } else {
                            const pair = &r.resources.backdrop;
                            r.resources.backdrop_frame = r.resources.frame;
                            try r.resources.fitPair(pair, bk.width, bk.height, true);
                            const region = if (can_partial) sampleRegion(bk, b) else SampleRegion.compute(bk, null);
                            try r.passRegion(im, &pair[0], region.down, &bk.down, try r.shaders.getPass(.down));
                            try r.passRegion(&pair[0], &pair[1], region.horizontal, &bk.blur_h, try r.shaders.getPass(.blur));
                            try r.passRegionLoad(&pair[1], &slot.image, region.output, &bk.blur_v, try r.shaders.getPass(.blur), can_partial);
                        }
                        slot.key = b.shader_textures[1];
                        slot.backdrop_sig = sig;
                        slot.is_uniform = (b.flags & uniform_sample) != 0;
                    } else {
                        try r.readBackdrop(im, bk);
                        scene = try r.sceneSet(list, &buffers, r.backdropView());
                    }
                    if (mode == .sample_input) return;
                    // Tighten resumed render pass area to remaining batches so TBDR GPUs
                    // do not load/store millions of untouched chat tiles just to draw the Composer.
                    var resume_area = std.mem.zeroes(VkScissor);
                    for (batches[batch_idx..]) |*rem| {
                        if (rem.count == 0) continue;
                        var rsc = rem.scissor.intersect(render_area);
                        if (!rem.bounds.empty()) rsc = rsc.intersect(rem.bounds);
                        if (rsc.empty()) continue;
                        for (areas) |a| {
                            const hit = rsc.intersect(a);
                            if (!hit.empty()) resume_area = if (resume_area.empty()) hit else resume_area.combine(hit);
                        }
                    }
                    if (resume_area.empty()) return;
                    active_render_area = resume_area;
                    sc = sc.intersect(active_render_area);
                    try r.mainRendering(im, list, scene, active_render_area, false, &.{}, null);
                    rendering_active = true;
                    pipeline = null;
                    prev_set = null;
                    prev_scissor = std.mem.zeroes(VkScissor);
                }
                r.bind(r.shaders.main_layout, 0, if (sample) |slot| try r.sceneSet(list, &buffers, slot.image.view) else scene);
            }
            const p = if (b.effect_id != 0) blk: {
                const insts = @as([*]align(1) const Instance, @ptrCast(list.instances.?));
                const continuous = b.flags & 1 != 0;
                const transformed = b.count > 0 and insts[b.start].transform0[3] != 0;
                const mask_mode = b.count > 0 and insts[b.start].params[1] != 0;
                if (!continuous and !transformed and !mask_mode) {
                    if (try r.shaders.getFastEffect(b.effect_id)) |fast_p| break :blk fast_p;
                }
                break :blk try r.shaders.getEffect(b.effect_id, continuous, transformed);
            } else if (b.flags & fast_ui_batch != 0)
                try r.shaders.getFastUi(if (b.flags & 2 != 0) .hole else if (b.flags & 4 != 0) .none else .over)
            else if (b.flags & fast_grad_batch != 0)
                try r.shaders.getFastGrad(if (b.flags & 2 != 0) .hole else if (b.flags & 4 != 0) .none else .over)
            else if (b.flags & fast_shadow_batch != 0)
                try r.shaders.getFastShadow()
            else
                try r.shaders.get(.{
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
            const center = transparentCenter(list, b);
            const pre_glass_skip: ?VkScissor = if (direct_occluder) |occ| (if (batch_idx < occ.batch_index) occ.core else null) else null;
            for (areas) |a| {
                const hit = sc.intersect(a);
                if (hit.empty()) continue;
                const hole: ?VkScissor = if (pre_glass_skip) |occ|
                    (if (center) |c| (if (occ.pixels() >= c.pixels()) occ else c) else occ)
                else
                    center;
                if (hole) |inside| {
                    const skip = hit.intersect(inside);
                    if (std.meta.eql(skip, hit)) continue;
                    // Only split when the avoided fragment work pays for the extra draws.
                    if (skip.large()) {
                        for (hit.outside(skip)) |strip| {
                            if (!strip.empty()) r.drawBatch(b, strip, &prev_scissor);
                        }
                        continue;
                    }
                }
                r.drawBatch(b, hit, &prev_scissor);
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
        r.resources.textures.getPtr(handle).?.clip_key = null;
        return handle;
    }

    /// Single-channel R8_UNORM clip mask canvas (4x less VRAM & memory bandwidth than BGRA8).
    pub fn drawMaskCanvas(r: *Renderer, id: u64, list: *const VkDrawList) !u64 {
        if (r.cb == null or !validExtent(&r.backend, list.width, list.height)) return error.InvalidCanvas;
        const batches = try slice(VkBatch, list.batches, list.batch_count);
        if (batches.len != 1 or batches[0].effect_id != 0 or batches[0].classes != 2) return r.drawCanvas(id, list);
        const handle = try r.resources.maskCanvas(id, list.width, list.height);
        const entry = r.resources.textures.getPtr(handle).?;
        const im = &entry.image;
        const buffers = try r.sceneBuffers(list);
        const scene = try r.sceneSet(list, &buffers, r.backdropView());
        const b = &batches[0];
        const batch_set = try r.batchSet(b);
        const d = &r.backend.device.d;
        const full = VkScissor.full(im.width, im.height);
        try res.move(r.backend.target, im, res.color);
        r.renderingView(entry.att_view, im.width, im.height, full, vk.VK_ATTACHMENT_LOAD_OP_CLEAR, .{ 0, 0, 0, 0 });
        const globals = [4]f32{ @floatFromInt(list.width), @floatFromInt(list.height), 0, 0 };
        d.vkCmdPushConstants(r.cb, r.shaders.main_layout, pipes.stages, 0, 16, &globals);
        r.bind(r.shaders.main_layout, 0, scene);
        r.bind(r.shaders.main_layout, 2, batch_set);
        d.vkCmdBindPipeline(r.cb, vk.VK_PIPELINE_BIND_POINT_GRAPHICS, try r.shaders.getMask(b.flags & 1 != 0));
        d.vkCmdSetScissor(r.cb, 0, 1, &full.rect());
        d.vkCmdDraw(r.cb, 4, b.count, 0, b.start);
        r.current.draw_calls += 1;
        r.current.instances += b.count;
        d.vkCmdEndRendering(r.cb);
        try res.move(r.backend.target, im, res.read);
        entry.revision +%= 1;
        entry.clip_key = null;
        return handle;
    }

    pub const ScrollLayerRef = struct { handle: u64, revision: u64 };

    /// Maintain a ping-pong BGRA8 offscreen scroll layer cache.
    /// On incremental scroll (`dy_px != 0`), translates the preserved overlap with
    /// a single `vkCmdCopyImage` and rasterizes only the newly exposed `|dy_px|` strip.
    pub fn updateScrollLayer(
        r: *Renderer,
        width: u32,
        height: u32,
        dy_px: i32,
        list: ?*const VkDrawList,
        strip_areas: []const VkScissor,
        full_seed: bool,
    ) !ScrollLayerRef {
        if (r.cb == null or !validExtent(&r.backend, width, height)) return error.InvalidCanvas;
        const t = r.backend.target;
        if (!full_seed and dy_px == 0 and strip_areas.len == 0) {
            const handle = r.resources.scroll_handles[r.resources.scroll_idx];
            if (handle != 0) {
                const entry = r.resources.textures.getPtr(handle).?;
                if (entry.image.width == width and entry.image.height == height) {
                    try res.move(t, &entry.image, res.read);
                    return .{ .handle = handle, .revision = entry.revision };
                }
            }
        }
        const shift: u32 = @intCast(@abs(dy_px));
        if (full_seed or dy_px == 0 or shift >= height or r.resources.scroll_handles[r.resources.scroll_idx] == 0) {
            const handle = try r.resources.scrollSlot(r.resources.scroll_idx, width, height);
            const im = try r.resources.resolve(handle);
            try r.drawBuilt(im, list orelse return error.MissingList, &.{VkScissor.full(im.width, im.height)}, .clear_whole, false);
            try res.move(t, im, res.read);
            const entry = r.resources.textures.getPtr(handle).?;
            entry.revision +%= 1;
            return .{ .handle = handle, .revision = entry.revision };
        }
        const prev_handle = r.resources.scroll_handles[r.resources.scroll_idx];
        r.resources.scroll_idx ^= 1;
        const cur_handle = try r.resources.scrollSlot(r.resources.scroll_idx, width, height);
        const prev_im = try r.resources.resolve(prev_handle);
        const cur_im = try r.resources.resolve(cur_handle);
        if (prev_im.width != width or prev_im.height != height) {
            try r.drawBuilt(cur_im, list orelse return error.MissingList, &.{VkScissor.full(cur_im.width, cur_im.height)}, .clear_whole, false);
            try res.move(t, cur_im, res.read);
            const entry = r.resources.textures.getPtr(cur_handle).?;
            entry.revision +%= 1;
            return .{ .handle = cur_handle, .revision = entry.revision };
        }
        const copy_h: u32 = height - shift;
        const src_y: i32 = if (dy_px > 0) 0 else @intCast(shift);
        const dst_y: i32 = if (dy_px > 0) @intCast(shift) else 0;
        if (r.backend.no_cdm) {
            const p = VkPass{
                .origin = .{ 0, -dy_px },
                .limit = .{ @intCast(width - 1), @intCast(height - 1) },
                .shift = .{ 0, 0 },
                .dir = .{ 0, 0 },
                .down = 1,
                .radius = 0,
                .sigma = 0,
                .mode = 0,
            };
            const dst_area = VkScissor{
                .left = 0,
                .top = dst_y,
                .right = @intCast(width),
                .bottom = dst_y + @as(i32, @intCast(copy_h)),
            };
            try r.passRegion(prev_im, cur_im, dst_area, &p, try r.shaders.getPass(.scroll_copy));
        } else {
            try res.move(t, prev_im, res.src);
            try res.move(t, cur_im, res.dst);
            const region = vk.VkImageCopy{
                .srcSubresource = res.layers,
                .srcOffset = .{ .x = 0, .y = src_y, .z = 0 },
                .dstSubresource = res.layers,
                .dstOffset = .{ .x = 0, .y = dst_y, .z = 0 },
                .extent = .{ .width = width, .height = copy_h, .depth = 1 },
            };
            r.backend.device.d.vkCmdCopyImage(r.cb, prev_im.handle, res.src, cur_im.handle, res.dst, 1, &region);
            try res.move(t, prev_im, res.read);
        }
        if (list) |l| {
            if (strip_areas.len > 0) {
                try r.drawBuilt(cur_im, l, strip_areas, .clear_areas, false);
            }
        }
        try res.move(t, cur_im, res.read);
        const entry = r.resources.textures.getPtr(cur_handle).?;
        entry.revision +%= 1;
        return .{ .handle = cur_handle, .revision = entry.revision };
    }

    /// Maintain a single-texture ring-buffered BGRA8 offscreen scroll layer.
    /// Zero ping-pong copy (`vkCmdCopyImage` / `scroll_copy` pass); only newly
    /// exposed strip(s) are rasterized directly into the wrapped band.
    pub fn updateScrollLayerRing(
        r: *Renderer,
        width: u32,
        height: u32,
        list: ?*const VkDrawList,
        strip_areas: []const VkScissor,
        full_seed: bool,
    ) !ScrollLayerRef {
        if (r.cb == null or !validExtent(&r.backend, width, height)) return error.InvalidCanvas;
        const t = r.backend.target;
        r.resources.scroll_idx = 0;
        if (!full_seed and strip_areas.len == 0) {
            const handle = r.resources.scroll_handles[0];
            if (handle != 0) {
                const entry = r.resources.textures.getPtr(handle).?;
                if (entry.image.width == width and entry.image.height == height) {
                    try res.move(t, &entry.image, res.read);
                    return .{ .handle = handle, .revision = entry.revision };
                }
            }
        }
        const handle = try r.resources.scrollSlot(0, width, height);
        const im = try r.resources.resolve(handle);
        if (full_seed) {
            try r.drawBuilt(im, list orelse return error.MissingList, &.{VkScissor.full(im.width, im.height)}, .clear_whole, false);
        } else if (strip_areas.len > 0) {
            try r.drawBuilt(im, list orelse return error.MissingList, strip_areas, .clear_areas, false);
        }
        try res.move(t, im, res.read);
        const entry = r.resources.textures.getPtr(handle).?;
        entry.revision +%= 1;
        return .{ .handle = handle, .revision = entry.revision };
    }

    // Subtract previously covered rectangles before drawing translucent batches.
    fn dirty(r: *Renderer, boxes: []const VkScissor, full: VkScissor) ![]const VkScissor {
        return r.disjoint(&r.damage, boxes, full, &.{});
    }
    fn disjoint(r: *Renderer, result: *std.ArrayList(VkScissor), boxes: []const VkScissor, full: VkScissor, exclude: []const VkScissor) ![]const VkScissor {
        result.clearRetainingCapacity();
        for (boxes) |box| {
            const clipped = box.intersect(full);
            if (clipped.empty()) continue;
            const f = &r.fragments;
            f.clearRetainingCapacity();
            try f.append(alloc, clipped);
            for ([_][]const VkScissor{ exclude, result.items }) |taken| {
                for (taken) |existing| {
                    if (f.items.len == 0) break;
                    var i = f.items.len;
                    while (i > 0) {
                        i -= 1;
                        const a = f.items[i];
                        const hit = a.intersect(existing);
                        if (hit.empty()) continue;
                        _ = f.swapRemove(i);
                        for (a.outside(hit)) |piece| if (!piece.empty()) {
                            try f.append(alloc, piece);
                        };
                    }
                }
            }
            try result.appendSlice(alloc, f.items);
        }
        return result.items;
    }
    fn blitBoxes(r: *Renderer, from: *Image, to: *Image, boxes: []const VkScissor) !void {
        const visible = VkScissor.full(@min(from.width, to.width), @min(from.height, to.height));
        const render_area = VkScissor.enclosing(boxes, visible);
        if (render_area.empty()) return;
        const d = &r.backend.device.d;
        const blit = try r.shaders.getPass(.blit);
        try res.move(r.backend.target, from, res.read);
        const desc = try r.passSet(from.view);
        try res.move(r.backend.target, to, res.color);
        const full_replace = boxes.len == 1 and std.meta.eql(boxes[0].intersect(visible), render_area);
        r.rendering(to, render_area, if (full_replace) vk.VK_ATTACHMENT_LOAD_OP_DONT_CARE else vk.VK_ATTACHMENT_LOAD_OP_LOAD, @splat(0));
        d.vkCmdBindPipeline(r.cb, vk.VK_PIPELINE_BIND_POINT_GRAPHICS, blit);
        r.bind(r.shaders.pass_layout, 0, desc);
        for (boxes) |box| {
            const clipped = box.intersect(visible);
            if (clipped.empty()) continue;
            d.vkCmdSetScissor(r.cb, 0, 1, &clipped.rect());
            d.vkCmdDraw(r.cb, 4, 1, 0, 0);
            r.current.draw_calls += 1;
        }
        d.vkCmdEndRendering(r.cb);
    }

    fn blitPresent(r: *Renderer, from: *Image, to: *Image) !void {
        const d = &r.backend.device.d;
        const blit = try r.shaders.getPass(.blit);
        try res.move(r.backend.target, from, res.read);
        const desc = try r.passSet(from.view);
        res.moveSwapchainToColor(r.cb, r.backend.device, to);
        const full_to = VkScissor.full(to.width, to.height);
        const copy_box = VkScissor.full(@min(from.width, to.width), @min(from.height, to.height));
        const exact = copy_box.right == full_to.right and copy_box.bottom == full_to.bottom;
        r.rendering(to, full_to, if (exact) vk.VK_ATTACHMENT_LOAD_OP_DONT_CARE else vk.VK_ATTACHMENT_LOAD_OP_CLEAR, .{ 0, 0, 0, 1 });
        if (!copy_box.empty()) {
            d.vkCmdBindPipeline(r.cb, vk.VK_PIPELINE_BIND_POINT_GRAPHICS, blit);
            r.bind(r.shaders.pass_layout, 0, desc);
            d.vkCmdSetScissor(r.cb, 0, 1, &copy_box.rect());
            d.vkCmdDraw(r.cb, 4, 1, 0, 0);
        }
        d.vkCmdEndRendering(r.cb);
        try res.move(r.backend.target, to, vk.VK_IMAGE_LAYOUT_PRESENT_SRC_KHR);
    }

    fn copy(r: *Renderer, from: *Image, to: *Image, boxes: []const VkScissor) !void {
        if (boxes.len == 0) return;
        if (r.backend.no_cdm) return r.blitBoxes(from, to, boxes);
        try r.copy_regions.resize(alloc, boxes.len);
        try res.move(r.backend.target, from, res.src);
        try res.move(r.backend.target, to, res.dst);
        for (boxes, r.copy_regions.items) |a, *region| {
            const offset = vk.VkOffset3D{ .x = a.left, .y = a.top };
            region.* = .{
                .srcSubresource = res.layers,
                .dstSubresource = res.layers,
                .srcOffset = offset,
                .dstOffset = offset,
                .extent = .{
                    .width = @intCast(a.right - a.left),
                    .height = @intCast(a.bottom - a.top),
                    .depth = 1,
                },
            };
        }
        r.backend.device.d.vkCmdCopyImage(r.cb, from.handle, res.src, to.handle, res.dst, @intCast(boxes.len), r.copy_regions.items.ptr);
    }

    fn presentCanvas(r: *Renderer, acquired: ext.VkBackend.Acquired) !void {
        const t = r.backend.target;
        if (acquired == .rebuilt) r.present_images = @splat(.{});
        const index = t.current orelse return error.AcquireFailed;
        if (r.backend.no_cdm) {
            r.present_images = @splat(.{});
            const im = &t.frames[index];
            if (im.view == null) {
                var target_view: vk.VkImageView = null;
                try ext.check(r.backend.device.d.vkCreateImageView(r.backend.device.handle, &.{
                    .sType = vk.VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
                    .image = im.handle,
                    .viewType = vk.VK_IMAGE_VIEW_TYPE_2D,
                    .format = res.bgra,
                    .subresourceRange = res.range,
                }, null, &target_view));
                im.view = target_view;
            }
            try r.blitPresent(r.resources.surfaceImage(), im);
            return r.backend.presentCopied(&.{});
        }
        // macOS MoltenVK CAMetalLayer drawables are non-retained across present;
        // always blit the full retained offscreen canvas to prevent black/stale regions.
        if (builtin.os.tag == .macos or index >= r.present_images.len or t.tapping or t.exports.len != 0) {
            r.present_images = @splat(.{});
            if (r.backend.owned_wsi) {
                const im = &t.frames[index];
                try r.copy(r.resources.surfaceImage(), im, &.{VkScissor.full(@min(r.resources.surfaceImage().width, im.width), @min(r.resources.surfaceImage().height, im.height))});
                try res.move(t, im, vk.VK_IMAGE_LAYOUT_PRESENT_SRC_KHR);
                return r.backend.presentCopied(&.{});
            }
            t.whole = true;
            return t.present();
        }
        const im = &t.frames[index];
        const state = &r.present_images[index];
        if (state.full or im.layout == vk.VK_IMAGE_LAYOUT_UNDEFINED) {
            t.whole = true;
            try t.present();
        } else {
            var shown: [8]vk.VkRectLayerKHR = undefined;
            const rects = try state.copyTo(r, im, &shown);
            try res.move(t, im, vk.VK_IMAGE_LAYOUT_PRESENT_SRC_KHR);
            try r.backend.presentCopied(rects);
        }
        state.* = .{ .full = false };
    }

    /// Encode another offscreen draw into the current command buffer. The
    /// final submitFrame flushes the batch and reports its combined stats.
    pub fn recordOffscreen(r: *Renderer, mode: u32, prefix: ?*const VkDrawList, suffix: ?*const VkDrawList, boxes: []const VkScissor) !void {
        return r.encodeFrame(mode, mode, prefix, suffix, boxes, .record, false);
    }

    pub fn submitFrame(r: *Renderer, mode: u32, prefix: ?*const VkDrawList, suffix: ?*const VkDrawList, boxes: []const VkScissor, present: bool) !void {
        return r.encodeFrame(mode, mode, prefix, suffix, boxes, if (present) .present else .submit, false);
    }

    pub fn submitPartial(r: *Renderer, reported_mode: u32, scene: *const VkDrawList, boxes: []const VkScissor, present: bool) !void {
        return r.encodeFrame(1, reported_mode, scene, null, boxes, if (present) .present else .submit, false);
    }

    pub fn submitPartialDirect(r: *Renderer, reported_mode: u32, scene: *const VkDrawList, boxes: []const VkScissor, present: bool, direct: bool) !void {
        return r.encodeFrame(1, reported_mode, scene, null, boxes, if (present) .present else .submit, direct);
    }

    // The scene compares the captured prefix with the newly frozen prefix.
    // Rebuild just those pixels before the next suffix-only restore.
    pub fn repairBackdrop(r: *Renderer, prefix: *const VkDrawList, boxes: []const VkScissor) !void {
        if (r.cb == null) return error.NoFrame;
        r.resources.backdrop_image_frame = r.resources.frame;
        const areas = try r.dirty(boxes, VkScissor.full(prefix.width, prefix.height));
        try r.drawBuilt(&r.resources.backdrop_image, prefix, areas, .clear_areas, false);
    }

    // The scene has established that every restored rectangle is current.
    pub fn submitFrozen(r: *Renderer, reported_mode: u32, suffix: *const VkDrawList, areas: []const VkScissor, entirely_valid: bool, present: bool, direct: bool) !void {
        if (r.cb == null) return error.NoFrame;
        r.valid_backdrop = true;
        try r.encodeFrame(3, reported_mode, null, suffix, areas, if (present) .present else .submit, direct);
        r.valid_backdrop = entirely_valid;
    }

    // A window image with a known history can consume a foreground directly.
    // New images still need to be seeded from the complete canvas first.
    fn directView(r: *Renderer, areas: []const VkScissor, allow_repair: bool) !?*Image {
        const t = r.backend.target;
        const index = t.current orelse return null;
        if (index >= r.present_images.len or areas.len > r.pending_surface.len) return null;
        const state = &r.present_images[index];
        const im = &t.frames[index];
        if (state.full or im.layout != vk.VK_IMAGE_LAYOUT_PRESENT_SRC_KHR or im.width != t.width or im.height != t.height) return null;
        // ZUI owns the swapchain storage. Its image views live until
        // the next swapchain rebuild, just like the image handles.
        if (im.view == null) {
            const info = vk.VkImageViewCreateInfo{
                .sType = vk.VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
                .image = im.handle,
                .viewType = vk.VK_IMAGE_VIEW_TYPE_2D,
                .format = res.bgra,
                .subresourceRange = res.range,
            };
            var target_view: vk.VkImageView = null;
            if (r.backend.device.d.vkCreateImageView(r.backend.device.handle, &info, null, &target_view) != vk.VK_SUCCESS) return null;
            im.view = target_view;
        }
        // Reconcile only old pixels outside this frame's repaint. The retained
        // canvas is current there because pending_surface is included in areas.
        if (state.count != 0) {
            const missing = try r.disjoint(&r.present_damage, state.rects[0..state.count], VkScissor.full(im.width, im.height), areas);
            if (missing.len != 0) {
                if (!allow_repair) return null;
                try r.copy(r.resources.surfaceImage(), im, missing);
                try res.move(t, im, res.color);
                return im;
            }
        }
        // Target.send waits for acquisition at TRANSFER. Chain that wait
        // to color attachment load/write before the first draw.
        const barrier = vk.VkImageMemoryBarrier{
            .sType = vk.VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
            .oldLayout = im.layout,
            .newLayout = res.color,
            .srcQueueFamilyIndex = vk.VK_QUEUE_FAMILY_IGNORED,
            .dstQueueFamilyIndex = vk.VK_QUEUE_FAMILY_IGNORED,
            .image = im.handle,
            .subresourceRange = res.range,
            .dstAccessMask = vk.VK_ACCESS_COLOR_ATTACHMENT_READ_BIT | vk.VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
        };
        r.backend.device.d.vkCmdPipelineBarrier(r.cb, vk.VK_PIPELINE_STAGE_TRANSFER_BIT, vk.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT, 0, 0, null, 0, null, 1, &barrier);
        im.layout = res.color;
        return im;
    }

    fn finishDirect(r: *Renderer, im: *Image, areas: []const VkScissor) !void {
        const t = r.backend.target;
        const index = t.current.?;
        try res.move(t, im, vk.VK_IMAGE_LAYOUT_PRESENT_SRC_KHR);
        var shown: [r.pending_surface.len]vk.VkRectLayerKHR = undefined;
        for (areas, 0..) |area, i| {
            const rect = area.rect();
            shown[i] = .{ .offset = rect.offset, .extent = rect.extent, .layer = 0 };
        }
        try r.backend.presentCopied(shown[0..areas.len]);
        r.present_images[index] = .{ .full = false };
        @memcpy(r.pending_surface[0..areas.len], areas);
        r.pending_count = areas.len;
    }

    fn encodeFrame(r: *Renderer, mode: u32, reported_mode: u32, prefix: ?*const VkDrawList, suffix: ?*const VkDrawList, boxes: []const VkScissor, finish: enum { record, submit, present }, direct: bool) !void {
        const present = finish == .present;
        r.present_deferred = false;
        if (r.cb == null) return error.NoFrame;
        errdefer if (r.cb != null) r.abandon();
        const t = r.backend.target;
        if (present and !r.backend.has_window) return error.NoWindow;
        const full = [1]VkScissor{VkScissor.full(t.width, t.height)};
        const areas: []const VkScissor = if (mode == 1 or mode == 3) try r.dirty(boxes, full[0]) else &full;
        const surface_image = r.resources.surfaceImage();
        const backdrop_image = &r.resources.backdrop_image;
        const early = direct and present and !r.backend.no_cdm and !t.stale and t.swapchain != null and !t.tapping and t.exports.len == 0 and
            ((mode == 3 and suffix != null and suffix.?.batch_count != 0) or
                (mode == 1 and prefix != null and prefix.?.batch_count != 0 and prefix.?.backdrop_count == 0));
        const window = if (early) try r.backend.acquire() else null;
        // A failed draw can now leave an image acquired before submit.
        // Consume its semaphore on abandon and recreate the chain on retry.
        errdefer if (window != null and t.current != null) {
            t.current = null;
            t.stale = true;
        };
        // Only the glass path already uses the retained canvas for sampling.
        // Keep ordinary transitions entirely transfer-free on direct frames.
        const allow_repair = mode == 3 and suffix != null and suffix.?.backdrop_count != 0;
        const output = if (window == .ready) try r.directView(areas, allow_repair) else null;
        switch (mode) {
            0, 1 => {
                if (mode == 1 and !r.valid_surface) return error.MissingSurface;
                try r.drawBuilt(output orelse surface_image, prefix orelse return error.MissingList, areas, if (mode == 0) .clear_whole else .clear_areas, false);
                r.valid_backdrop = false;
            },
            2, 3 => {
                r.resources.backdrop_image_frame = r.resources.frame;
                if (mode == 2) {
                    try r.resources.fit(backdrop_image, t.width, t.height, r.resources.retainedUsage());
                    try r.drawBuilt(backdrop_image, prefix orelse return error.MissingList, areas, .clear_whole, false);
                } else {
                    if (!r.valid_backdrop) return error.MissingBackdrop;
                    if (prefix) |list| try r.drawBuilt(backdrop_image, list, areas, .clear_areas, false);
                }
                if (suffix != null and suffix.?.batch_count > 0) {
                    try r.drawBuilt(output orelse surface_image, suffix.?, areas, if (output != null) .direct else .load_keep, true);
                } else try r.copy(backdrop_image, surface_image, areas);
                r.valid_backdrop = true;
            },
            else => return error.InvalidMode,
        }
        r.valid_surface = true;
        // Only accumulate changes to the retained canvas. Direct frames
        // already carry their union in pending_surface until it is repaired.
        if (output == null) for (&r.present_images) |*image| {
            if (image.full) continue;
            if (areas.len == 1 and std.meta.eql(areas[0], full[0])) {
                image.full = true;
            } else for (areas) |box| image.add(box);
        };
        if (finish == .record) return;
        const acquired = window orelse if (present) try r.backend.acquire() else ext.VkBackend.Acquired.busy;
        r.pending_count = 0;
        if (output) |im| {
            try r.finishDirect(im, areas);
            r.present_whole = false;
        } else if (acquired != .busy) {
            try r.presentCanvas(acquired);
            r.present_whole = false;
        } else {
            try r.backend.send();
            r.present_whole = true;
        }
        r.cb = null;
        r.queue_submissions +%= 1;
        r.submission_id +%= 1;
        r.current.mode = reported_mode;
        r.stats = r.current;
        r.measured = t.slot;
        r.present_deferred = present and acquired == .busy;
    }

    /// Acquiring may fail after the offscreen render was submitted. Keep a
    /// command buffer for the eventual copy so busy polls submit no GPU work.
    pub fn retryPresent(r: *Renderer) !bool {
        if (!r.present_deferred) return true;
        if (!r.valid_surface) {
            r.present_deferred = false;
            return true;
        }
        const offscreen_ns = r.gpuTime(true);
        r.cb = try r.backend.commands();
        errdefer {
            r.present_deferred = false;
            r.backend.target.stale = true;
            if (r.cb != null) r.abandon();
        }
        const acquired = try r.backend.acquire();
        if (acquired == .busy) {
            r.backend.cancelEmptyRecording();
            r.cb = null;
            return false;
        }
        if (r.backend.no_cdm) try r.resources.begin(&r.backend);
        try r.presentCanvas(acquired);
        r.cb = null;
        r.queue_submissions +%= 1;
        r.deferred_gpu_ns = offscreen_ns;
        r.measured = r.backend.target.slot;
        r.present_deferred = false;
        r.present_whole = false;
        return true;
    }

    pub fn readback(r: *Renderer, out: []u8, stride: usize) !void {
        const t = r.backend.target;
        const row = @as(usize, t.width) * 4;
        if (r.cb != null or !r.valid_surface or r.pending_count != 0 or stride < row or out.len < row or t.height - 1 > (out.len - row) / stride) return error.InvalidReadback;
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
        try r.backend.send();
        try ext.check(t.device.d.vkWaitForFences(t.device.handle, 1, &t.slots[t.slot].fence, 1, std.math.maxInt(u64)));
        for (0..t.height) |y| @memcpy(out[y * stride ..][0..row], buffer.bytes[y * row ..][0..row]);
        buffer.destroy(t.device);
    }
};

test "damage bounds clip empty rectangles and compact over-budget presentation histories" {
    const limit = VkScissor.full(80, 60);
    const clipped = VkScissor.enclosing(&.{
        .{ .left = -4, .right = 5, .top = 18, .bottom = 30 },
        .{ .left = 18, .right = 32, .top = 50, .bottom = 93 },
        .{ .left = 92, .right = 96, .top = 2, .bottom = 4 },
    }, limit);
    try std.testing.expectEqual(VkScissor{ .left = 0, .right = 32, .top = 18, .bottom = 60 }, clipped);
    var state = Renderer.PresentImage{ .full = false };
    for (0..8) |i| {
        const x: i32 = @intCast(i * 32);
        state.add(.{ .left = x, .right = x + 8, .top = 0, .bottom = 8 });
    }
    try std.testing.expectEqual(8, state.count);
    state.add(.{ .left = 24, .right = 26, .top = 0, .bottom = 8 });
    try std.testing.expectEqual(7, state.count);
    state.add(.{ .left = 256, .right = 264, .top = 0, .bottom = 8 });
    state.add(.{ .left = 288, .right = 296, .top = 0, .bottom = 8 });
    try std.testing.expectEqual(1, state.count);
    try std.testing.expectEqual(VkScissor.full(296, 8), state.rects[0]);
}
