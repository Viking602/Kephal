//! Decoded pixels are tightly packed, premultiplied RGBA8, top row first.
//! WIC decodes frame zero of multi-frame images using the installed system codecs.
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

/// Decode from memory. The result is independent of the input buffer.
pub fn decode(allocator: Allocator, bytes: []const u8) !DecodedImage {
    if (builtin.os.tag == .windows) {
        // WIC tolerates damaged PNG chunks. Validate their envelope before handing
        // the stream to a codec. Also bounds the decompressed dimensions up front.
        const png = if (std.mem.startsWith(u8, bytes, png_sig)) try Png.parse(bytes) else null;
        return decodeWic(allocator, bytes) catch |err| switch (err) {
            error.CodecUnavailable, error.UnsupportedImage => if (png) |p| p.decode(allocator) else decodePortable(allocator, bytes),
            else => err,
        };
    }
    return decodePortable(allocator, bytes);
}

/// Direct entry point for headless callers and deterministic portable decoding.
pub fn decodePortable(allocator: Allocator, bytes: []const u8) !DecodedImage {
    if (std.mem.startsWith(u8, bytes, png_sig)) return (try Png.parse(bytes)).decode(allocator);
    if (std.mem.startsWith(u8, bytes, "BM")) return decodeBmp(allocator, bytes);
    return error.UnsupportedImage;
}

const Wic = struct {
    extern "kernel32" fn LoadLibraryExW([*:0]const u16, ?*anyopaque, u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn FreeLibrary(*anyopaque) callconv(.winapi) i32;
    extern "kernel32" fn GetProcAddress(*anyopaque, [*:0]const u8) callconv(.winapi) ?*anyopaque;
    extern "ole32" fn CoInitializeEx(?*anyopaque, u32) callconv(.winapi) i32;
    extern "ole32" fn CoUninitialize() callconv(.winapi) void;

    const Guid = std.os.windows.GUID;
    const prgba = Guid.parse("{3cc4a650-a527-4d37-a916-3142c7ebedba}");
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
    const CreateStream = *const fn (*Com, **Com) callconv(.winapi) i32;
    const InitMemory = *const fn (*Com, [*]const u8, u32) callconv(.winapi) i32;
    const DecodeStream = *const fn (*Com, *Com, ?*const Guid, u32, **Com) callconv(.winapi) i32;
    const GetFrame = *const fn (*Com, u32, **Com) callconv(.winapi) i32;
    const GetSize = *const fn (*Com, *u32, *u32) callconv(.winapi) i32;
    const CopyPixels = *const fn (*Com, ?*const anyopaque, u32, u32, [*]u8) callconv(.winapi) i32;
};

/// Force WIC (e.g. to query whether this Windows installation has a WebP codec).
pub fn decodeWic(a: Allocator, bytes: []const u8) !DecodedImage {
    if (builtin.os.tag != .windows) return error.CodecUnavailable;
    if (bytes.len == 0) return error.InvalidImage;
    if (bytes.len > std.math.maxInt(u32)) return error.ImageTooLarge;
    if (std.mem.startsWith(u8, bytes, "\xff\xd8")) try validateJpegStream(bytes);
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
    if (factory.method(14, Wic.CreateStream)(factory, &stream) < 0) return error.CodecUnavailable;
    defer stream.release();
    if (stream.method(16, Wic.InitMemory)(stream, bytes.ptr, @intCast(bytes.len)) < 0) return error.InvalidImage;
    var decoder: *Wic.Com = undefined;
    const hr = factory.method(4, Wic.DecodeStream)(factory, stream, null, 0, &decoder);
    if (@as(u32, @bitCast(hr)) == 0x88982f50) return error.UnsupportedImage; // WINCODEC_ERR_COMPONENTNOTFOUND
    if (hr < 0) return error.InvalidImage;
    defer decoder.release();
    var frame: *Wic.Com = undefined;
    if (decoder.method(13, Wic.GetFrame)(decoder, 0, &frame) < 0) return error.InvalidImage;
    defer frame.release();
    var w: u32 = 0;
    var h: u32 = 0;
    if (frame.method(3, Wic.GetSize)(frame, &w, &h) < 0) return error.InvalidImage;
    _ = try pixelBytes(w, h);
    var source: *Wic.Com = undefined;
    if (convert(&Wic.prgba, frame, &source) < 0) return error.UnsupportedImage;
    defer source.release();
    var img = try newImage(a, w, h);
    errdefer img.deinit(a);
    if (source.method(7, Wic.CopyPixels)(source, null, w * 4, @intCast(img.pixels.len), img.pixels.ptr) < 0) return error.InvalidImage;
    return img;
}

// WIC can synthesize an end marker on truncated JPEGs. Walk the segment
// lengths and stuffed scan bytes so an EOI inside EXIF cannot complete the image.
fn validateJpegStream(bytes: []const u8) !void {
    var pos: usize = 2;
    var in_scan = false;
    var saw_scan = false;
    while (pos < bytes.len) {
        if (in_scan) pos += std.mem.indexOfScalar(u8, bytes[pos..], 0xff) orelse return error.InvalidImage;
        if (bytes[pos] != 0xff) return error.InvalidImage;
        while (pos < bytes.len and bytes[pos] == 0xff) pos += 1;
        if (pos == bytes.len) return error.InvalidImage;
        const marker = bytes[pos];
        pos += 1;
        switch (marker) {
            0xd9 => return if (saw_scan) {} else error.InvalidImage,
            0xd8 => return error.InvalidImage,
            0x00, 0xd0...0xd7 => if (in_scan) continue else return error.InvalidImage,
            0x01 => continue,
            else => {},
        }
        if (bytes.len - pos < 2) return error.InvalidImage;
        const length = std.mem.readInt(u16, bytes[pos..][0..2], .big);
        if (length < 2 or length > bytes.len - pos) return error.InvalidImage;
        pos += length;
        in_scan = marker == 0xda or (in_scan and marker == 0xdc);
        saw_scan = saw_scan or in_scan;
    }
    return error.InvalidImage;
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

const Pass = struct { x: usize, y: usize, dx: usize, dy: usize };
const single = [_]Pass{.{ .x = 0, .y = 0, .dx = 1, .dy = 1 }};
const adam7 = [_]Pass{
    .{ .x = 0, .y = 0, .dx = 8, .dy = 8 }, .{ .x = 4, .y = 0, .dx = 8, .dy = 8 },
    .{ .x = 0, .y = 4, .dx = 4, .dy = 8 }, .{ .x = 2, .y = 0, .dx = 4, .dy = 4 },
    .{ .x = 0, .y = 2, .dx = 2, .dy = 4 }, .{ .x = 1, .y = 0, .dx = 2, .dy = 2 },
    .{ .x = 0, .y = 1, .dx = 1, .dy = 2 },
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

    fn parse(bytes: []const u8) !Png {
        var p: Png = .{};
        var pos: usize = png_sig.len;
        var first_data: ?usize = null;
        var data_ended = false;
        while (bytes.len - pos >= 12) {
            const start = pos;
            const n: usize = be32(bytes[pos..]);
            if (n > bytes.len - pos - 12) return error.InvalidImage;
            const kind = bytes[pos + 4 ..][0..4];
            const data = bytes[pos + 8 ..][0..n];
            pos += n + 12;
            if (std.hash.Crc32.hash(bytes[start + 4 .. pos - 4]) != be32(bytes[pos - 4 ..])) return error.InvalidImage;
            if (std.mem.eql(u8, kind, "IHDR")) {
                if (start != 8 or n != 13) return error.InvalidImage;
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
                continue;
            }
            if (p.width == 0) return error.InvalidImage;
            if (std.mem.eql(u8, kind, "IDAT")) {
                if (data_ended or (p.color == 3 and p.palette.len == 0)) return error.InvalidImage;
                if (first_data == null) first_data = start;
                p.idat = bytes[first_data.?..pos];
                p.compressed_len += n;
                continue;
            }
            if (first_data != null) data_ended = true;
            if (std.mem.eql(u8, kind, "PLTE")) {
                if (data_ended or p.palette.len != 0 or p.transparency.len != 0 or n == 0 or n > 768 or n % 3 != 0 or p.color == 0 or p.color == 4) return error.InvalidImage;
                if (p.color == 3 and n / 3 > @as(usize, 1) << @intCast(p.depth)) return error.InvalidImage;
                p.palette = data;
            } else if (std.mem.eql(u8, kind, "tRNS")) {
                if (data_ended or p.transparency.len != 0) return error.InvalidImage;
                const valid = switch (p.color) {
                    0 => n == 2,
                    2 => n == 6,
                    3 => n > 0 and n <= p.palette.len / 3,
                    else => false,
                };
                if (!valid) return error.InvalidImage;
                p.transparency = data;
            } else if (std.mem.eql(u8, kind, "IEND")) {
                if (n != 0 or p.compressed_len == 0 or pos != bytes.len) return error.InvalidImage;
                return p;
            } else if (kind[0] & 32 == 0) return error.UnsupportedImage;
        }
        return error.InvalidImage;
    }

    fn decode(p: Png, a: Allocator) !DecodedImage {
        // IDAT boundaries are independent of zlib blocks. Single-chunk images
        // can borrow the payload directly.
        const multi = p.idat.len != p.compressed_len + 12;
        const joined = if (multi) try a.alloc(u8, p.compressed_len) else null;
        defer if (joined) |buf| a.free(buf);
        if (joined) |buf| {
            var chunks = p.idat;
            var offset: usize = 0;
            while (chunks.len > 0) {
                const n: usize = be32(chunks);
                @memcpy(buf[offset..][0..n], chunks[8..][0..n]);
                offset += n;
                chunks = chunks[n + 12 ..];
            }
        }
        const compressed = joined orelse p.idat[8..][0..p.compressed_len];
        if (compressed.len < 6 or compressed[1] & 0x20 != 0 or std.mem.readInt(u16, compressed[0..2], .big) % 31 != 0) return error.InvalidImage;
        var input = std.Io.Reader.fixed(compressed);
        const window = try a.alloc(u8, std.compress.flate.max_window_len);
        defer a.free(window);
        var z = std.compress.flate.Decompress.init(&input, .zlib, window);
        var adler: std.hash.Adler32 = .{};
        var img = try newImage(a, p.width, p.height);
        errdefer img.deinit(a);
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
                for (0..cols) |col| {
                    const x = pass.x + col * pass.dx;
                    img.pixels[(y * p.width + x) * 4 ..][0..4].* = try p.unpack(row, col);
                }
                std.mem.swap([]u8, &prev, &row);
            }
        }
        if (z.reader.takeByte()) |_| return error.InvalidImage else |err| if (err != error.EndOfStream) return error.InvalidImage;
        if (z.state != .end or input.seek != compressed.len or z.container_metadata.zlib.adler != adler.adler) return error.InvalidImage;
        return img;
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
                else => @as(u16, row[i * p.depth / 8] >> @intCast(8 - p.depth - (i * p.depth % 8))) & @as(u16, @intCast(max)),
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

/// Fit inside the viewport using exact area-weighted box filtering on all four
/// premultiplied channels. Reuses the original when it already fits. On error
/// the caller still owns the original image. Use its original allocator.
pub fn downscaleToFit(a: Allocator, img: *DecodedImage, max_width: u32, max_height: u32) !void {
    if (img.pixels.len != try pixelBytes(img.width, img.height) or max_width == 0 or max_height == 0) return error.InvalidImage;
    if (img.width <= max_width and img.height <= max_height) return;
    const w: u32, const h: u32 = if (@as(u64, max_width) * img.height <= @as(u64, max_height) * img.width)
        .{ max_width, @max(1, @as(u32, @intCast(@as(u64, img.height) * max_width / img.width))) }
    else
        .{ @max(1, @as(u32, @intCast(@as(u64, img.width) * max_height / img.height))), max_height };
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
