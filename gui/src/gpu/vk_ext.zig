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

pub const Extra = struct {
    vkResetDescriptorPool: Pfn("vkResetDescriptorPool"),
    vkCmdClearAttachments: Pfn("vkCmdClearAttachments"),
    vkCreatePipelineCache: Pfn("vkCreatePipelineCache"),
    vkDestroyPipelineCache: Pfn("vkDestroyPipelineCache"),
    vkGetPipelineCacheData: Pfn("vkGetPipelineCacheData"),
    vkCreateComputePipelines: Pfn("vkCreateComputePipelines"),
    vkCmdDispatch: Pfn("vkCmdDispatch"),
};

pub const VkBackend = struct {
    canvas: ?*zui.Canvas,
    target: *Target,
    device: *Device,
    extra: Extra,
    props: vk.VkPhysicalDeviceProperties,
    timestamp_mask: u64,

    pub fn open(surface: ?zui.Surface, width: u32, height: u32, scale: f32) !VkBackend {
        if (width == 0 or height == 0) return error.InvalidExtent;
        const canvas = if (surface) |s| try zui.Canvas.open(alloc, s, .{ .width = width, .height = height, .scale = scale }) else null;
        errdefer if (canvas) |c| c.close();
        const t = if (canvas) |c| c.target else try headlessTarget(width, height);
        errdefer if (canvas == null) closeHeadless(t);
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
        return .{
            .canvas = canvas,
            .target = t,
            .device = d,
            .props = props,
            .timestamp_mask = @as(u64, std.math.maxInt(u64)) >> @as(u6, @intCast(64 - bits)),
            .extra = try coreTable(Extra, d.i.vkGetDeviceProcAddr, d.handle),
        };
    }

    pub fn close(b: *VkBackend) void {
        if (b.canvas) |c| {
            // Renderer.close has already waited for the device.
            for (b.target.frames) |im| if (im.view != null) b.device.d.vkDestroyImageView(b.device.handle, im.view, null);
            c.close();
        } else closeHeadless(b.target);
    }

    pub fn ready(b: *VkBackend) bool {
        const t = b.target;
        const s = &t.slots[(t.slot + 1) % t.slots.len];
        return t.recording or !s.pending or b.device.d.vkWaitForFences(b.device.handle, 1, &s.fence, 1, 0) == vk.VK_SUCCESS;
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
                    if (builtin.os.tag == .macos) t.frames[index].layout = vk.VK_IMAGE_LAYOUT_UNDEFINED;
                    return .ready;
                },
                vk.VK_NOT_READY, vk.VK_TIMEOUT => return .busy,
                vk.VK_ERROR_OUT_OF_DATE_KHR => t.stale = true,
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

    /// Queue a swapchain image after the renderer has copied its accumulated
    /// damage. Target.send supplies the acquisition wait and per-image signal.
    pub fn presentCopied(b: *VkBackend, rects: []const vk.VkRectLayerKHR) !void {
        const t = b.target;
        const index = t.current orelse return error.AcquireFailed;
        try t.send();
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
        if (result == vk.VK_ERROR_OUT_OF_DATE_KHR or result == vk.VK_SUBOPTIMAL_KHR) t.stale = true else try check(result);
    }

    pub fn commands(b: *VkBackend) !vk.VkCommandBuffer {
        const t = b.target;
        const s = &t.slots[(t.slot + 1) % t.slots.len];
        // Windows FIFO uses the same two independent command, upload and
        // descriptor slots as offscreen rendering. Wait for the slot we are
        // about to reset, allowing the previous submission to finish in parallel.
        if (!t.recording and b.canvas != null and t.mailbox and t.slots[t.slot].pending)
            try check(b.device.d.vkWaitForFences(b.device.handle, 1, &t.slots[t.slot].fence, 1, std.math.maxInt(u64)));
        if (!t.recording and s.pending) try check(b.device.d.vkWaitForFences(b.device.handle, 1, &s.fence, 1, std.math.maxInt(u64)));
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
    errdefer destroyCommands(t);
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

fn destroyCommands(t: *Target) void {
    const d = t.device;
    for (&t.slots) |*s| {
        d.d.vkDestroyCommandPool(d.handle, s.pool, null);
        d.d.vkDestroyFence(d.handle, s.fence, null);
    }
    d.d.vkDestroyQueryPool(d.handle, t.timer, null);
}

fn closeHeadless(t: *Target) void {
    t.settle();
    destroyCommands(t);
    const d = t.device;
    t.canvas.destroy(d);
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
    var lib = try Library.open(switch (builtin.os.tag) {
        .windows => "vulkan-1.dll",
        .macos => "libMoltenVK.dylib",
        else => "libvulkan.so.1",
    });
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
    const portability: [1][*c]const u8 = .{"VK_KHR_portability_enumeration"};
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
        .enabledExtensionCount = @intFromBool(enumerated),
        .ppEnabledExtensionNames = &portability,
    }, null, &instance));
    const destroy = try proc(get, instance, "vkDestroyInstance");
    errdefer destroy(instance, null);
    const i = try coreTable(@FieldType(Device, "i"), get, instance);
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
        var modern = vk.VkPhysicalDeviceVulkan13Features{ .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES };
        var supported = vk.VkPhysicalDeviceFeatures2{ .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2, .pNext = &modern };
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
        modern = .{ .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES, .dynamicRendering = 1 };
        var enabled_exts: [4][*c]const u8 = undefined;
        var enabled_count: u32 = 0;
        var ext_count: u32 = 0;
        try check(i.vkEnumerateDeviceExtensionProperties(physical, null, &ext_count, null));
        const extensions = try alloc.alloc(vk.VkExtensionProperties, ext_count);
        defer alloc.free(extensions);
        try check(i.vkEnumerateDeviceExtensionProperties(physical, null, &ext_count, extensions.ptr));
        for (extensions[0..ext_count]) |e| {
            const name = std.mem.sliceTo(&e.extensionName, 0);
            if (std.mem.eql(u8, name, "VK_KHR_portability_subset")) {
                enabled_exts[enabled_count] = "VK_KHR_portability_subset";
                enabled_count += 1;
            } else if (builtin.os.tag == .windows and std.mem.eql(u8, name, "VK_KHR_external_memory_win32")) {
                enabled_exts[enabled_count] = "VK_KHR_external_memory_win32";
                enabled_count += 1;
            }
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
        const calls = try coreTable(@FieldType(Device, "d"), i.vkGetDeviceProcAddr, handle);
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
