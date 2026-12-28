//! macOS Core Animation, IOSurface, Core Graphics, Accelerate and GCD bindings.
const std = @import("std");

pub const Obj = ?*anyopaque;

extern "objc" fn objc_getClass(name: [*:0]const u8) Obj;
extern "objc" fn sel_registerName(name: [*:0]const u8) *anyopaque;
extern "objc" fn objc_msgSend() void;
extern "objc" fn objc_autoreleasePoolPush() *anyopaque;
extern "objc" fn objc_autoreleasePoolPop(pool: *anyopaque) void;
pub extern "objc" fn objc_retain(object: Obj) Obj;
pub extern "objc" fn objc_release(object: Obj) void;

extern "CoreFoundation" fn CFNumberCreate(allocator: Obj, the_type: isize, value_ptr: *const anyopaque) Obj;
extern "CoreFoundation" fn CFArrayCreate(
    allocator: Obj,
    values: ?[*]const Obj,
    num_values: isize,
    callbacks: *const anyopaque,
) Obj;
extern "CoreFoundation" fn CFDictionaryCreate(
    allocator: Obj,
    keys: [*]const Obj,
    values: [*]const Obj,
    num_values: isize,
    key_callbacks: *const anyopaque,
    value_callbacks: *const anyopaque,
) Obj;
pub extern "CoreFoundation" fn CFRelease(cf: Obj) void;
pub extern "CoreFoundation" fn CFRetain(cf: Obj) Obj;
extern "CoreFoundation" const kCFTypeArrayCallBacks: anyopaque;
extern "CoreFoundation" const kCFTypeDictionaryKeyCallBacks: anyopaque;
extern "CoreFoundation" const kCFTypeDictionaryValueCallBacks: anyopaque;

pub extern "CoreGraphics" fn CGColorCreateSRGB(red: f64, green: f64, blue: f64, alpha: f64) Obj;
pub extern "CoreGraphics" fn CGColorRelease(color: Obj) void;
pub extern "CoreGraphics" fn CGPathCreateMutable() Obj;
pub extern "CoreGraphics" fn CGPathCreateWithRoundedRect(rect: CGRect, corner_width: f64, corner_height: f64, transform: ?*const anyopaque) Obj;
pub extern "CoreGraphics" fn CGPathCreateWithEllipseInRect(rect: CGRect, transform: ?*const anyopaque) Obj;
pub extern "CoreGraphics" fn CGPathAddRect(path: Obj, m: ?*const anyopaque, rect: CGRect) void;
pub extern "CoreGraphics" fn CGPathAddPath(path1: Obj, m: ?*const anyopaque, path2: Obj) void;
pub extern "CoreGraphics" fn CGPathMoveToPoint(path: Obj, m: ?*const anyopaque, x: f64, y: f64) void;
pub extern "CoreGraphics" fn CGPathAddLineToPoint(path: Obj, m: ?*const anyopaque, x: f64, y: f64) void;
pub extern "CoreGraphics" fn CGPathAddArcToPoint(path: Obj, m: ?*const anyopaque, x1: f64, y1: f64, x2: f64, y2: f64, radius: f64) void;
pub extern "CoreGraphics" fn CGPathCloseSubpath(path: Obj) void;
pub extern "CoreGraphics" fn CGPathRelease(path: Obj) void;

extern "IOSurface" fn IOSurfaceCreate(properties: Obj) Obj;
pub extern "IOSurface" fn IOSurfaceLock(surface: Obj, options: u32, seed: ?*u32) c_int;
pub extern "IOSurface" fn IOSurfaceUnlock(surface: Obj, options: u32, seed: ?*u32) c_int;
pub extern "IOSurface" fn IOSurfaceGetBaseAddress(surface: Obj) ?*anyopaque;
pub extern "IOSurface" fn IOSurfaceGetBytesPerRow(surface: Obj) usize;
pub extern "IOSurface" fn IOSurfaceGetWidth(surface: Obj) usize;
pub extern "IOSurface" fn IOSurfaceGetHeight(surface: Obj) usize;
pub extern "IOSurface" fn IOSurfaceIsInUse(surface: Obj) bool;
pub extern "IOSurface" fn IOSurfaceIncrementUseCount(surface: Obj) void;
pub extern "IOSurface" fn IOSurfaceDecrementUseCount(surface: Obj) void;
pub extern "IOSurface" fn IOSurfaceSetPurgeable(surface: Obj, new_state: u32, old_state: ?*u32) c_int;
extern "IOSurface" const kIOSurfaceWidth: Obj;
extern "IOSurface" const kIOSurfaceHeight: Obj;
extern "IOSurface" const kIOSurfaceBytesPerElement: Obj;
extern "IOSurface" const kIOSurfaceBytesPerRow: Obj;
extern "IOSurface" const kIOSurfacePixelFormat: Obj;

pub extern "QuartzCore" const kCAFilterNearest: Obj;
pub extern "QuartzCore" const kCAFilterLinear: Obj;
pub extern "QuartzCore" const kCACornerCurveContinuous: Obj;
pub extern "QuartzCore" const kCACornerCurveCircular: Obj;
pub extern "QuartzCore" const kCAGradientLayerAxial: Obj;
pub extern "QuartzCore" const kCAGradientLayerRadial: Obj;
pub extern "QuartzCore" const kCAGradientLayerConic: Obj;
pub extern "QuartzCore" const kCAFillRuleEvenOdd: Obj;
pub extern "QuartzCore" const kCAFillRuleNonZero: Obj;

pub const kCALayerMinXMinYCorner: usize = 1 << 0;
pub const kCALayerMaxXMinYCorner: usize = 1 << 1;
pub const kCALayerMinXMaxYCorner: usize = 1 << 2;
pub const kCALayerMaxXMaxYCorner: usize = 1 << 3;
pub const kCALayerAllCorners: usize = 0xF;

pub extern "c" fn clock_gettime_nsec_np(clock: std.c.clockid_t) u64;
extern "c" fn dispatch_get_global_queue(identifier: isize, flags: usize) ?*anyopaque;
extern "c" fn dispatch_apply_f(
    iterations: usize,
    queue: ?*anyopaque,
    context: ?*anyopaque,
    work: *const fn (?*anyopaque, usize) callconv(.c) void,
) void;

pub const vImage_Buffer = extern struct {
    data: ?*anyopaque,
    height: usize,
    width: usize,
    rowBytes: usize,
};
pub const kvImageEdgeExtend: u32 = 8;
pub const kvImageGetTempBufferSize: u32 = 16;
pub const kvImageDoNotTile: u32 = 64;

pub extern "Accelerate" fn vImageTentConvolve_ARGB8888(
    src: *const vImage_Buffer,
    dest: *const vImage_Buffer,
    tempBuffer: ?*anyopaque,
    srcOffsetToROI_X: usize,
    srcOffsetToROI_Y: usize,
    kernel_height: u32,
    kernel_width: u32,
    backgroundColor: ?*const [4]u8,
    flags: u32,
) isize;

pub extern "Accelerate" fn vImageBoxConvolve_ARGB8888(
    src: *const vImage_Buffer,
    dest: *const vImage_Buffer,
    tempBuffer: ?*anyopaque,
    srcOffsetToROI_X: usize,
    srcOffsetToROI_Y: usize,
    kernel_height: u32,
    kernel_width: u32,
    backgroundColor: ?*const [4]u8,
    flags: u32,
) isize;

pub const kIOSurfacePurgeableNonVolatile: u32 = 0;
pub const kIOSurfacePurgeableVolatile: u32 = 1;
pub const kIOSurfacePurgeableEmpty: u32 = 2;

pub const CGPoint = extern struct { x: f64 = 0, y: f64 = 0 };
pub const CGSize = extern struct { width: f64 = 0, height: f64 = 0 };
pub const CGRect = extern struct { origin: CGPoint = .{}, size: CGSize = .{} };
pub const CATransform3D = extern struct {
    m11: f64 = 1,
    m12: f64 = 0,
    m13: f64 = 0,
    m14: f64 = 0,
    m21: f64 = 0,
    m22: f64 = 1,
    m23: f64 = 0,
    m24: f64 = 0,
    m31: f64 = 0,
    m32: f64 = 0,
    m33: f64 = 1,
    m34: f64 = 0,
    m41: f64 = 0,
    m42: f64 = 0,
    m43: f64 = 0,
    m44: f64 = 1,
};

pub const Transaction = struct {
    pub fn begin() void {
        const cls = class("CATransaction");
        send(void, cls, "begin", .{});
        send(void, cls, "setDisableActions:", .{true});
    }
    pub fn commit() void {
        send(void, class("CATransaction"), "commit", .{});
    }
    pub fn flush() void {
        send(void, class("CATransaction"), "flush", .{});
    }
};

pub const Pool = struct {
    token: *anyopaque,
    pub fn init() Pool {
        return .{ .token = objc_autoreleasePoolPush() };
    }
    pub fn deinit(p: Pool) void {
        objc_autoreleasePoolPop(p.token);
    }
};

// objc_msgSend is never called through a variadic prototype. Apple arm64
// passes structs and trailing Objective-C arguments differently from varargs.
pub inline fn send(comptime T: type, object: Obj, comptime name: [:0]const u8, args: anytype) T {
    const selector = struct {
        const value = name;
        var cached = std.atomic.Value(usize).init(0);
    };
    var sel = selector.cached.load(.monotonic);
    if (sel == 0) {
        sel = @intFromPtr(sel_registerName(selector.value.ptr));
        selector.cached.store(sel, .monotonic);
    }
    const types = comptime blk: {
        var fields: [args.len + 2]type = undefined;
        fields[0] = Obj;
        fields[1] = usize;
        for (0..args.len) |i| fields[i + 2] = switch (@TypeOf(args[i])) {
            comptime_int => usize,
            @TypeOf(null) => Obj,
            else => @TypeOf(args[i]),
        };
        break :blk fields;
    };
    const Fn = @Fn(&types, &@splat(.{}), T, .{ .@"callconv" = .c });
    const f: *const Fn = @ptrCast(&objc_msgSend);
    return @call(.auto, f, .{ object, sel } ++ args);
}

pub fn class(comptime name: [:0]const u8) Obj {
    return objc_getClass(name.ptr);
}
pub fn get(object: Obj, comptime key: [:0]const u8) Obj {
    return send(Obj, object, key, .{});
}
pub fn respondsTo(object: Obj, comptime selector: [:0]const u8) bool {
    return send(bool, object, "respondsToSelector:", .{sel_registerName(selector.ptr)});
}
pub fn string(str: [:0]const u8) Obj {
    return send(Obj, class("NSString"), "stringWithUTF8String:", .{str.ptr});
}

pub fn nowNs() u64 {
    return clock_gettime_nsec_np(.UPTIME_RAW);
}

/// Dispatch `iterations` independent jobs across Apple Silicon P-cores via libdispatch.
/// Avoids persistent worker stacks and runs inline for small counts.
pub fn dispatchParallel(iterations: usize, ctx: ?*anyopaque, work: *const fn (?*anyopaque, usize) callconv(.c) void) void {
    if (iterations == 0) return;
    if (iterations == 1) {
        work(ctx, 0);
        return;
    }
    const QOS_CLASS_USER_INTERACTIVE: isize = 0x21;
    const q = dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0);
    dispatch_apply_f(iterations, q, ctx, work);
}

pub fn createIoSurface(w: u32, h: u32) !Obj {
    if (w == 0 or h == 0 or @max(w, h) > 16384) return error.InvalidExtent;
    const k_sint32: isize = 3; // kCFNumberSInt32Type
    const iw: i32 = @intCast(w);
    const ih: i32 = @intCast(h);
    const bpe: i32 = 4;
    const bpr: i32 = @intCast(std.mem.alignForward(usize, @as(usize, w) * 4, 64));
    const fmt: i32 = 0x42475241; // 'BGRA'
    const n_w = CFNumberCreate(null, k_sint32, &iw) orelse return error.IoSurfaceCreate;
    defer CFRelease(n_w);
    const n_h = CFNumberCreate(null, k_sint32, &ih) orelse return error.IoSurfaceCreate;
    defer CFRelease(n_h);
    const n_bpe = CFNumberCreate(null, k_sint32, &bpe) orelse return error.IoSurfaceCreate;
    defer CFRelease(n_bpe);
    const n_bpr = CFNumberCreate(null, k_sint32, &bpr) orelse return error.IoSurfaceCreate;
    defer CFRelease(n_bpr);
    const n_fmt = CFNumberCreate(null, k_sint32, &fmt) orelse return error.IoSurfaceCreate;
    defer CFRelease(n_fmt);
    const keys = [_]Obj{ kIOSurfaceWidth, kIOSurfaceHeight, kIOSurfaceBytesPerElement, kIOSurfaceBytesPerRow, kIOSurfacePixelFormat };
    const vals = [_]Obj{ n_w, n_h, n_bpe, n_bpr, n_fmt };
    const dict = CFDictionaryCreate(null, &keys, &vals, keys.len, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks) orelse return error.IoSurfaceCreate;
    defer CFRelease(dict);
    return IOSurfaceCreate(dict) orelse error.IoSurfaceCreate;
}

/// Mark an offscreen / pooled IOSurface volatile so macOS excludes it from
/// `ri_phys_footprint` while keeping its physical pages warm until memory pressure.
/// NEVER call this on a surface currently displayed on screen.
pub fn setVolatile(surface: Obj) void {
    if (surface == null) return;
    var old: u32 = 0;
    _ = IOSurfaceSetPurgeable(surface, kIOSurfacePurgeableVolatile, &old);
}

/// Restore a volatile IOSurface to non-volatile before locking/displaying.
/// Returns `true` if its previous pixels are still intact, `false` if purged.
pub fn makeNonVolatile(surface: Obj) bool {
    if (surface == null) return false;
    var old: u32 = kIOSurfacePurgeableNonVolatile;
    if (IOSurfaceSetPurgeable(surface, kIOSurfacePurgeableNonVolatile, &old) != 0) return false;
    return old != kIOSurfacePurgeableEmpty;
}

/// Set a CALayer's solid sRGB backgroundColor without backing it with an IOSurface (0 B pixel RAM).
pub fn setLayerSolidColor(layer: Obj, bgra: [4]u8) void {
    if (layer == null) return;
    if (bgra[3] == 0) {
        send(void, layer, "setBackgroundColor:", .{@as(Obj, null)});
        send(void, layer, "setOpaque:", .{false});
        return;
    }
    const a: f64 = @as(f64, @floatFromInt(bgra[3])) / 255.0;
    // bgra is premultiplied BGRA8; CGColorCreateSRGB takes straight (unpremultiplied) sRGB.
    const r: f64 = if (bgra[3] == 255) @as(f64, @floatFromInt(bgra[2])) / 255.0 else @min(1.0, (@as(f64, @floatFromInt(bgra[2])) / 255.0) / a);
    const g: f64 = if (bgra[3] == 255) @as(f64, @floatFromInt(bgra[1])) / 255.0 else @min(1.0, (@as(f64, @floatFromInt(bgra[1])) / 255.0) / a);
    const b: f64 = if (bgra[3] == 255) @as(f64, @floatFromInt(bgra[0])) / 255.0 else @min(1.0, (@as(f64, @floatFromInt(bgra[0])) / 255.0) / a);
    const col = CGColorCreateSRGB(r, g, b, a);
    defer if (col != null) CGColorRelease(col);
    send(void, layer, "setBackgroundColor:", .{col});
    send(void, layer, "setOpaque:", .{bgra[3] == 255});
}

pub fn clearLayerSolidColor(layer: Obj) void {
    if (layer == null) return;
    send(void, layer, "setBackgroundColor:", .{@as(Obj, null)});
}

/// Create a retained `CGColorRef` from straight sRGB `[r, g, b, a]` (or null if transparent).
pub fn cgColorSRGB(rgba: [4]f32) Obj {
    if (rgba[3] <= 0.0001) return null;
    return CGColorCreateSRGB(
        std.math.clamp(@as(f64, rgba[0]), 0.0, 1.0),
        std.math.clamp(@as(f64, rgba[1]), 0.0, 1.0),
        std.math.clamp(@as(f64, rgba[2]), 0.0, 1.0),
        std.math.clamp(@as(f64, rgba[3]), 0.0, 1.0),
    );
}

pub fn cfArray(items: []const Obj) Obj {
    return CFArrayCreate(null, if (items.len > 0) items.ptr else null, @intCast(items.len), &kCFTypeArrayCallBacks);
}

pub fn nsNumberDouble(v: f64) Obj {
    return send(Obj, class("NSNumber"), "numberWithDouble:", .{v});
}

pub fn nsNumberBool(v: bool) Obj {
    return send(Obj, class("NSNumber"), "numberWithBool:", .{v});
}

/// Create a retained typed CoreAnimation layer (`CALayer`, `CAGradientLayer`, `CAShapeLayer`, `CABackdropLayer`).
pub fn makeTypedLayer(comptime cls_name: [:0]const u8) !Obj {
    const cls = class(cls_name) orelse return error.LayerCreationFailed;
    const layer = objc_retain(get(cls, "layer")) orelse return error.LayerCreationFailed;
    send(void, layer, "setAnchorPoint:", .{CGPoint{ .x = 0, .y = 0 }});
    send(void, layer, "setOpaque:", .{false});
    return layer;
}

/// A native lens owns its blur. Only plain backdrops and the compatibility
/// path need a separate Gaussian filter.
pub fn makeBackdropFilters(blur_pt: f64, saturate: f64, brightness: f64, lens: Obj) Obj {
    const filter_cls = class("CAFilter") orelse return null;
    var items: [3]Obj = undefined;
    var count: usize = 0;

    if (lens != null) {
        items[count] = lens;
        count += 1;
    } else if (blur_pt > 0.05) {
        const blur = send(Obj, filter_cls, "filterWithType:", .{string("gaussianBlur")});
        if (blur != null) {
            send(void, blur, "setValue:forKey:", .{ nsNumberDouble(blur_pt), string("inputRadius") });
            send(void, blur, "setValue:forKey:", .{ nsNumberBool(true), string("inputNormalizeEdges") });
            send(void, blur, "setValue:forKey:", .{ string("medium"), string("inputQuality") });
            items[count] = blur;
            count += 1;
        }
    }
    if (@abs(saturate - 1.0) > 0.005) {
        const sat = send(Obj, filter_cls, "filterWithType:", .{string("colorSaturate")});
        if (sat != null) {
            send(void, sat, "setValue:forKey:", .{ nsNumberDouble(std.math.clamp(saturate, 0.0, 2.5)), string("inputAmount") });
            items[count] = sat;
            count += 1;
        }
    }
    if (@abs(brightness) > 0.005) {
        const bri = send(Obj, filter_cls, "filterWithType:", .{string("colorBrightness")});
        if (bri != null) {
            send(void, bri, "setValue:forKey:", .{ nsNumberDouble(std.math.clamp(brightness, -0.5, 0.5)), string("inputAmount") });
            items[count] = bri;
            count += 1;
        }
    }
    if (count == 0) return null;
    return cfArray(items[0..count]);
}

/// Append a rectangle with arbitrary per-corner radii `[tl, tr, br, bl]` in flipped (top-left) coords to `path`.
pub fn addRoundedRectToPath(path: Obj, rect: CGRect, r_in: [4]f64) void {
    const x0 = rect.origin.x;
    const y0 = rect.origin.y;
    const w = @max(0.0, rect.size.width);
    const h = @max(0.0, rect.size.height);
    if (w <= 0.0 or h <= 0.0) return;
    const max_r = @min(w, h) * 0.5;
    const tl = std.math.clamp(r_in[0], 0.0, max_r);
    const tr = std.math.clamp(r_in[1], 0.0, max_r);
    const br = std.math.clamp(r_in[2], 0.0, max_r);
    const bl = std.math.clamp(r_in[3], 0.0, max_r);
    if (tl <= 0.01 and tr <= 0.01 and br <= 0.01 and bl <= 0.01) {
        CGPathAddRect(path, null, rect);
        return;
    }
    if (@abs(tl - tr) <= 0.01 and @abs(tl - br) <= 0.01 and @abs(tl - bl) <= 0.01) {
        const rr = CGPathCreateWithRoundedRect(rect, tl, tl, null);
        if (rr != null) {
            defer CGPathRelease(rr);
            CGPathAddPath(path, null, rr);
            return;
        }
    }
    const x1 = x0 + w;
    const y1 = y0 + h;
    CGPathMoveToPoint(path, null, x0 + tl, y0);
    CGPathAddLineToPoint(path, null, x1 - tr, y0);
    if (tr > 0.01) CGPathAddArcToPoint(path, null, x1, y0, x1, y0 + tr, tr);
    CGPathAddLineToPoint(path, null, x1, y1 - br);
    if (br > 0.01) CGPathAddArcToPoint(path, null, x1, y1, x1 - br, y1, br);
    CGPathAddLineToPoint(path, null, x0 + bl, y1);
    if (bl > 0.01) CGPathAddArcToPoint(path, null, x0, y1, x0, y1 - bl, bl);
    CGPathAddLineToPoint(path, null, x0, y0 + tl);
    if (tl > 0.01) CGPathAddArcToPoint(path, null, x0, y0, x0 + tl, y0, tl);
    CGPathCloseSubpath(path);
}

/// Create a retained `CGPathRef` for a rounded rectangle `[0..w, 0..h]` with per-corner radii `[tl, tr, br, bl]`.
pub fn createRoundedRectPath(rect: CGRect, r: [4]f64) Obj {
    const path = CGPathCreateMutable() orelse return null;
    addRoundedRectToPath(path, rect, r);
    return path;
}

/// Create a retained even-odd cutout `CGPathRef` (`outer` minus `cut` rounded rect).
pub fn createEvenOddCutoutPath(outer: CGRect, cut: CGRect, cut_r: [4]f64) Obj {
    const path = CGPathCreateMutable() orelse return null;
    CGPathAddRect(path, null, outer);
    addRoundedRectToPath(path, cut, cut_r);
    return path;
}

pub fn makeLayer(root: Obj, z_pos: f64) !Obj {
    const layer = objc_retain(get(class("CALayer"), "layer")) orelse return error.LayerCreationFailed;
    send(void, layer, "setAnchorPoint:", .{CGPoint{ .x = 0, .y = 0 }});
    send(void, layer, "setOpaque:", .{false});
    send(void, layer, "setHidden:", .{true});
    send(void, layer, "setZPosition:", .{z_pos});
    send(void, layer, "setContentsGravity:", .{string("resize")});
    send(void, root, "addSublayer:", .{layer});
    return layer;
}

pub fn removeLayer(layer: *Obj) void {
    if (layer.* != null) {
        send(void, layer.*, "setContents:", .{@as(Obj, null)});
        send(void, layer.*, "setBackgroundColor:", .{@as(Obj, null)});
        send(void, layer.*, "removeFromSuperlayer", .{});
        objc_release(layer.*);
        layer.* = null;
    }
}

pub fn layerScale(root: Obj) f64 {
    if (root == null) return 1.0;
    const s = send(f64, root, "contentsScale", .{});
    return if (s >= 0.5 and std.math.isFinite(s)) s else 1.0;
}

pub fn layerFlipped(root: Obj) bool {
    if (root == null) return true;
    return send(bool, root, "isGeometryFlipped", .{});
}

pub const Pixel = @Vector(4, u8);

pub const Image = struct {
    base: [*]Pixel,
    stride: usize, // in pixels (bytesPerRow / 4)
    w: u32,
    h: u32,
    first_row: usize = 0,

    pub inline fn row(im: Image, y: usize) []Pixel {
        return im.base[(y - im.first_row) * im.stride ..][0..im.w];
    }

    pub fn clear(im: Image, left: usize, top: usize, right: usize, bottom: usize, p: Pixel) void {
        for (top..bottom) |y| {
            @memset(im.row(y)[left..right], p);
        }
    }

    pub fn isSolid(im: Image) ?Pixel {
        if (im.w == 0 or im.h == 0) return null;
        const first = im.row(im.first_row)[0];
        const ref: u32 = @bitCast(first);
        const wide_ref: @Vector(4, u32) = @splat(ref);
        for (im.first_row..im.first_row + im.h) |y| {
            const line = im.row(y);
            const words: [*]const u32 = @ptrCast(line.ptr);
            var x: usize = 0;
            while (x + 4 <= line.len) : (x += 4) {
                const v: @Vector(4, u32) = words[x..][0..4].*;
                if (!@reduce(.And, v == wide_ref)) return null;
            }
            while (x < line.len) : (x += 1) {
                if (words[x] != ref) return null;
            }
        }
        return first;
    }
};

pub const Map = struct {
    surface: Obj,
    flags: u32,
    image: Image,

    pub fn lock(surface: Obj, read_only: bool) ?Map {
        const flags: u32 = @intFromBool(read_only);
        if (surface == null or IOSurfaceLock(surface, flags, null) != 0) return null;
        const address = IOSurfaceGetBaseAddress(surface) orelse {
            _ = IOSurfaceUnlock(surface, flags, null);
            return null;
        };
        return .{
            .surface = surface,
            .flags = flags,
            .image = .{
                .base = @ptrCast(@alignCast(address)),
                .stride = IOSurfaceGetBytesPerRow(surface) / 4,
                .w = @intCast(IOSurfaceGetWidth(surface)),
                .h = @intCast(IOSurfaceGetHeight(surface)),
            },
        };
    }

    pub fn unlock(map: Map) void {
        _ = IOSurfaceUnlock(map.surface, map.flags, null);
    }
};

/// Bounded pool of reusable IOSurfaces whose idle entries are immediately marked
/// `kIOSurfacePurgeableVolatile` (0 MiB in `ri_phys_footprint`) or released.
pub const SurfacePool = struct {
    const Entry = struct {
        surface: Obj = null,
        w: u32 = 0,
        h: u32 = 0,
        is_volatile: bool = false,
    };
    const cap = 256;
    entries: [cap]Entry = @splat(.{}),
    count: usize = 0,

    pub fn deinit(p: *SurfacePool) void {
        for (p.entries[0..p.count]) |e| if (e.surface != null) CFRelease(e.surface);
        p.count = 0;
    }

    /// Acquire a writable non-in-use IOSurface of exact size `(w, h)`.
    pub fn acquire(p: *SurfacePool, w: u32, h: u32) !Obj {
        var i: usize = 0;
        while (i < p.count) : (i += 1) {
            const e = p.entries[i];
            if (e.w == w and e.h == h and !IOSurfaceIsInUse(e.surface)) {
                p.count -= 1;
                p.entries[i] = p.entries[p.count];
                p.entries[p.count] = .{};
                if (e.is_volatile) _ = makeNonVolatile(e.surface);
                return e.surface;
            }
        }
        return try createIoSurface(w, h);
    }

    /// Return a retired IOSurface to the volatile pool (or release if full).
    pub fn recycle(p: *SurfacePool, surface: Obj, w: u32, h: u32) void {
        if (surface == null) return;
        // Never hold surfaces larger than 2 MiB in the tile/text pool; release immediately.
        if (@as(u64, w) * h > 512 * 1024) {
            CFRelease(surface);
            return;
        }
        // Only mark volatile if WindowServer is no longer reading it.
        const is_vol = !IOSurfaceIsInUse(surface);
        if (is_vol) setVolatile(surface);
        if (p.count < cap) {
            p.entries[p.count] = .{ .surface = surface, .w = w, .h = h, .is_volatile = is_vol };
            p.count += 1;
            return;
        }
        // Evict one entry not in use (or release the incoming one).
        for (&p.entries) |*e| {
            if (!IOSurfaceIsInUse(e.surface)) {
                CFRelease(e.surface);
                e.* = .{ .surface = surface, .w = w, .h = h, .is_volatile = is_vol };
                return;
            }
        }
        CFRelease(surface);
    }

    /// Mark any newly-retired surfaces volatile, and optionally release all idle ones.
    pub fn trim(p: *SurfacePool, release_all: bool) void {
        var i: usize = 0;
        while (i < p.count) {
            const e = &p.entries[i];
            // A purgeable entry has already been retired. Only acquisition
            // or an explicit trim needs to check it again.
            if ((!e.is_volatile or release_all) and !IOSurfaceIsInUse(e.surface)) {
                if (release_all) {
                    CFRelease(e.surface);
                    p.count -= 1;
                    p.entries[i] = p.entries[p.count];
                    p.entries[p.count] = .{};
                    continue;
                } else {
                    setVolatile(e.surface);
                    e.is_volatile = true;
                }
            }
            i += 1;
        }
    }
};

test "volatile surface pool reuses surfaces without leaking or keeping footprint" {
    const t = std.testing;
    const pool = Pool.init();
    defer pool.deinit();
    var sp = SurfacePool{};
    defer sp.deinit();
    const s1 = try sp.acquire(256, 256);
    {
        const map = Map.lock(s1, false) orelse return error.LockFailed;
        defer map.unlock();
        map.image.clear(0, 0, 256, 256, .{ 10, 20, 30, 255 });
        try t.expectEqual(Pixel{ 10, 20, 30, 255 }, map.image.isSolid().?);
    }
    sp.recycle(s1, 256, 256);
    try t.expectEqual(@as(usize, 1), sp.count);
    const s2 = try sp.acquire(256, 256);
    try t.expectEqual(s1, s2);
    try t.expectEqual(@as(usize, 0), sp.count);
    sp.recycle(s2, 256, 256);
    sp.trim(true);
    try t.expectEqual(@as(usize, 0), sp.count);
}
