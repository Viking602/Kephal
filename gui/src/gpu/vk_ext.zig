const std = @import("std");
const vk = @import("vulkan");
const zui = @import("zui");
const builtin = @import("builtin");

pub const alloc = std.heap.c_allocator;
pub const Target = std.meta.Child(@FieldType(zui.Canvas, "target"));
pub const Device = std.meta.Child(@FieldType(Target, "device"));
pub const Image = @FieldType(Target, "canvas");
pub const Buffer = @FieldType(std.meta.Child(@FieldType(Target, "slots")), "staging");

pub fn check(result: vk.VkResult) !void {
    if (result != vk.VK_SUCCESS) return error.VulkanFailed;
}

fn Pfn(comptime name: []const u8) type {
    return @typeInfo(@field(vk, "PFN_" ++ name)).optional.child;
}

fn proc(get: anytype, owner: anytype, comptime name: [:0]const u8) !Pfn(name) {
    return @ptrCast(get(owner, name) orelse return error.MissingVulkanFunction);
}

// Headless devices never enter the target's WSI methods. Those extension
// commands are unavailable on a device created without VK_KHR_swapchain.
fn coreTable(comptime T: type, get: anytype, owner: anytype) !T {
    var table: T = undefined;
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        if (comptime !std.mem.endsWith(u8, name, "KHR"))
            @field(table, name) = try proc(get, owner, name);
    }
    return table;
}

fn fullTable(comptime T: type, get: anytype, owner: anytype) !T {
    var table: T = undefined;
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        @field(table, name) = try proc(get, owner, name);
    }
    return table;
}

pub const Extra = struct {
    vkResetDescriptorPool: Pfn("vkResetDescriptorPool"),
    vkCmdClearAttachments: Pfn("vkCmdClearAttachments"),
    vkCreatePipelineCache: Pfn("vkCreatePipelineCache"),
    vkDestroyPipelineCache: Pfn("vkDestroyPipelineCache"),
    vkGetPipelineCacheData: Pfn("vkGetPipelineCacheData"),
    vkCreateComputePipelines: Pfn("vkCreateComputePipelines"),
    vkCmdDispatch: Pfn("vkCmdDispatch"),
    vkTransitionImageLayoutEXT: ?Pfn("vkTransitionImageLayoutEXT") = null,
    vkCopyMemoryToImageEXT: ?Pfn("vkCopyMemoryToImageEXT") = null,
};

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;
extern "c" fn clock_gettime_nsec_np(clock_id: c_int) u64;

fn monotonicNs() u64 {
    if (comptime builtin.os.tag == .macos) {
        return clock_gettime_nsec_np(8); // CLOCK_UPTIME_RAW
    }
    return 0;
}

fn loadExtra(d: *Device, host_copy: bool) !Extra {
    const get = d.i.vkGetDeviceProcAddr;
    var extra = Extra{
        .vkResetDescriptorPool = try proc(get, d.handle, "vkResetDescriptorPool"),
        .vkCmdClearAttachments = try proc(get, d.handle, "vkCmdClearAttachments"),
        .vkCreatePipelineCache = try proc(get, d.handle, "vkCreatePipelineCache"),
        .vkDestroyPipelineCache = try proc(get, d.handle, "vkDestroyPipelineCache"),
        .vkGetPipelineCacheData = try proc(get, d.handle, "vkGetPipelineCacheData"),
        .vkCreateComputePipelines = try proc(get, d.handle, "vkCreateComputePipelines"),
        .vkCmdDispatch = try proc(get, d.handle, "vkCmdDispatch"),
    };
    if (host_copy) {
        if (get(d.handle, "vkTransitionImageLayoutEXT")) |raw| extra.vkTransitionImageLayoutEXT = @ptrCast(raw);
        if (get(d.handle, "vkCopyMemoryToImageEXT")) |raw| extra.vkCopyMemoryToImageEXT = @ptrCast(raw);
    }
    return extra;
}

fn envAllowCdm() bool {
    const raw = getenv("KEPHAL_VK_ALLOW_CDM") orelse return false;
    return std.mem.eql(u8, std.mem.span(raw), "1");
}

/// On macOS / Apple Silicon, MoltenVK 1.4 enables Metal Tier-2 Argument Buffers
/// by default, which causes AGXMetal to allocate ~160 MB of unused bindless GPU
/// heap slabs on the first vkQueueSubmit even though Kephal binds only 2–5
/// direct descriptors per shader. Disable argument buffers unless the user
/// explicitly configured MVK_CONFIG_USE_METAL_ARGUMENT_BUFFERS in the environment.
fn configureMoltenVk() void {
    if (comptime builtin.os.tag == .macos) {
        _ = setenv("MVK_CONFIG_USE_METAL_ARGUMENT_BUFFERS", "0", 0);
    }
}

pub const VkBackend = struct {
    canvas: ?*zui.Canvas,
    target: *Target,
    device: *Device,
    extra: Extra,
    props: vk.VkPhysicalDeviceProperties,
    timestamp_mask: u64,
    has_window: bool = false,
    owned_wsi: bool = false,
    /// When true on Apple Silicon / MoltenVK, avoid all MTLBlitCommandEncoder
    /// and MTLComputeCommandEncoder operations (timestamps, vkCmdCopyImage,
    /// vkCmdCopyBufferToImage, vkCmdClearColorImage, compute blur) so AGXMetal
    /// never allocates its ~160 MB Compute/DMA (CDM) firmware context.
    no_cdm: bool = false,
    /// True when VK_EXT_host_image_copy is enabled and loaded on this device.
    host_copy: bool = false,
    /// Wall-clock submit-to-fence timing fallback when GPU timestamp queries
    /// are omitted to avoid the Apple Silicon AGX CDM context.
    submit_ns: [2]u64 = .{ 0, 0 },
    complete_ns: [2]u64 = .{ 0, 0 },
    /// Retained CAMetalLayer handle on macOS owned WSI so VkSurfaceKHR can be
    /// cleanly recreated after display hot-unplug / VK_ERROR_SURFACE_LOST_KHR.
    metal_layer: ?*anyopaque = null,
    consecutive_busy: u32 = 0,
    surface_lost: bool = false,

    pub fn open(surface: ?zui.Surface, width: u32, height: u32, scale: f32) !VkBackend {
        if (width == 0 or height == 0) return error.InvalidExtent;
        configureMoltenVk();
        const mac_wsi = comptime builtin.os.tag == .macos;
        if (mac_wsi and surface != null) {
            const opened = try openMacosWindowTarget(surface.?, width, height);
            errdefer closeOwnedTarget(opened.target, true);
            const t = opened.target;
            const d = t.device;
            const extra = try loadExtra(d, opened.host_copy);
            const has_hic = opened.host_copy and extra.vkTransitionImageLayoutEXT != null and extra.vkCopyMemoryToImageEXT != null;
            const no_cdm = has_hic and !envAllowCdm();
            if (!no_cdm) {
                try check(d.d.vkCreateQueryPool(d.handle, &.{
                    .sType = vk.VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO,
                    .queryType = vk.VK_QUERY_TYPE_TIMESTAMP,
                    .queryCount = 4,
                }, null, &t.timer));
            }
            // Double-buffered swapchain saves one full-resolution IOSurface (~52.5 MB on 5K).
            t.images = 2;
            t.mailbox = false;
            var props: vk.VkPhysicalDeviceProperties = undefined;
            d.i.vkGetPhysicalDeviceProperties(d.physical, &props);
            var count: u32 = 0;
            d.i.vkGetPhysicalDeviceQueueFamilyProperties(d.physical, &count, null);
            const queues = try alloc.alloc(vk.VkQueueFamilyProperties, count);
            defer alloc.free(queues);
            d.i.vkGetPhysicalDeviceQueueFamilyProperties(d.physical, &count, queues.ptr);
            const bits = queues[d.family].timestampValidBits;
            return .{
                .canvas = null,
                .target = t,
                .device = d,
                .props = props,
                .timestamp_mask = if (bits > 0) @as(u64, std.math.maxInt(u64)) >> @as(u6, @intCast(64 - bits)) else 0,
                .extra = extra,
                .has_window = true,
                .owned_wsi = true,
                .no_cdm = no_cdm,
                .host_copy = has_hic,
                .metal_layer = surface.?.window,
            };
        }
        const canvas = if (surface) |s| try zui.Canvas.open(alloc, s, .{ .width = width, .height = height, .scale = scale }) else null;
        errdefer if (canvas) |c| c.close();
        const headless = if (canvas == null) try headlessTarget(width, height) else null;
        errdefer if (headless) |h| closeOwnedTarget(h.target, false);
        const t = if (canvas) |c| c.target else headless.?.target;
        t.images = 3;
        // Windows already paces submissions against the monitor. MAILBOX
        // can block vkQueuePresentKHR for several refreshes on that path.
        t.mailbox = builtin.os.tag != .windows;
        const d = t.device;
        var props: vk.VkPhysicalDeviceProperties = undefined;
        d.i.vkGetPhysicalDeviceProperties(d.physical, &props);
        var count: u32 = 0;
        d.i.vkGetPhysicalDeviceQueueFamilyProperties(d.physical, &count, null);
        const queues = try alloc.alloc(vk.VkQueueFamilyProperties, count);
        defer alloc.free(queues);
        d.i.vkGetPhysicalDeviceQueueFamilyProperties(d.physical, &count, queues.ptr);
        const bits = queues[d.family].timestampValidBits;
        if (bits == 0) return error.NoTimestamps;
        const dev_hic = if (headless) |h| h.host_copy else false;
        const extra = try loadExtra(d, dev_hic);
        return .{
            .canvas = canvas,
            .target = t,
            .device = d,
            .props = props,
            .timestamp_mask = @as(u64, std.math.maxInt(u64)) >> @as(u6, @intCast(64 - bits)),
            .extra = extra,
            .has_window = canvas != null,
            .owned_wsi = false,
            .no_cdm = false,
            .host_copy = false,
        };
    }

    pub fn close(b: *VkBackend) void {
        if (b.canvas) |c| {
            // Renderer.close has already waited for the device.
            for (b.target.frames) |im| if (im.view != null) b.device.d.vkDestroyImageView(b.device.handle, im.view, null);
            c.close();
        } else {
            b.settle();
            closeOwnedTarget(b.target, b.owned_wsi);
        }
    }

    pub fn ready(b: *VkBackend) bool {
        const t = b.target;
        const s = &t.slots[(t.slot + 1) % t.slots.len];
        return t.recording or !s.pending or b.device.d.vkWaitForFences(b.device.handle, 1, &s.fence, 1, 0) == vk.VK_SUCCESS;
    }

    fn releaseSlotRetired(t: *Target, slot_idx: usize) void {
        const slot = &t.slots[slot_idx];
        for (slot.retired.items) |item| t.destroy(item);
        slot.retired.clearRetainingCapacity();
    }

    fn pollSlotIdle(b: *VkBackend, slot_idx: usize, timeout: u64) !bool {
        const t = b.target;
        const slot = &t.slots[slot_idx];
        if (!slot.pending) return true;
        const d = &b.device.d;
        const result = d.vkWaitForFences(b.device.handle, 1, &slot.fence, 1, timeout);
        if (result == vk.VK_TIMEOUT) return false;
        try check(result);
        try check(d.vkResetFences(b.device.handle, 1, &slot.fence));
        slot.pending = false;
        if (t.timer == null and b.submit_ns[slot_idx] != 0 and b.complete_ns[slot_idx] == 0) {
            b.complete_ns[slot_idx] = @max(@as(u64, 1), monotonicNs() -| b.submit_ns[slot_idx]);
        }
        releaseSlotRetired(t, slot_idx);
        return true;
    }

    pub fn markSurfaceLost(b: *VkBackend) void {
        b.target.stale = true;
        if (b.owned_wsi) b.surface_lost = true;
    }

    pub fn cancelEmptyRecording(b: *VkBackend) void {
        const t = b.target;
        if (!t.recording) return;
        if (b.owned_wsi) {
            const slot = &t.slots[t.slot];
            _ = b.device.d.vkResetCommandPool(b.device.handle, slot.pool, 0);
            t.recording = false;
            return;
        }
        t.send() catch {};
    }

    pub fn settleBounded(b: *VkBackend, timeout_ns: u64) bool {
        const t = b.target;
        if (!b.owned_wsi) {
            for (&t.slots) |*s| {
                if (!s.pending) continue;
                const res = b.device.d.vkWaitForFences(b.device.handle, 1, &s.fence, 1, timeout_ns);
                if (res != vk.VK_SUCCESS) return false;
            }
            t.settle();
            return true;
        }
        if (t.recording) b.send() catch {};
        var all_idle = true;
        for (0..t.slots.len) |idx| {
            const idle = b.pollSlotIdle(idx, timeout_ns) catch false;
            if (!idle) all_idle = false;
        }
        return all_idle;
    }

    pub fn settle(b: *VkBackend) void {
        if (b.has_window) {
            _ = b.settleBounded(interactive_fence_timeout_ns);
            return;
        }
        const t = b.target;
        if (!b.owned_wsi) {
            t.settle();
            return;
        }
        if (t.recording) b.send() catch {};
        for (0..t.slots.len) |idx| _ = b.pollSlotIdle(idx, std.math.maxInt(u64)) catch false;
    }

    pub fn trim(b: *VkBackend) bool {
        const t = b.target;
        if (!b.owned_wsi) return t.trim(0);
        var whole = true;
        for (0..t.slots.len) |idx| {
            const recorded = t.recording and idx == t.slot;
            if (recorded or !(b.pollSlotIdle(idx, 0) catch false)) {
                whole = false;
                continue;
            }
            releaseSlotRetired(t, idx);
        }
        return whole;
    }

    /// Destroy the swapchain and its image views while the GPU is settled (e.g.
    /// window hidden, minimized, occluded, or screen-locked) to release IOSurfaces.
    pub fn destroySwapchain(b: *VkBackend) void {
        if (!b.owned_wsi) return;
        const t = b.target;
        const d = b.device;
        for (t.frames) |*im| {
            if (im.view != null) {
                d.d.vkDestroyImageView(d.handle, im.view, null);
                im.view = null;
            }
        }
        for (t.finished) |sem| {
            if (sem != null) d.d.vkDestroySemaphore(d.handle, sem, null);
        }
        if (t.frames.len != 0) alloc.free(t.frames);
        if (t.finished.len != 0) alloc.free(t.finished);
        t.frames = &.{};
        t.finished = &.{};
        if (t.swapchain != null) {
            d.d.vkDestroySwapchainKHR(d.handle, t.swapchain, null);
            t.swapchain = null;
        }
        t.current = null;
        t.await_image = null;
        t.stale = true;
    }

    pub const Acquired = enum { busy, ready, rebuilt };

    fn recreateOwnedSurface(b: *VkBackend) !void {
        if (comptime builtin.os.tag != .macos) return;
        const layer = b.metal_layer orelse return;
        const t = b.target;
        const d = b.device;
        // Both slots are idle when called from rebuildOwnedSwapchain (after commands()).
        // Release all retired swapchains before destroying VkSurfaceKHR per Vulkan spec.
        for (0..t.slots.len) |idx| releaseSlotRetired(t, idx);
        b.destroySwapchain();
        if (t.surface != null) {
            d.i.vkDestroySurfaceKHR(d.instance, t.surface, null);
            t.surface = null;
        }
        const sci = vk.VkMetalSurfaceCreateInfoEXT{
            .sType = vk.VK_STRUCTURE_TYPE_METAL_SURFACE_CREATE_INFO_EXT,
            .pLayer = layer,
        };
        try check(d.s.vkCreateMetalSurfaceEXT(d.instance, &sci, null, &t.surface));
        b.surface_lost = false;
        b.consecutive_busy = 0;
        t.stale = true;
    }

    fn rebuildOwnedSwapchain(b: *VkBackend) !bool {
        const t = b.target;
        const d = b.device;
        if (comptime builtin.os.tag == .macos) {
            if (b.surface_lost and b.metal_layer != null) try b.recreateOwnedSurface();
        }
        var caps: vk.VkSurfaceCapabilitiesKHR = undefined;
        var cap_res = d.i.vkGetPhysicalDeviceSurfaceCapabilitiesKHR(d.physical, t.surface, &caps);
        if (comptime builtin.os.tag == .macos) {
            if (cap_res == vk.VK_ERROR_SURFACE_LOST_KHR and b.metal_layer != null) {
                try b.recreateOwnedSurface();
                cap_res = d.i.vkGetPhysicalDeviceSurfaceCapabilitiesKHR(d.physical, t.surface, &caps);
            }
        }
        try check(cap_res);
        const fixed = caps.currentExtent.width != std.math.maxInt(u32);
        const extent: vk.VkExtent2D = if (fixed) caps.currentExtent else .{
            .width = std.math.clamp(t.width, caps.minImageExtent.width, caps.maxImageExtent.width),
            .height = std.math.clamp(t.height, caps.minImageExtent.height, caps.maxImageExtent.height),
        };
        if (extent.width == 0 or extent.height == 0) return false;
        // After repeated busy acquires (e.g. display hot-unplug), destroy the old
        // swapchain outright so MoltenVK drops any stale CAMetalDrawable state.
        if (t.swapchain != null and b.consecutive_busy >= 2) {
            for (0..t.slots.len) |idx| releaseSlotRetired(t, idx);
            b.destroySwapchain();
        }
        var wanted = @max(t.images, caps.minImageCount);
        if (caps.maxImageCount != 0) wanted = @min(wanted, caps.maxImageCount);
        const opaque_alpha = vk.VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR;
        const premul_alpha = vk.VK_COMPOSITE_ALPHA_PRE_MULTIPLIED_BIT_KHR;
        const composite_alpha: vk.VkCompositeAlphaFlagBitsKHR = if (caps.supportedCompositeAlpha & opaque_alpha != 0)
            opaque_alpha
        else if (caps.supportedCompositeAlpha & premul_alpha != 0)
            premul_alpha
        else
            opaque_alpha;
        const usage: vk.VkImageUsageFlags = if (b.no_cdm)
            vk.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT
        else
            vk.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | vk.VK_IMAGE_USAGE_TRANSFER_DST_BIT;
        var old = t.swapchain;
        var info = vk.VkSwapchainCreateInfoKHR{
            .sType = vk.VK_STRUCTURE_TYPE_SWAPCHAIN_CREATE_INFO_KHR,
            .surface = t.surface,
            .minImageCount = wanted,
            .imageFormat = vk.VK_FORMAT_B8G8R8A8_UNORM,
            .imageColorSpace = vk.VK_COLOR_SPACE_SRGB_NONLINEAR_KHR,
            .imageExtent = extent,
            .imageArrayLayers = 1,
            .imageUsage = usage,
            .imageSharingMode = vk.VK_SHARING_MODE_EXCLUSIVE,
            .preTransform = vk.VK_SURFACE_TRANSFORM_IDENTITY_BIT_KHR,
            .compositeAlpha = composite_alpha,
            .presentMode = vk.VK_PRESENT_MODE_FIFO_KHR,
            .clipped = 1,
            .oldSwapchain = old,
        };
        const slot = &t.slots[t.slot];
        try slot.retired.ensureUnusedCapacity(alloc, t.frames.len + t.finished.len + 1);
        var swapchain: vk.VkSwapchainKHR = null;
        var create_res = d.d.vkCreateSwapchainKHR(d.handle, &info, null, &swapchain);
        if (comptime builtin.os.tag == .macos) {
            if ((create_res == vk.VK_ERROR_SURFACE_LOST_KHR or create_res == vk.VK_ERROR_NATIVE_WINDOW_IN_USE_KHR) and b.metal_layer != null) {
                try b.recreateOwnedSurface();
                old = null;
                info.surface = t.surface;
                info.oldSwapchain = null;
                create_res = d.d.vkCreateSwapchainKHR(d.handle, &info, null, &swapchain);
            }
        }
        try check(create_res);
        for (t.frames) |*im| {
            if (im.view != null) {
                slot.retired.appendAssumeCapacity(.{ .image = .{ .view = im.view } });
                im.view = null;
            }
        }
        for (t.finished) |sem| {
            if (sem != null) slot.retired.appendAssumeCapacity(.{ .semaphore = sem });
        }
        if (old != null) slot.retired.appendAssumeCapacity(.{ .swapchain = old });
        if (t.frames.len != 0) alloc.free(t.frames);
        if (t.finished.len != 0) alloc.free(t.finished);
        t.frames = &.{};
        t.finished = &.{};
        t.swapchain = swapchain;
        var count: u32 = 0;
        try check(d.d.vkGetSwapchainImagesKHR(d.handle, swapchain, &count, null));
        const handles = try alloc.alloc(vk.VkImage, count);
        defer alloc.free(handles);
        try check(d.d.vkGetSwapchainImagesKHR(d.handle, swapchain, &count, handles.ptr));
        const frames = try alloc.alloc(Image, count);
        const finished = alloc.alloc(vk.VkSemaphore, count) catch |err| {
            alloc.free(frames);
            return err;
        };
        @memset(finished, null);
        t.frames = frames;
        t.finished = finished;
        for (frames, handles[0..count]) |*im, h| {
            im.* = .{ .handle = h, .width = extent.width, .height = extent.height };
        }
        const sem_info = vk.VkSemaphoreCreateInfo{ .sType = vk.VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO };
        for (finished) |*sem| try check(d.d.vkCreateSemaphore(d.handle, &sem_info, null, sem));
        t.stale = false;
        return true;
    }

    pub fn acquire(b: *VkBackend) !Acquired {
        const t = b.target;
        if (b.owned_wsi) {
            if (t.current != null) return .ready;
            _ = try b.commands();
            var rebuilt = false;
            for (0..2) |_| {
                if (t.stale or t.swapchain == null) {
                    if (!try b.rebuildOwnedSwapchain()) return .busy;
                    rebuilt = true;
                }
                const semaphore = t.slots[t.slot].acquired;
                var index: u32 = undefined;
                const result = b.device.d.vkAcquireNextImageKHR(b.device.handle, t.swapchain, 0, semaphore, null, &index);
                switch (result) {
                    vk.VK_SUCCESS, vk.VK_SUBOPTIMAL_KHR => {
                        b.consecutive_busy = 0;
                        b.surface_lost = false;
                        t.stale = result == vk.VK_SUBOPTIMAL_KHR;
                        t.current = index;
                        t.await_image = semaphore;
                        t.frames[index].layout = vk.VK_IMAGE_LAYOUT_UNDEFINED;
                        return if (rebuilt) .rebuilt else .ready;
                    },
                    vk.VK_NOT_READY, vk.VK_TIMEOUT => {
                        b.consecutive_busy +|= 1;
                        if (b.consecutive_busy >= 2) t.stale = true;
                        if (b.consecutive_busy >= 4) b.surface_lost = true;
                        return .busy;
                    },
                    vk.VK_ERROR_OUT_OF_DATE_KHR => t.stale = true,
                    vk.VK_ERROR_SURFACE_LOST_KHR => {
                        t.stale = true;
                        b.surface_lost = true;
                    },
                    else => return error.AcquireFailed,
                }
            }
            return error.AcquireFailed;
        }
        if (!t.stale and t.swapchain != null) {
            // Retain SUBOPTIMAL from acquisition even if presentation succeeds.
            const semaphore = t.slots[t.slot].acquired;
            var index: u32 = undefined;
            const result = b.device.d.vkAcquireNextImageKHR(b.device.handle, t.swapchain, 0, semaphore, null, &index);
            switch (result) {
                vk.VK_SUCCESS, vk.VK_SUBOPTIMAL_KHR => {
                    t.stale = result == vk.VK_SUBOPTIMAL_KHR;
                    t.current = index;
                    t.await_image = semaphore;
                    if (builtin.os.tag == .macos) t.frames[index].layout = vk.VK_IMAGE_LAYOUT_UNDEFINED;
                    return .ready;
                },
                vk.VK_NOT_READY, vk.VK_TIMEOUT => return .busy,
                vk.VK_ERROR_OUT_OF_DATE_KHR, vk.VK_ERROR_SURFACE_LOST_KHR => t.stale = true,
                else => return error.AcquireFailed,
            }
        }
        // Release our views before ZUI retires the associated swapchain.
        // Keep them alive through all previously submitted frames.
        if (t.stale and t.exports.len == 0) {
            try t.hold(t.frames.len);
            for (t.frames) |*im| {
                if (im.view == null) continue;
                t.retire(.{ .image = .{ .view = im.view } });
                im.view = null;
            }
        }
        // ZUI owns swapchain recreation, present mode and per-image semaphores.
        return if (try t.begin()) .rebuilt else .busy;
    }

    pub fn send(b: *VkBackend) !void {
        const t = b.target;
        if (!b.owned_wsi) return t.send();
        if (!t.recording) return;
        const d = &b.device.d;
        const slot = &t.slots[t.slot];
        if (!b.no_cdm and t.timer != null) {
            d.vkCmdWriteTimestamp(slot.commands, vk.VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, t.timer, @intCast(t.slot * 2 + 1));
            slot.timed = true;
        }
        try check(d.vkEndCommandBuffer(slot.commands));
        const wait_stage: vk.VkPipelineStageFlags = if (b.no_cdm)
            vk.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT
        else
            vk.VK_PIPELINE_STAGE_TRANSFER_BIT;
        const at = t.current orelse 0;
        const shown = t.current != null and t.frames[at].layout == vk.VK_IMAGE_LAYOUT_PRESENT_SRC_KHR;
        const signal = if (shown) &t.finished[at] else null;
        const info = vk.VkSubmitInfo{
            .sType = vk.VK_STRUCTURE_TYPE_SUBMIT_INFO,
            .waitSemaphoreCount = @intFromBool(t.await_image != null),
            .pWaitSemaphores = &t.await_image,
            .pWaitDstStageMask = &wait_stage,
            .commandBufferCount = 1,
            .pCommandBuffers = &slot.commands,
            .signalSemaphoreCount = @intFromBool(signal != null),
            .pSignalSemaphores = signal,
        };
        if (t.timer == null) {
            b.submit_ns[t.slot] = monotonicNs();
            b.complete_ns[t.slot] = 0;
        }
        try check(d.vkQueueSubmit(b.device.queue, 1, &info, slot.fence));
        t.await_image = null;
        slot.pending = true;
        t.recording = false;
    }

    /// Queue a swapchain image after the renderer has copied its accumulated
    /// damage. Target.send supplies the acquisition wait and per-image signal.
    pub fn presentCopied(b: *VkBackend, rects: []const vk.VkRectLayerKHR) !void {
        const t = b.target;
        const index = t.current orelse return error.AcquireFailed;
        try b.send();
        t.current = null;
        t.whole = false;
        t.damaged = 0;
        const region = vk.VkPresentRegionKHR{ .rectangleCount = @intCast(rects.len), .pRectangles = rects.ptr };
        const regions = vk.VkPresentRegionsKHR{ .sType = vk.VK_STRUCTURE_TYPE_PRESENT_REGIONS_KHR, .swapchainCount = 1, .pRegions = &region };
        const info = vk.VkPresentInfoKHR{
            .sType = vk.VK_STRUCTURE_TYPE_PRESENT_INFO_KHR,
            .pNext = if (b.device.present_regions and rects.len != 0) &regions else null,
            .waitSemaphoreCount = 1,
            .pWaitSemaphores = &t.finished[index],
            .swapchainCount = 1,
            .pSwapchains = &t.swapchain,
            .pImageIndices = &index,
        };
        const result = b.device.d.vkQueuePresentKHR(b.device.queue, &info);
        if (result == vk.VK_ERROR_SURFACE_LOST_KHR) {
            t.stale = true;
            if (b.owned_wsi) b.surface_lost = true;
        } else if (result == vk.VK_ERROR_OUT_OF_DATE_KHR or result == vk.VK_SUBOPTIMAL_KHR) {
            t.stale = true;
        } else try check(result);
    }

    const interactive_fence_timeout_ns: u64 = 2 * std.time.ns_per_s;

    fn waitSlotFence(b: *VkBackend, fence: vk.VkFence) !void {
        const timeout: u64 = if (b.has_window) interactive_fence_timeout_ns else std.math.maxInt(u64);
        const result = b.device.d.vkWaitForFences(b.device.handle, 1, &fence, 1, timeout);
        if (result == vk.VK_TIMEOUT) return error.GpuTimeout;
        try check(result);
    }

    pub fn commands(b: *VkBackend) !vk.VkCommandBuffer {
        const t = b.target;
        if (b.owned_wsi) {
            if (t.recording) return t.slots[t.slot].commands;
            // Wait for any in-flight GPU work before starting the next frame so
            // host-side image copies (VK_EXT_host_image_copy) never race GPU reads
            // and the double-buffered CAMetalLayer never stalls waiting for a 3rd drawable.
            const next = (t.slot + 1) % t.slots.len;
            if (t.slots[t.slot].pending) {
                if (!try b.pollSlotIdle(t.slot, interactive_fence_timeout_ns)) return error.GpuTimeout;
            }
            if (t.slots[next].pending) {
                if (!try b.pollSlotIdle(next, interactive_fence_timeout_ns)) return error.GpuTimeout;
            }
            const slot = &t.slots[next];
            slot.round +%= 1;
            t.slot = next;
            releaseSlotRetired(t, next);
            const d = &b.device.d;
            try check(d.vkResetCommandPool(b.device.handle, slot.pool, 0));
            try check(d.vkBeginCommandBuffer(slot.commands, &.{
                .sType = vk.VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
                .flags = vk.VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,
            }));
            if (!b.no_cdm and t.timer != null) {
                const first: u32 = @intCast(t.slot * 2);
                d.vkCmdResetQueryPool(slot.commands, t.timer, first, 2);
                d.vkCmdWriteTimestamp(slot.commands, vk.VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, t.timer, first);
            }
            t.recording = true;
            return slot.commands;
        }
        const s = &t.slots[(t.slot + 1) % t.slots.len];
        // Windows FIFO uses the same two independent command, upload and
        // descriptor slots as offscreen rendering. Wait for the slot we are
        // about to reset, allowing the previous submission to finish in parallel.
        if (!t.recording and b.has_window and t.mailbox and t.slots[t.slot].pending)
            try b.waitSlotFence(t.slots[t.slot].fence);
        if (!t.recording and s.pending) try b.waitSlotFence(s.fence);
        return t.commands();
    }

    pub fn time(b: *VkBackend, slot: usize, wait: bool) ?u64 {
        if (b.target.timer == null) {
            if (b.complete_ns[slot] != 0) return b.complete_ns[slot];
            if (b.submit_ns[slot] == 0) return null;
            const elapsed = @max(@as(u64, 1), monotonicNs() -| b.submit_ns[slot]);
            b.complete_ns[slot] = elapsed;
            return elapsed;
        }
        var times: [2]u64 = undefined;
        const flags: u32 = if (wait) vk.VK_QUERY_RESULT_64_BIT | vk.VK_QUERY_RESULT_WAIT_BIT else vk.VK_QUERY_RESULT_64_BIT;
        if (b.device.d.vkGetQueryPoolResults(b.device.handle, b.target.timer, @intCast(slot * 2), 2, 16, &times, 8, flags) != vk.VK_SUCCESS) return null;
        const ticks: f64 = @floatFromInt((times[1] -% times[0]) & b.timestamp_mask);
        return @intFromFloat(ticks * b.device.tick);
    }
};

const OpenedTarget = struct {
    target: *Target,
    host_copy: bool,
};

fn openMacosWindowTarget(surface: zui.Surface, width: u32, height: u32) !OpenedTarget {
    if (comptime builtin.os.tag != .macos) unreachable;
    const opened = try openDevice(true);
    const device = opened.device;
    errdefer closeDevice(device);
    const t = try alloc.create(Target);
    errdefer alloc.destroy(t);
    t.* = .{ .device = device, .width = @max(width, 1), .height = @max(height, 1) };
    errdefer destroyOwnedTargetObjects(t, true);
    const sci = vk.VkMetalSurfaceCreateInfoEXT{
        .sType = vk.VK_STRUCTURE_TYPE_METAL_SURFACE_CREATE_INFO_EXT,
        .pLayer = surface.window,
    };
    try check(device.s.vkCreateMetalSurfaceEXT(device.instance, &sci, null, &t.surface));
    const sem_info = vk.VkSemaphoreCreateInfo{ .sType = vk.VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO };
    for (&t.slots) |*s| {
        try check(device.d.vkCreateCommandPool(device.handle, &.{
            .sType = vk.VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
            .queueFamilyIndex = device.family,
        }, null, &s.pool));
        try check(device.d.vkAllocateCommandBuffers(device.handle, &.{
            .sType = vk.VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
            .commandPool = s.pool,
            .commandBufferCount = 1,
        }, &s.commands));
        try check(device.d.vkCreateFence(device.handle, &.{ .sType = vk.VK_STRUCTURE_TYPE_FENCE_CREATE_INFO }, null, &s.fence));
        try check(device.d.vkCreateSemaphore(device.handle, &sem_info, null, &s.acquired));
    }
    return .{ .target = t, .host_copy = opened.host_copy };
}

fn headlessTarget(width: u32, height: u32) !OpenedTarget {
    const opened = try openDevice(false);
    const device = opened.device;
    errdefer closeDevice(device);
    const t = try alloc.create(Target);
    errdefer alloc.destroy(t);
    t.* = .{ .device = device, .width = width, .height = height };
    errdefer destroyOwnedTargetObjects(t, false);
    for (&t.slots) |*s| {
        try check(device.d.vkCreateCommandPool(device.handle, &.{
            .sType = vk.VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
            .queueFamilyIndex = device.family,
        }, null, &s.pool));
        try check(device.d.vkAllocateCommandBuffers(device.handle, &.{
            .sType = vk.VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
            .commandPool = s.pool,
            .commandBufferCount = 1,
        }, &s.commands));
        try check(device.d.vkCreateFence(device.handle, &.{ .sType = vk.VK_STRUCTURE_TYPE_FENCE_CREATE_INFO }, null, &s.fence));
    }
    try check(device.d.vkCreateQueryPool(device.handle, &.{
        .sType = vk.VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO,
        .queryType = vk.VK_QUERY_TYPE_TIMESTAMP,
        .queryCount = 4,
    }, null, &t.timer));
    return .{ .target = t, .host_copy = opened.host_copy };
}

fn destroyOwnedTargetObjects(t: *Target, with_wsi: bool) void {
    const d = t.device;
    for (&t.slots) |*s| {
        for (s.retired.items) |item| t.destroy(item);
        s.retired.deinit(alloc);
        s.staging.destroy(d);
        if (s.acquired != null) d.d.vkDestroySemaphore(d.handle, s.acquired, null);
        if (s.fence != null) d.d.vkDestroyFence(d.handle, s.fence, null);
        if (s.pool != null) d.d.vkDestroyCommandPool(d.handle, s.pool, null);
    }
    if (t.timer != null) d.d.vkDestroyQueryPool(d.handle, t.timer, null);
    t.canvas.destroy(d);
    if (with_wsi) {
        for (t.frames) |*im| {
            if (im.view != null) d.d.vkDestroyImageView(d.handle, im.view, null);
        }
        for (t.finished) |sem| {
            if (sem != null) d.d.vkDestroySemaphore(d.handle, sem, null);
        }
        if (t.frames.len != 0) alloc.free(t.frames);
        if (t.finished.len != 0) alloc.free(t.finished);
        t.frames = &.{};
        t.finished = &.{};
        if (t.swapchain != null) d.d.vkDestroySwapchainKHR(d.handle, t.swapchain, null);
        if (t.surface != null) d.i.vkDestroySurfaceKHR(d.instance, t.surface, null);
    }
}

fn closeOwnedTarget(t: *Target, with_wsi: bool) void {
    const d = t.device;
    destroyOwnedTargetObjects(t, with_wsi);
    alloc.destroy(t);
    closeDevice(d);
}

fn closeDevice(d: *Device) void {
    d.d.vkDestroyDevice(d.handle, null);
    d.i.vkDestroyInstance(d.instance, null);
    d.library.close();
    alloc.destroy(d);
}

const OpenedDevice = struct {
    device: *Device,
    host_copy: bool,
};

fn openDevice(with_wsi: bool) !OpenedDevice {
    const Library = @FieldType(Device, "library");
    var lib = switch (builtin.os.tag) {
        .windows => try Library.open("vulkan-1.dll"),
        .macos => Library.open("libMoltenVK.dylib") catch try Library.open("libvulkan.1.dylib"),
        else => try Library.open("libvulkan.so.1"),
    };
    errdefer lib.close();
    const get = lib.lookup(Pfn("vkGetInstanceProcAddr"), "vkGetInstanceProcAddr") orelse return error.MissingVulkanLoader;
    const create = try proc(get, null, "vkCreateInstance");
    const apple = builtin.os.tag == .macos;
    var enumerated = false;
    if (apple) {
        if (get(null, "vkEnumerateInstanceExtensionProperties")) |raw_enum| {
            const enum_inst: Pfn("vkEnumerateInstanceExtensionProperties") = @ptrCast(raw_enum);
            var offer_count: u32 = 0;
            if (enum_inst(null, &offer_count, null) == vk.VK_SUCCESS and offer_count > 0) {
                const offers = try alloc.alloc(vk.VkExtensionProperties, offer_count);
                defer alloc.free(offers);
                if (enum_inst(null, &offer_count, offers.ptr) == vk.VK_SUCCESS) {
                    for (offers[0..offer_count]) |ext_prop| {
                        if (std.mem.eql(u8, std.mem.sliceTo(&ext_prop.extensionName, 0), "VK_KHR_portability_enumeration")) {
                            enumerated = true;
                            break;
                        }
                    }
                }
            }
        }
    }
    var inst_exts: [4][*c]const u8 = undefined;
    var inst_ext_count: u32 = 0;
    if (with_wsi and apple) {
        inst_exts[inst_ext_count] = "VK_KHR_surface";
        inst_ext_count += 1;
        inst_exts[inst_ext_count] = "VK_EXT_metal_surface";
        inst_ext_count += 1;
    }
    if (enumerated) {
        inst_exts[inst_ext_count] = "VK_KHR_portability_enumeration";
        inst_ext_count += 1;
    }
    const app = vk.VkApplicationInfo{
        .sType = vk.VK_STRUCTURE_TYPE_APPLICATION_INFO,
        .pApplicationName = "Kephal",
        .apiVersion = vk.VK_API_VERSION_1_3,
    };
    var instance: vk.VkInstance = null;
    try check(create(&.{
        .sType = vk.VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
        .pApplicationInfo = &app,
        .flags = if (enumerated) vk.VK_INSTANCE_CREATE_ENUMERATE_PORTABILITY_BIT_KHR else 0,
        .enabledExtensionCount = inst_ext_count,
        .ppEnabledExtensionNames = &inst_exts,
    }, null, &instance));
    const destroy = try proc(get, instance, "vkDestroyInstance");
    errdefer destroy(instance, null);
    const i = if (with_wsi)
        try fullTable(@FieldType(Device, "i"), get, instance)
    else
        try coreTable(@FieldType(Device, "i"), get, instance);
    const s_calls = if (with_wsi)
        try fullTable(@FieldType(Device, "s"), get, instance)
    else
        undefined;
    const features = try proc(get, instance, "vkGetPhysicalDeviceFeatures2");
    var count: u32 = 0;
    try check(i.vkEnumeratePhysicalDevices(instance, &count, null));
    const devices = try alloc.alloc(vk.VkPhysicalDevice, count);
    defer alloc.free(devices);
    try check(i.vkEnumeratePhysicalDevices(instance, &count, devices.ptr));
    for (devices[0..count]) |physical| {
        var props: vk.VkPhysicalDeviceProperties = undefined;
        i.vkGetPhysicalDeviceProperties(physical, &props);
        if (props.apiVersion < vk.VK_API_VERSION_1_3) continue;
        var ext_count: u32 = 0;
        try check(i.vkEnumerateDeviceExtensionProperties(physical, null, &ext_count, null));
        const extensions = try alloc.alloc(vk.VkExtensionProperties, ext_count);
        defer alloc.free(extensions);
        try check(i.vkEnumerateDeviceExtensionProperties(physical, null, &ext_count, extensions.ptr));
        var has_portability = false;
        var has_swapchain = false;
        var has_hic_ext = false;
        var has_win32_mem = false;
        for (extensions[0..ext_count]) |e| {
            const name = std.mem.sliceTo(&e.extensionName, 0);
            if (std.mem.eql(u8, name, "VK_KHR_portability_subset")) has_portability = true;
            if (std.mem.eql(u8, name, "VK_KHR_swapchain")) has_swapchain = true;
            if (std.mem.eql(u8, name, "VK_EXT_host_image_copy")) has_hic_ext = true;
            if (builtin.os.tag == .windows and std.mem.eql(u8, name, "VK_KHR_external_memory_win32")) has_win32_mem = true;
        }
        if (with_wsi and !has_swapchain) continue;

        var hic_supported = vk.VkPhysicalDeviceHostImageCopyFeatures{
            .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_HOST_IMAGE_COPY_FEATURES_EXT,
        };
        var modern = vk.VkPhysicalDeviceVulkan13Features{
            .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES,
            .pNext = if (apple and has_hic_ext) &hic_supported else null,
        };
        var supported = vk.VkPhysicalDeviceFeatures2{
            .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2,
            .pNext = &modern,
        };
        features(physical, &supported);
        if (modern.dynamicRendering == 0) continue;
        // Apple Virtualization.framework's paravirtualized Metal GPU driver
        // (`AppleParavirtGPUMetalIOGPUFamily`) segfaults in `_parseComputeInfo` when
        // MoltenVK binds memory to a `VK_IMAGE_USAGE_HOST_TRANSFER_BIT_EXT` image.
        const device_name = std.mem.sliceTo(&props.deviceName, 0);
        const is_paravirt = std.ascii.findIgnoreCase(device_name, "paravirtual") != null;
        const enable_hic = apple and !is_paravirt and has_hic_ext and hic_supported.hostImageCopy != 0;

        var n: u32 = 0;
        i.vkGetPhysicalDeviceQueueFamilyProperties(physical, &n, null);
        const families = try alloc.alloc(vk.VkQueueFamilyProperties, n);
        defer alloc.free(families);
        i.vkGetPhysicalDeviceQueueFamilyProperties(physical, &n, families.ptr);
        const family: u32 = for (families[0..n], 0..) |q, idx| {
            if (q.queueCount != 0 and q.queueFlags & vk.VK_QUEUE_GRAPHICS_BIT != 0 and (with_wsi or q.timestampValidBits != 0)) break @intCast(idx);
        } else continue;
        const priority: f32 = 1;
        const queue_info = vk.VkDeviceQueueCreateInfo{
            .sType = vk.VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
            .queueFamilyIndex = family,
            .queueCount = 1,
            .pQueuePriorities = &priority,
        };
        var hic_enable = vk.VkPhysicalDeviceHostImageCopyFeatures{
            .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_HOST_IMAGE_COPY_FEATURES_EXT,
            .hostImageCopy = 1,
        };
        modern = .{
            .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES,
            .pNext = if (enable_hic) &hic_enable else null,
            .dynamicRendering = 1,
        };
        var enabled_exts: [6][*c]const u8 = undefined;
        var enabled_count: u32 = 0;
        if (has_portability) {
            enabled_exts[enabled_count] = "VK_KHR_portability_subset";
            enabled_count += 1;
        }
        if (with_wsi) {
            enabled_exts[enabled_count] = "VK_KHR_swapchain";
            enabled_count += 1;
        }
        if (enable_hic) {
            enabled_exts[enabled_count] = "VK_EXT_host_image_copy";
            enabled_count += 1;
        }
        if (has_win32_mem) {
            enabled_exts[enabled_count] = "VK_KHR_external_memory_win32";
            enabled_count += 1;
        }
        var handle: vk.VkDevice = null;
        try check(i.vkCreateDevice(physical, &.{
            .sType = vk.VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
            .pNext = &modern,
            .queueCreateInfoCount = 1,
            .pQueueCreateInfos = &queue_info,
            .enabledExtensionCount = enabled_count,
            .ppEnabledExtensionNames = &enabled_exts,
        }, null, &handle));
        const destroy_device = try proc(i.vkGetDeviceProcAddr, handle, "vkDestroyDevice");
        errdefer destroy_device(handle, null);
        const calls = if (with_wsi)
            try fullTable(@FieldType(Device, "d"), i.vkGetDeviceProcAddr, handle)
        else
            try coreTable(@FieldType(Device, "d"), i.vkGetDeviceProcAddr, handle);
        const device = try alloc.create(Device);
        device.* = .{
            .library = lib,
            .instance = instance,
            .physical = physical,
            .handle = handle,
            .queue = null,
            .family = family,
            .memory = undefined,
            .present_regions = false,
            .compressed = false,
            .max_image_dim = props.limits.maxImageDimension2D,
            .tick = props.limits.timestampPeriod,
            .s = s_calls,
            .i = i,
            .d = calls,
        };
        calls.vkGetDeviceQueue(handle, family, 0, &device.queue);
        i.vkGetPhysicalDeviceMemoryProperties(physical, &device.memory);
        return .{ .device = device, .host_copy = enable_hic };
    }
    return error.NoVulkan13GraphicsDevice;
}
