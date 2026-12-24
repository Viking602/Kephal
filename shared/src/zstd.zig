//! Thin bindings to the vendored kephal_zstd library used by KARC readers and writers.
const std = @import("std");
const Allocator = std.mem.Allocator;

extern "c" fn ZSTD_compressBound(srcSize: usize) usize;
extern "c" fn ZSTD_compress(dst: [*]u8, dstCapacity: usize, src: [*]const u8, srcSize: usize, compressionLevel: c_int) usize;
extern "c" fn ZSTD_getFrameContentSize(src: [*]const u8, srcSize: usize) u64;
extern "c" fn ZSTD_decompress(dst: [*]u8, dstCapacity: usize, src: [*]const u8, srcSize: usize) usize;
extern "c" fn ZSTD_isError(code: usize) c_uint;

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
