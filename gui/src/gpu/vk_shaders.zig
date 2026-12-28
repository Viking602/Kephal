const std = @import("std");
const vk = @import("vulkan");
const ext = @import("vk_ext.zig");
const check = ext.check;
const alloc = ext.alloc;
pub const stages = vk.VK_SHADER_STAGE_VERTEX_BIT | vk.VK_SHADER_STAGE_FRAGMENT_BIT;
pub const format: vk.VkFormat = vk.VK_FORMAT_B8G8R8A8_UNORM;
pub const rgba_format: vk.VkFormat = vk.VK_FORMAT_R8G8B8A8_UNORM;
pub const r8_format: vk.VkFormat = vk.VK_FORMAT_R8_UNORM;
pub const BlendMode = enum { over, hole, none };
pub const PipeKey = struct { classes: u32, continuous: bool, mode: BlendMode };
pub const EffectKey = struct { id: u64, continuous: bool, transformed: bool };

fn embedded(comptime name: []const u8) []align(4) const u8 {
    const data = struct {
        const bytes align(4) = @embedFile("shaders/" ++ name ++ ".spv").*;
    };
    return &data.bytes;
}

// Bit 0 enables local coordinates. A translated solid box needs the
// general rectangle path too, since the solid-only path uses screen space.
pub fn translatedClass(base: u32) u32 {
    return switch (base) {
        2, 4 => 1 | 4,
        8, 16 => 1 | base,
        else => 1,
    };
}

pub fn constants(key: PipeKey) [8]u32 {
    if (key.classes == 1 or key.classes >= 128) return @splat(1);
    var spec: [8]u32 = @splat(0);
    spec[0] = key.classes & 1;
    spec[1] = @intFromBool(key.continuous);
    for (spec[2..], 1..) |*v, bit| v.* = (key.classes >> @intCast(bit)) & 1;
    return spec;
}

pub const Shaders = struct {
    device: *ext.Device,
    extra: ext.Extra,
    cache: vk.VkPipelineCache = null,
    cache_dirty: bool = false,
    sampler: vk.VkSampler = null,
    set_layouts: [3]vk.VkDescriptorSetLayout = @splat(null),
    pass_set_layout: vk.VkDescriptorSetLayout = null,
    compute_set_layout: vk.VkDescriptorSetLayout = null,
    main_layout: vk.VkPipelineLayout = null,
    pass_layout: vk.VkPipelineLayout = null,
    compute_layout: vk.VkPipelineLayout = null,
    vs: vk.VkShaderModule = null,
    fs: vk.VkShaderModule = null,
    fast_vs: vk.VkShaderModule = null,
    fast_fs: vk.VkShaderModule = null,
    fast_grad_fs: vk.VkShaderModule = null,
    fast_shadow_fs: vk.VkShaderModule = null,
    liquid_button_fs: vk.VkShaderModule = null,
    down_pipe: vk.VkPipeline = null,
    blur_pipe: vk.VkPipeline = null,
    blit_pipe: vk.VkPipeline = null,
    scroll_copy_pipe: vk.VkPipeline = null,
    scroll_pipe: [3]vk.VkPipeline = @splat(null),
    down_comp_pipe: vk.VkPipeline = null,
    blur_fused_pipe: vk.VkPipeline = null,
    mask_pipe: [2]vk.VkPipeline = @splat(null),
    fast_ui_pipe: [3]vk.VkPipeline = @splat(null),
    fast_grad_pipe: [3]vk.VkPipeline = @splat(null),
    fast_shadow_pipe: vk.VkPipeline = null,
    liquid_button_pipe: [3]vk.VkPipeline = @splat(null),
    standard: std.AutoHashMapUnmanaged(PipeKey, vk.VkPipeline) = .empty,
    effect_modules: std.AutoHashMapUnmanaged(u64, Effect) = .empty,
    effects: std.AutoHashMapUnmanaged(EffectKey, vk.VkPipeline) = .empty,

    const Effect = struct {
        kind: u32,
        module: vk.VkShaderModule = null,
        fast: [2]vk.VkPipeline = @splat(null),
    };

    pub fn init(device: *ext.Device, extra: ext.Extra, initial_cache: ?[]const u8) !Shaders {
        var s: Shaders = .{ .device = device, .extra = extra };
        errdefer s.deinit();
        if (initial_cache) |bytes| {
            if (bytes.len > 0) {
                const res = extra.vkCreatePipelineCache(device.handle, &.{
                    .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_CACHE_CREATE_INFO,
                    .initialDataSize = bytes.len,
                    .pInitialData = bytes.ptr,
                }, null, &s.cache);
                if (res != vk.VK_SUCCESS) s.cache = null;
            }
        }
        if (s.cache == null) {
            _ = extra.vkCreatePipelineCache(device.handle, &.{
                .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_CACHE_CREATE_INFO,
            }, null, &s.cache);
        }
        try check(device.d.vkCreateSampler(device.handle, &.{
            .sType = vk.VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO,
            .magFilter = vk.VK_FILTER_LINEAR,
            .minFilter = vk.VK_FILTER_LINEAR,
            .maxLod = 0.25,
            .addressModeU = vk.VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
            .addressModeV = vk.VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
            .addressModeW = vk.VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
        }, null, &s.sampler));
        const img = vk.VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER;
        const ssbo = vk.VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
        const storage_img = vk.VK_DESCRIPTOR_TYPE_STORAGE_IMAGE;
        s.set_layouts[0] = try s.setLayout(&.{ ssbo, img, img, img, ssbo }, true);
        s.set_layouts[1] = try s.setLayout(&.{ vk.VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, img, img, img, img }, false);
        s.set_layouts[2] = try s.setLayout(&.{ img, img, img }, false);
        s.pass_set_layout = try s.setLayout(&.{img}, false);
        s.compute_set_layout = try s.computeSetLayout(&.{ img, storage_img });
        s.main_layout = try s.layout(&s.set_layouts, 16, stages);
        s.pass_layout = try s.layout(&.{s.pass_set_layout}, 48, vk.VK_SHADER_STAGE_FRAGMENT_BIT);
        s.compute_layout = try s.layout(&.{s.compute_set_layout}, 56, vk.VK_SHADER_STAGE_COMPUTE_BIT);
        s.vs = try s.module(embedded("vertex"));
        s.fs = try s.module(embedded("fragment"));
        s.fast_vs = try s.module(embedded("fast_ui.vert"));
        s.fast_fs = try s.module(embedded("fast_ui.frag"));
        s.fast_grad_fs = try s.module(embedded("fast_grad"));
        s.fast_shadow_fs = try s.module(embedded("fast_shadow"));
        s.liquid_button_fs = try s.module(embedded("liquid_button"));
        return s;
    }

    // A frame uses either compute or graphics for each backdrop pass. Compile
    // only the paths we actually record, and keep their handles for later frames.
    pub fn getPass(s: *Shaders, comptime pass: enum { down, blur, blit, scroll_copy, down_comp, blur_fused }) !vk.VkPipeline {
        const slot = &@field(s, @tagName(pass) ++ "_pipe");
        if (slot.*) |p| return p;
        const d = s.device;
        slot.* = switch (pass) {
            .down_comp, .blur_fused => blk: {
                const cs = try s.module(embedded(if (pass == .down_comp) "down.comp" else "blur_fused.comp"));
                defer d.d.vkDestroyShaderModule(d.handle, cs, null);
                break :blk try s.computePipeline(cs, s.compute_layout);
            },
            .down, .blur, .blit, .scroll_copy => blk: {
                const vs = try s.module(embedded("pass_vertex"));
                defer d.d.vkDestroyShaderModule(d.handle, vs, null);
                const fs_name = if (pass == .scroll_copy) "down" else @tagName(pass);
                const fs = try s.module(embedded(fs_name));
                defer d.d.vkDestroyShaderModule(d.handle, fs, null);
                const out_fmt = if (pass == .blit or pass == .scroll_copy) format else rgba_format;
                break :blk try s.pipelineWithFormat(vs, fs, s.pass_layout, .none, null, out_fmt, 15);
            },
        };
        return slot.*;
    }

    pub fn exportCache(s: *const Shaders, a: std.mem.Allocator) ![]u8 {
        if (s.cache == null) return &.{};
        var size: usize = 0;
        try check(s.extra.vkGetPipelineCacheData(s.device.handle, s.cache, &size, null));
        if (size == 0) return &.{};
        const buf = try a.alloc(u8, size);
        errdefer a.free(buf);
        var written = size;
        try check(s.extra.vkGetPipelineCacheData(s.device.handle, s.cache, &written, buf.ptr));
        if (written == size) return buf;
        return a.realloc(buf, written);
    }

    fn setLayout(s: *Shaders, types: []const vk.VkDescriptorType, scene: bool) !vk.VkDescriptorSetLayout {
        var bindings: [5]vk.VkDescriptorSetLayoutBinding = undefined;
        for (types, 0..) |t, i| bindings[i] = .{
            .binding = @intCast(i),
            .descriptorType = t,
            .descriptorCount = 1,
            .stageFlags = if (scene and i == 0) stages else vk.VK_SHADER_STAGE_FRAGMENT_BIT,
            .pImmutableSamplers = if (t == vk.VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER) &s.sampler else null,
        };
        var result: vk.VkDescriptorSetLayout = null;
        try check(s.device.d.vkCreateDescriptorSetLayout(s.device.handle, &.{
            .sType = vk.VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
            .bindingCount = @intCast(types.len),
            .pBindings = &bindings,
        }, null, &result));
        return result;
    }

    fn layout(s: *Shaders, sets: []const vk.VkDescriptorSetLayout, size: u32, flags: u32) !vk.VkPipelineLayout {
        var result: vk.VkPipelineLayout = null;
        try check(s.device.d.vkCreatePipelineLayout(s.device.handle, &.{
            .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
            .setLayoutCount = @intCast(sets.len),
            .pSetLayouts = sets.ptr,
            .pushConstantRangeCount = 1,
            .pPushConstantRanges = &.{ .size = size, .stageFlags = flags },
        }, null, &result));
        return result;
    }

    fn module(s: *Shaders, bytes: []align(4) const u8) !vk.VkShaderModule {
        if (bytes.len < 20 or bytes.len % 4 != 0 or std.mem.readInt(u32, bytes[0..4], .little) != 0x07230203) return error.InvalidShader;
        var m: vk.VkShaderModule = null;
        try check(s.device.d.vkCreateShaderModule(s.device.handle, &.{
            .sType = vk.VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
            .codeSize = bytes.len,
            .pCode = @ptrCast(bytes.ptr),
        }, null, &m));
        return m;
    }

    fn computeSetLayout(s: *Shaders, types: []const vk.VkDescriptorType) !vk.VkDescriptorSetLayout {
        var bindings: [4]vk.VkDescriptorSetLayoutBinding = undefined;
        for (types, 0..) |t, i| bindings[i] = .{
            .binding = @intCast(i),
            .descriptorType = t,
            .descriptorCount = 1,
            .stageFlags = vk.VK_SHADER_STAGE_COMPUTE_BIT,
            .pImmutableSamplers = if (t == vk.VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER) &s.sampler else null,
        };
        var result: vk.VkDescriptorSetLayout = null;
        try check(s.device.d.vkCreateDescriptorSetLayout(s.device.handle, &.{
            .sType = vk.VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
            .bindingCount = @intCast(types.len),
            .pBindings = &bindings,
        }, null, &result));
        return result;
    }

    fn computePipeline(s: *Shaders, cs: vk.VkShaderModule, pipeline_layout: vk.VkPipelineLayout) !vk.VkPipeline {
        const ci = vk.VkComputePipelineCreateInfo{
            .sType = vk.VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO,
            .stage = .{
                .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
                .stage = vk.VK_SHADER_STAGE_COMPUTE_BIT,
                .module = cs,
                .pName = "main",
            },
            .layout = pipeline_layout,
            .basePipelineIndex = -1,
        };
        var p: vk.VkPipeline = null;
        try check(s.extra.vkCreateComputePipelines(s.device.handle, s.cache, 1, &ci, null, &p));
        s.cache_dirty = true;
        return p;
    }

    pub fn register(s: *Shaders, id: u64, kind: u32, bytes: []const u8) !void {
        if (id == 0 or kind > 2) return error.InvalidEffect;
        if (s.effect_modules.contains(id)) return;
        try s.effect_modules.ensureUnusedCapacity(alloc, 1);
        var effect = Effect{ .kind = kind };
        // Consume caller-owned code now. Built-in code is embedded and can wait
        // until a draw needs the full variant (mask mode or continuous corners).
        if (kind == 0) {
            const copy = try alloc.alignedAlloc(u8, .@"4", bytes.len);
            defer alloc.free(copy);
            @memcpy(copy, bytes);
            effect.module = try s.module(copy);
        }
        s.effect_modules.putAssumeCapacity(id, effect);
    }

    pub fn getFastEffect(s: *Shaders, id: u64, transformed: bool) !vk.VkPipeline {
        const effect = s.effect_modules.getPtr(id) orelse return error.UnknownEffect;
        if (effect.kind == 0 or (transformed and effect.kind != 1)) return null;
        const slot = &effect.fast[@intFromBool(transformed)];
        if (slot.*) |p| return p;
        const fs = try s.module(if (transformed) embedded("glass_transformed") else if (effect.kind == 1) embedded("glass_fast") else embedded("blur_effect_fast"));
        defer s.device.d.vkDestroyShaderModule(s.device.handle, fs, null);
        slot.* = try s.pipeline(s.vs, fs, s.main_layout, .over, null);
        return slot.*;
    }

    pub fn getScroll(s: *Shaders, mode: enum { over, copy, compose }) !vk.VkPipeline {
        const slot = &s.scroll_pipe[@backingInt(mode)];
        if (slot.*) |p| return p;
        const vs = try s.module(embedded("scroll.vert"));
        defer s.device.d.vkDestroyShaderModule(s.device.handle, vs, null);
        const fs = try s.module(embedded("scroll.frag"));
        defer s.device.d.vkDestroyShaderModule(s.device.handle, fs, null);
        const spec = [8]u32{ @intFromBool(mode == .compose), 0, 0, 0, 0, 0, 0, 0 };
        slot.* = try s.pipeline(vs, fs, s.main_layout, if (mode == .over) .over else .none, &spec);
        return slot.*;
    }

    pub fn getFastUi(s: *Shaders, mode: BlendMode) !vk.VkPipeline {
        const idx: usize = @backingInt(mode);
        if (s.fast_ui_pipe[idx]) |p| return p;
        const p = try s.pipeline(s.fast_vs, s.fast_fs, s.main_layout, mode, null);
        s.fast_ui_pipe[idx] = p;
        return p;
    }

    pub fn getFastGrad(s: *Shaders, mode: BlendMode) !vk.VkPipeline {
        const idx: usize = @backingInt(mode);
        if (s.fast_grad_pipe[idx]) |p| return p;
        const p = try s.pipeline(s.vs, s.fast_grad_fs, s.main_layout, mode, null);
        s.fast_grad_pipe[idx] = p;
        return p;
    }

    pub fn getFastShadow(s: *Shaders) !vk.VkPipeline {
        if (s.fast_shadow_pipe) |p| return p;
        const p = try s.pipeline(s.vs, s.fast_shadow_fs, s.main_layout, .over, null);
        s.fast_shadow_pipe = p;
        return p;
    }

    pub fn getLiquidButton(s: *Shaders, mode: BlendMode) !vk.VkPipeline {
        const idx: usize = @backingInt(mode);
        if (s.liquid_button_pipe[idx]) |p| return p;
        const p = try s.pipeline(s.vs, s.liquid_button_fs, s.main_layout, mode, null);
        s.liquid_button_pipe[idx] = p;
        return p;
    }

    pub fn getEffect(s: *Shaders, id: u64, continuous: bool, transformed: bool) !vk.VkPipeline {
        const key = EffectKey{ .id = id, .continuous = continuous, .transformed = transformed };
        if (s.effects.get(key)) |p| return p;
        const effect = s.effect_modules.getPtr(id) orelse return error.UnknownEffect;
        if (effect.module == null) {
            effect.module = try s.module(if (effect.kind == 1) embedded("glass") else embedded("blur_effect"));
        }
        const fs = effect.module;
        try s.effects.ensureUnusedCapacity(alloc, 1);
        const spec = [8]u32{ @intFromBool(transformed), @intFromBool(continuous), 0, 0, 0, 0, 0, 0 };
        const p = try s.pipeline(s.vs, fs, s.main_layout, .over, &spec);
        s.effects.putAssumeCapacity(key, p);
        return p;
    }

    pub fn getMask(s: *Shaders, continuous: bool) !vk.VkPipeline {
        const idx: usize = @intFromBool(continuous);
        if (s.mask_pipe[idx]) |p| return p;
        const spec = constants(.{ .classes = 2, .continuous = continuous, .mode = .none });
        const p = try s.pipelineWithFormat(s.vs, s.fs, s.main_layout, .none, &spec, r8_format, vk.VK_COLOR_COMPONENT_R_BIT);
        s.mask_pipe[idx] = p;
        return p;
    }

    pub fn get(s: *Shaders, key: PipeKey) !vk.VkPipeline {
        if (s.standard.get(key)) |p| return p;
        try s.standard.ensureUnusedCapacity(alloc, 1);
        const spec = constants(key);
        const p = try s.pipeline(s.vs, s.fs, s.main_layout, key.mode, &spec);
        s.standard.putAssumeCapacity(key, p);
        return p;
    }

    fn pipeline(s: *Shaders, vs: vk.VkShaderModule, fs: vk.VkShaderModule, pipeline_layout: vk.VkPipelineLayout, mode: BlendMode, spec: ?*const [8]u32) !vk.VkPipeline {
        return s.pipelineWithFormat(vs, fs, pipeline_layout, mode, spec, format, 15);
    }

    fn pipelineWithFormat(
        s: *Shaders,
        vs: vk.VkShaderModule,
        fs: vk.VkShaderModule,
        pipeline_layout: vk.VkPipelineLayout,
        mode: BlendMode,
        spec: ?*const [8]u32,
        attachment_format: vk.VkFormat,
        write_mask: vk.VkColorComponentFlags,
    ) !vk.VkPipeline {
        var entries: [8]vk.VkSpecializationMapEntry = undefined;
        for (&entries, 0..) |*e, i| e.* = .{ .constantID = @intCast(i), .offset = @intCast(i * 4), .size = 4 };
        const info = vk.VkSpecializationInfo{ .mapEntryCount = 8, .pMapEntries = &entries, .dataSize = 32, .pData = spec };
        const shader_stages = [_]vk.VkPipelineShaderStageCreateInfo{
            .{
                .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
                .stage = vk.VK_SHADER_STAGE_VERTEX_BIT,
                .module = vs,
                .pName = "main",
            },
            .{
                .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
                .stage = vk.VK_SHADER_STAGE_FRAGMENT_BIT,
                .module = fs,
                .pName = "main",
                .pSpecializationInfo = if (spec != null) &info else null,
            },
        };
        const src: vk.VkBlendFactor = if (mode == .hole) vk.VK_BLEND_FACTOR_ZERO else vk.VK_BLEND_FACTOR_ONE;
        const blend = vk.VkPipelineColorBlendAttachmentState{
            .blendEnable = @intFromBool(mode != .none),
            .srcColorBlendFactor = src,
            .srcAlphaBlendFactor = src,
            .dstColorBlendFactor = vk.VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA,
            .dstAlphaBlendFactor = vk.VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA,
            .colorWriteMask = write_mask,
        };
        const rendering = vk.VkPipelineRenderingCreateInfo{
            .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO,
            .colorAttachmentCount = 1,
            .pColorAttachmentFormats = &attachment_format,
        };
        const dynamic = [_]vk.VkDynamicState{ vk.VK_DYNAMIC_STATE_VIEWPORT, vk.VK_DYNAMIC_STATE_SCISSOR };
        const ci = vk.VkGraphicsPipelineCreateInfo{
            .sType = vk.VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,
            .pNext = &rendering,
            .layout = pipeline_layout,
            .stageCount = 2,
            .pStages = &shader_stages,
            .basePipelineIndex = -1,
            .pVertexInputState = &.{ .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO },
            .pInputAssemblyState = &.{
                .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
                .topology = vk.VK_PRIMITIVE_TOPOLOGY_TRIANGLE_STRIP,
            },
            .pViewportState = &.{
                .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO,
                .viewportCount = 1,
                .scissorCount = 1,
            },
            .pRasterizationState = &.{ .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO, .lineWidth = 1 },
            .pMultisampleState = &.{
                .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
                .rasterizationSamples = vk.VK_SAMPLE_COUNT_1_BIT,
            },
            .pColorBlendState = &.{
                .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
                .attachmentCount = 1,
                .pAttachments = &blend,
            },
            .pDynamicState = &.{
                .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO,
                .dynamicStateCount = 2,
                .pDynamicStates = &dynamic,
            },
        };
        var p: vk.VkPipeline = null;
        try check(s.device.d.vkCreateGraphicsPipelines(s.device.handle, s.cache, 1, &ci, null, &p));
        s.cache_dirty = true;
        return p;
    }

    pub fn deinit(s: *Shaders) void {
        const d = s.device;
        inline for (.{ &s.effects, &s.standard }) |map| {
            var iter = map.valueIterator();
            while (iter.next()) |p| d.d.vkDestroyPipeline(d.handle, p.*, null);
            map.deinit(alloc);
        }
        var mods = s.effect_modules.valueIterator();
        while (mods.next()) |effect| {
            for (effect.fast) |p| if (p != null) d.d.vkDestroyPipeline(d.handle, p, null);
            if (effect.module != null) d.d.vkDestroyShaderModule(d.handle, effect.module, null);
        }
        s.effect_modules.deinit(alloc);
        for ([_]vk.VkPipeline{
            s.down_pipe,             s.blur_pipe,             s.blit_pipe,             s.scroll_copy_pipe, s.down_comp_pipe,  s.blur_fused_pipe,
            s.mask_pipe[0],          s.mask_pipe[1],          s.fast_ui_pipe[0],       s.fast_ui_pipe[1],  s.fast_ui_pipe[2], s.fast_grad_pipe[0],
            s.fast_grad_pipe[1],     s.fast_grad_pipe[2],     s.fast_shadow_pipe,      s.scroll_pipe[0],   s.scroll_pipe[1],  s.scroll_pipe[2],
            s.liquid_button_pipe[0], s.liquid_button_pipe[1], s.liquid_button_pipe[2],
        }) |p| {
            if (p != null) d.d.vkDestroyPipeline(d.handle, p, null);
        }
        for ([_]vk.VkShaderModule{ s.vs, s.fs, s.fast_vs, s.fast_fs, s.fast_grad_fs, s.fast_shadow_fs, s.liquid_button_fs }) |m| {
            if (m != null) d.d.vkDestroyShaderModule(d.handle, m, null);
        }
        for ([_]vk.VkPipelineLayout{ s.main_layout, s.pass_layout, s.compute_layout }) |l| d.d.vkDestroyPipelineLayout(d.handle, l, null);
        for (s.set_layouts ++ .{ s.pass_set_layout, s.compute_set_layout }) |l| d.d.vkDestroyDescriptorSetLayout(d.handle, l, null);
        d.d.vkDestroySampler(d.handle, s.sampler, null);
        if (s.cache != null) s.extra.vkDestroyPipelineCache(d.handle, s.cache, null);
    }
};
