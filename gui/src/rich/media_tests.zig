const std = @import("std");
const builtin = @import("builtin");
const shm = @import("browser_shm.zig");
const image = @import("image_decode.zig");
const t = std.testing;
const a = t.allocator;

fn nameFor(buf: []u8, named: bool) ![]const u8 {
    var random: [8]u8 = undefined;
    t.io.random(&random);
    if (builtin.os.tag == .windows) return std.fmt.bufPrint(buf, "Local\\cef-media-{x}", .{random});
    return if (named) std.fmt.bufPrint(buf, "/cef-{x}", .{random}) else std.fmt.bufPrint(buf, "/tmp/cef-media-{x}", .{random});
}

fn pool(name: []const u8, fmt: []const u8) shm.EngineMsg {
    return .{ .type = "shm_pool", .tab_id = 12, .pool = 7, .shm_name = name, .width = 2, .height = 2, .stride = 12, .slots = 3, .slot_bytes = 29, .pixel_fmt = fmt };
}

fn publication() shm.EngineMsg {
    return .{ .type = "shm_frame", .tab_id = 12, .pool = 7, .slot = 2, .frame_id = 8, .width = 2, .height = 2 };
}

test "releasing a sleeping tab unmaps its ring without dropping a newer pool or another tab" {
    var names: [3][96]u8 = undefined;
    const first = pool(try nameFor(&names[0], false), "bgra");
    var second = pool(try nameFor(&names[1], false), "bgra");
    second.tab_id = 13;
    var next = pool(try nameFor(&names[2], false), "bgra");
    next.pool = 8;
    var writers: [3]shm.Writer = undefined;
    var n: usize = 0;
    defer for (writers[0..n]) |*w| w.close();
    var readers: shm.Readers = .{};
    defer readers.deinit(a);
    for ([_]shm.EngineMsg{ first, second, next }) |msg| {
        writers[n] = try shm.Writer.create(a, msg);
        n += 1;
        try readers.announce(a, msg);
    }
    const stale = (try shm.parseJson(shm.EngineMsg, a,
        \\{"type":"shm_release","tab_id":12,"pool":7}
    ));
    defer stale.deinit();
    readers.release(stale.value);
    try t.expect(readers.find(first) == null);
    try t.expect(readers.find(next) != null);
    const release = shm.EngineMsg{ .type = "shm_release", .tab_id = next.tab_id, .pool = next.pool };
    readers.release(release);
    readers.release(release);
    try t.expect(readers.find(next) == null);
    try t.expectEqual(1, readers.by_tab.count());
    var event = publication();
    event.tab_id = second.tab_id;
    const reader = readers.find(event).?;
    @memset(try writers[1].slot(event.slot), 42);
    try reader.selectFrame(event);
    var rgba: std.ArrayList(u8) = .empty;
    defer rgba.deinit(a);
    const frame = (try reader.tryReadFrame(a, &rgba)).?;
    try t.expectEqual(42, frame.pixels[0]);
}

fn ringRoundTrip(fmt: []const u8, named: bool) !void {
    var name_buf: [96]u8 = undefined;
    const msg = pool(try nameFor(&name_buf, named), fmt);
    var writer = if (named) try shm.Writer.createNamed(a, msg) else try shm.Writer.create(a, msg);
    defer writer.close();
    var reader = if (named) try shm.Reader.openNamed(a, msg) else try shm.Reader.open(a, msg);
    defer reader.close();
    const slot = try writer.slot(2);
    @memset(slot, 0xee);
    const expected = [_]u8{ 10, 20, 30, 40, 0, 0, 0, 0, 66, 77, 88, 99, 210, 220, 230, 255 };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    for (0..4) |i| {
        const p = expected[i * 4 ..][0..4].*;
        slot[(i / 2) * 12 + (i % 2) * 4 ..][0..4].* = if (std.mem.eql(u8, fmt, "bgra")) .{ p[2], p[1], p[0], p[3] } else p;
        try t.expect(try reader.tryReadFrame(a, &out) == null);
    }
    var event = publication();
    try reader.selectFrame(event);
    const first = (try reader.tryReadFrame(a, &out)).?;
    try t.expectEqual(shm.PixelFormat.rgba, first.format);
    try t.expectEqual(@as(usize, 8), first.stride);
    try t.expectEqual(@as(u64, 8), first.seq);
    try t.expectEqualSlices(u8, &expected, first.pixels);
    // Simulate a producer breaking the lease after the copy and before verification.
    slot[0] ^= 42;
    try t.expectError(error.FrameChanged, reader.verifyFrame(first));
    try reader.selectFrame(event);
    try t.expect(try reader.tryReadFrame(a, &out) == null);
    try t.expectEqualSlices(u8, &expected, out.items);
    const before = out.items.ptr;
    event.frame_id += 1;
    try reader.selectFrame(event);
    var same = true;
    const second = (try reader.tryReadFrameComparing(a, &out, &same)).?;
    try t.expect(!same);
    try t.expectEqual(before, second.pixels.ptr);
    try t.expectEqual(@as(u64, 9), second.seq);
    try t.expect(!std.mem.eql(u8, &expected, second.pixels));
    try reader.verifyFrame(second);
    // Padding changes never affect the visible image. A successful duplicate
    // still consumes the publication without allocating a scratch buffer.
    slot[8] ^= 1;
    event.frame_id += 1;
    try reader.selectFrame(event);
    const third = (try reader.tryReadFrameComparing(a, &out, &same)).?;
    try t.expect(same);
    try t.expectEqual(before, third.pixels.ptr);
    try t.expectEqual(@as(u64, 10), third.seq);
    slot[19] ^= 1;
    event.frame_id += 1;
    try reader.selectFrame(event);
    const fourth = (try reader.tryReadFrameComparing(a, &out, &same)).?;
    try t.expect(!same);
    try reader.verifyFrame(fourth);
    try t.expectEqualStrings("frame_read", event.frameRead().type);
    try t.expectEqual(event.frame_id, event.frameRead().frame_id);
    reader.close();
    writer.close();
    try t.expectEqual(@as(u8, 254), fourth.pixels[15]);
    try t.expectError(error.Closed, reader.tryReadFrame(a, &out));
    try t.expectError(error.Closed, writer.slot(2));
    if (named) try t.expectError(error.OpenMappingFailed, shm.Reader.openNamed(a, msg)) else try t.expectError(error.OpenMappingFailed, shm.Reader.open(a, msg));
}

test "published BGRA slot, padded rows and tail, duplicate sequence and broken lease" {
    try ringRoundTrip("bgra", false);
}
test "RGBA slot read through a separate mapping and snapshot lifetime past close" {
    try ringRoundTrip("rgba", false);
}
test "named shared memory producer and reader" {
    try ringRoundTrip("", true);
}

test "pool geometry overflow, unsupported format, closed and stale selections" {
    var name_buf: [96]u8 = undefined;
    const msg = pool(try nameFor(&name_buf, false), "rgba");
    var bad = msg;
    bad.width = 0;
    try t.expectError(error.InvalidGeometry, shm.Reader.open(a, bad));
    bad = msg;
    bad.stride = 4;
    try t.expectError(error.InvalidGeometry, shm.Reader.open(a, bad));
    bad = msg;
    bad.slot_bytes = 23;
    try t.expectError(error.InvalidGeometry, shm.Reader.open(a, bad));
    bad = msg;
    bad.slot_bytes = std.math.maxInt(u64);
    try t.expectError(error.InvalidGeometry, shm.Reader.open(a, bad));
    bad = msg;
    bad.pixel_fmt = "argb";
    try t.expectError(error.InvalidFormat, shm.Reader.open(a, bad));
    var writer = try shm.Writer.create(a, msg);
    defer writer.close();
    var reader = try shm.Reader.open(a, msg);
    defer reader.close();
    var event = publication();
    try reader.selectFrame(event);
    event.pool += 1;
    try t.expectError(error.WrongPool, reader.selectFrame(event));
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try t.expect(try reader.tryReadFrame(a, &out) == null);
    event = publication();
    event.slot = 3;
    try t.expectError(error.InvalidSlot, reader.selectFrame(event));
    try t.expectError(error.InvalidSlot, writer.slot(3));
    event = publication();
    event.width = 3;
    try t.expectError(error.InvalidGeometry, reader.selectFrame(event));
    bad = msg;
    bad.slot_bytes = 65536;
    if (shm.Reader.open(a, bad)) |r| {
        var unexpected = r;
        unexpected.close();
        return error.AcceptedShortMapping;
    } else |err| try t.expect(err == error.MappingTooSmall or err == error.MapViewFailed);
}

test "sidecar and daemon JSON retain typed fields and ignore future nested fields" {
    var event = try shm.parseJson(shm.EngineMsg, a,
        \\{"type":"tabs","tabs":[{"tab_id":18446744073709551615,"title":"page","context":{"kind":"private","future":1},"muted":true}],"request":{"id":5,"kinds":["camera"]},"context_menu":{"x":-2,"edit_flags":0},"dialog":{"kind":"prompt","default_text":"ok"},"file":{"id":"1","source_url":"source","state":"completed","bytes":65},"future":{"a":[1]}}
    );
    defer event.deinit();
    try t.expectEqual(std.math.maxInt(u64), event.value.tabs.?[0].tab_id);
    try t.expectEqualStrings("private", event.value.tabs.?[0].context.kind);
    try t.expectEqualStrings("camera", event.value.request.?.kinds.?[0]);
    try t.expectEqual(@as(?u32, 0), event.value.context_menu.?.edit_flags);
    try t.expectEqualStrings("ok", event.value.dialog.?.default_text);
    try t.expectEqual(@as(u64, 65), event.value.file.?.bytes);
    var state = try shm.parseJson(shm.BrowserState, a,
        \\{"engine":{"status":"ready","install":{"bundled":true}},"tabs":[{"snapshot":{"document":23},"pending_dialog":{"kind":"leave"},"find_count":2,"future":true}]}
    );
    defer state.deinit();
    try t.expect(state.value.engine.install.bundled);
    try t.expectEqual(@as(u64, 23), state.value.tabs.?[0].snapshot.document);
    try t.expectEqual(@as(u32, 2), state.value.tabs.?[0].find_count);
    var history = try shm.parseJson(shm.BrowserHistoryEntry, a, "{\"url\":\"u\",\"title\":\"t\",\"visits\":12,\"visited_at\":\"2026-01-01T12:00:00Z\",\"new\":true}");
    defer history.deinit();
    try t.expectEqual(@as(i64, 12), history.value.visits);
    var bookmark = try shm.parseJson(shm.BrowserBookmark, a, "{\"url\":\"u\",\"title\":\"t\",\"new\":false}");
    defer bookmark.deinit();
    try t.expectEqualStrings("t", bookmark.value.title);
    var find = try shm.parseJson(shm.BrowserFindState, a, "{\"count\":5,\"active_match\":3,\"final_update\":true,\"type\":\"find_result\"}");
    defer find.deinit();
    try t.expectEqual(@as(u32, 3), find.value.active_match);
}

test "image entry points reject empty or unknown data" {
    try t.expectError(error.UnsupportedImage, image.decodePortable(a, "invalid"));
    if (image.decode(a, "")) |value| {
        var img = value;
        img.deinit(a);
        return error.AcceptedEmpty;
    } else |_| {}
}

fn chunk(w: *std.Io.Writer, kind: *const [4]u8, payload: []const u8) !void {
    try w.writeInt(u32, @intCast(payload.len), .big);
    try w.writeAll(kind);
    try w.writeAll(payload);
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(payload);
    try w.writeInt(u32, crc.final(), .big);
}

const PngSpec = struct {
    w: u32 = 2,
    h: u32 = 2,
    color: u8 = 6,
    depth: u8 = 8,
    interlace: u8 = 0,
    palette: []const u8 = &.{},
    transparency: []const u8 = &.{},
    corrupt_adler: bool = false,
    trailing_data: bool = false,
};
fn makePng(storage: []u8, spec: PngSpec, rows: []const u8) ![]const u8 {
    var out = std.Io.Writer.fixed(storage);
    try out.writeAll("\x89PNG\r\n\x1a\n");
    var hdr: [13]u8 = undefined;
    var header = std.Io.Writer.fixed(&hdr);
    try header.writeInt(u32, spec.w, .big);
    try header.writeInt(u32, spec.h, .big);
    try header.writeAll(&.{ spec.depth, spec.color, 0, 0, spec.interlace });
    try chunk(&out, "IHDR", &hdr);
    if (spec.palette.len != 0) try chunk(&out, "PLTE", spec.palette);
    if (spec.transparency.len != 0) try chunk(&out, "tRNS", spec.transparency);
    // A zlib stream containing one uncompressed DEFLATE block, split mid-header.
    var zbuf: [512]u8 = undefined;
    var z = std.Io.Writer.fixed(&zbuf);
    try z.writeAll(&.{ 0x78, 0x01, 0x01 });
    const n: u16 = @intCast(rows.len);
    try z.writeInt(u16, n, .little);
    try z.writeInt(u16, ~n, .little);
    try z.writeAll(rows);
    try z.writeInt(u32, std.hash.Adler32.hash(rows) ^ @intFromBool(spec.corrupt_adler), .big);
    try chunk(&out, "IDAT", z.buffered()[0..1]);
    try chunk(&out, "IDAT", &.{});
    try chunk(&out, "IDAT", z.buffered()[1..4]);
    try chunk(&out, "IDAT", z.buffered()[4..]);
    if (spec.trailing_data) try chunk(&out, "IDAT", &.{0});
    try chunk(&out, "IEND", &.{});
    return out.buffered();
}

// Each channel of row 2 is encoded relative to the same channel in row 1 (Up).
const rgba_rows = [_]u8{ 0, 255, 0, 0, 128, 0, 0, 255, 255, 2, 1, 255, 0, 127, 255, 255, 0, 1 };
const rgba_pixels = [_]u8{ 128, 0, 0, 128, 0, 0, 255, 255, 0, 255, 0, 255, 0, 0, 0, 0 };

fn makeBmp(storage: []u8) ![]const u8 {
    var w = std.Io.Writer.fixed(storage);
    try w.writeAll("BM");
    try w.writeInt(u32, 70, .little);
    try w.writeInt(u32, 0, .little);
    try w.writeInt(u32, 54, .little);
    try w.writeInt(u32, 40, .little);
    try w.writeInt(u32, 2, .little);
    try w.writeInt(u32, 2, .little);
    try w.writeInt(u16, 1, .little);
    try w.writeInt(u16, 24, .little);
    try w.splatByteAll(0, 24);
    try w.writeAll(&.{ 0, 255, 0, 255, 255, 255, 33, 44, 0, 0, 255, 255, 0, 0, 55, 66 });
    return w.buffered();
}

// One 8x8 grayscale baseline JPEG MCU. DC difference zero and AC end-of-block
// each use a one-bit code. A zero DCT block decodes to exactly mid-gray.
fn makeJpeg(storage: []u8) ![]const u8 {
    return makeJpegSize(storage, 8, 8);
}

fn makeJpegSize(storage: []u8, width: u16, height: u16) ![]const u8 {
    var w = std.Io.Writer.fixed(storage);
    try w.writeAll(&.{ 0xff, 0xd8, 0xff, 0xdb, 0, 67, 0 });
    try w.splatByteAll(1, 64);
    try w.writeAll(&.{ 0xff, 0xc0, 0, 11, 8 });
    try w.writeInt(u16, height, .big);
    try w.writeInt(u16, width, .big);
    try w.writeAll(&.{ 1, 1, 0x11, 0 });
    try w.writeAll(&.{ 0xff, 0xc4, 0, 38 });
    for ([_]u8{ 0, 0x10 }) |table| {
        try w.writeAll(&.{ table, 1 });
        try w.splatByteAll(0, 16);
    }
    try w.writeAll(&.{ 0xff, 0xda, 0, 8, 1, 1, 0, 0, 63, 0 });
    // Two zero bits per 8x8 block (zero DC delta and EOB).
    const blocks = ((@as(usize, width) + 7) / 8) * ((@as(usize, height) + 7) / 8);
    try w.splatByteAll(0, blocks / 4);
    if (blocks % 4 != 0) try w.writeByte(@as(u8, 0xff) >> @intCast((blocks % 4) * 2));
    try w.writeAll(&.{ 0xff, 0xd9 });
    return w.buffered();
}

fn expectImage(img: image.DecodedImage, width: u32, height: u32, pixels: []const u8) !void {
    try t.expectEqual(width, img.width);
    try t.expectEqual(height, img.height);
    try t.expectEqualSlices(u8, pixels, img.pixels);
}

test "portable PNG and native decode return exact premultiplied RGBA" {
    var storage: [512]u8 = undefined;
    const png = try makePng(&storage, .{}, &rgba_rows);
    var portable = try image.decodePortable(a, png);
    defer portable.deinit(a);
    try expectImage(portable, 2, 2, &rgba_pixels);
    var native = try image.decode(a, png);
    defer native.deinit(a);
    try expectImage(native, 2, 2, &rgba_pixels);
    if (builtin.os.tag == .windows) {
        var wic = try image.decodeWic(a, png);
        defer wic.deinit(a);
        try expectImage(wic, 2, 2, &rgba_pixels);
    }
}

test "BMP bottom-up BGR rows with nonzero padding" {
    var storage: [70]u8 = undefined;
    const bmp = try makeBmp(&storage);
    const expected = [_]u8{ 255, 0, 0, 255, 0, 0, 255, 255, 0, 255, 0, 255, 255, 255, 255, 255 };
    var portable = try image.decodePortable(a, bmp);
    defer portable.deinit(a);
    try expectImage(portable, 2, 2, &expected);
    var native = try image.decode(a, bmp);
    defer native.deinit(a);
    try expectImage(native, 2, 2, &expected);
    // A negative DIB height is top down.
    std.mem.writeInt(i32, storage[22..26], -2, .little);
    var top = try image.decodePortable(a, &storage);
    defer top.deinit(a);
    try t.expectEqualSlices(u8, expected[8..16], top.pixels[0..8]);
}

test "JPEG preview fits a bounded buffer across partial MCU stripes and keeps native dimensions" {
    if (builtin.os.tag != .windows and builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    var storage: [4096]u8 = undefined;
    const jpeg = try makeJpegSize(&storage, 1027, 523);
    const space = try a.alloc(u8, 128 * 1024);
    defer a.free(space);
    var limited = std.heap.FixedBufferAllocator.init(space);
    var original: [2]u32 = undefined;
    var thumb = try image.decodeToFit(limited.allocator(), jpeg, 71, 64, &original);
    defer thumb.deinit(limited.allocator());
    try t.expectEqual([2]u32{ 1027, 523 }, original);
    try t.expectEqual(71, thumb.width);
    try t.expectEqual(36, thumb.height);
    for (0..thumb.width * thumb.height) |i| {
        const rgba = thumb.pixels[i * 4 ..][0..4];
        for (rgba[0..3]) |c| try t.expect(c >= 126 and c <= 130);
        try t.expectEqual(255, rgba[3]);
    }
    try t.expectError(error.InvalidImage, image.decodeToFit(a, jpeg[0 .. jpeg.len - 1], 71, 64, null));
}

test "native codecs decode a baseline JPEG to exact opaque gray" {
    if (builtin.os.tag != .windows and builtin.os.tag != .macos) return error.SkipZigTest;
    var storage: [256]u8 = undefined;
    const jpeg = try makeJpeg(&storage);
    var decoded = try image.decode(a, jpeg);
    defer decoded.deinit(a);
    try t.expectEqual(@as(u32, 8), decoded.width);
    try t.expectEqual(@as(u32, 8), decoded.height);
    for (0..64) |i| try t.expectEqualSlices(u8, &.{ 128, 128, 128, 255 }, decoded.pixels[i * 4 ..][0..4]);
    try t.expectError(error.InvalidImage, image.decode(a, jpeg[0..40]));
    try t.expectError(error.InvalidImage, image.decode(a, jpeg[0 .. jpeg.len - 1]));
}

// 16x16 4:4:4 baseline color JPEG with constant Y=128, Cb=198 (+70), Cr=58 (-70)
// -> vivid cyan-blue RGB ~(30, 154, 252). Exercises channel ordering across
// unscaled and downscaled native previews (e.g. Windows WIC IWICBitmapScaler).
fn makeBlueJpeg16(storage: []u8) ![]const u8 {
    var w = std.Io.Writer.fixed(storage);
    // SOI + DQT (table 0, qt[0] = 8 so DC coeff * 8 / 8 == dc_pred, rest = 1)
    try w.writeAll(&.{ 0xff, 0xd8, 0xff, 0xdb, 0, 67, 0, 8 });
    try w.splatByteAll(1, 63);
    // SOF0: 8-bit, 16x16, 3 components (Y, Cb, Cr) 1x1 sampling, qt 0
    try w.writeAll(&.{ 0xff, 0xc0, 0, 17, 8, 0, 16, 0, 16, 3, 1, 0x11, 0, 2, 0x11, 0, 3, 0x11, 0 });
    // DHT: DC table 0 has 1-bit code 0 -> cat 0 and 2-bit code 10 -> cat 7;
    // AC table 0 has 1-bit code 0 -> EOB (0x00).
    try w.writeAll(&.{ 0xff, 0xc4, 0, 39 });
    try w.writeAll(&.{ 0x00, 1, 1 });
    try w.splatByteAll(0, 14);
    try w.writeAll(&.{ 0x00, 0x07 });
    try w.writeAll(&.{ 0x10, 1 });
    try w.splatByteAll(0, 16);
    // SOS: 3 components, all using DC0/AC0, spectral 0..63
    try w.writeAll(&.{ 0xff, 0xda, 0, 12, 3, 1, 0, 2, 0, 3, 0, 0, 63, 0 });
    // MCU 0: Y(0,EOB)=00, Cb(+70,EOB)=10_1000110_0, Cr(-70,EOB)=10_0111001_0;
    // MCUs 1..3: 18 zero bits (dc_diff=0, EOB for each component). Total = 40 bits.
    try w.writeAll(&.{ 0x28, 0xc9, 0xc8, 0x00, 0x00, 0xff, 0xd9 });
    return w.buffered();
}

test "downscaled color JPEG and BMP previews preserve RGBA channel order" {
    var jpg_buf: [256]u8 = undefined;
    const jpeg = try makeBlueJpeg16(&jpg_buf);
    var full_jpg = try image.decode(a, jpeg);
    defer full_jpg.deinit(a);
    try t.expectEqual(@as(u32, 16), full_jpg.width);
    try t.expectEqual(@as(u32, 16), full_jpg.height);

    var portable_jpg = try image.decodePortable(a, jpeg);
    defer portable_jpg.deinit(a);
    try t.expectEqual(@as(u32, 16), portable_jpg.width);
    try t.expectEqual(@as(u32, 16), portable_jpg.height);

    var orig_jpg: [2]u32 = undefined;
    var scaled_jpg = try image.decodeToFit(a, jpeg, 8, 8, &orig_jpg);
    defer scaled_jpg.deinit(a);
    try t.expectEqual([2]u32{ 16, 16 }, orig_jpg);
    try t.expectEqual(@as(u32, 8), scaled_jpg.width);
    try t.expectEqual(@as(u32, 8), scaled_jpg.height);

    for ([_]image.DecodedImage{ full_jpg, portable_jpg, scaled_jpg }) |img| {
        for (0..img.width * img.height) |i| {
            const p = img.pixels[i * 4 ..][0..4];
            try t.expect(p[0] >= 20 and p[0] <= 45);
            try t.expect(p[1] >= 140 and p[1] <= 170);
            try t.expect(p[2] >= 235);
            try t.expectEqual(@as(u8, 255), p[3]);
        }
    }

    // 2x2 solid blue 24-bit BMP (R=10, G=20, B=240) downscaled to 1x1.
    var bmp_buf: [70]u8 = undefined;
    const bmp = try makeBmp(&bmp_buf);
    // Overwrite pixel rows (bottom-up 24-bit BGR) with (B=240, G=20, R=10).
    bmp_buf[54..70].* = .{ 240, 20, 10, 240, 20, 10, 0, 0, 240, 20, 10, 240, 20, 10, 0, 0 };
    var orig_bmp: [2]u32 = undefined;
    var scaled_bmp = try image.decodeToFit(a, bmp, 1, 1, &orig_bmp);
    defer scaled_bmp.deinit(a);
    try t.expectEqual([2]u32{ 2, 2 }, orig_bmp);
    try expectImage(scaled_bmp, 1, 1, &.{ 10, 20, 240, 255 });
}

test "Windows GIF and WebP system codecs decode one opaque black pixel" {
    if (builtin.os.tag != .windows and builtin.os.tag != .macos) return error.SkipZigTest;
    const gif = "GIF89a\x01\x00\x01\x00\x80\x00\x00\x00\x00\x00\xff\xff\xff" ++
        "\x2c\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02\x44\x01\x00\x3b";
    // VP8L stream with single-symbol Huffman trees for G, R, B, alpha and distance.
    const webp = "RIFF\x16\x00\x00\x00WEBPVP8L\x09\x00\x00\x00\x2f\x00\x00\x00\x00\x88\x88\xfe\x07\x00";
    {
        var img = try image.decode(a, gif);
        defer img.deinit(a);
        try expectImage(img, 1, 1, &.{ 0, 0, 0, 255 });
    }
    if (image.decode(a, webp)) |decoded| {
        var img = decoded;
        defer img.deinit(a);
        try expectImage(img, 1, 1, &.{ 0, 0, 0, 255 });
    } else |err| {
        // Windows Server runners omit or cannot activate the optional Microsoft Store WebP WIC extension.
        if (builtin.os.tag != .windows or (err != error.UnsupportedImage and err != error.CodecUnavailable)) return err;
    }
}

test "Windows ICO with an embedded PNG and uncompressed grayscale TIFF" {
    if (builtin.os.tag != .windows and builtin.os.tag != .macos) return error.SkipZigTest;
    var png_buf: [256]u8 = undefined;
    const png = try makePng(&png_buf, .{}, &rgba_rows);
    var ico_buf: [512]u8 = undefined;
    var ico = std.Io.Writer.fixed(&ico_buf);
    try ico.writeAll(&.{ 0, 0, 1, 0, 1, 0, 2, 2, 0, 0, 1, 0, 32, 0 });
    try ico.writeInt(u32, @intCast(png.len), .little);
    try ico.writeInt(u32, 22, .little);
    try ico.writeAll(png);
    var icon = try image.decode(a, ico.buffered());
    defer icon.deinit(a);
    try expectImage(icon, 2, 2, &rgba_pixels);

    var tif_buf: [144]u8 = undefined;
    var tif = std.Io.Writer.fixed(&tif_buf);
    try tif.writeAll("II\x2a\x00\x08\x00\x00\x00");
    const entries = [_][3]u16{ .{ 256, 4, 1 }, .{ 257, 4, 1 }, .{ 258, 3, 8 }, .{ 259, 3, 1 }, .{ 262, 3, 1 }, .{ 273, 4, 8 + 2 + 9 * 12 + 4 }, .{ 277, 3, 1 }, .{ 278, 4, 1 }, .{ 279, 4, 1 } };
    try tif.writeInt(u16, entries.len, .little);
    for (entries) |e| {
        try tif.writeInt(u16, e[0], .little);
        try tif.writeInt(u16, e[1], .little);
        try tif.writeInt(u32, 1, .little);
        try tif.writeInt(u32, e[2], .little);
    }
    try tif.writeInt(u32, 0, .little);
    try tif.writeByte(200);
    var tif_img = try image.decode(a, tif.buffered());
    defer tif_img.deinit(a);
    try expectImage(tif_img, 1, 1, &.{ 200, 200, 200, 255 });
}

test "area downscale premultiplied alpha, no upscaling, aspect fit and fractional edges" {
    var buf: [512]u8 = undefined;
    var img = try image.decodePortable(a, try makePng(&buf, .{}, &rgba_rows));
    defer img.deinit(a);
    const original = img.pixels.ptr;
    try image.downscaleToFit(a, &img, 3, 4);
    try t.expectEqual(original, img.pixels.ptr);
    try t.expectError(error.InvalidImage, image.downscaleToFit(a, &img, 0, 1));
    try image.downscaleToFit(a, &img, 1, 3);
    try expectImage(img, 1, 1, &.{ 32, 64, 64, 160 });
    var strip: image.DecodedImage = .{ .width = 3, .height = 1, .pixels = try a.dupe(u8, &.{ 255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255 }) };
    defer strip.deinit(a);
    try image.downscaleToFit(a, &strip, 2, 3);
    try expectImage(strip, 2, 1, &.{ 170, 85, 0, 255, 0, 85, 170, 255 });
}

test "portable packed indexed Adam7 and 16-bit grayscale transparency" {
    var buf: [512]u8 = undefined;
    // A 3x2 image has four nonempty Adam7 passes: (0,0), (2,0), (1,0), then row 1.
    const indexed = try makePng(&buf, .{ .w = 3, .h = 2, .color = 3, .depth = 1, .interlace = 1, .palette = &.{ 255, 0, 0, 0, 0, 255 }, .transparency = &.{ 0, 128 } }, &.{ 0, 0, 0, 0, 0, 128, 0, 0xa0 });
    var img = try image.decodePortable(a, indexed);
    defer img.deinit(a);
    try expectImage(img, 3, 2, &.{ 0, 0, 0, 0, 0, 0, 128, 128, 0, 0, 0, 0, 0, 0, 128, 128, 0, 0, 0, 0, 0, 0, 128, 128 });
    const gray = try makePng(&buf, .{ .h = 1, .color = 0, .depth = 16, .transparency = &.{ 0x80, 0 } }, &.{ 0, 0x80, 0, 0xff, 0xff });
    var mono = try image.decodePortable(a, gray);
    defer mono.deinit(a);
    try expectImage(mono, 2, 1, &.{ 0, 0, 0, 0, 255, 255, 255, 255 });
}

test "portable PNG Sub, Up, Average, Paeth, and None reconstruct predictors" {
    var buf: [512]u8 = undefined;
    const data = try makePng(&buf, .{ .w = 3, .h = 5, .color = 0 }, &.{ 0, 10, 20, 30, 1, 20, 10, 10, 2, 10, 10, 10, 3, 25, 10, 10, 4, 10, 10, 10 });
    var img = try image.decodePortable(a, data);
    defer img.deinit(a);
    for (0..5) |y| for (0..3) |x| {
        const c: u8 = @intCast(10 * (1 + x + y));
        try t.expectEqualSlices(u8, &.{ c, c, c, 255 }, img.pixels[(y * 3 + x) * 4 ..][0..4]);
    };
}

test "portable decoders reject CRC, Adler, row filter, oversized and truncated inputs" {
    var buf: [512]u8 = undefined;
    var png = try makePng(&buf, .{}, &rgba_rows);
    buf[29] ^= 1;
    try t.expectError(error.InvalidImage, image.decode(a, png));
    png = try makePng(&buf, .{ .trailing_data = true }, &rgba_rows);
    try t.expectError(error.InvalidImage, image.decodePortable(a, png));
    png = try makePng(&buf, .{ .corrupt_adler = true }, &rgba_rows);
    try t.expectError(error.InvalidImage, image.decodePortable(a, png));
    var rows = rgba_rows;
    rows[0] = 9;
    png = try makePng(&buf, .{}, &rows);
    try t.expectError(error.InvalidImage, image.decodePortable(a, png));
    png = try makePng(&buf, .{}, rgba_rows[0..8]);
    try t.expectError(error.InvalidImage, image.decodePortable(a, png));
    png = try makePng(&buf, .{ .w = 1, .h = 1 }, &rgba_rows);
    try t.expectError(error.InvalidImage, image.decodePortable(a, png));
    png = try makePng(&buf, .{ .w = 0x7fffffff }, &rgba_rows);
    try t.expectError(error.ImageTooLarge, image.decode(a, png));
    png = try makePng(&buf, .{}, &rgba_rows);
    try t.expectError(error.InvalidImage, image.decodePortable(a, png[0 .. png.len - 1]));
    const bmp = try makeBmp(&buf);
    try t.expectError(error.InvalidImage, image.decodePortable(a, bmp[0..69]));
    std.mem.writeInt(u32, buf[10..14], 16, .little);
    try t.expectError(error.InvalidImage, image.decodePortable(a, bmp));
}

fn decodeAndResize(allocator: std.mem.Allocator, bytes: []const u8) !void {
    var img = try image.decodePortable(allocator, bytes);
    defer img.deinit(allocator);
    try image.downscaleToFit(allocator, &img, 1, 1);
}
fn decodeThumbnail(allocator: std.mem.Allocator, bytes: []const u8) !void {
    var img = try image.decodeToFit(allocator, bytes, 1, 1, null);
    defer img.deinit(allocator);
}

test "streaming PNG previews match full decode and area scaling for fractional ratios and alpha" {
    var storage: [1024]u8 = undefined;
    var rows: [9 * (1 + 11 * 4)]u8 = undefined;
    for (&rows, 0..) |*v, i| v.* = if (i % 45 == 0) 0 else @truncate(17 + i * 13);
    const png = try makePng(&storage, .{ .w = 11, .h = 9 }, &rows);
    for ([_][2]u32{ .{ 1, 1 }, .{ 3, 4 }, .{ 8, 6 }, .{ 10, 9 }, .{ 7, 100 }, .{ 100, 1 } }) |max| {
        var full = try image.decodePortable(a, png);
        defer full.deinit(a);
        try image.downscaleToFit(a, &full, max[0], max[1]);
        var original: [2]u32 = undefined;
        var preview = try image.decodeToFit(a, png, max[0], max[1], &original);
        defer preview.deinit(a);
        try t.expectEqual([2]u32{ 11, 9 }, original);
        try expectImage(preview, full.width, full.height, full.pixels);
        var stream = std.Io.Reader.fixed(png);
        var from_file = try image.decodePngPreview(a, &stream, png.len, max[0], max[1], &original);
        defer from_file.deinit(a);
        try expectImage(from_file, full.width, full.height, full.pixels);
    }
    try t.expectError(error.InvalidImage, image.decodeToFit(a, png, 0, 1, null));
    const bad = try makePng(&storage, .{ .corrupt_adler = true }, &rgba_rows);
    try t.expectError(error.InvalidImage, image.decodeToFit(a, bad, 1, 1, null));
}

test "portable decode and resize release every allocation after injected allocation failures" {
    var buf: [512]u8 = undefined;
    const png = try makePng(&buf, .{}, &rgba_rows);
    try t.checkAllAllocationFailures(a, decodeAndResize, .{png});
    try t.checkAllAllocationFailures(a, decodeThumbnail, .{png});
}

test "wire-default slot zero, retry after allocation failure, and outgoing frame_read" {
    var name_buf: [96]u8 = undefined;
    var msg = pool(try nameFor(&name_buf, false), "");
    msg.stride = 0;
    var writer = try shm.Writer.create(a, msg);
    defer writer.close();
    var reader = try shm.Reader.open(a, msg);
    defer reader.close();
    @memset(try writer.slot(0), 77);
    var event = try shm.parseJson(shm.EngineMsg, a, "{\"type\":\"shm_frame\",\"tab_id\":12,\"pool\":7,\"frame_id\":1,\"scale\":1,\"extra\":0}");
    defer event.deinit();
    try reader.selectFrame(event.value);
    var failed = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try t.expectError(error.OutOfMemory, reader.tryReadFrame(failed.allocator(), &out));
    const frame = (try reader.tryReadFrame(a, &out)).?;
    const expected: [16]u8 = @splat(77);
    try t.expectEqualSlices(u8, &expected, frame.pixels);
    const ack = try std.json.Stringify.valueAlloc(a, event.value.frameRead(), .{});
    defer a.free(ack);
    try t.expectEqualStrings("{\"type\":\"frame_read\",\"tab_id\":12,\"pool\":7,\"frame_id\":1}", ack);
    try t.expect(try reader.tryReadFrame(failed.allocator(), &out) == null);
    const hello: shm.HostMsg = .{ .type = "hello", .role = "surface", .shm_frames = true };
    const command = try std.json.Stringify.valueAlloc(a, hello, .{ .emit_null_optional_fields = false });
    defer a.free(command);
    try t.expectEqualStrings("{\"type\":\"hello\",\"role\":\"surface\",\"shm_frames\":true}", command);
}

test "portable PNG inflates long back-references across the DEFLATE history window" {
    const width = 20000;
    const row = try a.alloc(u8, width * 4 + 1);
    defer a.free(row);
    row[0] = 0;
    for (0..width) |x| row[1 + x * 4 ..][0..4].* = .{ 127, 0, 255, 128 };

    const flate = std.compress.flate;
    const window = try a.alloc(u8, flate.max_window_len);
    defer a.free(window);
    var data: [1024]u8 = undefined;
    var compressed = std.Io.Writer.fixed(&data);
    var deflate = try flate.Compress.init(&compressed, window, .zlib, .default);
    try deflate.writer.writeAll(row);
    try deflate.writer.writeAll(row);
    try deflate.finish();

    var storage: [1200]u8 = undefined;
    var png = std.Io.Writer.fixed(&storage);
    try png.writeAll("\x89PNG\r\n\x1a\n");
    const header = [_]u8{ 0, 0, 0x4e, 0x20, 0, 0, 0, 2, 8, 6, 0, 0, 0 };
    try chunk(&png, "IHDR", &header);
    try chunk(&png, "IDAT", compressed.buffered());
    try chunk(&png, "IEND", &.{});
    var img = try image.decodePortable(a, png.buffered());
    defer img.deinit(a);
    try t.expectEqual(@as(u32, width), img.width);
    for (0..width * 2) |i| try t.expectEqualSlices(u8, &.{ 64, 0, 128, 128 }, img.pixels[i * 4 ..][0..4]);
}

fn streamPngPreview(allocator: std.mem.Allocator, bytes: []const u8) !void {
    var input = std.Io.Reader.fixed(bytes);
    var original: [2]u32 = undefined;
    var img = try image.decodePngPreview(allocator, &input, bytes.len, 1, 1, &original);
    defer img.deinit(allocator);
}

test "file PNG previews validate split chunks, trailing metadata, CRCs and truncation" {
    var storage: [4096]u8 = undefined;
    const png = try makePng(&storage, .{}, &rgba_rows);
    try t.checkAllAllocationFailures(a, streamPngPreview, .{png});
    for (0..png.len) |n| {
        try t.expectError(error.InvalidImage, streamPngPreview(a, png[0..n]));
        var truncated = std.Io.Reader.fixed(png[0..n]);
        var original: [2]u32 = undefined;
        try t.expectError(error.InvalidImage, image.decodePngPreview(a, &truncated, png.len, 1, 1, &original));
    }
    for ([_]usize{ 32, 45, 57, 72, png.len - 13, png.len - 1 }) |idx| {
        storage[idx] ^= 1;
        try t.expectError(error.InvalidImage, streamPngPreview(a, png));
        storage[idx] ^= 1;
    }
    var extra: [8192]u8 = undefined;
    var writer = std.Io.Writer.fixed(&extra);
    try writer.writeAll(png[0 .. png.len - 12]);
    try chunk(&writer, "tEXt", "after the payload");
    try chunk(&writer, "IEND", &.{});
    const with_text = writer.buffered();
    try streamPngPreview(a, with_text);
    var cut = std.Io.Reader.fixed(with_text);
    var original: [2]u32 = undefined;
    try t.expectError(error.InvalidImage, image.decodePngPreview(a, &cut, with_text.len - 1, 1, 1, &original));
    extra[with_text.len - 13] ^= 1;
    try t.expectError(error.InvalidImage, streamPngPreview(a, with_text));
    writer.end -= 12;
    extra[writer.end - 1] ^= 1;
    try chunk(&writer, "IDAT", &.{});
    try chunk(&writer, "IEND", &.{});
    try t.expectError(error.InvalidImage, streamPngPreview(a, writer.buffered()));
    for ([_]PngSpec{ .{ .trailing_data = true }, .{ .corrupt_adler = true } }) |spec| {
        const bad = try makePng(&storage, spec, &rgba_rows);
        try t.expectError(error.InvalidImage, streamPngPreview(a, bad));
    }
    const indexed = try makePng(&storage, .{ .color = 3, .palette = &.{ 255, 0, 0, 0, 0, 255 }, .transparency = &.{ 128, 255 } }, &.{ 0, 0, 1, 0, 1, 0 });
    var src = std.Io.Reader.fixed(indexed);
    var got = try image.decodePngPreview(a, &src, indexed.len, 4, 4, &original);
    defer got.deinit(a);
    try t.expectEqual([2]u32{ 2, 2 }, original);
    try expectImage(got, 2, 2, &.{ 128, 0, 0, 128, 0, 0, 255, 255, 0, 0, 255, 255, 128, 0, 0, 128 });
}

test "local JPEG preview reads a checked descriptor and validates EOI across a buffer boundary" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: [4096]u8 = undefined;
    const jpeg = try makeJpegSize(&storage, 1027, 523);
    // A 32 KiB APP1 segment puts the scan near a different input page.
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    try bytes.appendSlice(a, &.{ 0xff, 0xd8, 0xff, 0xe1, 0x80, 0 });
    try bytes.appendNTimes(a, 0, 32766);
    try bytes.appendSlice(a, jpeg[2..]);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "input.jpg", .data = bytes.items });
    const file = try tmp.dir.openFile(t.io, "input.jpg", .{});
    defer file.close(t.io);
    var original: [2]u32 = undefined;
    var preview = try image.decodeJpegFilePreview(a, t.io, file, bytes.items.len, 71, 64, &original);
    defer preview.deinit(a);
    try t.expectEqual([2]u32{ 1027, 523 }, original);
    var memory = try image.decodeToFit(a, bytes.items, 71, 64, null);
    defer memory.deinit(a);
    try t.expectEqualSlices(u8, memory.pixels, preview.pixels);
    try t.expectError(error.InvalidImage, image.decodeJpegFilePreview(a, t.io, file, bytes.items.len - 1, 71, 64, &original));
    try t.expectError(error.InvalidImage, image.decodeJpegFilePreview(a, t.io, file, bytes.items.len + 1, 71, 64, &original));
}
