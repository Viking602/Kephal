//! MSL libraries are embedded in the executable. No runtime shader translator.
const std = @import("std");
const m = @import("metal.zig");
const send = m.send;
const Obj = m.Obj;
const alloc = std.heap.c_allocator;
pub const Program = enum(u8) {
    vertex,
    pass_vertex,
    pass_rect,
    @"fast_ui.vert",
    @"scroll.vert",
    fragment,
    @"fast_ui.frag",
    fast_grad,
    fast_shadow,
    zoom_shadow,
    zoom_ui,
    @"scroll.frag",
    glass,
    blur_effect,
    glass_fast,
    blur_effect_fast,
    theme_wave,
    down,
    blur,
    blit,
    clear,
    down_horizontal,
    scroll_blur_fused,

    fn source(self: Program) [:0]const u8 {
        return switch (self) {
            inline else => |p| @embedFile("shaders/metal/" ++ @tagName(p) ++ ".metal"),
        };
    }
    fn vertexStage(self: Program) Program {
        return switch (self) {
            .clear, .down, .blur, .blit => .pass_rect,
            .@"scroll.frag" => .@"scroll.vert",
            .@"fast_ui.frag" => .@"fast_ui.vert",
            else => .vertex,
        };
    }
};
pub const Blend = enum(u8) { over, hole, copy };
pub const Key = struct {
    program: Program,
    blend: Blend = .copy,
    constants: u8 = 0,
};
pub const Shaders = struct {
    device: Obj,
    sampler: Obj,
    libraries: [@backingInt(Program.scroll_blur_fused) + 1]Obj = @splat(null),
    horizontal_pipeline: Obj = null,
    scroll_down_horiz_pipeline: Obj = null,
    scroll_blur_v_pipeline: Obj = null,
    glass_lens_write_pipeline: Obj = null,
    pipelines: std.AutoHashMapUnmanaged(Key, Obj) = .empty,

    pub fn init(device: Obj) !Shaders {
        const desc = m.get(m.class("MTLSamplerDescriptor"), "new") orelse return error.MetalSampler;
        defer m.objc_release(desc);
        send(void, desc, "setMinFilter:", .{1});
        send(void, desc, "setMagFilter:", .{1});
        return .{ .device = device, .sampler = send(Obj, device, "newSamplerStateWithDescriptor:", .{desc}) orelse return error.MetalSampler };
    }
    pub fn deinit(s: *Shaders) void {
        m.objc_release(s.horizontal_pipeline);
        m.objc_release(s.scroll_down_horiz_pipeline);
        m.objc_release(s.scroll_blur_v_pipeline);
        m.objc_release(s.glass_lens_write_pipeline);
        var it = s.pipelines.valueIterator();
        while (it.next()) |p| m.objc_release(p.*);
        s.pipelines.deinit(alloc);
        for (s.libraries) |lib| m.objc_release(lib);
        m.objc_release(s.sampler);
    }
    pub fn register(_: *Shaders, id: u64, kind: u32, _: []const u8) !void {
        if (id < 1 or id > 3 or (if (id == 3) @as(u64, 0) else id) != kind) return error.UnknownEffect;
    }
    fn library(s: *Shaders, program: Program) !Obj {
        const slot = &s.libraries[@backingInt(program)];
        var err: Obj = null;
        if (slot.* == null) {
            slot.* = send(Obj, s.device, "newLibraryWithSource:options:error:", .{ m.string(program.source()), null, &err }) orelse {
                m.fail(err);
                return error.MetalLibrary;
            };
        }
        return slot.*;
    }
    fn function(s: *Shaders, program: Program, bits: u8) !Obj {
        const lib = try s.library(program);
        const name = m.string("main0");
        const count: usize = switch (program) {
            .@"scroll.frag" => 1,
            .glass, .blur_effect, .fragment, .theme_wave => 8,
            else => 0,
        };
        if (count == 0) return send(Obj, lib, "newFunctionWithName:", .{name}) orelse error.MetalFunction;
        const values = m.get(m.class("MTLFunctionConstantValues"), "new") orelse return error.MetalConstants;
        defer m.objc_release(values);
        for (0..count) |idx| {
            const b = bits & (@as(u8, 1) << @intCast(idx)) != 0;
            send(void, values, "setConstantValue:type:atIndex:", .{ &b, 53, idx }); // MTLDataTypeBool
        }
        var err: Obj = null;
        return send(Obj, lib, "newFunctionWithName:constantValues:error:", .{ name, values, &err }) orelse {
            m.fail(err);
            return error.MetalFunction;
        };
    }
    fn computeKernel(s: *Shaders, program: Program, entry: [:0]const u8) !Obj {
        const lib = try s.library(program);
        const f = send(Obj, lib, "newFunctionWithName:", .{m.string(entry)}) orelse return error.MetalFunction;
        defer m.objc_release(f);
        var err: Obj = null;
        return send(Obj, s.device, "newComputePipelineStateWithFunction:error:", .{ f, &err }) orelse {
            m.fail(err);
            return error.MetalPipeline;
        };
    }
    pub fn horizontal(s: *Shaders) !Obj {
        if (s.horizontal_pipeline) |p| return p;
        s.horizontal_pipeline = try s.computeKernel(.down_horizontal, "main0");
        return s.horizontal_pipeline;
    }
    pub fn scrollDownHoriz(s: *Shaders) !Obj {
        if (s.scroll_down_horiz_pipeline) |p| return p;
        s.scroll_down_horiz_pipeline = try s.computeKernel(.scroll_blur_fused, "scroll_down_horiz");
        return s.scroll_down_horiz_pipeline;
    }
    pub fn scrollBlurV(s: *Shaders) !Obj {
        if (s.scroll_blur_v_pipeline) |p| return p;
        s.scroll_blur_v_pipeline = try s.computeKernel(.scroll_blur_fused, "scroll_blur_v");
        return s.scroll_blur_v_pipeline;
    }
    pub fn glassLensWrite(s: *Shaders) !Obj {
        if (s.glass_lens_write_pipeline) |p| return p;
        s.glass_lens_write_pipeline = try s.computeKernel(.scroll_blur_fused, "glass_lens_write");
        return s.glass_lens_write_pipeline;
    }
    pub fn get(s: *Shaders, key: Key) !Obj {
        if (s.pipelines.get(key)) |p| return p;
        try s.pipelines.ensureUnusedCapacity(alloc, 1);
        const vs = try s.function(key.program.vertexStage(), 0);
        defer m.objc_release(vs);
        const fs = try s.function(key.program, key.constants);
        defer m.objc_release(fs);
        const desc = m.get(m.class("MTLRenderPipelineDescriptor"), "new") orelse return error.MetalDescriptor;
        defer m.objc_release(desc);
        send(void, desc, "setVertexFunction:", .{vs});
        send(void, desc, "setFragmentFunction:", .{fs});
        send(void, desc, "setLabel:", .{m.string(@tagName(key.program))});
        const a = m.color0(desc);
        send(void, a, "setPixelFormat:", .{m.bgra});
        if (key.blend != .copy) {
            send(void, a, "setBlendingEnabled:", .{true});
            const source: usize = @intFromBool(key.blend == .over);
            send(void, a, "setSourceRGBBlendFactor:", .{source});
            send(void, a, "setSourceAlphaBlendFactor:", .{source});
            send(void, a, "setDestinationRGBBlendFactor:", .{5});
            send(void, a, "setDestinationAlphaBlendFactor:", .{5});
        }
        var err: Obj = null;
        const result = send(Obj, s.device, "newRenderPipelineStateWithDescriptor:error:", .{ desc, &err }) orelse {
            m.fail(err);
            return error.MetalPipeline;
        };
        s.pipelines.putAssumeCapacity(key, result);
        return result;
    }
};

test "Metal links every embedded vertex and fragment interface" {
    const pool = m.Pool.init();
    defer pool.deinit();
    const device = m.MTLCreateSystemDefaultDevice() orelse return error.SkipZigTest;
    defer m.objc_release(device);
    var shaders = try Shaders.init(device);
    defer shaders.deinit();
    _ = try shaders.horizontal();
    _ = try shaders.scrollDownHoriz();
    _ = try shaders.scrollBlurV();
    _ = try shaders.glassLensWrite();
    for (@backingInt(Program.fragment)..@backingInt(Program.clear) + 1) |n| {
        _ = try shaders.get(.{ .program = @fromBackingInt(@intCast(n)) });
    }
}
