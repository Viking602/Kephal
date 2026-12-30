//! Thin bindings to the vendored kephal_zstd library used by KARC readers and writers.
const std = @import("std");
const Allocator = std.mem.Allocator;

extern "c" fn ZSTD_compressBound(srcSize: usize) usize;
extern "c" fn ZSTD_compress(dst: [*]u8, dstCapacity: usize, src: [*]const u8, srcSize: usize, compressionLevel: c_int) usize;
extern "c" fn ZSTD_getFrameContentSize(src: [*]const u8, srcSize: usize) u64;
extern "c" fn ZSTD_decompress(dst: [*]u8, dstCapacity: usize, src: [*]const u8, srcSize: usize) usize;
extern "c" fn ZSTD_isError(code: usize) c_uint;

const ZSTD_DCtx = opaque {};
const ZSTD_inBuffer = extern struct {
    src: ?*const anyopaque,
    size: usize,
    pos: usize,
};
const ZSTD_outBuffer = extern struct {
    dst: ?*anyopaque,
    size: usize,
    pos: usize,
};

extern "c" fn ZSTD_createDCtx() ?*ZSTD_DCtx;
extern "c" fn ZSTD_freeDCtx(dctx: ?*ZSTD_DCtx) usize;
extern "c" fn ZSTD_decompressStream(zds: *ZSTD_DCtx, output: *ZSTD_outBuffer, input: *ZSTD_inBuffer) usize;
extern "c" fn ZSTD_DStreamOutSize() usize;

pub fn compressAlloc(a: Allocator, src: []const u8, level: c_int) ![]u8 {
    const bound = ZSTD_compressBound(src.len);
    const dst = try a.alloc(u8, bound);
    errdefer a.free(dst);
    const ptr: [*]const u8 = if (src.len > 0) src.ptr else "".ptr;
    const n = ZSTD_compress(dst.ptr, dst.len, ptr, src.len, level);
    if (ZSTD_isError(n) != 0) return error.ZstdCompressFailed;
    return a.realloc(dst, n);
}

pub fn decompressAlloc(a: Allocator, src: []const u8, max_bytes: usize) ![]u8 {
    if (src.len == 0) return a.alloc(u8, 0);
    const content_size = ZSTD_getFrameContentSize(src.ptr, src.len);
    // ZSTD_CONTENTSIZE_UNKNOWN = -1, ZSTD_CONTENTSIZE_ERROR = -2
    if (content_size == std.math.maxInt(u64) - 1) return error.ZstdInvalidFrame;
    if (content_size == std.math.maxInt(u64)) return error.ZstdUnknownSize;
    if (content_size > max_bytes) return error.ZstdTooLarge;
    const dst = try a.alloc(u8, @intCast(content_size));
    errdefer a.free(dst);
    const n = ZSTD_decompress(dst.ptr, dst.len, src.ptr, src.len);
    if (ZSTD_isError(n) != 0) return error.ZstdDecompressFailed;
    return a.realloc(dst, n);
}

/// Streaming decompression supporting unknown frame content sizes and concatenated zstd frames.
pub fn decompressStreamAlloc(a: Allocator, src: []const u8, max_bytes: usize) ![]u8 {
    if (src.len == 0) return a.alloc(u8, 0);
    const dctx = ZSTD_createDCtx() orelse return error.OutOfMemory;
    defer _ = ZSTD_freeDCtx(dctx);

    const chunk_len = @max(@as(usize, 64 * 1024), ZSTD_DStreamOutSize());
    const scratch = try a.alloc(u8, chunk_len);
    defer a.free(scratch);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    const known = ZSTD_getFrameContentSize(src.ptr, src.len);
    if (known != std.math.maxInt(u64) and known != std.math.maxInt(u64) - 1) {
        if (known > max_bytes) return error.ZstdTooLarge;
        try out.ensureTotalCapacity(a, @intCast(known));
    }

    var input = ZSTD_inBuffer{ .src = src.ptr, .size = src.len, .pos = 0 };
    var last_ret: usize = 0;
    while (input.pos < input.size or last_ret != 0) {
        var output = ZSTD_outBuffer{ .dst = scratch.ptr, .size = scratch.len, .pos = 0 };
        const before_in = input.pos;
        const ret = ZSTD_decompressStream(dctx, &output, &input);
        if (ZSTD_isError(ret) != 0) return error.ZstdDecompressFailed;
        if (output.pos > 0) {
            if (out.items.len + output.pos > max_bytes) return error.ZstdTooLarge;
            try out.appendSlice(a, scratch[0..output.pos]);
        }
        last_ret = ret;
        if (input.pos == before_in and output.pos == 0) {
            if (ret != 0) return error.ZstdTruncatedFrame;
            break;
        }
    }
    return out.toOwnedSlice(a);
}

test "decompressStreamAlloc decodes single and concatenated frames and honors max_bytes" {
    const t = std.testing;
    const part1 = try compressAlloc(t.allocator, "hello dubias ", 3);
    defer t.allocator.free(part1);
    const part2 = try compressAlloc(t.allocator, "model fingerprint!", 3);
    defer t.allocator.free(part2);

    const combined = try std.mem.concat(t.allocator, u8, &.{ part1, part2 });
    defer t.allocator.free(combined);

    const decoded = try decompressStreamAlloc(t.allocator, combined, 1024);
    defer t.allocator.free(decoded);
    try t.expectEqualStrings("hello dubias model fingerprint!", decoded);

    try t.expectError(error.ZstdTooLarge, decompressStreamAlloc(t.allocator, combined, 8));
}
