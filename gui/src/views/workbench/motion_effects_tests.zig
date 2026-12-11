const std = @import("std");
const b = @import("mod.zig");
const orb = b.thinking_orb;
const shimmer = @import("live_shimmer.zig");
const marquee = @import("composer_marquee.zig");
const Tester = b.ui.tester.Tester;
const a = std.testing.allocator;
const expect = std.testing.expect;
const eq = std.testing.expectEqual;
const rect = b.rect;

const View = enum { orb, shimmer, indicators, marquee, toast };
const Fixture = struct {
    t: *Tester,
    state: b.WorkbenchState,
    store: b.Store,
    view: View,
    phase: orb.OrbPhase = .thinking,
    runtime: []const u8 = "agy",
    active: bool = true,
    focused: bool = false,
    paused: bool = false,
    clipped: bool = false,
    marquee_state: marquee.MarqueeState = .{},
    notice: b.w.Toast = .{ .text = "Saved · 已保存", .expires_at = 3, .kind = .success },

    fn init(view: View) !Fixture {
        const t = try Tester.init(a, if (view == .marquee) 768 else 384, if (view == .marquee) 384 else 192, true);
        errdefer t.deinit();
        var store = try b.Store.init(a, "fx");
        errdefer store.deinit();
        return .{ .t = t, .state = try b.WorkbenchState.init(a), .store = store, .view = view };
    }
    fn deinit(f: *Fixture) void {
        f.state.deinit();
        f.store.deinit();
        f.t.deinit();
    }
    fn start(f: *Fixture) !void {
        f.t.setView(draw, f);
        try f.t.frame();
        const stats = f.t.lastStats();
        const gpu = std.mem.sliceTo(&stats.adapter_name, 0);
        try expect(gpu.len > 0);
    }
    fn toastView(c: *b.C, viewport: b.R) !void {
        const h: *Fixture = @ptrCast(@alignCast(c.user_data.?));
        try b.w.toastOverlay(c, viewport, &.{h.notice});
    }
    fn draw(c: *b.C, _: b.R) !void {
        const h: *Fixture = @ptrCast(@alignCast(c.user_data.?));
        if (h.paused) c.scheduler.modal_occludes_workbench = true;
        if (h.clipped) c.layer.clip = rect(0, 0, 1, 1);
        var f = b.Frame{ .c = c, .s = &h.state, .store = &h.store, .snap = .{}, .run = .{ .ID = "run", .State = "running" } };
        switch (h.view) {
            .orb => try orb.paintPhase(&f, rect(30, 28, 112, 112), h.runtime, h.phase, h.active),
            .shimmer => try shimmer.paintShimmerLabel(&f, rect(20, 22, 312, 48), "思考中 Thinking…", 24, .semibold, @splat(1), b.ui.theme.hex(0xd6faff), h.active),
            .indicators => {
                try shimmer.paintPulseDot(&f, 50, 70, 7, c.palette.accent, h.active);
                try shimmer.paintSpinningLoader(&f, rect(80, 50, 40, 40), c.palette.info, h.active);
            },
            .marquee => try marquee.paint(&f, border_rect, 18, &h.marquee_state, h.focused, h.active),
            .toast => unreachable,
        }
        if (h.paused) {
            try c.pushOverlay(null, true);
            c.popOverlay();
        }
    }

    fn idle(f: *Fixture) !void {
        try f.t.advance(123);
        try eq(@as(u32, 0), f.t.lastStats().draw_calls);
        try eq(b.ui.scene.Mode.unchanged, f.t.mode);
        try expect(!f.t.frameRequested());
        try eq(@as(f64, 0), f.t.ctx.next_wake_at);
    }
};
const border_rect = rect(22, 46, 300, 84);

fn rgbAt(t: *Tester, pixels: []const u8, x: usize, y: usize) [3]u8 {
    const offset = (y * t.width + x) * 4;
    return .{ pixels[offset + 2], pixels[offset + 1], pixels[offset] };
}

fn sum(rgb: [3]u8) usize {
    return @as(usize, rgb[0]) + rgb[1] + rgb[2];
}

test "RTX 5070 activity phases use only theme-tinted Kubai masks and animate only while live" {
    var f = try Fixture.init(.orb);
    defer f.deinit();
    f.active = false;
    try f.start();
    const t = f.t;
    const phases = [_]orb.OrbPhase{ .thinking, .tool_shell, .tool_edit, .tool_test, .tool_search, .tool_web, .streaming, .approval, .confirm, .tool_wait, .idle, .done, .error_state, .interrupted };
    var hashes: [phases.len]u64 = undefined;
    for ([_]bool{ false, true }) |dark| {
        t.ctx.palette = b.ui.theme.palette(if (dark) .graphite else .spring_missive, dark);
        for (phases, 0..) |phase, i| {
            f.phase = phase;
            f.active = false;
            try t.frame();
            try expect(!t.frameRequested());
            const pixels = try t.readbackBGRA(a);
            defer a.free(pixels);
            const hash = std.hash.Wyhash.hash(0, pixels);
            if (dark) try expect(hashes[i] != hash);
            for (hashes[0..i]) |other| try expect(other != hash);
            hashes[i] = hash;

            const colors = b.ui.kubai_motion.resolveThemeColors(t.ctx.palette, phase.semantic());
            var primary = false;
            var secondary = false;
            const parts = t.ctx.scene.items.items;
            try expect(parts.len >= 2 and parts.len <= 8);
            for (parts) |part| {
                try eq(@as(f32, 2), part.i.params[0]); // Only atlas masks, including the fill.
                const ink = part.i.color;
                primary = primary or std.mem.eql(f32, ink[0..3], colors.primary[0..3]);
                secondary = secondary or std.mem.eql(f32, ink[0..3], colors.secondary[0..3]);
            }
            try expect(primary and secondary);
            const bg = rgbAt(t, pixels, 0, 0);
            var covered: usize = 0;
            for (0..t.height) |y| for (0..t.width) |x| {
                const p = rgbAt(t, pixels, x, y);
                if (!std.mem.eql(u8, &p, &bg)) {
                    try expect(x >= 30 and x < 142 and y >= 28 and y < 140);
                    covered += 1;
                }
            };
            try expect(covered > 180 and covered < 112 * 112);
            f.active = true;
            try t.frame();
            try t.advance(120);
            const moving = try t.readbackBGRA(a);
            defer a.free(moving);
            const live = phase.isLive(true);
            try eq(live, t.frameRequested());
            try eq(@as(f64, 0), t.ctx.next_wake_at);
            try eq(live, hash != std.hash.Wyhash.hash(0, moving));
        }
    }
}

test "RTX 5070 live subagent freezes at the idle sparkles pose under a modal or reduced motion" {
    var f = try Fixture.init(.orb);
    defer f.deinit();
    f.phase = .idle;
    try f.start();
    const t = f.t;
    try f.idle();
    const idle = try t.readbackBGRA(a);
    defer a.free(idle);
    f.phase = .subagent;
    try t.advance(380);
    try expect(t.frameRequested() and t.ctx.next_wake_at == 0);
    const live = try t.readbackBGRA(a);
    defer a.free(live);
    try expect(!std.mem.eql(u8, idle, live));
    for ([_]f64{ 120, 144, 165, 240, 360 }) |hz| {
        const previous = t.ctx.scene.items.items[0].i.transform0;
        try t.advance(1000 / hz);
        try expect(t.frameRequested() and t.ctx.next_wake_at == 0);
        try expect(!std.meta.eql(previous, t.ctx.scene.items.items[0].i.transform0));
    }
    for ([_]bool{ true, false }) |modal| {
        f.paused = modal;
        t.ctx.scheduler.reduce_motion = !modal;
        try t.frame();
        try f.idle();
        const still = try t.readbackBGRA(a);
        defer a.free(still);
        try std.testing.expectEqualSlices(u8, idle, still);
    }
    t.ctx.scheduler.reduce_motion = false;
    f.clipped = true;
    try t.frame();
    try eq(@as(usize, 0), t.ctx.scene.items.items.len);
    try f.idle();
}

fn glyphRangeEnergy(t: *Tester, pixels: []const u8, q: [4]f32) usize {
    var energy: usize = 0;
    const x0: usize = @intFromFloat(q[0]);
    const y0: usize = @intFromFloat(q[1]);
    for (y0..y0 + @as(usize, @intFromFloat(q[3]))) |y| for (x0..x0 + @as(usize, @intFromFloat(q[2]))) |x| {
        energy += sum(rgbAt(t, pixels, x, y));
    };
    return energy;
}

test "RTX 5070 raised-cosine shimmer crosses CJK and Latin glyphs on the shared clock" {
    var f = try Fixture.init(.shimmer);
    defer f.deinit();
    f.store.connected = true;
    try f.start();
    const t = f.t;
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), shimmer.shimmerPhaseAt(-1.2), 0.00001);
    try eq(@as(f32, 1), shimmer.shimmerAlpha(0.1, 0.1, 1));
    try std.testing.expectApproxEqAbs(@as(f32, 0.775), shimmer.shimmerAlpha(0.21, 0, 1), 0.00001);
    try eq(@as(f32, 1), shimmer.shimmerAlpha(0.9, 0, 0));
    try eq(@as(f32, 0.55), shimmer.shimmerAlpha(1, shimmer.shimmerCenter(0.8), 1));

    var energy: [2][2]usize = undefined;
    for ([_]f64{ 240, 960 }, 0..) |ms, j| {
        try t.advance(ms);
        try expect(t.frameRequested() and t.ctx.next_wake_at == 0);
        const pixels = try t.readbackBGRA(a);
        defer a.free(pixels);
        const items = t.ctx.scene.items.items;
        try expect(items.len >= 10);
        // paintShimmerLabel lays the text out with tabular figures; measure
        // with the same spec so the mask positions agree with the product.
        const measured = try t.ctx.text.measure("思考中 Thinking…", .{ .px = 24, .weight = .semibold, .tnum = true }, 0);
        const center = shimmer.shimmerCenter(if (j == 0) 0.1 else 0.5);
        // Verify the shader ink at device-pixel centers against interpolation
        // between the two surrounding design stops.
        for (items) |draw| {
            const q = draw.i.rect;
            const x = std.math.clamp((q[0] + q[2] / 2 - 20) / measured.width, 0, 1) * 16;
            const lo = @floor(x);
            const a0 = shimmer.shimmerAlpha(lo / 16, center, 1);
            const a1 = shimmer.shimmerAlpha(@min(16, lo + 1) / 16, center, 1);
            try std.testing.expectApproxEqAbs(a0 + (a1 - a0) * (x - lo), draw.i.color[3], 0.0001);
            try eq(@as(f32, 1), draw.i.color[0]);
        }
        energy[j] = .{ glyphRangeEnergy(t, pixels, .{ 20, 22, 24, 48 }), glyphRangeEnergy(t, pixels, .{ 20 + measured.width - 20, 22, 20, 48 }) };
    }
    try expect(energy[0][0] > energy[1][0] and energy[0][1] < energy[1][1]);
    std.debug.print("\n  first/last glyph RGB sums at 0.1 and 0.5: {any}", .{energy});
    try t.advance(600);
    try expect(t.frameRequested() and t.ctx.next_wake_at == 0);
    try t.advance(601);
    try expect(t.frameRequested() and t.ctx.next_wake_at == 0);
    f.active = false;
    try t.advance(4);
    try expect(t.frameRequested() and t.ctx.next_wake_at == 0);
    try t.advance(280);
    try expect(!t.frameRequested() and t.ctx.next_wake_at == 0);
    f.active = true;
    try t.advance(280);
    f.active = false;
    try t.advance(4);
    try expect(t.frameRequested());
    // Disconnect mid-fade. The former live indicator parks on the next paint.
    f.store.connected = false;
    try t.advance(4);
    try expect(!t.frameRequested() and t.ctx.next_wake_at == 0);
    try t.frame();
    for (t.ctx.scene.items.items) |it| try eq(@as(f32, 1), it.i.color[3]);
    const solid = try t.readbackBGRA(a);
    defer a.free(solid);
    try f.idle();
    f.active = true;
    t.ctx.scheduler.reduce_motion = true;
    try t.frame();
    const reduced = try t.readbackBGRA(a);
    defer a.free(reduced);
    try std.testing.expectEqualSlices(u8, solid, reduced);
    try f.idle();
    t.ctx.scheduler.reduce_motion = false;
    f.clipped = true;
    try t.frame();
    try eq(@as(usize, 0), t.ctx.scene.items.items.len);
    try f.idle();
}

test "RTX 5070 pulse and loader breathe and rotate, then resolve to dot and Kubai loader" {
    var f = try Fixture.init(.indicators);
    defer f.deinit();
    try f.start();
    const first = try f.t.readbackBGRA(a);
    defer a.free(first);
    try f.t.advance(380);
    try expect(f.t.frameRequested() and f.t.ctx.next_wake_at == 0);
    const next = try f.t.readbackBGRA(a);
    defer a.free(next);
    for ([_][4]f32{ .{ 34, 54, 32, 32 }, .{ 80, 50, 40, 40 } }) |q| {
        try expect(glyphRangeEnergy(f.t, first, q) != glyphRangeEnergy(f.t, next, q));
    }
    f.t.ctx.scheduler.reduce_motion = true;
    try f.t.frame();
    try eq(@as(usize, 2), f.t.ctx.scene.items.items.len);
    try expect(f.t.ctx.scene.items.items[1].classes == 16);
    try f.idle();
}

fn peakAt(t: *Tester, pixels: []const u8, phase: f32) usize {
    const p = marquee.perimeterPoint(border_rect, 18, phase);
    const cx: usize = @intFromFloat(@round(p.x * t.scale));
    const cy: usize = @intFromFloat(@round(p.y * t.scale));
    var peak: usize = 0;
    for (cy - 2..cy + 3) |y| for (cx - 2..cx + 3) |x| {
        peak = @max(peak, sum(rgbAt(t, pixels, x, y)));
    };
    return peak;
}

test "RTX 5070 composer focus sweep, steady rim and opposing comets at three DPI scales" {
    var f = try Fixture.init(.marquee);
    defer f.deinit();
    f.active = false;
    f.focused = true;
    try f.start();
    const t = f.t;
    try t.advance(400);
    const sweeping = try t.readbackBGRA(a);
    defer a.free(sweeping);
    const u: f32 = 0.4 / 2.6;
    const head = 0.84 + 0.6 * u * u * (3 - 2 * u) + 0.4 * u;
    try expect(peakAt(t, sweeping, head) > 380);
    try expect(t.frameRequested());
    try t.advance(2300);
    try expect(f.marquee_state.focus_start == null and !t.frameRequested());
    try f.idle();
    const settled = try t.readbackBGRA(a);
    defer a.free(settled);
    try expect(peakAt(t, sweeping, head) > peakAt(t, settled, head) + 50);

    f.active = true;
    for ([_]f32{ 1, 1.5, 2 }) |dpi| {
        t.scale = dpi;
        try t.advance(400);
        const phase: f32 = 0.84 + @as(f32, @floatCast(@mod(t.ctx.workbench_time, 2.6) / 2.6));
        const pixels = try t.readbackBGRA(a);
        defer a.free(pixels);
        const bright = [2]usize{ peakAt(t, pixels, phase), peakAt(t, pixels, phase + 0.5) };
        const gap = peakAt(t, pixels, phase + 0.15);
        try expect(bright[0] > gap + 160 and bright[1] > gap + 120);
        try expect(t.frameRequested());
        try eq(rgbAt(t, pixels, 0, 0), rgbAt(t, pixels, @intFromFloat(140 * dpi), @intFromFloat(80 * dpi)));
        std.debug.print("\n  {d:.1}x head/opposing/gap RGB sums: {d}/{d}/{d}", .{ dpi, bright[0], bright[1], gap });
    }
    t.ctx.scheduler.reduce_motion = true;
    try t.frame();
    try f.idle();
    t.ctx.scheduler.reduce_motion = false;
    f.paused = true;
    try t.frame();
    try f.idle();
    f.paused = false;
    f.clipped = true;
    try t.frame();
    try eq(@as(usize, 0), t.ctx.scene.items.items.len);
    try f.idle();
}

fn pill(t: *Tester) !b.R {
    // The toast owns the outer hit region and its close/action controls.
    for (t.ctx.layout.regions.items) |region| {
        if (region.rect.h >= 38 and region.rect.w > 80) return region.rect;
    }
    return error.MissingToast;
}

test "RTX 5070 toast enters, holds on hover, retracts, dismisses and expires" {
    var f = try Fixture.init(.toast);
    defer f.deinit();
    f.t.setView(Fixture.toastView, &f);
    try f.t.frame();
    const t = f.t;
    try t.advance(75);
    const entering = try pill(t);
    try expect(entering.y < 12 and t.frameRequested());
    try t.advance(205);
    const r = try pill(t);
    try std.testing.expectApproxEqAbs(@as(f32, 12), r.y, 0.01);
    try std.testing.expectApproxEqAbs(b.num(t.width) * 0.5, r.x + r.w * 0.5, 0.01);
    try eq(@as(u32, 0), t.lastStats().blur_passes);
    const pixels = try t.readbackBGRA(a);
    defer a.free(pixels);
    const bg = rgbAt(t, pixels, 0, 0);
    var badge: usize = 0;
    var letters: usize = 0;
    for (24..43) |y| {
        const left: usize = @intFromFloat(r.x);
        for (left + 14..left + 32) |x| {
            const rgb = rgbAt(t, pixels, x, y);
            if (rgb[1] > bg[1] +| 70 and rgb[1] > rgb[0] +| 30) badge += 1;
        }
        for (left + 43..@as(usize, @intFromFloat(r.right())) - 37) |x| {
            if (sum(rgbAt(t, pixels, x, y)) > 430) letters += 1;
        }
    }
    try expect(badge > 6 and letters > 30);
    std.debug.print("\n  centered {d:.1}x{d:.1} DIP pill, {d} blur passes, {d} success-icon and {d} text pixels", .{ r.w, r.h, t.lastStats().blur_passes, badge, letters });
    try t.moveMouse(r.x + 22, 32);
    try t.frame();
    try t.advance(3300);
    _ = try pill(t);
    try f.idle();
    try t.moveMouse(1, 170);
    try t.frame();
    try t.advance(950);
    const leaving = try pill(t);
    try expect(leaving.y < r.y and t.frameRequested());
    try t.advance(125);
    try expect(t.ctx.scene.items.items.len == 0);
    try f.idle();

    f.notice = .{ .text = "Disk full", .expires_at = t.clock.now() + 3, .kind = .err };
    try t.frame();
    try t.advance(300);
    const second = try pill(t);
    try t.click(second.right() - 21, second.y + 19);
    try t.frame();
    try t.advance(111);
    try expect((try pill(t)).y < second.y);
    try t.advance(110);
    try eq(@as(usize, 0), t.ctx.scene.items.items.len);
    try f.idle();

    // Legacy immutable caller with a new deadline and a legacy warning tone.
    f.notice = .{ .text = "Retry", .expires_at = t.clock.now() + 1, .tone = .warning };
    t.ctx.scheduler.reduce_motion = true;
    try t.frame();
    try eq(@as(f32, 12), (try pill(t)).y);
    try t.advance(1100);
    try eq(@as(usize, 0), t.ctx.scene.items.items.len);
    try f.idle();
}
