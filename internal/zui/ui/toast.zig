const std = @import("std");
const w = @import("widgets.zig");
const theme = @import("theme.zig");
const Rect = w.Rect;
const rect = w.rect;

pub const ToastKind = enum { info, success, warning, err };

pub const ToastItem = struct {
    pub const Kind = ToastKind;

    text: []const u8,
    /// Absolute monotonic time by which the unhovered toast has fully retracted.
    expires_at: f64,
    tone: w.Tone = .info,
    kind: ?ToastKind = null,
    /// The overlay clears the producer's flag after its hover-adjusted exit.
    active: ?*bool = null,

    fn semantic(item: ToastItem) ToastKind {
        return item.kind orelse switch (item.tone) {
            .success => .success,
            .warning => .warning,
            .danger => .err,
            else => .info,
        };
    }

    fn identity(item: ToastItem) u64 {
        const seed = std.hash.Wyhash.hash(0x746f617374, std.mem.asBytes(&item.expires_at));
        return std.hash.Wyhash.hash(seed ^ @backingInt(item.semantic()), item.text);
    }
};

const Phase = enum(usize) { fresh, enter, hold, hover, leave, dismissed };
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
        const expiry = millis(item.expires_at);
        if (t.phase == .fresh) {
            // Deadline-only legacy notices can first mount midway through their hold
            // (for example above a newly opened modal). Preserve that hold on mount.
            const hold_ms: usize = switch (item.semantic()) {
                .info, .success => 2300,
                .warning, .err => 3800,
            };
            const holding = item.kind == null and expiry -| now <= hold_ms + leave_ms;
            t.* = .{ .phase = if (holding) .hold else .enter, .mark = if (holding) expiry else now, .leave_from = 1 };
        }
        if (t.phase == .enter) {
            const age = now -| t.mark;
            if (now < expiry -| leave_ms and age < enter_ms and !flat) return drop(ratio(age, enter_ms));
            t.phase = .hold;
            t.mark = expiry;
        }
        if (t.phase == .hover and !hovered) {
            t.phase = .hold;
            t.mark = now + resume_ms + @as(usize, if (flat) 0 else leave_ms);
        }
        if (t.phase == .hold) {
            if (now >= t.mark) {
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

fn drawPill(c: *w.UiContext, r: Rect, item: ToastItem, accent: w.Color, icon: w.IconId, close: Rect, hot: bool, opacity: f32) !void {
    const first = c.scene.items.items.len;
    const rad = r.h / 2;
    const q = c.pixels(r);
    var shadow = q;
    shadow[1] += 10 * c.scale;
    try c.scene.shadow(shadow, rad * c.scale, c.palette.shadow, 9 * c.scale, q, false);
    try c.scene.backdropGlass(q, rad * c.scale, c.palette, c.scale);
    // The semantic tint preserves the frosted backdrop and the material's edge sheen.
    try c.border(r, rad, theme.withAlpha(accent, if (c.palette.dark) 0.14 else 0.08), theme.withAlpha(accent, if (c.palette.dark) 0.42 else 0.34), 1);
    const badge = rect(r.x + 12, r.y + (r.h - 22) / 2, 22, 22);
    try c.box(badge, 11, theme.withAlpha(accent, if (c.palette.dark) 0.18 else 0.14));
    try c.icon(icon, badge.inset(.all(4.25)), accent);
    try c.labelWeight(rect(badge.right() + 9, r.y, close.x - badge.right() - 17, r.h), item.text, 12.5, .semibold, c.palette.text, false);
    if (hot) try c.box(close, 11, c.palette.surface_hover);
    try c.icon(.x, close.inset(.all(5.25)), c.palette.text_muted);
    // Instance opacity also fades backdrop refraction, textured icons and gradient stops.
    for (c.scene.items.items[first..]) |*draw| draw.i.params[3] *= std.math.clamp(opacity, 0, 1);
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
    var y = viewport.y + 14;
    for (toasts, 0..) |item, index| {
        if (item.text.len == 0) continue;
        const key = item.identity();
        // Identical simultaneous notifications still get independent close buttons.
        var occurrence: usize = 0;
        for (toasts[0..index]) |older| if (older.identity() == key) {
            occurrence += 1;
        };
        const id = w.childId(key, occurrence);
        const m = try c.memory(id);
        var t = Timing.load(m);
        defer {
            t.save(m);
            if (t.phase == .dismissed) if (item.active) |active| {
                active.* = false;
            };
        }
        const now = millis(c.now);
        const expiry = millis(item.expires_at);
        if (t.phase == .fresh and now >= expiry) t.phase = .dismissed;
        if (t.phase == .dismissed) continue;
        const measured = try c.text.measure(item.text, .{ .px = 12.5 * c.scale, .weight = .semibold }, 0);
        const width = @min(@min(620, viewport.w), 83 + measured.width / c.scale);
        const target = rect(viewport.x + (viewport.w - width) / 2, y, width, 38);
        if (target.intersect(clip).isEmpty()) continue;
        const close_id = w.childId(id, 0);
        const hovered = c.hovered == id or c.hovered == close_id;
        const pos = t.position(now, item, c.scheduler.reduce_motion, hovered);
        if (t.phase == .dismissed) continue;
        const r = rect(target.x, target.y - 60 * (1 - pos), width, 38);
        y += 46;
        if (pos > 0 and !r.intersect(clip).isEmpty()) {
            try c.region(id, r, false, .default);
            const close = rect(r.right() - 32, r.y + 8, 22, 22);
            const press = try c.control(close_id, close, true);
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
            const accent, const icon: w.IconId = switch (item.semantic()) {
                .info => .{ c.palette.info, .info },
                .success => .{ c.palette.success, .check_circle },
                .warning => .{ c.palette.warning, .alert_triangle },
                .err => .{ c.palette.danger, .circle_alert },
            };
            try drawPill(c, r, item, accent, icon, close, press.hovered, pos);
        }
        if (t.phase != .hover) c.animate();
    }
}
