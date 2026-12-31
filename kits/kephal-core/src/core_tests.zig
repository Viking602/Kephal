const std = @import("std");
const geo = @import("geometry.zig");
const motion = @import("motion.zig");
const layout = @import("layout.zig");
const scrolling = @import("virtual_list.zig");
const editing = @import("editor_core.zig");
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const near = std.testing.expectApproxEqAbs;

test "rectangle clipping and hit coordinates share half-open bounds" {
    const rect: geo.Rect = .{ .x = -2, .y = 4, .w = 20, .h = 30 };
    const viewport: geo.Rect = .{ .x = 0, .y = 0, .w = 10, .h = 12 };
    const visible: geo.Rect = .{ .x = 0, .y = 4, .w = 10, .h = 8 };
    try equal(rect, geo.Rect.fromZui(rect.toZui()));
    try equal(rect, (geo.Rect{ .x = 200, .y = 10, .w = 30 }).united(rect));
    try equal(visible, rect.clipTo(viewport));
    try equal(visible, viewport.intersect(rect));
    try expect(visible.contains(.{ .x = 0, .y = 4 }));
    try expect(!visible.contains(.{ .x = 10, .y = 4 }));
    try expect(!visible.contains(.{ .x = 0, .y = 12 }));
    try expect(rect.intersect(.{ .x = rect.right(), .y = 4, .w = 1, .h = 1 }).isEmpty());
    try equal(rect, rect.united(.{}));
    try equal(geo.Rect{ .x = -2, .w = 20, .h = 34 }, rect.@"union"(viewport));
}

test "asymmetric edges, corner radii and colors" {
    const bounds: geo.Rect = .{ .x = -5, .y = 5, .w = 80, .h = 90 };
    const edges: geo.Edges = .{ .top = 1, .right = 2, .bottom = 3, .left = 4 };
    try equal(geo.Rect{ .x = -1, .y = 6, .w = 74, .h = 86 }, bounds.inset(edges));
    try equal(bounds, bounds.inset(edges).outset(edges));
    try expect(bounds.inset(.all(100)).isEmpty());
    try equal(@as(f32, 8), geo.Radii.all(8).bottom_left);
    const color = geo.Color.hex(0xff800040);
    try equal(@as(f32, 1), color.r);
    try equal(@as(f32, 0), color.b);
    try near(@as(f32, 128.0 / 255.0), color.g, 1e-6);
    try near(@as(f32, 64.0 / 255.0), color.premul().r, 1e-6);
    try equal(color.a, color.premul().a);
}

test "spring trajectory is independent of how a frame is split" {
    for ([_]f64{ 5, 20, 42 }) |damping| {
        var one = motion.Spring.init(-20);
        one.stiffness = 100;
        one.damping = damping;
        one.velocity = 3;
        one.setTarget(40);
        var many = one;
        try expect(one.step(0.2));
        for (0..20) |_| _ = many.step(0.01);
        try near(one.value, many.value, 1e-10);
        try near(one.velocity, many.velocity, 1e-9);
    }
}

test "a small spring keeps its precision and velocity through a reversal" {
    var spring = motion.Spring.init(0);
    spring.epsilon = 1e-6;
    spring.setTarget(0.0001);
    try expect(spring.step(0.01));
    try expect(spring.value > 0 and spring.value < spring.target);
    const before = spring.value;
    spring.setTarget(-0.0001);
    try expect(spring.step(0.001));
    try expect(spring.value > before);
    for (0..300) |_| {
        if (!spring.step(1.0 / 60.0)) break;
    }
    try expect(!spring.active);
    try equal(spring.target, spring.value);
    try equal(@as(f64, 0), spring.velocity);
}

test "springs reach exact rest for all damping regimes and wake on retarget" {
    for ([_]f64{ 5, 20, 42, 0 }) |damping| {
        var spring = motion.Spring.init(5);
        spring.stiffness = 100;
        spring.damping = damping;
        spring.setTarget(-12.25);
        try expect(spring.step(0));
        for (0..3000) |_| {
            if (!spring.step(1.0 / 120.0)) break;
        }
        try expect(!spring.active);
        try equal(spring.target, spring.value);
        try equal(@as(f64, 0), spring.velocity);
        try expect(!spring.step(100));
        spring.setTarget(9);
        try expect(spring.active);
        spring.snap();
        try equal(@as(f64, 9), spring.value);
        try expect(!spring.active);
        spring.setTarget(-800);
        try expect(!spring.step(1e308));
        try equal(@as(f64, -800), spring.value);
    }
}

test "tweens sample their easing and converge at the exact endpoint" {
    const curves = [_]motion.Easing{ .linear, .easeOutCubic, .easeInOutCubic, motion.cubicBezier(0.2, 0.5, 0.8, 1), .themeWaveEase };
    for (curves) |curve| {
        var tween = motion.Tween.init(20, 10, 0.5, curve);
        var clock: motion.TestClock = .{};
        try expect(tween.step(clock.advance(0.125)));
        try near(20 - 10 * curve.sample(0.25), tween.value, 1e-9);
        try expect(!tween.step(clock.advance(1)));
        try equal(@as(f64, 10), tween.value);
        try equal(@as(f64, 1.125), clock.now());
        tween.retarget(-1, 0, curve);
        try expect(!tween.active);
        try equal(@as(f64, -1), tween.value);
    }
    const curve = motion.cubicBezier(0, 1, 0, 1);
    // At parameter 1/2 the x coordinate is 1/8 and the y coordinate is 7/8.
    try near(@as(f64, 0.875), curve.sample(0.125), 1e-9);
    try near(@as(f64, 0.125), motion.cubicBezier(1, 0, 1, 0).sample(0.875), 1e-9);
    try near(@as(f64, 1e-4), motion.cubicBezier(0, 1.0 / 3.0, 0, 2.0 / 3.0).sample(1e-12), 1e-12);
    // With opposing x handles, x(0.505) = 0.5000005 even though the
    // vertical position has already advanced almost 0.75%.
    const flat = motion.cubicBezier(1, 0, 0, 1);
    try near(@as(f64, 0.50749975), flat.sample(0.5000005), 1e-10);
    try near(@as(f64, 0.49250025), flat.sample(0.4999995), 1e-10);
    try expect(motion.Easing.sample(.easeOutBack, 0.8) > 1);
    try equal(@as(f64, 0), curve.sample(-1));
    try equal(@as(f64, 1), curve.sample(3));
}

test "a fully opaque cover suppresses only workbench frames until uncovered" {
    var scheduler = motion.FrameScheduler.init(std.testing.allocator);
    defer scheduler.deinit();
    const orb = 431;
    const settings = 77;
    try scheduler.register(orb, .workbench, true);
    try expect(scheduler.frameRequested());
    scheduler.workbench_occluded = true;
    try scheduler.register(settings, .overlay, true);
    try expect(scheduler.isPaused(.workbench));
    try expect(!scheduler.isPaused(.overlay));
    var entrance = motion.Tween.init(0, 1, 0.25, .easeOutCubic);
    for (0..2) |_| {
        try expect(scheduler.frameRequested());
        scheduler.setActive(settings, entrance.step(0.125));
    }
    try expect(!scheduler.frameRequested());
    scheduler.workbench_occluded = false;
    try expect(scheduler.frameRequested());
    scheduler.reduce_motion = true;
    try expect(scheduler.isPaused(.overlay));
    try expect(!scheduler.frameRequested());
    scheduler.reduce_motion = false;
    try expect(scheduler.frameRequested());
}

test "scheduler handles moving, canceling and reusing an animation ID" {
    var guard = motion.OccludedMotionGuard.init(std.testing.allocator);
    defer guard.deinit();
    guard.workbench_occluded = true;
    try guard.register(1, .workbench, true);
    try guard.register(1, .overlay, true);
    try expect(guard.frameRequested());
    try guard.register(1, .overlay, true);
    guard.setActive(1, false);
    guard.setActive(1, false);
    try expect(!guard.frameRequested());
    guard.setActive(1, true);
    try guard.register(2, .overlay, true);
    guard.unregister(1);
    try expect(guard.frameRequested());
    guard.unregister(2);
    guard.unregister(2);
    guard.workbench_occluded = false;
    try expect(!guard.frameRequested());
}

test "composer preedit reflows a bottom-following timeline without committing text" {
    var editor = try editing.EditorCore.init(std.testing.allocator, .{});
    defer editor.deinit();
    var timeline = scrolling.VirtualList.init(std.testing.allocator);
    defer timeline.deinit();
    timeline.setEstimatedHeight(20);
    try timeline.setItemCount(100);
    timeline.setStickToBottom(true);
    const panel_height = 200;
    try editor.insertText("abc");
    const initial = editor.visualMetrics(1, 3, 4, 16);
    const before = timeline.visibleRange(panel_height - initial.height, 0);
    try equal(@as(usize, 100), before.last);
    try equal(@as(f64, 1816), timeline.scroll_y);

    editor.imeStart();
    try editor.imeUpdate("世界", "世界".len);
    const composed = editor.visualMetrics(1, 3, 4, 16);
    const during = timeline.visibleRange(panel_height - composed.height, 0);
    try equal(@as(f32, 32), composed.height);
    try equal(@as(f64, 1832), timeline.scroll_y);
    try equal(before.last, during.last);
    try std.testing.expectEqualStrings("abc", editor.text());
    timeline.updateItemHeight(99, 27);
    try equal(@as(f64, 1839), timeline.scroll_y);

    editor.imeCancel();
    const canceled = editor.visualMetrics(1, 3, 4, 16);
    _ = timeline.visibleRange(panel_height - canceled.height, 0);
    try equal(initial, canceled);
    try equal(@as(f64, 1823), timeline.scroll_y);
}

test "editor measurement drives floating composer layout and hit bounds" {
    const Adapter = struct {
        fn measure(context: ?*anyopaque, available: geo.Size) geo.Size {
            const editor: *editing.EditorCore = @ptrCast(@alignCast(context.?));
            const columns: usize = @intFromFloat(@max(1, @floor(available.w / 8)));
            const metrics = editor.visualMetrics(1, 3, columns, 16);
            return .{ .w = available.w, .h = metrics.height };
        }
    };
    var editor = try editing.EditorCore.init(std.testing.allocator, .{});
    defer editor.deinit();
    try editor.insertText("ab中cd");
    var children = [_]layout.Node{.{ .id = 7, .focusable = true, .cursor = .text, .measure = Adapter.measure, .context = &editor }};
    var root: layout.Node = .{ .style = .{ .layout = .{ .stack = .{ .align_y = .end } } }, .children = &children };
    var engine = layout.Engine.init(std.testing.allocator);
    defer engine.deinit();
    try engine.layout(&root, .{ .w = 32, .h = 80 });
    try equal(geo.Rect{ .y = 48, .w = 32, .h = 32 }, children[0].rect);
    try expect(engine.hitTest(0, 47) == null);
    try equal(layout.CursorKind.text, engine.hitTest(0, 48).?.cursor);
    try equal(@as(?u64, 7), engine.focusNext(false));

    try engine.layout(&root, .{ .w = 64, .h = 80 });
    try equal(geo.Rect{ .y = 64, .w = 64, .h = 16 }, children[0].rect);
    try expect(engine.hitTest(0, 48) == null);
}

test "failed IME commit preserves the document, selection, preedit and redo branch" {
    const Scenario = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var editor = try editing.EditorCore.init(allocator, .{});
            defer editor.deinit();
            try editor.setText("Hi\n世界");
            editor.moveDocEnd(false);
            try editor.insertText("!");
            try expect(try editor.undo());
            editor.setSelection(9, 3);
            editor.imeStart();
            try editor.imeUpdate("你好", 3);
            editor.imeCommit("第一行\n第二行\n第三行") catch |err| {
                try std.testing.expectEqualStrings("Hi\n世界", editor.text());
                try equal(@as(usize, 9), editor.anchor);
                try equal(@as(usize, 3), editor.caret);
                try equal(@as(usize, 2), editor.lineCount());
                try equal(@as(usize, 3), editor.lineStart(1));
                try std.testing.expectEqualStrings("你好", editor.composition().?.preedit);
                try expect(editor.canRedo());
                return err;
            };
            try std.testing.expectEqualStrings("Hi\n第一行\n第二行\n第三行", editor.text());
            try expect(editor.composition() == null);
            try expect(!editor.canRedo());
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Scenario.run, .{});
}
