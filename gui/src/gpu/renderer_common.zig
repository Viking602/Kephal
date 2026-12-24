//! Backend-independent damage processing and texture lifetime rules.
const std = @import("std");
const Scissor = @import("draw_types.zig").Scissor;

/// Subtract excluded pixels and previously covered rectangles. Drawing the
/// same pixel twice would blend translucent batches twice.
pub fn disjoint(alloc: std.mem.Allocator, fragments: *std.ArrayList(Scissor), result: *std.ArrayList(Scissor), boxes: []const Scissor, limit: Scissor, exclude: []const Scissor) ![]const Scissor {
    result.clearRetainingCapacity();
    for (boxes) |box| {
        const clipped = box.intersect(limit);
        if (clipped.empty()) continue;
        fragments.clearRetainingCapacity();
        try fragments.append(alloc, clipped);
        for ([_][]const Scissor{ exclude, result.items }) |taken| {
            for (taken) |existing| {
                if (fragments.items.len == 0) break;
                var i = fragments.items.len;
                while (i > 0) {
                    i -= 1;
                    const a = fragments.items[i];
                    const hit = a.intersect(existing);
                    if (hit.empty()) continue;
                    _ = fragments.swapRemove(i);
                    for (a.outside(hit)) |piece| if (!piece.empty()) {
                        try fragments.append(alloc, piece);
                    };
                }
            }
        }
        try result.appendSlice(alloc, fragments.items);
    }
    return result.items;
}

/// Retain at most 8 MiB of off-frame masks, newest frames first. The current
/// frame is never a victim of the byte limit. Vulkan uses one byte per pixel,
/// D3D11 and Core Animation use four. Clip keys exclude caller-owned images and canvases.
pub fn maskAgeLimit(r: anytype, max_idle: u64, pixel_bytes: u64) u64 {
    var ages: [31]u64 = @splat(0);
    var iter = r.textures.valueIterator();
    while (iter.next()) |entry| {
        if (entry.clip_key == null) continue;
        const age = r.frame -| entry.last_frame;
        if (age == 0 or age > max_idle) continue;
        ages[@min(age, ages.len - 1)] += @as(u64, entry.image.width) * entry.image.height * pixel_bytes;
    }
    var remaining: u64 = 8 << 20;
    for (ages[1..], 1..) |bytes, age| {
        if (bytes > remaining) return age - 1;
        remaining -= bytes;
    }
    return max_idle;
}

/// Collect handles in bounded batches so drop never invalidates a live iterator.
pub fn sweep(r: anytype, max_idle: u64, include_textures: bool, mask_pixel_bytes: u64) !void {
    const mask_age = maskAgeLimit(r, max_idle, mask_pixel_bytes);
    var stale: [64]u64 = undefined;
    while (true) {
        var n: usize = 0;
        var iter = r.textures.iterator();
        while (iter.next()) |e| {
            if (e.value_ptr.kind == .blurred) continue;
            if (!include_textures and e.value_ptr.kind == .texture) continue;
            const age = if (e.value_ptr.clip_key != null) mask_age else max_idle;
            if (r.frame -| e.value_ptr.last_frame > age) {
                stale[n] = e.key_ptr.*;
                n += 1;
                if (n == stale.len) break;
            }
        }
        if (n == 0) break;
        for (stale[0..n]) |handle| try r.drop(handle);
    }
}

test "damage clips to the surface, removes exclusions and covers each remaining pixel once" {
    const t = std.testing;
    var fragments: std.ArrayList(Scissor) = .empty;
    defer fragments.deinit(t.allocator);
    var damage: std.ArrayList(Scissor) = .empty;
    defer damage.deinit(t.allocator);
    const boxes = [_]Scissor{
        .{ .left = -3, .top = 0, .right = 8, .bottom = 10 },
        .{ .left = 5, .top = 0, .right = 12, .bottom = 12 },
    };
    const hole: Scissor = .{ .left = 2, .top = 2, .right = 9, .bottom = 8 };
    const full = Scissor.full(10, 10);
    const areas = try disjoint(t.allocator, &fragments, &damage, &boxes, full, &.{hole});
    var pixels: i64 = 0;
    for (areas, 0..) |area, i| {
        try t.expectEqual(area, area.intersect(full));
        try t.expect(area.intersect(hole).empty());
        for (areas[0..i]) |other| try t.expect(area.intersect(other).empty());
        pixels += area.pixels();
    }
    try t.expectEqual(full.pixels() - hole.pixels(), pixels);
    const empty = try disjoint(t.allocator, &fragments, &damage, &.{}, full, &.{});
    try t.expectEqual(0, empty.len);
}

test "sweep keeps pinned and recent entries across batches and canvas-only passes" {
    const t = std.testing;
    const Entry = struct {
        kind: enum { blurred, texture, canvas },
        last_frame: u64,
        clip_key: ?u64 = null,
        image: struct { width: u32 = 0, height: u32 = 0 } = .{},
    };
    const Resources = struct {
        textures: std.AutoHashMapUnmanaged(u64, Entry) = .empty,
        frame: u64 = 10,
        pub fn drop(r: *@This(), handle: u64) !void {
            try t.expect(r.textures.remove(handle));
        }
    };
    var r: Resources = .{};
    defer r.textures.deinit(t.allocator);
    for (0..70) |i| try r.textures.put(t.allocator, i, .{ .kind = .canvas, .last_frame = 0 });
    try r.textures.put(t.allocator, 70, .{ .kind = .texture, .last_frame = 1 });
    try r.textures.put(t.allocator, 71, .{ .kind = .blurred, .last_frame = 0 });
    try r.textures.put(t.allocator, 72, .{ .kind = .canvas, .last_frame = 7 });
    try sweep(&r, 3, false, 4);
    try t.expectEqual(3, r.textures.count());
    try sweep(&r, 3, true, 4);
    try t.expect(!r.textures.contains(70));
    try t.expect(r.textures.contains(71));
    try t.expect(r.textures.contains(72));
    for (0..4) |i| {
        try r.textures.put(t.allocator, i, .{
            .kind = .canvas,
            .last_frame = r.frame - i,
            .clip_key = i,
            .image = .{ .width = 1024, .height = 1024 },
        });
    }
    try sweep(&r, 3, false, 1);
    try t.expect(r.textures.contains(3));
    try sweep(&r, 3, false, 4);
    try t.expect(r.textures.contains(0));
    try t.expect(r.textures.contains(2));
    try t.expect(!r.textures.contains(3));
    try t.expect(r.textures.contains(72));
}
