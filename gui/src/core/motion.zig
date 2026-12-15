//! Time is explicit and measured in seconds. Hosts advance visible layers
//! with the current frame delta, so hidden time never accumulates on resume.
const std = @import("std");

pub const Spring = struct {
    value: f64,
    target: f64,
    velocity: f64 = 0,
    stiffness: f64 = 240,
    damping: f64 = 28,
    mass: f64 = 1,
    epsilon: f64 = 0.001,
    active: bool = false,

    pub fn init(value: f64) Spring {
        return .{ .value = value, .target = value };
    }

    /// SwiftUI / MyGo perceptual spring constructor from duration (seconds), bounce, and epsilon.
    pub fn fromDurationBounce(value: f64, duration_s: f64, bounce: f64, precision: f64) Spring {
        const dur = positive(duration_s, 0.25);
        const w = 2.0 * std.math.pi / dur;
        const zeta = if (bounce < 0) 1.0 / (1.0 + bounce) else 1.0 - bounce;
        return .{
            .value = value,
            .target = value,
            .stiffness = w * w,
            .damping = 2.0 * zeta * w,
            .epsilon = positive(precision, 0.001),
        };
    }

    pub fn setTarget(s: *Spring, target: f64) void {
        s.target = target;
        s.active = s.value != target or s.velocity != 0;
    }

    pub fn snap(s: *Spring) void {
        s.value = s.target;
        s.velocity = 0;
        s.active = false;
    }

    /// Exact damped oscillator solution for a constant target across dt.
    /// Nonpositive physical parameters select their default positive values.
    pub fn step(s: *Spring, dt: f64) bool {
        if (!s.active or !(dt > 0) or !std.math.isFinite(dt)) return s.active;
        const mass = positive(s.mass, 1);
        const k = positive(s.stiffness, 240) / mass;
        const a = positive(s.damping, 28) / (2 * mass);
        const disc = a * a - k;
        const critical_tolerance = 1e-12 * @max(a * a, k);
        const x = s.value - s.target;
        const v = s.velocity;
        var displacement: f64 = undefined;
        if (disc > critical_tolerance) {
            const fast = -a - @sqrt(disc);
            const slow = k / fast;
            const gap = slow - fast;
            const slow_part = (v - fast * x) / gap * @exp(slow * dt);
            const fast_part = (slow * x - v) / gap * @exp(fast * dt);
            displacement = slow_part + fast_part;
            s.velocity = slow * slow_part + fast * fast_part;
        } else {
            const decay = @exp(-a * dt);
            if (decay == 0) {
                s.snap();
                return false;
            }
            if (disc >= -critical_tolerance) {
                const c = v + a * x;
                displacement = decay * (x + c * dt);
                s.velocity = decay * (v - a * c * dt);
            } else {
                const frequency = @sqrt(-disc);
                const cosine = @cos(frequency * dt);
                const sine = @sin(frequency * dt) / frequency;
                displacement = decay * (x * cosine + (v + a * x) * sine);
                s.velocity = decay * (v * cosine - (a * v + k * x) * sine);
            }
        }
        s.value = s.target + displacement;
        const threshold = positive(s.epsilon, 0.001);
        if (@abs(displacement) <= threshold and @abs(s.velocity) <= threshold) s.snap();
        return s.active;
    }

    fn positive(value: f64, fallback: f64) f64 {
        return if (value > 0 and std.math.isFinite(value)) value else fallback;
    }
};

pub const Bezier = struct { x1: f64, y1: f64, x2: f64, y2: f64 };

pub const Easing = union(enum) {
    linear,
    easeOutCubic,
    easeInOutCubic,
    easeOutQuad,
    softEase,
    exitEase,
    easeOut,
    easeIn,
    easeInOut,
    disclosureOpen,
    easeOutBack,
    workspaceOpen,
    cubicBezier: Bezier,
    themeWaveEase,

    pub fn sample(easing: Easing, progress: f64) f64 {
        if (progress <= 0) return 0;
        if (progress >= 1) return 1;
        const t = progress;
        const u = 1 - t;
        return switch (easing) {
            .linear => t,
            .easeOutCubic => 1 - u * u * u,
            .easeInOutCubic => if (t < 0.5) 4 * t * t * t else 1 - 4 * u * u * u,
            .easeOutQuad => 1 - u * u,
            .softEase => bezierAtProgress(.{ .x1 = 0.32, .y1 = 0.72, .x2 = 0.0, .y2 = 1.0 }, t),
            .exitEase => bezierAtProgress(.{ .x1 = 0.4, .y1 = 0.0, .x2 = 1.0, .y2 = 1.0 }, t),
            .easeOut => bezierAtProgress(.{ .x1 = 0.215, .y1 = 0.61, .x2 = 0.355, .y2 = 1.0 }, t),
            .easeIn => bezierAtProgress(.{ .x1 = 0.55, .y1 = 0.055, .x2 = 0.675, .y2 = 0.19 }, t),
            .easeInOut => bezierAtProgress(.{ .x1 = 0.645, .y1 = 0.045, .x2 = 0.355, .y2 = 1.0 }, t),
            .disclosureOpen => bezierAtProgress(.{ .x1 = 0.22, .y1 = 1.0, .x2 = 0.36, .y2 = 1.0 }, t),
            .easeOutBack => bezierAtProgress(.{ .x1 = 0.12, .y1 = 0.4, .x2 = 0.29, .y2 = 1.46 }, t),
            .workspaceOpen => bezierAtProgress(.{ .x1 = 0.35, .y1 = 0.0, .x2 = 0.25, .y2 = 1.0 }, t),
            .cubicBezier => |curve| bezierAtProgress(curve, t),
            .themeWaveEase => bezierAtProgress(.{ .x1 = 0.22, .y1 = 0.85, .x2 = 0.32, .y2 = 1.0 }, t),
        };
    }
};

pub fn cubicBezier(x1: f64, y1: f64, x2: f64, y2: f64) Easing {
    return .{ .cubicBezier = .{ .x1 = x1, .y1 = y1, .x2 = x2, .y2 = y2 } };
}

fn bezierCoordinate(t: f64, p1: f64, p2: f64) f64 {
    const u = 1 - t;
    return 3 * u * t * (u * p1 + t * p2) + t * t * t;
}

fn bezierAtProgress(curve: Bezier, x: f64) f64 {
    const x1 = std.math.clamp(curve.x1, 0, 1);
    const x2 = std.math.clamp(curve.x2, 0, 1);
    var low: f64 = 0;
    var high: f64 = 1;
    for (0..40) |_| {
        const t = (low + high) * 0.5;
        if (bezierCoordinate(t, x1, x2) < x) low = t else high = t;
    }
    return bezierCoordinate((low + high) * 0.5, curve.y1, curve.y2);
}

pub const Tween = struct {
    value: f64,
    from: f64,
    to: f64,
    duration: f64,
    elapsed: f64 = 0,
    easing: Easing,
    active: bool,

    pub fn init(from: f64, to: f64, duration: f64, easing: Easing) Tween {
        const active = std.math.isFinite(duration) and duration > 0 and from != to;
        return .{ .value = if (active) from else to, .from = from, .to = to, .duration = duration, .easing = easing, .active = active };
    }

    pub fn retarget(tween: *Tween, to: f64, duration: f64, easing: Easing) void {
        tween.* = init(tween.value, to, duration, easing);
    }

    /// Retarget while preserving proportional remaining travel time for seamless mid-flight reversals.
    pub fn retargetProportional(tween: *Tween, to: f64, base_duration: f64, min_duration: f64, easing: Easing) void {
        const dist = @abs(to - tween.value);
        if (dist <= 1e-6) {
            tween.to = to;
            tween.snap();
            return;
        }
        const scaled = @max(min_duration, base_duration * @min(1.0, dist));
        tween.* = init(tween.value, to, scaled, easing);
    }

    pub fn snap(tween: *Tween) void {
        tween.value = tween.to;
        tween.elapsed = tween.duration;
        tween.active = false;
    }

    pub fn step(tween: *Tween, dt: f64) bool {
        if (!tween.active or !(dt > 0) or !std.math.isFinite(dt)) return tween.active;
        tween.elapsed += dt;
        if (tween.elapsed >= tween.duration) {
            tween.snap();
        } else {
            const weight = tween.easing.sample(tween.elapsed / tween.duration);
            tween.value = tween.from + (tween.to - tween.from) * weight;
        }
        return tween.active;
    }
};

pub const Layer = enum { workbench, overlay };

/// An ID represents one animation. Updating its registration is idempotent.
/// The event loop checks frameRequested after input, modal changes and ticks.
pub const OccludedMotionGuard = struct {
    const Entry = struct { layer: Layer, active: bool };

    allocator: std.mem.Allocator,
    entries: std.AutoHashMapUnmanaged(u64, Entry) = .empty,
    active_counts: [2]usize = .{ 0, 0 },
    reduce_motion: bool = false,
    modal_occludes_workbench: bool = false,
    window_focused: bool = true,
    window_visible: bool = true,

    pub fn init(allocator: std.mem.Allocator) OccludedMotionGuard {
        return .{ .allocator = allocator };
    }

    pub fn deinit(guard: *OccludedMotionGuard) void {
        guard.entries.deinit(guard.allocator);
        guard.* = undefined;
    }

    pub fn register(guard: *OccludedMotionGuard, id: u64, layer: Layer, active: bool) !void {
        const slot = try guard.entries.getOrPut(guard.allocator, id);
        if (slot.found_existing) guard.removeCount(slot.value_ptr.*);
        slot.value_ptr.* = .{ .layer = layer, .active = active };
        if (active) guard.active_counts[@backingInt(layer)] += 1;
    }

    pub fn setActive(guard: *OccludedMotionGuard, id: u64, active: bool) void {
        const entry = guard.entries.getPtr(id) orelse return;
        if (entry.active == active) return;
        guard.removeCount(entry.*);
        entry.active = active;
        if (active) guard.active_counts[@backingInt(entry.layer)] += 1;
    }

    pub fn unregister(guard: *OccludedMotionGuard, id: u64) void {
        if (guard.entries.fetchRemove(id)) |removed| guard.removeCount(removed.value);
    }

    fn removeCount(guard: *OccludedMotionGuard, entry: Entry) void {
        if (entry.active) guard.active_counts[@backingInt(entry.layer)] -= 1;
    }

    pub fn isPaused(guard: *const OccludedMotionGuard, layer: Layer) bool {
        return !guard.window_visible or guard.reduce_motion or (layer == .workbench and guard.modal_occludes_workbench);
    }

    pub fn frameRequested(guard: *const OccludedMotionGuard) bool {
        inline for (.{ Layer.workbench, Layer.overlay }) |layer| {
            if (!guard.isPaused(layer) and guard.active_counts[@backingInt(layer)] != 0) return true;
        }
        return false;
    }
};

/// Smoke-test telemetry for the busiest rolling second of GPU work.
pub const GpuMeter = struct {
    const Sample = struct { at: i64, ns: u64 };
    // The window backends report display rates up to 1000 Hz.
    samples: [1024]Sample = undefined,
    head: usize = 0,
    len: usize = 0,
    sum: u64 = 0,
    peak_second: u64 = 0,

    pub fn record(m: *GpuMeter, at: i64, frequency: i64, ns: u64) void {
        while (m.len > 0 and (m.len == m.samples.len or at - m.samples[m.head].at >= frequency)) {
            m.sum -= m.samples[m.head].ns;
            m.head = (m.head + 1) % m.samples.len;
            m.len -= 1;
        }
        m.samples[(m.head + m.len) % m.samples.len] = .{ .at = at, .ns = ns };
        m.len += 1;
        m.sum += ns;
        m.peak_second = @max(m.peak_second, m.sum);
    }
};

test "rolling GPU telemetry retains a full second at 360 Hz" {
    var meter: GpuMeter = .{};
    for (0..720) |i| meter.record(@intCast(i), 360, 2);
    try std.testing.expectEqual(720, meter.peak_second);
    meter.record(1080, 360, 1);
    try std.testing.expectEqual(1, meter.sum);
}

/// Round up in host clock ticks so fractional refresh periods cannot overrun
/// the requested ceiling. Zero Hertz has no deadline and parks the message pump.
pub fn frameInterval(frequency: i64, hz: u32) ?i64 {
    if (hz == 0) return null;
    return 1 + @divTrunc(@max(1, frequency) - 1, hz);
}

pub const FrameScheduler = OccludedMotionGuard;

pub const TestClock = struct {
    seconds: f64 = 0,

    pub fn now(clock: TestClock) f64 {
        return clock.seconds;
    }

    pub fn advance(clock: *TestClock, dt: f64) f64 {
        std.debug.assert(dt >= 0 and std.math.isFinite(dt));
        clock.seconds += dt;
        return dt;
    }
};

test "native display intervals round up by less than one clock tick" {
    const frequency: i64 = 10_000_003;
    try std.testing.expect(frameInterval(frequency, 0) == null);
    for ([_]u32{ 60, 120, 144, 165, 240, 360 }) |hz| {
        const period = frameInterval(frequency, hz).?;
        try std.testing.expect(period * hz >= frequency);
        try std.testing.expect((period - 1) * hz < frequency);
    }
}
