const std = @import("std");
const vk = @import("vulkan");
const zui = @import("zui");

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

pub const Extra = struct {
    vkResetDescriptorPool: Pfn("vkResetDescriptorPool"),
    vkCmdClearAttachments: Pfn("vkCmdClearAttachments"),
    vkCreatePipelineCache: Pfn("vkCreatePipelineCache"),
    vkDestroyPipelineCache: Pfn("vkDestroyPipelineCache"),
    vkGetPipelineCacheData: Pfn("vkGetPipelineCacheData"),
    vkCreateComputePipelines: Pfn("vkCreateComputePipelines"),
    vkCmdDispatch: Pfn("vkCmdDispatch"),
};

fn loadExtra(d: *Device) !Extra {
    const get = d.i.vkGetDeviceProcAddr;
    return Extra{
        .vkResetDescriptorPool = try proc(get, d.handle, "vkResetDescriptorPool"),
        .vkCmdClearAttachments = try proc(get, d.handle, "vkCmdClearAttachments"),
        .vkCreatePipelineCache = try proc(get, d.handle, "vkCreatePipelineCache"),
        .vkDestroyPipelineCache = try proc(get, d.handle, "vkDestroyPipelineCache"),
        .vkGetPipelineCacheData = try proc(get, d.handle, "vkGetPipelineCacheData"),
        .vkCreateComputePipelines = try proc(get, d.handle, "vkCreateComputePipelines"),
        .vkCmdDispatch = try proc(get, d.handle, "vkCmdDispatch"),
    };
}

pub const VkBackend = struct {
    canvas: ?*zui.Canvas,
    target: *Target,
    device: *Device,
    extra: Extra,
    props: vk.VkPhysicalDeviceProperties,
    timestamp_mask: u64,
    has_window: bool = false,

    pub fn open(surface: ?zui.Surface, width: u32, height: u32, scale: f32) !VkBackend {
        if (width == 0 or height == 0) return error.InvalidExtent;
        const canvas = if (surface) |s| try zui.Canvas.open(alloc, s, .{ .width = width, .height = height, .scale = scale }) else null;
        errdefer if (canvas) |c| c.close();
        const headless = if (canvas == null) try headlessTarget(width, height) else null;
        errdefer if (headless) |h| closeOwnedTarget(h);
        const t = if (canvas) |c| c.target else headless.?;
        t.images = 3;
        t.mailbox = true;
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
        const extra = try loadExtra(d);
        return .{
            .canvas = canvas,
            .target = t,
            .device = d,
            .props = props,
            .timestamp_mask = @as(u64, std.math.maxInt(u64)) >> @as(u6, @intCast(64 - bits)),
            .extra = extra,
            .has_window = canvas != null,
        };
    }

    pub fn close(b: *VkBackend) void {
        if (b.canvas) |c| {
            // Renderer.close has already waited for the device.
            for (b.target.frames) |im| if (im.view != null) b.device.d.vkDestroyImageView(b.device.handle, im.view, null);
            c.close();
        } else {
            b.settle();
            closeOwnedTarget(b.target);
        }
    }

    pub fn ready(b: *VkBackend) bool {
        const t = b.target;
        const s = &t.slots[(t.slot + 1) % t.slots.len];
        return t.recording or !s.pending or b.device.d.vkWaitForFences(b.device.handle, 1, &s.fence, 1, 0) == vk.VK_SUCCESS;
    }

    pub fn markSurfaceLost(b: *VkBackend) void {
        b.target.stale = true;
    }

    pub fn cancelEmptyRecording(b: *VkBackend) void {
        const t = b.target;
        if (!t.recording) return;
        t.send() catch {};
    }

    pub fn settleBounded(b: *VkBackend, timeout_ns: u64) bool {
        const t = b.target;
        for (&t.slots) |*s| {
            if (!s.pending) continue;
            const res = b.device.d.vkWaitForFences(b.device.handle, 1, &s.fence, 1, timeout_ns);
            if (res != vk.VK_SUCCESS) return false;
        }
        t.settle();
        return true;
    }

    pub fn settle(b: *VkBackend) void {
        if (b.has_window) {
            _ = b.settleBounded(interactive_fence_timeout_ns);
            return;
        }
        const t = b.target;
        t.settle();
    }

    pub fn trim(b: *VkBackend) bool {
        const t = b.target;
        return t.trim(0);
    }

    pub const Acquired = enum { busy, ready, rebuilt };

    pub fn acquire(b: *VkBackend) !Acquired {
        const t = b.target;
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
        return t.send();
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
        const s = &t.slots[(t.slot + 1) % t.slots.len];
        if (!t.recording and b.has_window and t.mailbox and t.slots[t.slot].pending)
            try b.waitSlotFence(t.slots[t.slot].fence);
        if (!t.recording and s.pending) try b.waitSlotFence(s.fence);
        return t.commands();
    }

    pub fn time(b: *VkBackend, slot: usize, wait: bool) ?u64 {
        var times: [2]u64 = undefined;
        const flags: u32 = if (wait) vk.VK_QUERY_RESULT_64_BIT | vk.VK_QUERY_RESULT_WAIT_BIT else vk.VK_QUERY_RESULT_64_BIT;
        if (b.device.d.vkGetQueryPoolResults(b.device.handle, b.target.timer, @intCast(slot * 2), 2, 16, &times, 8, flags) != vk.VK_SUCCESS) return null;
        const ticks: f64 = @floatFromInt((times[1] -% times[0]) & b.timestamp_mask);
        return @intFromFloat(ticks * b.device.tick);
    }
};

fn headlessTarget(width: u32, height: u32) !*Target {
    const device = try openDevice();
    errdefer closeDevice(device);
    const t = try alloc.create(Target);
    errdefer alloc.destroy(t);
    t.* = .{ .device = device, .width = width, .height = height };
    errdefer destroyOwnedTargetObjects(t);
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
    return t;
}

fn destroyOwnedTargetObjects(t: *Target) void {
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
}

fn closeOwnedTarget(t: *Target) void {
    const d = t.device;
    destroyOwnedTargetObjects(t);
    alloc.destroy(t);
    closeDevice(d);
}

fn closeDevice(d: *Device) void {
    d.d.vkDestroyDevice(d.handle, null);
    d.i.vkDestroyInstance(d.instance, null);
    d.library.close();
    alloc.destroy(d);
}

fn openDevice() !*Device {
    const Library = @FieldType(Device, "library");
    var lib = try Library.open("libvulkan.so.1");
    errdefer lib.close();
    const get = lib.lookup(Pfn("vkGetInstanceProcAddr"), "vkGetInstanceProcAddr") orelse return error.MissingVulkanLoader;
    const create = try proc(get, null, "vkCreateInstance");
    const app = vk.VkApplicationInfo{
        .sType = vk.VK_STRUCTURE_TYPE_APPLICATION_INFO,
        .pApplicationName = "Kephal",
        .apiVersion = vk.VK_API_VERSION_1_3,
    };
    var instance: vk.VkInstance = null;
    try check(create(&.{
        .sType = vk.VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
        .pApplicationInfo = &app,
    }, null, &instance));
    const destroy = try proc(get, instance, "vkDestroyInstance");
    errdefer destroy(instance, null);
    const i =
        try coreTable(@FieldType(Device, "i"), get, instance);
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
        for (extensions[0..ext_count]) |e| {
            const name = std.mem.sliceTo(&e.extensionName, 0);
            if (std.mem.eql(u8, name, "VK_KHR_portability_subset")) has_portability = true;
        }
        var modern = vk.VkPhysicalDeviceVulkan13Features{
            .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES,
        };
        var supported = vk.VkPhysicalDeviceFeatures2{
            .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2,
            .pNext = &modern,
        };
        features(physical, &supported);
        if (modern.dynamicRendering == 0) continue;
        var n: u32 = 0;
        i.vkGetPhysicalDeviceQueueFamilyProperties(physical, &n, null);
        const families = try alloc.alloc(vk.VkQueueFamilyProperties, n);
        defer alloc.free(families);
        i.vkGetPhysicalDeviceQueueFamilyProperties(physical, &n, families.ptr);
        const family: u32 = for (families[0..n], 0..) |q, idx| {
            if (q.queueCount != 0 and q.queueFlags & vk.VK_QUEUE_GRAPHICS_BIT != 0 and q.timestampValidBits != 0) break @intCast(idx);
        } else continue;
        const priority: f32 = 1;
        const queue_info = vk.VkDeviceQueueCreateInfo{
            .sType = vk.VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
            .queueFamilyIndex = family,
            .queueCount = 1,
            .pQueuePriorities = &priority,
        };
        modern = .{
            .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES,
            .dynamicRendering = 1,
        };
        var enabled_exts: [1][*c]const u8 = undefined;
        var enabled_count: u32 = 0;
        if (has_portability) {
            enabled_exts[enabled_count] = "VK_KHR_portability_subset";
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
        const calls =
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
            .indirect = {},
            .max_image_dim = props.limits.maxImageDimension2D,
            .tick = props.limits.timestampPeriod,
            .s = undefined,
            .i = i,
            .d = calls,
        };
        calls.vkGetDeviceQueue(handle, family, 0, &device.queue);
        i.vkGetPhysicalDeviceMemoryProperties(physical, &device.memory);
        return device;
    }
    return error.NoVulkan13GraphicsDevice;
}
