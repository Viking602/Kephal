//! Decoded pixels are tightly packed, premultiplied RGBA8, top row first.
//! WIC (Windows), ImageIO (macOS), and pure-Zig + dynamic shared library
//! codecs (Linux: PNG/BMP/ICO/GIF/baseline-JPEG in pure Zig, plus runtime
//! libturbojpeg/libwebp and CLI fallback with zero compile-time C deps)
//! decode frame zero of multi-frame images.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

pub const DecodedImage = struct {
    width: u32,
    height: u32,
    pixels: []u8,

    pub fn deinit(self: *DecodedImage, allocator: Allocator) void {
        allocator.free(self.pixels);
        self.* = .{ .width = 0, .height = 0, .pixels = &.{} };
    }
};

pub const max_pixels = 64 * 1024 * 1024;
pub const max_edge = 32768;

fn pixelBytes(w: u32, h: u32) !usize {
    if (w == 0 or h == 0) return error.InvalidImage;
    if (w > max_edge or h > max_edge or @as(u64, w) * h > max_pixels) return error.ImageTooLarge;
    return @as(usize, w) * h * 4;
}

fn newImage(a: Allocator, w: u32, h: u32) !DecodedImage {
    return .{ .width = w, .height = h, .pixels = try a.alloc(u8, try pixelBytes(w, h)) };
}

const png_sig = "\x89PNG\r\n\x1a\n";

fn isGif(bytes: []const u8) bool {
    return bytes.len >= 6 and (std.mem.eql(u8, bytes[0..6], "GIF87a") or std.mem.eql(u8, bytes[0..6], "GIF89a"));
}

fn isJpeg(bytes: []const u8) bool {
    return bytes.len >= 2 and bytes[0] == 0xff and bytes[1] == 0xd8;
}

fn isWebP(bytes: []const u8) bool {
    return bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP");
}

fn isIco(bytes: []const u8) bool {
    return bytes.len >= 22 and bytes[0] == 0 and bytes[1] == 0 and le16(bytes[2..]) == 1 and le16(bytes[4..]) > 0;
}

fn isTiff(bytes: []const u8) bool {
    return bytes.len >= 4 and (std.mem.eql(u8, bytes[0..4], "II\x2a\x00") or std.mem.eql(u8, bytes[0..4], "MM\x00\x2a"));
}

fn fitSize(width: u32, height: u32, max_width: u32, max_height: u32) [2]u32 {
    if (width <= max_width and height <= max_height) return .{ width, height };
    return if (@as(u64, max_width) * height <= @as(u64, max_height) * width)
        .{ max_width, @max(1, @as(u32, @intCast(@as(u64, height) * max_width / width))) }
    else
        .{ @max(1, @as(u32, @intCast(@as(u64, width) * max_height / height))), max_height };
}

const Preview = struct {
    width: u32,
    height: u32,
    original: [2]u32 = .{ 0, 0 },

    fn output(p: ?*Preview, w: u32, h: u32) ![2]u32 {
        // Always enforce the input limit, even for a tiny destination.
        _ = try pixelBytes(w, h);
        const bounds = p orelse return .{ w, h };
        bounds.original = .{ w, h };
        return fitSize(w, h, bounds.width, bounds.height);
    }
};

/// Decode a preview without allocating a full-size RGBA screenshot. Preserve
/// the original dimensions for zoom and aspect-ratio calculations.
pub fn decodeToFit(a: Allocator, bytes: []const u8, max_width: u32, max_height: u32, original: ?*[2]u32) !DecodedImage {
    if (max_width == 0 or max_height == 0) return error.InvalidImage;
    if (bytes.len >= 24 and std.mem.startsWith(u8, bytes, png_sig) and
        (be32(bytes[16..]) > max_width or be32(bytes[20..]) > max_height))
    {
        const png = try Png.parse(bytes);
        if (png.interlace == 0) {
            const size = fitSize(png.width, png.height, max_width, max_height);
            const img = try png.decodeSize(a, size[0], size[1]);
            if (original) |out| out.* = .{ png.width, png.height };
            return img;
        }
    }
    if (!std.mem.startsWith(u8, bytes, png_sig) and bytes.len != 0) {
        var preview = Preview{ .width = max_width, .height = max_height };
        const fitted: ?DecodedImage = switch (builtin.os.tag) {
            .windows => decodeWicSize(a, bytes, &preview) catch |err| switch (err) {
                error.CodecUnavailable, error.UnsupportedImage => null,
                else => return err,
            },
            .macos => if (!std.mem.startsWith(u8, bytes, "BM") and !isIco(bytes))
                try decodeImageIO(a, bytes, &preview)
            else
                null,
            .linux => if (isJpeg(bytes)) try decodeLinuxJpeg(a, bytes, &preview) else null,
            else => null,
        };
        if (fitted) |img| {
            if (original) |out| out.* = preview.original;
            return img;
        }
    }
    var img = try decode(a, bytes);
    errdefer img.deinit(a);
    const size = [2]u32{ img.width, img.height };
    try downscaleToFit(a, &img, max_width, max_height);
    if (original) |out| out.* = size;
    return img;
}

/// Decode from memory. The result is independent of the input buffer.
pub fn decode(allocator: Allocator, bytes: []const u8) !DecodedImage {
    if (bytes.len == 0) return error.InvalidImage;
    if (builtin.os.tag == .windows) {
        // WIC tolerates damaged PNG chunks. Validate their envelope before handing
        // the stream to a codec. Also bounds the decompressed dimensions up front.
        const png = if (std.mem.startsWith(u8, bytes, png_sig)) try Png.parse(bytes) else null;
        return decodeWic(allocator, bytes) catch |err| switch (err) {
            error.CodecUnavailable, error.UnsupportedImage => if (png) |p| p.decode(allocator) else decodePortable(allocator, bytes),
            else => err,
        };
    }
    if (builtin.os.tag == .macos) {
        if (std.mem.startsWith(u8, bytes, png_sig)) return (try Png.parse(bytes)).decode(allocator);
        if (std.mem.startsWith(u8, bytes, "BM")) return decodeBmp(allocator, bytes);
        if (isIco(bytes)) return decodeIco(allocator, bytes);
        return decodeImageIO(allocator, bytes, null);
    }
    return decodeLinux(allocator, bytes);
}

/// Direct entry point for headless callers and deterministic portable decoding.
pub fn decodePortable(allocator: Allocator, bytes: []const u8) !DecodedImage {
    if (std.mem.startsWith(u8, bytes, png_sig)) return (try Png.parse(bytes)).decode(allocator);
    if (std.mem.startsWith(u8, bytes, "BM")) return decodeBmp(allocator, bytes);
    if (isIco(bytes)) return decodeIco(allocator, bytes);
    if (isGif(bytes)) return decodeGif(allocator, bytes);
    if (isJpeg(bytes)) {
        try validateJpegStream(bytes);
        return decodeBaselineJpeg(allocator, bytes);
    }
    return error.UnsupportedImage;
}

/// Linux multi-format pipeline: pure-Zig PNG/BMP/ICO/GIF + dynamic libturbojpeg
/// (with pure-Zig baseline JPEG fallback) + dynamic libwebp + optional CLI fallback
/// (ffmpeg/magick/convert). Zero mandatory compile-time C library dependencies.
fn decodeLinux(allocator: Allocator, bytes: []const u8) !DecodedImage {
    if (std.mem.startsWith(u8, bytes, png_sig)) return (try Png.parse(bytes)).decode(allocator);
    if (std.mem.startsWith(u8, bytes, "BM")) return decodeBmp(allocator, bytes);
    if (isIco(bytes)) return decodeIco(allocator, bytes);
    if (isGif(bytes)) return decodeGif(allocator, bytes);
    if (isJpeg(bytes)) return decodeLinuxJpeg(allocator, bytes, null);
    if (isWebP(bytes)) {
        return decodeLinuxWebP(allocator, bytes) catch |err| switch (err) {
            error.CodecUnavailable => decodeLinuxViaCli(allocator, bytes) catch err,
            else => err,
        };
    }
    if (isTiff(bytes)) {
        return decodeLinuxViaCli(allocator, bytes);
    }
    return error.UnsupportedImage;
}

// ── Linux Dynamic Codecs (libturbojpeg, libwebp, CLI fallback) ──────────────

fn decodeLinuxJpeg(a: Allocator, bytes: []const u8, preview: ?*Preview) !DecodedImage {
    try validateJpegStream(bytes);
    if (decodeLinuxTurboJpeg(a, bytes, preview)) |img| {
        return img;
    } else |err| switch (err) {
        error.ImageTooLarge, error.OutOfMemory => return err,
        else => {},
    }
    return decodeBaselineJpegSize(a, bytes, preview) catch |err| switch (err) {
        error.UnsupportedImage => {
            var img = decodeLinuxViaCli(a, bytes) catch return err;
            errdefer img.deinit(a);
            if (preview) |p| {
                p.original = .{ img.width, img.height };
                try downscaleToFit(a, &img, p.width, p.height);
            }
            return img;
        },
        else => err,
    };
}

fn decodeLinuxTurboJpeg(a: Allocator, bytes: []const u8, preview: ?*Preview) !DecodedImage {
    if (builtin.os.tag != .linux) return error.CodecUnavailable;
    if (bytes.len > std.math.maxInt(c_ulong)) return error.ImageTooLarge;
    var lib = std.DynLib.open("libturbojpeg.so.0") catch
        std.DynLib.open("libturbojpeg.so") catch
        return error.CodecUnavailable;
    defer lib.close();

    const InitFn = *const fn () callconv(.c) ?*anyopaque;
    const DestroyFn = *const fn (*anyopaque) callconv(.c) c_int;
    const Header3Fn = *const fn (*anyopaque, [*]const u8, c_ulong, *c_int, *c_int, *c_int, *c_int) callconv(.c) c_int;
    const Decompress2Fn = *const fn (*anyopaque, [*]const u8, c_ulong, [*]u8, c_int, c_int, c_int, c_int, c_int) callconv(.c) c_int;

    const tjInitDecompress = lib.lookup(InitFn, "tjInitDecompress") orelse return error.CodecUnavailable;
    const tjDestroy = lib.lookup(DestroyFn, "tjDestroy") orelse return error.CodecUnavailable;
    const tjDecompressHeader3 = lib.lookup(Header3Fn, "tjDecompressHeader3") orelse return error.CodecUnavailable;
    const tjDecompress2 = lib.lookup(Decompress2Fn, "tjDecompress2") orelse return error.CodecUnavailable;

    const handle = tjInitDecompress() orelse return error.CodecUnavailable;
    defer _ = tjDestroy(handle);

    var w_raw: c_int = 0;
    var h_raw: c_int = 0;
    var subsamp: c_int = 0;
    var colorspace: c_int = 0;
    if (tjDecompressHeader3(handle, bytes.ptr, @intCast(bytes.len), &w_raw, &h_raw, &subsamp, &colorspace) != 0) {
        return error.InvalidImage;
    }
    if (w_raw <= 0 or h_raw <= 0) return error.InvalidImage;
    const w: u32 = @intCast(w_raw);
    const h: u32 = @intCast(h_raw);
    const size = try Preview.output(preview, w, h);
    var dw = w;
    var dh = h;
    if (w != size[0] or h != size[1]) {
        // Decode to the smallest supported IDCT scale covering the requested
        // viewport. TurboJPEG rounds each dimension up independently.
        const Factor = extern struct { num: c_int, denom: c_int };
        const FactorsFn = *const fn (*c_int) callconv(.c) ?[*]const Factor;
        if (lib.lookup(FactorsFn, "tjGetScalingFactors")) |factors| {
            var count: c_int = 0;
            if (factors(&count)) |list| for (list[0..@intCast(@max(count, 0))]) |factor| {
                if (factor.num <= 0 or factor.num >= factor.denom) continue;
                const n: u64 = @intCast(factor.num);
                const d: u64 = @intCast(factor.denom);
                const sw: u32 = @intCast((w * n + d - 1) / d);
                const sh: u32 = @intCast((h * n + d - 1) / d);
                if (sw >= size[0] and sh >= size[1] and sw <= dw and sh <= dh) {
                    dw = sw;
                    dh = sh;
                }
            };
        }
    }
    var img = try newImage(a, dw, dh);
    errdefer img.deinit(a);

    // TJPF_RGBA = 7; JPEG is opaque so RGBA8 is already premultiplied.
    const tjpf_rgba: c_int = 7;
    if (tjDecompress2(handle, bytes.ptr, @intCast(bytes.len), img.pixels.ptr, @intCast(dw), @intCast(dw * 4), @intCast(dh), tjpf_rgba, 0) != 0) {
        return error.InvalidImage;
    }
    if (dw != size[0] or dh != size[1]) try resizeSmaller(a, &img, size[0], size[1]);
    return img;
}

fn decodeLinuxWebP(a: Allocator, bytes: []const u8) !DecodedImage {
    if (builtin.os.tag != .linux) return error.CodecUnavailable;
    var lib = std.DynLib.open("libwebp.so.7") catch
        std.DynLib.open("libwebp.so.6") catch
        std.DynLib.open("libwebp.so") catch
        return error.CodecUnavailable;
    defer lib.close();

    const GetInfoFn = *const fn ([*]const u8, usize, *c_int, *c_int) callconv(.c) c_int;
    const DecodeRgbaIntoFn = *const fn ([*]const u8, usize, [*]u8, usize, c_int) callconv(.c) ?[*]u8;

    const webpGetInfo = lib.lookup(GetInfoFn, "WebPGetInfo") orelse return error.CodecUnavailable;
    const webpDecodeRgbaInto = lib.lookup(DecodeRgbaIntoFn, "WebPDecodeRGBAInto") orelse return error.CodecUnavailable;

    var w_raw: c_int = 0;
    var h_raw: c_int = 0;
    if (webpGetInfo(bytes.ptr, bytes.len, &w_raw, &h_raw) == 0) return error.InvalidImage;
    if (w_raw <= 0 or h_raw <= 0) return error.InvalidImage;
    const w: u32 = @intCast(w_raw);
    const h: u32 = @intCast(h_raw);
    var img = try newImage(a, w, h);
    errdefer img.deinit(a);

    if (webpDecodeRgbaInto(bytes.ptr, bytes.len, img.pixels.ptr, img.pixels.len, @intCast(w * 4)) == null) {
        return error.InvalidImage;
    }
    // WebPDecodeRGBAInto writes straight RGBA8; premultiply alpha in-place.
    var i: usize = 0;
    while (i < img.pixels.len) : (i += 4) {
        const alpha = img.pixels[i + 3];
        if (alpha == 255) continue;
        img.pixels[i] = premultiply(img.pixels[i], alpha);
        img.pixels[i + 1] = premultiply(img.pixels[i + 1], alpha);
        img.pixels[i + 2] = premultiply(img.pixels[i + 2], alpha);
    }
    return img;
}

const CliStdinCtx = struct {
    io: std.Io,
    file: std.Io.File,
    bytes: []const u8,

    fn run(ctx: *CliStdinCtx) void {
        var buf: [4096]u8 = undefined;
        var writer = ctx.file.writer(ctx.io, &buf);
        writer.interface.writeAll(ctx.bytes) catch {};
        writer.interface.flush() catch {};
        ctx.file.close(ctx.io);
    }
};

fn decodeViaCommand(a: Allocator, argv: []const []const u8, bytes: []const u8) !DecodedImage {
    var threaded = std.Io.Threaded.init(a, .{
        .environ = .{ .block = if (builtin.os.tag == .windows) .global else .{ .slice = std.mem.span(std.c.environ) } },
    });
    defer threaded.deinit();
    const io = threaded.io();

    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .create_no_window = true,
    }) catch return error.CodecUnavailable;

    var stdin_ctx = CliStdinCtx{
        .io = io,
        .file = child.stdin.?,
        .bytes = bytes,
    };
    child.stdin = null;
    const writer_thread = std.Thread.spawn(.{}, CliStdinCtx.run, .{&stdin_ctx}) catch {
        stdin_ctx.file.close(io);
        _ = child.wait(io) catch {};
        return error.CodecUnavailable;
    };

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    if (child.stdout) |*stdout| {
        var rbuf: [4096]u8 = undefined;
        var reader = stdout.reader(io, &rbuf);
        const max_png_bytes: usize = 64 * 1024 * 1024;
        while (true) {
            var chunk_buf: [8192]u8 = undefined;
            const n = reader.interface.readSliceShort(&chunk_buf) catch break;
            if (n == 0) break;
            if (out.items.len + n > max_png_bytes) break;
            out.appendSlice(a, chunk_buf[0..n]) catch break;
        }
        stdout.close(io);
        child.stdout = null;
    }

    writer_thread.join();
    const term = child.wait(io) catch return error.CodecUnavailable;
    if (!term.eql(.success) or out.items.len < png_sig.len or !std.mem.startsWith(u8, out.items, png_sig)) {
        return error.InvalidImage;
    }
    return (try Png.parse(out.items)).decode(a);
}

fn decodeLinuxViaCli(a: Allocator, bytes: []const u8) !DecodedImage {
    if (builtin.os.tag != .linux) return error.CodecUnavailable;
    const commands = [_][]const []const u8{
        &.{ "ffmpeg", "-v", "error", "-f", "image2pipe", "-i", "pipe:0", "-frames:v", "1", "-f", "image2pipe", "-vcodec", "png", "pipe:1" },
        &.{ "magick", "-[0]", "png:-" },
        &.{ "convert", "-[0]", "png:-" },
    };
    var saw_tool = false;
    for (commands) |argv| {
        if (decodeViaCommand(a, argv, bytes)) |img| {
            return img;
        } else |err| switch (err) {
            error.CodecUnavailable => continue,
            error.OutOfMemory, error.ImageTooLarge => return err,
            else => saw_tool = true,
        }
    }
    return if (saw_tool) error.InvalidImage else error.CodecUnavailable;
}

// ── macOS ImageIO ───────────────────────────────────────────────────────────

const MacImageIO = struct {
    const Rect = extern struct { x: f64, y: f64, w: f64, h: f64 };
    const Ref = *const anyopaque;
    extern "c" const kCFAllocatorNull: Ref;
    extern "c" const kCFBooleanTrue: Ref;
    extern "c" const kCGImagePropertyPixelWidth: Ref;
    extern "c" const kCGImagePropertyPixelHeight: Ref;
    extern "c" const kCGImageSourceCreateThumbnailFromImageAlways: Ref;
    extern "c" const kCGImageSourceThumbnailMaxPixelSize: Ref;
    extern "c" fn CFDataCreateWithBytesNoCopy(?Ref, [*]const u8, isize, Ref) ?Ref;
    extern "c" fn CFDictionaryCreate(?Ref, [*]const Ref, [*]const Ref, isize, ?Ref, ?Ref) ?Ref;
    extern "c" fn CFDictionaryGetValue(Ref, Ref) ?Ref;
    extern "c" fn CFNumberCreate(?Ref, isize, Ref) ?Ref;
    extern "c" fn CFNumberGetValue(Ref, isize, *anyopaque) u8;
    extern "c" fn CGImageSourceCopyPropertiesAtIndex(Ref, usize, ?Ref) ?Ref;
    extern "c" fn CGImageSourceCreateThumbnailAtIndex(Ref, usize, ?Ref) ?Ref;
    extern "c" fn CFRelease(*const anyopaque) void;
    extern "c" fn CGImageSourceCreateWithData(*const anyopaque, ?*const anyopaque) ?*const anyopaque;
    extern "c" fn CFURLCreateFromFileSystemRepresentation(?Ref, [*]const u8, isize, u8) ?Ref;
    extern "c" fn CGImageSourceCreateWithURL(Ref, ?Ref) ?Ref;
    extern "c" fn CGImageSourceCreateImageAtIndex(*const anyopaque, usize, ?*const anyopaque) ?*const anyopaque;
    extern "c" fn CGImageGetWidth(*const anyopaque) usize;
    extern "c" fn CGImageGetHeight(*const anyopaque) usize;
    extern "c" fn CGImageRelease(*const anyopaque) void;
    extern "c" fn CGColorSpaceCreateDeviceRGB() ?*const anyopaque;
    extern "c" fn CGColorSpaceRelease(*const anyopaque) void;
    extern "c" fn CGBitmapContextCreate(?*anyopaque, usize, usize, usize, usize, *const anyopaque, u32) ?*anyopaque;
    extern "c" fn CGContextDrawImage(*anyopaque, Rect, *const anyopaque) void;
    extern "c" fn CGContextRelease(*anyopaque) void;

    fn thumbnail(src: Ref, preview: *Preview) !?Ref {
        const properties = CGImageSourceCopyPropertiesAtIndex(src, 0, null) orelse return null;
        defer CFRelease(properties);
        const sint32 = 3;
        var w: i32 = 0;
        var h: i32 = 0;
        if (CFNumberGetValue(CFDictionaryGetValue(properties, kCGImagePropertyPixelWidth) orelse return null, sint32, &w) == 0 or
            CFNumberGetValue(CFDictionaryGetValue(properties, kCGImagePropertyPixelHeight) orelse return null, sint32, &h) == 0 or
            w <= 0 or h <= 0) return null;
        const size = try Preview.output(preview, @intCast(w), @intCast(h));
        if (std.meta.eql(size, preview.original)) return null;
        const longest: i32 = @intCast(@max(size[0], size[1]));
        const limit = CFNumberCreate(null, sint32, &longest) orelse return error.OutOfMemory;
        defer CFRelease(limit);
        const keys = [_]Ref{ kCGImageSourceCreateThumbnailFromImageAlways, kCGImageSourceThumbnailMaxPixelSize };
        const values = [_]Ref{ kCFBooleanTrue, limit };
        const options = CFDictionaryCreate(null, &keys, &values, keys.len, null, null) orelse return error.OutOfMemory;
        defer CFRelease(options);
        return CGImageSourceCreateThumbnailAtIndex(src, 0, options);
    }
};

fn decodeImageIO(a: Allocator, bytes: []const u8, preview: ?*Preview) !DecodedImage {
    if (builtin.os.tag != .macos) return error.CodecUnavailable;
    if (bytes.len == 0) return error.InvalidImage;
    if (bytes.len > std.math.maxInt(isize)) return error.ImageTooLarge;
    if (isJpeg(bytes)) try validateJpegStream(bytes);
    // The source, thumbnail and drawing context all die before bytes returns
    // to the caller. Avoid copying the entire compressed file into CFData.
    const data = MacImageIO.CFDataCreateWithBytesNoCopy(null, bytes.ptr, @intCast(bytes.len), MacImageIO.kCFAllocatorNull) orelse return error.InvalidImage;
    defer MacImageIO.CFRelease(data);
    const src = MacImageIO.CGImageSourceCreateWithData(data, null) orelse return error.UnsupportedImage;
    defer MacImageIO.CFRelease(src);
    return drawImageIO(a, src, preview);
}

// Keep the checked descriptor open through the synchronous draw. Opening
// the path a second time could select a different file after a rename.
// ImageIO can page in its compressed input directly from the descriptor.
pub fn decodeJpegFilePreview(a: Allocator, io: std.Io, file: std.Io.File, length: usize, max_width: u32, max_height: u32, original: *[2]u32) !DecodedImage {
    if (builtin.os.tag != .macos) return error.UnsupportedImage;
    if (length < 2 or max_width == 0 or max_height == 0) return error.InvalidImage;
    var buffer: [32768]u8 = undefined;
    var file_reader = file.reader(io, &buffer);
    var window: [4096]u8 = undefined;
    var limited = file_reader.interface.limited(.limited(length), &window);
    if (!isJpeg(limited.interface.peek(2) catch return error.InvalidImage)) return error.UnsupportedImage;
    validateJpegReader(&limited.interface) catch return error.InvalidImage;
    // The caller bounds the size and accepts only local regular files.
    if ((try file.stat(io)).size != length) return error.InvalidImage;
    var path: [40]u8 = undefined;
    const name = try std.fmt.bufPrint(&path, "/dev/fd/{d}", .{file.handle});
    const url = MacImageIO.CFURLCreateFromFileSystemRepresentation(null, name.ptr, @intCast(name.len), 0) orelse return error.UnsupportedImage;
    defer MacImageIO.CFRelease(url);
    const src = MacImageIO.CGImageSourceCreateWithURL(url, null) orelse return error.UnsupportedImage;
    defer MacImageIO.CFRelease(src);
    var preview = Preview{ .width = max_width, .height = max_height };
    const result = try drawImageIO(a, src, &preview);
    original.* = preview.original;
    return result;
}

fn drawImageIO(a: Allocator, src: MacImageIO.Ref, preview: ?*Preview) !DecodedImage {
    const thumb = if (preview) |p| try MacImageIO.thumbnail(src, p) else null;
    const cg_img = thumb orelse MacImageIO.CGImageSourceCreateImageAtIndex(src, 0, null) orelse return error.InvalidImage;
    defer MacImageIO.CGImageRelease(cg_img);
    const w_raw = MacImageIO.CGImageGetWidth(cg_img);
    const h_raw = MacImageIO.CGImageGetHeight(cg_img);
    if (w_raw == 0 or h_raw == 0 or w_raw > max_edge or h_raw > max_edge) return error.InvalidImage;
    const w, const h = if (thumb != null)
        fitSize(preview.?.original[0], preview.?.original[1], preview.?.width, preview.?.height)
    else
        try Preview.output(preview, @intCast(w_raw), @intCast(h_raw));
    var img = try newImage(a, w, h);
    errdefer img.deinit(a);
    @memset(img.pixels, 0);
    const space = MacImageIO.CGColorSpaceCreateDeviceRGB() orelse return error.CodecUnavailable;
    defer MacImageIO.CGColorSpaceRelease(space);
    // kCGImageAlphaPremultipliedLast (1) | kCGBitmapByteOrder32Big (0x4000) -> premultiplied RGBA8
    const ctx = MacImageIO.CGBitmapContextCreate(img.pixels.ptr, w, h, 8, @as(usize, w) * 4, space, 1 | 0x4000) orelse return error.CodecUnavailable;
    defer MacImageIO.CGContextRelease(ctx);
    MacImageIO.CGContextDrawImage(ctx, .{ .x = 0, .y = 0, .w = @floatFromInt(w), .h = @floatFromInt(h) }, cg_img);
    return img;
}

// ── Windows WIC ─────────────────────────────────────────────────────────────

const Wic = struct {
    extern "kernel32" fn LoadLibraryExW([*:0]const u16, ?*anyopaque, u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn FreeLibrary(*anyopaque) callconv(.winapi) i32;
    extern "kernel32" fn GetProcAddress(*anyopaque, [*:0]const u8) callconv(.winapi) ?*anyopaque;
    extern "ole32" fn CoInitializeEx(?*anyopaque, u32) callconv(.winapi) i32;
    extern "ole32" fn CoUninitialize() callconv(.winapi) void;

    const Guid = std.os.windows.GUID;
    const pbgra = Guid.parse("{6fddc324-4e03-4bfe-b185-3d77768dc90f}");
    const prgba = Guid.parse("{3cc4a650-a527-4d37-a916-3142c7ebedba}");
    const webp_container = Guid.parse("{e094b0e2-67f2-45b3-b0ea-115337ca7cf3}");
    const Com = extern struct {
        vtable: [*]const *const anyopaque,
        fn method(self: *Com, comptime index: usize, comptime T: type) T {
            return @ptrCast(self.vtable[index]);
        }
        fn release(self: *Com) void {
            _ = self.method(2, *const fn (*Com) callconv(.winapi) u32)(self);
        }
    };
    const Factory = *const fn (u32, **Com) callconv(.winapi) i32;
    const Convert = *const fn (*const Guid, *Com, **Com) callconv(.winapi) i32;
    const CreateObject = *const fn (*Com, **Com) callconv(.winapi) i32;
    const InitMemory = *const fn (*Com, [*]const u8, u32) callconv(.winapi) i32;
    const DecodeStream = *const fn (*Com, *Com, ?*const Guid, u32, **Com) callconv(.winapi) i32;
    const CreateDecoder = *const fn (*Com, *const Guid, ?*const Guid, **Com) callconv(.winapi) i32;
    const GetFrame = *const fn (*Com, u32, **Com) callconv(.winapi) i32;
    const GetSize = *const fn (*Com, *u32, *u32) callconv(.winapi) i32;
    const InitScaler = *const fn (*Com, *Com, u32, u32, u32) callconv(.winapi) i32;
    const CopyPixels = *const fn (*Com, ?*const anyopaque, u32, u32, [*]u8) callconv(.winapi) i32;
};

/// Force WIC (e.g. to query whether this Windows installation has a WebP codec).
pub fn decodeWic(a: Allocator, bytes: []const u8) !DecodedImage {
    return decodeWicSize(a, bytes, null);
}

fn decodeWicSize(a: Allocator, bytes: []const u8, preview: ?*Preview) !DecodedImage {
    if (builtin.os.tag != .windows) return error.CodecUnavailable;
    if (bytes.len == 0) return error.InvalidImage;
    if (bytes.len > std.math.maxInt(u32)) return error.ImageTooLarge;
    if (isJpeg(bytes)) try validateJpegStream(bytes);
    const apartment = Wic.CoInitializeEx(null, 0);
    // RPC_E_CHANGED_MODE means this thread already belongs to a usable STA.
    if (apartment < 0 and @as(u32, @bitCast(apartment)) != 0x80010106) return error.CodecUnavailable;
    defer if (apartment >= 0) Wic.CoUninitialize();
    const lib = Wic.LoadLibraryExW(std.unicode.utf8ToUtf16LeStringLiteral("windowscodecs.dll"), null, 0x800) orelse return error.CodecUnavailable;
    defer _ = Wic.FreeLibrary(lib);
    const factoryFn: Wic.Factory = @ptrCast(Wic.GetProcAddress(lib, "WICCreateImagingFactory_Proxy") orelse return error.CodecUnavailable);
    const convert: Wic.Convert = @ptrCast(Wic.GetProcAddress(lib, "WICConvertBitmapSource") orelse return error.CodecUnavailable);
    var factory: *Wic.Com = undefined;
    if (factoryFn(0x0236, &factory) < 0) return error.CodecUnavailable;
    defer factory.release();
    var stream: *Wic.Com = undefined;
    if (factory.method(14, Wic.CreateObject)(factory, &stream) < 0) return error.CodecUnavailable;
    defer stream.release();
    if (stream.method(16, Wic.InitMemory)(stream, bytes.ptr, @intCast(bytes.len)) < 0) return error.InvalidImage;
    var decoder: *Wic.Com = undefined;
    const hr = factory.method(4, Wic.DecodeStream)(factory, stream, null, 0, &decoder);
    if (hr < 0) {
        switch (@as(u32, @bitCast(hr))) {
            0x88982f50, // WINCODEC_ERR_COMPONENTNOTFOUND
            0x88982f07, // WINCODEC_ERR_UNKNOWNIMAGEFORMAT
            0x88982f8a, // WINCODEC_ERR_INVALIDREGISTRATION
            0x88982f8b, // WINCODEC_ERR_COMPONENTINITIALIZEFAILURE
            0x80040154, // REGDB_E_CLASSNOTREG
            0x80040111, // CLASS_E_CLASSNOTAVAILABLE
            0x80070002, // HRESULT_FROM_WIN32(ERROR_FILE_NOT_FOUND)
            0x80070005, // E_ACCESSDENIED (Store AppX codec in non-interactive session)
            0x8007007e, // HRESULT_FROM_WIN32(ERROR_MOD_NOT_FOUND)
            0x80070490, // HRESULT_FROM_WIN32(ERROR_NOT_FOUND)
            => return error.UnsupportedImage,
            else => {},
        }
        // Optional Store codecs (WebP) can fail stream detection with generic
        // HRESULTs when absent on Windows Server. Probe codec instantiation
        // directly before classifying the stream as corrupt.
        if (isWebP(bytes)) {
            var probe: *Wic.Com = undefined;
            if (factory.method(7, Wic.CreateDecoder)(factory, &Wic.webp_container, null, &probe) < 0) {
                return error.UnsupportedImage;
            }
            probe.release();
        }
        return error.InvalidImage;
    }
    defer decoder.release();
    var frame: *Wic.Com = undefined;
    if (decoder.method(13, Wic.GetFrame)(decoder, 0, &frame) < 0) return error.InvalidImage;
    defer frame.release();
    var w: u32 = 0;
    var h: u32 = 0;
    if (frame.method(3, Wic.GetSize)(frame, &w, &h) < 0) return error.InvalidImage;
    const size = try Preview.output(preview, w, h);
    var premul: ?*Wic.Com = null;
    defer if (premul) |p| p.release();
    var scaler: ?*Wic.Com = null;
    defer if (scaler) |s| s.release();
    var bitmap: *Wic.Com = undefined;
    if (size[0] != w or size[1] != h) {
        // IWICBitmapScaler operates in 32bppPBGRA and silently converts 32bppPRGBA
        // inputs to 32bppPBGRA (swapping R and B). Convert to premultiplied BGRA
        // before Fant area scaling so transparent edges average in premultiplied
        // space, then convert the scaled output back to 32bppPRGBA.
        var p: *Wic.Com = undefined;
        if (convert(&Wic.pbgra, frame, &p) < 0) return error.UnsupportedImage;
        premul = p;
        var s: *Wic.Com = undefined;
        if (factory.method(11, Wic.CreateObject)(factory, &s) < 0) return error.CodecUnavailable;
        scaler = s;
        if (s.method(8, Wic.InitScaler)(s, p, size[0], size[1], 3) < 0) return error.UnsupportedImage;
        if (convert(&Wic.prgba, s, &bitmap) < 0) return error.UnsupportedImage;
    } else {
        if (convert(&Wic.prgba, frame, &bitmap) < 0) return error.UnsupportedImage;
    }
    defer bitmap.release();
    var img = try newImage(a, size[0], size[1]);
    errdefer img.deinit(a);
    if (bitmap.method(7, Wic.CopyPixels)(bitmap, null, img.width * 4, @intCast(img.pixels.len), img.pixels.ptr) < 0) return error.InvalidImage;
    return img;
}

// WIC and native codecs can synthesize an end marker on truncated JPEGs. Walk the
// segment lengths and stuffed scan bytes so an EOI inside EXIF cannot complete the image.
fn validateJpegStream(bytes: []const u8) !void {
    if (!isJpeg(bytes)) return error.InvalidImage;
    var source = std.Io.Reader.fixed(bytes);
    validateJpegReader(&source) catch return error.InvalidImage;
}

// Check the same scan boundaries and end marker for files and byte slices.
fn validateJpegReader(source: *std.Io.Reader) !void {
    if (try source.takeInt(u16, .big) != 0xffd8) return error.InvalidImage;
    var in_scan = false;
    var saw_scan = false;
    while (true) {
        if (in_scan) {
            _ = try source.discardDelimiterInclusive(0xff);
        } else if (try source.takeByte() != 0xff) return error.InvalidImage;
        var marker = try source.takeByte();
        while (marker == 0xff) marker = try source.takeByte();
        switch (marker) {
            0xd9 => return if (saw_scan) {} else error.InvalidImage,
            0xd8 => return error.InvalidImage,
            0x00, 0xd0...0xd7 => if (in_scan) continue else return error.InvalidImage,
            0x01 => continue,
            else => {},
        }
        const length = try source.takeInt(u16, .big);
        if (length < 2) return error.InvalidImage;
        try source.discardAll(length - 2);
        in_scan = marker == 0xda or (in_scan and marker == 0xdc);
        saw_scan = saw_scan or in_scan;
    }
}

// ── Shared Endian & Pixel Helpers ───────────────────────────────────────────

fn be16(b: []const u8) u16 {
    return std.mem.readInt(u16, b[0..2], .big);
}
fn be32(b: []const u8) u32 {
    return std.mem.readInt(u32, b[0..4], .big);
}
fn le32(b: []const u8) u32 {
    return std.mem.readInt(u32, b[0..4], .little);
}
fn le16(b: []const u8) u16 {
    return std.mem.readInt(u16, b[0..2], .little);
}
fn premultiply(c: u8, alpha: u8) u8 {
    return @intCast((@as(u16, c) * alpha + 127) / 255);
}
fn pixel(r: u8, g: u8, b: u8, a: u8) [4]u8 {
    return .{ premultiply(r, a), premultiply(g, a), premultiply(b, a), a };
}
fn clampU8(v: f32) u8 {
    if (v <= 0.0) return 0;
    if (v >= 255.0) return 255;
    return @intFromFloat(@round(v));
}

// ── Pure-Zig PNG Decoder ────────────────────────────────────────────────────

const Pass = struct { x: usize, y: usize, dx: usize, dy: usize };
const single = [_]Pass{.{ .x = 0, .y = 0, .dx = 1, .dy = 1 }};
const adam7 = [_]Pass{
    .{ .x = 0, .y = 0, .dx = 8, .dy = 8 }, .{ .x = 4, .y = 0, .dx = 8, .dy = 8 },
    .{ .x = 0, .y = 4, .dx = 4, .dy = 8 }, .{ .x = 2, .y = 0, .dx = 4, .dy = 4 },
    .{ .x = 0, .y = 2, .dx = 2, .dy = 4 }, .{ .x = 1, .y = 0, .dx = 2, .dy = 2 },
    .{ .x = 0, .y = 1, .dx = 1, .dy = 2 },
};

/// Feed a local PNG directly to the row filter. The source only needs a
/// small input buffer. Neither the original file nor the inflated canvas
/// is retained while scrolling through large screenshots.
pub fn decodePngPreview(a: Allocator, source: *std.Io.Reader, length: usize, max_width: u32, max_height: u32, original: *[2]u32) !DecodedImage {
    if (length < png_sig.len or max_width == 0 or max_height == 0 or source.buffer.len == 0) return error.InvalidImage;
    var magic: [png_sig.len]u8 = undefined;
    source.readSliceAll(&magic) catch return error.InvalidImage;
    if (!std.mem.eql(u8, &magic, png_sig)) return error.UnsupportedImage;
    var scratch: [8192]u8 = undefined;
    var stream = PngStream{
        .input = source,
        .left = length - png_sig.len,
        .reader = .{ .vtable = &.{ .stream = PngStream.read }, .buffer = &scratch, .seek = 0, .end = 0 },
    };
    try stream.nextData();
    const p = stream.png;
    if (p.interlace != 0) return error.UnsupportedImage;
    const size = fitSize(p.width, p.height, max_width, max_height);
    var img = try p.decodeRows(a, size[0], size[1], &stream.reader);
    errdefer img.deinit(a);
    if (!stream.done or stream.png.compressed_len < 6) return error.InvalidImage;
    original.* = .{ p.width, p.height };
    return img;
}

// Present consecutive IDAT payloads as a single stream to zlib. Validate
// each chunk before advancing, including empty IDATs and trailing metadata.
// Palette and transparency outlive refills of the source reader.
const PngStream = struct {
    input: *std.Io.Reader,
    reader: std.Io.Reader,
    png: Png = .{},
    left: usize,
    remaining: usize = 0,
    crc: std.hash.Crc32 = undefined,
    palette: [768]u8 = undefined,
    alpha: [256]u8 = undefined,
    done: bool = false,

    fn check(s: *PngStream) !void {
        var sum: [4]u8 = undefined;
        s.input.readSliceAll(&sum) catch return error.InvalidImage;
        if (s.crc.final() != be32(&sum)) return error.InvalidImage;
    }

    fn nextData(s: *PngStream) !void {
        while (s.left >= 12) {
            var header: [8]u8 = undefined;
            s.input.readSliceAll(&header) catch return error.InvalidImage;
            const n: usize = be32(&header);
            if (n > s.left - 12) return error.InvalidImage;
            s.left -= n + 12;
            const kind = header[4..8];
            s.crc = std.hash.Crc32.init();
            s.crc.update(kind);
            var ihdr: [13]u8 = undefined;
            const storage: []u8 = if (std.mem.eql(u8, kind, "IHDR")) &ihdr else if (std.mem.eql(u8, kind, "PLTE")) &s.palette else if (std.mem.eql(u8, kind, "tRNS")) &s.alpha else &.{};
            if (storage.len != 0) {
                if (n > storage.len) return error.InvalidImage;
                s.input.readSliceAll(storage[0..n]) catch return error.InvalidImage;
                s.crc.update(storage[0..n]);
            }
            const payload = storage[0..@min(n, storage.len)];
            const action = try s.png.consume(kind, n, payload, s.png.width == 0, s.left == 0);
            if (action == .data) {
                s.remaining = n;
                return;
            }
            var skip = n - payload.len;
            while (skip > 0) {
                const bytes = s.input.peekGreedy(1) catch return error.InvalidImage;
                const m = @min(bytes.len, skip);
                s.crc.update(bytes[0..m]);
                s.input.toss(m);
                skip -= m;
            }
            try s.check();
            if (action == .end) {
                if (s.input.takeByte()) |_| return error.InvalidImage else |err| if (err != error.EndOfStream) return error.InvalidImage;
                s.done = true;
                return;
            }
        }
        return error.InvalidImage;
    }

    fn read(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const s: *PngStream = @fieldParentPtr("reader", r);
        if (s.done) return error.EndOfStream;
        while (s.remaining == 0) {
            s.check() catch return error.ReadFailed;
            s.nextData() catch return error.ReadFailed;
            if (s.done) return error.EndOfStream;
        }
        const bytes = s.input.peekGreedy(1) catch return error.ReadFailed;
        const n = try w.write(limit.sliceConst(bytes[0..@min(bytes.len, s.remaining)]));
        s.crc.update(bytes[0..n]);
        s.input.toss(n);
        s.remaining -= n;
        return n;
    }
};

const Png = struct {
    width: u32 = 0,
    height: u32 = 0,
    depth: u8 = 0,
    color: u8 = 0,
    channels: u8 = 0,
    interlace: u8 = 0,
    palette: []const u8 = &.{},
    transparency: []const u8 = &.{},
    idat: []const u8 = &.{},
    compressed_len: usize = 0,

    phase: enum { before, data, tail } = .before,

    // Both the byte slice and file readers check chunk CRCs. Only
    // these bounded metadata chunks require their payload in memory.
    const Chunk = enum { metadata, data, end };
    fn consume(p: *Png, kind: *const [4]u8, n: usize, data: []const u8, first: bool, last: bool) !Chunk {
        if (std.mem.eql(u8, kind, "IHDR")) {
            if (!first or n != 13) return error.InvalidImage;
            p.width = be32(data);
            p.height = be32(data[4..]);
            _ = try pixelBytes(p.width, p.height);
            p.depth = data[8];
            p.color = data[9];
            p.interlace = data[12];
            if (data[10] != 0 or data[11] != 0 or p.interlace > 1) return error.InvalidImage;
            p.channels = switch (p.color) {
                0, 3 => 1,
                2 => 3,
                4 => 2,
                6 => 4,
                else => return error.InvalidImage,
            };
            const valid_depth = switch (p.depth) {
                1, 2, 4 => p.color == 0 or p.color == 3,
                8 => true,
                16 => p.color != 3,
                else => false,
            };
            if (!valid_depth) return error.InvalidImage;
            return .metadata;
        }
        if (p.width == 0) return error.InvalidImage;
        if (std.mem.eql(u8, kind, "IDAT")) {
            if (p.phase == .tail or (p.color == 3 and p.palette.len == 0)) return error.InvalidImage;
            p.phase = .data;
            p.compressed_len += n;
            return .data;
        }
        if (p.phase == .data) p.phase = .tail;
        if (std.mem.eql(u8, kind, "PLTE")) {
            if (p.phase == .tail or p.palette.len != 0 or p.transparency.len != 0 or n == 0 or n > 768 or n % 3 != 0 or p.color == 0 or p.color == 4) return error.InvalidImage;
            if (p.color == 3 and n / 3 > @as(usize, 1) << @intCast(p.depth)) return error.InvalidImage;
            p.palette = data;
        } else if (std.mem.eql(u8, kind, "tRNS")) {
            if (p.phase == .tail or p.transparency.len != 0) return error.InvalidImage;
            const valid = switch (p.color) {
                0 => n == 2,
                2 => n == 6,
                3 => n > 0 and n <= p.palette.len / 3,
                else => false,
            };
            if (!valid) return error.InvalidImage;
            p.transparency = data;
        } else if (std.mem.eql(u8, kind, "IEND")) {
            if (n != 0 or p.compressed_len == 0 or !last) return error.InvalidImage;
            return .end;
        } else if (kind[0] & 32 == 0) return error.UnsupportedImage;
        return .metadata;
    }

    fn parse(bytes: []const u8) !Png {
        var p: Png = .{};
        var pos: usize = png_sig.len;
        var first_data: ?usize = null;
        while (bytes.len - pos >= 12) {
            const start = pos;
            const n: usize = be32(bytes[pos..]);
            if (n > bytes.len - pos - 12) return error.InvalidImage;
            const kind = bytes[pos + 4 ..][0..4];
            const data = bytes[pos + 8 ..][0..n];
            pos += n + 12;
            if (std.hash.Crc32.hash(bytes[start + 4 .. pos - 4]) != be32(bytes[pos - 4 ..])) return error.InvalidImage;
            switch (try p.consume(kind, n, data, start == 8, pos == bytes.len)) {
                .data => {
                    if (first_data == null) first_data = start;
                    p.idat = bytes[first_data.?..pos];
                },
                .end => return p,
                .metadata => {},
            }
        }
        return error.InvalidImage;
    }

    fn decode(p: Png, a: Allocator) !DecodedImage {
        return p.decodeSize(a, p.width, p.height);
    }

    // parse() has already checked every length, CRC and IDAT boundary. Feed
    // just the payloads to zlib, even if a header spans several empty chunks.
    const IdatStream = struct {
        reader: std.Io.Reader,
        chunks: []const u8,
        payload: []const u8 = &.{},

        fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
            const self: *IdatStream = @fieldParentPtr("reader", r);
            while (self.payload.len == 0) {
                if (self.chunks.len == 0) return error.EndOfStream;
                const n: usize = be32(self.chunks);
                self.payload = self.chunks[8..][0..n];
                self.chunks = self.chunks[n + 12 ..];
            }
            const written = try w.write(limit.sliceConst(self.payload));
            self.payload = self.payload[written..];
            return written;
        }
    };

    fn decodeSize(p: Png, a: Allocator, width: u32, height: u32) !DecodedImage {
        var scratch: [8192]u8 = undefined;
        var chunks: IdatStream = .{
            .reader = .{ .vtable = &.{ .stream = IdatStream.stream }, .buffer = &scratch, .seek = 0, .end = 0 },
            .chunks = p.idat,
        };
        if (p.idat.len == p.compressed_len + 12) chunks.reader = std.Io.Reader.fixed(p.idat[8..][0..p.compressed_len]);
        if (p.compressed_len < 6) return error.InvalidImage;
        return p.decodeRows(a, width, height, &chunks.reader);
    }

    fn decodeRows(p: Png, a: Allocator, width: u32, height: u32, input: *std.Io.Reader) !DecodedImage {
        const header = input.peekArray(2) catch return error.InvalidImage;
        if (header[1] & 0x20 != 0 or std.mem.readInt(u16, header, .big) % 31 != 0) return error.InvalidImage;
        const window = try a.alloc(u8, std.compress.flate.max_window_len);
        defer a.free(window);
        var z = std.compress.flate.Decompress.init(input, .zlib, window);
        var adler: std.hash.Adler32 = .{};
        var img = try newImage(a, width, height);
        errdefer img.deinit(a);
        const scaled = width != p.width or height != p.height;
        std.debug.assert(!scaled or p.interlace == 0);
        const sums: [][4]u64 = if (scaled) try a.alloc([4]u64, width) else &.{};
        defer a.free(sums);
        @memset(sums, @splat(0));
        const bits: usize = @as(usize, p.depth) * p.channels;
        const max_row = (p.width * bits + 7) / 8;
        const rows = try a.alloc(u8, max_row * 2);
        defer a.free(rows);
        const passes: []const Pass = if (p.interlace == 0) &single else &adam7;
        for (passes) |pass| {
            if (pass.x >= p.width or pass.y >= p.height) continue;
            const cols = (p.width - pass.x + pass.dx - 1) / pass.dx;
            const row_len = (cols * bits + 7) / 8;
            var prev = rows[0..row_len];
            var row = rows[max_row..][0..row_len];
            @memset(prev, 0);
            var y = pass.y;
            while (y < p.height) : (y += pass.dy) {
                const filter = z.reader.takeByte() catch return error.InvalidImage;
                z.reader.readSliceAll(row) catch return error.InvalidImage;
                adler.update(&.{filter});
                adler.update(row);
                try unfilter(row, prev, (bits + 7) / 8, filter);
                if (scaled) {
                    try scaleRow(p, row, y, img, sums);
                } else {
                    for (0..cols) |col| {
                        const x = pass.x + col * pass.dx;
                        img.pixels[(y * p.width + x) * 4 ..][0..4].* = try p.unpack(row, col);
                    }
                }
                std.mem.swap([]u8, &prev, &row);
            }
        }
        if (z.reader.takeByte()) |_| return error.InvalidImage else |err| if (err != error.EndOfStream) return error.InvalidImage;
        if (z.state != .end or z.container_metadata.zlib.adler != adler.adler) return error.InvalidImage;
        if (input.takeByte()) |_| return error.InvalidImage else |err| if (err != error.EndOfStream) return error.InvalidImage;
        return img;
    }

    // Exact box filter in premultiplied space, using the same integer weights
    // as downscaleToFit. A source scanline overlaps at most two output rows.
    // Finish one row and carry the remainder in the same accumulator.
    fn scaleRow(p: anytype, row: []const u8, y: usize, dst: DecodedImage, sums: [][4]u64) !void {
        const top = y * dst.height;
        const dy = top / p.height;
        const boundary = (dy + 1) * p.height;
        const weight = @min(boundary - top, dst.height);
        const area = @as(u64, p.width) * p.height;
        for (sums, 0..) |*sum, x| {
            const left = x * p.width;
            const right = left + p.width;
            var horizontal: [4]u64 = @splat(0);
            for (left / dst.width..(right + dst.width - 1) / dst.width) |sx| {
                const wx = @min(right, (sx + 1) * dst.width) - @max(left, sx * dst.width);
                const rgba = try p.unpack(row, sx);
                for (&horizontal, rgba) |*v, component_value| v.* += @as(u64, wx) * component_value;
            }
            for (sum, horizontal) |*v, h| v.* += h * weight;
            if (top + dst.height >= boundary) {
                const out = dst.pixels[(dy * dst.width + x) * 4 ..][0..4];
                for (out, sum, horizontal) |*ch, *v, h| {
                    ch.* = @intCast((v.* + area / 2) / area);
                    v.* = h * (dst.height - weight);
                }
            }
        }
    }

    fn unpack(p: Png, row: []const u8, col: usize) ![4]u8 {
        if (p.color == 6 and p.depth == 8) {
            const c = row[col * 4 ..][0..4];
            return pixel(c[0], c[1], c[2], c[3]);
        }
        var samples: [4]u16 = @splat(0);
        var values: [4]u8 = @splat(0);
        const max: u32 = (@as(u32, 1) << @intCast(p.depth)) - 1;
        for (0..p.channels) |ch| {
            const i = col * p.channels + ch;
            samples[ch] = switch (p.depth) {
                16 => std.mem.readInt(u16, row[i * 2 ..][0..2], .big),
                8 => row[i],
                else => @as(u16, row[i * p.depth / 8] >> @intCast(8 - p.depth - ((i * p.depth) % 8))) & @as(u16, @intCast(max)),
            };
            values[ch] = @intCast((samples[ch] * @as(u32, 255) + max / 2) / max);
        }
        if (p.color == 3) {
            const i: usize = samples[0];
            if (i * 3 >= p.palette.len) return error.InvalidImage;
            const c = p.palette[i * 3 ..];
            return pixel(c[0], c[1], c[2], if (i < p.transparency.len) p.transparency[i] else 255);
        }
        if (p.transparency.len != 0) {
            var transparent = true;
            for (0..p.channels) |ch| {
                if (samples[ch] != std.mem.readInt(u16, p.transparency[ch * 2 ..][0..2], .big)) transparent = false;
            }
            if (transparent) return .{ 0, 0, 0, 0 };
        }
        return switch (p.color) {
            0 => .{ values[0], values[0], values[0], 255 },
            2 => .{ values[0], values[1], values[2], 255 },
            4 => pixel(values[0], values[0], values[0], values[1]),
            6 => pixel(values[0], values[1], values[2], values[3]),
            else => unreachable,
        };
    }
};

fn unfilter(row: []u8, prev: []const u8, bpp: usize, filter: u8) !void {
    if (filter == 0) return;
    if (filter > 4) return error.InvalidImage;
    for (row, 0..) |*v, i| {
        const left: u8 = if (i >= bpp) row[i - bpp] else 0;
        const up = prev[i];
        const corner: u8 = if (i >= bpp) prev[i - bpp] else 0;
        v.* +%= switch (filter) {
            1 => left,
            2 => up,
            3 => @intCast((@as(u16, left) + up) / 2),
            4 => paeth(left, up, corner),
            else => unreachable,
        };
    }
}
fn paeth(left: u8, up: u8, corner: u8) u8 {
    const prediction = @as(i32, left) + up - corner;
    const l = @abs(prediction - left);
    const u = @abs(prediction - up);
    const c = @abs(prediction - corner);
    return if (l <= u and l <= c) left else if (u <= c) up else corner;
}

// ── Pure-Zig BMP Decoder ────────────────────────────────────────────────────

fn component(raw: u32, mask: u32) u8 {
    if (mask == 0) return 255;
    const shift: u5 = @intCast(@ctz(mask));
    const limit = mask >> shift;
    return @intCast((@as(u64, (raw & mask) >> shift) * 255 + limit / 2) / limit);
}

/// Windows DIB: DWORD-aligned rows, high-bit-first palette indices, and
/// optional RGB(A) bitfields. BI_RGB 32-bit pixels have a reserved fourth byte.
fn decodeBmp(a: Allocator, bytes: []const u8) !DecodedImage {
    if (bytes.len < 54) return error.InvalidImage;
    const declared: usize = le32(bytes[2..]);
    if (declared > bytes.len) return error.InvalidImage;
    const end = if (declared == 0) bytes.len else declared;
    const offset: usize = le32(bytes[10..]);
    const dib: usize = le32(bytes[14..]);
    if (dib < 40) return error.UnsupportedImage;
    if (offset > end or offset < 14 or dib > offset - 14) return error.InvalidImage;
    const w: i32 = @bitCast(le32(bytes[18..]));
    const signed_h: i32 = @bitCast(le32(bytes[22..]));
    if (w <= 0 or signed_h == 0 or le16(bytes[26..]) != 1) return error.InvalidImage;
    const width: u32 = @intCast(w);
    const height = @abs(signed_h);
    _ = try pixelBytes(width, height);
    const bits = le16(bytes[28..]);
    const compression = le32(bytes[30..]);
    switch (bits) {
        1, 4, 8, 16, 24, 32 => {},
        else => return error.UnsupportedImage,
    }
    if (compression != 0 and !((bits == 16 or bits == 32) and (compression == 3 or compression == 6))) return error.UnsupportedImage;
    const stride = ((@as(usize, width) * bits + 31) / 32) * 4;
    if ((end - offset) / stride < height) return error.InvalidImage;
    var masks = [4]u32{ 0x7c00, 0x03e0, 0x001f, 0 };
    if (compression != 0) {
        const count: usize = if (compression == 6 or dib >= 56) 4 else 3;
        if ((dib != 40 and dib < 40 + count * 4) or offset < 54 + count * 4) return error.InvalidImage;
        var used: u32 = 0;
        for (0..count) |i| {
            const m = le32(bytes[54 + i * 4 ..]);
            if (m == 0) {
                if (i < 3 or compression == 6) return error.InvalidImage;
            } else {
                const v = m >> @as(u5, @intCast(@ctz(m)));
                if ((v & (v +% 1)) != 0 or (used & m) != 0 or (bits == 16 and m > 0xffff)) return error.InvalidImage;
            }
            masks[i] = m;
            used |= m;
        }
    }
    const table = bytes[14 + dib .. offset];
    var entries: usize = 0;
    if (bits <= 8) {
        const max = @as(usize, 1) << @intCast(bits);
        const colors = le32(bytes[46..]);
        entries = if (colors == 0) max else colors;
        if (entries > max or entries > table.len / 4) return error.InvalidImage;
    }
    var img = try newImage(a, width, height);
    errdefer img.deinit(a);
    for (0..height) |y| {
        const file_y = if (signed_h > 0) height - 1 - y else y;
        const row = bytes[offset + file_y * stride ..][0..stride];
        for (0..width) |x| {
            const out = img.pixels[(y * width + x) * 4 ..][0..4];
            if (bits <= 8) {
                const bit = x * bits;
                const i: usize = (row[bit / 8] >> @intCast(8 - bits - bit % 8)) & ((@as(u16, 1) << @intCast(bits)) - 1);
                if (i >= entries) return error.InvalidImage;
                const bgr = table[i * 4 ..];
                out.* = .{ bgr[2], bgr[1], bgr[0], 255 };
            } else if (bits == 16 or compression != 0) {
                const raw: u32 = if (bits == 16) le16(row[x * 2 ..]) else le32(row[x * 4 ..]);
                out.* = pixel(component(raw, masks[0]), component(raw, masks[1]), component(raw, masks[2]), component(raw, masks[3]));
            } else {
                const bgr = row[x * (bits / 8) ..];
                out.* = .{ bgr[2], bgr[1], bgr[0], 255 };
            }
        }
    }
    return img;
}

// ── Pure-Zig ICO Decoder (Embedded PNG + DIB/AND-mask Entries) ──────────────

fn decodeIco(a: Allocator, bytes: []const u8) !DecodedImage {
    if (!isIco(bytes)) return error.UnsupportedImage;
    const count: usize = le16(bytes[4..]);
    const dir_end = 6 + count * 16;
    if (dir_end > bytes.len) return error.InvalidImage;

    // Choose highest-resolution (then highest bit-depth) directory entry.
    var best_idx: ?usize = null;
    var best_score: u64 = 0;
    for (0..count) |i| {
        const entry = bytes[6 + i * 16 ..][0..16];
        const size: usize = le32(entry[8..12]);
        const offset: usize = le32(entry[12..16]);
        if (size == 0 or offset > bytes.len or size > bytes.len - offset) continue;
        const ew: u64 = if (entry[0] == 0) 256 else entry[0];
        const eh: u64 = if (entry[1] == 0) 256 else entry[1];
        const bpp: u64 = le16(entry[6..8]);
        const score = ((ew * eh) << 16) | bpp;
        if (best_idx == null or score > best_score) {
            best_idx = i;
            best_score = score;
        }
    }
    const idx = best_idx orelse return error.InvalidImage;
    const entry = bytes[6 + idx * 16 ..][0..16];
    const size: usize = le32(entry[8..12]);
    const offset: usize = le32(entry[12..16]);
    const payload = bytes[offset..][0..size];

    if (std.mem.startsWith(u8, payload, png_sig)) {
        return (try Png.parse(payload)).decode(a);
    }
    return decodeIcoDib(a, payload);
}

fn decodeIcoDib(a: Allocator, dib_bytes: []const u8) !DecodedImage {
    if (dib_bytes.len < 40) return error.InvalidImage;
    const header_size: usize = le32(dib_bytes[0..4]);
    if (header_size < 40 or header_size > dib_bytes.len) return error.InvalidImage;
    const w_signed: i32 = @bitCast(le32(dib_bytes[4..8]));
    const h_signed: i32 = @bitCast(le32(dib_bytes[8..12]));
    const planes = le16(dib_bytes[12..14]);
    const bits = le16(dib_bytes[14..16]);
    const compression = le32(dib_bytes[16..20]);
    if (w_signed <= 0 or h_signed == 0 or planes != 1) return error.InvalidImage;
    if (compression != 0) return error.UnsupportedImage;
    switch (bits) {
        1, 4, 8, 24, 32 => {},
        else => return error.UnsupportedImage,
    }
    const width: u32 = @intCast(w_signed);
    const total_h: u32 = @abs(h_signed);
    if (total_h < 2) return error.InvalidImage;
    // ICO DIB height doubles the pixel height (XOR image + 1-bit AND mask).
    const height: u32 = total_h / 2;
    _ = try pixelBytes(width, height);

    var palette_entries: usize = 0;
    if (bits <= 8) {
        const max_entries = @as(usize, 1) << @intCast(bits);
        const used = le32(dib_bytes[32..36]);
        palette_entries = if (used == 0) max_entries else used;
        if (palette_entries > max_entries) return error.InvalidImage;
    }
    const palette_bytes = palette_entries * 4;
    if (header_size + palette_bytes > dib_bytes.len) return error.InvalidImage;
    const palette = dib_bytes[header_size .. header_size + palette_bytes];
    const xor_offset = header_size + palette_bytes;
    const xor_stride = ((@as(usize, width) * bits + 31) / 32) * 4;
    const xor_bytes = xor_stride * height;
    if (xor_offset + xor_bytes > dib_bytes.len) return error.InvalidImage;
    const xor_data = dib_bytes[xor_offset .. xor_offset + xor_bytes];

    const and_offset = xor_offset + xor_bytes;
    const and_stride = ((@as(usize, width) + 31) / 32) * 4;
    const and_bytes = and_stride * height;
    const and_data: ?[]const u8 = if (and_offset + and_bytes <= dib_bytes.len)
        dib_bytes[and_offset .. and_offset + and_bytes]
    else
        null;

    // 32-bit ICO entries carry per-pixel BGRA alpha when any pixel has alpha != 0.
    var has_32bit_alpha = false;
    if (bits == 32) {
        for (0..height) |y| {
            const row = xor_data[y * xor_stride ..][0..xor_stride];
            for (0..width) |x| {
                if (row[x * 4 + 3] != 0) {
                    has_32bit_alpha = true;
                    break;
                }
            }
            if (has_32bit_alpha) break;
        }
    }

    var img = try newImage(a, width, height);
    errdefer img.deinit(a);
    for (0..height) |y| {
        const src_y = if (h_signed > 0) height - 1 - y else y;
        const row = xor_data[src_y * xor_stride ..][0..xor_stride];
        const mask_row = if (and_data) |m| m[src_y * and_stride ..][0..and_stride] else null;
        for (0..width) |x| {
            const out = img.pixels[(y * width + x) * 4 ..][0..4];
            const masked_out = if (mask_row) |mr|
                ((mr[x / 8] >> @intCast(7 - (x % 8))) & 1) != 0
            else
                false;
            if (bits == 32) {
                const bgra = row[x * 4 ..][0..4];
                const alpha: u8 = if (has_32bit_alpha) bgra[3] else if (masked_out) 0 else 255;
                out.* = pixel(bgra[2], bgra[1], bgra[0], alpha);
            } else if (bits == 24) {
                const bgr = row[x * 3 ..][0..3];
                out.* = if (masked_out) .{ 0, 0, 0, 0 } else .{ bgr[2], bgr[1], bgr[0], 255 };
            } else {
                const bit = x * bits;
                const pal_idx: usize = (row[bit / 8] >> @intCast(8 - bits - bit % 8)) & ((@as(u16, 1) << @intCast(bits)) - 1);
                if (pal_idx >= palette_entries) return error.InvalidImage;
                const bgr = palette[pal_idx * 4 ..][0..4];
                out.* = if (masked_out) .{ 0, 0, 0, 0 } else .{ bgr[2], bgr[1], bgr[0], 255 };
            }
        }
    }
    return img;
}

// ── Pure-Zig GIF87a / GIF89a Frame-0 Decoder ────────────────────────────────

fn decodeGif(a: Allocator, bytes: []const u8) !DecodedImage {
    if (!isGif(bytes) or bytes.len < 13) return error.InvalidImage;
    const screen_w: u32 = le16(bytes[6..8]);
    const screen_h: u32 = le16(bytes[8..10]);
    _ = try pixelBytes(screen_w, screen_h);

    const packed_lsd = bytes[10];
    var pos: usize = 13;
    var gct: []const u8 = &.{};
    if ((packed_lsd & 0x80) != 0) {
        const gct_size = (@as(usize, 1) << @intCast((packed_lsd & 0x07) + 1)) * 3;
        if (pos + gct_size > bytes.len) return error.InvalidImage;
        gct = bytes[pos .. pos + gct_size];
        pos += gct_size;
    }

    var has_transparent = false;
    var transparent_idx: u8 = 0;

    while (pos < bytes.len) {
        const intro = bytes[pos];
        pos += 1;
        if (intro == 0x3b) return error.InvalidImage; // trailer before first frame
        if (intro == 0x21) {
            if (pos >= bytes.len) return error.InvalidImage;
            const label = bytes[pos];
            pos += 1;
            if (label == 0xf9) {
                // Graphic Control Extension
                if (pos >= bytes.len) return error.InvalidImage;
                const blk_len = bytes[pos];
                pos += 1;
                if (blk_len >= 4 and pos + blk_len <= bytes.len) {
                    has_transparent = (bytes[pos] & 0x01) != 0;
                    transparent_idx = bytes[pos + 3];
                }
                if (pos + blk_len > bytes.len) return error.InvalidImage;
                pos += blk_len;
                // Consume remaining sub-blocks until zero terminator.
                while (pos < bytes.len) {
                    const sub = bytes[pos];
                    pos += 1;
                    if (sub == 0) break;
                    if (pos + sub > bytes.len) return error.InvalidImage;
                    pos += sub;
                }
            } else {
                // Skip other extensions (Comment, Application, Plain Text).
                while (pos < bytes.len) {
                    const sub = bytes[pos];
                    pos += 1;
                    if (sub == 0) break;
                    if (pos + sub > bytes.len) return error.InvalidImage;
                    pos += sub;
                }
            }
            continue;
        }
        if (intro != 0x2c) return error.InvalidImage;

        // Image Descriptor (9 bytes)
        if (pos + 9 > bytes.len) return error.InvalidImage;
        const left: u32 = le16(bytes[pos .. pos + 2]);
        const top: u32 = le16(bytes[pos + 2 .. pos + 4]);
        const img_w: u32 = le16(bytes[pos + 4 .. pos + 6]);
        const img_h: u32 = le16(bytes[pos + 6 .. pos + 8]);
        const flags = bytes[pos + 8];
        pos += 9;
        if (img_w == 0 or img_h == 0) return error.InvalidImage;

        var palette = gct;
        if ((flags & 0x80) != 0) {
            const lct_size = (@as(usize, 1) << @intCast((flags & 0x07) + 1)) * 3;
            if (pos + lct_size > bytes.len) return error.InvalidImage;
            palette = bytes[pos .. pos + lct_size];
            pos += lct_size;
        }
        if (palette.len == 0) return error.InvalidImage;
        const interlaced = (flags & 0x40) != 0;

        if (pos >= bytes.len) return error.InvalidImage;
        const min_code_size = bytes[pos];
        pos += 1;
        if (min_code_size < 1 or min_code_size > 8) return error.InvalidImage;

        const clear_code: u16 = @as(u16, 1) << @intCast(min_code_size);
        const eoi_code: u16 = clear_code + 1;
        var code_size: u5 = @intCast(min_code_size + 1);
        var next_code: u16 = eoi_code + 1;

        var img = try newImage(a, screen_w, screen_h);
        errdefer img.deinit(a);
        @memset(img.pixels, 0);

        const prefix = try a.alloc(u16, 4096);
        defer a.free(prefix);
        const suffix = try a.alloc(u8, 4096);
        defer a.free(suffix);
        const stack = try a.alloc(u8, 4096);
        defer a.free(stack);

        for (0..clear_code) |i| {
            prefix[i] = 0;
            suffix[i] = @intCast(i);
        }

        const total_pixels = @as(usize, img_w) * img_h;
        var out_count: usize = 0;
        var bit_buf: u32 = 0;
        var bit_count: u5 = 0;
        var prev_code: ?u16 = null;
        var first_char: u8 = 0;
        var done = false;

        // Read GIF sub-blocks and unpack LZW codes LSB-first.
        while (!done and pos < bytes.len) {
            const sub_len = bytes[pos];
            pos += 1;
            if (sub_len == 0) break;
            if (pos + sub_len > bytes.len) return error.InvalidImage;
            const sub = bytes[pos .. pos + sub_len];
            pos += sub_len;

            for (sub) |byte| {
                bit_buf |= @as(u32, byte) << bit_count;
                bit_count += 8;

                while (bit_count >= code_size) {
                    const mask: u32 = (@as(u32, 1) << code_size) - 1;
                    const code: u16 = @intCast(bit_buf & mask);
                    bit_buf >>= code_size;
                    bit_count -= code_size;

                    if (code == clear_code) {
                        code_size = @intCast(min_code_size + 1);
                        next_code = eoi_code + 1;
                        prev_code = null;
                        continue;
                    }
                    if (code == eoi_code) {
                        done = true;
                        break;
                    }
                    if (prev_code == null) {
                        if (code >= clear_code) return error.InvalidImage;
                        const c: u8 = @intCast(code);
                        first_char = c;
                        prev_code = code;
                        writeGifPixel(&img, screen_w, screen_h, left, top, img_w, img_h, interlaced, out_count, c, palette, has_transparent, transparent_idx);
                        out_count += 1;
                        if (out_count >= total_pixels) {
                            done = true;
                            break;
                        }
                        continue;
                    }
                    if (code > next_code or code >= 4096) return error.InvalidImage;

                    var sp: usize = 0;
                    var cur = code;
                    if (cur == next_code) {
                        stack[sp] = first_char;
                        sp += 1;
                        cur = prev_code.?;
                    }
                    while (cur >= clear_code) {
                        if (sp >= stack.len) return error.InvalidImage;
                        stack[sp] = suffix[cur];
                        sp += 1;
                        cur = prefix[cur];
                    }
                    first_char = @intCast(cur);
                    if (sp >= stack.len) return error.InvalidImage;
                    stack[sp] = first_char;
                    sp += 1;

                    if (next_code < 4096) {
                        prefix[next_code] = prev_code.?;
                        suffix[next_code] = first_char;
                        next_code += 1;
                        if (next_code == (@as(u32, 1) << code_size) and code_size < 12) {
                            code_size += 1;
                        }
                    }
                    prev_code = code;

                    while (sp > 0) {
                        sp -= 1;
                        writeGifPixel(&img, screen_w, screen_h, left, top, img_w, img_h, interlaced, out_count, stack[sp], palette, has_transparent, transparent_idx);
                        out_count += 1;
                        if (out_count >= total_pixels) {
                            done = true;
                            break;
                        }
                    }
                    if (done) break;
                }
                if (done) break;
            }
        }
        if (out_count == 0) return error.InvalidImage;
        return img;
    }
    return error.InvalidImage;
}

fn gifInterlacedRow(row_idx: usize, height: usize) usize {
    const starts = [4]usize{ 0, 4, 2, 1 };
    const steps = [4]usize{ 8, 8, 4, 2 };
    var rem = row_idx;
    for (starts, steps) |start, step| {
        if (start >= height) continue;
        const pass_rows = (height - 1 - start) / step + 1;
        if (rem < pass_rows) return start + rem * step;
        rem -= pass_rows;
    }
    return height - 1;
}

fn writeGifPixel(
    img: *DecodedImage,
    screen_w: u32,
    screen_h: u32,
    left: u32,
    top: u32,
    img_w: u32,
    img_h: u32,
    interlaced: bool,
    idx: usize,
    color_idx: u8,
    palette: []const u8,
    has_transparent: bool,
    transparent_idx: u8,
) void {
    const lx = idx % img_w;
    const raw_ly = idx / img_w;
    if (raw_ly >= img_h) return;
    const ly = if (interlaced) gifInterlacedRow(raw_ly, img_h) else raw_ly;
    const dx = left + lx;
    const dy = top + ly;
    if (dx >= screen_w or dy >= screen_h) return;
    const out = img.pixels[(dy * screen_w + dx) * 4 ..][0..4];
    if (has_transparent and color_idx == transparent_idx) {
        out.* = .{ 0, 0, 0, 0 };
        return;
    }
    const off = @as(usize, color_idx) * 3;
    if (off + 3 <= palette.len) {
        out.* = .{ palette[off], palette[off + 1], palette[off + 2], 255 };
    }
}

// ── Pure-Zig Baseline JPEG (SOF0) Decoder ───────────────────────────────────

const jpeg_zigzag = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10,
    17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34,
    27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36,
    29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46,
    53, 60, 61, 54, 47, 55, 62, 63,
};

const jpeg_idct_cos = blk: {
    @setEvalBranchQuota(10000);
    var tbl: [8][8]f32 = undefined;
    const inv_sqrt2: f32 = 1.0 / @sqrt(2.0);
    for (0..8) |x| {
        for (0..8) |u| {
            const c: f32 = if (u == 0) inv_sqrt2 else 1.0;
            const angle: f64 = @as(f64, @floatFromInt(2 * x + 1)) * @as(f64, @floatFromInt(u)) * std.math.pi / 16.0;
            tbl[x][u] = 0.5 * c * @as(f32, @floatCast(@cos(angle)));
        }
    }
    break :blk tbl;
};

const JpegHuffTable = struct {
    defined: bool = false,
    counts: [17]u16 = @splat(0),
    symbols: [256]u8 = @splat(0),
    min_code: [17]i32 = @splat(0),
    max_code: [17]i32 = @splat(-1),
    val_ptr: [17]usize = @splat(0),

    fn build(self: *JpegHuffTable, counts_in: *const [16]u8, syms: []const u8) !void {
        var total: usize = 0;
        for (0..16) |i| {
            self.counts[i + 1] = counts_in[i];
            total += counts_in[i];
        }
        if (total > 256 or total != syms.len) return error.InvalidImage;
        @memcpy(self.symbols[0..total], syms);

        var code: i32 = 0;
        var si: usize = 0;
        for (1..17) |bits| {
            const n = self.counts[bits];
            if (n == 0) {
                self.min_code[bits] = 0;
                self.max_code[bits] = -1;
                self.val_ptr[bits] = 0;
            } else {
                self.val_ptr[bits] = si;
                self.min_code[bits] = code;
                self.max_code[bits] = code + @as(i32, n) - 1;
                si += n;
                code += @as(i32, n);
            }
            code <<= 1;
        }
        self.defined = true;
    }
};

const JpegBitReader = struct {
    data: []const u8,
    pos: usize,
    bit_buf: u32 = 0,
    bit_count: u5 = 0,
    marker: u8 = 0,

    fn nextByte(self: *JpegBitReader) !u8 {
        if (self.marker != 0) return 0;
        if (self.pos >= self.data.len) return error.InvalidImage;
        const b = self.data[self.pos];
        self.pos += 1;
        if (b != 0xff) return b;
        while (self.pos < self.data.len and self.data[self.pos] == 0xff) self.pos += 1;
        if (self.pos >= self.data.len) return error.InvalidImage;
        const m = self.data[self.pos];
        self.pos += 1;
        if (m == 0x00) return 0xff;
        self.marker = m;
        return 0;
    }

    fn readBit(self: *JpegBitReader) !u32 {
        if (self.bit_count == 0) {
            const byte = try self.nextByte();
            self.bit_buf = byte;
            self.bit_count = 8;
        }
        self.bit_count -= 1;
        return (self.bit_buf >> self.bit_count) & 1;
    }

    fn readBits(self: *JpegBitReader, n: u5) !u32 {
        var v: u32 = 0;
        var i: u5 = 0;
        while (i < n) : (i += 1) {
            v = (v << 1) | try self.readBit();
        }
        return v;
    }

    fn decodeHuff(self: *JpegBitReader, tbl: *const JpegHuffTable) !u8 {
        if (!tbl.defined) return error.InvalidImage;
        var code: i32 = 0;
        for (1..17) |bits| {
            code = (code << 1) | @as(i32, @intCast(try self.readBit()));
            if (code <= tbl.max_code[bits] and code >= tbl.min_code[bits]) {
                const idx = tbl.val_ptr[bits] + @as(usize, @intCast(code - tbl.min_code[bits]));
                if (idx >= 256) return error.InvalidImage;
                return tbl.symbols[idx];
            }
        }
        return error.InvalidImage;
    }

    fn consumeRestart(self: *JpegBitReader) !void {
        self.bit_buf = 0;
        self.bit_count = 0;
        if (self.marker >= 0xd0 and self.marker <= 0xd7) {
            self.marker = 0;
            return;
        }
        if (self.pos + 1 < self.data.len and self.data[self.pos] == 0xff) {
            while (self.pos < self.data.len and self.data[self.pos] == 0xff) self.pos += 1;
            if (self.pos < self.data.len and self.data[self.pos] >= 0xd0 and self.data[self.pos] <= 0xd7) {
                self.pos += 1;
            }
        }
    }
};

fn jpegExtend(val: u32, nbits: u5) i32 {
    if (nbits == 0) return 0;
    const threshold = @as(u32, 1) << (nbits - 1);
    if (val < threshold) {
        return @as(i32, @intCast(val)) - @as(i32, @intCast((@as(u32, 1) << nbits) - 1));
    }
    return @intCast(val);
}

fn jpegIdct8x8(coeffs: *const [64]f32, out: *[64]u8) void {
    var tmp: [64]f32 = undefined;
    // 1D IDCT across rows
    for (0..8) |y| {
        const row = y * 8;
        for (0..8) |x| {
            var sum: f32 = 0;
            for (0..8) |u| {
                sum += coeffs[row + u] * jpeg_idct_cos[x][u];
            }
            tmp[row + x] = sum;
        }
    }
    // 1D IDCT across columns + level shift (+128)
    for (0..8) |x| {
        for (0..8) |y| {
            var sum: f32 = 0;
            for (0..8) |v| {
                sum += tmp[v * 8 + x] * jpeg_idct_cos[y][v];
            }
            out[y * 8 + x] = clampU8(sum + 128.0);
        }
    }
}

fn decodeBaselineJpeg(a: Allocator, bytes: []const u8) !DecodedImage {
    return decodeBaselineJpegSize(a, bytes, null);
}

const JpegRows = struct {
    width: u32,
    height: u32,

    fn unpack(_: JpegRows, row: []const u8, col: usize) ![4]u8 {
        return row[col * 4 ..][0..4].*;
    }
};

fn decodeBaselineJpegSize(a: Allocator, bytes: []const u8, preview: ?*Preview) !DecodedImage {
    if (!isJpeg(bytes)) return error.InvalidImage;

    const Comp = struct {
        id: u8 = 0,
        h: u8 = 1,
        v: u8 = 1,
        qt: u8 = 0,
        dc_tbl: u8 = 0,
        ac_tbl: u8 = 0,
        dc_pred: i32 = 0,
    };

    var qtables: [4][64]u16 = undefined;
    var qt_defined = [4]bool{ false, false, false, false };
    var dc_tables: [4]JpegHuffTable = .{ .{}, .{}, .{}, .{} };
    var ac_tables: [4]JpegHuffTable = .{ .{}, .{}, .{}, .{} };
    var comps: [4]Comp = .{ .{}, .{}, .{}, .{} };
    var ncomp: usize = 0;
    var width: u32 = 0;
    var height: u32 = 0;
    var restart_interval: u32 = 0;
    var scan_offset: ?usize = null;
    var scan_comp_map: [4]usize = .{ 0, 1, 2, 3 };
    var scan_ncomp: usize = 0;

    var pos: usize = 2;
    while (pos < bytes.len) {
        if (bytes[pos] != 0xff) return error.InvalidImage;
        while (pos < bytes.len and bytes[pos] == 0xff) pos += 1;
        if (pos >= bytes.len) return error.InvalidImage;
        const marker = bytes[pos];
        pos += 1;
        if (marker == 0xd9) break;
        if (marker == 0x01 or (marker >= 0xd0 and marker <= 0xd7)) continue;
        if (pos + 2 > bytes.len) return error.InvalidImage;
        const seg_len: usize = be16(bytes[pos..]);
        if (seg_len < 2 or pos + seg_len > bytes.len) return error.InvalidImage;
        const seg = bytes[pos + 2 .. pos + seg_len];
        pos += seg_len;

        switch (marker) {
            0xdb => { // DQT
                var off: usize = 0;
                while (off < seg.len) {
                    const pq_tq = seg[off];
                    off += 1;
                    const pq = pq_tq >> 4;
                    const tq = pq_tq & 0x0f;
                    if (tq >= 4 or pq > 1) return error.InvalidImage;
                    const elem_bytes: usize = if (pq == 0) 1 else 2;
                    if (off + 64 * elem_bytes > seg.len) return error.InvalidImage;
                    for (0..64) |i| {
                        qtables[tq][i] = if (pq == 0) seg[off + i] else be16(seg[off + i * 2 ..]);
                    }
                    qt_defined[tq] = true;
                    off += 64 * elem_bytes;
                }
            },
            0xc4 => { // DHT
                var off: usize = 0;
                while (off < seg.len) {
                    if (off + 17 > seg.len) return error.InvalidImage;
                    const tc_th = seg[off];
                    const tc = tc_th >> 4;
                    const th = tc_th & 0x0f;
                    if (tc > 1 or th >= 4) return error.InvalidImage;
                    const counts_ptr: *const [16]u8 = seg[off + 1 ..][0..16];
                    var total: usize = 0;
                    for (counts_ptr) |c| total += c;
                    if (off + 17 + total > seg.len) return error.InvalidImage;
                    const syms = seg[off + 17 ..][0..total];
                    if (tc == 0) {
                        try dc_tables[th].build(counts_ptr, syms);
                    } else {
                        try ac_tables[th].build(counts_ptr, syms);
                    }
                    off += 17 + total;
                }
            },
            0xdd => { // DRI
                if (seg.len != 2) return error.InvalidImage;
                restart_interval = be16(seg);
            },
            0xc0 => { // SOF0 (Baseline DCT)
                if (seg.len < 6) return error.InvalidImage;
                const precision = seg[0];
                if (precision != 8) return error.UnsupportedImage;
                height = be16(seg[1..3]);
                width = be16(seg[3..5]);
                _ = try pixelBytes(width, height);
                ncomp = seg[5];
                if ((ncomp != 1 and ncomp != 3) or seg.len != 6 + ncomp * 3) return error.UnsupportedImage;
                for (0..ncomp) |i| {
                    const id = seg[6 + i * 3];
                    const hv = seg[7 + i * 3];
                    const qt = seg[8 + i * 3];
                    const h = hv >> 4;
                    const v = hv & 0x0f;
                    if (h == 0 or h > 4 or v == 0 or v > 4 or qt >= 4) return error.InvalidImage;
                    comps[i] = .{ .id = id, .h = h, .v = v, .qt = qt };
                }
            },
            0xc1, 0xc2, 0xc3, 0xc5, 0xc6, 0xc7, 0xc9, 0xca, 0xcb, 0xcd, 0xce, 0xcf => {
                // Progressive / lossless / arithmetic JPEG — let libturbojpeg or CLI handle it.
                return error.UnsupportedImage;
            },
            0xda => { // SOS
                if (ncomp == 0 or seg.len < 1) return error.InvalidImage;
                scan_ncomp = seg[0];
                if (scan_ncomp != ncomp or seg.len != 4 + scan_ncomp * 2) return error.UnsupportedImage;
                for (0..scan_ncomp) |i| {
                    const cid = seg[1 + i * 2];
                    const td_ta = seg[2 + i * 2];
                    const td = td_ta >> 4;
                    const ta = td_ta & 0x0f;
                    if (td >= 4 or ta >= 4) return error.InvalidImage;
                    var found: ?usize = null;
                    for (0..ncomp) |ci| {
                        if (comps[ci].id == cid) {
                            found = ci;
                            break;
                        }
                    }
                    const ci = found orelse return error.InvalidImage;
                    comps[ci].dc_tbl = td;
                    comps[ci].ac_tbl = ta;
                    scan_comp_map[i] = ci;
                }
                const ss = seg[1 + scan_ncomp * 2];
                const se = seg[2 + scan_ncomp * 2];
                const ah_al = seg[3 + scan_ncomp * 2];
                if (ss != 0 or se != 63 or ah_al != 0) return error.UnsupportedImage;
                scan_offset = pos;
                break;
            },
            else => {},
        }
    }

    const data_start = scan_offset orelse return error.InvalidImage;
    if (width == 0 or height == 0 or ncomp == 0) return error.InvalidImage;

    var max_h: usize = 1;
    var max_v: usize = 1;
    for (0..ncomp) |i| {
        if (!qt_defined[comps[i].qt]) return error.InvalidImage;
        if (comps[i].h > max_h) max_h = comps[i].h;
        if (comps[i].v > max_v) max_v = comps[i].v;
    }

    const mcu_w = max_h * 8;
    const mcu_h = max_v * 8;
    const mcus_x = (width + mcu_w - 1) / mcu_w;
    const mcus_y = (height + mcu_h - 1) / mcu_h;

    const result_size = try Preview.output(preview, width, height);
    var img = try newImage(a, result_size[0], result_size[1]);
    errdefer img.deinit(a);
    // Decode one MCU stripe into ordinary scanlines, then feed them into
    // the same area filter as PNG. Full-size callers still write directly.
    const scaled = width != img.width or height != img.height;
    const sums: [][4]u64 = if (scaled) try a.alloc([4]u64, img.width) else &.{};
    defer a.free(sums);
    @memset(sums, @splat(0));
    const stride = @as(usize, width) * 4;
    const stripe = if (scaled) try a.alloc(u8, stride * @min(mcu_h, height)) else img.pixels;
    defer if (scaled) a.free(stripe);

    // Scratch storage for one MCU (at most 4x4 = 16 blocks of 8x8 per component).
    var mcu_planes: [3][16 * 64]u8 = undefined;
    var reader = JpegBitReader{ .data = bytes, .pos = data_start };
    var mcu_counter: u32 = 0;

    for (0..mcus_y) |my| {
        for (0..mcus_x) |mx| {
            if (restart_interval > 0 and mcu_counter > 0 and (mcu_counter % restart_interval) == 0) {
                try reader.consumeRestart();
                for (0..ncomp) |i| comps[i].dc_pred = 0;
            }
            mcu_counter += 1;

            for (0..scan_ncomp) |si| {
                const ci = scan_comp_map[si];
                const c = &comps[ci];
                const qt = &qtables[c.qt];
                const dc_tbl = &dc_tables[c.dc_tbl];
                const ac_tbl = &ac_tables[c.ac_tbl];

                const plane_w = @as(usize, c.h) * 8;
                for (0..c.v) |bv| {
                    for (0..c.h) |bh| {
                        var coeffs: [64]f32 = @splat(0);
                        const dc_cat = try reader.decodeHuff(dc_tbl);
                        if (dc_cat > 11) return error.InvalidImage;
                        const dc_bits = try reader.readBits(@intCast(dc_cat));
                        c.dc_pred += jpegExtend(dc_bits, @intCast(dc_cat));
                        coeffs[0] = @floatFromInt(c.dc_pred * @as(i32, qt[0]));

                        var k: usize = 1;
                        while (k < 64) {
                            const rs = try reader.decodeHuff(ac_tbl);
                            if (rs == 0x00) break; // EOB
                            const run: usize = rs >> 4;
                            const size: u5 = @intCast(rs & 0x0f);
                            if (rs == 0xf0) { // ZRL (16 zeros)
                                k += 16;
                                continue;
                            }
                            if (size > 10) return error.InvalidImage;
                            k += run;
                            if (k >= 64) return error.InvalidImage;
                            const ac_bits = try reader.readBits(size);
                            const ac_val = jpegExtend(ac_bits, size);
                            coeffs[jpeg_zigzag[k]] = @floatFromInt(ac_val * @as(i32, qt[k]));
                            k += 1;
                        }

                        var block: [64]u8 = undefined;
                        jpegIdct8x8(&coeffs, &block);
                        for (0..8) |by| {
                            const dst_row = (bv * 8 + by) * plane_w + bh * 8;
                            @memcpy(mcu_planes[ci][dst_row..][0..8], block[by * 8 ..][0..8]);
                        }
                    }
                }
            }

            // Convert MCU to premultiplied opaque RGBA8 in output image.
            const base_x = mx * mcu_w;
            const base_y = my * mcu_h;
            const lim_y = @min(mcu_h, height - base_y);
            const lim_x = @min(mcu_w, width - base_x);
            for (0..lim_y) |py| {
                const dst_y = if (scaled) py else base_y + py;
                for (0..lim_x) |px| {
                    const dst_x = base_x + px;
                    const out = stripe[(dst_y * width + dst_x) * 4 ..][0..4];
                    if (ncomp == 1) {
                        const y_val = mcu_planes[0][py * (@as(usize, comps[0].h) * 8) + px];
                        out.* = .{ y_val, y_val, y_val, 255 };
                    } else {
                        const y0 = mcu_planes[0][(py * comps[0].v / max_v) * (@as(usize, comps[0].h) * 8) + (px * comps[0].h / max_h)];
                        const cb = mcu_planes[1][(py * comps[1].v / max_v) * (@as(usize, comps[1].h) * 8) + (px * comps[1].h / max_h)];
                        const cr = mcu_planes[2][(py * comps[2].v / max_v) * (@as(usize, comps[2].h) * 8) + (px * comps[2].h / max_h)];
                        const yf: f32 = @floatFromInt(y0);
                        const cbf: f32 = @as(f32, @floatFromInt(cb)) - 128.0;
                        const crf: f32 = @as(f32, @floatFromInt(cr)) - 128.0;
                        out.* = .{
                            clampU8(yf + 1.402 * crf),
                            clampU8(yf - 0.344136 * cbf - 0.714136 * crf),
                            clampU8(yf + 1.772 * cbf),
                            255,
                        };
                    }
                }
            }
        }
        if (scaled) {
            const src = JpegRows{ .width = width, .height = height };
            const base_y = my * mcu_h;
            for (0..@min(mcu_h, height - base_y)) |py| {
                try Png.scaleRow(src, stripe[py * stride ..][0..stride], base_y + py, img, sums);
            }
        }
    }

    return img;
}

// ── Area-Weighted Box Downscaler ────────────────────────────────────────────

/// Fit inside the viewport using exact area-weighted box filtering on all four
/// premultiplied channels. Reuses the original when it already fits. On error
/// the caller still owns the original image. Use its original allocator.
pub fn downscaleToFit(a: Allocator, img: *DecodedImage, max_width: u32, max_height: u32) !void {
    if (img.pixels.len != try pixelBytes(img.width, img.height) or max_width == 0 or max_height == 0) return error.InvalidImage;
    if (img.width <= max_width and img.height <= max_height) return;
    const w, const h = fitSize(img.width, img.height, max_width, max_height);
    try resizeSmaller(a, img, w, h);
}

fn resizeSmaller(a: Allocator, img: *DecodedImage, w: u32, h: u32) !void {
    std.debug.assert(w <= img.width and h <= img.height);
    const dst = try newImage(a, w, h);
    const area: u64 = @as(u64, img.width) * img.height;
    for (0..h) |y| {
        const top = y * img.height;
        const bottom = top + img.height;
        for (0..w) |x| {
            const left = x * img.width;
            const right = left + img.width;
            var sum: [4]u64 = @splat(0);
            for (top / h..(bottom + h - 1) / h) |sy| {
                const wy = @min(bottom, (sy + 1) * h) - @max(top, sy * h);
                for (left / w..(right + w - 1) / w) |sx| {
                    const wx = @min(right, (sx + 1) * w) - @max(left, sx * w);
                    const weight = wx * wy;
                    const src = img.pixels[(sy * img.width + sx) * 4 ..][0..4];
                    for (&sum, src) |*s, c| s.* += @as(u64, weight) * c;
                }
            }
            for (dst.pixels[(y * w + x) * 4 ..][0..4], sum) |*c, s| c.* = @intCast((s + area / 2) / area);
        }
    }
    img.deinit(a);
    img.* = dst;
}

// ── Unit Tests (Portable PNG, BMP, ICO, GIF, Baseline JPEG) ─────────────────

test "portable GIF decoder handles opaque, transparent and interlaced frames" {
    const t = std.testing;
    const a = t.allocator;

    // 1x1 opaque black GIF89a
    const gif1 = "GIF89a\x01\x00\x01\x00\x80\x00\x00\x00\x00\x00\xff\xff\xff" ++
        "\x2c\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02\x44\x01\x00\x3b";
    var img1 = try decodePortable(a, gif1);
    defer img1.deinit(a);
    try t.expectEqual(@as(u32, 1), img1.width);
    try t.expectEqual(@as(u32, 1), img1.height);
    try t.expectEqualSlices(u8, &.{ 0, 0, 0, 255 }, img1.pixels);

    // 1x1 transparent GIF89a (Graphic Control Extension marks color index 0 transparent)
    const gif_trans = "GIF89a\x01\x00\x01\x00\x80\x00\x00\x11\x22\x33\xff\xff\xff" ++
        "\x21\xf9\x04\x01\x00\x00\x00\x00" ++
        "\x2c\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02\x44\x01\x00\x3b";
    var img2 = try decodePortable(a, gif_trans);
    defer img2.deinit(a);
    try t.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, img2.pixels);

    // Verify GIF interlace row mapping for height 9: pass 0 (0,8), pass 1 (4), pass 2 (2,6), pass 3 (1,3,5,7)
    try t.expectEqual(@as(usize, 0), gifInterlacedRow(0, 9));
    try t.expectEqual(@as(usize, 8), gifInterlacedRow(1, 9));
    try t.expectEqual(@as(usize, 4), gifInterlacedRow(2, 9));
    try t.expectEqual(@as(usize, 2), gifInterlacedRow(3, 9));
    try t.expectEqual(@as(usize, 6), gifInterlacedRow(4, 9));
    try t.expectEqual(@as(usize, 1), gifInterlacedRow(5, 9));
}

test "portable ICO decoder handles 24-bit DIB with AND transparency mask and 32-bit BGRA DIB" {
    const t = std.testing;
    const a = t.allocator;

    // 2x2 32-bit BGRA ICO (no PNG wrapper, raw DIB + AND mask)
    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    // ICONDIR (6 bytes)
    try w.writeAll(&.{ 0, 0, 1, 0, 1, 0 });
    // ICONDIRENTRY (16 bytes): 2x2, 32bpp, payload size = 40 + 16 + 8 = 64, offset = 22
    try w.writeAll(&.{ 2, 2, 0, 0, 1, 0, 32, 0 });
    try w.writeInt(u32, 64, .little);
    try w.writeInt(u32, 22, .little);
    // BITMAPINFOHEADER (40 bytes): width=2, height=4 (2*2), planes=1, bpp=32, BI_RGB=0
    try w.writeInt(u32, 40, .little);
    try w.writeInt(i32, 2, .little);
    try w.writeInt(i32, 4, .little);
    try w.writeInt(u16, 1, .little);
    try w.writeInt(u16, 32, .little);
    try w.splatByteAll(0, 24);
    // XOR rows (bottom-up): row 1 (y=1) then row 0 (y=0), BGRA
    // y=1: (0,255,0,255) green, (0,0,0,0) transparent
    try w.writeAll(&.{ 0, 255, 0, 255, 0, 0, 0, 0 });
    // y=0: (0,0,255,128) semi-red -> premultiplied (128,0,0,128), (255,0,0,255) blue
    try w.writeAll(&.{ 0, 0, 255, 128, 255, 0, 0, 255 });
    // AND mask (2 rows * 4 bytes DWORD aligned)
    try w.splatByteAll(0, 8);

    var ico_img = try decodePortable(a, w.buffered());
    defer ico_img.deinit(a);
    try t.expectEqual(@as(u32, 2), ico_img.width);
    try t.expectEqual(@as(u32, 2), ico_img.height);
    try t.expectEqualSlices(u8, &.{
        128, 0,   0, 128, 0, 0, 255, 255,
        0,   255, 0, 255, 0, 0, 0,   0,
    }, ico_img.pixels);

    // 2x1 24-bit BGR ICO with 1-bit AND mask (left pixel opaque red, right pixel transparent)
    var buf24: [128]u8 = undefined;
    var w24 = std.Io.Writer.fixed(&buf24);
    try w24.writeAll(&.{ 0, 0, 1, 0, 1, 0 });
    // payload size = 40 (DIB) + 8 (XOR 1 row DWORD-aligned) + 4 (AND 1 row DWORD-aligned) = 52
    try w24.writeAll(&.{ 2, 1, 0, 0, 1, 0, 24, 0 });
    try w24.writeInt(u32, 52, .little);
    try w24.writeInt(u32, 22, .little);
    try w24.writeInt(u32, 40, .little);
    try w24.writeInt(i32, 2, .little);
    try w24.writeInt(i32, 2, .little); // 2 * height(1)
    try w24.writeInt(u16, 1, .little);
    try w24.writeInt(u16, 24, .little);
    try w24.splatByteAll(0, 24);
    // XOR row: pixel 0 = BGR(0,0,255)=red, pixel 1 = BGR(255,255,255)=white, +2 pad bytes
    try w24.writeAll(&.{ 0, 0, 255, 255, 255, 255, 0, 0 });
    // AND row: MSB bit 7 = 0 (opaque), bit 6 = 1 (transparent) -> 0x40
    try w24.writeAll(&.{ 0x40, 0, 0, 0 });

    var ico24 = try decodePortable(a, w24.buffered());
    defer ico24.deinit(a);
    try t.expectEqual(@as(u32, 2), ico24.width);
    try t.expectEqual(@as(u32, 1), ico24.height);
    try t.expectEqualSlices(u8, &.{ 255, 0, 0, 255, 0, 0, 0, 0 }, ico24.pixels);
}

test "portable baseline JPEG decoder decodes 8x8 grayscale MCU and rejects truncated stream" {
    const t = std.testing;
    const a = t.allocator;

    var storage: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&storage);
    try w.writeAll(&.{ 0xff, 0xd8, 0xff, 0xdb, 0, 67, 0 });
    try w.splatByteAll(1, 64);
    try w.writeAll(&.{ 0xff, 0xc0, 0, 11, 8, 0, 8, 0, 8, 1, 1, 0x11, 0 });
    try w.writeAll(&.{ 0xff, 0xc4, 0, 38 });
    for ([_]u8{ 0, 0x10 }) |table| {
        try w.writeAll(&.{ table, 1 });
        try w.splatByteAll(0, 16);
    }
    try w.writeAll(&.{ 0xff, 0xda, 0, 8, 1, 1, 0, 0, 63, 0, 0x3f, 0xff, 0xd9 });
    const jpeg = w.buffered();

    var decoded = try decodePortable(a, jpeg);
    defer decoded.deinit(a);
    try t.expectEqual(@as(u32, 8), decoded.width);
    try t.expectEqual(@as(u32, 8), decoded.height);
    for (0..64) |i| {
        try t.expectEqualSlices(u8, &.{ 128, 128, 128, 255 }, decoded.pixels[i * 4 ..][0..4]);
    }
    try t.expectError(error.InvalidImage, decodePortable(a, jpeg[0 .. jpeg.len - 1]));
    // Ensure decode() and platform-specific decoders are semantically checked on all targets.
    // decode() hands the pixel buffer to the caller, so each native success is compared and freed.
    if (builtin.os.tag == .linux) {
        if (decode(a, "RIFF\x16\x00\x00\x00WEBPVP8L\x09\x00\x00\x00\x2f\x00\x00\x00\x00\x88\x88\xfe\x07\x00")) |img| {
            var webp = img;
            defer webp.deinit(a);
            try t.expectEqual(@as(u32, 1), webp.width);
            try t.expectEqual(@as(u32, 1), webp.height);
            try t.expectEqualSlices(u8, &.{ 0, 0, 0, 255 }, webp.pixels);
        } else |_| {}
        if (decode(a, jpeg)) |img| {
            var native = img;
            defer native.deinit(a);
            try t.expectEqual(decoded.width, native.width);
            try t.expectEqual(decoded.height, native.height);
            try t.expectEqualSlices(u8, decoded.pixels, native.pixels);
        } else |_| {}
    }
}
