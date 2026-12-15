const std = @import("std");
const vk = @import("vulkan");
const ext = @import("vk_ext.zig");
const alloc = ext.alloc;
const check = ext.check;
const Device = ext.Device;
pub const Image = ext.Image;
pub const Buffer = ext.Buffer;
pub const read = vk.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
pub const color = vk.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
pub const src = vk.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
pub const dst = vk.VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
pub const general = vk.VK_IMAGE_LAYOUT_GENERAL;
pub const layers = vk.VkImageSubresourceLayers{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .layerCount = 1 };
pub const range = vk.VkImageSubresourceRange{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .levelCount = 1, .layerCount = 1 };
pub const attachment = vk.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | vk.VK_IMAGE_USAGE_SAMPLED_BIT;
pub const storage_attachment = attachment | vk.VK_IMAGE_USAGE_STORAGE_BIT;
pub const retained = attachment | vk.VK_IMAGE_USAGE_TRANSFER_SRC_BIT | vk.VK_IMAGE_USAGE_TRANSFER_DST_BIT;
pub const storage_retained = retained | vk.VK_IMAGE_USAGE_STORAGE_BIT;
pub const bgra = vk.VK_FORMAT_B8G8R8A8_UNORM;
pub const rgba = vk.VK_FORMAT_R8G8B8A8_UNORM;
pub const r8 = vk.VK_FORMAT_R8_UNORM;
const formats = [_]vk.VkFormat{ r8, vk.VK_FORMAT_R8G8_UNORM, rgba, bgra };
const host_usage = vk.VK_BUFFER_USAGE_TRANSFER_SRC_BIT | vk.VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | vk.VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT;

pub const UploadRect = extern struct { x: u32, y: u32, w: u32, h: u32 };
pub const TexEntry = struct {
    image: Image,
    att_view: vk.VkImageView = null,
    format: vk.VkFormat,
    kind: enum { texture, canvas, mask_canvas, blurred },
    id: u64,
    last_frame: u64,
    revision: u64 = 0,
    clip_key: ?u64 = null,
};

fn layoutUse(layout: vk.VkImageLayout) struct { stage: vk.VkPipelineStageFlags, access: vk.VkAccessFlags } {
    return switch (layout) {
        vk.VK_IMAGE_LAYOUT_UNDEFINED => .{ .stage = vk.VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, .access = 0 },
        dst => .{ .stage = vk.VK_PIPELINE_STAGE_TRANSFER_BIT, .access = vk.VK_ACCESS_TRANSFER_WRITE_BIT },
        src => .{ .stage = vk.VK_PIPELINE_STAGE_TRANSFER_BIT, .access = vk.VK_ACCESS_TRANSFER_READ_BIT },
        read => .{
            .stage = vk.VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT | vk.VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
            .access = vk.VK_ACCESS_SHADER_READ_BIT,
        },
        color => .{
            .stage = vk.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
            .access = vk.VK_ACCESS_COLOR_ATTACHMENT_READ_BIT | vk.VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
        },
        general => .{
            .stage = vk.VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
            .access = vk.VK_ACCESS_SHADER_WRITE_BIT,
        },
        vk.VK_IMAGE_LAYOUT_PRESENT_SRC_KHR => .{
            .stage = vk.VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT,
            .access = 0,
        },
        else => .{ .stage = vk.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT, .access = 0 },
    };
}

pub fn move(t: *ext.Target, im: *Image, layout: vk.VkImageLayout) !void {
    // Consecutive writes in the same layout still require a memory dependency.
    if (im.layout != layout or layout == color or layout == dst or layout == general) {
        const from = layoutUse(im.layout);
        const to = layoutUse(layout);
        const barrier = vk.VkImageMemoryBarrier{
            .sType = vk.VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
            .srcAccessMask = if (im.layout == read) 0 else from.access,
            .dstAccessMask = to.access,
            .oldLayout = im.layout,
            .newLayout = layout,
            .srcQueueFamilyIndex = vk.VK_QUEUE_FAMILY_IGNORED,
            .dstQueueFamilyIndex = vk.VK_QUEUE_FAMILY_IGNORED,
            .image = im.handle,
            .subresourceRange = range,
        };
        const cb = if (t.recording) t.slots[t.slot].commands else try t.commands();
        t.device.d.vkCmdPipelineBarrier(cb, from.stage, to.stage, 0, 0, null, 0, null, 1, &barrier);
        im.layout = layout;
    }
}

/// Transition a freshly acquired swapchain image to COLOR_ATTACHMENT_OPTIMAL,
/// chaining onto the queue submit's COLOR_ATTACHMENT_OUTPUT semaphore wait.
pub fn moveSwapchainToColor(cb: vk.VkCommandBuffer, d: *Device, im: *Image) void {
    const barrier = vk.VkImageMemoryBarrier{
        .sType = vk.VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
        .srcAccessMask = 0,
        .dstAccessMask = vk.VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
        .oldLayout = im.layout,
        .newLayout = color,
        .srcQueueFamilyIndex = vk.VK_QUEUE_FAMILY_IGNORED,
        .dstQueueFamilyIndex = vk.VK_QUEUE_FAMILY_IGNORED,
        .image = im.handle,
        .subresourceRange = range,
    };
    d.d.vkCmdPipelineBarrier(
        cb,
        vk.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
        vk.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
        0,
        0,
        null,
        0,
        null,
        1,
        &barrier,
    );
    im.layout = color;
}

/// Prefer DEVICE_LOCAL | HOST_VISIBLE | HOST_COHERENT (ReBAR / unified VRAM) for CPU-write,
/// GPU-read SSBO/UBO/staging buffers so vertex & fragment shaders read VRAM instead of PCIe RAM.
fn createUploadBuffer(d: *Device, size: usize, usage: vk.VkBufferUsageFlags) !Buffer {
    const info = vk.VkBufferCreateInfo{
        .sType = vk.VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
        .size = size,
        .usage = usage,
        .sharingMode = vk.VK_SHARING_MODE_EXCLUSIVE,
    };
    var buffer = Buffer{ .size = size };
    try check(d.d.vkCreateBuffer(d.handle, &info, null, &buffer.handle));
    errdefer d.d.vkDestroyBuffer(d.handle, buffer.handle, null);
    var needs: vk.VkMemoryRequirements = undefined;
    d.d.vkGetBufferMemoryRequirements(d.handle, buffer.handle, &needs);
    buffer.footprint = needs.size;
    const hv_hc = vk.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | vk.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    buffer.memory = d.allocate(needs, &.{vk.VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT | hv_hc}, null) catch
        try d.allocate(needs, &.{ hv_hc, hv_hc | vk.VK_MEMORY_PROPERTY_HOST_CACHED_BIT }, null);
    errdefer d.d.vkFreeMemory(d.handle, buffer.memory, null);
    try check(d.d.vkBindBufferMemory(d.handle, buffer.handle, buffer.memory, 0));
    var mapped: ?*anyopaque = null;
    try check(d.d.vkMapMemory(d.handle, buffer.memory, 0, vk.VK_WHOLE_SIZE, 0, &mapped));
    buffer.bytes = @ptrCast(mapped.?);
    return buffer;
}

pub const Span = struct { info: vk.VkDescriptorBufferInfo, bytes: []u8 };

pub const FrameSlot = struct {
    const sets_per_pool = 128;
    const steady_host_cap: usize = 2 << 20;
    const shrink_host_threshold: usize = 4 << 20;
    const shrink_idle_frames: u32 = 16;

    hosts: std.ArrayList(Buffer) = .empty,
    peak_used: usize = 0,
    oversize_frames: u32 = 0,
    pools: std.ArrayList(vk.VkDescriptorPool) = .empty,
    pool_index: usize = 0,
    sets_in_pool: u32 = 0,
    batch_sets: std.AutoHashMapUnmanaged([3]u64, vk.VkDescriptorSet) = .empty,
    scene_sets: std.AutoHashMapUnmanaged([9]u64, vk.VkDescriptorSet) = .empty,
    pass_sets: std.AutoHashMapUnmanaged(u64, vk.VkDescriptorSet) = .empty,
    compute_sets: std.AutoHashMapUnmanaged([2]u64, vk.VkDescriptorSet) = .empty,
    retired_images: std.ArrayList(Image) = .empty,
    retired_buffers: std.ArrayList(Buffer) = .empty,

    fn collect(s: *FrameSlot, d: *Device) void {
        for (s.retired_images.items) |*im| im.destroy(d);
        for (s.retired_buffers.items) |*buf| buf.destroy(d);
        s.retired_images.clearRetainingCapacity();
        s.retired_buffers.clearRetainingCapacity();
    }

    pub fn reset(s: *FrameSlot, backend: *ext.VkBackend) !void {
        const d = backend.device;
        s.collect(d);
        s.pool_index = 0;
        s.sets_in_pool = 0;
        s.batch_sets.clearRetainingCapacity();
        s.scene_sets.clearRetainingCapacity();
        s.pass_sets.clearRetainingCapacity();
        s.compute_sets.clearRetainingCapacity();
        for (s.pools.items) |p| try check(backend.extra.vkResetDescriptorPool(d.handle, p, 0));
        if (s.hosts.items.len > 1) {
            var total: usize = 0;
            for (s.hosts.items) |*buf| {
                total += buf.size;
                buf.destroy(d);
            }
            s.hosts.clearRetainingCapacity();
            s.hosts.appendAssumeCapacity(try createUploadBuffer(d, total, host_usage));
            s.oversize_frames = 0;
            s.peak_used = 0;
        } else if (s.hosts.items.len == 1 and s.hosts.items[0].size > shrink_host_threshold) {
            const prev_used = s.hosts.items[0].used;
            if (prev_used <= steady_host_cap) {
                s.peak_used = @max(s.peak_used, prev_used);
                s.oversize_frames += 1;
                if (s.oversize_frames >= shrink_idle_frames) {
                    s.hosts.items[0].destroy(d);
                    s.hosts.clearRetainingCapacity();
                    const keep = @min(steady_host_cap, @max(@as(usize, 256 << 10), std.math.ceilPowerOfTwoAssert(usize, @max(@as(usize, 1), s.peak_used))));
                    s.hosts.appendAssumeCapacity(try createUploadBuffer(d, keep, host_usage));
                    s.oversize_frames = 0;
                    s.peak_used = 0;
                }
            } else {
                s.oversize_frames = 0;
                s.peak_used = prev_used;
            }
        }
        for (s.hosts.items) |*buf| buf.used = 0;
    }

    pub fn releaseIdleHosts(s: *FrameSlot, d: *Device, keep_limit: usize) void {
        var total: usize = 0;
        for (s.hosts.items) |buf| total += buf.size;
        if (total <= keep_limit) return;
        for (s.hosts.items) |*buf| buf.destroy(d);
        s.hosts.clearRetainingCapacity();
        s.oversize_frames = 0;
        s.peak_used = 0;
    }

    pub fn deinit(s: *FrameSlot, d: *Device) void {
        s.collect(d);
        for (s.hosts.items) |*buf| buf.destroy(d);
        for (s.pools.items) |p| d.d.vkDestroyDescriptorPool(d.handle, p, null);
        s.batch_sets.deinit(alloc);
        s.scene_sets.deinit(alloc);
        s.pass_sets.deinit(alloc);
        s.compute_sets.deinit(alloc);
        inline for (.{ &s.hosts, &s.pools, &s.retired_images, &s.retired_buffers }) |list| list.deinit(alloc);
    }

    pub fn reserve(s: *FrameSlot, d: *Device, size: usize, alignment: usize) !Span {
        for (s.hosts.items) |*buf| {
            const off = std.mem.alignForward(usize, buf.used, alignment);
            if (off <= buf.size and size <= buf.size - off) return take(buf, off, size);
        }
        try s.hosts.ensureUnusedCapacity(alloc, 1);
        s.hosts.appendAssumeCapacity(try createUploadBuffer(d, @max(65536, size), host_usage));
        return take(&s.hosts.items[s.hosts.items.len - 1], 0, size);
    }

    fn take(buf: *Buffer, off: usize, size: usize) Span {
        buf.used = off + size;
        return .{ .info = .{ .buffer = buf.handle, .offset = off, .range = size }, .bytes = buf.bytes[off..][0..size] };
    }

    pub fn upload(s: *FrameSlot, d: *Device, data: []const u8, alignment: usize) !vk.VkDescriptorBufferInfo {
        const span = try s.reserve(d, @max(16, data.len), alignment);
        @memcpy(span.bytes[0..data.len], data);
        @memset(span.bytes[data.len..], 0);
        return span.info;
    }

    pub fn descriptor(s: *FrameSlot, d: *Device, layout: vk.VkDescriptorSetLayout) !vk.VkDescriptorSet {
        while (true) {
            // Some drivers allow allocations beyond maxSets. Keep the same
            // bound on every backend without probing a full pool each frame.
            if (s.sets_in_pool == sets_per_pool) {
                s.pool_index += 1;
                s.sets_in_pool = 0;
            }
            if (s.pool_index == s.pools.items.len) {
                try s.pools.ensureUnusedCapacity(alloc, 1);
                const sizes = [_]vk.VkDescriptorPoolSize{
                    .{ .type = vk.VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, .descriptorCount = 512 },
                    .{ .type = vk.VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .descriptorCount = 256 },
                    .{ .type = vk.VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, .descriptorCount = 128 },
                    .{ .type = vk.VK_DESCRIPTOR_TYPE_STORAGE_IMAGE, .descriptorCount = 128 },
                };
                var p: vk.VkDescriptorPool = null;
                try check(d.d.vkCreateDescriptorPool(d.handle, &.{
                    .sType = vk.VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO,
                    .maxSets = sets_per_pool,
                    .poolSizeCount = sizes.len,
                    .pPoolSizes = &sizes,
                }, null, &p));
                s.pools.appendAssumeCapacity(p);
            }
            var set: vk.VkDescriptorSet = null;
            const result = d.d.vkAllocateDescriptorSets(d.handle, &.{
                .sType = vk.VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
                .descriptorPool = s.pools.items[s.pool_index],
                .descriptorSetCount = 1,
                .pSetLayouts = &layout,
            }, &set);
            if (result == vk.VK_SUCCESS) {
                s.sets_in_pool += 1;
                return set;
            }
            if (result != vk.VK_ERROR_OUT_OF_POOL_MEMORY and result != vk.VK_ERROR_FRAGMENTED_POOL) return error.DescriptorAllocationFailed;
            if (s.sets_in_pool == 0) return error.DescriptorAllocationFailed;
            s.pool_index += 1;
            s.sets_in_pool = 0;
        }
    }
};

pub const Resources = struct {
    t: *ext.Target,
    max_dim: u32,
    no_cdm: bool = false,
    host_copy: bool = false,
    transition_layout: @FieldType(ext.Extra, "vkTransitionImageLayoutEXT") = null,
    copy_memory_to_image: @FieldType(ext.Extra, "vkCopyMemoryToImageEXT") = null,
    slots: [2]FrameSlot = @splat(.{}),
    textures: std.AutoHashMapUnmanaged(u64, TexEntry) = .empty,
    canvases: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    dummy: Image = .{},
    // The surface_image lives in t.canvas so ZUI presents it directly.
    backdrop_image: Image = .{},
    backdrop_image_frame: u64 = 0,
    backdrop: [2]Image = @splat(.{}),
    blur_tmp: [2]Image = @splat(.{}),
    backdrop_frame: u64 = 0,
    blur_tmp_frame: u64 = 0,
    blurred: std.ArrayList(u64) = .empty,
    scroll_handles: [2]u64 = .{ 0, 0 },
    scroll_frame: u64 = 0,
    scroll_idx: u1 = 0,
    used: usize = 0,
    next: u64 = 1,
    frame: u64 = 0,

    pub fn surfaceImage(r: *Resources) *Image {
        return &r.t.canvas;
    }
    pub fn slot(r: *Resources) *FrameSlot {
        return &r.slots[r.t.slot];
    }
    pub fn attachmentUsage(r: *const Resources) u32 {
        return if (r.no_cdm) attachment else storage_attachment;
    }
    pub fn retainedUsage(r: *const Resources) u32 {
        return if (r.no_cdm) attachment else retained;
    }
    pub fn sampleUsage(r: *const Resources) u32 {
        return if (r.no_cdm) attachment else storage_retained;
    }
    fn canHostCopy(r: *const Resources) bool {
        return r.host_copy and r.transition_layout != null and r.copy_memory_to_image != null;
    }

    fn hostTransitionToRead(r: *Resources, im: *Image) !void {
        const transition = r.transition_layout orelse return error.MissingVulkanFunction;
        const tr = vk.VkHostImageLayoutTransitionInfo{
            .sType = vk.VK_STRUCTURE_TYPE_HOST_IMAGE_LAYOUT_TRANSITION_INFO_EXT,
            .image = im.handle,
            .oldLayout = im.layout,
            .newLayout = read,
            .subresourceRange = range,
        };
        try check(transition(r.t.device.handle, 1, &tr));
        im.layout = read;
    }

    fn hostCopyBox(r: *Resources, im: *Image, box: UploadRect, bytes: []const u8, stride: usize, bpp: usize) !void {
        const copy_fn = r.copy_memory_to_image orelse return error.MissingVulkanFunction;
        const row = @as(usize, box.w) * bpp;
        if (stride % bpp == 0) {
            const region = vk.VkMemoryToImageCopy{
                .sType = vk.VK_STRUCTURE_TYPE_MEMORY_TO_IMAGE_COPY_EXT,
                .pHostPointer = bytes.ptr,
                .memoryRowLength = @intCast(stride / bpp),
                .memoryImageHeight = 0,
                .imageSubresource = layers,
                .imageOffset = .{ .x = @intCast(box.x), .y = @intCast(box.y), .z = 0 },
                .imageExtent = .{ .width = box.w, .height = box.h, .depth = 1 },
            };
            const info = vk.VkCopyMemoryToImageInfo{
                .sType = vk.VK_STRUCTURE_TYPE_COPY_MEMORY_TO_IMAGE_INFO_EXT,
                .dstImage = im.handle,
                .dstImageLayout = read,
                .regionCount = 1,
                .pRegions = &region,
            };
            try check(copy_fn(r.t.device.handle, &info));
            return;
        }
        const packed_buf = try alloc.alloc(u8, row * box.h);
        defer alloc.free(packed_buf);
        for (0..box.h) |y| @memcpy(packed_buf[y * row ..][0..row], bytes[y * stride ..][0..row]);
        const region = vk.VkMemoryToImageCopy{
            .sType = vk.VK_STRUCTURE_TYPE_MEMORY_TO_IMAGE_COPY_EXT,
            .pHostPointer = packed_buf.ptr,
            .memoryRowLength = 0,
            .memoryImageHeight = 0,
            .imageSubresource = layers,
            .imageOffset = .{ .x = @intCast(box.x), .y = @intCast(box.y), .z = 0 },
            .imageExtent = .{ .width = box.w, .height = box.h, .depth = 1 },
        };
        const info = vk.VkCopyMemoryToImageInfo{
            .sType = vk.VK_STRUCTURE_TYPE_COPY_MEMORY_TO_IMAGE_INFO_EXT,
            .dstImage = im.handle,
            .dstImageLayout = read,
            .regionCount = 1,
            .pRegions = &region,
        };
        try check(copy_fn(r.t.device.handle, &info));
    }

    fn hostZeroImage(r: *Resources, im: *Image, width: u32, height: u32, bpp: usize) !void {
        const copy_fn = r.copy_memory_to_image orelse return error.MissingVulkanFunction;
        const full_row = @as(usize, width) * bpp;
        var stack_zeros: [65536]u8 = @splat(0);
        const heap_zeros: ?[]u8 = if (full_row > stack_zeros.len) try alloc.alloc(u8, full_row) else null;
        defer if (heap_zeros) |buf| alloc.free(buf);
        if (heap_zeros) |buf| @memset(buf, 0);
        const buf: []const u8 = if (heap_zeros) |h| h else &stack_zeros;
        const rows_per_chunk: u32 = @intCast(@max(@as(usize, 1), buf.len / full_row));
        var y: u32 = 0;
        while (y < height) {
            const chunk_h = @min(rows_per_chunk, height - y);
            const region = vk.VkMemoryToImageCopy{
                .sType = vk.VK_STRUCTURE_TYPE_MEMORY_TO_IMAGE_COPY_EXT,
                .pHostPointer = buf.ptr,
                .memoryRowLength = 0,
                .memoryImageHeight = 0,
                .imageSubresource = layers,
                .imageOffset = .{ .x = 0, .y = @intCast(y), .z = 0 },
                .imageExtent = .{ .width = width, .height = chunk_h, .depth = 1 },
            };
            const info = vk.VkCopyMemoryToImageInfo{
                .sType = vk.VK_STRUCTURE_TYPE_COPY_MEMORY_TO_IMAGE_INFO_EXT,
                .dstImage = im.handle,
                .dstImageLayout = read,
                .regionCount = 1,
                .pRegions = &region,
            };
            try check(copy_fn(r.t.device.handle, &info));
            y += chunk_h;
        }
    }

    pub fn begin(r: *Resources, backend: *ext.VkBackend) !void {
        r.no_cdm = backend.no_cdm;
        r.host_copy = backend.host_copy;
        r.transition_layout = backend.extra.vkTransitionImageLayoutEXT;
        r.copy_memory_to_image = backend.extra.vkCopyMemoryToImageEXT;
        try r.slot().reset(backend);
        r.frame += 1;
        r.used = 0;
        if (r.dummy.handle == null) {
            if (r.canHostCopy()) {
                var dummy = try Image.create(
                    r.t.device,
                    .{ .width = 1, .height = 1 },
                    formats[2],
                    vk.VK_IMAGE_USAGE_SAMPLED_BIT | vk.VK_IMAGE_USAGE_HOST_TRANSFER_BIT_EXT,
                );
                errdefer dummy.destroy(r.t.device);
                try r.hostTransitionToRead(&dummy);
                const zero_px = [4]u8{ 0, 0, 0, 0 };
                try r.hostCopyBox(&dummy, .{ .x = 0, .y = 0, .w = 1, .h = 1 }, &zero_px, 4, 4);
                r.dummy = dummy;
            } else {
                var dummy = try Image.create(r.t.device, .{ .width = 1, .height = 1 }, formats[2], vk.VK_IMAGE_USAGE_SAMPLED_BIT | vk.VK_IMAGE_USAGE_TRANSFER_DST_BIT);
                errdefer dummy.destroy(r.t.device);
                try r.zero(&dummy);
                try move(r.t, &dummy, read);
                r.dummy = dummy;
            }
        }
        const surface_usage: u32 = if (r.no_cdm and !backend.has_window)
            attachment | vk.VK_IMAGE_USAGE_TRANSFER_SRC_BIT
        else
            r.retainedUsage();
        try r.fit(r.surfaceImage(), r.t.width, r.t.height, surface_usage);
    }

    fn zero(r: *Resources, im: *Image) !void {
        try move(r.t, im, dst);
        const cb = if (r.t.recording) r.t.slots[r.t.slot].commands else try r.t.commands();
        r.t.device.d.vkCmdClearColorImage(cb, im.handle, dst, &.{ .float32 = @splat(0) }, 1, &range);
    }

    pub fn fit(r: *Resources, im: *Image, width: u32, height: u32, usage: u32) !void {
        return r.fitFormat(im, width, height, bgra, usage);
    }

    pub fn fitFormat(r: *Resources, im: *Image, width: u32, height: u32, format: vk.VkFormat, usage: u32) !void {
        if (im.width == width and im.height == height) return;
        if (width == 0 or height == 0) return error.InvalidExtent;
        const retired = &r.slot().retired_images;
        try retired.ensureUnusedCapacity(alloc, 1);
        const fresh = try Image.create(r.t.device, .{ .width = width, .height = height }, format, usage);
        if (im.handle != null) retired.appendAssumeCapacity(im.*);
        im.* = fresh;
    }

    pub fn fitPair(r: *Resources, pair: *[2]Image, width: u32, height: u32, headroom: bool) !void {
        if (width == 0 or height == 0) return error.InvalidExtent;
        const w = if (headroom) @max(pair[0].width, if (pair[0].width != 0 and width > pair[0].width) width +| width / 4 else width) else width;
        const h = if (headroom) @max(pair[0].height, if (pair[0].height != 0 and height > pair[0].height) height +| height / 4 else height) else height;
        for (pair) |*im| try r.fitFormat(im, @min(w, r.max_dim), @min(h, r.max_dim), rgba, r.attachmentUsage());
    }

    pub fn fitSingleStorage(r: *Resources, im: *Image, width: u32, height: u32, headroom: bool) !void {
        if (width == 0 or height == 0) return error.InvalidExtent;
        const w = @max(im.width, if (headroom and im.width != 0 and width > im.width) width +| width / 4 else width);
        const h = @max(im.height, if (headroom and im.height != 0 and height > im.height) height +| height / 4 else height);
        try r.fitFormat(im, @min(w, r.max_dim), @min(h, r.max_dim), rgba, r.attachmentUsage());
    }

    fn insert(r: *Resources, entry: TexEntry) !u64 {
        const handle = r.next;
        try r.textures.put(alloc, handle, entry);
        r.next += 1;
        return handle;
    }

    pub fn resolve(r: *Resources, handle: u64) !*Image {
        if (handle == 0) return &r.dummy;
        const e = r.textures.getPtr(handle) orelse return error.InvalidHandle;
        e.last_frame = r.frame;
        return &e.image;
    }

    pub fn uploadImage(r: *Resources, old: u64, width: u32, height: u32, fmt: u32, box: UploadRect, bytes: []const u8, stride: usize) !u64 {
        if (fmt >= formats.len or box.w == 0 or box.h == 0 or box.x > width or box.w > width - box.x or box.y > height or box.h > height - box.y) return error.InvalidUpload;
        const bpp = [_]usize{ 1, 2, 4, 4 };
        const row = @as(usize, box.w) * bpp[fmt];
        if (stride < row or bytes.len < row or (box.h - 1) > (bytes.len - row) / stride) return error.ShortUpload;
        if (r.canHostCopy()) {
            var handle = old;
            if (handle == 0) {
                var im = try Image.create(
                    r.t.device,
                    .{ .width = width, .height = height },
                    formats[fmt],
                    vk.VK_IMAGE_USAGE_HOST_TRANSFER_BIT_EXT | vk.VK_IMAGE_USAGE_SAMPLED_BIT,
                );
                errdefer im.destroy(r.t.device);
                handle = try r.insert(.{ .image = im, .format = formats[fmt], .kind = .texture, .id = r.next, .last_frame = r.frame });
            }
            const e = r.textures.getPtr(handle) orelse return error.InvalidHandle;
            const im = &e.image;
            if (e.kind != .texture or im.width != width or im.height != height or e.format != formats[fmt]) return error.InvalidUpload;
            if (im.layout == vk.VK_IMAGE_LAYOUT_UNDEFINED) {
                try r.hostTransitionToRead(im);
                if (box.w != width or box.h != height) try r.hostZeroImage(im, width, height, bpp[fmt]);
            }
            try r.hostCopyBox(im, box, bytes, stride, bpp[fmt]);
            e.last_frame = r.frame;
            e.revision +%= 1;
            return handle;
        }
        const span = try r.slot().reserve(r.t.device, row * box.h, 4);
        for (0..box.h) |y| @memcpy(span.bytes[y * row ..][0..row], bytes[y * stride ..][0..row]);
        var handle = old;
        if (handle == 0) {
            var im = try Image.create(r.t.device, .{ .width = width, .height = height }, formats[fmt], vk.VK_IMAGE_USAGE_TRANSFER_DST_BIT | vk.VK_IMAGE_USAGE_SAMPLED_BIT);
            errdefer im.destroy(r.t.device);
            handle = try r.insert(.{ .image = im, .format = formats[fmt], .kind = .texture, .id = r.next, .last_frame = r.frame });
        }
        const e = r.textures.getPtr(handle) orelse return error.InvalidHandle;
        const im = &e.image;
        if (e.kind != .texture or im.width != width or im.height != height or e.format != formats[fmt]) return error.InvalidUpload;
        if (im.layout == vk.VK_IMAGE_LAYOUT_UNDEFINED and (box.w != width or box.h != height)) try r.zero(im);
        try move(r.t, im, dst);
        const copy = vk.VkBufferImageCopy{
            .bufferOffset = span.info.offset,
            .imageSubresource = layers,
            .imageOffset = .{ .x = @intCast(box.x), .y = @intCast(box.y) },
            .imageExtent = .{ .width = box.w, .height = box.h, .depth = 1 },
        };
        const cb = if (r.t.recording) r.t.slots[r.t.slot].commands else try r.t.commands();
        r.t.device.d.vkCmdCopyBufferToImage(cb, span.info.buffer, im.handle, dst, 1, &copy);
        try move(r.t, im, read);
        e.last_frame = r.frame;
        e.revision +%= 1;
        return handle;
    }

    pub fn canvas(r: *Resources, id: u64, w: u32, h: u32) !u64 {
        const usage: u32 = if (r.no_cdm) attachment else attachment | vk.VK_IMAGE_USAGE_TRANSFER_SRC_BIT;
        if (r.canvases.get(id)) |handle| {
            try r.fit(try r.resolve(handle), w, h, usage);
            return handle;
        }
        try r.canvases.ensureUnusedCapacity(alloc, 1);
        var im: Image = .{};
        try r.fit(&im, w, h, usage);
        errdefer im.destroy(r.t.device);
        const handle = try r.insert(.{ .image = im, .format = bgra, .kind = .canvas, .last_frame = r.frame, .id = id });
        r.canvases.putAssumeCapacity(id, handle);
        return handle;
    }

    fn createMaskImage(r: *Resources, w: u32, h: u32) !struct { image: Image, att_view: vk.VkImageView } {
        const d = r.t.device;
        var im = try Image.create(d, .{ .width = w, .height = h }, r8, attachment);
        errdefer im.destroy(d);
        // Identity-swizzled view for color attachment writes; swizzle .a = .r for sampling
        // so fragment.spv's clipCoverage (.a) reads single-channel R8 masks identically to BGRA8.
        const att_view = im.view;
        var sample_view: vk.VkImageView = null;
        try check(d.d.vkCreateImageView(d.handle, &.{
            .sType = vk.VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
            .image = im.handle,
            .viewType = vk.VK_IMAGE_VIEW_TYPE_2D,
            .format = r8,
            .components = .{
                .r = vk.VK_COMPONENT_SWIZZLE_R,
                .g = vk.VK_COMPONENT_SWIZZLE_R,
                .b = vk.VK_COMPONENT_SWIZZLE_R,
                .a = vk.VK_COMPONENT_SWIZZLE_R,
            },
            .subresourceRange = range,
        }, null, &sample_view));
        im.view = sample_view;
        return .{ .image = im, .att_view = att_view };
    }

    pub fn maskCanvas(r: *Resources, id: u64, w: u32, h: u32) !u64 {
        if (w == 0 or h == 0) return error.InvalidExtent;
        if (r.canvases.get(id)) |handle| {
            const entry = r.textures.getPtr(handle).?;
            entry.last_frame = r.frame;
            if (entry.image.width == w and entry.image.height == h and entry.kind == .mask_canvas) return handle;
            const retired = &r.slot().retired_images;
            try retired.ensureUnusedCapacity(alloc, 2);
            const made = try r.createMaskImage(w, h);
            if (entry.att_view != null) retired.appendAssumeCapacity(.{ .view = entry.att_view });
            if (entry.image.handle != null) retired.appendAssumeCapacity(entry.image);
            entry.image = made.image;
            entry.att_view = made.att_view;
            entry.format = r8;
            entry.kind = .mask_canvas;
            return handle;
        }
        try r.canvases.ensureUnusedCapacity(alloc, 1);
        const made = try r.createMaskImage(w, h);
        errdefer {
            r.t.device.d.vkDestroyImageView(r.t.device.handle, made.att_view, null);
            var owned = made.image;
            owned.destroy(r.t.device);
        }
        const handle = try r.insert(.{ .image = made.image, .att_view = made.att_view, .format = r8, .kind = .mask_canvas, .last_frame = r.frame, .id = id });
        r.canvases.putAssumeCapacity(id, handle);
        return handle;
    }

    pub fn blurOutput(r: *Resources, w: u32, h: u32) !u64 {
        if (r.used == r.blurred.items.len) {
            try r.blurred.ensureUnusedCapacity(alloc, 1);
            const handle = try r.insert(.{ .image = .{}, .kind = .blurred, .id = r.next, .format = rgba, .last_frame = r.frame });
            r.blurred.appendAssumeCapacity(handle);
        }
        const handle = r.blurred.items[r.used];
        try r.fitFormat(try r.resolve(handle), w, h, rgba, r.attachmentUsage());
        r.used += 1;
        return handle;
    }

    /// Ping-pong BGRA8 offscreen scroll layer cache for GPU scroll-blit.
    /// Uses `.blurred` kind so `sweep`/`sweepCanvases` never evict it and `deinit` frees it.
    pub fn scrollSlot(r: *Resources, slot_idx: u1, w: u32, h: u32) !u64 {
        if (w == 0 or h == 0) return error.InvalidExtent;
        if (r.scroll_handles[slot_idx] == 0) {
            r.scroll_handles[slot_idx] = try r.insert(.{ .image = .{}, .kind = .blurred, .id = r.next, .format = bgra, .last_frame = r.frame });
        }
        const handle = r.scroll_handles[slot_idx];
        r.scroll_frame = r.frame;
        try r.fitFormat(try r.resolve(handle), @min(w, r.max_dim), @min(h, r.max_dim), bgra, r.retainedUsage());
        return handle;
    }

    pub fn hasScrollLayer(r: *const Resources) bool {
        const handle = r.scroll_handles[r.scroll_idx];
        if (handle == 0) return false;
        const entry = r.textures.get(handle) orelse return false;
        return entry.image.handle != null;
    }

    pub fn hasTransientMemory(r: *const Resources) bool {
        for (r.scroll_handles) |h| if (h != 0) return true;
        for (r.backdrop) |im| if (im.handle != null) return true;
        for (r.blur_tmp) |im| if (im.handle != null) return true;
        if (r.blurred.items.len > 0) return true;
        for (r.slots) |slot_item| {
            var total: usize = 0;
            for (slot_item.hosts.items) |buf| total += buf.size;
            if (total > FrameSlot.steady_host_cap) return true;
        }
        return false;
    }

    fn retireOrDestroyImage(r: *Resources, im: *Image, immediate: bool) !void {
        if (im.handle == null and im.view == null) return;
        if (immediate) {
            im.destroy(r.t.device);
        } else {
            const retired = &r.slot().retired_images;
            try retired.ensureUnusedCapacity(alloc, 1);
            retired.appendAssumeCapacity(im.*);
            im.* = .{};
        }
    }

    pub fn releaseBackdropImage(r: *Resources, immediate: bool) !void {
        try r.retireOrDestroyImage(&r.backdrop_image, immediate);
    }

    pub fn releaseScrollLayers(r: *Resources, immediate: bool) !void {
        for (&r.scroll_handles) |*slot_h| {
            const h = slot_h.*;
            if (h == 0) continue;
            slot_h.* = 0;
            if (r.textures.fetchRemove(h)) |gone| {
                var im = gone.value.image;
                try r.retireOrDestroyImage(&im, immediate);
            }
        }
        r.scroll_idx = 0;
    }

    /// Reclaim idle GPU scratch targets (`scroll_handles`, `backdrop`, `blur_tmp`,
    /// `blurred`, stale `.canvas`/`.mask_canvas`, and oversized upload staging buffers).
    /// When `immediate` is true, the caller guarantees all GPU submissions are idle.
    pub fn trimTransient(r: *Resources, max_idle: u64, force_scratch: bool, release_all_hosts: bool, immediate: bool) !void {
        if (force_scratch or r.frame -| r.scroll_frame > max_idle) {
            try r.releaseScrollLayers(immediate);
        }
        if (force_scratch or r.frame -| r.backdrop_frame > max_idle) {
            for (&r.backdrop) |*im| try r.retireOrDestroyImage(im, immediate);
        }
        if (force_scratch or r.frame -| r.blur_tmp_frame > max_idle) {
            for (&r.blur_tmp) |*im| try r.retireOrDestroyImage(im, immediate);
        }
        if (r.blurred.items.len > 0) {
            var all_idle = true;
            for (r.blurred.items) |h| {
                if (r.textures.get(h)) |entry| {
                    if (!force_scratch and r.frame -| entry.last_frame <= max_idle) {
                        all_idle = false;
                        break;
                    }
                }
            }
            if (all_idle) {
                for (r.blurred.items) |h| {
                    if (r.textures.fetchRemove(h)) |gone| {
                        var im = gone.value.image;
                        try r.retireOrDestroyImage(&im, immediate);
                    }
                }
                r.blurred.clearRetainingCapacity();
                r.used = 0;
            }
        }
        try r.sweepCanvases(max_idle);
        if (immediate) {
            const d = r.t.device;
            for (&r.slots) |*s| {
                s.collect(d);
                s.releaseIdleHosts(d, if (release_all_hosts) 0 else FrameSlot.steady_host_cap);
            }
        }
    }

    pub fn drop(r: *Resources, handle: u64) !void {
        const e = r.textures.get(handle) orelse return;
        if (e.kind == .blurred) return;
        const retired = &r.slot().retired_images;
        try retired.ensureUnusedCapacity(alloc, 2);
        if (e.att_view != null) retired.appendAssumeCapacity(.{ .view = e.att_view });
        retired.appendAssumeCapacity(e.image);
        if (e.kind == .canvas or e.kind == .mask_canvas) _ = r.canvases.remove(e.id);
        _ = r.textures.remove(handle);
    }

    pub fn sweep(r: *Resources, max_idle: u64) !void {
        return r.sweepKind(max_idle, true);
    }

    /// Reclaim only renderer-owned offscreen targets (`.canvas` and `.mask_canvas`),
    /// which are keyed by `id` in `r.canvases` and transparently recreated on demand.
    /// Externally owned `.texture` handles (glyph atlases, wallpapers, avatars, images)
    /// are explicitly managed by their owners and must never be silently invalidated.
    pub fn sweepCanvases(r: *Resources, max_idle: u64) !void {
        return r.sweepKind(max_idle, false);
    }

    fn sweepKind(r: *Resources, max_idle: u64, include_textures: bool) !void {
        // Collect stale handles first so removing from `textures` during iteration is always safe.
        var stale: [64]u64 = undefined;
        while (true) {
            var n: usize = 0;
            var iter = r.textures.iterator();
            while (iter.next()) |e| {
                if (e.value_ptr.kind == .blurred) continue;
                if (!include_textures and e.value_ptr.kind == .texture) continue;
                if (r.frame -| e.value_ptr.last_frame > max_idle) {
                    stale[n] = e.key_ptr.*;
                    n += 1;
                    if (n == stale.len) break;
                }
            }
            if (n == 0) break;
            for (stale[0..n]) |handle| try r.drop(handle);
        }
    }

    pub fn deinit(r: *Resources) void {
        const d = r.t.device;
        for (&r.slots) |*s| s.deinit(d);
        var iter = r.textures.valueIterator();
        while (iter.next()) |entry| {
            if (entry.att_view != null) d.d.vkDestroyImageView(d.handle, entry.att_view, null);
            entry.image.destroy(d);
        }
        r.textures.deinit(alloc);
        r.canvases.deinit(alloc);
        r.blurred.deinit(alloc);
        for (&r.backdrop) |*im| im.destroy(d);
        for (&r.blur_tmp) |*im| im.destroy(d);
        r.dummy.destroy(d);
        r.backdrop_image.destroy(d);
    }
};
