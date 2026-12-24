//! Keep small desktop allocations in libmalloc. Large transient buffers
//! (snapshot parsing, message updates and image staging) should not sit in
//! the macOS large-object cache once their owner has freed them.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

// The drawing arenas retain their working pages across frames. Return
// larger temporary layouts and snapshot buffers to the VM promptly instead
// of keeping multiple old sizes in malloc after a scroll or a long reply.
// 64 KiB = 4 Apple Silicon 16 KiB VM pages.
// Dispatch by length so frees work on any thread without an extra header.
const threshold = 64 << 10;
pub const allocator: Allocator = .{
    .ptr = undefined,
    .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free },
};

fn backing(len: usize) Allocator {
    return if (len >= threshold) std.heap.page_allocator else std.heap.c_allocator;
}

fn alloc(_: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
    return backing(len).rawAlloc(len, alignment, ra);
}

// Crossing the threshold must go through Allocator.realloc's allocate-copy-free
// fallback. Otherwise free would dispatch a pointer to the wrong allocator.
fn resize(_: *anyopaque, bytes: []u8, alignment: Alignment, len: usize, ra: usize) bool {
    if ((bytes.len >= threshold) != (len >= threshold)) return false;
    return backing(bytes.len).rawResize(bytes, alignment, len, ra);
}

fn remap(_: *anyopaque, bytes: []u8, alignment: Alignment, len: usize, ra: usize) ?[*]u8 {
    if ((bytes.len >= threshold) != (len >= threshold)) return null;
    return backing(bytes.len).rawRemap(bytes, alignment, len, ra);
}

fn free(_: *anyopaque, bytes: []u8, alignment: Alignment, ra: usize) void {
    backing(bytes.len).rawFree(bytes, alignment, ra);
}

test "desktop buffers preserve alignment and data across the page allocation threshold" {
    const t = std.testing;
    var bytes = try allocator.alignedAlloc(u8, .@"64", 128);
    defer allocator.free(bytes);
    @memset(bytes, 0xac);
    try t.expect(!allocator.resize(bytes, threshold));
    for ([_]usize{ threshold, 2 * threshold + 1, threshold, threshold - 1, 128 }) |len| {
        if ((len >= threshold) != (bytes.len >= threshold)) {
            try t.expect(allocator.remap(bytes, len) == null);
        }
        bytes = try allocator.realloc(bytes, len);
        try t.expect(std.mem.isAligned(@intFromPtr(bytes.ptr), 64));
        try t.expect(std.mem.allEqual(u8, bytes[0..128], 0xac));
        if (len >= threshold) try t.expect(std.mem.isAligned(@intFromPtr(bytes.ptr), std.heap.pageSize()));
    }
}
