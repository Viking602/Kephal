//! Typed Objective-C sends for Metal and CAMetalLayer. All objects returned by
//! new/create/retain are owned; descriptor and encoder factories are borrowed.
const std = @import("std");
pub const Obj = ?*anyopaque;
pub extern "Metal" fn MTLCreateSystemDefaultDevice() Obj;
extern "objc" fn objc_getClass(name: [*:0]const u8) Obj;
extern "objc" fn sel_registerName(name: [*:0]const u8) *anyopaque;
extern "objc" fn objc_msgSend() void;
extern "objc" fn objc_autoreleasePoolPush() *anyopaque;
extern "objc" fn objc_autoreleasePoolPop(pool: *anyopaque) void;
pub extern "objc" fn objc_retain(object: Obj) Obj;
pub extern "objc" fn objc_release(object: Obj) void;

extern "CoreFoundation" fn CFNumberCreate(allocator: Obj, the_type: isize, value_ptr: *const anyopaque) Obj;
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
extern "CoreFoundation" const kCFTypeDictionaryKeyCallBacks: anyopaque;
extern "CoreFoundation" const kCFTypeDictionaryValueCallBacks: anyopaque;

extern "IOSurface" fn IOSurfaceCreate(properties: Obj) Obj;
extern "IOSurface" const kIOSurfaceWidth: Obj;
extern "IOSurface" const kIOSurfaceHeight: Obj;
extern "IOSurface" const kIOSurfaceBytesPerElement: Obj;
extern "IOSurface" const kIOSurfaceBytesPerRow: Obj;
extern "IOSurface" const kIOSurfacePixelFormat: Obj;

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
pub fn utf8(obj: Obj) []const u8 {
    const s = send(?[*:0]const u8, obj, "UTF8String", .{}) orelse return "";
    return std.mem.span(s);
}
pub fn string(str: [:0]const u8) Obj {
    return send(Obj, class("NSString"), "stringWithUTF8String:", .{str.ptr});
}
pub fn fail(err: Obj) void {
    if (err != null) std.log.err("Metal: {s}", .{utf8(get(err, "localizedDescription"))});
}
pub fn color0(desc: Obj) Obj {
    return send(Obj, get(desc, "colorAttachments"), "objectAtIndexedSubscript:", .{0});
}
pub const r8: usize = 10;
pub const rg8: usize = 30;
pub const rgba: usize = 70;
pub const bgra: usize = 80;
pub const Origin = extern struct { x: usize = 0, y: usize = 0, z: usize = 0 };
pub const Size = extern struct { width: usize, height: usize, depth: usize = 1 };
pub const Scissor = extern struct { x: usize, y: usize, width: usize, height: usize };
pub const Color = extern struct { r: f64, g: f64, b: f64, a: f64 };
pub const Load = enum(usize) { discard, load, clear };

pub fn texture(device: Obj, w: u32, h: u32, format: usize, target: bool) !Obj {
    return textureWithUsage(device, w, h, format, if (target) 5 else 1);
}
pub fn textureWithUsage(device: Obj, w: u32, h: u32, format: usize, usage: usize) !Obj {
    if (w == 0 or h == 0 or @max(w, h) > 16384) return error.InvalidExtent;
    const desc = send(Obj, class("MTLTextureDescriptor"), "texture2DDescriptorWithPixelFormat:width:height:mipmapped:", .{ format, @as(usize, w), @as(usize, h), false });
    send(void, desc, "setUsage:", .{usage});
    send(void, desc, "setStorageMode:", .{2}); // private
    return send(Obj, device, "newTextureWithDescriptor:", .{desc}) orelse error.MetalTexture;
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
pub fn ioSurfaceTexture(device: Obj, surface: Obj, w: u32, h: u32, usage: usize) !Obj {
    if (w == 0 or h == 0 or @max(w, h) > 16384) return error.InvalidExtent;
    const desc = send(Obj, class("MTLTextureDescriptor"), "texture2DDescriptorWithPixelFormat:width:height:mipmapped:", .{ bgra, @as(usize, w), @as(usize, h), false });
    send(void, desc, "setUsage:", .{usage});
    const mode: usize = if (send(bool, device, "hasUnifiedMemory", .{})) 0 else 1; // shared on Apple Silicon, managed on discrete
    send(void, desc, "setStorageMode:", .{mode});
    return send(Obj, device, "newTextureWithDescriptor:iosurface:plane:", .{ desc, surface, @as(usize, 0) }) orelse error.MetalTexture;
}
extern "c" fn clock_gettime_nsec_np(clock: std.c.clockid_t) u64;
pub const Status = enum(usize) { scheduled = 3, completed = 4, failed = 5 };

pub fn pending(cb: Obj) bool {
    return cb != null and send(usize, cb, "status", .{}) < @backingInt(Status.completed);
}

// Metal's synchronous waits have no deadline. Keep the common ready path to one status read.
pub fn waitFor(cb: Obj, target: Status) !void {
    if (cb == null) return;
    var status = send(usize, cb, "status", .{});
    if (status < @backingInt(target)) {
        const deadline = clock_gettime_nsec_np(.UPTIME_RAW) + 100 * std.time.ns_per_ms;
        var pause: isize = 20 * std.time.ns_per_us;
        while (status < @backingInt(target)) {
            if (clock_gettime_nsec_np(.UPTIME_RAW) >= deadline) return error.GpuTimeout;
            _ = std.c.nanosleep(&.{ .sec = 0, .nsec = pause }, null);
            pause = @min(pause * 2, std.time.ns_per_ms);
            status = send(usize, cb, "status", .{});
        }
    }
    if (status == @backingInt(Status.failed)) {
        fail(get(cb, "error"));
        return error.MetalSubmission;
    }
}
pub fn buffer(device: Obj, size: usize) !Obj {
    return send(Obj, device, "newBufferWithLength:options:", .{ size, 0 }) orelse error.MetalBuffer;
}
pub fn contents(buf: Obj) [*]u8 {
    return send([*]u8, buf, "contents", .{});
}
pub fn render(cb: Obj, target: Obj, load: Load, clear: [4]f32) !Obj {
    const desc = get(class("MTLRenderPassDescriptor"), "renderPassDescriptor");
    const a = color0(desc);
    send(void, a, "setTexture:", .{target});
    send(void, a, "setLoadAction:", .{@backingInt(load)});
    send(void, a, "setStoreAction:", .{1});
    if (load == .clear) send(void, a, "setClearColor:", .{Color{ .r = clear[0], .g = clear[1], .b = clear[2], .a = clear[3] }});
    return send(Obj, cb, "renderCommandEncoderWithDescriptor:", .{desc}) orelse error.MetalEncoder;
}
pub fn blit(cb: Obj) !Obj {
    return get(cb, "blitCommandEncoder") orelse error.MetalEncoder;
}
pub fn end(enc: Obj) void {
    send(void, enc, "endEncoding", .{});
}
pub fn wait(cb: Obj) !void {
    return waitFor(cb, .completed);
}
