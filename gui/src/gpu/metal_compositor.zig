//! macOS CoreAnimation multi-layer IOSurface hardware compositor.
//! Keeps stationary shell layers on the root CAMetalLayer while delegating
//! high-frequency scroll translation, floating Liquid Glass lenses, and
//! popover scale/fade animations to lightweight IOSurface-backed CALayers.
const std = @import("std");
const m = @import("metal.zig");
const draw = @import("draw_types.zig");
const Obj = m.Obj;
const send = m.send;
const Box = draw.Scissor;

pub const scroll_ring_slack: u32 = 512;

pub const Pose = struct {
    tx: f32 = 0,
    ty: f32 = 0,
    sx: f32 = 1,
    sy: f32 = 1,
    pivot_x: f32 = 0,
    pivot_y: f32 = 0,
    opacity: f32 = 1,
    /// Optional 2D screen-pixel affine transform `{a, b, c, d, e, f}` where
    /// `x' = a*x + b*y + c` and `y' = d*x + e*y + f`. Overrides tx/ty/sx/sy/pivot when set.
    affine: ?[6]f32 = null,

    pub fn isIdentity(p: Pose) bool {
        return p.affine == null and p.tx == 0 and p.ty == 0 and p.sx == 1 and p.sy == 1 and p.opacity >= 0.9999;
    }
};

pub const IoSurfaceTex = struct {
    surface: Obj = null,
    tex: Obj = null,
    width: u32 = 0,
    height: u32 = 0,

    pub fn deinit(s: *IoSurfaceTex) void {
        m.objc_release(s.tex);
        if (s.surface != null) m.CFRelease(s.surface);
        s.* = .{};
    }

    pub fn fit(s: *IoSurfaceTex, device: Obj, w: u32, h: u32) !bool {
        if (s.tex != null and s.width == w and s.height == h) return false;
        const surf = try m.createIoSurface(w, h);
        errdefer m.CFRelease(surf);
        const tex = try m.ioSurfaceTexture(device, surf, w, h, 7); // shaderRead | shaderWrite | renderTarget
        s.deinit();
        s.* = .{ .surface = surf, .tex = tex, .width = w, .height = h };
        return true;
    }
};

fn makeLayer(root: Obj, z_pos: f64) !Obj {
    const layer = m.objc_retain(m.get(m.class("CALayer"), "layer")) orelse return error.MetalLayer;
    send(void, layer, "setAnchorPoint:", .{m.CGPoint{ .x = 0, .y = 0 }});
    send(void, layer, "setOpaque:", .{false});
    send(void, layer, "setHidden:", .{true});
    send(void, layer, "setZPosition:", .{z_pos});
    send(void, layer, "setContentsGravity:", .{m.string("resize")});
    send(void, root, "addSublayer:", .{layer});
    return layer;
}

fn layerOrigin(box: Box, scale: f64, win_h: u32, parent_flipped: bool) m.CGPoint {
    const x = @as(f64, @floatFromInt(box.left)) / scale;
    const y = if (parent_flipped)
        @as(f64, @floatFromInt(box.top)) / scale
    else
        @as(f64, @floatFromInt(@as(i32, @intCast(win_h)) - box.bottom)) / scale;
    return .{ .x = x, .y = y };
}

fn layerBounds(box: Box, scale: f64) m.CGRect {
    return .{
        .origin = .{ .x = 0, .y = 0 },
        .size = .{
            .width = @as(f64, @floatFromInt(box.right - box.left)) / scale,
            .height = @as(f64, @floatFromInt(box.bottom - box.top)) / scale,
        },
    };
}

/// Convert a device-pixel scale-about-pivot + translate pose into a CALayer
/// CATransform3D relative to the layer's top-left (anchorPoint = 0,0) frame.
pub fn poseTransform(box: Box, pose: Pose, scale: f64, parent_flipped: bool) m.CATransform3D {
    if (pose.affine) |aff| {
        const a: f64 = @floatCast(aff[0]);
        const b: f64 = @floatCast(aff[1]);
        const c: f64 = @floatCast(aff[2]);
        const d: f64 = @floatCast(aff[3]);
        const e: f64 = @floatCast(aff[4]);
        const f: f64 = @floatCast(aff[5]);
        const left: f64 = @floatFromInt(box.left);
        const top: f64 = @floatFromInt(box.top);
        if (parent_flipped) {
            return .{
                .m11 = a,
                .m12 = d,
                .m21 = b,
                .m22 = e,
                .m41 = (a * left + b * top + c - left) / scale,
                .m42 = (d * left + e * top + f - top) / scale,
            };
        }
        const bottom: f64 = @floatFromInt(box.bottom);
        return .{
            .m11 = a,
            .m12 = -d,
            .m21 = -b,
            .m22 = e,
            .m41 = (a * left + b * bottom + c - left) / scale,
            .m42 = (bottom - (d * left + e * bottom + f)) / scale,
        };
    }
    const sx: f64 = @floatCast(pose.sx);
    const sy: f64 = @floatCast(pose.sy);
    const left: f64 = @floatFromInt(box.left);
    const top: f64 = @floatFromInt(box.top);
    const bottom: f64 = @floatFromInt(box.bottom);
    const dx_px = (@as(f64, @floatCast(pose.pivot_x)) - left) * (1.0 - sx) + @as(f64, @floatCast(pose.tx));
    const dy_px = if (parent_flipped)
        (@as(f64, @floatCast(pose.pivot_y)) - top) * (1.0 - sy) + @as(f64, @floatCast(pose.ty))
    else
        // In unflipped coordinates, layer origin is at bottom (y increases upward).
        (bottom - @as(f64, @floatCast(pose.pivot_y))) * (1.0 - sy) - @as(f64, @floatCast(pose.ty));
    return .{
        .m11 = sx,
        .m22 = sy,
        .m41 = dx_px / scale,
        .m42 = dy_px / scale,
    };
}

pub const IoSurfaceSwap = struct {
    slots: [3]IoSurfaceTex = @splat(.{}),
    front: usize = 0,
    swapped_since_trim: bool = false,
    layer: Obj = null,
    visible: bool = false,
    frame_box: Box = std.mem.zeroes(Box),
    content_key: u64 = 0,
    geom_key: u64 = 0,
    attached_root: Obj = null,

    pub fn deinit(s: *IoSurfaceSwap) void {
        if (s.layer != null) {
            send(void, s.layer, "removeFromSuperlayer", .{});
            m.objc_release(s.layer);
        }
        for (&s.slots) |*slot| slot.deinit();
        s.* = .{};
    }

    pub fn releaseSurfaces(s: *IoSurfaceSwap) void {
        if (s.layer != null) {
            send(void, s.layer, "setContents:", .{@as(Obj, null)});
            send(void, s.layer, "setHidden:", .{true});
        }
        for (&s.slots) |*slot| slot.deinit();
        s.visible = false;
        s.content_key = 0;
        s.geom_key = 0;
        s.frame_box = std.mem.zeroes(Box);
    }

    pub fn hide(s: *IoSurfaceSwap) void {
        if (s.layer != null and s.visible) {
            send(void, s.layer, "setHidden:", .{true});
        }
        s.visible = false;
    }

    fn releaseBackBuffers(s: *IoSurfaceSwap) void {
        for (&s.slots, 0..) |*slot, index| {
            if (index != s.front) slot.deinit();
        }
    }

    fn trim(s: *IoSurfaceSwap, release_all: bool, release_back: bool) void {
        if (release_all or !s.visible) {
            s.releaseSurfaces();
        } else if (release_back or !s.swapped_since_trim) {
            // A cached layer can stay on screen throughout a live run. After
            // one full sweep without a swap, only its front is still needed.
            s.releaseBackBuffers();
        }
        s.swapped_since_trim = false;
    }

    pub fn ensureLayer(s: *IoSurfaceSwap, root: Obj, z_pos: f64) !void {
        if (s.layer != null and s.attached_root == root) return;
        if (s.layer != null) {
            send(void, s.layer, "removeFromSuperlayer", .{});
            m.objc_release(s.layer);
            s.layer = null;
        }
        s.layer = try makeLayer(root, z_pos);
        s.attached_root = root;
        s.visible = false;
    }

    fn nextIndex(s: *const IoSurfaceSwap) usize {
        return (s.front + 1) % s.slots.len;
    }

    pub fn acquireBack(s: *IoSurfaceSwap, device: Obj, w: u32, h: u32) !Obj {
        const back = &s.slots[s.nextIndex()];
        _ = try back.fit(device, w, h);
        return back.tex;
    }

    pub fn presentBack(s: *IoSurfaceSwap, root: Obj, z_pos: f64, box: Box, pose: Pose, key: u64, scale: f64, win_h: u32, flipped: bool) !void {
        return s.presentBackGeom(root, z_pos, box, pose, key, 0, scale, win_h, flipped);
    }

    pub fn presentBackGeom(s: *IoSurfaceSwap, root: Obj, z_pos: f64, box: Box, pose: Pose, key: u64, geom_key: u64, scale: f64, win_h: u32, flipped: bool) !void {
        try s.ensureLayer(root, z_pos);
        s.front = s.nextIndex();
        s.swapped_since_trim = true;
        const surf = s.slots[s.front].surface;
        send(void, s.layer, "setContentsScale:", .{scale});
        send(void, s.layer, "setContents:", .{surf});
        send(void, s.layer, "setBounds:", .{layerBounds(box, scale)});
        send(void, s.layer, "setPosition:", .{layerOrigin(box, scale, win_h, flipped)});
        send(void, s.layer, "setTransform:", .{poseTransform(box, pose, scale, flipped)});
        send(void, s.layer, "setOpacity:", .{@as(f32, std.math.clamp(pose.opacity, 0, 1))});
        if (!s.visible) {
            send(void, s.layer, "setHidden:", .{false});
            s.visible = true;
        }
        s.frame_box = box;
        s.content_key = key;
        s.geom_key = geom_key;
    }

    pub fn sameSize(a: Box, b: Box) bool {
        return (a.right - a.left) == (b.right - b.left) and (a.bottom - a.top) == (b.bottom - b.top);
    }

    pub fn hasSurface(s: *const IoSurfaceSwap) bool {
        for (s.slots) |slot| if (slot.tex != null) return true;
        return false;
    }

    pub fn presentCached(s: *IoSurfaceSwap, box: Box, pose: Pose, scale: f64, win_h: u32, flipped: bool) void {
        if (s.layer == null) return;
        send(void, s.layer, "setContentsScale:", .{scale});
        send(void, s.layer, "setBounds:", .{layerBounds(box, scale)});
        send(void, s.layer, "setPosition:", .{layerOrigin(box, scale, win_h, flipped)});
        send(void, s.layer, "setTransform:", .{poseTransform(box, pose, scale, flipped)});
        send(void, s.layer, "setOpacity:", .{@as(f32, std.math.clamp(pose.opacity, 0, 1))});
        if (!s.visible) {
            send(void, s.layer, "setHidden:", .{false});
            s.visible = true;
        }
        s.frame_box = box;
    }
};

pub const ScrollRingLayer = struct {
    clip_layer: Obj = null,
    slices: [2]Obj = @splat(null),
    slice_surfaces: [2]Obj = @splat(null),
    surface: IoSurfaceTex = .{},
    attached_root: Obj = null,
    visible: bool = false,
    view: Box = std.mem.zeroes(Box),
    ring_y: u32 = 0,

    pub fn deinit(s: *ScrollRingLayer) void {
        for (&s.slices) |*sl| {
            if (sl.* != null) {
                send(void, sl.*, "removeFromSuperlayer", .{});
                m.objc_release(sl.*);
                sl.* = null;
            }
        }
        if (s.clip_layer != null) {
            send(void, s.clip_layer, "removeFromSuperlayer", .{});
            m.objc_release(s.clip_layer);
        }
        s.surface.deinit();
        s.* = .{};
    }

    pub fn releaseSurface(s: *ScrollRingLayer) void {
        for (s.slices) |sl| {
            if (sl != null) {
                send(void, sl, "setContents:", .{@as(Obj, null)});
                send(void, sl, "setHidden:", .{true});
            }
        }
        if (s.clip_layer != null) send(void, s.clip_layer, "setHidden:", .{true});
        s.surface.deinit();
        s.slice_surfaces = @splat(null);
        s.visible = false;
    }

    pub fn hide(s: *ScrollRingLayer) void {
        if (s.clip_layer != null and s.visible) {
            send(void, s.clip_layer, "setHidden:", .{true});
        }
        s.visible = false;
    }

    pub fn fit(s: *ScrollRingLayer, device: Obj, w: u32, h: u32) !bool {
        return s.surface.fit(device, w, h);
    }

    fn ensureLayers(s: *ScrollRingLayer, root: Obj, parent_flipped: bool) !void {
        if (s.clip_layer != null and s.attached_root == root) {
            send(void, s.clip_layer, "setGeometryFlipped:", .{!parent_flipped});
            return;
        }
        for (&s.slices) |*sl| {
            if (sl.* != null) {
                send(void, sl.*, "removeFromSuperlayer", .{});
                m.objc_release(sl.*);
                sl.* = null;
            }
        }
        if (s.clip_layer != null) {
            send(void, s.clip_layer, "removeFromSuperlayer", .{});
            m.objc_release(s.clip_layer);
            s.clip_layer = null;
        }
        const clip = try makeLayer(root, 10.0);
        send(void, clip, "setMasksToBounds:", .{true});
        // geometryFlipped is cumulative in CoreAnimation: flip only if parent is NOT already flipped,
        // so clip_layer's sublayers always use top-down coordinates.
        send(void, clip, "setGeometryFlipped:", .{!parent_flipped});
        s.clip_layer = clip;
        for (&s.slices) |*sl| {
            sl.* = try makeLayer(clip, 0.0);
        }
        s.attached_root = root;
        s.slice_surfaces = @splat(null);
        s.visible = false;
    }

    fn attachSliceContents(s: *ScrollRingLayer, idx: usize, surf: Obj, force_relatch: bool) void {
        const sl = s.slices[idx];
        if (s.slice_surfaces[idx] != surf) {
            send(void, sl, "setContents:", .{surf});
            s.slice_surfaces[idx] = surf;
        } else if (force_relatch) {
            send(void, sl, "setContents:", .{@as(Obj, null)});
            send(void, sl, "setContents:", .{surf});
        }
    }

    pub fn present(
        s: *ScrollRingLayer,
        root: Obj,
        view: Box,
        ring_y: u32,
        uniform: bool,
        scale: f64,
        win_h: u32,
        parent_flipped: bool,
        dirty_pixels: bool,
    ) !void {
        if (s.surface.surface == null or s.surface.height == 0) return error.MissingScrollSurface;
        try s.ensureLayers(root, parent_flipped);
        const bw: u32 = @intCast(view.right - view.left);
        const bh: u32 = @intCast(view.bottom - view.top);
        const tex_h: u32 = s.surface.height;
        const ry: u32 = ring_y % tex_h;
        const top_h: u32 = @min(bh, tex_h - ry);
        const bot_h: u32 = bh - top_h;
        const tex_h_f: f64 = @floatFromInt(tex_h);

        send(void, s.clip_layer, "setContentsScale:", .{scale});
        send(void, s.clip_layer, "setBounds:", .{layerBounds(view, scale)});
        send(void, s.clip_layer, "setPosition:", .{layerOrigin(view, scale, win_h, parent_flipped)});

        // When ring_y moved, updating contentsRect already triggers a WindowServer re-composite.
        // Only force a nil/surf re-latch if pixels changed in-place at the exact same ring_y.
        const force_relatch = dirty_pixels and ry == s.ring_y;
        const surf = s.surface.surface;

        // Slice 0: [ry .. ry + top_h) mapped to top [0 .. top_h) of clip_layer (top-down).
        const s0 = s.slices[0];
        send(void, s0, "setContentsScale:", .{scale});
        send(void, s0, "setOpaque:", .{uniform});
        s.attachSliceContents(0, surf, force_relatch);
        send(void, s0, "setPosition:", .{m.CGPoint{ .x = 0, .y = 0 }});
        send(void, s0, "setBounds:", .{m.CGRect{
            .origin = .{ .x = 0, .y = 0 },
            .size = .{ .width = @as(f64, @floatFromInt(bw)) / scale, .height = @as(f64, @floatFromInt(top_h)) / scale },
        }});
        send(void, s0, "setContentsRect:", .{m.CGRect{
            .origin = .{ .x = 0, .y = @as(f64, @floatFromInt(ry)) / tex_h_f },
            .size = .{ .width = 1.0, .height = @as(f64, @floatFromInt(top_h)) / tex_h_f },
        }});
        send(void, s0, "setHidden:", .{false});

        // Slice 1: [0 .. bot_h) mapped to bottom [top_h .. bh) when ring wraps.
        const s1 = s.slices[1];
        if (bot_h > 0) {
            send(void, s1, "setContentsScale:", .{scale});
            send(void, s1, "setOpaque:", .{uniform});
            s.attachSliceContents(1, surf, force_relatch);
            send(void, s1, "setPosition:", .{m.CGPoint{ .x = 0, .y = @as(f64, @floatFromInt(top_h)) / scale }});
            send(void, s1, "setBounds:", .{m.CGRect{
                .origin = .{ .x = 0, .y = 0 },
                .size = .{ .width = @as(f64, @floatFromInt(bw)) / scale, .height = @as(f64, @floatFromInt(bot_h)) / scale },
            }});
            send(void, s1, "setContentsRect:", .{m.CGRect{
                .origin = .{ .x = 0, .y = 0 },
                .size = .{ .width = 1.0, .height = @as(f64, @floatFromInt(bot_h)) / tex_h_f },
            }});
            send(void, s1, "setHidden:", .{false});
        } else {
            send(void, s1, "setHidden:", .{true});
        }

        if (!s.visible) {
            send(void, s.clip_layer, "setHidden:", .{false});
            s.visible = true;
        }
        s.view = view;
        s.ring_y = ry;
    }
};

pub const ActiveMode = enum { none, scroll, overlay };
pub const BaseState = enum { none, scroll_prefix, full_workbench };

pub const max_chrome_layers = 3;

pub const Compositor = struct {
    scroll: ScrollRingLayer = .{},
    chrome: [max_chrome_layers]IoSurfaceSwap = @splat(.{}),
    dock_shadow: IoSurfaceSwap = .{},
    dock_lens: IoSurfaceSwap = .{},
    dock_chrome: IoSurfaceSwap = .{},
    overlay: IoSurfaceSwap = .{},
    mode: ActiveMode = .none,
    base_state: BaseState = .none,
    base_key: u64 = 0,
    overlay_geom_key: u64 = 0,
    overlay_sample_key: u64 = 0,
    overlay_backdrop_sig: u64 = 0,

    pub fn isActive(c: *const Compositor) bool {
        return c.mode != .none;
    }

    pub fn anyVisible(c: *const Compositor) bool {
        if (c.scroll.visible or c.dock_shadow.visible or c.dock_lens.visible or c.dock_chrome.visible or c.overlay.visible) return true;
        for (c.chrome) |ch| if (ch.visible) return true;
        return false;
    }

    pub fn hasTransientMemory(c: *const Compositor) bool {
        if (c.scroll.surface.tex != null) return true;
        if (c.overlay.hasSurface() or c.dock_shadow.hasSurface() or c.dock_lens.hasSurface() or c.dock_chrome.hasSurface()) return true;
        for (c.chrome) |ch| if (ch.hasSurface()) return true;
        return false;
    }

    /// Hide all compositor sublayers. Caller MUST be inside `m.Transaction.begin()..commit()`.
    pub fn hideAllInTransaction(c: *Compositor) void {
        c.scroll.hide();
        for (&c.chrome) |*ch| ch.hide();
        c.dock_shadow.hide();
        c.dock_lens.hide();
        c.dock_chrome.hide();
        c.overlay.hide();
        c.mode = .none;
    }

    pub fn hideAll(c: *Compositor) bool {
        if (!c.isActive() and !c.anyVisible()) return false;
        const pool = m.Pool.init();
        defer pool.deinit();
        m.Transaction.begin();
        c.hideAllInTransaction();
        m.Transaction.commit();
        return true;
    }

    pub fn hideScrollLayers(c: *Compositor) void {
        c.scroll.hide();
        for (&c.chrome) |*ch| ch.hide();
        c.dock_shadow.hide();
        c.dock_lens.hide();
        c.dock_chrome.hide();
    }

    pub fn resetBase(c: *Compositor) void {
        c.base_state = .none;
        c.base_key = 0;
        c.overlay_geom_key = 0;
        c.overlay_sample_key = 0;
        c.overlay_backdrop_sig = 0;
        c.dock_shadow.content_key = 0;
        c.dock_shadow.geom_key = 0;
        c.dock_lens.content_key = 0;
        c.dock_lens.geom_key = 0;
        c.dock_chrome.content_key = 0;
        c.dock_chrome.geom_key = 0;
        c.overlay.content_key = 0;
        c.overlay.geom_key = 0;
        for (&c.chrome) |*ch| {
            ch.content_key = 0;
            ch.geom_key = 0;
        }
    }

    pub fn trimIdle(c: *Compositor, force: bool) void {
        const pool = m.Pool.init();
        defer pool.deinit();
        m.Transaction.begin();
        // Only hideAll() makes the complete stack disposable. A visible
        // layer's front surface is still on screen between 0 FPS wakeups.
        const release_all = force and !c.anyVisible();
        c.overlay.trim(release_all, force);
        c.dock_lens.trim(release_all, force);
        c.dock_shadow.trim(release_all, force);
        c.dock_chrome.trim(release_all, force);
        for (&c.chrome) |*ch| ch.trim(release_all, force);
        if (release_all) {
            c.scroll.releaseSurface();
            c.mode = .none;
            c.resetBase();
        }
        m.Transaction.commit();
    }

    pub fn deinit(c: *Compositor) void {
        const pool = m.Pool.init();
        defer pool.deinit();
        m.Transaction.begin();
        c.scroll.deinit();
        for (&c.chrome) |*ch| ch.deinit();
        c.dock_shadow.deinit();
        c.dock_lens.deinit();
        c.dock_chrome.deinit();
        c.overlay.deinit();
        m.Transaction.commit();
        c.* = .{};
    }

    pub fn layerScale(root: Obj) f64 {
        const s = send(f64, root, "contentsScale", .{});
        return if (s >= 0.5 and std.math.isFinite(s)) s else 1.0;
    }

    pub fn layerFlipped(root: Obj) bool {
        return send(bool, root, "isGeometryFlipped", .{});
    }
};

extern "QuartzCore" const kCARendererMetalCommandQueue: Obj;

test "CoreAnimation IOSurface scroll ring orientation and transform match Metal top-left coordinates" {
    const pool = m.Pool.init();
    defer pool.deinit();
    const device = m.MTLCreateSystemDefaultDevice() orelse return error.SkipZigTest;
    defer m.objc_release(device);
    const queue = m.get(device, "newCommandQueue") orelse return error.MetalQueue;
    defer m.objc_release(queue);

    // Build an 8x8 IOSurface with 4 distinct 2-row horizontal bands (Metal top-down):
    // rows [0..2)=RED, [2..4)=GREEN, [4..6)=BLUE, [6..8)=WHITE.
    var ring = ScrollRingLayer{};
    defer ring.deinit();
    _ = try ring.fit(device, 8, 8);
    {
        const cb = m.get(queue, "commandBuffer") orelse return error.MetalCommandBuffer;
        const pitch: usize = 256;
        const staging = try m.buffer(device, pitch * 8);
        defer m.objc_release(staging);
        const ptr = m.contents(staging);
        const bands = [4][4]u8{
            .{ 0, 0, 255, 255 }, // RED (BGRA)
            .{ 0, 255, 0, 255 }, // GREEN
            .{ 255, 0, 0, 255 }, // BLUE
            .{ 255, 255, 255, 255 }, // WHITE
        };
        for (0..8) |y| {
            const col = bands[y / 2];
            for (0..8) |x| {
                const off = y * pitch + x * 4;
                ptr[off + 0] = col[0];
                ptr[off + 1] = col[1];
                ptr[off + 2] = col[2];
                ptr[off + 3] = col[3];
            }
        }
        const blit = try m.blit(cb);
        send(void, blit, "copyFromBuffer:sourceOffset:sourceBytesPerRow:sourceBytesPerImage:sourceSize:toTexture:destinationSlice:destinationLevel:destinationOrigin:", .{
            staging, @as(usize, 0), pitch, pitch * 8, m.Size{ .width = 8, .height = 8 }, ring.surface.tex, @as(usize, 0), @as(usize, 0), m.Origin{ .x = 0, .y = 0 },
        });
        m.end(blit);
        send(void, cb, "commit", .{});
        try m.wait(cb);
    }

    // Render layer tree into an 8x8 Metal texture using CARenderer on our queue.
    const out_tex = try m.textureWithUsage(device, 8, 8, m.bgra, 5);
    defer m.objc_release(out_tex);
    const opts = send(Obj, m.class("NSDictionary"), "dictionaryWithObject:forKey:", .{ queue, kCARendererMetalCommandQueue });
    const renderer = send(Obj, m.class("CARenderer"), "rendererWithMTLTexture:options:", .{ out_tex, opts }) orelse return error.SkipZigTest;

    const root = m.objc_retain(m.get(m.class("CALayer"), "layer")) orelse return error.MetalLayer;
    defer m.objc_release(root);
    send(void, renderer, "setLayer:", .{root});
    send(void, renderer, "setBounds:", .{m.CGRect{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 8, .height = 8 } }});

    var swap = IoSurfaceSwap{};
    defer swap.deinit();
    const swap_tex = try swap.acquireBack(device, 4, 4);
    {
        const cb = m.get(queue, "commandBuffer") orelse return error.MetalCommandBuffer;
        const enc = try m.render(cb, swap_tex, .clear, .{ 1, 1, 0, 1 }); // YELLOW
        m.end(enc);
        send(void, cb, "commit", .{});
        try m.wait(cb);
    }

    const pitch: usize = 256;
    const staging = try m.buffer(device, pitch * 8);
    defer m.objc_release(staging);

    const renderAndRead = struct {
        fn run(r_obj: Obj, q: Obj, tex: Obj, buf: Obj, t: f64) ![]const u8 {
            send(void, r_obj, "beginFrameAtTime:timeStamp:", .{ t, @as(Obj, null) });
            send(void, r_obj, "addUpdateRect:", .{m.CGRect{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 8, .height = 8 } }});
            send(void, r_obj, "render", .{});
            send(void, r_obj, "endFrame", .{});
            const cb = m.get(q, "commandBuffer") orelse return error.MetalCommandBuffer;
            const blit = try m.blit(cb);
            send(void, blit, "copyFromTexture:sourceSlice:sourceLevel:sourceOrigin:sourceSize:toBuffer:destinationOffset:destinationBytesPerRow:destinationBytesPerImage:", .{
                tex, @as(usize, 0), @as(usize, 0), m.Origin{}, m.Size{ .width = 8, .height = 8 }, buf, @as(usize, 0), @as(usize, 256), @as(usize, 256 * 8),
            });
            m.end(blit);
            send(void, cb, "commit", .{});
            try m.wait(cb);
            return m.contents(buf)[0 .. 256 * 8];
        }
    }.run;

    const bands = [4][3]u8{
        .{ 255, 0, 0 }, // 0: RED
        .{ 0, 255, 0 }, // 1: GREEN
        .{ 0, 0, 255 }, // 2: BLUE
        .{ 255, 255, 255 }, // 3: WHITE
    };

    // Case 1: ring_y = 2 with full 8x8 viewport (visual top-down: GREEN, BLUE, WHITE, RED).
    // Note: CARenderer outputs into out_tex with visual_y = 7 - out_y.
    m.Transaction.begin();
    send(void, root, "setBounds:", .{m.CGRect{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 8, .height = 8 } }});
    send(void, root, "setPosition:", .{m.CGPoint{ .x = 4, .y = 4 }});
    send(void, root, "setGeometryFlipped:", .{true});
    send(void, root, "setContentsScale:", .{@as(f64, 1.0)});
    try ring.present(root, Box.full(8, 8), 2, true, 1.0, 8, true, true);
    m.Transaction.commit();
    send(void, m.class("CATransaction"), "flush", .{});
    {
        const px = try renderAndRead(renderer, queue, out_tex, staging, 1.0);
        const expect = [4]usize{ 1, 2, 3, 0 }; // GREEN, BLUE, WHITE, RED
        for (0..8) |vis_y| {
            const out_y = 7 - vis_y;
            const off = out_y * pitch + 4 * 4;
            const want = bands[expect[vis_y / 2]];
            try std.testing.expectEqual(want[0], px[off + 2]);
            try std.testing.expectEqual(want[1], px[off + 1]);
            try std.testing.expectEqual(want[2], px[off + 0]);
        }
    }

    // Case 2: overscan viewport (height=6 inside tex_h=8) at ring_y=4 (visual rows 0..6 = BLUE, WHITE, RED),
    // plus IoSurfaceSwap scaled 0.5 around pivot (2,2) placed at box (0,0,4,4) -> visual [1..3)x[1..3) YELLOW.
    m.Transaction.begin();
    try ring.present(root, .{ .left = 0, .top = 0, .right = 8, .bottom = 6 }, 4, true, 1.0, 8, true, true);
    try swap.presentBack(root, 30.0, .{ .left = 0, .top = 0, .right = 4, .bottom = 4 }, .{
        .sx = 0.5,
        .sy = 0.5,
        .pivot_x = 2,
        .pivot_y = 2,
        .opacity = 1.0,
    }, 1, 1.0, 8, true);
    m.Transaction.commit();
    send(void, m.class("CATransaction"), "flush", .{});
    _ = try swap.acquireBack(device, 4, 4);
    swap.trim(false, false);
    try std.testing.expect(swap.slots[swap.nextIndex()].tex != null);
    swap.trim(false, false);
    try std.testing.expect(swap.slots[swap.nextIndex()].tex == null);
    try std.testing.expect(swap.slots[swap.front].tex == swap_tex);
    {
        const px = try renderAndRead(renderer, queue, out_tex, staging, 2.0);
        // Right column x=6 shows overscan scroll ring rows [0..6): BLUE, WHITE, RED.
        const expect = [3]usize{ 2, 3, 0 };
        for (0..6) |vis_y| {
            const out_y = 7 - vis_y;
            const off = out_y * pitch + 6 * 4;
            const want = bands[expect[vis_y / 2]];
            try std.testing.expectEqual(want[0], px[off + 2]);
            try std.testing.expectEqual(want[1], px[off + 1]);
            try std.testing.expectEqual(want[2], px[off + 0]);
        }
        // Center of scaled yellow swap layer at visual (1,1) and (2,2) must be YELLOW (R=255,G=255,B=0).
        const y_in = (7 - 1) * pitch + 1 * 4;
        try std.testing.expectEqual(@as(u8, 255), px[y_in + 2]);
        try std.testing.expectEqual(@as(u8, 255), px[y_in + 1]);
        try std.testing.expectEqual(@as(u8, 0), px[y_in + 0]);
        // Visual (0,0) is outside the 0.5-scaled box around (2,2) -> must show underlying BLUE.
        const y_out = (7 - 0) * pitch + 0 * 4;
        try std.testing.expectEqual(@as(u8, 0), px[y_out + 2]);
        try std.testing.expectEqual(@as(u8, 0), px[y_out + 1]);
        try std.testing.expectEqual(@as(u8, 255), px[y_out + 0]);
    }

    // Case 3: 2D affine 90-degree CW rotation around (4, 4) applied to a 2x4 bar at box (2, 2, 4, 6):
    // Point (x, y) -> (8 - y, x) => x' = 0*x - 1*y + 8, y' = 1*x + 0*y + 0.
    // Visual bar [2..4)x[2..6) rotates to [2..6)x[2..4): pixel (5, 2) must be YELLOW, pixel (2, 5) must NOT be YELLOW!
    var bar = IoSurfaceSwap{};
    defer bar.deinit();
    const bar_tex = try bar.acquireBack(device, 2, 4);
    {
        const cb = m.get(queue, "commandBuffer") orelse return error.MetalCommandBuffer;
        const enc = try m.render(cb, bar_tex, .clear, .{ 1, 1, 0, 1 });
        m.end(enc);
        send(void, cb, "commit", .{});
        try m.wait(cb);
    }
    m.Transaction.begin();
    swap.hide();
    try bar.presentBack(root, 35.0, .{ .left = 2, .top = 2, .right = 4, .bottom = 6 }, .{
        .affine = .{ 0, -1, 8, 1, 0, 0 },
        .opacity = 1.0,
    }, 2, 1.0, 8, true);
    m.Transaction.commit();
    send(void, m.class("CATransaction"), "flush", .{});
    {
        const px = try renderAndRead(renderer, queue, out_tex, staging, 3.0);
        // Rotated bar occupies visual x=[2..6), y=[2..4): (5, 2) is YELLOW!
        const hit = (7 - 2) * pitch + 5 * 4;
        try std.testing.expectEqual(@as(u8, 255), px[hit + 2]);
        try std.testing.expectEqual(@as(u8, 255), px[hit + 1]);
        try std.testing.expectEqual(@as(u8, 0), px[hit + 0]);
        // Original bottom-left (2, 5) is now uncovered (RED from overscan ring row 5).
        const miss = (7 - 5) * pitch + 2 * 4;
        try std.testing.expectEqual(@as(u8, 255), px[miss + 2]);
        try std.testing.expectEqual(@as(u8, 0), px[miss + 1]);
        try std.testing.expectEqual(@as(u8, 0), px[miss + 0]);
    }
}
