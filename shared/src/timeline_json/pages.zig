//! Backing allocator for independently owned Parsed results. Workers and
//! the UI can exchange released blocks. At most 16 MiB stays idle.
//! No values, pointers into live results, or structural indexes are reused.
//! The owner must outlive the results and stop all users before deinit.
const std = @import("std");
const Pages = @This();
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

// Use size classes so a small change in the payload still reuses the page.
// Arena nodes need only pointer alignment. Other alignments pass through.
const Page = struct { size: usize };
// One block per power of two from 64 B through 256 KiB uses less than
// 512 KiB total. Large inputs share just one additional slot. Medium
// allocations outside those classes pass directly to the backing heap.
const min_size = 512 << 10;
const max_size = (16 << 20) - min_size;
const quantum = 64 << 10;
const lower_power = 6;
const upper_power = 18;
const Slot = std.atomic.Value(?*Page);
comptime {
    const small_limit = (1 << (upper_power + 1)) - (1 << lower_power);
    std.debug.assert(max_size + small_limit <= 16 << 20);
    std.debug.assert((1 << lower_power) >= @sizeOf(Page));
    std.debug.assert(max_size % quantum == 0);
}

backing: Allocator,
idle: Slot = .init(null),
small: [upper_power - lower_power + 1]Slot = @splat(.init(null)),

pub fn init(backing: Allocator) Pages {
    return .{ .backing = backing };
}

pub fn allocator(self: *Pages) Allocator {
    return .{ .ptr = self, .vtable = &.{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    } };
}

pub fn deinit(self: *Pages) void {
    if (self.idle.swap(null, .acq_rel)) |page| self.drop(page, @returnAddress());
    for (&self.small) |*slot| if (slot.swap(null, .acq_rel)) |page| self.drop(page, @returnAddress());
    self.* = undefined;
}

fn class(len: usize, alignment: Alignment) usize {
    if (len > max_size or alignment.toByteUnits() > @alignOf(Page)) return 0;
    if (len <= 1 << upper_power) return std.math.ceilPowerOfTwoAssert(usize, @max(len, 1 << lower_power));
    if (len < min_size) return 0;
    return std.mem.alignForward(usize, len, quantum);
}

inline fn slotFor(self: *Pages, size: usize) *Slot {
    if (size >= min_size) return &self.idle;
    return &self.small[@ctz(size) - lower_power];
}

fn drop(self: *Pages, page: *Page, ra: usize) void {
    self.backing.rawFree(@as([*]u8, @ptrCast(page))[0..page.size], .of(Page), ra);
}

fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
    const self: *Pages = @ptrCast(@alignCast(ctx));
    const size = class(len, alignment);
    if (size == 0) return self.backing.rawAlloc(len, alignment, ra);
    // Only the thread that took the page may inspect its header.
    if (self.slotFor(size).swap(null, .acq_rel)) |page| {
        if (page.size == size) return @ptrCast(page);
        self.drop(page, ra);
    }
    return self.backing.rawAlloc(size, .of(Page), ra);
}

fn resize(ctx: *anyopaque, buf: []u8, alignment: Alignment, len: usize, ra: usize) bool {
    const self: *Pages = @ptrCast(@alignCast(ctx));
    const old = class(buf.len, alignment);
    if (old != class(len, alignment)) return false;
    if (old != 0) return true;
    return self.backing.rawResize(buf, alignment, len, ra);
}

fn remap(ctx: *anyopaque, buf: []u8, alignment: Alignment, len: usize, ra: usize) ?[*]u8 {
    const self: *Pages = @ptrCast(@alignCast(ctx));
    const old = class(buf.len, alignment);
    if (old != class(len, alignment)) return null;
    if (old != 0) return buf.ptr;
    return self.backing.rawRemap(buf, alignment, len, ra);
}

fn free(ctx: *anyopaque, buf: []u8, alignment: Alignment, ra: usize) void {
    const self: *Pages = @ptrCast(@alignCast(ctx));
    const size = class(buf.len, alignment);
    if (size == 0) return self.backing.rawFree(buf, alignment, ra);
    const page: *Page = @ptrCast(@alignCast(buf.ptr));
    page.* = .{ .size = size };
    if (self.slotFor(size).swap(page, .acq_rel)) |old| self.drop(old, ra);
}

test "live pages stay independent and only one freed large block is kept" {
    const t = std.testing;
    var pages = init(t.allocator);
    defer pages.deinit();
    const a = pages.allocator();
    const one = try a.alloc(u8, min_size + 10);
    defer a.free(one);
    @memset(one, 123);
    const two = try a.alloc(u8, min_size + 20);
    const address = @intFromPtr(two.ptr);
    try t.expect(a.resize(two, min_size + 40));
    const resized = two.ptr[0 .. min_size + 40];
    try t.expect(!a.resize(resized, 2 * min_size));
    try t.expect(a.remap(resized, 2 * min_size) == null);
    a.free(resized);
    const again = try a.alloc(u8, min_size + 500);
    try t.expectEqual(address, @intFromPtr(again.ptr));
    @memset(again, 55);
    a.free(again);
    const other = try a.alloc(u8, 2 * min_size);
    a.free(other);
    try t.expectEqual(2 * min_size, pages.idle.load(.acquire).?.size);
    const aligned = try a.alignedAlloc(u8, .@"64", 2 * min_size);
    a.free(aligned);
    try t.expectEqual(2 * min_size, pages.idle.load(.acquire).?.size);
    try t.expectEqual(@as(usize, 0), class(max_size + 1, .of(Page)));
    for (one) |byte| if (byte != 123) return error.OverwroteLiveAllocation;
}

test "small class reuse, alignment and the total idle bound" {
    const t = std.testing;
    var pages = init(t.allocator);
    defer pages.deinit();
    const a = pages.allocator();

    const short = try a.alloc(u8, 65);
    const addr = @intFromPtr(short.ptr);
    try t.expect(a.resize(short, 127));
    const wide = short.ptr[0..127];
    try t.expect(!a.resize(wide, 129));
    try t.expect(a.remap(wide, 129) == null);
    const smaller = a.remap(wide, 97) orelse return error.NoRemap;
    a.free(smaller);
    const reuse = try a.alloc(u8, 80);
    try t.expectEqual(addr, @intFromPtr(reuse.ptr));
    a.free(reuse);
    for (lower_power..upper_power + 1) |p| {
        const n = @as(usize, 1) << @intCast(p);
        const b = try a.alloc(u8, n - 1);
        @memset(b, 0x36);
        a.free(b);
    }
    try t.expectEqual(@as(usize, 0), class(300 << 10, .of(Page)));
    try t.expectEqual(@as(usize, 0), class(2048, .@"64"));
    var idle: usize = 0;
    for (&pages.small) |*slot| idle += slot.load(.acquire).?.size;
    try t.expect(idle + max_size <= 16 << 20);
}

test "concurrent workers only receive returned storage" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const Job = struct {
        a: Allocator,
        tag: u8,
        ok: bool = false,
        fn run(job: *@This()) void {
            for (0..192) |i| {
                const size: usize = if (i % 32 == 0) min_size + 1 else if (i % 3 == 0) 1024 else (@as(usize, 1) << @intCast(6 + i % 9)) - 3;
                const first = job.a.alloc(u8, size) catch return;
                defer job.a.free(first);
                @memset(first, job.tag);
                const other = job.a.alloc(u8, size) catch return;
                @memset(other, job.tag + 1);
                job.a.free(other);
                if (i % 3 == 0) std.Thread.yield() catch {};
                for (first) |byte| if (byte != job.tag) return;
            }
            job.ok = true;
        }
    };
    var pages = init(std.testing.allocator);
    defer pages.deinit();
    var jobs: [4]Job = undefined;
    {
        var threads: [jobs.len]std.Thread = undefined;
        var launched: usize = 0;
        defer for (threads[0..launched]) |thread| thread.join();
        for (&jobs, 0..) |*job, i| {
            job.* = .{ .a = pages.allocator(), .tag = @intCast(2 * i + 11) };
            threads[i] = try std.Thread.spawn(.{}, Job.run, .{job});
            launched += 1;
        }
    }
    for (jobs) |job| try std.testing.expect(job.ok);
}
