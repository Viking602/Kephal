const std = @import("std");
const w = @import("widgets.zig");
const liquid = @import("liquid.zig");
const theme = @import("theme.zig");
const glass = @import("glass.zig");
const Rect = w.Rect;
const rect = w.rect;

pub const ToastKind = enum { info, success, warning, err };

pub const ToastItem = struct {
    pub const Kind = ToastKind;

    text: []const u8,
    /// A producer-owned identity survives text and deadline updates.
    id: ?u64 = null,
    /// Absolute monotonic time by which the unhovered toast has fully retracted.
    expires_at: f64 = 0,
    tone: w.Tone = .info,
    kind: ?ToastKind = null,
    /// The overlay clears the producer's flag after its hover-adjusted exit.
    active: ?*bool = null,
    /// Persistent toasts remain visible until dismissed or cleared (e.g. disconnect banner).
    persistent: bool = false,
    /// Optional semantic icon override (e.g. `.wifi` for reconnect toast).
    icon: ?w.IconId = null,
    /// Show a spinning loading icon and subtle progress shimmer while an operation is in progress.
    loading: bool = false,
    /// Optional inline action button label (e.g. "Retry" / "重试").
    action_label: []const u8 = "",
    /// Set to true when the user clicks the inline action button.
    action_clicked: ?*bool = null,

    fn semantic(item: ToastItem) ToastKind {
        return item.kind orelse switch (item.tone) {
            .success => .success,
            .warning => .warning,
            .danger => .err,
            else => .info,
        };
    }

    fn identity(item: ToastItem) u64 {
        if (item.id) |id| return id;
        const seed = if (item.persistent) 0x746f617374 else std.hash.Wyhash.hash(0x746f617374, std.mem.asBytes(&item.expires_at));
        return std.hash.Wyhash.hash(seed ^ @backingInt(item.semantic()), item.text);
    }
};

const Phase = enum(usize) { fresh, enter, hold, hover, leave, dismissed, refresh };
const enter_ms = 280;
const leave_ms = 220;
const resume_ms = 850;

fn drop(t: f32) f32 {
    const x = std.math.clamp(t, 0, 1) - 1;
    return 1 + 1.85 * x * x * x + 0.85 * x * x;
}

fn retract(t: f32) f32 {
    const x = std.math.clamp(t, 0, 1);
    return x * x * (0.4 + 0.6 * x);
}

fn millis(seconds: f64) usize {
    return std.math.lossyCast(usize, @round(seconds * 1000));
}

fn ratio(ms: usize, duration: f32) f32 {
    return @as(f32, @floatFromInt(ms)) / duration;
}

// Store only the phase, clock mark (ms) and manual exit amplitude in the
// context's per-widget memory. Its normal end-of-frame sweep owns their lifetime.
const Timing = struct {
    phase: Phase,
    mark: usize,
    leave_from: f32,

    fn load(m: *const @import("widget_context.zig").Memory) Timing {
        return .{ .phase = @fromBackingInt(@intCast(m.index)), .mark = m.first, .leave_from = m.scroll_x };
    }
    fn save(t: Timing, m: *@import("widget_context.zig").Memory) void {
        m.index = @backingInt(t.phase);
        m.first = t.mark;
        m.scroll_x = t.leave_from;
    }

    fn position(t: *Timing, now: usize, item: ToastItem, flat: bool, hovered: bool) f32 {
        const legacy = item.kind == null and item.expires_at > 0 and item.active == null;
        if (t.phase == .fresh) {
            t.mark = if (legacy) millis(item.expires_at) else now;
            t.phase = if (legacy) .hold else .enter;
            t.leave_from = 1;
        }
        if (t.phase == .enter or t.phase == .refresh) {
            const refreshing = t.phase == .refresh;
            const duration: usize = if (refreshing) 170 else enter_ms;
            const age = now -| t.mark;
            if (age < duration and !flat) {
                const pos = drop(ratio(age, @floatFromInt(duration)));
                return if (refreshing) 0.86 + 0.14 * pos else pos;
            }
            t.phase = .hold;
            const hold: usize = switch (item.semantic()) {
                .info, .success => 2300,
                .warning, .err => 3800,
            };
            t.mark += hold + (if (flat) @as(usize, 0) else duration + leave_ms);
        }
        if (t.phase == .hover and !hovered) {
            t.phase = .hold;
            t.mark = now + resume_ms + @as(usize, if (flat) 0 else leave_ms);
        }
        if (t.phase == .hold) {
            if (item.persistent) {
                if (hovered) t.phase = .hover;
            } else if (now >= t.mark) {
                t.phase = .dismissed;
            } else if (hovered) {
                t.phase = .hover;
            } else if (!flat and t.mark - now <= leave_ms) {
                t.phase = .leave;
            }
        }
        if (t.phase == .leave) {
            if (now < t.mark and !flat) return t.leave_from * (1 - retract(1 - ratio(t.mark - now, leave_ms)));
            t.phase = .dismissed;
        }
        return if (t.phase == .dismissed) 0 else 1;
    }
};

fn drawPill(c: *w.UiContext, r: Rect, item: ToastItem, accent: w.Color, icon: w.IconId, action_r: Rect, action_hot: bool, close: Rect, hot: bool, opacity: f32, scale_val: f32, swipe_dx: f32) !void {
    const first = c.scene.items.items.len;
    const first_clip = c.scene.clips.items.len;
    const rad: f32 = r.h * 0.5;
    const pal = c.palette;
    const moving = item.loading and !c.scheduler.reduce_motion and !c.paused();
    const pulse: f32 = if (moving) @floatCast(0.5 + 0.5 * @sin(c.now * 4.2)) else 0;
    const rim_alpha: f32 = if (item.loading)
        (if (pal.dark) 0.44 + 0.20 * pulse else 0.36 + 0.18 * pulse)
    else if (pal.dark) 0.38 else 0.30;

    // Authentic Liquid Glass toast surface (`GlassToaster`), frosted at 60% and crystal-clear at 100%.
    if (pal.glass_level > 0.005 and !theme.system_high_contrast) {
        try glass.paintOverlayGlass(c, r, rad, .popover);
        const wash_scale = 1.0 - theme.glassClearMix(pal.glass_level);
        const tint_wash = theme.withAlpha(accent, (if (pal.dark) 0.11 + 0.04 * pulse else 0.065 + 0.025 * pulse) * wash_scale);
        try c.border(r, rad, tint_wash, theme.withAlpha(accent, rim_alpha), 1);
        try glass.paintControlLens(c, r, rad, 0.52, 0, 0);
    } else {
        const q = c.pixels(r);
        var shadow = q;
        shadow[1] += 10 * c.scale;
        try c.scene.shadow(shadow, rad * c.scale, glass.liquidGlassShadow(pal), 14 * c.scale, q, false);
        const fill = theme.withAlpha(theme.mix(pal.panel_opaque, accent, if (pal.dark) 0.14 + 0.04 * pulse else 0.08 + 0.03 * pulse), 0.96);
        try c.border(r, rad, fill, theme.withAlpha(accent, rim_alpha), 1);
    }
    const badge = rect(r.x + 12, r.y + (r.h - 22) / 2, 22, 22);
    try c.box(badge, 11, theme.withAlpha(accent, (if (pal.dark) @as(f32, 0.18) else 0.14) + 0.08 * pulse));
    const glyph_rect = badge.inset(.all(4.25));
    if (item.loading) {
        const spin_icon: w.IconId = switch (icon) {
            .refresh, .refresh_cw, .rotate_cw => icon,
            else => .loader_circle,
        };
        const first_icon = c.scene.items.items.len;
        try c.icon(spin_icon, glyph_rect, accent);
        if (moving and c.scene.items.items.len > first_icon) {
            const angle: f32 = @floatCast(@mod(c.now, 0.9) / 0.9 * (2 * std.math.pi));
            const cx = (glyph_rect.x + glyph_rect.w * 0.5) * c.scale;
            const cy = (glyph_rect.y + glyph_rect.h * 0.5) * c.scale;
            const cs = @cos(angle);
            const sn = @sin(angle);
            c.scene.transformLast(.{ cs, -sn, cx - cs * cx + sn * cy }, .{ sn, cs, cy - sn * cx - cs * cy });
        }
    } else {
        try c.icon(icon, glyph_rect, accent);
    }
    const text_right = if (!action_r.isEmpty()) action_r.x - 8 else close.x - 8;
    var lines = try c.text.layoutLines(c.temp(), item.text, .{ .px = 12.5 * c.scale, .weight = w.numericWeight(580) }, @max(1, text_right - badge.right() - 9) * c.scale, .word, false);
    defer lines.deinit();
    lines.line_height = 12.5 * 1.38 * c.scale;
    const text_h = @as(f32, @floatFromInt(lines.metrics.line_count)) * lines.line_height;
    try lines.emitGlyphs(c.scene, (badge.right() + 9) * c.scale, (r.y + r.h / 2) * c.scale - text_h / 2, pal.text);
    if (!action_r.isEmpty()) {
        try c.border(action_r, 12, if (action_hot) theme.withAlpha(accent, 0.24) else theme.withAlpha(accent, 0.14), theme.withAlpha(accent, 0.36), 1);
        if (icon == .wifi_off) try c.icon(.refresh, rect(action_r.x + 8, action_r.y + 6.5, 11, 11), accent);
        try c.labelWeight(action_r.inset(.{ .left = if (icon == .wifi_off) 17 else 0 }), item.action_label, 11.5, w.numericWeight(600), accent, true);
    }
    if (hot) try c.box(close, 11, glass.glassHoverBg(pal));
    try c.icon(.x, close.inset(.all(5.25)), pal.text_muted);
    if (item.loading and r.w > 48) {
        const track = rect(r.x + 18, r.bottom() - 2.5, r.w - 36, 2.0);
        try c.box(track, 1, theme.withAlpha(accent, 0.14));
        const pill_w = @max(28, track.w * 0.34);
        const phase: f32 = if (moving) @floatCast(@mod(c.now, 1.35) / 1.35) else 0.35;
        const travel = track.w + pill_w;
        const start_x = track.x - pill_w + travel * phase;
        const vis_x = @max(track.x, start_x);
        const vis_r = @min(track.right(), start_x + pill_w);
        if (vis_r > vis_x + 1) {
            try c.box(rect(vis_x, track.y, vis_r - vis_x, track.h), 1, theme.withAlpha(accent, 0.78));
        }
    }
    // Apply spring arrive/leave scale, horizontal swipe offset, and opacity uniformly.
    c.scene.applyPoseAndOpacity(first, first_clip, swipe_dx * c.scale, 0, scale_val, scale_val, (r.x + r.w * 0.5) * c.scale, (r.y + r.h * 0.5) * c.scale, std.math.clamp(opacity, 0, 1));
}

pub fn paint(c: *w.UiContext, viewport: Rect, toasts: []const ToastItem) !void {
    const clip = viewport.intersect(c.viewport);
    if (toasts.len == 0 or clip.isEmpty()) return;
    try c.pushOverlay(null, false);
    defer c.popOverlay();
    c.layer.topmost = true;
    c.layer.motion_layer = .overlay;
    c.layer.clip = clip;
    try c.scene.pushClip(c.pixels(clip), 0);
    defer c.scene.popClip() catch unreachable;
    var y = viewport.y + 12;
    for (toasts, 0..) |item, index| {
        if (item.text.len == 0) continue;
        const key = item.identity();
        // Identical simultaneous notifications still get independent close buttons.
        var occurrence: usize = 0;
        for (toasts[0..index]) |older| if (older.identity() == key) {
            occurrence += 1;
        };
        const id = w.childId(key, occurrence);
        const slot = w.childId(0x746f617374736c74, if (item.active) |ptr| @intFromPtr(ptr) else index);
        const prev = c.state.get(slot);
        const track = try c.memory(slot);
        const content_hash = std.hash.Wyhash.hash(key ^ @backingInt(item.semantic()), item.text);
        const version = if (!item.persistent and item.id != null and item.expires_at > 0) std.hash.Wyhash.hash(content_hash, std.mem.asBytes(&item.expires_at)) else content_hash;
        const replacement = if (prev) |old| old.seen + 1 == c.serial and old.first != version and old.flag else false;
        track.first = @intCast(version);
        const old_seen = if (c.state.get(id)) |old| old.seen else 0;
        const m = try c.memory(id);
        var t = if (old_seen + 1 < c.serial or (prev != null and !prev.?.flag and prev.?.first != version)) Timing{ .phase = .fresh, .mark = 0, .leave_from = 1 } else Timing.load(m);
        if (replacement) t = .{ .phase = .refresh, .mark = millis(c.now), .leave_from = 1 };
        defer {
            c.state.getPtr(slot).?.flag = t.phase != .dismissed;
            t.save(c.state.getPtr(id).?);
            if (t.phase == .dismissed) if (item.active) |active| {
                active.* = false;
            };
        }
        const now = millis(c.now);
        const expiry = millis(item.expires_at);
        if (item.kind == null and item.active == null and item.expires_at > 0 and !item.persistent and t.phase == .fresh and now >= expiry) t.phase = .dismissed;
        if (t.phase == .dismissed) continue;
        const measured = try c.text.measure(item.text, .{ .px = 12.5 * c.scale, .weight = w.numericWeight(580) }, 0);
        const disconnect = item.id == std.hash.Wyhash.hash(0x776f726b, "toast.disconnect") or (item.persistent and item.semantic() == .warning);
        const action_w: f32 = if (item.action_label.len > 0) blk: {
            const am = try c.text.measure(item.action_label, .{ .px = 11.5 * c.scale, .weight = .medium }, 0);
            break :blk @max(52, am.width / c.scale + @as(f32, if (disconnect) 34 else 18));
        } else 0;
        const width = @min(std.math.clamp(viewport.w - 40, 220, 620), 87 + measured.width / c.scale + (if (action_w > 0) action_w + 10 else 0));
        const text_width = @max(1, width - 83 - (if (action_w > 0) action_w + 10 else 0));
        const wrapped = try c.text.measure(item.text, .{ .px = 12.5 * c.scale, .weight = w.numericWeight(580) }, text_width * c.scale);
        const height = @max(38, @as(f32, @floatFromInt(wrapped.line_count)) * 12.5 * 1.38 + 16);
        const target = rect(viewport.x + (viewport.w - width) / 2, y, width, height);
        if (target.intersect(clip).isEmpty()) continue;
        const close_id = w.childId(id, 0);
        const action_id = w.childId(id, 1);
        const fx_key = w.childId(id, 0x70a5);
        const hovered = c.hovered == id or c.hovered == close_id or (action_w > 0 and c.hovered == action_id);
        const pos = t.position(now, item, c.scheduler.reduce_motion, hovered);
        if (t.phase == .dismissed) {
            c.removeFx(fx_key);
            continue;
        }
        // Horizontal swipe-to-dismiss + spring arrive (`ARRIVE` ω=16, ζ=0.60 scaling 0.80 -> 1.0).
        var arrive_val: f32 = if (t.phase == .enter or t.phase == .refresh) pos else 1;
        var swipe_dx: f32 = 0;
        var fx_animating = false;
        const need_fx = !c.scheduler.reduce_motion and (t.phase == .enter or t.phase == .refresh or t.phase == .leave or c.pressed == id or c.fxGet(fx_key) != null);
        if (need_fx) {
            const fx_slot = try c.fx(fx_key, .{ .toast = .{} });
            const dt = @min(@max(0, c.now - fx_slot.last_now), 0.4);
            fx_slot.last_now = c.now;
            const tf = &fx_slot.payload.toast;
            if (!tf.arrive_initialized) {
                tf.arrive.snap(if (t.phase == .enter) 0 else if (t.phase == .refresh) 0.75 else 1);
                tf.arrive_initialized = true;
            }
            if (replacement) tf.arrive.snap(0.75);
            const arr_act = tf.arrive.step(1, liquid.press, dt, 0.008);
            arrive_val = std.math.clamp(tf.arrive.x, 0, 1.15);

            // Handle horizontal swipe drag on toast body (not on action/close buttons).
            for (c.events.items) |ev| {
                if (ev.target != id) continue;
                switch (ev.input) {
                    .down => |p| {
                        tf.swiping = true;
                        tf.swipe_down_x = p.x;
                        tf.swipe_vx = 0;
                    },
                    .move => |p| if (tf.swiping and ev.dragging) {
                        const prev_x = tf.swipe_x;
                        tf.swipe_x = p.x - tf.swipe_down_x;
                        if (dt > 0.001) tf.swipe_vx = (tf.swipe_x - prev_x) / @as(f32, @floatCast(dt));
                    },
                    .up => |p| if (tf.swiping) {
                        tf.swiping = false;
                        const dx = p.x - tf.swipe_down_x;
                        if ((@abs(dx) >= 64 or @abs(tf.swipe_vx) >= 280) and t.phase != .leave) {
                            tf.dismissed_dir = if (dx >= 0) 1 else -1;
                            t.phase = .leave;
                            t.mark = now + leave_ms;
                            t.leave_from = @min(1, pos);
                        }
                    },
                    .blur => tf.swiping = false,
                    else => {},
                }
            }
            if (c.pressed != id) tf.swiping = false;
            var sw_act = false;
            if (t.phase == .leave and tf.dismissed_dir != 0) {
                tf.swipe_x += tf.dismissed_dir * @as(f32, @floatCast(dt)) * 420;
                sw_act = true;
            } else if (!tf.swiping and (@abs(tf.swipe_x) > 0.1 or @abs(tf.swipe_vx) > 0.5)) {
                var sp = liquid.SpringF32{ .x = tf.swipe_x, .v = tf.swipe_vx };
                sw_act = sp.step(0, liquid.pull_release, dt, 0.15);
                tf.swipe_x = sp.x;
                tf.swipe_vx = sp.v;
            }
            swipe_dx = tf.swipe_x;
            fx_animating = (arr_act and (t.phase == .enter or t.phase == .refresh)) or sw_act;
            if (!fx_animating and t.phase == .hold and !tf.swiping and @abs(tf.swipe_x) <= 0.1 and tf.arrive.x == 1 and tf.arrive.v == 0) {
                c.removeFx(fx_key);
            }
        }
        const enter_dy: f32 = if (t.phase == .leave) 0 else -18 * (1 - std.math.clamp(pos, 0, 1));
        const r = rect(target.x, target.y + enter_dy, width, height);
        y += height + 8;
        if (pos > 0 and !r.intersect(clip).isEmpty()) {
            try c.region(id, r, false, .default);
            const close = rect(r.right() - 32, r.y + (r.h - 22) / 2, 22, 22);
            const press = try c.control(close_id, close, true);
            const action_r = if (action_w > 0) rect(close.x - action_w - 6, r.y + (r.h - 24) / 2, action_w, 24) else rect(0, 0, 0, 0);
            const action_press = if (action_w > 0) try c.control(action_id, action_r, true) else w.Interaction{};
            if (action_press.clicked) {
                if (item.action_clicked) |flag| flag.* = true;
            }
            if (press.clicked and t.phase != .leave) {
                if (c.scheduler.reduce_motion) {
                    t.phase = .dismissed;
                    c.requestFrame();
                    continue;
                }
                t.phase = .leave;
                t.mark = now + leave_ms;
                t.leave_from = @min(1, pos);
            }
            const accent, const default_icon: w.IconId = switch (item.semantic()) {
                .info => .{ c.palette.accent, .info },
                .success => .{ c.palette.success, .check_circle },
                .warning => .{ c.palette.warning, if (disconnect) .wifi_off else .alert_triangle },
                .err => .{ c.palette.danger, .alert_triangle },
            };
            const icon = item.icon orelse default_icon;
            // Exact `glass-toast.tsx`: arrives from scale 0.80 on spring {ω:16, ζ:0.60}, leaves growing slightly to 1.03.
            const scale_val: f32 = if (c.scheduler.reduce_motion)
                1.0
            else if (t.phase == .leave)
                1.0 + 0.03 * (1 - std.math.clamp(pos, 0, 1))
            else
                0.80 + 0.20 * arrive_val;
            const swipe_fade: f32 = 1 - @min(@as(f32, 0.55), @abs(swipe_dx) / 160.0);
            try drawPill(c, r, item, accent, icon, action_r, action_press.hovered, close, press.hovered, pos * swipe_fade, scale_val, swipe_dx);
        }
        // Only spin frames during active enter/leave/swipe motion; schedule a single OS wake during stationary hold!
        if (t.phase == .enter or t.phase == .refresh or t.phase == .leave or fx_animating) {
            c.animate();
        } else if (item.loading and !c.scheduler.reduce_motion) {
            c.animateAmbient();
        } else if (t.phase == .hold and !item.persistent) {
            const leave_in_ms = (t.mark -| (if (c.scheduler.reduce_motion) @as(usize, 0) else leave_ms)) -| now;
            if (leave_in_ms == 0) {
                c.animate();
            } else {
                c.scheduleWake(@as(f64, @floatFromInt(leave_in_ms)) / 1000.0);
            }
        }
    }
}

test "persistent toast keeps its retry target between pointer down and up" {
    const Fixture = struct {
        retried: bool = false,
        fn view(c: *w.UiContext, viewport: Rect) !void {
            const f: *@This() = @ptrCast(@alignCast(c.user_data.?));
            try paint(c, viewport, &.{.{
                .id = 42,
                .text = "Disconnected",
                .kind = .warning,
                .persistent = true,
                .expires_at = c.now + 3600,
                .action_label = "Retry",
                .action_clicked = &f.retried,
            }});
        }
    };
    const t = try @import("tester.zig").Tester.init(std.testing.allocator, 500, 160, false);
    defer t.deinit();
    var f = Fixture{};
    t.setView(Fixture.view, &f);
    try t.frame();
    try t.advance(140);
    try std.testing.expect(t.frameRequested());
    try t.advance(200);
    try std.testing.expect(!t.frameRequested());
    const action_id = w.childId(w.childId(42, 0), 1);
    const r = for (t.ctx.layout.regions.items) |hit| {
        if (hit.id == action_id) break hit.rect;
    } else return error.MissingRetry;
    const x = r.x + r.w / 2;
    const y = r.y + r.h / 2;
    try t.mouseDown(x, y);
    try t.advance(50);
    try t.mouseUp(x, y);
    try t.advance(50);
    try std.testing.expect(f.retried);
}

test "hold begins after entry and refresh settles from 86 percent" {
    for ([_]ToastKind{ .info, .err }, [_]usize{ 2300, 3800 }) |kind, hold| {
        const item = ToastItem{ .kind = kind, .text = "message" };
        var t = Timing{ .phase = .fresh, .mark = 0, .leave_from = 0 };
        try std.testing.expectEqual(@as(f32, 0), t.position(1000, item, false, false));
        try std.testing.expectEqual(@as(f32, 1), t.position(1280, item, false, false));
        _ = t.position(1279 + hold, item, false, false);
        try std.testing.expectEqual(Phase.hold, t.phase);
        _ = t.position(1280 + hold, item, false, false);
        try std.testing.expectEqual(Phase.leave, t.phase);
        try std.testing.expectEqual(@as(f32, 0), t.position(1500 + hold, item, false, false));
        t = .{ .phase = .refresh, .mark = 100, .leave_from = 1 };
        try std.testing.expectApproxEqAbs(@as(f32, 0.86), t.position(100, item, false, false), 0.0001);
        try std.testing.expectEqual(@as(f32, 1), t.position(270, item, false, false));
        try std.testing.expectEqual(@as(usize, 270 + leave_ms) + hold, t.mark);
    }
}

test "legacy toast on a modal presents during its hold and sleeps until its exit deadline" {
    const Fixture = struct {
        open: bool = true,
        fn paintFrame(c: *w.UiContext, viewport: Rect) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            _ = try w.glassModal(c, viewport, rect(8, 8, 280, 120), .{ .id = 77, .open = &self.open });
            try paint(c, viewport, &.{.{ .text = "Saved", .expires_at = 1 }});
        }
    };
    const a = std.testing.allocator;
    const tester = try @import("tester.zig").Tester.init(a, 320, 180, true);
    defer tester.deinit();
    var f = Fixture{};
    tester.setView(Fixture.paintFrame, &f);
    try tester.frame();
    const shown = try tester.readbackBGRA(a);
    defer a.free(shown);
    try std.testing.expectApproxEqAbs(@as(f64, 0.78), tester.ctx.next_wake_at, 0.002);
    try std.testing.expectEqual(@as(u32, 0), tester.ctx.animationRate());
    try tester.advance(800);
    try std.testing.expect(tester.ctx.animationRate() > 0);
    try tester.advance(300);
    const expired = try tester.readbackBGRA(a);
    defer a.free(expired);
    try std.testing.expect(!std.mem.eql(u8, shown, expired));
    try std.testing.expect(!tester.frameRequested());
    try std.testing.expectEqual(@as(f64, 0), tester.ctx.next_wake_at);
}

test "loading toast spins at ambient cadence and stops animating under reduce_motion" {
    const Fixture = struct {
        fn view(c: *w.UiContext, viewport: Rect) !void {
            try paint(c, viewport, &.{.{
                .id = 99,
                .text = "Restarting backend…",
                .kind = .info,
                .icon = .refresh_cw,
                .loading = true,
                .persistent = true,
            }});
        }
    };
    const tester = try @import("tester.zig").Tester.init(std.testing.allocator, 480, 140, false);
    defer tester.deinit();
    var f = Fixture{};
    tester.setView(Fixture.view, &f);
    try tester.frame();
    // Advance past the 280 ms drop-in phase into stationary persistent hold.
    try tester.advance(340);
    try std.testing.expect(tester.ctx.animationRate() > 0);
    // Reduce-motion keeps the persistent toast visible without spinning frames.
    tester.ctx.scheduler.reduce_motion = true;
    try tester.advance(50);
    try std.testing.expectEqual(@as(u32, 0), tester.ctx.animationRate());
}

test "toast supports horizontal swipe-to-dismiss and settles to 0 FPS once gone" {
    const Fixture = struct {
        active: bool = true,
        fn view(c: *w.UiContext, viewport: Rect) !void {
            const f: *@This() = @ptrCast(@alignCast(c.user_data.?));
            if (!f.active) return;
            try paint(c, viewport, &.{.{
                .id = 123,
                .text = "Swipe me away",
                .kind = .info,
                .persistent = true,
                .active = &f.active,
            }});
        }
    };
    const tester = try @import("tester.zig").Tester.init(std.testing.allocator, 480, 140, false);
    defer tester.deinit();
    var f = Fixture{};
    tester.setView(Fixture.view, &f);
    try tester.frame();
    for (0..24) |_| try tester.advance(16);
    try std.testing.expect(f.active);
    const toast_id = w.childId(123, 0);
    const r = for (tester.ctx.layout.regions.items) |hit| {
        if (hit.id == toast_id) break hit.rect;
    } else return error.MissingToast;
    const cx = r.x + r.w * 0.4;
    const cy = r.y + r.h * 0.5;
    try tester.mouseDown(cx, cy);
    try tester.advance(16);
    try tester.moveMouse(cx + 90, cy);
    try tester.advance(16);
    try tester.mouseUp(cx + 90, cy);
    for (0..30) |_| try tester.advance(16);
    try std.testing.expect(!f.active);
    try std.testing.expectEqual(@as(u32, 0), tester.ctx.animationRate());
}
