//! Private Metal images, stable UI handles and per-command-buffer upload pages.
const std = @import("std");
const m = @import("metal.zig");
const draw = @import("draw_types.zig");
const common = @import("renderer_common.zig");
const Obj = m.Obj;
const alloc = std.heap.c_allocator;

pub const Image = struct {
    tex: Obj = null,
    width: u32 = 0,
    height: u32 = 0,
    usage: usize = 0,

    pub fn deinit(im: *Image) void {
        m.objc_release(im.tex);
        im.* = .{};
    }
    pub fn fit(im: *Image, device: Obj, w: u32, h: u32) !void {
        return im.fitUsage(device, w, h, 5); // shaderRead | renderTarget
    }
    pub fn fitUsage(im: *Image, device: Obj, w: u32, h: u32, usage: usize) !void {
        if (im.tex != null and im.width == w and im.height == h and (im.usage & usage) == usage) return;
        const tex = try m.textureWithUsage(device, w, h, m.bgra, usage);
        im.deinit();
        im.* = .{ .tex = tex, .width = w, .height = h, .usage = usage };
    }
};

pub const Range = struct { buf: Obj, offset: usize, bytes: []u8 };
// Command buffers use retained references. When a page grows, earlier ranges
// remain valid until the command buffer that references them has completed.
pub const Page = struct {
    const steady_bytes = 2 << 20;
    buffer: Obj = null,
    capacity: usize = 0,
    used: usize = 0,
    pub fn deinit(p: *Page) void {
        m.objc_release(p.buffer);
        p.* = .{};
    }
    fn nextCapacity(previous: usize, need: usize) usize {
        const growth = @min(steady_bytes, previous *| 2);
        return std.mem.alignForward(usize, @max(need, growth, 64 * 1024), 256);
    }
    pub fn reserve(p: *Page, device: Obj, size: usize) !Range {
        const n = @max(16, size);
        if (n > p.capacity - p.used) {
            const capacity = nextCapacity(p.capacity, n);
            const buf = try m.buffer(device, capacity);
            p.deinit();
            p.buffer = buf;
            p.capacity = capacity;
        }
        const offset = p.used;
        p.used = std.mem.alignForward(usize, offset + n, 256);
        return .{ .buf = p.buffer, .offset = offset, .bytes = m.contents(p.buffer)[offset..][0..size] };
    }
    pub fn upload(p: *Page, device: Obj, data: []const u8) !Range {
        const range = try p.reserve(device, data.len);
        @memcpy(range.bytes, data);
        return range;
    }
};

const Kind = enum { upload, canvas, scroll, blur };
const Entry = struct {
    image: Image = .{},
    kind: Kind,
    id: u64 = 0,
    format: usize = m.bgra,
    revision: u64 = 0,
    last_frame: u64 = 0,
    clip_key: ?u64 = null,
};
pub const Resources = struct {
    device: Obj,
    dummy: Image = .{},
    canvas_image: Image = .{},
    frozen: Image = .{},
    scratch: [2]Image = @splat(.{}),
    scratch_frame: [2]u64 = @splat(0),
    textures: std.AutoHashMapUnmanaged(u64, Entry) = .empty,
    canvases: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    scroll: u64 = 0,
    frame: u64 = 0,
    next: u64 = 1,

    pub fn deinit(r: *Resources) void {
        var iter = r.textures.valueIterator();
        while (iter.next()) |e| e.image.deinit();
        r.textures.deinit(alloc);
        r.canvases.deinit(alloc);
        r.canvas_image.deinit();
        r.dummy.deinit();
        r.frozen.deinit();
        r.releaseScratch();
    }
    pub fn releaseScratch(r: *Resources) void {
        for (&r.scratch) |*im| im.deinit();
    }
    pub fn fitScratch(r: *Resources, index: u1, w: u32, h: u32) !void {
        // Only the first intermediate can be a compute shader output.
        try r.scratch[index].fitUsage(r.device, w, h, if (index == 0) 7 else 5);
        r.scratch_frame[index] = r.frame;
    }
    pub fn trim(r: *Resources, idle: u64, force: bool) void {
        // A fused blur can continue using the first image long after the
        // second, potentially much larger, fallback image was last needed.
        for (&r.scratch, r.scratch_frame) |*im, used| {
            if (im.tex != null and (force or r.frame -| used >= idle)) im.deinit();
        }
        const mask_age = common.maskAgeLimit(r, idle -| 1, 4);
        var stale: [64]u64 = undefined;
        while (true) {
            var count: usize = 0;
            var iter = r.textures.iterator();
            while (iter.next()) |item| {
                const t = item.value_ptr;
                if (t.kind == .upload) continue;
                const age = r.frame -| t.last_frame;
                if (age < idle and (t.clip_key == null or age <= mask_age)) continue;
                stale[count] = item.key_ptr.*;
                count += 1;
                if (count == stale.len) break;
            }
            for (stale[0..count]) |id| r.drop(id) catch unreachable;
            if (count < stale.len) break;
        }
    }
    pub fn transient(r: *const Resources) bool {
        if (r.frozen.tex != null or r.scratch[0].tex != null or r.scroll != 0 or r.canvases.count() != 0) return true;
        var it = r.textures.valueIterator();
        while (it.next()) |e| if (e.kind != .upload) return true;
        return false;
    }
    pub fn drop(r: *Resources, id: u64) !void {
        var kv = r.textures.fetchRemove(id) orelse return error.InvalidTexture;
        if (kv.value.kind == .canvas) _ = r.canvases.remove(kv.value.id);
        if (r.scroll == id) r.scroll = 0;
        kv.value.image.deinit();
    }
    pub fn resolve(r: *Resources, handle: u64) !Obj {
        if (handle == 0) return r.dummy.tex;
        const e = r.textures.getPtr(handle) orelse return error.InvalidTexture;
        e.last_frame = r.frame;
        return e.image.tex;
    }
    fn insert(r: *Resources, entry: Entry) !u64 {
        const id = r.next;
        try r.textures.put(alloc, id, entry);
        r.next += 1;
        return id;
    }
    pub fn target(r: *Resources, kind: Kind, id: u64, w: u32, h: u32) !u64 {
        const old = switch (kind) {
            .scroll => r.scroll,
            .canvas => r.canvases.get(id) orelse 0,
            .blur => blk: {
                // A blurred wallpaper may still be referenced by the view on
                // later frames. Only recycle a scratch output from a prior use.
                var it = r.textures.iterator();
                while (it.next()) |kv| if (kv.value_ptr.kind == .blur and kv.value_ptr.last_frame != r.frame) break :blk kv.key_ptr.*;
                break :blk @as(u64, 0);
            },
            .upload => unreachable,
        };
        const handle = if (old != 0) old else blk: {
            if (kind == .canvas) try r.canvases.ensureUnusedCapacity(alloc, 1);
            const fresh = try r.insert(.{ .kind = kind, .id = id });
            if (kind == .canvas) r.canvases.putAssumeCapacity(id, fresh);
            if (kind == .scroll) r.scroll = fresh;
            break :blk fresh;
        };
        const e = r.textures.getPtr(handle).?;
        try e.image.fit(r.device, w, h);
        e.last_frame = r.frame;
        e.clip_key = null;
        e.revision +%= 1;
        return handle;
    }
    pub fn targetExternalScroll(r: *Resources, tex: Obj, w: u32, h: u32) !u64 {
        const handle = if (r.scroll != 0) r.scroll else blk: {
            const fresh = try r.insert(.{ .kind = .scroll, .id = 0 });
            r.scroll = fresh;
            break :blk fresh;
        };
        const e = r.textures.getPtr(handle).?;
        if (e.image.tex != tex) {
            e.image.deinit();
            e.image = .{ .tex = m.objc_retain(tex), .width = w, .height = h, .usage = 5 };
        } else {
            e.image.width = w;
            e.image.height = h;
        }
        e.last_frame = r.frame;
        e.clip_key = null;
        e.revision +%= 1;
        return handle;
    }
    pub fn upload(r: *Resources, cb: Obj, page: *Page, old: u64, w: u32, h: u32, fmt: u32, box: draw.UploadRect, bytes: []const u8, stride: usize) !u64 {
        const formats = [_]usize{ m.r8, m.rg8, m.rgba, m.bgra };
        if (fmt >= formats.len or box.w == 0 or box.h == 0 or box.x > w or box.w > w - box.x or box.y > h or box.h > h - box.y) return error.InvalidUpload;
        const sizes = [_]usize{ 1, 2, 4, 4 };
        const row = @as(usize, box.w) * sizes[fmt];
        if (stride < row or bytes.len < row or box.h - 1 > (bytes.len - row) / stride) return error.ShortUpload;
        const handle = if (old != 0) old else blk: {
            // A new atlas often starts with a single glyph. Bilinear filtering
            // also reads its untouched padding, which must be transparent.
            const partial = box.w != w or box.h != h;
            const tex = try m.texture(r.device, w, h, formats[fmt], partial);
            errdefer m.objc_release(tex);
            if (partial) {
                const clear = try m.render(cb, tex, .clear, @splat(0));
                m.end(clear);
            }
            break :blk try r.insert(.{ .kind = .upload, .image = .{ .tex = tex, .width = w, .height = h }, .format = formats[fmt] });
        };
        errdefer if (old == 0) r.drop(handle) catch {};
        const e = r.textures.getPtr(handle) orelse return error.InvalidTexture;
        if (e.kind != .upload or e.format != formats[fmt] or e.image.width != w or e.image.height != h) return error.InvalidUpload;
        const pitch = std.mem.alignForward(usize, row, 256);
        // A single Retina screenshot must not enlarge both draw-list pages
        // for subsequent frames. Metal holds the staging buffer until the
        // encoded blit completes, just as it does when a page grows.
        const size = pitch * box.h;
        var staging: Page = .{};
        defer staging.deinit();
        const uploads = if (size > Page.steady_bytes) &staging else page;
        const src = try uploads.reserve(r.device, size);
        for (0..box.h) |i| @memcpy(src.bytes[i * pitch ..][0..row], bytes[i * stride ..][0..row]);
        const encoder = try m.blit(cb);
        defer m.end(encoder);
        m.send(void, encoder, "copyFromBuffer:sourceOffset:sourceBytesPerRow:sourceBytesPerImage:sourceSize:toTexture:destinationSlice:destinationLevel:destinationOrigin:", .{
            src.buf, src.offset, pitch, pitch * box.h, m.Size{ .width = box.w, .height = box.h }, e.image.tex, 0, 0, m.Origin{ .x = box.x, .y = box.y },
        });
        e.revision +%= 1;
        e.last_frame = r.frame;
        return handle;
    }
};

test "a large upload cannot double the next Metal draw page" {
    const large = 3840 * 2160 * 4;
    try std.testing.expectEqual(large, Page.nextCapacity(64 * 1024, large));
    try std.testing.expect(Page.nextCapacity(large, 512) <= Page.steady_bytes);
    try std.testing.expectEqual(256, Page.nextCapacity(0, 65537) - 65536);
}
