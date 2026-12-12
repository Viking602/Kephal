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
pub const layers = vk.VkImageSubresourceLayers{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .layerCount = 1 };
pub const range = vk.VkImageSubresourceRange{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .levelCount = 1, .layerCount = 1 };
pub const attachment = vk.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | vk.VK_IMAGE_USAGE_SAMPLED_BIT;
pub const retained = attachment | vk.VK_IMAGE_USAGE_TRANSFER_SRC_BIT | vk.VK_IMAGE_USAGE_TRANSFER_DST_BIT;
pub const bgra = vk.VK_FORMAT_B8G8R8A8_UNORM;
const formats = [_]vk.VkFormat{ vk.VK_FORMAT_R8_UNORM, vk.VK_FORMAT_R8G8_UNORM, vk.VK_FORMAT_R8G8B8A8_UNORM, bgra };
const host_usage = vk.VK_BUFFER_USAGE_TRANSFER_SRC_BIT | vk.VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | vk.VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT;

pub const UploadRect = extern struct { x: u32, y: u32, w: u32, h: u32 };
pub const TexEntry = struct {
    image: Image,
    format: vk.VkFormat,
    kind: enum { texture, canvas, blurred },
    id: u64,
    last_frame: u64,
    revision: u64 = 0,
    clip_key: ?u64 = null,
};

pub fn move(t: *ext.Target, im: *Image, layout: vk.VkImageLayout) !void {
    // Consecutive writes in the same layout still require a memory dependency.
    if (im.layout != layout or layout == color or layout == dst) {
        try t.barrier(im.handle, range, im.layout, layout);
        im.layout = layout;
    }
}

pub const Span = struct { info: vk.VkDescriptorBufferInfo, bytes: []u8 };

pub const FrameSlot = struct {
    const sets_per_pool = 128;

    hosts: std.ArrayList(Buffer) = .empty,
    pools: std.ArrayList(vk.VkDescriptorPool) = .empty,
    pool_index: usize = 0,
    sets_in_pool: u32 = 0,
    batch_sets: std.AutoHashMapUnmanaged([3]u64, vk.VkDescriptorSet) = .empty,
    scene_sets: std.AutoHashMapUnmanaged([9]u64, vk.VkDescriptorSet) = .empty,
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
        for (s.pools.items) |p| try check(backend.extra.vkResetDescriptorPool(d.handle, p, 0));
        if (s.hosts.items.len > 1) {
            var total: usize = 0;
            for (s.hosts.items) |*buf| {
                total += buf.size;
                buf.destroy(d);
            }
            s.hosts.clearRetainingCapacity();
            s.hosts.appendAssumeCapacity(try Buffer.create(d, total, host_usage, false));
        }
        for (s.hosts.items) |*buf| buf.used = 0;
    }

    pub fn deinit(s: *FrameSlot, d: *Device) void {
        s.collect(d);
        for (s.hosts.items) |*buf| buf.destroy(d);
        for (s.pools.items) |p| d.d.vkDestroyDescriptorPool(d.handle, p, null);
        s.batch_sets.deinit(alloc);
        s.scene_sets.deinit(alloc);
        inline for (.{ &s.hosts, &s.pools, &s.retired_images, &s.retired_buffers }) |list| list.deinit(alloc);
    }

    pub fn reserve(s: *FrameSlot, d: *Device, size: usize, alignment: usize) !Span {
        for (s.hosts.items) |*buf| {
            const off = std.mem.alignForward(usize, buf.used, alignment);
            if (off <= buf.size and size <= buf.size - off) return take(buf, off, size);
        }
        try s.hosts.ensureUnusedCapacity(alloc, 1);
        s.hosts.appendAssumeCapacity(try Buffer.create(d, @max(65536, size), host_usage, false));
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
    slots: [2]FrameSlot = @splat(.{}),
    textures: std.AutoHashMapUnmanaged(u64, TexEntry) = .empty,
    canvases: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    dummy: Image = .{},
    // The surface_image lives in t.canvas so ZUI presents it directly.
    backdrop_image: Image = .{},
    backdrop: [2]Image = @splat(.{}),
    blur_tmp: [2]Image = @splat(.{}),
    blurred: std.ArrayList(u64) = .empty,
    used: usize = 0,
    next: u64 = 1,
    frame: u64 = 0,

    pub fn surfaceImage(r: *Resources) *Image {
        return &r.t.canvas;
    }
    pub fn slot(r: *Resources) *FrameSlot {
        return &r.slots[r.t.slot];
    }

    pub fn begin(r: *Resources, backend: *ext.VkBackend) !void {
        try r.slot().reset(backend);
        r.frame += 1;
        r.used = 0;
        if (r.dummy.handle == null) {
            var dummy = try Image.create(r.t.device, .{ .width = 1, .height = 1 }, formats[2], vk.VK_IMAGE_USAGE_SAMPLED_BIT | vk.VK_IMAGE_USAGE_TRANSFER_DST_BIT);
            errdefer dummy.destroy(r.t.device);
            try r.zero(&dummy);
            try move(r.t, &dummy, read);
            r.dummy = dummy;
        }
        try r.fit(r.surfaceImage(), r.t.width, r.t.height, retained);
    }

    fn zero(r: *Resources, im: *Image) !void {
        try move(r.t, im, dst);
        r.t.device.d.vkCmdClearColorImage(try r.t.commands(), im.handle, dst, &.{ .float32 = @splat(0) }, 1, &range);
    }

    pub fn fit(r: *Resources, im: *Image, width: u32, height: u32, usage: u32) !void {
        if (im.width == width and im.height == height) return;
        if (width == 0 or height == 0) return error.InvalidExtent;
        const retired = &r.slot().retired_images;
        try retired.ensureUnusedCapacity(alloc, 1);
        const fresh = try Image.create(r.t.device, .{ .width = width, .height = height }, bgra, usage);
        if (im.handle != null) retired.appendAssumeCapacity(im.*);
        im.* = fresh;
    }

    pub fn fitPair(r: *Resources, pair: *[2]Image, width: u32, height: u32, headroom: bool) !void {
        if (width == 0 or height == 0) return error.InvalidExtent;
        const w = @max(pair[0].width, if (headroom and pair[0].width != 0 and width > pair[0].width) width +| width / 4 else width);
        const h = @max(pair[0].height, if (headroom and pair[0].height != 0 and height > pair[0].height) height +| height / 4 else height);
        for (pair) |*im| try r.fit(im, @min(w, r.max_dim), @min(h, r.max_dim), attachment);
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
        r.t.device.d.vkCmdCopyBufferToImage(try r.t.commands(), span.info.buffer, im.handle, dst, 1, &copy);
        try move(r.t, im, read);
        e.last_frame = r.frame;
        e.revision +%= 1;
        return handle;
    }

    pub fn canvas(r: *Resources, id: u64, w: u32, h: u32) !u64 {
        if (r.canvases.get(id)) |handle| {
            try r.fit(try r.resolve(handle), w, h, attachment | vk.VK_IMAGE_USAGE_TRANSFER_SRC_BIT);
            return handle;
        }
        try r.canvases.ensureUnusedCapacity(alloc, 1);
        var im: Image = .{};
        try r.fit(&im, w, h, attachment | vk.VK_IMAGE_USAGE_TRANSFER_SRC_BIT);
        errdefer im.destroy(r.t.device);
        const handle = try r.insert(.{ .image = im, .format = bgra, .kind = .canvas, .last_frame = r.frame, .id = id });
        r.canvases.putAssumeCapacity(id, handle);
        return handle;
    }

    pub fn blurOutput(r: *Resources, w: u32, h: u32) !u64 {
        if (r.used == r.blurred.items.len) {
            try r.blurred.ensureUnusedCapacity(alloc, 1);
            const handle = try r.insert(.{ .image = .{}, .kind = .blurred, .id = r.next, .format = bgra, .last_frame = r.frame });
            r.blurred.appendAssumeCapacity(handle);
        }
        const handle = r.blurred.items[r.used];
        try r.fit(try r.resolve(handle), w, h, attachment);
        r.used += 1;
        return handle;
    }

    pub fn drop(r: *Resources, handle: u64) !void {
        const e = r.textures.get(handle) orelse return;
        if (e.kind == .blurred) return;
        try r.slot().retired_images.append(alloc, e.image);
        if (e.kind == .canvas) _ = r.canvases.remove(e.id);
        _ = r.textures.remove(handle);
    }

    pub fn sweep(r: *Resources, max_idle: u64) !void {
        var iter = r.textures.iterator();
        while (iter.next()) |e| {
            if (r.frame - e.value_ptr.last_frame > max_idle) try r.drop(e.key_ptr.*);
        }
    }

    pub fn deinit(r: *Resources) void {
        const d = r.t.device;
        for (&r.slots) |*s| s.deinit(d);
        var iter = r.textures.valueIterator();
        while (iter.next()) |entry| entry.image.destroy(d);
        r.textures.deinit(alloc);
        r.canvases.deinit(alloc);
        r.blurred.deinit(alloc);
        for (&r.backdrop) |*im| im.destroy(d);
        for (&r.blur_tmp) |*im| im.destroy(d);
        r.dummy.destroy(d);
        r.backdrop_image.destroy(d);
    }
};
