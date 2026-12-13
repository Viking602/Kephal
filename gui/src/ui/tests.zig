const std = @import("std");
const draw = @import("scene.zig");
const text = @import("text.zig");
const theme = @import("theme.zig");
const expect = std.testing.expect;
const eq = std.testing.expectEqual;
const a = std.testing.allocator;
test "FreeType CJK fallback, monospace, UTF-8 carets, wrap, ellipsis and live atlas coverage" {
    var e = try text.Engine.init(a);
    defer e.deinit();
    const spec = text.FontSpec{ .px = 20 };
    const cjk = try e.glyph('你', spec);
    const latin = try e.glyph('K', spec);
    try expect(cjk.glyph_id != 0 and latin.glyph_id != 0 and cjk.face_idx != latin.face_idx);
    const mono = text.FontSpec{ .px = 20, .mono = true };
    try eq((try e.glyph('i', mono)).advance, (try e.glyph('W', mono)).advance);
    const line_width = @ceil((try e.measure("你好 Kephal", spec, 0)).width);
    var layout = try e.layoutLines(a, "你好 Kephal\nVulkan", spec, line_width, .word, false);
    defer layout.deinit();
    try eq(@as(usize, 2), layout.metrics.line_count);
    try eq(@as(usize, 3), layout.caretIndexForX(0, layout.xForCaretIndex(0, 3)));
    const rects = try layout.selectionRects(a, 3, 15);
    defer a.free(rects);
    try eq(@as(usize, 2), rects.len);
    try expect((try e.measure("你好 Kephal", spec, 25)).line_count >= 3);
    var clipped = try e.layoutLines(a, "你好 Kephal", spec, 50, .none, true);
    defer clipped.deinit();
    try expect(clipped.lines.items[0].dots != null and clipped.metrics.width <= 50);
    const r = try draw.vk.Renderer.open(null, 128, 64, 1);
    defer r.close();
    var s = draw.Scene.init(a, 128, 64, .{ 0, 0, 0, 1 });
    defer s.deinit();
    var cache = draw.Cache{ .allocator = a };
    defer cache.deinit();
    try layout.emitGlyphs(&s, 0, 0, @splat(1));
    try e.prepare(r, &s);
    _ = try s.render(r, &cache, false);
    var pixels: [128 * 64 * 4]u8 = undefined;
    try r.readback(&pixels, 512);
    var n: usize = 0;
    for (0..128 * 64) |j| {
        if (pixels[j * 4] > 50) n += 1;
    }
    try expect(n > 150);
}
test "automatic last backdrop split, cache-hit BGRA parity and unchanged zero submissions" {
    const r = try draw.vk.Renderer.open(null, 160, 120, 1);
    defer r.close();
    var s = draw.Scene.init(a, 160, 120, .{ 0.2, 0.1, 0.6, 1 });
    defer s.deinit();
    var cache = draw.Cache{ .allocator = a };
    defer cache.deinit();
    try s.gradient(.{ 0, 0, 160, 120 }, 0, false, .{ 0, 0, 140, 110 }, &.{ .{ .at = 0, .color = @splat(1) }, .{ .at = 0.5, .color = .{ 1, 0, 0, 1 } }, .{ .at = 1, .color = .{ 0, 0, 1, 1 } } });
    try s.gradient(.{ 10, 10, 40, 40 }, -7, true, .{ 30, 30, 20, 0 }, &.{ .{ .at = 0, .color = @splat(1) }, .{ .at = 1, .color = .{ 0, 1, 0, 1 } } });
    try s.border(.{ 0, 0, 100, 80 }, 6, @splat(0), @splat(1), .{ 1, 2, 3, 4 }, true);
    try s.shadow(.{ 30, 40, 20, 16 }, 4, @splat(0.4), 3, .{ 31, 41, 16, 12 }, false);
    try s.shadow(.{ 30, 40, 20, 16 }, 4, @splat(0.4), 2, .{ 31, 41, 16, 12 }, true);
    try s.pushClip(.{ 2, 5, 120, 90 }, 24);
    try s.pushClip(.{ 10, 2, 90, 80 }, 16);
    try s.box(.{ 0, 0, 120, 100 }, -8, .{ 1, 0.5, 0, 0.3 });
    try s.popClip();
    try s.popClip();
    try s.hole(.{ 20, 30, 16, 16 }, 3);
    try s.backdropBlur(.{ 10, 10, 50, 55 }, 4, 3);
    try s.backdropGlass(.{ 12, 22, 138, 82 }, 14, theme.palette(.nebula, true), 1);
    try eq(draw.Mode.miss, try s.render(r, &cache, false));
    try std.testing.expect(r.stats.blur_passes > 0 and r.stats.blur_passes <= 4);
    try s.box(.{ 60, 54, 36, 16 }, 4, .{ 0.3, 1, 0.8, 0.8 });
    try eq(draw.Mode.hit, try s.render(r, &cache, false));
    try eq(@as(u32, 3), r.stats.mode);
    try eq(@as(u32, 0), r.stats.blur_passes);
    try eq(draw.Mode.unchanged, try s.render(r, &cache, false));
    try eq(@as(u64, 2), cache.submissions);
    var hit: [160 * 120 * 4]u8 = undefined;
    var ref: @TypeOf(hit) = undefined;
    try r.readback(&hit, 640);
    try r.begin();
    try s.renderWhole(r, false);
    try r.readback(&ref, 640);
    try std.testing.expectEqualSlices(u8, &hit, &ref);
}
test "retained new and old canvas textures feed exact theme wave SPIR-V" {
    const r = try draw.vk.Renderer.open(null, 128, 96, 1);
    defer r.close();
    var s = draw.Scene.init(a, 128, 96, .{ 1, 0, 0, 1 });
    defer s.deinit();
    var c = draw.Cache{ .allocator = a };
    defer c.deinit();
    try r.begin();
    const old = try s.captureCanvas(r, 1);
    s.clear = .{ 0, 1, 0, 1 };
    const new = try s.captureCanvas(r, 2);
    try s.themeWave(new, old, .{ 48, 48 }, 36, 0, @splat(0), @splat(0), 1, 1.5);
    _ = try s.render(r, &c, false);
    var px: [128 * 96 * 4]u8 = undefined;
    try r.readback(&px, 512);
    try eq([4]u8{ 0, 255, 0, 255 }, px[(48 * 128 + 48) * 4 ..][0..4].*);
    try eq([4]u8{ 0, 0, 255, 255 }, px[(48 * 128 + 115) * 4 ..][0..4].*);
}

test "automatic 1080p miss and hover hit GPU timestamps" {
    const w = 1920;
    const h = 1080;
    const r = try draw.vk.Renderer.open(null, w, h, 1);
    defer r.close();
    var cache = draw.Cache{ .allocator = a };
    defer cache.deinit();
    var misses: [7]u64 = undefined;
    var hits: [7]u64 = undefined;
    for (0..8) |pair| for (0..2) |hover| {
        var s = draw.Scene.init(a, w, h, if (pair % 2 == 0) .{ 0.13, 0.22, 0.56, 1 } else .{ 0.15, 0.24, 0.51, 1 });
        defer s.deinit();
        try s.box(.{ 720, 0, 440, h }, 0, .{ 0.95, 0.27, 0.11, 1 });
        try s.backdropGlass(.{ 48, 40, 1824, 1000 }, 36, theme.palette(.spring_missive, true), 1);
        try s.box(.{ 820, 520, 180, 44 }, 22, if (hover == 0) .{ 1, 0.9, 0.5, 0.8 } else .{ 0.25, 0.92, 0.8, 0.72 });
        const timer = draw.vk.FrameTimer.start();
        const mode = try s.render(r, &cache, false);
        const ns = try timer.finish(r);
        if (hover == 0) {
            try eq(draw.Mode.miss, mode);
            if (pair != 0) misses[pair - 1] = ns;
        } else {
            try eq(draw.Mode.hit, mode);
            try eq(@as(u32, 0), r.stats.blur_passes);
            if (pair != 0) hits[pair - 1] = ns;
        }
    };
    std.mem.sort(u64, &misses, {}, std.sort.asc(u64));
    std.mem.sort(u64, &hits, {}, std.sort.asc(u64));
    std.debug.print("Scene 1920x1080 | {s} median of 7 | miss {d} ns | hit {d} ns | 0 hit blur passes\n", .{ draw.vk.FrameTimer.source, misses[3], hits[3] });
}
test "atlas growth preserves existing layouts and color emoji channels on Vulkan" {
    var e = try text.Engine.init(a);
    defer e.deinit();
    e.mask.width = 32;
    e.mask.height = 32;
    const r = try draw.vk.Renderer.open(null, 128, 64, 1);
    defer r.close();
    var s = draw.Scene.init(a, 128, 64, .{ 0, 0, 0, 1 });
    defer s.deinit();
    var c = draw.Cache{ .allocator = a };
    defer c.deinit();
    var first = try e.layoutLines(a, "A", .{ .px = 22 }, 0, .none, false);
    defer first.deinit();
    try first.emitGlyphs(&s, 0, 0, @splat(1));
    try e.prepare(r, &s);
    _ = try s.render(r, &c, false);
    var previous: [128 * 64 * 4]u8 = undefined;
    try r.readback(&previous, 512);
    const old_handle = e.mask.handle;
    for (0x21..0x7f) |cp| _ = try e.glyph(@intCast(cp), .{ .px = 22 });
    try expect(e.mask.height > 32);
    const emoji = try e.glyph(0x1f600, .{ .px = 32 });
    try expect(emoji.glyph_id != 0);
    var other = try e.layoutLines(a, "😀", .{ .px = 32 }, 0, .none, false);
    defer other.deinit();
    try other.emitGlyphs(&s, 48, 0, @splat(1));
    try e.prepare(r, &s);
    try expect(old_handle != e.mask.handle);
    _ = try s.render(r, &c, false);
    var px: @TypeOf(previous) = undefined;
    try r.readback(&px, 512);
    var colored: usize = 0;
    for (0..64) |y| {
        try std.testing.expectEqualSlices(u8, previous[y * 512 ..][0..128], px[y * 512 ..][0..128]);
        for (48..128) |x| {
            const pixel = px[(y * 128 + x) * 4 ..][0..4];
            if (pixel[0] != pixel[2]) colored += 1;
        }
    }
    if (emoji.is_color) {
        try expect(e.color.handle != 0 and colored > 20);
    } else try eq(@as(usize, 0), colored);
    std.debug.print("Emoji glyph {d} | color {any} | {d} chromatic pixels\n", .{ emoji.glyph_id, emoji.is_color, colored });
}
test "scene images, nested masks and primitive pixel coverage; partial removes old bounds" {
    const r = try draw.vk.Renderer.open(null, 100, 80, 1);
    defer r.close();
    try r.begin();
    const upload = draw.vk.UploadRect{ .x = 0, .y = 0, .w = 1, .h = 1 };
    const red = try r.uploadImage(0, 1, 1, 2, upload, &.{ 255, 0, 0, 255 }, 4);
    const blue = try r.uploadImage(0, 1, 1, 3, upload, &.{ 255, 0, 0, 255 }, 4);
    var s = draw.Scene.init(a, 100, 80, @splat(0));
    defer s.deinit();
    var c = draw.Cache{ .allocator = a };
    defer c.deinit();
    try s.image(.{ 0, 0, 20, 20 }, 0, red, .{ 0, 0, 1, 1 }, 0);
    try s.image(.{ 20, 0, 20, 20 }, 0, blue, .{ 0, 0, 1, 1 }, 0);
    try s.pushClip(.{ 0, 24, 36, 36 }, 18);
    try s.pushClip(.{ 10, 30, 34, 32 }, 12);
    try s.box(.{ 0, 24, 50, 44 }, 0, .{ 0, 1, 0, 1 });
    try s.popClip();
    try s.popClip();
    try s.hole(.{ 16, 39, 9, 9 }, 2);
    try s.border(.{ 52, 0, 40, 26 }, 0, @splat(0), @splat(1), .{ 2, 3, 4, 5 }, false);
    try s.gradient(.{ 50, 32, 40, 40 }, 0, true, .{ 70, 52, 20, 0 }, &.{ .{ .color = .{ 1, 0, 0, 1 }, .at = 0 }, .{ .color = .{ 0, 0, 1, 1 }, .at = 1 } });
    _ = try s.render(r, &c, false);
    var px: [100 * 80 * 4]u8 = undefined;
    try r.readback(&px, 400);
    try eq([4]u8{ 0, 0, 255, 255 }, sample(&px, 100, 5, 5));
    try eq([4]u8{ 255, 0, 0, 255 }, sample(&px, 100, 25, 5));
    try eq([4]u8{ 0, 0, 0, 0 }, sample(&px, 100, 11, 31));
    try eq([4]u8{ 0, 255, 0, 255 }, sample(&px, 100, 26, 43));
    try eq(@as(u8, 0), sample(&px, 100, 20, 43)[3]);
    try eq(@as(u8, 255), sample(&px, 100, 55, 10)[3]);
    try eq(@as(u8, 0), sample(&px, 100, 60, 10)[3]);
    try expect(sample(&px, 100, 70, 52)[2] > 230 and sample(&px, 100, 89, 52)[0] > 230);
    try r.begin();
    _ = try r.uploadImage(red, 1, 1, 2, upload, &.{ 0, 255, 0, 255 }, 4);
    try eq(draw.Mode.partial, try s.render(r, &c, false));
    try r.readback(&px, 400);
    try eq([4]u8{ 0, 255, 0, 255 }, sample(&px, 100, 5, 5));
    _ = s.items.pop();
    try eq(draw.Mode.partial, try s.render(r, &c, false));
    try r.readback(&px, 400);
    try eq(@as(u8, 0), sample(&px, 100, 70, 52)[3]);
}
fn sample(data: []const u8, stride_pixels: usize, x: usize, y: usize) [4]u8 {
    return data[(y * stride_pixels + x) * 4 ..][0..4].*;
}

test "mixed inline spans retain their colors and shared baseline after shaping-cache eviction on Vulkan" {
    var e = try text.Engine.init(a);
    defer e.deinit();
    const r = try draw.vk.Renderer.open(null, 256, 80, 1);
    defer r.close();
    var s = draw.Scene.init(a, 256, 80, .{ 0, 0, 0, 1 });
    defer s.deinit();
    var cache = draw.Cache{ .allocator = a };
    defer cache.deinit();
    var line = try e.shapeInline(&.{
        .{ .text = "AV ", .spec = .{ .px = 24, .italic = true }, .color = .{ 1, 0, 0, 1 } },
        .{ .text = "构建", .spec = .{ .px = 26, .weight = .bold }, .color = .{ 0, 1, 0, 1 } },
        .{ .text = " 01", .spec = .{ .px = 18, .mono = true, .tnum = true }, .color = .{ 0, 0, 1, 1 } },
    });
    defer line.deinit();
    e.trimShapeCache();
    const baseline = 48;
    try line.emit(&s, 4, baseline, @splat(1));
    try e.prepare(r, &s);
    _ = try s.render(r, &cache, false);
    var pixels: [256 * 80 * 4]u8 = undefined;
    try r.readback(&pixels, 256 * 4);
    var covered = [_]usize{ 0, 0, 0 };
    for (0..80) |y| for (0..256) |x| {
        const pixel = pixels[(y * 256 + x) * 4 ..][0..4];
        for (0..3) |ch| if (pixel[ch] > 100 and pixel[(ch + 1) % 3] < 20) {
            covered[ch] += 1;
            try expect(draw.number(y) >= baseline - line.ascent - 1 and draw.number(y) <= baseline + line.descent + 1);
        };
    };
    for (covered) |count| try expect(count > 10);
}
