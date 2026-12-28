//! Exercise the same backdrop and retained sample change on all offscreen renderers.
const std = @import("std");
const draw = @import("draw_types.zig");

pub fn check(r: anytype) !void {
    const w = 160;
    const h = 80;
    try r.reserveSamples(1);

    // Stripes 16..22 pixels inside each edge are sampled again at the lip.
    const stripes = [_][4]f32{
        .{ 30, 24, 100, 6 }, .{ 30, 50, 100, 6 },
        .{ 26, 20, 6, 40 },  .{ 128, 20, 6, 40 },
    };
    const lip = [_]usize{ 8 * w + 80, 71 * w + 80, 40 * w + 10, 40 * w + 149 };
    const next = [_]usize{ 9 * w + 80, 70 * w + 80, 40 * w + 11, 40 * w + 148 };
    var inst = std.mem.zeroes([stripes.len + 1]draw.Instance);
    var batches = std.mem.zeroes([inst.len]draw.DrawBatch);
    for (&inst, &batches, 0..) |*i, *b, idx| {
        i.transform0[0] = 1;
        i.transform1 = .{ 0, 1, 0, 3 };
        i.params[3] = 1;
        b.start = @intCast(idx);
        b.count = 1;
        b.bounds = draw.Scissor.full(w, h);
        b.scissor = b.bounds;
    }
    for (stripes, 0..) |stripe, idx| {
        inst[idx].rect = stripe;
        inst[idx].color = .{ 0, 0, 0, 1 };
        batches[idx].classes = 2;
    }
    const lens = &inst[stripes.len];
    const batch = &batches[stripes.len];
    lens.rect = .{ 10, 8, 140, 64 };
    lens.radii = @splat(16);
    lens.inner = .{ 18, 28, 0, 1.5 };
    lens.color2 = .{ 0, 1, 1, 1 };
    lens.border = .{ 0.5, 0.866, 1, 0.28 };
    lens.uv = .{ 0, 0, w, h };
    lens.params = .{ 6, 0, 1, 1 };
    batch.effect_id = 1;
    batch.backdrop_index = 1;
    var bk = std.mem.zeroes(draw.Backdrop);
    bk.width = w;
    bk.height = h;
    bk.down.down = 1;
    bk.down.limit = .{ w - 1, h - 1 };
    bk.blur_h.limit = bk.down.limit;
    bk.blur_h.radius = 12;
    bk.blur_h.sigma = 4;
    bk.blur_h.dir = .{ 1, 0 };
    bk.blur_v = bk.blur_h;
    bk.blur_v.dir = .{ 0, 1 };
    var list = std.mem.zeroes(draw.DrawList);
    list.width = w;
    list.height = h;
    list.clear_rgba = @splat(1);
    list.instances = @ptrCast(&inst);
    list.instance_count = inst.len;
    list.batches = &batches;
    list.batch_count = batches.len;
    list.backdrops = @ptrCast(&bk);
    list.backdrop_count = 1;

    const initial = lens.*;
    for ([_]enum { regular, continuous, projected }{ .regular, .continuous, .projected }) |mode| {
        lens.* = initial;
        batch.flags = draw.retained_sample;
        if (mode == .continuous) {
            lens.radii = @splat(-16);
            batch.flags |= 1;
        } else if (mode == .projected) {
            // The same physical lens in a translated, scaled local space.
            lens.rect = .{ 0, 0, 280, 128 };
            lens.radii = @splat(32);
            lens.inner = .{ 36, 56, 0, 3 };
            lens.transform0 = .{ 0.5, 0, 10, 1 };
            lens.transform1 = .{ 0, 0.5, 8, 3 };
        }
        const raw = lens.*;
        bk.has_blur = 0;
        lens.resolveGlass(&bk);
        batch.shader_textures[1] = 1;
        try r.begin();
        try r.submitFrame(0, &list, null, &.{}, false);
        var pixels: [w * h][4]u8 = undefined;
        try r.readback(std.mem.asBytes(&pixels), w * 4);
        try std.testing.expectEqual([4]u8{ 0, 0, 0, 255 }, pixels[52 * w + 80]);
        try std.testing.expectEqual([4]u8{ 255, 255, 255, 255 }, pixels[36 * w + 80]);
        // The half-scale projection compresses the subpixel color separation.
        const expected_spread: i32 = if (mode == .projected) 83 else 159;
        for (next) |index| {
            const px = pixels[index];
            try std.testing.expect(@abs(@as(i32, px[0]) - px[2] - expected_spread) <= 5);
        }

        // Change the retained source to the same stroke under Gaussian frost.
        // A sharp sample leaking through even one channel at the lip is visible.
        lens.* = raw;
        bk.has_blur = 1;
        lens.resolveGlass(&bk);
        batch.shader_textures[1] = 2;
        try r.begin();
        try r.submitFrame(0, &list, null, &.{}, false);
        try r.readback(std.mem.asBytes(&pixels), w * 4);
        for (lip) |index| {
            const px = pixels[index];
            try std.testing.expectEqual(px[0], px[1]);
            try std.testing.expectEqual(px[0], px[2]);
            try std.testing.expect(@abs(@as(i32, px[0]) - 138) <= 4);
        }
        const center = pixels[52 * w + 80][1];
        try std.testing.expect(@abs(@as(i32, center) - 116) <= 4);

        // Tint the same filtered source. The curved edge lets more of the
        // blurred stripe through than the planar face, without a sharp copy.
        lens.* = raw;
        lens.color = .{ 1, 1, 1, 0.6 };
        lens.resolveGlass(&bk);
        try r.begin();
        try r.submitFrame(0, &list, null, &.{}, false);
        try r.readback(std.mem.asBytes(&pixels), w * 4);
        try std.testing.expect(@abs(@as(i32, pixels[52 * w + 80][1]) - 199) <= 4);
        for (lip) |index| {
            try std.testing.expect(@abs(@as(i32, pixels[index][1]) - 175) <= 4);
        }
    }

    // White headers and colored status marks passing under an 80% light
    // composer. Exercise the filtered face on the actual pixel pipeline.
    const colors = [_][4]f32{ .{ 1, 1, 1, 1 }, .{ 0, 0.8, 0, 1 }, .{ 1, 0, 0, 1 }, .{ 0, 0, 1, 1 } };
    for (colors, 0..) |color, idx| {
        inst[idx].rect = .{ @floatFromInt(idx * 40), 0, 40, h };
        inst[idx].color = color;
    }
    lens.* = initial;
    lens.color = .{ 1, 1, 1, 0.08 };
    lens.color2 = .{ 0.15, 0.975, 1, 0.97 };
    lens.resolveGlass(&bk);
    batch.flags = draw.retained_sample;
    batch.shader_textures[1] = 3;
    try r.begin();
    try r.submitFrame(0, &list, null, &.{}, false);
    var patches: [w * h][4]u8 = undefined;
    try r.readback(std.mem.asBytes(&patches), w * 4);
    const bgra = [_][4]u8{ .{ 249, 249, 249, 255 }, .{ 59, 209, 59, 255 }, .{ 57, 57, 245, 255 }, .{ 244, 56, 56, 255 } };
    for (bgra, [_]usize{ 27, 60, 100, 132 }) |expected, x| {
        for (patches[40 * w + x], expected) |v, target| {
            try std.testing.expect(@abs(@as(i32, v) - target) <= 3);
        }
    }
}
