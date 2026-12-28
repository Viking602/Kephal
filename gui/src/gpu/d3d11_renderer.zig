//! 100% pure-Zig native Direct3D 11 + DXGI `Present1(DirtyRects)` rendering backend for Windows.
const std = @import("std");
const common = @import("renderer_common.zig");
pub const FrameTimer = @import("frame_timer.zig");
pub const tracks_drawables = false;
const builtin = @import("builtin");
const zui = @import("zui");
const d3d = @import("d3d11_com.zig");
const ComObj = d3d.ComObj;

const alloc = std.heap.c_allocator;

const draw = @import("draw_types.zig");
pub const UploadRect = draw.UploadRect;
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
pub const liquid_button_batch = draw.liquid_button_batch;
pub const Instance = draw.Instance;
pub const theme_wave_shader = @embedFile("shaders/dxbc/theme_wave.dxbc");

pub fn translatedClass(classes: u32) u32 {
    return classes | 1;
}

pub const BlendMode = enum { over, hole, none };

fn d3dRect(a: Scissor) d3d.RECT {
    return .{ .left = a.left, .top = a.top, .right = a.right, .bottom = a.bottom };
}
const FusedBlurPush = extern struct {
    origin: [2]i32,
    src_limit: [2]i32,
    dst_limit: [2]i32,
    out_origin: [2]i32,
    out_end: [2]i32,
    down: i32,
    radius: i32,
    sigma: f32,
    _pad: u32 = 0,
};

const formats = [_]u32{
    d3d.DXGI_FORMAT_R8_UNORM,
    d3d.DXGI_FORMAT_R8G8_UNORM,
    d3d.DXGI_FORMAT_R8G8B8A8_UNORM,
    d3d.DXGI_FORMAT_B8G8R8A8_UNORM,
};

pub const Image = struct {
    tex: ?*ComObj = null,
    srv: ?*ComObj = null,
    rtv: ?*ComObj = null,
    uav: ?*ComObj = null,
    width: u32 = 0,
    height: u32 = 0,
    format: u32 = 0,

    pub fn create(dev: *ComObj, w: u32, h: u32, fmt: u32, bind_flags: u32) !Image {
        if (w == 0 or h == 0) return error.InvalidExtent;
        const tex = try d3d.createTexture2D(dev, &.{
            .Width = w,
            .Height = h,
            .Format = fmt,
            .BindFlags = bind_flags,
        }, null);
        errdefer d3d.release(tex);

        var srv: ?*ComObj = null;
        if ((bind_flags & d3d.D3D11_BIND_SHADER_RESOURCE) != 0) {
            srv = try d3d.createSRV(dev, tex, null);
        }
        errdefer d3d.releaseOpt(&srv);

        var rtv: ?*ComObj = null;
        if ((bind_flags & d3d.D3D11_BIND_RENDER_TARGET) != 0) {
            rtv = try d3d.createRTV(dev, tex);
        }
        errdefer d3d.releaseOpt(&rtv);

        var uav: ?*ComObj = null;
        if ((bind_flags & d3d.D3D11_BIND_UNORDERED_ACCESS) != 0) {
            uav = try d3d.createUAV(dev, tex, &.{
                .Format = fmt,
                .ViewDimension = d3d.D3D11_UAV_DIMENSION_TEXTURE2D,
            });
        }
        errdefer d3d.releaseOpt(&uav);

        return .{ .tex = tex, .srv = srv, .rtv = rtv, .uav = uav, .width = w, .height = h, .format = fmt };
    }

    pub fn destroy(self: *Image) void {
        d3d.releaseOpt(&self.uav);
        d3d.releaseOpt(&self.rtv);
        d3d.releaseOpt(&self.srv);
        d3d.releaseOpt(&self.tex);
        self.width = 0;
        self.height = 0;
    }
};

const RawBuf = struct {
    buf: ?*ComObj = null,
    srv: ?*ComObj = null,
    capacity: u32 = 0,
    peak_since_trim: usize = 0,

    fn ensure(self: *RawBuf, dev: *ComObj, byte_size: usize) !void {
        const need: u32 = @intCast(@max(256, std.mem.alignForward(usize, byte_size, 256)));
        if (self.buf != null and self.capacity >= need) return;
        const cap = @max(need, @min(self.capacity *| 2, 512 * 1024));
        self.destroy();
        const b = try d3d.createBuffer(dev, &.{
            .ByteWidth = cap,
            .Usage = d3d.D3D11_USAGE_DYNAMIC,
            .BindFlags = d3d.D3D11_BIND_SHADER_RESOURCE,
            .CPUAccessFlags = d3d.D3D11_CPU_ACCESS_WRITE,
            .MiscFlags = d3d.D3D11_RESOURCE_MISC_BUFFER_ALLOW_RAW_VIEWS,
        }, null);
        errdefer d3d.release(b);
        const s = try d3d.createSRV(dev, b, &.{
            .Format = d3d.DXGI_FORMAT_R32_TYPELESS,
            .ViewDimension = d3d.D3D11_SRV_DIMENSION_BUFFEREX,
            .u0 = 0,
            .u1 = cap / 4,
            .u2 = d3d.D3D11_BUFFEREX_SRV_FLAG_RAW,
        });
        self.buf = b;
        self.srv = s;
        self.capacity = cap;
    }

    fn upload(self: *RawBuf, dev: *ComObj, ctx: *ComObj, bytes: []const u8) !*ComObj {
        try self.ensure(dev, @max(16, bytes.len));
        self.peak_since_trim = @max(self.peak_since_trim, bytes.len);
        var mapped: d3d.D3D11_MAPPED_SUBRESOURCE = undefined;
        try d3d.map(ctx, self.buf.?, 0, d3d.D3D11_MAP_WRITE_DISCARD, 0, &mapped);
        if (bytes.len > 0) {
            const dst: [*]u8 = @ptrCast(mapped.pData.?);
            @memcpy(dst[0..bytes.len], bytes);
        }
        d3d.unmap(ctx, self.buf.?, 0);
        return self.srv.?;
    }

    fn trim(self: *RawBuf) void {
        if (self.capacity > 512 * 1024 and self.peak_since_trim <= self.capacity / 4) self.destroy();
        self.peak_since_trim = 0;
    }

    fn destroy(self: *RawBuf) void {
        d3d.releaseOpt(&self.srv);
        d3d.releaseOpt(&self.buf);
        self.capacity = 0;
        self.peak_since_trim = 0;
    }
};

const ConstBuf = struct {
    buf: ?*ComObj = null,
    capacity: u32 = 0,

    fn ensure(self: *ConstBuf, dev: *ComObj, byte_size: usize) !void {
        const need: u32 = @intCast(@max(16, std.mem.alignForward(usize, byte_size, 16)));
        if (self.buf != null and self.capacity >= need) return;
        self.destroy();
        const b = try d3d.createBuffer(dev, &.{
            .ByteWidth = need,
            .Usage = d3d.D3D11_USAGE_DYNAMIC,
            .BindFlags = d3d.D3D11_BIND_CONSTANT_BUFFER,
            .CPUAccessFlags = d3d.D3D11_CPU_ACCESS_WRITE,
        }, null);
        self.buf = b;
        self.capacity = need;
    }

    fn upload(self: *ConstBuf, dev: *ComObj, ctx: *ComObj, bytes: []const u8) !*ComObj {
        try self.ensure(dev, bytes.len);
        var mapped: d3d.D3D11_MAPPED_SUBRESOURCE = undefined;
        try d3d.map(ctx, self.buf.?, 0, d3d.D3D11_MAP_WRITE_DISCARD, 0, &mapped);
        if (bytes.len > 0) {
            const dst: [*]u8 = @ptrCast(mapped.pData.?);
            @memcpy(dst[0..bytes.len], bytes);
        }
        d3d.unmap(ctx, self.buf.?, 0);
        return self.buf.?;
    }

    fn destroy(self: *ConstBuf) void {
        d3d.releaseOpt(&self.buf);
        self.capacity = 0;
    }
};

pub const TexEntry = struct {
    image: Image,
    format: u32,
    kind: enum { texture, canvas, mask_canvas, blurred },
    id: u64,
    last_frame: u64,
    revision: u64 = 0,
    clip_key: ?u64 = null,
};

pub const Resources = struct {
    dev: *ComObj,
    ctx: *ComObj,
    max_dim: u32 = 16384,
    textures: std.AutoHashMapUnmanaged(u64, TexEntry) = .empty,
    canvases: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    dummy: Image = .{},
    surface_img: Image = .{},
    backdrop_image: Image = .{},
    backdrop: [2]Image = @splat(.{}),
    blur_tmp: [2]Image = @splat(.{}),
    backdrop_frame: u64 = 0,
    blur_tmp_frame: [2]u64 = .{ 0, 0 },
    blurred: std.ArrayList(u64) = .empty,
    scroll_handles: [2]u64 = .{ 0, 0 },
    scroll_frame: u64 = 0,
    scroll_idx: u1 = 0,
    used: usize = 0,
    next: u64 = 1,
    frame: u64 = 0,

    pub fn surfaceImage(r: *Resources) *Image {
        return &r.surface_img;
    }

    pub fn begin(r: *Resources, width: u32, height: u32) !void {
        r.frame += 1;
        r.used = 0;
        if (r.dummy.tex == null) {
            r.dummy = try Image.create(r.dev, 1, 1, d3d.DXGI_FORMAT_R8G8B8A8_UNORM, d3d.D3D11_BIND_SHADER_RESOURCE | d3d.D3D11_BIND_RENDER_TARGET);
            d3d.clearRTV(r.ctx, r.dummy.rtv.?, .{ 0, 0, 0, 0 });
        }
        try r.fit(&r.surface_img, width, height, d3d.DXGI_FORMAT_B8G8R8A8_UNORM, d3d.D3D11_BIND_SHADER_RESOURCE | d3d.D3D11_BIND_RENDER_TARGET);
    }

    pub fn fit(r: *Resources, im: *Image, w: u32, h: u32, fmt: u32, bind: u32) !void {
        if (im.tex != null and im.width == w and im.height == h and im.format == fmt) return;
        if (w == 0 or h == 0) return error.InvalidExtent;
        const fresh = try Image.create(r.dev, @min(w, r.max_dim), @min(h, r.max_dim), fmt, bind);
        im.destroy();
        im.* = fresh;
    }

    fn blurScratch(r: *Resources, slot: u1, w: u32, h: u32) !*Image {
        const bind = d3d.D3D11_BIND_SHADER_RESOURCE | d3d.D3D11_BIND_RENDER_TARGET | d3d.D3D11_BIND_UNORDERED_ACCESS;
        const im = &r.blur_tmp[slot];
        try r.fit(im, w, h, d3d.DXGI_FORMAT_R8G8B8A8_UNORM, bind);
        r.blur_tmp_frame[slot] = r.frame;
        return im;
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
        var handle = old;
        if (handle == 0) {
            var im = try Image.create(r.dev, width, height, formats[fmt], d3d.D3D11_BIND_SHADER_RESOURCE);
            errdefer im.destroy();
            if (box.w != width or box.h != height) {
                // An initial sub-rect must leave transparent pixels elsewhere.
                // Bound the staging allocation even for a full-size canvas.
                const pitch = @as(usize, width) * bpp[fmt];
                const rows: u32 = @intCast(@min(height, @max(1, (256 << 10) / pitch)));
                const zeros = try alloc.alloc(u8, pitch * rows);
                defer alloc.free(zeros);
                @memset(zeros, 0);
                var y: u32 = 0;
                while (y < height) : (y += rows) {
                    const band = d3d.D3D11_BOX{ .left = 0, .top = y, .front = 0, .right = width, .bottom = @min(y + rows, height), .back = 1 };
                    d3d.updateSubresource(r.ctx, im.tex.?, &band, zeros.ptr, @intCast(pitch));
                }
            }
            handle = try r.insert(.{ .image = im, .format = formats[fmt], .kind = .texture, .id = r.next, .last_frame = r.frame });
        }
        const e = r.textures.getPtr(handle) orelse return error.InvalidHandle;
        const im = &e.image;
        if (e.kind != .texture or im.width != width or im.height != height or e.format != formats[fmt]) return error.InvalidUpload;
        const dst_box = d3d.D3D11_BOX{
            .left = box.x,
            .top = box.y,
            .front = 0,
            .right = box.x + box.w,
            .bottom = box.y + box.h,
            .back = 1,
        };
        d3d.updateSubresource(r.ctx, im.tex.?, &dst_box, bytes.ptr, @intCast(stride));
        e.last_frame = r.frame;
        e.revision +%= 1;
        return handle;
    }

    pub fn canvas(r: *Resources, id: u64, w: u32, h: u32) !u64 {
        const bind = d3d.D3D11_BIND_SHADER_RESOURCE | d3d.D3D11_BIND_RENDER_TARGET;
        if (r.canvases.get(id)) |handle| {
            try r.fit(try r.resolve(handle), w, h, d3d.DXGI_FORMAT_B8G8R8A8_UNORM, bind);
            return handle;
        }
        try r.canvases.ensureUnusedCapacity(alloc, 1);
        var im = try Image.create(r.dev, w, h, d3d.DXGI_FORMAT_B8G8R8A8_UNORM, bind);
        errdefer im.destroy();
        const handle = try r.insert(.{ .image = im, .format = d3d.DXGI_FORMAT_B8G8R8A8_UNORM, .kind = .canvas, .last_frame = r.frame, .id = id });
        r.canvases.putAssumeCapacity(id, handle);
        return handle;
    }

    pub fn maskCanvas(r: *Resources, id: u64, w: u32, h: u32) !u64 {
        const bind = d3d.D3D11_BIND_SHADER_RESOURCE | d3d.D3D11_BIND_RENDER_TARGET;
        if (r.canvases.get(id)) |handle| {
            const entry = r.textures.getPtr(handle).?;
            entry.last_frame = r.frame;
            if (entry.image.width == w and entry.image.height == h and entry.kind == .mask_canvas) return handle;
            try r.fit(&entry.image, w, h, d3d.DXGI_FORMAT_B8G8R8A8_UNORM, bind);
            entry.kind = .mask_canvas;
            return handle;
        }
        try r.canvases.ensureUnusedCapacity(alloc, 1);
        var im = try Image.create(r.dev, w, h, d3d.DXGI_FORMAT_B8G8R8A8_UNORM, bind);
        errdefer im.destroy();
        const handle = try r.insert(.{ .image = im, .format = d3d.DXGI_FORMAT_B8G8R8A8_UNORM, .kind = .mask_canvas, .last_frame = r.frame, .id = id });
        r.canvases.putAssumeCapacity(id, handle);
        return handle;
    }

    pub fn blurOutput(r: *Resources, w: u32, h: u32) !u64 {
        const bind = d3d.D3D11_BIND_SHADER_RESOURCE | d3d.D3D11_BIND_RENDER_TARGET | d3d.D3D11_BIND_UNORDERED_ACCESS;
        if (r.used == r.blurred.items.len) {
            try r.blurred.ensureUnusedCapacity(alloc, 1);
            const handle = try r.insert(.{ .image = .{}, .kind = .blurred, .id = r.next, .format = d3d.DXGI_FORMAT_R8G8B8A8_UNORM, .last_frame = r.frame });
            r.blurred.appendAssumeCapacity(handle);
        }
        const handle = r.blurred.items[r.used];
        try r.fit(try r.resolve(handle), w, h, d3d.DXGI_FORMAT_R8G8B8A8_UNORM, bind);
        r.used += 1;
        return handle;
    }

    pub fn scrollSlot(r: *Resources, slot_idx: u1, w: u32, h: u32) !u64 {
        if (w == 0 or h == 0) return error.InvalidExtent;
        if (r.scroll_handles[slot_idx] == 0) {
            r.scroll_handles[slot_idx] = try r.insert(.{ .image = .{}, .kind = .blurred, .id = r.next, .format = d3d.DXGI_FORMAT_B8G8R8A8_UNORM, .last_frame = r.frame });
        }
        const handle = r.scroll_handles[slot_idx];
        r.scroll_frame = r.frame;
        try r.fit(try r.resolve(handle), w, h, d3d.DXGI_FORMAT_B8G8R8A8_UNORM, d3d.D3D11_BIND_SHADER_RESOURCE | d3d.D3D11_BIND_RENDER_TARGET);
        return handle;
    }

    pub fn hasScrollLayer(r: *const Resources) bool {
        const handle = r.scroll_handles[r.scroll_idx];
        if (handle == 0) return false;
        const entry = r.textures.get(handle) orelse return false;
        return entry.image.tex != null;
    }

    pub fn hasTransientMemory(r: *const Resources) bool {
        for (r.scroll_handles) |h| if (h != 0) return true;
        for (r.backdrop) |im| if (im.tex != null) return true;
        for (r.blur_tmp) |im| if (im.tex != null) return true;
        return r.blurred.items.len > 0;
    }

    pub fn releaseScrollLayers(r: *Resources) void {
        for (&r.scroll_handles) |*slot_h| {
            const h = slot_h.*;
            if (h == 0) continue;
            slot_h.* = 0;
            if (r.textures.fetchRemove(h)) |gone| {
                var im = gone.value.image;
                im.destroy();
            }
        }
        r.scroll_idx = 0;
    }

    pub fn trimTransient(r: *Resources, max_idle: u64, force_scratch: bool) !void {
        if (force_scratch or r.frame -| r.scroll_frame > max_idle) r.releaseScrollLayers();
        if (force_scratch or r.frame -| r.backdrop_frame > max_idle) {
            for (&r.backdrop) |*im| im.destroy();
        }
        for (&r.blur_tmp, r.blur_tmp_frame) |*im, last| {
            if (force_scratch or r.frame -| last > max_idle) im.destroy();
        }
        // Outputs are allocated in order each frame. A continuously active
        // first blur must not pin the unused tail from a previous overlay.
        while (r.blurred.getLastOrNull()) |h| {
            if (r.textures.getPtr(h)) |entry| {
                if (!force_scratch and r.frame -| entry.last_frame <= max_idle) break;
                entry.image.destroy();
                _ = r.textures.remove(h);
            }
            _ = r.blurred.pop();
        }
        r.used = @min(r.used, r.blurred.items.len);
        try r.sweepCanvases(max_idle);
    }

    pub fn drop(r: *Resources, handle: u64) !void {
        const e = r.textures.getPtr(handle) orelse return;
        if (e.kind == .blurred) return;
        e.image.destroy();
        if (e.kind == .canvas or e.kind == .mask_canvas) _ = r.canvases.remove(e.id);
        _ = r.textures.remove(handle);
    }

    pub fn sweep(r: *Resources, max_idle: u64) !void {
        return common.sweep(r, max_idle, true, 4);
    }

    pub fn sweepCanvases(r: *Resources, max_idle: u64) !void {
        return common.sweep(r, max_idle, false, 4);
    }

    pub fn deinit(r: *Resources) void {
        var iter = r.textures.valueIterator();
        while (iter.next()) |entry| entry.image.destroy();
        r.textures.deinit(alloc);
        r.canvases.deinit(alloc);
        r.blurred.deinit(alloc);
        for (&r.backdrop) |*im| im.destroy();
        for (&r.blur_tmp) |*im| im.destroy();
        r.dummy.destroy();
        r.surface_img.destroy();
        r.backdrop_image.destroy();
    }
};

pub const Shaders = struct {
    dev: *ComObj,
    vs: *ComObj,
    fast_vs: *ComObj,
    pass_vs: *ComObj,
    pixels: std.enums.EnumArray(Pixel, ?*ComObj) = .initFill(null),
    down_cs: *ComObj,
    blur_fused_cs: *ComObj,
    blend_over: *ComObj,
    blend_hole: *ComObj,
    blend_none: *ComObj,
    rasterizer: *ComObj,
    sampler: *ComObj,

    const Pixel = enum {
        fragment,
        flat_ui,
        flat_shadow,
        flat_image,
        transformed_ui,
        transformed_shadow,
        transformed_image,
        mask_plain,
        mask_cont,
        fast_ui_frag,
        fast_grad,
        fast_shadow,
        liquid_button,
        blit,
        clear_ps,
        down,
        blur,
        glass_fast,
        glass_transformed,
        glass,
        blur_effect_fast,
        blur_effect,
        theme_wave,
    };

    // Keep the general shader and uncommon effects off the startup path.
    fn pixel(s: *Shaders, comptime name: Pixel) !*ComObj {
        const slot = s.pixels.getPtr(name);
        if (slot.*) |p| return p;
        const p = try d3d.createPS(s.dev, @embedFile("shaders/dxbc/" ++ @tagName(name) ++ ".dxbc"));
        slot.* = p;
        return p;
    }

    fn fragment(s: *Shaders, b: *const DrawBatch) !*ComObj {
        // Session and title reveals keep their original paint class under
        // axis-aligned transforms. Avoid the all-features shader's first-draw
        // driver cost. Class 1 alone can be any paint under a general pose.
        if (b.flags & 1 == 0) {
            const ui_classes: u32 = 2 | 4 | 16;
            const local = b.classes & 1 != 0;
            const paint = b.classes & ~@as(u32, 1);
            if (paint != 0 and paint & ~ui_classes == 0) return if (local) s.pixel(.transformed_ui) else s.pixel(.flat_ui);
            if (paint == 8) return if (local) s.pixel(.transformed_shadow) else s.pixel(.flat_shadow);
            if (paint == 64) return if (local) s.pixel(.transformed_image) else s.pixel(.flat_image);
        }
        return s.pixel(.fragment);
    }

    pub fn init(dev: *ComObj) !Shaders {
        var blend_over_desc = d3d.D3D11_BLEND_DESC{};
        blend_over_desc.RenderTarget[0] = .{ .BlendEnable = 1, .SrcBlend = 2, .DestBlend = 6, .BlendOp = 1, .SrcBlendAlpha = 2, .DestBlendAlpha = 6, .BlendOpAlpha = 1, .RenderTargetWriteMask = 0xF };
        var blend_hole_desc = d3d.D3D11_BLEND_DESC{};
        blend_hole_desc.RenderTarget[0] = .{ .BlendEnable = 1, .SrcBlend = 1, .DestBlend = 6, .BlendOp = 1, .SrcBlendAlpha = 1, .DestBlendAlpha = 6, .BlendOpAlpha = 1, .RenderTargetWriteMask = 0xF };
        const blend_none_desc = d3d.D3D11_BLEND_DESC{};

        return .{
            .dev = dev,
            .vs = try d3d.createVS(dev, @embedFile("shaders/dxbc/vertex.dxbc")),
            .fast_vs = try d3d.createVS(dev, @embedFile("shaders/dxbc/fast_ui_vert.dxbc")),
            .pass_vs = try d3d.createVS(dev, @embedFile("shaders/dxbc/pass_vertex.dxbc")),
            .down_cs = try d3d.createCS(dev, @embedFile("shaders/dxbc/down_comp.dxbc")),
            .blur_fused_cs = try d3d.createCS(dev, @embedFile("shaders/dxbc/blur_fused_comp.dxbc")),
            .blend_over = try d3d.createBlendState(dev, &blend_over_desc),
            .blend_hole = try d3d.createBlendState(dev, &blend_hole_desc),
            .blend_none = try d3d.createBlendState(dev, &blend_none_desc),
            .rasterizer = try d3d.createRasterizerState(dev, &.{}),
            .sampler = try d3d.createSamplerState(dev, &.{}),
        };
    }

    pub fn register(_: *Shaders, id: u64, _: u32, _: []const u8) !void {
        if (id == 0) return error.InvalidShaderId;
    }

    pub fn deinit(s: *Shaders) void {
        d3d.release(s.sampler);
        d3d.release(s.rasterizer);
        d3d.release(s.blend_none);
        d3d.release(s.blend_hole);
        d3d.release(s.blend_over);
        for (&s.pixels.values) |*slot| d3d.releaseOpt(slot);
        d3d.release(s.blur_fused_cs);
        d3d.release(s.down_cs);
        d3d.release(s.pass_vs);
        d3d.release(s.fast_vs);
        d3d.release(s.vs);
    }
};

const Sample = struct {
    image: Image = .{},
    down_image: Image = .{},
    key: ?u64 = null,
    backdrop_sig: u64 = 0,
    is_uniform: bool = false,
    last_frame: u64 = 0,
};

const TimerSlot = struct {
    disjoint: *ComObj,
    start: *ComObj,
    end: *ComObj,
    pending: bool = false,
};

pub const TargetFacade = struct {
    width: u32 = 0,
    height: u32 = 0,
    recording: bool = false,
    stale: bool = false,
    mailbox: bool = false,
};

pub const BackendFacade = struct {
    target: *TargetFacade,
};

// Disjoint clipping can split eight scene rectangles into more than sixteen
// pieces. Keep the exact set for each flip buffer, reusing its allocation.
const PresentDamage = struct {
    current: std.ArrayList(d3d.RECT) = .empty,
    history: [2]std.ArrayList(d3d.RECT) = @splat(.empty),

    fn deinit(d: *PresentDamage) void {
        d.current.deinit(alloc);
        for (&d.history) |*list| list.deinit(alloc);
    }

    fn reset(d: *PresentDamage) void {
        for (&d.history) |*list| list.clearRetainingCapacity();
    }

    // null requests a full present. An empty slice has no visible changes.
    fn prepare(d: *PresentDamage, areas: []const Scissor, screen: Scissor) !?[]const d3d.RECT {
        d.current.clearRetainingCapacity();
        for (areas) |area| {
            const clipped = area.intersect(screen);
            if (clipped.empty()) continue;
            if (std.meta.eql(clipped, screen)) return null;
            try d.current.append(alloc, d3dRect(clipped));
        }
        return d.current.items;
    }

    fn advance(d: *PresentDamage) void {
        std.mem.swap(std.ArrayList(d3d.RECT), &d.history[0], &d.history[1]);
        std.mem.swap(std.ArrayList(d3d.RECT), &d.current, &d.history[0]);
    }
};

pub const Renderer = struct {
    lib: d3d.Library,
    dev: *ComObj,
    ctx: *ComObj,
    swapchain: ?*ComObj = null,
    target_storage: TargetFacade = .{},
    backend: BackendFacade = undefined,
    shaders: Shaders,
    resources: Resources,
    inst_buf: RawBuf = .{},
    stop_buf: RawBuf = .{},
    cb_globals: ConstBuf = .{},
    cb_effect: ConstBuf = .{},
    cb_vertex_info: ConstBuf = .{},
    staging: ?*ComObj = null,
    staging_w: u32 = 0,
    staging_h: u32 = 0,
    timers: [2]TimerSlot,
    timer_slot: usize = 0,
    measured: ?usize = null,

    cb: ?*anyopaque = null,
    stats: FrameStats,
    current: FrameStats,
    damage: std.ArrayList(Scissor) = .empty,
    fragments: std.ArrayList(Scissor) = .empty,
    copy_regions: std.ArrayList(Scissor) = .empty,
    samples: std.ArrayList(Sample) = .empty,
    pending_surface: [8]Scissor = @splat(.{ .left = 0, .top = 0, .right = 0, .bottom = 0 }),
    pending_count: usize = 0,
    valid_surface: bool = false,
    valid_backdrop: bool = false,
    present_deferred: bool = false,
    present_whole: bool = true,
    direct_window: bool = false,
    first_present: bool = true,
    present_damage: PresentDamage = .{},
    submission_id: u64 = 0,
    queue_submissions: u64 = 0,

    pub const ScrollLayerRef = struct { handle: u64, revision: u64 };

    pub fn open(surface: ?zui.Surface, w: u32, h: u32, scale: f32) !*Renderer {
        return openWithCache(surface, w, h, scale, null);
    }

    pub fn openWithCache(surface: ?zui.Surface, w: u32, h: u32, _: f32, _: ?[]const u8) !*Renderer {
        if (w == 0 or h == 0) return error.InvalidExtent;
        var lib = try d3d.Library.open("d3d11.dll");
        errdefer lib.close();
        const create_dev = lib.lookup(d3d.FnD3D11CreateDevice, "D3D11CreateDevice") orelse return error.MissingD3D11;

        var dev_opt: ?*ComObj = null;
        var ctx_opt: ?*ComObj = null;
        try d3d.check(create_dev(null, d3d.D3D_DRIVER_TYPE_HARDWARE, null, d3d.D3D11_CREATE_DEVICE_BGRA_SUPPORT, null, 0, d3d.D3D11_SDK_VERSION, &dev_opt, null, &ctx_opt));
        const dev = dev_opt orelse return error.D3D11Failed;
        errdefer d3d.release(dev);
        const ctx = ctx_opt orelse return error.D3D11Failed;
        errdefer d3d.release(ctx);

        const dxgi_dev = try d3d.query(dev, &d3d.IID_IDXGIDevice);
        defer d3d.release(dxgi_dev);
        const adapter = try d3d.dxgiDeviceGetAdapter(dxgi_dev);
        defer d3d.release(adapter);

        var stats = std.mem.zeroes(FrameStats);
        var adesc: d3d.DXGI_ADAPTER_DESC = undefined;
        if (d3d.dxgiAdapterGetDesc(adapter, &adesc)) |_| {
            var n: usize = 0;
            for (adesc.Description) |ch| {
                if (ch == 0 or n >= stats.adapter_name.len - 1) break;
                stats.adapter_name[n] = if (ch < 128) @intCast(ch) else '?';
                n += 1;
            }
        } else |_| {}

        var swapchain: ?*ComObj = null;
        if (surface) |s| {
            const factory = try d3d.dxgiGetParent(adapter, &d3d.IID_IDXGIFactory2);
            defer d3d.release(factory);
            swapchain = try d3d.factoryCreateSwapChainForHwnd(factory, dev, s.window, &.{ .Width = w, .Height = h });
            d3d.factoryMakeWindowAssociation(factory, s.window, d3d.DXGI_MWA_NO_ALT_ENTER);
        }
        errdefer d3d.releaseOpt(&swapchain);

        var shaders = try Shaders.init(dev);
        errdefer shaders.deinit();

        var timers: [2]TimerSlot = undefined;
        for (&timers) |*ts| {
            ts.* = .{
                .disjoint = try d3d.createQuery(dev, &.{ .Query = d3d.D3D11_QUERY_TIMESTAMP_DISJOINT }),
                .start = try d3d.createQuery(dev, &.{ .Query = d3d.D3D11_QUERY_TIMESTAMP }),
                .end = try d3d.createQuery(dev, &.{ .Query = d3d.D3D11_QUERY_TIMESTAMP }),
            };
        }

        const r = try alloc.create(Renderer);
        r.* = .{
            .lib = lib,
            .dev = dev,
            .ctx = ctx,
            .swapchain = swapchain,
            .target_storage = .{ .width = w, .height = h },
            .shaders = shaders,
            .resources = .{ .dev = dev, .ctx = ctx },
            .timers = timers,
            .stats = stats,
            .current = stats,
        };
        r.backend = .{ .target = &r.target_storage };
        return r;
    }

    pub fn savePipelineCache(_: *Renderer, _: std.mem.Allocator, _: std.Io, _: []const u8) void {}
    pub fn prewarmOverlayPipelines(_: *Renderer) void {}
    pub fn markSurfaceInvalidated(r: *Renderer) void {
        r.present_deferred = false;
        r.present_whole = true;
        r.backend.target.stale = true;
    }

    pub fn close(r: *Renderer) void {
        d3d.flush(r.ctx);
        for (r.samples.items) |*s| {
            s.image.destroy();
            s.down_image.destroy();
        }
        r.samples.deinit(alloc);
        r.resources.deinit();
        r.inst_buf.destroy();
        r.stop_buf.destroy();
        r.cb_globals.destroy();
        r.cb_effect.destroy();
        r.cb_vertex_info.destroy();
        d3d.releaseOpt(&r.staging);
        for (&r.timers) |*ts| {
            d3d.release(ts.disjoint);
            d3d.release(ts.start);
            d3d.release(ts.end);
        }
        r.shaders.deinit();
        d3d.releaseOpt(&r.swapchain);
        d3d.release(r.ctx);
        d3d.release(r.dev);
        r.lib.close();
        r.damage.deinit(alloc);
        r.present_damage.deinit();
        r.fragments.deinit(alloc);
        r.copy_regions.deinit(alloc);
        alloc.destroy(r);
    }

    pub fn resize(r: *Renderer, w: u32, h: u32, _: f32) !void {
        if (w == 0 or h == 0 or w > 16384 or h > 16384) return error.InvalidResize;
        if (r.cb != null) r.abandon();
        r.present_deferred = false;
        if (w != r.target_storage.width or h != r.target_storage.height) {
            r.invalidate();
            if (r.swapchain) |sc| {
                d3d.omSetRenderTargets(r.ctx, &.{});
                d3d.flush(r.ctx);
                try d3d.swapchainResizeBuffers(sc, 3, w, h, d3d.DXGI_FORMAT_B8G8R8A8_UNORM, 0);
            }
            r.target_storage.width = w;
            r.target_storage.height = h;
            r.first_present = true;
            r.present_damage.reset();
        }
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
        return r.resources.backdrop_image.tex != null;
    }

    pub fn hasTransientMemory(r: *const Renderer) bool {
        if (r.resources.hasTransientMemory()) return true;
        if (r.resources.backdrop_image.tex != null) return true;
        for (r.samples.items) |sample| {
            if ((sample.image.tex != null or sample.down_image.tex != null) and r.resources.frame -| sample.last_frame > 30) return true;
        }
        return false;
    }

    pub fn releaseIdleBackdrop(r: *Renderer) void {
        if (r.cb != null) return;
        if (r.resources.backdrop_image.tex == null) return;
        d3d.omSetRenderTargets(r.ctx, &.{});
        r.resources.backdrop_image.destroy();
        r.valid_backdrop = false;
    }

    pub fn trimIdle(r: *Renderer, max_idle: u64, force_scratch: bool) void {
        if (r.cb != null) return;
        r.inst_buf.trim();
        r.stop_buf.trim();
        if (force_scratch) d3d.releaseOpt(&r.staging);
        if (!r.valid_backdrop and r.resources.backdrop_image.tex != null) {
            d3d.omSetRenderTargets(r.ctx, &.{});
            r.resources.backdrop_image.destroy();
        }
        for (r.samples.items) |*sample| {
            if (r.resources.frame -| sample.last_frame > max_idle) {
                sample.image.destroy();
                sample.down_image.destroy();
                sample.key = null;
                sample.backdrop_sig = 0;
                sample.is_uniform = false;
            }
        }
        r.resources.trimTransient(max_idle, force_scratch) catch {};
    }

    pub fn reclaimBackground(r: *Renderer) void {
        if (r.cb != null) r.abandon();
        r.present_deferred = false;
        d3d.omSetRenderTargets(r.ctx, &.{});
        r.unbindPixelSRVs();
        r.unbindCompute();
        d3d.vsSetSRVs(r.ctx, 0, &.{null});
        // begin() recreates the retained surface, and each upload or readback
        // lazily sizes its own buffer. Keep the swapchain and user textures.
        r.resources.surface_img.destroy();
        d3d.releaseOpt(&r.staging);
        r.inst_buf.destroy();
        r.stop_buf.destroy();
        r.resources.backdrop_image.destroy();
        for (r.samples.items) |*sample| {
            sample.image.destroy();
            sample.down_image.destroy();
            sample.key = null;
            sample.backdrop_sig = 0;
            sample.is_uniform = false;
        }
        r.resources.trimTransient(0, true) catch {};
        d3d.flush(r.ctx);
        d3d.dxgiDeviceTrim(r.dev);
        r.invalidate();
    }

    fn invalidate(r: *Renderer) void {
        for (r.samples.items) |*s| {
            s.key = null;
            s.backdrop_sig = 0;
            s.is_uniform = false;
        }
        r.pending_count = 0;
        r.valid_surface = false;
        r.valid_backdrop = false;
        r.present_whole = true;
        r.first_present = true;
        r.present_damage.reset();
    }

    pub fn gpuTime(r: *Renderer, wait: bool) u64 {
        const idx = r.measured orelse return r.stats.gpu_ns;
        const ts = &r.timers[idx];
        if (!ts.pending) return r.stats.gpu_ns;
        var dj: d3d.D3D11_QUERY_DATA_TIMESTAMP_DISJOINT = undefined;
        while (true) {
            const hr = d3d.queryGetData(r.ctx, ts.disjoint, &dj, @sizeOf(d3d.D3D11_QUERY_DATA_TIMESTAMP_DISJOINT), 0);
            if (hr == 0) break;
            if (!wait or hr < 0) return r.stats.gpu_ns;
            std.Thread.yield() catch {};
        }
        var t0: u64 = 0;
        var t1: u64 = 0;
        while (d3d.queryGetData(r.ctx, ts.start, &t0, 8, 0) != 0) {
            if (!wait) return r.stats.gpu_ns;
            std.Thread.yield() catch {};
        }
        while (d3d.queryGetData(r.ctx, ts.end, &t1, 8, 0) != 0) {
            if (!wait) return r.stats.gpu_ns;
            std.Thread.yield() catch {};
        }
        ts.pending = false;
        r.measured = null;
        if (dj.Disjoint == 0 and dj.Frequency > 0 and t1 >= t0) {
            r.stats.gpu_ns = @intCast((@as(u128, t1 - t0) * 1_000_000_000) / dj.Frequency);
        }
        return r.stats.gpu_ns;
    }

    pub fn begin(r: *Renderer) !void {
        if (r.cb != null) return error.FrameOpen;
        _ = r.gpuTime(false);
        try r.resources.begin(r.target_storage.width, r.target_storage.height);
        r.copy_regions.clearRetainingCapacity();
        r.cb = r.ctx;
        r.target_storage.recording = true;
        r.current = std.mem.zeroes(FrameStats);
        r.current.adapter_name = r.stats.adapter_name;
        const ts = &r.timers[r.timer_slot];
        d3d.queryBegin(r.ctx, ts.disjoint);
        d3d.queryEnd(r.ctx, ts.start);
    }

    pub fn abandon(r: *Renderer) void {
        if (r.cb != null) {
            d3d.omSetRenderTargets(r.ctx, &.{});
            r.cb = null;
            r.target_storage.recording = false;
        }
    }

    fn setGlobals(r: *Renderer, w: u32, h: u32) !void {
        const g = [4]f32{ @floatFromInt(w), @floatFromInt(h), 0, 0 };
        const cb = try r.cb_globals.upload(r.dev, r.ctx, std.mem.asBytes(&g));
        const arr = [_]?*ComObj{cb};
        d3d.vsSetCB(r.ctx, 0, &arr);
        d3d.psSetCB(r.ctx, 0, &arr);
    }

    fn setBaseInstance(r: *Renderer, base_instance: u32) !void {
        const v = [4]u32{ 0, base_instance, 0, 0 };
        const cb = try r.cb_vertex_info.upload(r.dev, r.ctx, std.mem.asBytes(&v));
        const arr = [_]?*ComObj{cb};
        d3d.vsSetCB(r.ctx, 2, &arr);
    }

    fn bindAllSamplers(r: *Renderer) void {
        const samps: [12]?*ComObj = @splat(r.shaders.sampler);
        d3d.psSetSamplers(r.ctx, 0, &samps);
    }

    fn unbindCompute(r: *Renderer) void {
        const null_uav = [_]?*ComObj{null};
        const null_srv = [_]?*ComObj{null};
        d3d.csSetUAVs(r.ctx, 1, &null_uav);
        d3d.csSetSRVs(r.ctx, 0, &null_srv);
        d3d.csSetShader(r.ctx, null);
    }

    fn unbindPixelSRVs(r: *Renderer) void {
        const nulls: [12]?*ComObj = @splat(null);
        d3d.psSetSRVs(r.ctx, 0, &nulls);
    }

    fn canUseFusedBlur(bk: *const Backdrop) bool {
        return bk.has_blur != 0 and bk.blur_h.radius > 0 and bk.blur_h.radius <= 16 and bk.blur_h.radius == bk.blur_v.radius;
    }

    fn canUseFusedDirect(bk: *const Backdrop) bool {
        return bk.down.down <= 2 and bk.blur_h.radius <= 8 and canUseFusedBlur(bk);
    }

    fn runCompute(r: *Renderer, cs: *ComObj, from: *Image, to: *Image, push: *const FusedBlurPush, out_area: Scissor) !void {
        if (out_area.empty()) return;
        d3d.omSetRenderTargets(r.ctx, &.{});
        r.unbindPixelSRVs();
        const cb = try r.cb_globals.upload(r.dev, r.ctx, std.mem.asBytes(push));
        d3d.csSetShader(r.ctx, cs);
        d3d.csSetCB(r.ctx, 0, &.{cb});
        d3d.csSetSRVs(r.ctx, 0, &.{from.srv});
        d3d.csSetSamplers(r.ctx, 0, &.{r.shaders.sampler});
        d3d.csSetUAVs(r.ctx, 1, &.{to.uav});
        const out_w: u32 = @intCast(out_area.right - out_area.left);
        const out_h: u32 = @intCast(out_area.bottom - out_area.top);
        d3d.dispatch(r.ctx, (out_w + 15) / 16, (out_h + 7) / 8, 1);
        r.unbindCompute();
        r.current.blur_passes += 1;
    }

    fn runPass(r: *Renderer, from: *Image, to: *Image, area: Scissor, p: *const FilterPass, ps: *ComObj) !void {
        if (area.empty()) return;
        r.unbindPixelSRVs();
        d3d.omSetRenderTargets(r.ctx, &.{to.rtv});
        d3d.rsSetState(r.ctx, r.shaders.rasterizer);
        d3d.rsSetViewports(r.ctx, &.{.{ .TopLeftX = 0, .TopLeftY = 0, .Width = @floatFromInt(to.width), .Height = @floatFromInt(to.height) }});
        d3d.rsSetScissorRects(r.ctx, &.{d3dRect(area)});
        d3d.omSetBlendState(r.ctx, r.shaders.blend_none);
        d3d.iaSetTopology(r.ctx, d3d.D3D11_PRIMITIVE_TOPOLOGY_TRIANGLESTRIP);
        d3d.vsSetShader(r.ctx, r.shaders.pass_vs);
        d3d.psSetShader(r.ctx, ps);
        const cb = try r.cb_globals.upload(r.dev, r.ctx, std.mem.asBytes(p));
        d3d.psSetCB(r.ctx, 0, &.{cb});
        d3d.psSetSRVs(r.ctx, 0, &.{from.srv});
        d3d.psSetSamplers(r.ctx, 0, &.{r.shaders.sampler});
        d3d.draw(r.ctx, 4, 0);
        r.unbindPixelSRVs();
        r.current.blur_passes += 1;
    }

    fn readBackdropRegion(r: *Renderer, from: *Image, to: *Image, down_cache: ?*Image, bk: *const Backdrop, reg: SampleRegion) !void {
        if (reg.output.empty()) return;
        if (bk.has_blur == 0) {
            if (down_cache) |dc| dc.destroy();
            return r.runPass(from, to, reg.down, &bk.down, try r.shaders.pixel(.down));
        }
        const bind = d3d.D3D11_BIND_SHADER_RESOURCE | d3d.D3D11_BIND_RENDER_TARGET | d3d.D3D11_BIND_UNORDERED_ACCESS;
        const tmp = if (down_cache) |dc| blk: {
            try r.resources.fit(dc, bk.width, bk.height, d3d.DXGI_FORMAT_R8G8B8A8_UNORM, bind);
            break :blk dc;
        } else try r.resources.blurScratch(0, bk.width, bk.height);
        if (canUseFusedBlur(bk)) {
            const down_push = FusedBlurPush{
                .origin = bk.down.origin,
                .src_limit = bk.down.limit,
                .dst_limit = bk.blur_h.limit,
                .out_origin = .{ reg.down.left, reg.down.top },
                .out_end = .{ reg.down.right, reg.down.bottom },
                .down = bk.down.down,
                .radius = 0,
                .sigma = 0,
            };
            try r.runCompute(r.shaders.down_cs, from, tmp, &down_push, reg.down);
            const blur_push = FusedBlurPush{
                .origin = .{ 0, 0 },
                .src_limit = bk.blur_h.limit,
                .dst_limit = bk.blur_h.limit,
                .out_origin = .{ reg.output.left, reg.output.top },
                .out_end = .{ reg.output.right, reg.output.bottom },
                .down = 1,
                .radius = bk.blur_h.radius,
                .sigma = bk.blur_h.sigma,
            };
            try r.runCompute(r.shaders.blur_fused_cs, tmp, to, &blur_push, reg.output);
            return;
        }
        const horizontal = try r.resources.blurScratch(1, bk.width, bk.height);
        try r.runPass(from, tmp, reg.down, &bk.down, try r.shaders.pixel(.down));
        try r.runPass(tmp, horizontal, reg.horizontal, &bk.blur_h, try r.shaders.pixel(.blur));
        try r.runPass(horizontal, to, reg.output, &bk.blur_v, try r.shaders.pixel(.blur));
    }

    pub fn uploadImage(r: *Renderer, old: u64, width: u32, height: u32, format: u32, rect: UploadRect, bytes: []const u8, stride: usize) !u64 {
        if (r.cb == null) return error.NoFrame;
        return r.resources.uploadImage(old, width, height, format, rect, bytes, stride);
    }

    pub fn blurImage(r: *Renderer, input: u64, bk: *const Backdrop) !u64 {
        if (r.cb == null or bk.width == 0 or bk.height == 0) return error.InvalidBlur;
        const handle = try r.resources.blurOutput(bk.width, bk.height);
        if (input == handle) return error.FeedbackLoop;
        const out = try r.resources.resolve(handle);
        const im = try r.resources.resolve(input);
        try r.readBackdropRegion(im, out, null, bk, SampleRegion.compute(bk, null));
        return handle;
    }

    fn copyBoxes(r: *Renderer, from: *Image, to: *Image, boxes: []const Scissor) !void {
        if (boxes.len == 0) return;
        r.copy_regions.clearRetainingCapacity();
        try r.copy_regions.appendSlice(alloc, boxes);
        d3d.omSetRenderTargets(r.ctx, &.{});
        r.unbindPixelSRVs();
        for (boxes) |b| {
            if (b.empty()) continue;
            const box = d3d.D3D11_BOX{
                .left = @intCast(b.left),
                .top = @intCast(b.top),
                .front = 0,
                .right = @intCast(b.right),
                .bottom = @intCast(b.bottom),
                .back = 1,
            };
            d3d.copySubresourceRegion(r.ctx, to.tex.?, box.left, box.top, from.tex.?, &box);
        }
    }

    fn blendFor(r: *Renderer, flags: u32) *ComObj {
        if ((flags & 2) != 0) return r.shaders.blend_hole;
        if ((flags & 4) != 0) return r.shaders.blend_none;
        return r.shaders.blend_over;
    }

    fn retainedSample(r: *Renderer, b: *const DrawBatch) ?*Sample {
        if (b.flags & retained_sample == 0 or b.shader_textures[0] >= r.samples.items.len) return null;
        return &r.samples.items[b.shader_textures[0]];
    }

    fn sampleRegion(bk: *const Backdrop, b: *const DrawBatch) SampleRegion {
        if (b.flags & partial_sample == 0) return SampleRegion.compute(bk, null);
        const changed = Scissor{
            .left = @bitCast(@as(u32, @truncate(b.shader_textures[2]))),
            .top = @bitCast(@as(u32, @truncate(b.shader_textures[2] >> 32))),
            .right = @bitCast(@as(u32, @truncate(b.shader_textures[3]))),
            .bottom = @bitCast(@as(u32, @truncate(b.shader_textures[3] >> 32))),
        };
        return SampleRegion.compute(bk, changed);
    }

    fn drawBuilt(r: *Renderer, im: *Image, list: *const DrawList, areas: []const Scissor, clear_whole: bool, clear_areas: bool, foreground: bool) !void {
        if (im.width != list.width or im.height != list.height) return error.ExtentMismatch;
        const full = Scissor.full(list.width, list.height);
        const render_area = if (clear_whole) full else Scissor.enclosing(areas, full);
        if (render_area.empty()) return;

        const instances = try slice(u8, list.instances, @as(usize, list.instance_count) * @sizeOf(Instance));
        const stops = try slice(f32, list.stops, list.stop_float_count);
        const batches = try slice(DrawBatch, list.batches, list.batch_count);
        const backdrops = try slice(Backdrop, list.backdrops, list.backdrop_count);
        const uniforms = try slice(u8, list.uniform_data, list.uniform_data_len);

        const inst_srv = try r.inst_buf.upload(r.dev, r.ctx, instances);
        const stop_srv = try r.stop_buf.upload(r.dev, r.ctx, std.mem.sliceAsBytes(stops));
        const mask_img = try r.resources.resolve(list.mask_atlas);
        const color_img = try r.resources.resolve(list.color_atlas);

        if (foreground) {
            var use_blit = false;
            for (areas) |a| {
                if (a.large()) {
                    use_blit = true;
                    break;
                }
            }
            if (use_blit) {
                r.unbindPixelSRVs();
                d3d.omSetRenderTargets(r.ctx, &.{im.rtv});
                d3d.rsSetState(r.ctx, r.shaders.rasterizer);
                d3d.rsSetViewports(r.ctx, &.{.{ .TopLeftX = 0, .TopLeftY = 0, .Width = @floatFromInt(im.width), .Height = @floatFromInt(im.height) }});
                d3d.omSetBlendState(r.ctx, r.shaders.blend_none);
                d3d.iaSetTopology(r.ctx, d3d.D3D11_PRIMITIVE_TOPOLOGY_TRIANGLESTRIP);
                d3d.vsSetShader(r.ctx, r.shaders.pass_vs);
                d3d.psSetShader(r.ctx, try r.shaders.pixel(.blit));
                d3d.psSetSRVs(r.ctx, 0, &.{r.resources.backdrop_image.srv});
                d3d.psSetSamplers(r.ctx, 0, &.{r.shaders.sampler});
                for (areas) |a| {
                    const c = a.intersect(full);
                    if (c.empty()) continue;
                    d3d.rsSetScissorRects(r.ctx, &.{d3dRect(c)});
                    d3d.draw(r.ctx, 4, 0);
                }
                r.unbindPixelSRVs();
            } else {
                try r.copyBoxes(&r.resources.backdrop_image, im, areas);
            }
        } else if (clear_whole) {
            d3d.clearRTV(r.ctx, im.rtv.?, list.clear_rgba);
        } else if (clear_areas) {
            if (areas.len == 1 and std.meta.eql(areas[0], full)) {
                d3d.clearRTV(r.ctx, im.rtv.?, list.clear_rgba);
            } else {
                // Draw raw `list.clear_rgba` across `areas` using clear_ps + blend_none
                // so alpha=0 and translucent clears match vkCmdClearAttachments bit-for-bit.
                r.unbindPixelSRVs();
                d3d.omSetRenderTargets(r.ctx, &.{im.rtv});
                d3d.rsSetState(r.ctx, r.shaders.rasterizer);
                d3d.rsSetViewports(r.ctx, &.{.{ .TopLeftX = 0, .TopLeftY = 0, .Width = @floatFromInt(im.width), .Height = @floatFromInt(im.height) }});
                d3d.omSetBlendState(r.ctx, r.shaders.blend_none);
                d3d.iaSetTopology(r.ctx, d3d.D3D11_PRIMITIVE_TOPOLOGY_TRIANGLESTRIP);
                d3d.vsSetShader(r.ctx, r.shaders.pass_vs);
                d3d.psSetShader(r.ctx, try r.shaders.pixel(.clear_ps));
                const ccb = try r.cb_globals.upload(r.dev, r.ctx, std.mem.asBytes(&list.clear_rgba));
                d3d.psSetCB(r.ctx, 0, &.{ccb});
                for (areas) |a| {
                    const c = a.intersect(full);
                    if (c.empty()) continue;
                    d3d.rsSetScissorRects(r.ctx, &.{d3dRect(c)});
                    d3d.draw(r.ctx, 4, 0);
                }
            }
        }

        const bindTarget = struct {
            fn call(self: *Renderer, target: *Image, l: *const DrawList, i_srv: *ComObj, s_srv: *ComObj, m_img: *Image, c_img: *Image, bk_srv: ?*ComObj) !void {
                d3d.omSetRenderTargets(self.ctx, &.{target.rtv});
                d3d.rsSetState(self.ctx, self.shaders.rasterizer);
                d3d.rsSetViewports(self.ctx, &.{.{ .TopLeftX = 0, .TopLeftY = 0, .Width = @floatFromInt(target.width), .Height = @floatFromInt(target.height) }});
                d3d.iaSetTopology(self.ctx, d3d.D3D11_PRIMITIVE_TOPOLOGY_TRIANGLESTRIP);
                try self.setGlobals(l.width, l.height);
                self.bindAllSamplers();
                d3d.vsSetSRVs(self.ctx, 0, &.{i_srv});
                d3d.psSetSRVs(self.ctx, 0, &.{ i_srv, m_img.srv, c_img.srv, bk_srv orelse self.resources.dummy.srv, s_srv });
            }
        }.call;

        var cur_bk_srv: ?*ComObj = r.resources.dummy.srv;
        try bindTarget(r, im, list, inst_srv, stop_srv, mask_img, color_img, cur_bk_srv);

        const partial = areas.len != 1 or !std.meta.eql(areas[0], full);
        for (batches) |*b| {
            if (b.count == 0) continue;
            if (b.backdrop_index != 0) {
                if (b.backdrop_index > backdrops.len) return error.InvalidBackdrop;
                const bk = &backdrops[b.backdrop_index - 1];
                const bind = d3d.D3D11_BIND_SHADER_RESOURCE | d3d.D3D11_BIND_RENDER_TARGET | d3d.D3D11_BIND_UNORDERED_ACCESS;
                if (r.retainedSample(b)) |slot| {
                    slot.last_frame = r.resources.frame;
                    const need_sample = slot.key != b.shader_textures[1] or slot.image.tex == null or slot.image.width != bk.width or slot.image.height != bk.height;
                    if (need_sample) {
                        const sig = backdropSig(bk);
                        const resized = slot.image.tex == null or slot.image.width != bk.width or slot.image.height != bk.height;
                        const can_partial = !resized and slot.key != null and !slot.is_uniform and slot.backdrop_sig == sig;
                        try r.resources.fit(&slot.image, bk.width, bk.height, d3d.DXGI_FORMAT_R8G8B8A8_UNORM, bind);
                        if (b.flags & uniform_sample != 0) {
                            slot.down_image.destroy();
                            d3d.clearRTV(r.ctx, slot.image.rtv.?, @bitCast(b.shader_textures[2..4].*));
                        } else {
                            const reg = if (can_partial) sampleRegion(bk, b) else SampleRegion.compute(bk, null);
                            try r.readBackdropRegion(im, &slot.image, &slot.down_image, bk, reg);
                        }
                        slot.key = b.shader_textures[1];
                        slot.backdrop_sig = sig;
                        slot.is_uniform = (b.flags & uniform_sample) != 0;
                    }
                    cur_bk_srv = slot.image.srv;
                    try bindTarget(r, im, list, inst_srv, stop_srv, mask_img, color_img, cur_bk_srv);
                } else {
                    r.resources.backdrop_frame = r.resources.frame;
                    try r.resources.fit(&r.resources.backdrop[0], bk.width, bk.height, d3d.DXGI_FORMAT_R8G8B8A8_UNORM, bind);
                    if (b.flags & uniform_sample != 0) {
                        d3d.clearRTV(r.ctx, r.resources.backdrop[0].rtv.?, @bitCast(b.shader_textures[2..4].*));
                    } else {
                        try r.readBackdropRegion(im, &r.resources.backdrop[0], null, bk, SampleRegion.compute(bk, null));
                    }
                    cur_bk_srv = r.resources.backdrop[0].srv;
                    try bindTarget(r, im, list, inst_srv, stop_srv, mask_img, color_img, cur_bk_srv);
                }
            }

            const img1 = try r.resources.resolve(b.image);
            const img2 = try r.resources.resolve(b.chroma);
            const clip_m = try r.resources.resolve(b.clip_mask);
            d3d.psSetSRVs(r.ctx, 5, &.{ img1.srv, img2.srv, clip_m.srv });

            if (b.effect_id != 0) {
                if (b.uniform_len > 0 and b.uniform_offset + b.uniform_len <= uniforms.len) {
                    const ucb = try r.cb_effect.upload(r.dev, r.ctx, uniforms[b.uniform_offset..][0..b.uniform_len]);
                    d3d.psSetCB(r.ctx, 1, &.{ucb});
                }
                if (b.effect_id > 2) {
                    var eff_srvs: [4]?*ComObj = undefined;
                    for (0..4) |ti| eff_srvs[ti] = (try r.resources.resolve(b.shader_textures[ti])).srv;
                    d3d.psSetSRVs(r.ctx, 8, &eff_srvs);
                }
                // Effects have the generic class even without a transform. As in
                // Vulkan, the instance carries the actual transform and mask mode.
                if (b.start >= list.instance_count) return error.InvalidBatch;
                const inst = &std.mem.bytesAsSlice(Instance, instances)[b.start];
                const use_fast = b.count == 1 and b.flags & 1 == 0 and inst.transform0[3] == 0 and inst.params[1] == 0;
                d3d.vsSetShader(r.ctx, r.shaders.vs);
                d3d.psSetShader(r.ctx, switch (b.effect_id) {
                    1 => if (use_fast)
                        try r.shaders.pixel(.glass_fast)
                    else if (inst.params[1] == 0)
                        try r.shaders.pixel(.glass_transformed)
                    else
                        try r.shaders.pixel(.glass),
                    2 => if (use_fast) try r.shaders.pixel(.blur_effect_fast) else try r.shaders.pixel(.blur_effect),
                    else => try r.shaders.pixel(.theme_wave),
                });
            } else if ((b.flags & fast_ui_batch) != 0) {
                d3d.vsSetShader(r.ctx, r.shaders.fast_vs);
                d3d.psSetShader(r.ctx, try r.shaders.pixel(.fast_ui_frag));
            } else if ((b.flags & fast_grad_batch) != 0) {
                d3d.vsSetShader(r.ctx, r.shaders.vs);
                d3d.psSetShader(r.ctx, try r.shaders.pixel(.fast_grad));
            } else if ((b.flags & fast_shadow_batch) != 0) {
                d3d.vsSetShader(r.ctx, r.shaders.vs);
                d3d.psSetShader(r.ctx, try r.shaders.pixel(.fast_shadow));
            } else if ((b.flags & liquid_button_batch) != 0) {
                d3d.vsSetShader(r.ctx, r.shaders.vs);
                d3d.psSetShader(r.ctx, try r.shaders.pixel(.liquid_button));
            } else {
                d3d.vsSetShader(r.ctx, r.shaders.vs);
                d3d.psSetShader(r.ctx, try r.shaders.fragment(b));
            }

            d3d.omSetBlendState(r.ctx, r.blendFor(b.flags));
            try r.setBaseInstance(b.start);

            if (!partial) {
                const hit = b.scissor.intersect(full);
                if (!hit.empty()) {
                    d3d.rsSetScissorRects(r.ctx, &.{d3dRect(hit)});
                    d3d.drawInstanced(r.ctx, 4, b.count, 0, 0);
                    r.current.draw_calls += 1;
                    r.current.instances += b.count;
                }
            } else {
                const b_clip = if (!b.bounds.empty()) b.scissor.intersect(b.bounds) else b.scissor;
                if (!b_clip.empty()) {
                    for (areas) |a| {
                        const hit = b_clip.intersect(a);
                        if (hit.empty()) continue;
                        d3d.rsSetScissorRects(r.ctx, &.{d3dRect(hit)});
                        d3d.drawInstanced(r.ctx, 4, b.count, 0, 0);
                        r.current.draw_calls += 1;
                        r.current.instances += b.count;
                    }
                }
            }
        }
        r.unbindPixelSRVs();
    }

    pub fn drawCanvas(r: *Renderer, id: u64, list: *const DrawList) !u64 {
        if (r.cb == null or list.width == 0 or list.height == 0) return error.InvalidCanvas;
        const handle = try r.resources.canvas(id, list.width, list.height);
        const im = try r.resources.resolve(handle);
        try r.drawBuilt(im, list, &.{Scissor.full(im.width, im.height)}, true, false, false);
        const entry = r.resources.textures.getPtr(handle).?;
        entry.revision +%= 1;
        entry.clip_key = null;
        return handle;
    }

    pub fn drawMaskCanvas(r: *Renderer, id: u64, list: *const DrawList) !u64 {
        if (r.cb == null or list.width == 0 or list.height == 0) return error.InvalidCanvas;
        const batches = try slice(DrawBatch, list.batches, list.batch_count);
        if (batches.len != 1 or batches[0].effect_id != 0 or batches[0].classes != 2) return r.drawCanvas(id, list);
        const handle = try r.resources.maskCanvas(id, list.width, list.height);
        const entry = r.resources.textures.getPtr(handle).?;
        const im = &entry.image;
        const instances = try slice(u8, list.instances, @as(usize, list.instance_count) * @sizeOf(Instance));
        const inst_srv = try r.inst_buf.upload(r.dev, r.ctx, instances);
        const b = &batches[0];
        const full = Scissor.full(im.width, im.height);
        d3d.clearRTV(r.ctx, im.rtv.?, .{ 0, 0, 0, 0 });
        d3d.omSetRenderTargets(r.ctx, &.{im.rtv});
        d3d.rsSetState(r.ctx, r.shaders.rasterizer);
        d3d.rsSetViewports(r.ctx, &.{.{ .TopLeftX = 0, .TopLeftY = 0, .Width = @floatFromInt(im.width), .Height = @floatFromInt(im.height) }});
        d3d.rsSetScissorRects(r.ctx, &.{d3dRect(full)});
        d3d.omSetBlendState(r.ctx, r.shaders.blend_over);
        d3d.iaSetTopology(r.ctx, d3d.D3D11_PRIMITIVE_TOPOLOGY_TRIANGLESTRIP);
        d3d.vsSetShader(r.ctx, r.shaders.vs);
        d3d.psSetShader(r.ctx, if ((b.flags & 1) != 0) try r.shaders.pixel(.mask_cont) else try r.shaders.pixel(.mask_plain));
        try r.setGlobals(list.width, list.height);
        try r.setBaseInstance(b.start);
        r.bindAllSamplers();
        d3d.vsSetSRVs(r.ctx, 0, &.{inst_srv});
        const clip_m = try r.resources.resolve(b.clip_mask);
        d3d.psSetSRVs(r.ctx, 0, &.{ inst_srv, r.resources.dummy.srv, r.resources.dummy.srv, r.resources.dummy.srv, r.resources.dummy.srv, r.resources.dummy.srv, r.resources.dummy.srv, clip_m.srv });
        d3d.drawInstanced(r.ctx, 4, b.count, 0, 0);
        r.unbindPixelSRVs();
        r.current.draw_calls += 1;
        r.current.instances += b.count;
        entry.revision +%= 1;
        entry.clip_key = null;
        return handle;
    }

    pub fn updateScrollLayer(
        r: *Renderer,
        width: u32,
        height: u32,
        dy_px: i32,
        list: ?*const DrawList,
        strip_areas: []const Scissor,
        full_seed: bool,
    ) !ScrollLayerRef {
        if (r.cb == null or width == 0 or height == 0) return error.InvalidCanvas;
        if (!full_seed and dy_px == 0 and strip_areas.len == 0) {
            const handle = r.resources.scroll_handles[r.resources.scroll_idx];
            if (handle != 0) {
                const entry = r.resources.textures.getPtr(handle).?;
                if (entry.image.width == width and entry.image.height == height) {
                    return .{ .handle = handle, .revision = entry.revision };
                }
            }
        }
        const shift: u32 = @intCast(@abs(dy_px));
        if (full_seed or dy_px == 0 or shift >= height or r.resources.scroll_handles[r.resources.scroll_idx] == 0) {
            const handle = try r.resources.scrollSlot(r.resources.scroll_idx, width, height);
            const im = try r.resources.resolve(handle);
            try r.drawBuilt(im, list orelse return error.MissingList, &.{Scissor.full(im.width, im.height)}, true, false, false);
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
            try r.drawBuilt(cur_im, list orelse return error.MissingList, &.{Scissor.full(cur_im.width, cur_im.height)}, true, false, false);
            const entry = r.resources.textures.getPtr(cur_handle).?;
            entry.revision +%= 1;
            return .{ .handle = cur_handle, .revision = entry.revision };
        }
        const copy_h: u32 = height - shift;
        const src_y: u32 = if (dy_px > 0) 0 else shift;
        const dst_y: u32 = if (dy_px > 0) shift else 0;
        const box = d3d.D3D11_BOX{ .left = 0, .top = src_y, .front = 0, .right = width, .bottom = src_y + copy_h, .back = 1 };
        d3d.omSetRenderTargets(r.ctx, &.{});
        r.unbindPixelSRVs();
        d3d.copySubresourceRegion(r.ctx, cur_im.tex.?, 0, dst_y, prev_im.tex.?, &box);
        if (list) |l| {
            if (strip_areas.len > 0) {
                try r.drawBuilt(cur_im, l, strip_areas, false, true, false);
            }
        }
        const entry = r.resources.textures.getPtr(cur_handle).?;
        entry.revision +%= 1;
        return .{ .handle = cur_handle, .revision = entry.revision };
    }

    pub fn updateScrollLayerRing(
        r: *Renderer,
        width: u32,
        height: u32,
        list: ?*const DrawList,
        strip_areas: []const Scissor,
        full_seed: bool,
    ) !ScrollLayerRef {
        if (r.cb == null or width == 0 or height == 0) return error.InvalidCanvas;
        r.resources.scroll_idx = 0;
        if (!full_seed and strip_areas.len == 0) {
            const handle = r.resources.scroll_handles[0];
            if (handle != 0) {
                const entry = r.resources.textures.getPtr(handle).?;
                if (entry.image.width == width and entry.image.height == height) {
                    return .{ .handle = handle, .revision = entry.revision };
                }
            }
        }
        const handle = try r.resources.scrollSlot(0, width, height);
        const im = try r.resources.resolve(handle);
        if (full_seed) {
            try r.drawBuilt(im, list orelse return error.MissingList, &.{Scissor.full(im.width, im.height)}, true, false, false);
        } else if (strip_areas.len > 0) {
            try r.drawBuilt(im, list orelse return error.MissingList, strip_areas, false, true, false);
        }
        const entry = r.resources.textures.getPtr(handle).?;
        entry.revision +%= 1;
        return .{ .handle = handle, .revision = entry.revision };
    }

    fn dirty(r: *Renderer, boxes: []const Scissor, full: Scissor) ![]const Scissor {
        return common.disjoint(alloc, &r.fragments, &r.damage, boxes, full, &.{});
    }

    pub fn repairBackdrop(r: *Renderer, prefix: *const DrawList, boxes: []const Scissor) !void {
        if (r.cb == null) return error.NoFrame;
        const areas = try r.dirty(boxes, Scissor.full(prefix.width, prefix.height));
        try r.drawBuilt(&r.resources.backdrop_image, prefix, areas, false, true, false);
    }

    pub fn submitFrame(r: *Renderer, mode: u32, prefix: ?*const DrawList, suffix: ?*const DrawList, boxes: []const Scissor, present: bool) !void {
        return r.submit(mode, mode, prefix, suffix, boxes, present);
    }

    pub fn submitPartial(r: *Renderer, reported_mode: u32, scene: *const DrawList, boxes: []const Scissor, present: bool) !void {
        return r.submit(1, reported_mode, scene, null, boxes, present);
    }

    pub fn submitPartialDirect(r: *Renderer, reported_mode: u32, scene: *const DrawList, boxes: []const Scissor, present: bool, _: bool) !void {
        return r.submit(1, reported_mode, scene, null, boxes, present);
    }

    pub fn submitFrozen(r: *Renderer, reported_mode: u32, suffix: *const DrawList, areas: []const Scissor, entirely_valid: bool, present: bool, _: bool) !void {
        if (r.cb == null) return error.NoFrame;
        r.valid_backdrop = true;
        try r.submit(3, reported_mode, null, suffix, areas, present);
        r.valid_backdrop = entirely_valid;
    }

    fn presentDxgi(r: *Renderer, sc: *ComObj, areas: []const Scissor) !void {
        const dirty_rects = if (r.first_present or r.present_whole)
            null
        else
            try r.present_damage.prepare(areas, Scissor.full(r.target_storage.width, r.target_storage.height));
        if (dirty_rects != null and dirty_rects.?.len == 0) return;
        const backbuf = try d3d.swapchainGetBuffer(sc, 0, &d3d.IID_ID3D11Texture2D);
        defer d3d.release(backbuf);
        const surf = r.resources.surfaceImage();

        d3d.omSetRenderTargets(r.ctx, &.{});
        r.unbindPixelSRVs();

        const clamped = dirty_rects orelse {
            d3d.copyResource(r.ctx, backbuf, surf.tex.?);
            try d3d.swapchainPresent1(sc, 0, 0, &.{});
            r.first_present = false;
            r.present_whole = false;
            r.present_damage.reset();
            return;
        };

        // Catch up triple-buffered FLIP_SEQUENTIAL backbuffer (frame N-3) with frames
        // N-2 and N-1, skipping any rect already covered by current frame N's dirty rects.
        for (r.present_damage.history) |list| {
            for (list.items) |pr| {
                var covered = false;
                for (clamped) |cr| {
                    if (cr.left <= pr.left and cr.top <= pr.top and cr.right >= pr.right and cr.bottom >= pr.bottom) {
                        covered = true;
                        break;
                    }
                }
                if (!covered) {
                    const box = d3d.D3D11_BOX{ .left = @intCast(pr.left), .top = @intCast(pr.top), .front = 0, .right = @intCast(pr.right), .bottom = @intCast(pr.bottom), .back = 1 };
                    d3d.copySubresourceRegion(r.ctx, backbuf, box.left, box.top, surf.tex.?, &box);
                }
            }
        }
        for (clamped) |cr| {
            const box = d3d.D3D11_BOX{ .left = @intCast(cr.left), .top = @intCast(cr.top), .front = 0, .right = @intCast(cr.right), .bottom = @intCast(cr.bottom), .back = 1 };
            d3d.copySubresourceRegion(r.ctx, backbuf, box.left, box.top, surf.tex.?, &box);
        }

        try d3d.swapchainPresent1(sc, 0, 0, &.{
            .DirtyRectsCount = @intCast(clamped.len),
            .pDirtyRects = clamped.ptr,
            .pScrollRect = null,
            .pScrollOffset = null,
        });
        r.present_damage.advance();
        r.present_whole = false;
    }

    fn submit(r: *Renderer, mode: u32, reported_mode: u32, prefix: ?*const DrawList, suffix: ?*const DrawList, boxes: []const Scissor, present: bool) !void {
        r.present_deferred = false;
        if (r.cb == null) return error.NoFrame;
        errdefer if (r.cb != null) r.abandon();
        if (present and r.swapchain == null) return error.NoWindow;
        const w = r.target_storage.width;
        const h = r.target_storage.height;
        const full = [1]Scissor{Scissor.full(w, h)};
        const areas: []const Scissor = if (mode == 1 or mode == 3) try r.dirty(boxes, full[0]) else &full;
        const surface_image = r.resources.surfaceImage();
        const backdrop_image = &r.resources.backdrop_image;

        switch (mode) {
            0, 1 => {
                if (mode == 1 and !r.valid_surface) return error.MissingSurface;
                try r.drawBuilt(surface_image, prefix orelse return error.MissingList, areas, mode == 0, mode == 1, false);
                r.valid_backdrop = false;
            },
            2, 3 => {
                if (mode == 2) {
                    try r.resources.fit(backdrop_image, w, h, d3d.DXGI_FORMAT_B8G8R8A8_UNORM, d3d.D3D11_BIND_SHADER_RESOURCE | d3d.D3D11_BIND_RENDER_TARGET);
                    try r.drawBuilt(backdrop_image, prefix orelse return error.MissingList, areas, true, false, false);
                } else {
                    if (!r.valid_backdrop) return error.MissingBackdrop;
                    if (prefix) |list| try r.drawBuilt(backdrop_image, list, areas, false, true, false);
                }
                if (suffix != null and suffix.?.batch_count > 0) {
                    try r.drawBuilt(surface_image, suffix.?, areas, false, false, true);
                } else {
                    try r.copyBoxes(backdrop_image, surface_image, areas);
                }
                r.valid_backdrop = true;
            },
            else => return error.InvalidMode,
        }
        r.valid_surface = true;
        r.pending_count = 0;

        const ts = &r.timers[r.timer_slot];
        d3d.queryEnd(r.ctx, ts.end);
        d3d.queryEnd(r.ctx, ts.disjoint);
        ts.pending = true;
        r.measured = r.timer_slot;
        r.timer_slot ^= 1;

        if (present) {
            try r.presentDxgi(r.swapchain.?, areas);
        } else {
            d3d.flush(r.ctx);
            r.present_whole = true;
        }

        r.cb = null;
        r.target_storage.recording = false;
        r.queue_submissions +%= 1;
        r.submission_id +%= 1;
        r.current.mode = reported_mode;
        r.stats = r.current;
    }

    pub fn retryPresent(r: *Renderer) !bool {
        r.present_deferred = false;
        return true;
    }

    pub fn readback(r: *Renderer, out: []u8, stride: usize) !void {
        const w = r.target_storage.width;
        const h = r.target_storage.height;
        const row = @as(usize, w) * 4;
        if (r.cb != null or !r.valid_surface or stride < row or out.len < row or h - 1 > (out.len - row) / stride) return error.InvalidReadback;
        if (r.staging == null or r.staging_w != w or r.staging_h != h) {
            d3d.releaseOpt(&r.staging);
            r.staging = try d3d.createTexture2D(r.dev, &.{
                .Width = w,
                .Height = h,
                .Format = d3d.DXGI_FORMAT_B8G8R8A8_UNORM,
                .Usage = d3d.D3D11_USAGE_STAGING,
                .BindFlags = 0,
                .CPUAccessFlags = d3d.D3D11_CPU_ACCESS_READ,
            }, null);
            r.staging_w = w;
            r.staging_h = h;
        }
        d3d.omSetRenderTargets(r.ctx, &.{});
        r.unbindPixelSRVs();
        d3d.copyResource(r.ctx, r.staging.?, r.resources.surfaceImage().tex.?);
        var mapped: d3d.D3D11_MAPPED_SUBRESOURCE = undefined;
        try d3d.map(r.ctx, r.staging.?, 0, d3d.D3D11_MAP_READ, 0, &mapped);
        defer d3d.unmap(r.ctx, r.staging.?, 0);
        const src: [*]const u8 = @ptrCast(mapped.pData.?);
        for (0..h) |y| {
            @memcpy(out[y * stride ..][0..row], src[y * mapped.RowPitch ..][0..row]);
        }
    }
};

test "D3D11 keeps fragmented updates partial across three flip buffers" {
    const t = std.testing;
    const screen = Scissor.full(240, 240);
    var boxes: [8]Scissor = undefined;
    for (0..4) |i| {
        const pos: i32 = @intCast(36 + 48 * i);
        boxes[i] = .{ .left = 0, .top = pos, .right = 240, .bottom = pos + 4 };
        boxes[i + 4] = .{ .left = pos, .top = 0, .right = pos + 4, .bottom = 240 };
    }
    var fragments: std.ArrayList(Scissor) = .empty;
    defer fragments.deinit(t.allocator);
    var parts: std.ArrayList(Scissor) = .empty;
    defer parts.deinit(t.allocator);
    const areas = try common.disjoint(t.allocator, &fragments, &parts, &boxes, screen, &.{});
    try t.expect(areas.len > 16);
    var damage = PresentDamage{};
    defer damage.deinit();
    for ([_]usize{ areas.len, 1, 2, areas.len }, 0..) |count, frame| {
        const rects = (try damage.prepare(areas[0..count], screen)).?;
        try t.expectEqual(count, rects.len);
        for (rects, areas[0..count]) |actual, area| try t.expectEqual(d3dRect(area), actual);
        if (frame == 2) try t.expectEqual(areas.len, damage.history[1].items.len);
        damage.advance();
    }
    try t.expectEqual(0, (try damage.prepare(&.{}, screen)).?.len);
    try t.expect(try damage.prepare(&.{screen}, screen) == null);
    damage.reset();
    for (damage.history) |list| try t.expectEqual(0, list.items.len);
}

test "D3D11 releases stale blur outputs and allocates only the scratch passes in use" {
    const t = std.testing;
    const r = try Renderer.open(null, 64, 64, 1);
    defer r.close();
    const res = &r.resources;
    try res.begin(64, 64);
    const first = try res.blurOutput(64, 64);
    const second = try res.blurOutput(64, 64);
    const out = try res.resolve(first);
    var bk = std.mem.zeroes(Backdrop);
    bk.width = 64;
    bk.height = 64;
    bk.down.limit = .{ 63, 63 };
    bk.down.down = 1;
    bk.blur_h = bk.down;
    bk.blur_h.dir = .{ 1, 0 };
    bk.blur_h.sigma = 1;
    bk.blur_v = bk.blur_h;
    bk.blur_v.dir = .{ 0, 1 };
    const reg = SampleRegion.compute(&bk, null);
    d3d.clearRTV(r.ctx, res.surface_img.rtv.?, .{ 0, 0, 0, 1 });
    try r.readBackdropRegion(&res.surface_img, out, null, &bk, reg);
    try t.expect(res.blur_tmp[0].tex == null and res.blur_tmp[1].tex == null);
    bk.has_blur = 1;
    bk.blur_h.radius = 4;
    bk.blur_v.radius = 4;
    try r.readBackdropRegion(&res.surface_img, out, null, &bk, reg);
    try t.expect(res.blur_tmp[0].tex != null and res.blur_tmp[1].tex == null);
    bk.blur_v.radius = 3;
    try r.readBackdropRegion(&res.surface_img, out, null, &bk, reg);
    try t.expect(res.blur_tmp[1].tex != null);
    try res.begin(64, 64);
    try t.expectEqual(first, try res.blurOutput(64, 64));
    bk.blur_v.radius = 4;
    try r.readBackdropRegion(&res.surface_img, try res.resolve(first), null, &bk, reg);
    r.trimIdle(0, false);
    try t.expect(res.blur_tmp[0].tex != null and res.blur_tmp[1].tex == null);
    try t.expect(res.textures.contains(first) and !res.textures.contains(second));
    try t.expectEqual(1, res.blurred.items.len);
    try t.expectEqual(1, res.used);
    _ = try res.blurOutput(64, 64);
    r.trimIdle(0, true);
    try t.expect(!res.hasTransientMemory());
    try t.expectEqual(0, res.used);
}

test "first partial D3D11 upload keeps untouched rows transparent across staging bands" {
    const t = std.testing;
    const w = 512;
    const h = 261;
    const r = try Renderer.open(null, w, h, 1);
    defer r.close();
    try r.resources.begin(w, h);
    const color = [_]u8{ 17, 93, 155, 255 };
    const handle = try r.resources.uploadImage(0, w, h, 3, .{ .x = 20, .y = 128, .w = 1, .h = 1 }, &color, 4);
    const image = try r.resources.resolve(handle);
    d3d.copyResource(r.ctx, r.resources.surface_img.tex.?, image.tex.?);
    r.valid_surface = true;
    const pixels = try t.allocator.alloc(u8, w * h * 4);
    defer t.allocator.free(pixels);
    try r.readback(pixels, w * 4);
    const pos = (128 * w + 20) * 4;
    try t.expectEqualSlices(u8, &color, pixels[pos..][0..4]);
    try t.expect(std.mem.allEqual(u8, pixels[0..pos], 0));
    try t.expect(std.mem.allEqual(u8, pixels[pos + 4 ..], 0));

    r.reclaimBackground();
    try t.expect(r.staging == null and r.resources.surface_img.tex == null and !r.valid_surface);
    try r.resources.begin(w, h);
    d3d.copyResource(r.ctx, r.resources.surface_img.tex.?, (try r.resources.resolve(handle)).tex.?);
    r.valid_surface = true;
    @memset(pixels, 0);
    try r.readback(pixels, w * 4);
    try t.expectEqualSlices(u8, &color, pixels[pos..][0..4]);
}

test {
    _ = common;
}

test "D3D11 thread reveal uses specialized shaders and matches the general path" {
    const t = std.testing;
    const w = 128;
    const h = 48;
    const r = try Renderer.open(null, w, h, 1);
    defer r.close();
    var items = std.mem.zeroes([5]Instance);
    for (&items, 0..) |*item, idx| {
        item.rect = .{ 4 + 25 * @as(f32, @floatFromInt(idx)), 8, 20, 26 };
        item.transform0 = .{ 0.978, 0, 2.25, 1 };
        item.transform1 = .{ 0, 0.978, 3.5, 3 };
        item.params[3] = 0.76;
        item.color = .{ 0.12, 0.36, 0.68, 1 };
    }
    items[1].radii = @splat(5);
    items[1].border = .{ 0.4, 0.3, 0.1, 1 };
    items[1].uv = @splat(1);
    items[1].inner = @splat(4);
    items[2].params[0] = 2;
    items[2].uv = .{ 0, 0, 1, 1 };
    items[3].params = .{ 1, 0, 3, 0.76 };
    items[3].radii = @splat(4);
    items[4].params[0] = 4;
    items[4].uv = .{ 0, 0, 1, 1 };
    var batches = std.mem.zeroes([3]DrawBatch);
    for (&batches, [_]u32{ 0, 3, 4 }, [_]u32{ 1 | 2 | 4 | 16, 1 | 8, 1 | 64 }) |*batch, start, classes| {
        batch.start = start;
        batch.count = if (start == 0) 3 else 1;
        batch.classes = classes;
        batch.bounds = Scissor.full(w, h);
        batch.scissor = batch.bounds;
    }
    var list = std.mem.zeroes(DrawList);
    list.width = w;
    list.height = h;
    list.instances = @ptrCast(&items);
    list.instance_count = items.len;
    list.batches = &batches;
    list.batch_count = batches.len;
    try r.begin();
    const box = UploadRect{ .x = 0, .y = 0, .w = 1, .h = 1 };
    list.mask_atlas = try r.uploadImage(0, 1, 1, 0, box, &.{220}, 1);
    batches[2].image = try r.uploadImage(0, 1, 1, 2, box, &.{ 25, 99, 123, 255 }, 4);
    try r.submitFrame(0, &list, null, &.{}, false);
    try t.expect(r.shaders.pixels.get(.fragment) == null);
    var actual: [w * h * 4]u8 = undefined;
    try r.readback(&actual, w * 4);
    for (0..items.len) |idx| try t.expect(actual[(22 * w + 14 + 24 * idx) * 4 + 3] > 0);

    for (&batches) |*batch| batch.classes = 1;
    try r.begin();
    try r.submitFrame(0, &list, null, &.{}, false);
    try t.expect(r.shaders.pixels.get(.fragment) != null);
    var expected: [actual.len]u8 = undefined;
    try r.readback(&expected, w * 4);
    for (actual, expected) |a, b| try t.expect(@abs(@as(i16, a) - b) <= 1);
}

test "D3D11 glass refracts a stroke and preserves frost through the moving rim" {
    const r = try Renderer.open(null, 160, 80, 1);
    defer r.close();
    try @import("glass_test.zig").check(r);
}
