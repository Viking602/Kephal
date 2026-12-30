//! Count successful backing allocations outside timed runs. This measures
//! requested live bytes, including arena headers, not process RSS or stack.
const std = @import("std");
const Alignment = std.mem.Alignment;
const Meter = @This();

backing: std.mem.Allocator,
live: usize = 0,
peak: usize = 0,
allocations: usize = 0,
resizes: usize = 0,

pub fn allocator(self: *Meter) std.mem.Allocator {
    return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
}

pub fn reset(self: *Meter) void {
    self.peak = self.live;
    self.allocations = 0;
    self.resizes = 0;
}

fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
    const self: *Meter = @ptrCast(@alignCast(ctx));
    const ptr = self.backing.rawAlloc(len, alignment, ra) orelse return null;
    self.allocations += 1;
    self.live += len;
    self.peak = @max(self.live, self.peak);
    return ptr;
}

fn resized(self: *Meter, old: usize, new: usize) void {
    self.resizes += 1;
    self.live = self.live - old + new;
    self.peak = @max(self.live, self.peak);
}

fn resize(ctx: *anyopaque, buf: []u8, alignment: Alignment, len: usize, ra: usize) bool {
    const self: *Meter = @ptrCast(@alignCast(ctx));
    if (!self.backing.rawResize(buf, alignment, len, ra)) return false;
    self.resized(buf.len, len);
    return true;
}

fn remap(ctx: *anyopaque, buf: []u8, alignment: Alignment, len: usize, ra: usize) ?[*]u8 {
    const self: *Meter = @ptrCast(@alignCast(ctx));
    const ptr = self.backing.rawRemap(buf, alignment, len, ra) orelse return null;
    self.resized(buf.len, len);
    return ptr;
}

fn free(ctx: *anyopaque, buf: []u8, alignment: Alignment, ra: usize) void {
    const self: *Meter = @ptrCast(@alignCast(ctx));
    self.backing.rawFree(buf, alignment, ra);
    self.live -= buf.len;
}
