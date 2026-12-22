//! macOS renderer. All GPU objects and command encoding are owned here.
//! The window provides a CAMetalLayer; offscreen users need no window at all.
const std = @import("std");
const common = @import("renderer_common.zig");
const zui = @import("zui");
const m = @import("metal.zig");
const comp = @import("metal_compositor.zig");
const res = @import("metal_resources.zig");
const pipes = @import("metal_shaders.zig");
const Obj = m.Obj;
const send = m.send;
const Image = res.Image;
const alloc = std.heap.c_allocator;
pub const FrameTimer = @import("frame_timer.zig");
pub const tracks_drawables = true;
pub const supports_ca_layers = true;
pub const UploadRect = draw.UploadRect;
pub const theme_wave_shader = @embedFile("shaders/metal/theme_wave.metal");
const draw = @import("draw_types.zig");
pub const Instance = draw.Instance;
pub const Scissor = draw.Scissor;
pub const FilterPass = draw.FilterPass;
pub const Backdrop = draw.Backdrop;
pub const DrawBatch = draw.DrawBatch;
pub const DrawList = draw.DrawList;
pub const FrameStats = draw.FrameStats;
pub const SampleRegion = draw.SampleRegion;
pub const backdropSig = draw.backdropSig;
pub const slice = draw.slice;
pub const retained_sample = draw.retained_sample;
pub const uniform_sample = draw.uniform_sample;
pub const partial_sample = draw.partial_sample;
pub const fast_ui_batch = draw.fast_ui_batch;
pub const fast_grad_batch = draw.fast_grad_batch;
pub const fast_shadow_batch = draw.fast_shadow_batch;

pub fn translatedClass(base: u32) u32 {
    return switch (base) {
        2, 4 => 1 | 4,
        8, 16 => 1 | base,
        else => 1,
    };
}

const Box = Scissor;
const List = DrawList;
const Batch = DrawBatch;
const Sample = struct {
    key: ?u64 = null,
    backdrop_sig: u64 = 0,
    is_uniform: bool = false,
    last_frame: u64 = 0,
    image: Image = .{},
    fn reset(s: *Sample) void {
        s.image.deinit();
        s.* = .{};
    }
};

// Bounded damage history. If fragmentation exceeds the budget, merge the
// pair with the smallest extra area. A merged region is always replayed from
// a complete source (the frozen prefix plus suffix, or the retained canvas).
const Damage = struct {
    rects: [12]Box = undefined,
    count: usize = 0,
    fn items(d: *const Damage) []const Box {
        return d.rects[0..d.count];
    }
    fn add(d: *Damage, box: Box) void {
        if (box.empty()) return;
        var joined = box;
        var best: usize = 0;
        var cost: i64 = std.math.maxInt(i64);
        var i: usize = 0;
        while (i < d.count) {
            const prev = d.rects[i];
            const both = prev.combine(joined);
            const extra = prev.mergeWaste(joined, both);
            if (extra <= @max(256, @divTrunc(both.pixels(), 20))) {
                joined = both;
                d.count -= 1;
                d.rects[i] = d.rects[d.count];
                cost = std.math.maxInt(i64);
                i = 0;
            } else {
                if (extra < cost) {
                    cost = extra;
                    best = i;
                }
                i += 1;
            }
        }
        if (d.count == d.rects.len) {
            d.rects[best] = d.rects[best].combine(joined);
        } else {
            d.rects[d.count] = joined;
            d.count += 1;
        }
    }
    fn include(d: *Damage, boxes: []const Box) void {
        for (boxes) |box| d.add(box);
    }
};
const History = struct { tex: Obj = null, dirty: Damage = .{} };
const Slot = struct { cb: Obj = null, page: res.Page = .{} };
// The terminal launchpad is often the first frosted surface in an empty
// workspace. Build its missing pipelines alongside the existing overlay warmup.
// Only the render thread ever writes to the live shader cache.
const BlurWarmup = struct {
    thread: ?std.Thread = null,
    ready: std.atomic.Value(bool) = .init(false),
    cache: pipes.Shaders = undefined,

    fn start(w: *BlurWarmup, shaders: *const pipes.Shaders) void {
        if (w.thread != null or w.ready.load(.monotonic)) return;
        w.cache = .{ .device = shaders.device, .sampler = null };
        const needs_blur = shaders.scroll_down_horiz_pipeline == null or shaders.scroll_blur_v_pipeline == null;
        w.thread = std.Thread.spawn(.{}, compile, .{ w, needs_blur }) catch null;
    }

    fn compile(w: *BlurWarmup, needs_blur: bool) void {
        defer w.ready.store(true, .release);
        const pool = m.Pool.init();
        defer pool.deinit();
        _ = w.cache.get(.{ .program = .blur_effect_fast, .blend = .over }) catch null;
        _ = w.cache.get(.{ .program = .clear }) catch null;
        if (needs_blur) {
            _ = w.cache.scrollDownHoriz() catch null;
            _ = w.cache.scrollBlurV() catch null;
        }
    }

    fn collect(w: *BlurWarmup, target: ?*pipes.Shaders) void {
        const thread = w.thread orelse return;
        if (target != null and !w.ready.load(.acquire)) return;
        thread.join();
        w.thread = null;
        defer w.cache.deinit();
        const shaders = target orelse return;
        // A frame may have populated a slot while the compiler was running.
        var it = w.cache.pipelines.iterator();
        while (it.next()) |entry| {
            const slot = shaders.pipelines.getOrPut(alloc, entry.key_ptr.*) catch continue;
            if (!slot.found_existing) slot.value_ptr.* = m.objc_retain(entry.value_ptr.*);
        }
        if (shaders.scroll_down_horiz_pipeline == null) shaders.scroll_down_horiz_pipeline = m.objc_retain(w.cache.scroll_down_horiz_pipeline);
        if (shaders.scroll_blur_v_pipeline == null) shaders.scroll_blur_v_pipeline = m.objc_retain(w.cache.scroll_blur_v_pipeline);
    }
};
const Target = struct { width: u32, height: u32, recording: bool = false, stale: bool = false };
const Native = struct { target: Target };
const Mode = enum { clear, patch, restore, sample, direct, load };
const Inputs = struct {
    instances: res.Range,
    stops: res.Range,
    mask: Obj,
    color: Obj,
    globals: [4]f32,
    prepared: ?struct { area: Box, end: usize } = null,
};

// The menu's outline and its shadow stay hollow throughout the zoom. Clip
// work in device pixels, leaving the original local-space AA on both edges.
fn transparentCenter(list: *const List, b: *const Batch) ?Box {
    if (b.classes != 5 and b.classes != 9) return draw.transparentCenter(list, b);
    if (b.count != 1 or b.effect_id != 0 or b.flags != 0) return null;
    const instances: [*]align(1) const Instance = @ptrCast(list.instances.?);
    const i = &instances[b.start];
    const x = i.transform0;
    const y = i.transform1;
    if (x[3] != 1 or x[1] != 0 or y[0] != 0 or x[0] <= 0 or y[1] <= 0 or
        i.transform2[0] != 0 or i.transform2[1] != 0 or i.transform2[2] != 0) return null;
    const shadow = b.classes == 9;
    if (!shadow and (i.params[1] != 0 or i.params[2] != 0)) return null;
    const q = if (shadow) i.uv else i.rect;
    const pad = draw.transparentInset(i, shadow) orelse return null;
    if (q[2] <= pad * 2 or q[3] <= pad * 2) return null;
    const box = Box{
        .left = @intFromFloat(@ceil((q[0] + pad) * x[0] + x[2] + 2)),
        .top = @intFromFloat(@ceil((q[1] + pad) * y[1] + y[2] + 2)),
        .right = @intFromFloat(@floor((q[0] + q[2] - pad) * x[0] + x[2] - 2)),
        .bottom = @intFromFloat(@floor((q[1] + q[3] - pad) * y[1] + y[2] - 2)),
    };
    return if (box.large()) box else null;
}

fn zoomShadow(list: *const List, b: *const Batch) bool {
    if (b.classes != 9 or b.flags != 0 or b.clip_mask != 0) return false;
    const instances: [*]align(1) const Instance = @ptrCast(list.instances.?);
    for (instances[b.start..][0..b.count]) |i| {
        if (i.params[0] != 1 or i.params[1] != 0 or i.params[2] <= 0 or i.uv[2] <= 0 or i.uv[3] <= 0 or
            i.radii[0] < 0 or i.inner[0] < 0 or
            i.transform0[3] != 1 or i.transform1[3] != 3 or i.transform0[1] != 0 or i.transform1[0] != 0 or
            i.transform2[0] != 0 or i.transform2[1] != 0 or i.transform2[2] != 0) return false;
        for (1..4) |j| if (i.radii[j] != i.radii[0] or i.inner[j] != i.inner[0]) return false;
    }
    return true;
}

fn zoomUI(list: *const List, b: *const Batch) bool {
    // The glyph shader samples in local space, including rotated spinner masks.
    // Class 1 can contain arbitrary transforms and paints, so check every instance.
    const masks_only = b.classes == 1;
    if ((!masks_only and b.classes != 5 and b.classes != 17 and b.classes != 21) or b.flags != 0 or b.clip_mask != 0) return false;
    const instances: [*]align(1) const Instance = @ptrCast(list.instances.?);
    for (instances[b.start..][0..b.count]) |i| {
        if (i.transform0[3] != 1 or (i.transform1[3] != 3 and i.transform1[3] != 0) or
            (!masks_only and (i.transform0[1] != 0 or i.transform1[0] != 0)) or
            i.transform2[0] != 0 or i.transform2[1] != 0 or i.transform2[2] != 0) return false;
        if (i.transform1[3] == 0) {
            for (1..4) |j| if (i.clip_radii[j] != i.clip_radii[0]) return false;
        }
        if (i.clip_radii[0] < 0) return false;
        // Glyphs use radii and inner for contrast, not rounded corners.
        if (i.params[0] == 2 and i.params[2] == 0) continue;
        if (masks_only or i.params[0] != 0 or i.params[1] != 0 or i.radii[0] < 0 or i.inner[0] < 0 or
            (i.params[2] != 0 and (i.params[2] != 4 or i.color2[1] < 1))) return false;
        for (1..4) |j| if (i.radii[j] != i.radii[0] or i.inner[j] != i.inner[0]) return false;
    }
    return true;
}

pub const Renderer = struct {
    pub const supports_ca_layers = true;
    pub const LayerPose = comp.Pose;
    pub const max_chrome_layers = comp.max_chrome_layers;
    pub const ScrollSurfaceInfo = struct {
        view: Scissor,
        ring_y: u32,
        ring_h: u32,
        uniform: bool,
        dirty_pixels: bool,
    };
    pub const LayerSlice = struct {
        list: ?*const DrawList = null,
        box: Scissor = std.mem.zeroes(Scissor),
        pose: LayerPose = .{},
        content_key: u64 = 0,
        geom_key: u64 = 0,
        z_pos: f64 = 15.0,
    };
    pub const LensSpec = struct {
        geom_key: u64 = 0,
        list: ?*const DrawList = null,
        box: Scissor = std.mem.zeroes(Scissor),
        content_key: u64 = 0,
        sample_slot: usize = 0,
        sample_key: u64 = 0,
        bk: Backdrop = std.mem.zeroes(Backdrop),
        sample_uniform: ?[4]f32 = null,
        sample_change: ?Scissor = null,
    };

    device: Obj,
    queue: Obj,
    layer: Obj,
    backend: Native,
    resources: res.Resources,
    shaders: pipes.Shaders,
    blur_warmup: BlurWarmup = .{},
    samples: std.ArrayList(Sample) = .empty,
    temporary: Sample = .{},
    slots: [2]Slot = @splat(.{}),
    slot: usize = 0,
    gpu_stalled: bool = false,
    cb: Obj = null,
    measured: ?usize = null,
    stats: FrameStats,
    current: FrameStats = std.mem.zeroes(FrameStats),
    damage: std.ArrayList(Box) = .empty,
    copy_regions: std.ArrayList(Box) = .empty,
    present_damage: std.ArrayList(Box) = .empty,
    fragments: std.ArrayList(Box) = .empty,
    valid_surface: bool = false,
    valid_backdrop: bool = false,
    present_whole: bool = true,
    present_deferred: bool = false,
    direct_window: bool = false,
    submission_id: u64 = 0,
    queue_submissions: u64 = 0,
    pending_surface: [12]Box = undefined,
    pending_count: usize = 0,
    last_canvas_frame: u64 = 0,
    history: [3]History = @splat(.{}),
    eviction: usize = 0,
    compositor: comp.Compositor = .{},

    pub fn open(surface: ?zui.Surface, w: u32, h: u32, scale: f32) !*Renderer {
        return openWithCache(surface, w, h, scale, null);
    }
    pub fn openWithCache(surface: ?zui.Surface, w: u32, h: u32, _: f32, _: ?[]const u8) !*Renderer {
        if (w == 0 or h == 0 or @max(w, h) > 16384) return error.InvalidExtent;
        const pool = m.Pool.init();
        defer pool.deinit();
        const device = m.MTLCreateSystemDefaultDevice() orelse return error.NoMetalDevice;
        errdefer m.objc_release(device);
        const queue = m.get(device, "newCommandQueue") orelse return error.MetalQueue;
        errdefer m.objc_release(queue);
        const layer = if (surface) |s| m.objc_retain(s.window) else null;
        errdefer m.objc_release(layer);
        if (layer != null) send(void, layer, "setDevice:", .{device});
        var shaders = try pipes.Shaders.init(device);
        errdefer shaders.deinit();
        var resources = res.Resources{ .device = device };
        errdefer resources.deinit();
        try resources.dummy.fit(device, 1, 1);
        var stats = std.mem.zeroes(FrameStats);
        const name = m.utf8(m.get(device, "name"));
        const len = @min(name.len, stats.adapter_name.len - 1);
        @memcpy(stats.adapter_name[0..len], name[0..len]);
        const r = try alloc.create(Renderer);
        r.* = .{ .device = device, .queue = queue, .layer = layer, .resources = resources, .shaders = shaders, .backend = .{ .target = .{ .width = w, .height = h } }, .stats = stats };
        return r;
    }
    pub fn prewarmOverlayPipelines(r: *Renderer) void {
        const pool = m.Pool.init();
        defer pool.deinit();
        r.blur_warmup.start(&r.shaders);
        for ([_]pipes.Program{ .glass, .blur_effect, .fast_shadow, .@"fast_ui.frag", .zoom_shadow, .zoom_ui }) |p| {
            _ = r.shaders.get(.{ .program = p, .blend = .over }) catch continue;
        }
    }
    pub fn close(r: *Renderer) void {
        const pool = m.Pool.init();
        defer pool.deinit();
        r.blur_warmup.collect(null);
        if (r.cb != null) r.abandon();
        for (&r.slots) |*s| {
            m.wait(s.cb) catch {};
            m.objc_release(s.cb);
            s.page.deinit();
        }
        r.forget();
        r.temporary.reset();
        for (r.samples.items) |*s| s.reset();
        r.samples.deinit(alloc);
        r.damage.deinit(alloc);
        r.copy_regions.deinit(alloc);
        r.fragments.deinit(alloc);
        r.present_damage.deinit(alloc);
        r.compositor.deinit();
        r.resources.deinit();
        r.shaders.deinit();
        m.objc_release(r.layer);
        m.objc_release(r.queue);
        m.objc_release(r.device);
        alloc.destroy(r);
    }
    fn full(r: *const Renderer) Box {
        return Box.full(r.backend.target.width, r.backend.target.height);
    }
    fn forget(r: *Renderer) void {
        for (&r.history) |*h| {
            m.objc_release(h.tex);
            h.* = .{};
        }
    }
    fn invalidate(r: *Renderer) void {
        _ = r.compositor.hideAll();
        r.compositor.resetBase();
        r.forget();
        for (r.samples.items) |*s| s.key = null;
        r.valid_surface = false;
        r.valid_backdrop = false;
        r.pending_count = 0;
        r.present_whole = true;
        r.present_deferred = false;
    }
    pub fn markSurfaceInvalidated(r: *Renderer) void {
        if (r.cb != null) r.abandon();
        r.invalidate();
        r.backend.target.stale = true;
    }
    pub fn resize(r: *Renderer, w: u32, h: u32, _: f32) !void {
        if (w == 0 or h == 0 or @max(w, h) > 16384) return error.InvalidExtent;
        if (r.cb != null) r.abandon();
        if (w != r.backend.target.width or h != r.backend.target.height) {
            r.invalidate();
            r.backend.target.width = w;
            r.backend.target.height = h;
        }
    }
    pub fn reserveSamples(r: *Renderer, count: usize) !void {
        const n = r.samples.items.len;
        if (count <= n) return;
        try r.samples.resize(alloc, count);
        @memset(r.samples.items[n..], .{});
    }
    pub fn touchSample(r: *Renderer, index: usize) void {
        if (index < r.samples.items.len) r.samples.items[index].last_frame = r.resources.frame;
    }
    pub fn hasScrollLayer(r: *const Renderer) bool {
        return r.resources.scroll != 0;
    }
    pub fn hasBackdropImage(r: *const Renderer) bool {
        return r.resources.frozen.tex != null;
    }
    pub fn hasTransientMemory(r: *const Renderer) bool {
        if (r.resources.transient() or r.temporary.image.tex != null or r.compositor.hasTransientMemory()) return true;
        for (r.samples.items) |s| if (s.image.tex != null and r.resources.frame -| s.last_frame > 30) return true;
        return false;
    }
    pub fn releaseIdleBackdrop(r: *Renderer) void {
        if (r.cb != null) return;
        r.resources.frozen.deinit();
        r.valid_backdrop = false;
    }
    pub fn trimIdle(r: *Renderer, idle: u64, force: bool) void {
        if (r.cb != null) return;
        // A direct drawable or a layer stack can keep presenting for an
        // entire scroll without reading the fallback canvas. Only discard
        // an already stale canvas. Deferred presentation and readback still
        // require the last complete one. The next fallback sees full damage.
        if (r.pending_count != 0 and !r.present_deferred and r.resources.canvas_image.tex != null and
            r.resources.frame -| r.last_canvas_frame >= idle)
        {
            r.resources.canvas_image.deinit();
            r.pending_surface[0] = r.full();
            r.pending_count = 1;
        }
        if (!r.valid_backdrop and !r.compositor.isActive()) r.releaseIdleBackdrop();
        for (r.samples.items) |*s| if (r.resources.frame -| s.last_frame > idle) {
            s.reset();
        };
        if (force or r.resources.frame -| r.temporary.last_frame > idle) r.temporary.reset();
        r.resources.trim(idle, force);
        r.compositor.trimIdle(force);
        if (!r.compositor.scroll.visible and r.resources.scroll == 0) {
            const pool = m.Pool.init();
            defer pool.deinit();
            m.Transaction.begin();
            r.compositor.scroll.releaseSurface();
            m.Transaction.commit();
        }
        if (force) {
            for (&r.slots) |*s| if (s.page.capacity > 1024 * 1024) {
                s.page.deinit();
            };
        }
    }
    pub fn reclaimBackground(r: *Renderer) void {
        r.markSurfaceInvalidated();
        r.resources.canvas_image.deinit();
        r.releaseIdleBackdrop();
        for (r.samples.items) |*s| s.reset();
        r.trimIdle(0, true);
    }

    pub fn gpuTime(r: *Renderer, wait: bool) u64 {
        const i = r.measured orelse return r.stats.gpu_ns;
        const cb = r.slots[i].cb;
        if (!wait and m.pending(cb)) return 0;
        m.wait(cb) catch {
            r.invalidate();
            return 0;
        };
        const elapsed = send(f64, cb, "GPUEndTime", .{}) - send(f64, cb, "GPUStartTime", .{});
        r.measured = null;
        r.stats.gpu_ns = if (elapsed > 0) @intFromFloat(elapsed * 1e9) else 0;
        return r.stats.gpu_ns;
    }
    fn page(r: *Renderer) *res.Page {
        return &r.slots[r.slot].page;
    }
    pub fn waitingForGpu(r: *Renderer) bool {
        if (!r.gpu_stalled) return false;
        for (r.slots) |s| if (m.pending(s.cb)) return true;
        r.gpu_stalled = false;
        return false;
    }
    fn waitForSlot(r: *Renderer, index: usize, target: m.Status) !void {
        const s = &r.slots[index];
        m.waitFor(s.cb, target) catch |err| {
            if (err == error.GpuTimeout) {
                // The GPU may still read this slot's upload page. Keep both until completion.
                r.gpu_stalled = true;
            } else {
                m.objc_release(s.cb);
                s.cb = null;
            }
            if (r.measured == index) r.measured = null;
            r.invalidate();
            return err;
        };
    }
    pub fn begin(r: *Renderer) !void {
        if (r.cb != null) return error.FrameActive;
        if (r.waitingForGpu()) return error.GpuTimeout;
        const pool = m.Pool.init();
        defer pool.deinit();
        r.blur_warmup.collect(&r.shaders);
        const next = (r.slot + 1) % r.slots.len;
        try r.waitForSlot(next, .completed);
        r.slot = next;
        const s = &r.slots[r.slot];
        if (r.measured == r.slot) _ = r.gpuTime(false);
        m.objc_release(s.cb);
        s.cb = null;
        if (r.backend.target.stale) {
            r.forget();
            r.backend.target.stale = false;
        }
        s.page.used = 0;
        r.copy_regions.clearRetainingCapacity();
        r.cb = m.objc_retain(m.get(r.queue, "commandBuffer")) orelse return error.MetalCommandBuffer;
        r.backend.target.recording = true;
        if (r.resources.frame == 0) {
            errdefer r.abandon();
            const clear = try m.render(r.cb, r.resources.dummy.tex, .clear, @splat(0));
            m.end(clear);
        }
        r.resources.frame +%= 1;
        r.current = std.mem.zeroes(FrameStats);
        r.current.adapter_name = r.stats.adapter_name;
    }
    fn commit(r: *Renderer) void {
        r.slots[r.slot].cb = r.cb;
        send(void, r.cb, "commit", .{});
        r.measured = r.slot;
        r.cb = null;
        r.backend.target.recording = false;
        r.queue_submissions +%= 1;
    }
    pub fn abandon(r: *Renderer) void {
        // Preserve previously encoded texture uploads. Never reuse partially
        // rendered content as the basis for a subsequent incremental frame.
        if (r.cb != null) r.commit();
        r.invalidate();
        if (r.resources.scroll != 0) r.resources.drop(r.resources.scroll) catch {};
    }
    pub fn uploadImage(r: *Renderer, old: u64, w: u32, h: u32, fmt: u32, box: UploadRect, bytes: []const u8, stride: usize) !u64 {
        if (r.cb == null) return error.NoFrame;
        const pool = m.Pool.init();
        defer pool.deinit();
        return r.resources.upload(r.cb, r.page(), old, w, h, fmt, box, bytes, stride);
    }
    fn scissor(enc: Obj, b: Box) void {
        send(void, enc, "setScissorRect:", .{m.Scissor{ .x = @intCast(b.left), .y = @intCast(b.top), .width = @intCast(b.right - b.left), .height = @intCast(b.bottom - b.top) }});
    }
    fn quad(r: *Renderer, enc: Obj, tw: usize, th: usize, area: Box) void {
        if (area.empty() or tw == 0 or th == 0) return;
        const inv_w = 2.0 / @as(f32, @floatFromInt(tw));
        const inv_h = 2.0 / @as(f32, @floatFromInt(th));
        const ndc = [4]f32{
            @as(f32, @floatFromInt(area.left)) * inv_w - 1.0,
            1.0 - @as(f32, @floatFromInt(area.top)) * inv_h,
            @as(f32, @floatFromInt(area.right)) * inv_w - 1.0,
            1.0 - @as(f32, @floatFromInt(area.bottom)) * inv_h,
        };
        send(void, enc, "setVertexBytes:length:atIndex:", .{ &ndc, @sizeOf(@TypeOf(ndc)), 0 });
        scissor(enc, area);
        send(void, enc, "drawPrimitives:vertexStart:vertexCount:", .{ 4, 0, 4 });
        r.current.draw_calls += 1;
    }
    fn texture(enc: Obj, t: Obj, index: usize) void {
        send(void, enc, "setFragmentTexture:atIndex:", .{ t, index });
    }
    fn pipeline(r: *Renderer, enc: Obj, key: pipes.Key) !void {
        send(void, enc, "setRenderPipelineState:", .{try r.shaders.get(key)});
    }
    fn pass(r: *Renderer, source: Obj, out: Image, area: Box, p: *const FilterPass, program: pipes.Program, keep: bool) !void {
        if (area.empty()) return;
        const enc = try m.render(r.cb, out.tex, if (keep) .load else .discard, @splat(0));
        defer m.end(enc);
        try r.pipeline(enc, .{ .program = program });
        send(void, enc, "setFragmentBytes:length:atIndex:", .{ p, @sizeOf(FilterPass), 0 });
        texture(enc, source, 0);
        send(void, enc, "setFragmentSamplerState:atIndex:", .{ r.shaders.sampler, 0 });
        const inv_w = 2.0 / @as(f32, @floatFromInt(out.width));
        const inv_h = 2.0 / @as(f32, @floatFromInt(out.height));
        const ndc = [4]f32{
            @as(f32, @floatFromInt(area.left)) * inv_w - 1.0,
            1.0 - @as(f32, @floatFromInt(area.top)) * inv_h,
            @as(f32, @floatFromInt(area.right)) * inv_w - 1.0,
            1.0 - @as(f32, @floatFromInt(area.bottom)) * inv_h,
        };
        send(void, enc, "setVertexBytes:length:atIndex:", .{ &ndc, @sizeOf(@TypeOf(ndc)), 0 });
        scissor(enc, area);
        send(void, enc, "drawPrimitives:vertexStart:vertexCount:", .{ 4, 0, 4 });
        r.current.blur_passes += 1;
    }
    fn horizontal(r: *Renderer, source: Obj, dest: Obj, bk: *const Backdrop, box: Box) !void {
        if (box.empty()) return;
        const pipeline_state = try r.shaders.horizontal();
        const enc = m.get(r.cb, "computeCommandEncoder") orelse return error.MetalEncoder;
        defer m.end(enc);
        var p = extern struct { down: FilterPass, last: [2]i32, first: [2]i32, end: [2]i32 }{
            .down = bk.down,
            .last = bk.blur_h.limit,
            .first = .{ box.left, box.top },
            .end = .{ box.right, box.bottom },
        };
        p.down.radius = bk.blur_h.radius;
        p.down.sigma = bk.blur_h.sigma;
        send(void, enc, "setComputePipelineState:", .{pipeline_state});
        send(void, enc, "setBytes:length:atIndex:", .{ &p, @sizeOf(@TypeOf(p)), 0 });
        send(void, enc, "setTexture:atIndex:", .{ source, 0 });
        send(void, enc, "setTexture:atIndex:", .{ dest, 1 });
        send(void, enc, "setSamplerState:atIndex:", .{ r.shaders.sampler, 0 });
        const width: usize = @intCast(box.right - box.left);
        const height: usize = @intCast(box.bottom - box.top);
        send(void, enc, "dispatchThreadgroups:threadsPerThreadgroup:", .{
            m.Size{ .width = (width + 63) / 64, .height = (height + 1) / 2 },
            m.Size{ .width = 64, .height = 2 },
        });
        r.current.blur_passes += 1;
    }
    const FusedBlurParams = extern struct {
        origin: [2]i32,
        src_limit: [2]i32,
        dst_limit: [2]i32,
        h_origin: [2]i32,
        h_end: [2]i32,
        out_origin: [2]i32,
        out_end: [2]i32,
        view_origin: [2]i32,
        view_end: [2]i32,
        down: i32,
        radius: i32,
        sigma: f32,
        ring_y: i32,
        ring_h: i32,
        scroll_uniform: i32,
        has_scroll: i32,
        _pad: i32 = 0,
    };
    comptime {
        if (@sizeOf(FusedBlurParams) != 104) @compileError("FusedBlurParams size mismatch with scroll_blur_fused.metal");
    }

    fn canFusedBlur(bk: *const Backdrop) bool {
        return bk.has_blur != 0 and bk.down.mode == 0 and bk.blur_h.mode == 0 and bk.blur_v.mode == 0 and
            bk.blur_h.radius == bk.blur_v.radius and bk.blur_h.sigma == bk.blur_v.sigma and
            bk.blur_h.radius >= 1 and bk.blur_h.radius <= 32 and
            bk.down.down >= 1 and bk.down.down <= 8 and bk.blur_h.sigma > 0;
    }

    const GlassComputeParams = extern struct {
        inst: Instance,
        scissor: [4]i32,
    };
    comptime {
        if (@sizeOf(GlassComputeParams) != @sizeOf(Instance) + 16) @compileError("GlassComputeParams size mismatch");
    }

    fn extractFastGlassCompute(list: *const List) ?GlassComputeParams {
        if (list.batch_count != 1 or list.instance_count < 1) return null;
        const batches: [*]const Batch = list.batches orelse return null;
        const b = &batches[0];
        if (b.effect_id != 1 or b.count != 1 or (b.flags & 1) != 0 or b.clip_mask != 0) return null;
        const insts: [*]align(1) const Instance = @ptrCast(list.instances orelse return null);
        const inst = insts[b.start];
        if (inst.transform0[3] != 0 or inst.params[1] != 0) return null;
        if (inst.transform1[3] >= 0.5 and inst.transform1[3] < 1.5) return null;
        return .{
            .inst = inst,
            .scissor = .{ b.scissor.left, b.scissor.top, b.scissor.right, b.scissor.bottom },
        };
    }

    fn dispatchGlassCompute(r: *Renderer, enc: Obj, gp: *const GlassComputeParams, lens_tex: Obj, dst_tex: Obj, w: u32, h: u32) !void {
        const p_glass = try r.shaders.glassLensWrite();
        send(void, enc, "setComputePipelineState:", .{p_glass});
        send(void, enc, "setBytes:length:atIndex:", .{ gp, @sizeOf(GlassComputeParams), 0 });
        send(void, enc, "setTexture:atIndex:", .{ lens_tex, 0 });
        send(void, enc, "setTexture:atIndex:", .{ dst_tex, 1 });
        send(void, enc, "setSamplerState:atIndex:", .{ r.shaders.sampler, 0 });
        send(void, enc, "dispatchThreadgroups:threadsPerThreadgroup:", .{
            m.Size{ .width = (w + 15) / 16, .height = (h + 7) / 8 },
            m.Size{ .width = 16, .height = 8 },
        });
        r.current.draw_calls += 1;
        r.current.instances += 1;
    }

    fn fusedBlurAndGlass(
        r: *Renderer,
        frozen_tex: Obj,
        scroll_tex: Obj,
        out: Image,
        bk: *const Backdrop,
        region: SampleRegion,
        scroll_info: ?ScrollSurfaceInfo,
        glass_opt: ?struct { params: GlassComputeParams, dst_tex: Obj, w: u32, h: u32 },
    ) !bool {
        if (!canFusedBlur(bk) or (out.usage & 2) == 0) return false;
        const do_blur = !region.output.empty() and !region.horizontal.empty();
        if (!do_blur and glass_opt == null) return true;
        const p_horiz = if (do_blur) try r.shaders.scrollDownHoriz() else null;
        const p_vert = if (do_blur) try r.shaders.scrollBlurV() else null;
        const mid = &r.resources.scratch[0];
        if (do_blur) try r.resources.fitScratch(0, bk.width, bk.height);
        const enc = m.get(r.cb, "computeCommandEncoder") orelse return error.MetalEncoder;
        defer m.end(enc);
        if (do_blur) {
            const si = scroll_info;
            const p = FusedBlurParams{
                .origin = bk.down.origin,
                .src_limit = bk.down.limit,
                .dst_limit = bk.blur_h.limit,
                .h_origin = .{ region.horizontal.left, region.horizontal.top },
                .h_end = .{ region.horizontal.right, region.horizontal.bottom },
                .out_origin = .{ region.output.left, region.output.top },
                .out_end = .{ region.output.right, region.output.bottom },
                .view_origin = if (si) |s| .{ s.view.left, s.view.top } else .{ 0, 0 },
                .view_end = if (si) |s| .{ s.view.right, s.view.bottom } else .{ 0, 0 },
                .down = bk.down.down,
                .radius = bk.blur_h.radius,
                .sigma = bk.blur_h.sigma,
                .ring_y = if (si) |s| @intCast(s.ring_y) else 0,
                .ring_h = if (si) |s| @intCast(s.ring_h) else 1,
                .scroll_uniform = if (si) |s| @intFromBool(s.uniform) else 0,
                .has_scroll = @intFromBool(si != null),
            };
            // Stage 1: Composite + bilinear downsample + horizontal Gaussian blur -> scratch[0].
            send(void, enc, "setComputePipelineState:", .{p_horiz.?});
            send(void, enc, "setBytes:length:atIndex:", .{ &p, @sizeOf(FusedBlurParams), 0 });
            send(void, enc, "setTexture:atIndex:", .{ frozen_tex, 0 });
            send(void, enc, "setTexture:atIndex:", .{ if (si != null) scroll_tex else r.resources.dummy.tex, 1 });
            send(void, enc, "setTexture:atIndex:", .{ mid.tex, 2 });
            send(void, enc, "setSamplerState:atIndex:", .{ r.shaders.sampler, 0 });
            const hw: usize = @intCast(region.horizontal.right - region.horizontal.left);
            const hh: usize = @intCast(region.horizontal.bottom - region.horizontal.top);
            send(void, enc, "dispatchThreadgroups:threadsPerThreadgroup:", .{
                m.Size{ .width = (hw + 63) / 64, .height = (hh + 1) / 2 },
                m.Size{ .width = 64, .height = 2 },
            });
            // Barrier on texture writes inside the same compute encoder before Stage 2 vertical blur.
            send(void, enc, "memoryBarrierWithScope:", .{@as(usize, 2)}); // MTLBarrierScopeTextures
            send(void, enc, "setComputePipelineState:", .{p_vert.?});
            send(void, enc, "setBytes:length:atIndex:", .{ &p, @sizeOf(FusedBlurParams), 0 });
            send(void, enc, "setTexture:atIndex:", .{ mid.tex, 0 });
            send(void, enc, "setTexture:atIndex:", .{ out.tex, 1 });
            const ow: usize = @intCast(region.output.right - region.output.left);
            const oh: usize = @intCast(region.output.bottom - region.output.top);
            send(void, enc, "dispatchThreadgroups:threadsPerThreadgroup:", .{
                m.Size{ .width = (ow + 7) / 8, .height = (oh + 31) / 32 },
                m.Size{ .width = 8, .height = 32 },
            });
            r.current.blur_passes += 1;
        }
        if (glass_opt) |g| {
            if (do_blur) send(void, enc, "memoryBarrierWithScope:", .{@as(usize, 2)});
            try r.dispatchGlassCompute(enc, &g.params, out.tex, g.dst_tex, g.w, g.h);
        }
        return true;
    }

    fn fusedBlur(r: *Renderer, frozen_tex: Obj, scroll_tex: Obj, out: Image, bk: *const Backdrop, region: SampleRegion, scroll_info: ?ScrollSurfaceInfo) !bool {
        return r.fusedBlurAndGlass(frozen_tex, scroll_tex, out, bk, region, scroll_info, null);
    }

    fn blur(r: *Renderer, source: Obj, out: Image, bk: *const Backdrop, region: SampleRegion, partial: bool) !void {
        if (bk.has_blur == 0) return r.pass(source, out, Box.full(bk.width, bk.height), &bk.down, .down, false);
        if (try r.fusedBlur(source, r.resources.dummy.tex, out, bk, region, null)) return;
        const pair = &r.resources.scratch;
        try r.resources.fitScratch(0, bk.width, bk.height);
        if (bk.down.mode == 0 and bk.blur_h.mode == 0 and bk.blur_h.radius >= 0 and bk.blur_h.radius <= 32) {
            try r.horizontal(source, pair[0].tex, bk, region.horizontal);
            return r.pass(pair[0].tex, out, region.output, &bk.blur_v, .blur, partial);
        }
        try r.resources.fitScratch(1, bk.width, bk.height);
        try r.pass(source, pair[0], region.down, &bk.down, .down, false);
        try r.pass(pair[0].tex, pair[1], region.horizontal, &bk.blur_h, .blur, false);
        try r.pass(pair[1].tex, out, region.output, &bk.blur_v, .blur, partial);
    }
    pub fn blurImage(r: *Renderer, input: u64, bk: *const Backdrop) !u64 {
        if (r.cb == null) return error.NoFrame;
        const pool = m.Pool.init();
        defer pool.deinit();
        const source = try r.resources.resolve(input);
        const handle = try r.resources.target(.blur, 0, bk.width, bk.height);
        if (input == handle) return error.FeedbackLoop;
        try r.blur(source, r.resources.textures.get(handle).?.image, bk, SampleRegion.compute(bk, null), false);
        return handle;
    }
    fn sample(r: *Renderer, b: *const Batch) !*Sample {
        if (b.flags & retained_sample == 0) return &r.temporary;
        if (b.shader_textures[0] >= r.samples.items.len) return error.InvalidBackdrop;
        return &r.samples.items[b.shader_textures[0]];
    }
    fn partialSample(slot: *const Sample, b: *const Batch, bk: *const Backdrop) bool {
        return b.flags & partial_sample != 0 and slot.key != null and !slot.is_uniform and slot.backdrop_sig == backdropSig(bk) and slot.image.width == bk.width and slot.image.height == bk.height;
    }
    fn updateSample(r: *Renderer, src: Obj, b: *const Batch, bk: *const Backdrop, slot: *Sample) !void {
        const solid = b.flags & uniform_sample != 0;
        const prev_tex = slot.image.tex;
        try slot.image.fitUsage(r.device, if (solid) 1 else bk.width, if (solid) 1 else bk.height, if (solid) 5 else 7);
        const partial = !solid and slot.image.tex == prev_tex and partialSample(slot, b, bk);
        if (solid) {
            const enc = try m.render(r.cb, slot.image.tex, .clear, @bitCast(b.shader_textures[2..4].*));
            m.end(enc);
        } else {
            try r.blur(src, slot.image, bk, if (partial) draw.sampleRegion(bk, b) else SampleRegion.compute(bk, null), partial);
        }
        slot.key = if (b.flags & retained_sample != 0) b.shader_textures[1] else null;
        slot.last_frame = r.resources.frame;
        slot.backdrop_sig = backdropSig(bk);
        slot.is_uniform = solid;
    }
    fn inputs(r: *Renderer, list: *const List) !Inputs {
        const instances = try slice(u8, list.instances, @as(usize, list.instance_count) * @sizeOf(Instance));
        const stops = std.mem.sliceAsBytes(try slice(f32, list.stops, list.stop_float_count));
        const split = std.mem.alignForward(usize, instances.len, 256);
        const block = try r.page().reserve(r.device, split + @max(16, stops.len));
        @memcpy(block.bytes[0..instances.len], instances);
        @memcpy(block.bytes[split..][0..stops.len], stops);
        return .{
            .instances = block,
            .stops = .{ .buf = block.buf, .offset = block.offset + split, .bytes = block.bytes[split..] },
            .mask = try r.resources.resolve(list.mask_atlas),
            .color = try r.resources.resolve(list.color_atlas),
            .globals = .{ @floatFromInt(list.width), @floatFromInt(list.height), 0, 0 },
        };
    }
    fn bindInputs(r: *Renderer, enc: Obj, in: *const Inputs) void {
        send(void, enc, "setVertexBuffer:offset:atIndex:", .{ in.instances.buf, in.instances.offset, 0 });
        send(void, enc, "setVertexBytes:length:atIndex:", .{ &in.globals, 16, 1 });
        for (0..5) |i| send(void, enc, "setFragmentSamplerState:atIndex:", .{ r.shaders.sampler, i });
    }
    fn fragmentBuffer(enc: Obj, range: res.Range, index: usize) void {
        send(void, enc, "setFragmentBuffer:offset:atIndex:", .{ range.buf, range.offset, index });
    }
    fn bindBatch(r: *Renderer, enc: Obj, list: *const List, in: *const Inputs, b: *const Batch, lens: Obj, compose: bool) !void {
        const blend: pipes.Blend = if (b.flags & 2 != 0) .hole else if (b.flags & 4 != 0) .copy else .over;
        if (b.effect_id == 3) {
            const uniforms = try slice(u8, list.uniform_data, list.uniform_data_len);
            const off = b.uniform_offset;
            if (off > uniforms.len or b.uniform_len > uniforms.len - off or b.uniform_len != 272) return error.UniformRange;
            try r.pipeline(enc, .{ .program = .theme_wave, .blend = .over });
            fragmentBuffer(enc, in.instances, 0);
            send(void, enc, "setFragmentBytes:length:atIndex:", .{ uniforms[off..].ptr, @as(usize, b.uniform_len), 1 });
            texture(enc, try r.resources.resolve(b.clip_mask), 0);
            texture(enc, in.mask, 1);
            texture(enc, try r.resources.resolve(b.shader_textures[0]), 2);
            texture(enc, try r.resources.resolve(b.shader_textures[1]), 3);
        } else if (b.effect_id != 0) {
            const insts: [*]align(1) const Instance = @ptrCast(list.instances.?);
            const inst = &insts[b.start];
            const transformed = inst.transform0[3] != 0;
            const fast = b.flags & 1 == 0 and !transformed and inst.params[1] == 0;
            const program: pipes.Program = if (b.effect_id == 1) (if (fast) .glass_fast else .glass) else if (fast) .blur_effect_fast else .blur_effect;
            const flags: u8 = @as(u8, @intFromBool(transformed)) | @as(u8, @intCast((b.flags & 1) << 1));
            try r.pipeline(enc, .{ .program = program, .blend = .over, .constants = flags });
            fragmentBuffer(enc, in.instances, 0);
            texture(enc, try r.resources.resolve(b.clip_mask), 0);
            texture(enc, lens, 1);
            if (!fast) texture(enc, in.mask, 2);
        } else if (draw.isScrollBatch(r.resources.scroll, list, b)) {
            const combine = compose and blend != .copy;
            try r.pipeline(enc, .{ .program = .@"scroll.frag", .blend = if (combine) .copy else blend, .constants = @intFromBool(combine) });
            texture(enc, try r.resources.resolve(b.image), 0);
            texture(enc, if (combine) r.resources.frozen.tex else r.resources.dummy.tex, 1);
        } else if (b.flags & fast_ui_batch != 0) {
            try r.pipeline(enc, .{ .program = .@"fast_ui.frag", .blend = blend });
            texture(enc, in.mask, 0);
        } else if (b.flags & fast_grad_batch != 0) {
            try r.pipeline(enc, .{ .program = .fast_grad, .blend = blend });
            fragmentBuffer(enc, in.instances, 0);
            fragmentBuffer(enc, in.stops, 1);
        } else if (b.flags & fast_shadow_batch != 0 or zoomShadow(list, b)) {
            try r.pipeline(enc, .{ .program = if (b.flags & fast_shadow_batch != 0) .fast_shadow else .zoom_shadow, .blend = .over });
            fragmentBuffer(enc, in.instances, 0);
        } else if (zoomUI(list, b)) {
            try r.pipeline(enc, .{ .program = .zoom_ui, .blend = .over });
            fragmentBuffer(enc, in.instances, 0);
            fragmentBuffer(enc, in.stops, 1);
            texture(enc, in.mask, 0);
        } else {
            // Mixed boxes, borders and glyphs share a pipeline even as rows enter the viewport.
            const classes = switch (b.classes) {
                2 | 4, 2 | 16, 4 | 16 => 2 | 4 | 16,
                else => b.classes,
            };
            const bits: u8 = if (classes == 1 or classes >= 128) 255 else @intCast((classes & 1) | ((b.flags & 1) << 1) | ((classes & 126) << 1));
            try r.pipeline(enc, .{ .program = .fragment, .blend = blend, .constants = bits });
            fragmentBuffer(enc, in.stops, 0);
            fragmentBuffer(enc, in.instances, 1);
            send(void, enc, "setFragmentBytes:length:atIndex:", .{ &in.globals, 16, 2 });
            texture(enc, try r.resources.resolve(b.clip_mask), 0);
            texture(enc, in.mask, 1);
            texture(enc, in.color, 2);
            texture(enc, try r.resources.resolve(b.image), 3);
            texture(enc, try r.resources.resolve(b.chroma), 4);
        }
    }
    fn drawBatch(r: *Renderer, enc: Obj, b: *const Batch, area: Box) void {
        if (area.empty()) return;
        scissor(enc, area);
        send(void, enc, "drawPrimitives:vertexStart:vertexCount:instanceCount:baseInstance:", .{ 4, 0, 4, @as(usize, b.count), @as(usize, b.start) });
        r.current.draw_calls += 1;
        r.current.instances += b.count;
    }
    fn restore(r: *Renderer, enc: Obj, tw: usize, th: usize, source: Obj, areas: []const Box, skip: ?Box) !void {
        var bound = false;
        for (areas) |box| {
            const cut = if (skip) |s| box.intersect(s) else std.mem.zeroes(Box);
            if (std.meta.eql(cut, box)) continue;
            if (!bound) {
                try r.pipeline(enc, .{ .program = .blit });
                texture(enc, source, 0);
                send(void, enc, "setFragmentSamplerState:atIndex:", .{ r.shaders.sampler, 0 });
                bound = true;
            }
            if (!cut.empty()) {
                for (box.outside(cut)) |strip| r.quad(enc, tw, th, strip);
            } else r.quad(enc, tw, th, box);
        }
    }
    // Metal clear actions affect the entire attachment. Use a scissored
    // replacement quad for a patch, including a wrapped scroll strip.
    fn paint(r: *Renderer, out: Obj, list: *const List, areas: []const Box, mode: Mode, in: *const Inputs) !void {
        if (areas.len == 0) return;
        const tw = send(usize, out, "width", .{});
        const th = send(usize, out, "height", .{});
        const full_area = areas.len == 1 and std.meta.eql(areas[0], Box.full(list.width, list.height));
        const batches = try slice(Batch, list.batches, list.batch_count);
        const bk = try slice(Backdrop, list.backdrops, list.backdrop_count);
        const foreground = mode == .restore or mode == .direct or mode == .sample;
        const first_ring = foreground and batches.len != 0 and draw.isScrollBatch(r.resources.scroll, list, &batches[0]);
        const load: m.Load = if (mode == .clear or (mode == .patch and full_area)) .clear else if (full_area and mode != .load) .discard else .load;
        var enc = try m.render(r.cb, out, load, list.clear_rgba);
        defer if (enc != null) m.end(enc);
        if (foreground) try r.restore(enc, tw, th, r.resources.frozen.tex, areas, if (first_ring) batches[0].bounds.intersect(batches[0].scissor) else null);
        if (mode == .patch and !full_area) {
            try r.pipeline(enc, .{ .program = .clear });
            send(void, enc, "setFragmentBytes:length:atIndex:", .{ &list.clear_rgba, 16, 0 });
            for (areas) |area| r.quad(enc, tw, th, area);
        }
        if (in.prepared) |source| {
            // The lens prepass already composited the ring and the shadows
            // into the canvas. Reuse those exact BGRA pixels on the drawable.
            try r.pipeline(enc, .{ .program = .blit });
            texture(enc, r.resources.canvas_image.tex, 0);
            send(void, enc, "setFragmentSamplerState:atIndex:", .{ r.shaders.sampler, 0 });
            for (areas) |area| r.quad(enc, tw, th, area.intersect(source.area));
        }
        r.bindInputs(enc, in);
        for (batches, 0..) |*b, i| {
            if (b.count == 0) continue;
            const sc = if (!full_area and !b.bounds.empty()) b.scissor.intersect(b.bounds) else b.scissor;
            for (areas) |area| {
                if (!area.intersect(sc).empty()) break;
            } else continue;
            if (b.start > list.instance_count or b.count > list.instance_count - b.start) return error.InstanceRange;
            var lens: Obj = null;
            if (b.backdrop_index != 0) {
                if (b.backdrop_index > bk.len) return error.InvalidBackdrop;
                const slot = try r.sample(b);
                if (slot.key != b.shader_textures[1]) {
                    if (mode == .direct) return error.InvalidBackdrop;
                    m.end(enc);
                    enc = null;
                    try r.updateSample(out, b, &bk[b.backdrop_index - 1], slot);
                    if (mode == .sample) return;
                    enc = try m.render(r.cb, out, .load, @splat(0));
                    r.bindInputs(enc, in);
                }
                lens = slot.image.tex;
            }
            try r.bindBatch(enc, list, in, b, lens, first_ring and i == 0);
            const hole = transparentCenter(list, b);
            for (areas) |box| {
                const hit = box.intersect(sc);
                if (hit.empty()) continue;
                if (in.prepared) |source| {
                    if (i < source.end) {
                        const done = hit.intersect(source.area);
                        if (!done.empty()) {
                            for (hit.outside(done)) |piece| r.drawBatch(enc, b, piece);
                            continue;
                        }
                    }
                }
                if (hole) |center| {
                    const skip = hit.intersect(center);
                    if (std.meta.eql(hit, skip)) continue;
                    if (skip.large()) {
                        for (hit.outside(skip)) |piece| r.drawBatch(enc, b, piece);
                        continue;
                    }
                }
                r.drawBatch(enc, b, hit);
            }
        }
    }
    fn renderList(r: *Renderer, out: Obj, list: *const List, areas: []const Box, mode: Mode) !void {
        var in = try r.inputs(list);
        // A tiny retained hover patch is cheaper as a texture copy than a
        // separate backdrop draw. Never blit into a framebuffer-only drawable.
        if (mode == .restore and areas.len == 1 and !areas[0].large()) {
            const b = areas[0];
            const origin = m.Origin{ .x = @intCast(b.left), .y = @intCast(b.top) };
            const size = m.Size{ .width = @intCast(b.right - b.left), .height = @intCast(b.bottom - b.top) };
            const enc = try m.blit(r.cb);
            send(void, enc, "copyFromTexture:sourceSlice:sourceLevel:sourceOrigin:sourceSize:toTexture:destinationSlice:destinationLevel:destinationOrigin:", .{ r.resources.frozen.tex, 0, 0, origin, size, out, 0, 0, origin });
            m.end(enc);
            try r.copy_regions.append(alloc, b);
            return r.paint(out, list, areas, .load, &in);
        }
        if (mode == .direct) {
            const backs = try slice(Backdrop, list.backdrops, list.backdrop_count);
            for (try slice(Batch, list.batches, list.batch_count), 0..) |*b, index| {
                if (b.backdrop_index == 0) continue;
                if (b.backdrop_index > backs.len or b.flags & retained_sample == 0) return error.InvalidBackdrop;
                const slot = try r.sample(b);
                if (slot.key == b.shader_textures[1]) continue;
                const bk = &backs[b.backdrop_index - 1];
                if (index == 0) {
                    // A popover lens is the first item above the frozen scene.
                    // Its source is already current, even during a chevron tween.
                    try r.updateSample(r.resources.frozen.tex, b, bk, slot);
                    continue;
                }
                // A framebuffer-only drawable is never sampled. Materialize
                // just the input footprint under a changed glass lens.
                const region = if (partialSample(slot, b, bk)) draw.sampleRegion(bk, b) else SampleRegion.compute(bk, null);
                const input = region.input.intersect(r.full());
                if (input.empty()) return error.InvalidBackdrop;
                try r.ensureCanvas();
                try r.paint(r.resources.canvas_image.tex, list, &.{input}, .sample, &in);
                if (slot.key != b.shader_textures[1]) return error.InvalidBackdrop;
                if (backs.len == 1 and input.large()) in.prepared = .{ .area = input, .end = index };
            }
        }
        try r.paint(out, list, areas, mode, &in);
    }
    fn ensureCanvas(r: *Renderer) !void {
        try r.resources.canvas_image.fit(r.device, r.backend.target.width, r.backend.target.height);
        r.last_canvas_frame = r.resources.frame;
    }
    pub fn drawCanvas(r: *Renderer, id: u64, list: *const List) !u64 {
        if (r.cb == null) return error.NoFrame;
        const pool = m.Pool.init();
        defer pool.deinit();
        const handle = try r.resources.target(.canvas, id, list.width, list.height);
        try r.renderList(try r.resources.resolve(handle), list, &.{Box.full(list.width, list.height)}, .clear);
        return handle;
    }
    pub fn drawMaskCanvas(r: *Renderer, id: u64, list: *const List) !u64 {
        return r.drawCanvas(id, list);
    }

    pub fn canCompositeLayers(r: *const Renderer) bool {
        if (r.layer == null or !r.direct_window) return false;
        const ds = send(m.CGSize, r.layer, "drawableSize", .{});
        if (!std.math.isFinite(ds.width) or !std.math.isFinite(ds.height) or ds.width <= 0 or ds.height <= 0) return false;
        const dw: u32 = @intFromFloat(@round(ds.width));
        const dh: u32 = @intFromFloat(@round(ds.height));
        return dw == r.backend.target.width and dh == r.backend.target.height;
    }

    pub fn scrollRingHeight(r: *const Renderer, bh: u32) u32 {
        if (!r.canCompositeLayers()) return bh;
        return if (bh <= 16384 - comp.scroll_ring_slack) bh + comp.scroll_ring_slack else bh;
    }

    pub fn needsChromeLayer(r: *const Renderer, idx: usize, box: Box, geom_key: u64) bool {
        if (idx >= max_chrome_layers) return true;
        const ch = &r.compositor.chrome[idx];
        return !(ch.content_key != 0 and ch.geom_key == geom_key and comp.IoSurfaceSwap.sameSize(ch.frame_box, box));
    }

    pub fn needsDockShadow(r: *const Renderer, box: Box, content_key: u64) bool {
        const ds = &r.compositor.dock_shadow;
        return !(ds.content_key == content_key and content_key != 0 and std.meta.eql(ds.frame_box, box));
    }

    pub fn needsDockChrome(r: *const Renderer, box: Box, content_key: u64) bool {
        const dc = &r.compositor.dock_chrome;
        return !(dc.content_key == content_key and content_key != 0 and std.meta.eql(dc.frame_box, box));
    }

    pub fn dockLensUpdate(r: *const Renderer, box: Box, content_key: u64, sample_slot: usize, sample_key: u64, tick_key: u64) enum { cached, deferred, render } {
        const dl = &r.compositor.dock_lens;
        if (content_key == 0 or !std.meta.eql(dl.frame_box, box) or sample_slot >= r.samples.items.len) return .render;
        if (dl.content_key == content_key and r.samples.items[sample_slot].key == sample_key) return .cached;
        // Leave the real sample key untouched so the next tick includes any skipped damage.
        if (tick_key != 0 and dl.geom_key == tick_key and dl.visible and r.isScrollLayerActive()) return .deferred;
        return .render;
    }

    pub fn needsOverlayRender(r: *const Renderer, box: Box, pose: LayerPose, geom_key: u64, sample_key: u64) bool {
        const ov = &r.compositor.overlay;
        const same_geom = ov.content_key != 0 and r.compositor.overlay_geom_key == geom_key and std.meta.eql(ov.frame_box, box);
        if (!same_geom) return true;
        const sample_frozen = !pose.isIdentity() and ov.visible;
        if (sample_frozen) return false;
        return r.compositor.overlay_sample_key != sample_key;
    }

    pub fn isOverlayLayerActive(r: *const Renderer) bool {
        return r.compositor.mode == .overlay and r.compositor.base_state == .full_workbench;
    }

    pub fn isScrollLayerActive(r: *const Renderer) bool {
        return r.compositor.mode == .scroll and r.compositor.base_state == .scroll_prefix;
    }

    pub fn isLayeredActive(r: *const Renderer) bool {
        return r.compositor.isActive() or r.compositor.anyVisible();
    }

    pub const ScrollLayerRef = struct { handle: u64, revision: u64 };
    pub fn updateScrollLayerRing(r: *Renderer, w: u32, h: u32, list: ?*const List, areas: []const Box, seed: bool) !ScrollLayerRef {
        if (!seed and areas.len == 0) {
            const handle = r.resources.scroll;
            const entry = r.resources.textures.getPtr(handle) orelse return error.InvalidTexture;
            entry.last_frame = r.resources.frame;
            return .{ .handle = handle, .revision = entry.revision };
        }
        if (r.cb == null) return error.NoFrame;
        const pool = m.Pool.init();
        defer pool.deinit();
        const handle = if (r.canCompositeLayers()) blk: {
            _ = try r.compositor.scroll.fit(r.device, w, h);
            break :blk try r.resources.targetExternalScroll(r.compositor.scroll.surface.tex, w, h);
        } else try r.resources.target(.scroll, 0, w, h);
        const texture_entry = r.resources.textures.getPtr(handle).?;
        const all = [_]Box{Box.full(w, h)};
        try r.renderList(texture_entry.image.tex, list orelse return error.MissingList, if (seed) &all else areas, if (seed) .clear else .patch);
        return .{ .handle = handle, .revision = texture_entry.revision };
    }

    fn dirty(r: *Renderer, boxes: []const Box, limit: Box) ![]const Box {
        return common.disjoint(alloc, &r.fragments, &r.damage, boxes, limit, &.{});
    }
    pub fn captureBackdrop(r: *Renderer, prefix: *const List) !void {
        if (r.cb == null) return error.NoFrame;
        const pool = m.Pool.init();
        defer pool.deinit();
        try r.resources.frozen.fit(r.device, r.backend.target.width, r.backend.target.height);
        try r.renderList(r.resources.frozen.tex, prefix, &.{r.full()}, .clear);
        r.valid_backdrop = true;
    }
    pub fn repairBackdrop(r: *Renderer, prefix: *const List, boxes: []const Box) !void {
        if (r.cb == null or !r.hasBackdropImage()) return error.MissingBackdrop;
        const pool = m.Pool.init();
        defer pool.deinit();
        const areas = try r.dirty(boxes, r.full());
        try r.renderList(r.resources.frozen.tex, prefix, areas, .patch);
    }
    pub fn submitFrame(r: *Renderer, mode: u32, prefix: ?*const List, suffix: ?*const List, boxes: []const Box, present: bool) !void {
        try r.encode(mode, mode, prefix, suffix, boxes, present, false);
    }
    pub fn submitPartial(r: *Renderer, mode: u32, list: *const List, boxes: []const Box, present: bool) !void {
        try r.encode(1, mode, list, null, boxes, present, false);
    }
    pub fn submitPartialDirect(r: *Renderer, mode: u32, list: *const List, boxes: []const Box, present: bool, _: bool) !void {
        try r.submitPartial(mode, list, boxes, present);
    }
    pub fn submitFrozen(r: *Renderer, mode: u32, list: *const List, boxes: []const Box, valid: bool, present: bool, direct: bool) !void {
        try r.encode(3, mode, null, list, boxes, present, direct and valid);
        r.valid_backdrop = valid;
    }

    const Window = struct { drawable: Obj, state: *History, padded: bool };
    fn acquire(r: *Renderer) ?Window {
        if (r.layer == null) return null;
        const drawable = m.get(r.layer, "nextDrawable") orelse return null;
        const t = m.get(drawable, "texture") orelse return null;
        const width = send(usize, t, "width", .{});
        const height = send(usize, t, "height", .{});
        if (width < r.backend.target.width or height < r.backend.target.height) {
            r.forget();
            return null;
        }
        const padded = width != r.backend.target.width or height != r.backend.target.height;
        for (&r.history) |*entry| if (t == entry.tex) return .{ .drawable = drawable, .state = entry, .padded = padded };
        // Only retain the texture identity, never the CAMetalDrawable. A new
        // texture (including after a resize) always receives a complete seed.
        const entry = &r.history[r.eviction];
        r.eviction = (r.eviction + 1) % r.history.len;
        m.objc_release(entry.tex);
        entry.* = .{ .tex = m.objc_retain(t) };
        entry.dirty.add(r.full());
        return .{ .drawable = drawable, .state = entry, .padded = padded };
    }
    fn presentCanvas(r: *Renderer, window: Window) !void {
        const d = &window.state.dirty;
        if (d.count == 0) return;
        const tw = send(usize, window.state.tex, "width", .{});
        const th = send(usize, window.state.tex, "height", .{});
        const whole = d.count == 1 and std.meta.eql(d.rects[0], r.full());
        const enc = try m.render(r.cb, window.state.tex, if (whole) .discard else .load, @splat(0));
        defer m.end(enc);
        try r.restore(enc, tw, th, r.resources.canvas_image.tex, d.items(), null);
    }
    fn presentFrozenAreas(r: *Renderer, window: Window, areas: []const Box, full_reset: bool) !void {
        if (full_reset) {
            for (&r.history) |*h| if (h.tex != null) h.dirty.add(r.full());
            window.state.dirty.add(r.full());
        } else {
            for (&r.history) |*h| if (h.tex != null) h.dirty.include(areas);
        }
        const d = &window.state.dirty;
        if (d.count == 0) return;
        const tw = send(usize, window.state.tex, "width", .{});
        const th = send(usize, window.state.tex, "height", .{});
        const whole = d.count == 1 and std.meta.eql(d.rects[0], r.full());
        const enc = try m.render(r.cb, window.state.tex, if (whole) .discard else .load, @splat(0));
        defer m.end(enc);
        try r.restore(enc, tw, th, r.resources.frozen.tex, d.items(), null);
        d.count = 0;
    }

    fn updateLensSlot(r: *Renderer, dl: *const LensSpec, scroll_info: ?ScrollSurfaceInfo) !bool {
        if (dl.sample_slot >= r.samples.items.len) return error.InvalidBackdrop;
        const slot = &r.samples.items[dl.sample_slot];
        if (slot.key == dl.sample_key) return true;
        if (dl.sample_uniform) |solid| {
            try slot.image.fitUsage(r.device, 1, 1, 5);
            const enc = try m.render(r.cb, slot.image.tex, .clear, solid);
            m.end(enc);
            slot.key = dl.sample_key;
            slot.last_frame = r.resources.frame;
            slot.backdrop_sig = backdropSig(&dl.bk);
            slot.is_uniform = true;
            return true;
        }
        const prev_tex = slot.image.tex;
        try slot.image.fitUsage(r.device, dl.bk.width, dl.bk.height, 7);
        const partial = slot.image.tex == prev_tex and slot.key != null and !slot.is_uniform and
            slot.backdrop_sig == backdropSig(&dl.bk) and dl.sample_change != null;
        const region = if (partial) SampleRegion.compute(&dl.bk, dl.sample_change) else SampleRegion.compute(&dl.bk, null);
        if (scroll_info) |si| {
            const ok = try r.fusedBlur(r.resources.frozen.tex, r.compositor.scroll.surface.tex, slot.image, &dl.bk, region, si);
            if (!ok) return false;
        } else {
            try r.blur(r.resources.frozen.tex, slot.image, &dl.bk, region, partial);
        }
        slot.key = dl.sample_key;
        slot.last_frame = r.resources.frame;
        slot.backdrop_sig = backdropSig(&dl.bk);
        slot.is_uniform = false;
        return true;
    }

    pub fn submitLayeredScroll(
        r: *Renderer,
        reported: u32,
        base_key: u64,
        base_dirty: []const Box,
        scroll_info: ScrollSurfaceInfo,
        chrome: []const LayerSlice,
        dock_shadow: ?LayerSlice,
        dock_lens: ?LensSpec,
        dock_chrome: ?LayerSlice,
        backdrop_valid: bool,
    ) !bool {
        if (!r.canCompositeLayers()) return false;
        if (r.resources.frozen.tex == null or r.compositor.scroll.surface.surface == null) return false;
        if (scroll_info.ring_h != r.compositor.scroll.surface.height) return false;
        if (chrome.len > max_chrome_layers) return false;
        if (dock_lens) |dl| {
            if (dl.list != null and dl.sample_uniform == null) {
                if (dl.sample_slot >= r.samples.items.len) return false;
                if (r.samples.items[dl.sample_slot].key != dl.sample_key and !canFusedBlur(&dl.bk)) return false;
            }
        }
        const pool = m.Pool.init();
        defer pool.deinit();

        const entering = r.compositor.mode != .scroll or r.compositor.base_state != .scroll_prefix;
        const need_base = entering or base_dirty.len > 0;
        var window: ?Window = null;
        if (need_base) {
            const w = r.acquire() orelse return false;
            if (w.padded) return false;
            window = w;
        }

        defer if (entering and window != null) send(void, r.layer, "setPresentsWithTransaction:", .{false});
        var need_gpu = need_base or r.cb != null;
        for (chrome) |ch| if (ch.list != null) {
            need_gpu = true;
        };
        if (dock_shadow) |ds| if (ds.list != null) {
            need_gpu = true;
        };
        if (dock_lens) |dl| if (dl.list != null) {
            need_gpu = true;
        };
        if (dock_chrome) |dc| if (dc.list != null) {
            need_gpu = true;
        };

        var chrome_rendered: [max_chrome_layers]bool = @splat(false);
        var shadow_rendered = false;
        var lens_rendered = false;
        var dock_chrome_rendered = false;

        if (need_gpu) {
            if (r.cb == null) try r.begin();
            for (chrome, 0..) |ch, idx| {
                if (ch.list) |lst| {
                    const back = try r.compositor.chrome[idx].acquireBack(r.device, lst.width, lst.height);
                    try r.renderList(back, lst, &.{Box.full(lst.width, lst.height)}, .clear);
                    chrome_rendered[idx] = true;
                }
            }
            if (dock_shadow) |ds| {
                if (ds.list) |lst| {
                    const back = try r.compositor.dock_shadow.acquireBack(r.device, lst.width, lst.height);
                    try r.renderList(back, lst, &.{Box.full(lst.width, lst.height)}, .clear);
                    shadow_rendered = true;
                }
            }
            if (dock_lens) |*dl| {
                if (dl.list) |lst| {
                    const back = try r.compositor.dock_lens.acquireBack(r.device, lst.width, lst.height);
                    const gp_opt = extractFastGlassCompute(lst);
                    const slot = if (dl.sample_slot < r.samples.items.len) &r.samples.items[dl.sample_slot] else return error.InvalidBackdrop;
                    if (gp_opt != null and dl.sample_uniform == null and slot.key != dl.sample_key and canFusedBlur(&dl.bk)) {
                        // Single-encoder 3-stage compute: composite+downsample+H-blur -> V-blur -> glass_lens_write!
                        const prev_tex = slot.image.tex;
                        try slot.image.fitUsage(r.device, dl.bk.width, dl.bk.height, 7);
                        const partial = slot.image.tex == prev_tex and slot.key != null and !slot.is_uniform and
                            slot.backdrop_sig == backdropSig(&dl.bk) and dl.sample_change != null;
                        const region = if (partial) SampleRegion.compute(&dl.bk, dl.sample_change) else SampleRegion.compute(&dl.bk, null);
                        if (!try r.fusedBlurAndGlass(
                            r.resources.frozen.tex,
                            r.compositor.scroll.surface.tex,
                            slot.image,
                            &dl.bk,
                            region,
                            scroll_info,
                            .{ .params = gp_opt.?, .dst_tex = back, .w = lst.width, .h = lst.height },
                        )) return false;
                        slot.key = dl.sample_key;
                        slot.last_frame = r.resources.frame;
                        slot.backdrop_sig = backdropSig(&dl.bk);
                        slot.is_uniform = false;
                    } else {
                        if (!try r.updateLensSlot(dl, scroll_info)) return false;
                        try r.renderList(back, lst, &.{Box.full(lst.width, lst.height)}, .clear);
                    }
                    lens_rendered = true;
                }
            }
            if (dock_chrome) |dc| {
                if (dc.list) |lst| {
                    const back = try r.compositor.dock_chrome.acquireBack(r.device, lst.width, lst.height);
                    try r.renderList(back, lst, &.{Box.full(lst.width, lst.height)}, .clear);
                    dock_chrome_rendered = true;
                }
            }
            if (window) |w| {
                const areas = if (entering) &[_]Box{r.full()} else try r.dirty(base_dirty, r.full());
                try r.presentFrozenAreas(w, areas, entering);
                if (entering) {
                    send(void, r.layer, "setPresentsWithTransaction:", .{true});
                } else {
                    send(void, r.cb, "presentDrawable:", .{w.drawable});
                }
            }
            r.current.mode = reported;
            r.stats = r.current;
            r.commit();
            try r.waitForSlot(r.slot, .scheduled);
        } else {
            r.measured = null;
            const name = r.stats.adapter_name;
            r.stats = std.mem.zeroes(FrameStats);
            r.stats.adapter_name = name;
            r.stats.mode = reported;
        }

        const scale = comp.Compositor.layerScale(r.layer);
        const flipped = comp.Compositor.layerFlipped(r.layer);
        const win_h = r.backend.target.height;

        m.Transaction.begin();
        errdefer m.Transaction.commit();
        r.compositor.overlay.hide();
        if (entering) {
            if (window) |w| send(void, w.drawable, "present", .{});
        }
        try r.compositor.scroll.present(r.layer, scroll_info.view, scroll_info.ring_y, scroll_info.uniform, scale, win_h, flipped, scroll_info.dirty_pixels);
        for (0..max_chrome_layers) |idx| {
            if (idx < chrome.len and !chrome[idx].box.empty()) {
                const ch = chrome[idx];
                if (chrome_rendered[idx]) {
                    try r.compositor.chrome[idx].presentBackGeom(r.layer, ch.z_pos, ch.box, ch.pose, ch.content_key, ch.geom_key, scale, win_h, flipped);
                } else {
                    r.compositor.chrome[idx].presentCached(ch.box, ch.pose, scale, win_h, flipped);
                }
            } else {
                r.compositor.chrome[idx].hide();
            }
        }
        if (dock_shadow) |ds| {
            if (shadow_rendered) {
                try r.compositor.dock_shadow.presentBackGeom(r.layer, 19.0, ds.box, .{}, ds.content_key, ds.geom_key, scale, win_h, flipped);
            } else {
                r.compositor.dock_shadow.presentCached(ds.box, .{}, scale, win_h, flipped);
            }
        } else r.compositor.dock_shadow.hide();
        if (dock_lens) |dl| {
            if (lens_rendered) {
                try r.compositor.dock_lens.presentBackGeom(r.layer, 20.0, dl.box, .{}, dl.content_key, dl.geom_key, scale, win_h, flipped);
            } else {
                r.compositor.dock_lens.presentCached(dl.box, .{}, scale, win_h, flipped);
            }
        } else r.compositor.dock_lens.hide();
        if (dock_chrome) |dc| {
            if (dock_chrome_rendered) {
                try r.compositor.dock_chrome.presentBackGeom(r.layer, 25.0, dc.box, .{}, dc.content_key, dc.geom_key, scale, win_h, flipped);
            } else {
                r.compositor.dock_chrome.presentCached(dc.box, .{}, scale, win_h, flipped);
            }
        } else r.compositor.dock_chrome.hide();
        m.Transaction.commit();

        r.compositor.mode = .scroll;
        r.compositor.base_state = .scroll_prefix;
        r.compositor.base_key = base_key;
        r.valid_backdrop = backdrop_valid;
        r.valid_surface = true;
        r.present_deferred = false;
        r.present_whole = false;
        r.pending_count = 1;
        r.pending_surface[0] = r.full();
        r.submission_id +%= 1;
        return true;
    }

    pub fn submitLayeredOverlay(
        r: *Renderer,
        reported: u32,
        base_key: u64,
        base_already_on_screen: bool,
        base_dirty: []const Box,
        base_patch: ?LayerSlice,
        base_sprite: ?LayerSlice,
        overlay_box: Box,
        overlay_pose: LayerPose,
        overlay_geom_key: u64,
        overlay_sample_key: u64,
        overlay_list: ?*const List,
        lens: ?LensSpec,
        backdrop_valid: bool,
    ) !bool {
        if (!r.canCompositeLayers() or r.resources.frozen.tex == null or overlay_box.empty()) return false;
        const pool = m.Pool.init();
        defer pool.deinit();

        const from_scroll = r.compositor.mode == .scroll or r.compositor.base_state == .scroll_prefix;
        const entering = r.compositor.mode != .overlay or r.compositor.base_state != .full_workbench;
        const use_patch = !from_scroll and !entering and base_patch != null;
        const use_sprite = use_patch and base_sprite != null;
        const hide_old_patch = !use_patch and (r.compositor.chrome[0].visible or r.compositor.chrome[1].visible);
        const hide_old_sprite = use_patch and !use_sprite and r.compositor.chrome[1].visible;
        const need_base = if (use_patch) false else (from_scroll or (entering and !base_already_on_screen) or base_dirty.len > 0);
        const need_patch_render = use_patch and base_patch.?.list != null;
        const need_sprite_render = use_sprite and base_sprite.?.list != null;
        const need_overlay = overlay_list != null;

        var window: ?Window = null;
        if (need_base) {
            const w = r.acquire() orelse return false;
            if (w.padded) return false;
            window = w;
        }

        const scale = comp.Compositor.layerScale(r.layer);
        const flipped = comp.Compositor.layerFlipped(r.layer);
        const win_h = r.backend.target.height;

        // Pure CoreAnimation zero-GPU fast path: no base patch render, cached sprite/overlay, no pending uploads.
        if (!need_base and !need_patch_render and !need_sprite_render and !hide_old_patch and !need_overlay and r.cb == null) {
            m.Transaction.begin();
            if (use_patch) {
                const bp = base_patch.?;
                r.compositor.chrome[0].presentCached(bp.box, bp.pose, scale, win_h, flipped);
            }
            if (use_sprite) {
                const bs = base_sprite.?;
                r.compositor.chrome[1].presentCached(bs.box, bs.pose, scale, win_h, flipped);
            } else if (hide_old_sprite) {
                r.compositor.chrome[1].hide();
            }
            r.compositor.overlay.presentCached(overlay_box, overlay_pose, scale, win_h, flipped);
            m.Transaction.commit();
            r.compositor.mode = .overlay;
            r.compositor.base_state = .full_workbench;
            r.compositor.base_key = base_key;
            r.valid_backdrop = backdrop_valid;
            r.valid_surface = true;
            r.present_deferred = false;
            r.present_whole = false;
            r.measured = null;
            const name = r.stats.adapter_name;
            r.stats = std.mem.zeroes(FrameStats);
            r.stats.adapter_name = name;
            r.stats.mode = reported;
            r.submission_id +%= 1;
            return true;
        }

        if (r.cb == null) try r.begin();
        if (need_patch_render) {
            const lst = base_patch.?.list.?;
            const back = try r.compositor.chrome[0].acquireBack(r.device, lst.width, lst.height);
            try r.renderList(back, lst, &.{Box.full(lst.width, lst.height)}, .clear);
        }
        if (need_sprite_render) {
            const lst = base_sprite.?.list.?;
            const back = try r.compositor.chrome[1].acquireBack(r.device, lst.width, lst.height);
            try r.renderList(back, lst, &.{Box.full(lst.width, lst.height)}, .clear);
        }
        if (need_overlay) {
            if (lens) |*dl| {
                _ = try r.updateLensSlot(dl, null);
            }
            const lst = overlay_list.?;
            const back = try r.compositor.overlay.acquireBack(r.device, lst.width, lst.height);
            try r.renderList(back, lst, &.{Box.full(lst.width, lst.height)}, .clear);
        }
        const tx_present = (from_scroll or entering or hide_old_patch) and window != null;
        defer if (tx_present) send(void, r.layer, "setPresentsWithTransaction:", .{false});
        if (window) |w| {
            const full_seed = from_scroll or (entering and !base_already_on_screen);
            const areas = if (full_seed) &[_]Box{r.full()} else try r.dirty(base_dirty, r.full());
            try r.presentFrozenAreas(w, areas, full_seed);
            if (tx_present) {
                send(void, r.layer, "setPresentsWithTransaction:", .{true});
            } else {
                send(void, r.cb, "presentDrawable:", .{w.drawable});
            }
        }
        r.current.mode = reported;
        r.stats = r.current;
        r.commit();
        try r.waitForSlot(r.slot, .scheduled);

        m.Transaction.begin();
        errdefer m.Transaction.commit();
        if (from_scroll) {
            r.compositor.hideScrollLayers();
        } else if (hide_old_patch) {
            r.compositor.chrome[0].hide();
            r.compositor.chrome[1].hide();
        }
        if (tx_present) {
            send(void, window.?.drawable, "present", .{});
        }
        if (use_patch) {
            const bp = base_patch.?;
            if (need_patch_render) {
                try r.compositor.chrome[0].presentBackGeom(r.layer, 25.0, bp.box, bp.pose, bp.content_key, bp.geom_key, scale, win_h, flipped);
            } else {
                r.compositor.chrome[0].presentCached(bp.box, bp.pose, scale, win_h, flipped);
            }
        }
        if (use_sprite) {
            const bs = base_sprite.?;
            if (need_sprite_render) {
                try r.compositor.chrome[1].presentBackGeom(r.layer, 26.0, bs.box, bs.pose, bs.content_key, bs.geom_key, scale, win_h, flipped);
            } else {
                r.compositor.chrome[1].presentCached(bs.box, bs.pose, scale, win_h, flipped);
            }
        } else if (hide_old_sprite) {
            r.compositor.chrome[1].hide();
        }
        if (need_overlay) {
            const key = overlay_geom_key ^ (overlay_sample_key *% 0x9e3779b97f4a7c15);
            try r.compositor.overlay.presentBackGeom(r.layer, 30.0, overlay_box, overlay_pose, key, overlay_geom_key, scale, win_h, flipped);
            r.compositor.overlay_geom_key = overlay_geom_key;
            r.compositor.overlay_sample_key = overlay_sample_key;
        } else {
            r.compositor.overlay.presentCached(overlay_box, overlay_pose, scale, win_h, flipped);
        }
        m.Transaction.commit();

        r.compositor.mode = .overlay;
        r.compositor.base_state = .full_workbench;
        r.compositor.base_key = base_key;
        r.valid_backdrop = backdrop_valid;
        r.valid_surface = true;
        r.present_deferred = false;
        r.present_whole = false;
        r.pending_count = 1;
        r.pending_surface[0] = r.full();
        r.submission_id +%= 1;
        return true;
    }

    pub fn dismissLayeredOverlay(r: *Renderer, reported: u32, base_dirty: []const Box, backdrop_valid: bool) !bool {
        if (!r.isOverlayLayerActive() or !r.canCompositeLayers()) return false;
        const pool = m.Pool.init();
        defer pool.deinit();

        var window: ?Window = null;
        if (base_dirty.len > 0) {
            if (r.resources.frozen.tex == null) return false;
            const w = r.acquire() orelse return false;
            if (w.padded) return false;
            if (r.cb == null) try r.begin();
            const areas = try r.dirty(base_dirty, r.full());
            try r.presentFrozenAreas(w, areas, false);
            send(void, r.layer, "setPresentsWithTransaction:", .{true});
            window = w;
        }
        defer if (window != null) send(void, r.layer, "setPresentsWithTransaction:", .{false});
        if (r.cb != null) {
            r.current.mode = reported;
            r.stats = r.current;
            r.commit();
            try r.waitForSlot(r.slot, .scheduled);
        } else {
            r.measured = null;
            const name = r.stats.adapter_name;
            r.stats = std.mem.zeroes(FrameStats);
            r.stats.adapter_name = name;
            r.stats.mode = reported;
        }
        m.Transaction.begin();
        if (window != null) send(void, window.?.drawable, "present", .{});
        r.compositor.chrome[0].hide();
        r.compositor.chrome[1].hide();
        r.compositor.overlay.hide();
        r.compositor.mode = .none;
        m.Transaction.commit();
        r.valid_backdrop = backdrop_valid;
        r.valid_surface = true;
        r.present_deferred = false;
        r.present_whole = false;
        r.submission_id +%= 1;
        return true;
    }

    fn encode(r: *Renderer, mode: u32, reported: u32, prefix: ?*const List, suffix: ?*const List, boxes: []const Box, present: bool, direct: bool) !void {
        if (r.cb == null) return error.NoFrame;
        const pool = m.Pool.init();
        defer pool.deinit();
        const was_layered = r.isLayeredActive() or r.compositor.base_state == .scroll_prefix;
        if (was_layered) {
            for (&r.history) |*h| if (h.tex != null) h.dirty.add(r.full());
        }
        const all = [_]Box{r.full()};
        const canvas = &r.resources.canvas_image;
        const frozen = &r.resources.frozen;
        const window = if (present) r.acquire() else null;
        // During AppKit zoom the layer can exceed the logical viewport. Keep
        // layout and all vertex transforms on the exact-size canvas, then copy
        // only the visible pixels with the unscaled, scissored blit shader.
        const to_window = window != null and !window.?.padded and direct and mode == 3 and suffix != null;
        if (!to_window) try r.ensureCanvas();
        const partial = mode == 1 or mode == 3;
        var areas: []const Box = if (partial and !was_layered) try r.dirty(boxes, all[0]) else &all;
        if (direct and !to_window and r.pending_count > 0) {
            var merged = Damage{};
            merged.include(r.pending_surface[0..r.pending_count]);
            merged.include(areas);
            areas = try r.dirty(merged.items(), all[0]);
        }
        for (&r.history) |*h| if (h.tex != null) {
            h.dirty.include(areas);
        };
        switch (mode) {
            0, 1 => {
                try r.renderList(canvas.tex, prefix orelse return error.MissingList, areas, if (mode == 0) .clear else .patch);
                r.valid_backdrop = false;
            },
            2, 3 => {
                if (mode == 2) {
                    try frozen.fit(r.device, canvas.width, canvas.height);
                    try r.renderList(frozen.tex, prefix orelse return error.MissingList, &all, .clear);
                } else if (frozen.tex == null) return error.MissingBackdrop;
                if (to_window) {
                    const state = window.?.state;
                    const redraw = try common.disjoint(alloc, &r.fragments, &r.present_damage, state.dirty.items(), all[0], &.{});
                    try r.renderList(state.tex, suffix.?, redraw, .direct);
                    var pending = Damage{};
                    pending.include(r.pending_surface[0..r.pending_count]);
                    pending.include(areas);
                    r.pending_count = pending.count;
                    @memcpy(r.pending_surface[0..pending.count], pending.items());
                } else if (suffix) |post| {
                    try r.renderList(canvas.tex, post, areas, .restore);
                } else {
                    const enc = try m.render(r.cb, canvas.tex, if (mode == 2) .discard else .load, @splat(0));
                    defer m.end(enc);
                    try r.restore(enc, canvas.width, canvas.height, frozen.tex, areas, null);
                }
                r.valid_backdrop = true;
            },
            else => return error.InvalidMode,
        }
        if (!to_window) r.pending_count = 0;
        if (window) |w| {
            if (!to_window) try r.presentCanvas(w);
            if (was_layered) {
                send(void, r.layer, "setPresentsWithTransaction:", .{true});
            } else {
                send(void, r.cb, "presentDrawable:", .{w.drawable});
            }
            w.state.dirty.count = 0;
        }
        r.valid_surface = true;
        r.present_deferred = present and r.layer != null and window == null;
        r.present_whole = r.present_deferred;
        r.current.mode = reported;
        r.stats = r.current;
        r.commit();
        if (was_layered) {
            if (window) |w| {
                defer send(void, r.layer, "setPresentsWithTransaction:", .{false});
                try r.waitForSlot(r.slot, .scheduled);
                m.Transaction.begin();
                send(void, w.drawable, "present", .{});
                r.compositor.hideAllInTransaction();
                m.Transaction.commit();
            } else {
                _ = r.compositor.hideAll();
            }
            r.compositor.resetBase();
        } else if (r.compositor.base_state != .none) {
            r.compositor.resetBase();
        }
        r.submission_id +%= 1;
    }
    pub fn retryPresent(r: *Renderer) !bool {
        if (!r.present_deferred) return true;
        const pool = m.Pool.init();
        defer pool.deinit();
        const w = r.acquire() orelse return false;
        try r.begin();
        errdefer r.abandon();
        try r.presentCanvas(w);
        send(void, r.cb, "presentDrawable:", .{w.drawable});
        w.state.dirty.count = 0;
        r.commit();
        r.present_deferred = false;
        r.present_whole = false;
        return true;
    }

    pub fn readback(r: *Renderer, out: []u8, stride: usize) !void {
        if (r.cb != null or !r.valid_surface or r.pending_count != 0) return error.InvalidReadback;
        const pool = m.Pool.init();
        defer pool.deinit();
        const im = r.resources.canvas_image;
        const row = @as(usize, im.width) * 4;
        if (im.tex == null or stride < row or out.len < row or im.height - 1 > (out.len - row) / stride) return error.InvalidReadback;
        const pitch = std.mem.alignForward(usize, row, 256);
        const staging = try m.buffer(r.device, pitch * im.height);
        defer m.objc_release(staging);
        const cb = m.get(r.queue, "commandBuffer") orelse return error.MetalCommandBuffer;
        const encoder = try m.blit(cb);
        send(void, encoder, "copyFromTexture:sourceSlice:sourceLevel:sourceOrigin:sourceSize:toBuffer:destinationOffset:destinationBytesPerRow:destinationBytesPerImage:", .{ im.tex, 0, 0, m.Origin{}, m.Size{ .width = im.width, .height = im.height }, staging, 0, pitch, pitch * im.height });
        m.end(encoder);
        send(void, cb, "commit", .{});
        try m.wait(cb);
        const bytes = m.contents(staging);
        for (0..im.height) |i| @memcpy(out[i * stride ..][0..row], bytes[i * pitch ..][0..row]);
    }
};
test {
    _ = pipes;
    _ = comp;
}
test "scaled UI accepts solid glyphs and fills but rejects unsupported mixed runs" {
    var items = std.mem.zeroes([2]Instance);
    for (&items) |*item| {
        item.transform0 = .{ 0.95, 0, 1, 1 };
        item.transform1 = .{ 0, 0.95, 1, 3 };
    }
    items[1].params[0] = 2;
    items[1].radii = .{ -0.2, 0.3, 0.1, -0.3 };
    var list = std.mem.zeroes(List);
    list.instances = @ptrCast(&items);
    list.instance_count = items.len;
    var batch = std.mem.zeroes(Batch);
    batch.count = items.len;
    batch.classes = 21;
    try std.testing.expect(zoomUI(&list, &batch));
    batch.start = 1;
    batch.count = 1;
    batch.classes = 17;
    try std.testing.expect(zoomUI(&list, &batch));
    items[1].params[2] = 4;
    try std.testing.expect(!zoomUI(&list, &batch));
    items[1].params[2] = 0;
    items[1].transform0[1] = 0.05;
    try std.testing.expect(!zoomUI(&list, &batch));
    batch.classes = 1;
    try std.testing.expect(zoomUI(&list, &batch));
    batch.start = 0;
    batch.count = 2;
    try std.testing.expect(!zoomUI(&list, &batch));
    batch.start = 1;
    batch.count = 1;
    batch.classes = 17;
    items[1].transform0[1] = 0;
    items[1].transform1[3] = 1;
    try std.testing.expect(!zoomUI(&list, &batch));
}

test "only defer an active scroll lens within one decoration tick" {
    const box = Box.full(120, 80);
    var r: Renderer = undefined;
    r.compositor = .{ .mode = .scroll, .base_state = .scroll_prefix };
    r.compositor.dock_lens = .{ .visible = true, .frame_box = box, .content_key = 1, .geom_key = 2 };
    r.samples = .empty;
    defer r.samples.deinit(alloc);
    try r.reserveSamples(1);
    r.samples.items[0].key = 3;
    try std.testing.expect(r.dockLensUpdate(box, 1, 0, 3, 2) == .cached);
    try std.testing.expect(r.dockLensUpdate(box, 4, 0, 5, 2) == .deferred);
    try std.testing.expect(r.dockLensUpdate(box, 4, 0, 5, 6) == .render);
    try std.testing.expect(r.dockLensUpdate(box, 4, 0, 5, 0) == .render);
    try std.testing.expect(r.dockLensUpdate(Box.full(124, 80), 4, 0, 5, 2) == .render);
    try std.testing.expectEqual(3, r.samples.items[0].key);
}

test "damage coalesces intersecting footprints without losing old scroll positions" {
    var d = Damage{};
    d.add(Box.full(40, 40));
    d.add(.{ .left = 0, .top = 5, .right = 40, .bottom = 45 });
    try std.testing.expectEqual(1, d.count);
    try std.testing.expectEqual(Box.full(40, 45), d.rects[0]);
}

test "direct Metal frames reclaim a stale canvas but preserve a deferred present" {
    const t = std.testing;
    const pool = m.Pool.init();
    defer pool.deinit();
    const r = Renderer.open(null, 512, 320, 1) catch |err| switch (err) {
        error.NoMetalDevice => return error.SkipZigTest,
        else => return err,
    };
    defer r.close();
    try r.ensureCanvas();
    r.resources.frame += 30;
    r.trimIdle(30, false);
    try t.expect(r.resources.canvas_image.tex != null);
    r.pending_count = 1;
    r.pending_surface[0] = Box.full(30, 30);
    r.present_deferred = true;
    r.trimIdle(30, false);
    try t.expect(r.resources.canvas_image.tex != null);
    r.present_deferred = false;
    r.trimIdle(30, false);
    try t.expect(r.resources.canvas_image.tex == null);
    try t.expectEqual(r.full(), r.pending_surface[0]);
    try r.ensureCanvas();
    r.trimIdle(30, false);
    try t.expect(r.resources.canvas_image.tex != null);

    try r.resources.fitScratch(1, 80, 80);
    try r.temporary.image.fit(r.device, 80, 80);
    r.temporary.last_frame = r.resources.frame;
    r.resources.frame += 31;
    try r.resources.fitScratch(0, 16, 16);
    r.trimIdle(30, false);
    try t.expect(r.resources.scratch[0].tex != null);
    try t.expect(r.resources.scratch[1].tex == null);
    try t.expect(r.temporary.image.tex == null);
}

test "stalled Metal queue releases the UI thread without recycling in-flight buffers" {
    const t = std.testing;
    const pool = m.Pool.init();
    defer pool.deinit();
    const r = Renderer.open(null, 5, 3, 1) catch |err| switch (err) {
        error.NoMetalDevice => return error.SkipZigTest,
        else => return err,
    };
    defer r.close();
    // An earlier enqueued buffer prevents both scheduling and completion on this queue.
    for ([_]m.Status{ .scheduled, .completed }) |target| {
        const gate = m.get(r.queue, "commandBuffer") orelse return error.MetalCommandBuffer;
        {
            send(void, gate, "enqueue", .{});
            defer send(void, gate, "commit", .{});
            try r.begin();
            r.commit();
            const blocked = r.slot;
            const cb = r.slots[blocked].cb;
            if (target == .scheduled) {
                try t.expectError(error.GpuTimeout, r.waitForSlot(blocked, target));
            } else {
                try r.begin();
                r.commit();
                try t.expectError(error.GpuTimeout, r.begin());
                try t.expect(r.slot != blocked);
            }
            try t.expect(r.waitingForGpu() and !r.valid_surface and r.present_whole);
            try t.expectError(error.GpuTimeout, r.begin());
            try t.expect(r.slots[blocked].cb == cb);
        }
        try m.wait(r.slots[r.slot].cb);
        try t.expect(!r.waitingForGpu());
        try r.begin();
        r.commit();
        try m.wait(r.slots[r.slot].cb);
    }
}

test "partial uploads clear atlas padding and retain row stride across command buffers" {
    const r = Renderer.open(null, 5, 3, 1) catch |err| switch (err) {
        error.NoMetalDevice => return error.SkipZigTest,
        else => return err,
    };
    defer r.close();
    try r.begin();
    const area = UploadRect{ .x = 2, .y = 1, .w = 1, .h = 2 };
    const pixels = [_]u8{ 1, 2, 3, 255, 99, 99, 99, 99, 4, 5, 6, 255 };
    try std.testing.expectError(error.ShortUpload, r.uploadImage(0, 5, 3, 3, area, &pixels, 9));
    const id = try r.uploadImage(0, 5, 3, 3, area, &pixels, 8);
    r.commit();
    try r.begin();
    const second = UploadRect{ .x = 1, .y = 0, .w = 1, .h = 1 };
    try std.testing.expectEqual(id, try r.uploadImage(id, 5, 3, 3, second, &pixels, 4));
    r.commit();
    // Transfer ownership of the BGRA texture to the normal readback path.
    r.resources.canvas_image = r.resources.textures.fetchRemove(id).?.value.image;
    r.valid_surface = true;
    var actual: [60]u8 = undefined;
    try r.readback(&actual, 20);
    var expected: [60]u8 = @splat(0);
    @memcpy(expected[4..8], pixels[0..4]);
    @memcpy(expected[28..32], pixels[0..4]);
    @memcpy(expected[48..52], pixels[8..12]);
    try std.testing.expectEqualSlices(u8, &expected, &actual);
}

test "fused scroll+frozen compute blur matches reference two-pass blur within 1 LSB" {
    const r = Renderer.open(null, 64, 64, 1) catch |err| switch (err) {
        error.NoMetalDevice => return error.SkipZigTest,
        else => return err,
    };
    defer r.close();
    const w: u32 = 64;
    const h: u32 = 64;
    // Build a deterministic 64x64 source pattern.
    var src_bytes: [w * h * 4]u8 = undefined;
    for (0..h) |y| {
        for (0..w) |x| {
            const off = (y * w + x) * 4;
            src_bytes[off + 0] = @intCast((x * 7 + y * 3) & 255); // B
            src_bytes[off + 1] = @intCast((x * 5 + y * 11) & 255); // G
            src_bytes[off + 2] = @intCast((x * 13 + y * 2) & 255); // R
            src_bytes[off + 3] = 255; // A
        }
    }
    try r.begin();
    const src_id = try r.uploadImage(0, w, h, 3, .{ .x = 0, .y = 0, .w = w, .h = h }, &src_bytes, w * 4);
    const src_tex = try r.resources.resolve(src_id);

    // Build a d=4, radius=6, sigma=2.0 backdrop covering the full 64x64 image -> 16x16 output.
    const bw: u32 = 16;
    const bh: u32 = 16;
    const bk = Backdrop{
        .width = bw,
        .height = bh,
        .has_blur = 1,
        .down = .{ .origin = .{ 0, 0 }, .limit = .{ @intCast(w - 1), @intCast(h - 1) }, .shift = .{ 0, 0 }, .dir = .{ 0, 0 }, .down = 4, .radius = 0, .sigma = 0, .mode = 0 },
        .blur_h = .{ .origin = .{ 0, 0 }, .limit = .{ @intCast(bw - 1), @intCast(bh - 1) }, .shift = .{ 0, 0 }, .dir = .{ 1, 0 }, .down = 1, .radius = 6, .sigma = 2.0, .mode = 0 },
        .blur_v = .{ .origin = .{ 0, 0 }, .limit = .{ @intCast(bw - 1), @intCast(bh - 1) }, .shift = .{ 0, 0 }, .dir = .{ 0, 1 }, .down = 1, .radius = 6, .sigma = 2.0, .mode = 0 },
    };
    const region = SampleRegion.compute(&bk, null);

    // Reference 2-pass blur (usage=5 forces non-fused path: horizontal compute -> blur_v render).
    var ref_img = Image{};
    defer ref_img.deinit();
    try ref_img.fitUsage(r.device, bw, bh, 5);
    try r.blur(src_tex, ref_img, &bk, region, false);

    // Fused 1-pass compute blur (has_scroll=0).
    var fused_img = Image{};
    defer fused_img.deinit();
    try fused_img.fitUsage(r.device, bw, bh, 7);
    try std.testing.expect(try r.fusedBlur(src_tex, r.resources.dummy.tex, fused_img, &bk, region, null));

    // Fused 1-pass compute blur with scroll ring (uniform=1, ring_y=12, ring_h=80 overscan)
    // containing the exact same pixels rotated by ring_y=12 -> must match identically!
    const ring_h: u32 = 80;
    var ring_bytes: [w * ring_h * 4]u8 = @splat(0);
    for (0..h) |y| {
        const ry = (y + 12) % ring_h;
        @memcpy(ring_bytes[ry * w * 4 ..][0 .. w * 4], src_bytes[y * w * 4 ..][0 .. w * 4]);
    }
    const ring_id = try r.uploadImage(0, w, ring_h, 3, .{ .x = 0, .y = 0, .w = w, .h = ring_h }, &ring_bytes, w * 4);
    const ring_tex = try r.resources.resolve(ring_id);
    var scroll_img = Image{};
    defer scroll_img.deinit();
    try scroll_img.fitUsage(r.device, bw, bh, 7);
    const sinfo = Renderer.ScrollSurfaceInfo{ .view = Box.full(w, h), .ring_y = 12, .ring_h = ring_h, .uniform = true, .dirty_pixels = true };
    try std.testing.expect(try r.fusedBlur(r.resources.dummy.tex, ring_tex, scroll_img, &bk, region, sinfo));

    r.commit();
    try m.wait(r.slots[r.slot].cb);

    const readTex = struct {
        fn run(ren: *Renderer, tex: Obj, out: []u8) !void {
            const pitch: usize = 256;
            const staging = try m.buffer(ren.device, pitch * bh);
            defer m.objc_release(staging);
            const cb = m.get(ren.queue, "commandBuffer") orelse return error.MetalCommandBuffer;
            const enc = try m.blit(cb);
            send(void, enc, "copyFromTexture:sourceSlice:sourceLevel:sourceOrigin:sourceSize:toBuffer:destinationOffset:destinationBytesPerRow:destinationBytesPerImage:", .{
                tex, @as(usize, 0), @as(usize, 0), m.Origin{}, m.Size{ .width = bw, .height = bh }, staging, @as(usize, 0), pitch, pitch * bh,
            });
            m.end(enc);
            send(void, cb, "commit", .{});
            try m.wait(cb);
            const ptr = m.contents(staging);
            for (0..bh) |y| @memcpy(out[y * bw * 4 ..][0 .. bw * 4], ptr[y * pitch ..][0 .. bw * 4]);
        }
    }.run;

    var ref_px: [bw * bh * 4]u8 = undefined;
    var fused_px: [bw * bh * 4]u8 = undefined;
    var scroll_px: [bw * bh * 4]u8 = undefined;
    try readTex(r, ref_img.tex, &ref_px);
    try readTex(r, fused_img.tex, &fused_px);
    try readTex(r, scroll_img.tex, &scroll_px);

    for (ref_px, fused_px, scroll_px) |a, b, c_px| {
        const diff_ab = if (a > b) a - b else b - a;
        const diff_bc = if (b > c_px) b - c_px else c_px - b;
        try std.testing.expect(diff_ab <= 1);
        try std.testing.expectEqual(@as(u8, 0), diff_bc);
    }
}

test "compute glass_lens_write matches glass_fast fragment shader pixel-for-pixel" {
    const r = Renderer.open(null, 64, 64, 1) catch |err| switch (err) {
        error.NoMetalDevice => return error.SkipZigTest,
        else => return err,
    };
    defer r.close();
    const w: u32 = 64;
    const h: u32 = 64;
    var src_bytes: [w * h * 4]u8 = undefined;
    for (0..h) |y| {
        for (0..w) |x| {
            const off = (y * w + x) * 4;
            src_bytes[off + 0] = @intCast((x * 4 + y * 2) & 255);
            src_bytes[off + 1] = @intCast((x * 3 + y * 5) & 255);
            src_bytes[off + 2] = @intCast((x * 6 + y * 1) & 255);
            src_bytes[off + 3] = 255;
        }
    }
    try r.begin();
    const lens_id = try r.uploadImage(0, w, h, 3, .{ .x = 0, .y = 0, .w = w, .h = h }, &src_bytes, w * 4);
    const lens_tex = try r.resources.resolve(lens_id);
    try r.reserveSamples(1);
    r.samples.items[0].image = .{ .tex = m.objc_retain(lens_tex), .width = w, .height = h, .usage = 5 };
    r.samples.items[0].key = 12345;

    var inst = std.mem.zeroes(Instance);
    inst.rect = .{ 4, 4, 56, 56 };
    inst.radii = .{ 12, 12, 12, 12 };
    inst.inner = .{ 10, 8, 0.35, 3 };
    inst.color = .{ 0.95, 0.96, 0.98, 0.38 };
    inst.color2 = .{ 0.08, 0.96, 1.5, 1.15 };
    inst.border = .{ 0, 1, 0, 0 };
    inst.uv = .{ 0, 0, @floatFromInt(w), @floatFromInt(h) };
    inst.params = .{ 6, 0, 1, 1 };
    inst.transform0 = .{ 1, 0, 0, 0 };
    inst.transform1 = .{ 0, 1, 0, 3 };

    var batch = std.mem.zeroes(Batch);
    batch.start = 0;
    batch.count = 1;
    batch.effect_id = 1;
    batch.flags = retained_sample;
    batch.backdrop_index = 1;
    batch.shader_textures = .{ 0, 12345, 0, 0 };
    batch.scissor = Box.full(w, h);
    batch.bounds = Box.full(w, h);
    var bk = std.mem.zeroes(Backdrop);
    bk.width = w;
    bk.height = h;
    var list = std.mem.zeroes(List);
    list.width = w;
    list.height = h;
    list.instances = @ptrCast(&inst);
    list.instance_count = 1;
    list.batches = @ptrCast(&batch);
    list.batch_count = 1;
    list.backdrops = @ptrCast(&bk);
    list.backdrop_count = 1;

    var frag_img = Image{};
    defer frag_img.deinit();
    try frag_img.fitUsage(r.device, w, h, 5);
    try r.renderList(frag_img.tex, &list, &.{Box.full(w, h)}, .clear);

    var comp_img = Image{};
    defer comp_img.deinit();
    try comp_img.fitUsage(r.device, w, h, 7);
    const gp = Renderer.extractFastGlassCompute(&list).?;
    const enc = m.get(r.cb, "computeCommandEncoder") orelse return error.MetalEncoder;
    try r.dispatchGlassCompute(enc, &gp, lens_tex, comp_img.tex, w, h);
    m.end(enc);

    r.commit();
    try m.wait(r.slots[r.slot].cb);

    const pitch: usize = 256;
    const st1 = try m.buffer(r.device, pitch * h);
    defer m.objc_release(st1);
    const st2 = try m.buffer(r.device, pitch * h);
    defer m.objc_release(st2);
    const cb = m.get(r.queue, "commandBuffer") orelse return error.MetalCommandBuffer;
    const blit = try m.blit(cb);
    send(void, blit, "copyFromTexture:sourceSlice:sourceLevel:sourceOrigin:sourceSize:toBuffer:destinationOffset:destinationBytesPerRow:destinationBytesPerImage:", .{
        frag_img.tex, @as(usize, 0), @as(usize, 0), m.Origin{}, m.Size{ .width = w, .height = h }, st1, @as(usize, 0), pitch, pitch * h,
    });
    send(void, blit, "copyFromTexture:sourceSlice:sourceLevel:sourceOrigin:sourceSize:toBuffer:destinationOffset:destinationBytesPerRow:destinationBytesPerImage:", .{
        comp_img.tex, @as(usize, 0), @as(usize, 0), m.Origin{}, m.Size{ .width = w, .height = h }, st2, @as(usize, 0), pitch, pitch * h,
    });
    m.end(blit);
    send(void, cb, "commit", .{});
    try m.wait(cb);
    const p1 = m.contents(st1);
    const p2 = m.contents(st2);
    for (0..h) |y| {
        for (0..w * 4) |x| {
            const a = p1[y * pitch + x];
            const b = p2[y * pitch + x];
            const d = if (a > b) a - b else b - a;
            try std.testing.expect(d <= 1);
        }
    }
}

test "exiting layered overlay mode repaints full frame instead of clipping to partial damage" {
    const r = Renderer.open(null, 64, 64, 1) catch |err| switch (err) {
        error.NoMetalDevice => return error.SkipZigTest,
        else => return err,
    };
    defer r.close();
    const w: u32 = 64;
    const h: u32 = 64;

    // Seed frozen backdrop and canvas with solid blue (0, 0, 1, 1).
    var base_list = std.mem.zeroes(List);
    base_list.width = w;
    base_list.height = h;
    base_list.clear_rgba = .{ 0, 0, 1, 1 };
    try r.begin();
    try r.submitFrame(2, &base_list, null, &.{}, false);

    // Simulate active CoreAnimation overlay mode with a clean history entry.
    r.compositor.mode = .overlay;
    r.compositor.base_state = .full_workbench;
    r.history[0] = .{ .tex = m.objc_retain(r.resources.canvas_image.tex) };
    r.history[0].dirty.count = 0;

    // Exit overlay mode into single-layer submitFrozen with a full-screen green quad
    // but only a tiny partial damage box (mimicking Effort slider drag start).
    var inst = std.mem.zeroes(Instance);
    inst.rect = .{ 0, 0, @floatFromInt(w), @floatFromInt(h) };
    inst.color = .{ 0, 1, 0, 1 };
    inst.params = .{ 0, 0, 0, 1 };
    inst.transform0 = .{ 1, 0, 0, 0 };
    inst.transform1 = .{ 0, 1, 0, 3 };
    var batch = std.mem.zeroes(Batch);
    batch.start = 0;
    batch.count = 1;
    batch.classes = 2;
    batch.scissor = Box.full(w, h);
    batch.bounds = Box.full(w, h);
    var post_list = std.mem.zeroes(List);
    post_list.width = w;
    post_list.height = h;
    post_list.instances = @ptrCast(&inst);
    post_list.instance_count = 1;
    post_list.batches = @ptrCast(&batch);
    post_list.batch_count = 1;

    const tiny = [_]Box{.{ .left = 20, .top = 20, .right = 40, .bottom = 40 }};
    try r.begin();
    try r.submitFrozen(3, &post_list, &tiny, true, false, false);

    // Transition must exit layered mode, invalidate cached drawable history, and repaint outside `tiny`.
    try std.testing.expect(!r.isLayeredActive());
    try std.testing.expectEqual(@as(usize, 1), r.history[0].dirty.count);
    try std.testing.expectEqual(Box.full(w, h), r.history[0].dirty.rects[0]);

    var px: [w * h * 4]u8 = undefined;
    try r.readback(&px, w * 4);
    // Corner pixel (4, 4) is outside `tiny` (20..40) and must still be green (BGRA: 0, 255, 0, 255).
    const off = (4 * w + 4) * 4;
    try std.testing.expectEqual(@as(u8, 0), px[off + 0]);
    try std.testing.expectEqual(@as(u8, 255), px[off + 1]);
    try std.testing.expectEqual(@as(u8, 0), px[off + 2]);
    try std.testing.expectEqual(@as(u8, 255), px[off + 3]);
}
