//! Time is explicit and measured in seconds. Hosts advance visible layers
//! with the current frame delta, so hidden time never accumulates on resume.
const std = @import("std");
const zui = @import("zui");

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

fn bezierAtProgress(curve: Bezier, x: f64) f64 {
    const x1 = std.math.clamp(curve.x1, 0, 1);
    const x2 = std.math.clamp(curve.x2, 0, 1);
    // At a triple root a small x error can mean a large error in time.
    // The two endpoints and the flat midpoint have exact inverses.
    const t = if (x1 == 0 and x2 == 0)
        std.math.cbrt(x)
    else if (x1 == 1 and x2 == 1)
        1 - std.math.cbrt(1 - x)
    else if (x1 == 1 and x2 == 0)
        (1 + std.math.cbrt(2 * x - 1)) / 2
    else
        return zui.sample(.{ .cubic = .{
            @floatCast(x1), @floatCast(curve.y1), @floatCast(x2), @floatCast(curve.y2),
        } }, 1, x, 0, 1, 0).value;
    const u = 1 - t;
    return 3 * u * t * (u * curve.y1 + t * curve.y2) + t * t * t;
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
    /// Only a fully opaque cover can hide the workbench. Input modality and
    /// keyboard focus do not imply that the layer has disappeared.
    workbench_occluded: bool = false,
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

    pub fn isVisible(guard: *const OccludedMotionGuard, layer: Layer) bool {
        return guard.window_visible and (layer != .workbench or !guard.workbench_occluded);
    }

    pub fn isPaused(guard: *const OccludedMotionGuard, layer: Layer) bool {
        return guard.reduce_motion or !guard.isVisible(layer);
    }

    pub fn layerRequested(guard: *const OccludedMotionGuard, layer: Layer) bool {
        return !guard.isPaused(layer) and guard.active_counts[@backingInt(layer)] != 0;
    }

    pub fn frameRequested(guard: *const OccludedMotionGuard) bool {
        return guard.layerRequested(.workbench) or guard.layerRequested(.overlay);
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

/// Target frame rate range (`CAFrameRateRange` / ProMotion VRR contract).
/// All zeros represent idle (0 FPS at rest, display link paused).
pub const FrameRateRange = struct {
    min: u32 = 0,
    max: u32 = 0,
    preferred: u32 = 0,

    pub const idle: FrameRateRange = .{};

    pub fn fixed(hz: u32) FrameRateRange {
        if (hz == 0) return .idle;
        return .{ .min = hz, .max = hz, .preferred = hz };
    }

    pub fn init(min_hz: u32, max_hz: u32, preferred_hz: u32) FrameRateRange {
        if (preferred_hz == 0 and max_hz == 0) return .idle;
        const hi = @max(@as(u32, 1), @max(max_hz, preferred_hz));
        const pref = std.math.clamp(if (preferred_hz == 0) hi else preferred_hz, 1, hi);
        const lo = std.math.clamp(if (min_hz == 0) pref else min_hz, 1, pref);
        return .{ .min = lo, .max = hi, .preferred = pref };
    }

    pub fn isIdle(self: FrameRateRange) bool {
        return self.preferred == 0;
    }

    /// Subtle decorative indicators (sidebar spinner, breathing dot, slow shimmer):
    /// 24 Hz evenly divides 120 Hz ProMotion (1:5) and 48 Hz (1:2).
    pub fn subtle(display_max_hz: u32) FrameRateRange {
        if (display_max_hz == 0) return .idle;
        const pref = quantizeRefreshRate(@min(display_max_hz, 24), display_max_hz);
        return init(@min(pref, 20), pref, pref);
    }

    /// Ambient / streaming cadence (e.g. 30 Hz on macOS, 45 Hz elsewhere).
    pub fn ambient(ambient_hz: u32, display_max_hz: u32) FrameRateRange {
        if (ambient_hz == 0 or display_max_hz == 0) return .idle;
        const pref = @min(ambient_hz, display_max_hz);
        return init(@min(pref, 24), pref, pref);
    }

    /// Direct interactive / full-rate demand (pointer drags, theme wave, explicit `animate()`).
    pub fn interactive(display_max_hz: u32) FrameRateRange {
        if (display_max_hz == 0) return .idle;
        return init(@min(display_max_hz, 60), display_max_hz, display_max_hz);
    }

    /// Map instantaneous visual velocity (DIP/s) to a smooth ProMotion cadence tier:
    /// - 60 Hz panels stay at full native refresh rate throughout active scrolling (never dropping to 30 Hz mid-scroll).
    /// - 120 Hz+ ProMotion panels stay at full 120 Hz during normal/brisk scrolling, stepping gently to 80 -> 60 Hz on slow tails.
    pub fn forVelocity(speed_dip_per_s: f64, display_max_hz: u32) FrameRateRange {
        if (display_max_hz == 0) return .idle;
        if (display_max_hz <= 62) {
            return init(display_max_hz, display_max_hz, display_max_hz);
        }
        const speed = if (std.math.isFinite(speed_dip_per_s)) @abs(speed_dip_per_s) else 0;
        if (display_max_hz > 122) {
            // High-refresh desktop displays (144/160/240/250/500 Hz): sustain full ceiling during
            // active scroll and hold >= 120 Hz on slow deceleration tails to avoid 60 Hz judder.
            const floor_hz = @min(display_max_hz, @as(u32, 120));
            const raw: FrameRateRange = if (speed >= 120.0)
                init(floor_hz, display_max_hz, display_max_hz)
            else
                init(floor_hz, floor_hz, floor_hz);
            return raw.clamp(display_max_hz);
        }
        const raw: FrameRateRange = if (speed >= 180.0)
            init(@min(display_max_hz, 80), display_max_hz, display_max_hz)
        else if (speed >= 45.0)
            init(60, 80, 80)
        else
            init(48, 60, 60);
        return raw.clamp(display_max_hz);
    }

    /// Combine two simultaneous demands without letting a slow indicator throttle a fast gesture.
    pub fn merge(a: FrameRateRange, b: FrameRateRange) FrameRateRange {
        if (a.isIdle()) return b;
        if (b.isIdle()) return a;
        const hi = @max(a.max, b.max);
        const pref = @max(a.preferred, b.preferred);
        const lo = @min(pref, @max(a.min, b.min));
        return .{ .min = lo, .max = hi, .preferred = pref };
    }

    pub fn clamp(self: FrameRateRange, max_hz: u32) FrameRateRange {
        if (self.isIdle() or max_hz == 0) return .idle;
        const hi = @min(self.max, max_hz);
        const pref = @min(self.preferred, hi);
        const lo = @min(self.min, pref);
        return .{ .min = @max(1, lo), .max = @max(1, hi), .preferred = @max(1, pref) };
    }

    pub fn eql(a: FrameRateRange, b: FrameRateRange) bool {
        return a.min == b.min and a.max == b.max and a.preferred == b.preferred;
    }
};

/// Snap a desired refresh rate to hardware-friendly cadence divisors so Apple
/// ProMotion LTPO panels (`{24, 30, 40, 48, 60, 80, 120}` Hz), 60 Hz panels
/// (`{20, 30, 60}` Hz, including 59.94–62 Hz modes), and high-Hz VRR displays
/// (144/165/240 Hz) pace frames without uneven judder.
pub fn quantizeRefreshRate(target_hz: u32, display_max_hz: u32) u32 {
    if (target_hz == 0 or display_max_hz == 0) return 0;
    const clamped = @min(target_hz, display_max_hz);
    if (display_max_hz >= 118 and display_max_hz <= 122) {
        const tiers = [_]u32{ 24, 30, 40, 48, 60, 80, 120 };
        for (tiers) |t| {
            if (clamped <= t) return @min(t, display_max_hz);
        }
        return display_max_hz;
    }
    if (display_max_hz >= 58 and display_max_hz <= 62) {
        const tiers = [_]u32{ 20, 30, 60 };
        for (tiers) |t| {
            if (clamped <= t) return @min(t, display_max_hz);
        }
        return display_max_hz;
    }
    const floor_hz = @min(display_max_hz, @as(u32, 24));
    const wanted = @max(clamped, floor_hz);
    var best: u32 = display_max_hz;
    var d: u32 = 1;
    while (d <= 10) : (d += 1) {
        const q = (display_max_hz + d / 2) / d;
        if (q >= wanted and q < best) best = q;
    }
    return best;
}

/// Hysteresis + power/focus arbiter for ProMotion VRR:
/// - Drops to 0 Hz immediately when idle (strict 0 FPS at rest).
/// - Ramps UP immediately on interaction or velocity spikes (0 ms latency).
/// - Holds each step DOWN for `step_down_hold_s` (~140 ms) to prevent LTPO thrashing.
/// - Caps at 60 Hz (and steps subtle/ambient down to 24 Hz) in Low Power Mode or when unfocused.
pub const ProMotionArbiter = struct {
    pub const step_down_hold_s: f64 = 0.240;

    current: FrameRateRange = .idle,
    hold_until: f64 = 0,

    pub fn reset(self: *ProMotionArbiter) void {
        self.current = .idle;
        self.hold_until = 0;
    }

    pub fn resolve(
        self: *ProMotionArbiter,
        requested: FrameRateRange,
        now_s: f64,
        display_max_hz: u32,
        low_power: bool,
        focused: bool,
    ) FrameRateRange {
        if (requested.isIdle() or display_max_hz == 0) {
            self.current = .idle;
            self.hold_until = 0;
            return .idle;
        }
        const ceiling: u32 = if (low_power or !focused) @min(display_max_hz, 60) else display_max_hz;
        var eff = requested.clamp(ceiling);
        if ((low_power or !focused) and eff.preferred <= 30 and display_max_hz >= 48) {
            eff = FrameRateRange.init(20, 24, 24).clamp(ceiling);
        }
        const q_pref = @min(ceiling, quantizeRefreshRate(eff.preferred, display_max_hz));
        const q_max = @min(ceiling, quantizeRefreshRate(@max(eff.max, q_pref), display_max_hz));
        const q_min = @min(q_pref, quantizeRefreshRate(eff.min, display_max_hz));
        const target = FrameRateRange.init(q_min, q_max, q_pref);

        if (self.current.isIdle() or target.preferred >= self.current.preferred) {
            self.current = target;
            self.hold_until = now_s + step_down_hold_s;
            return target;
        }
        if (now_s < self.hold_until) {
            const held = self.current.clamp(ceiling);
            self.current = held;
            return held;
        }
        self.current = target;
        self.hold_until = now_s + step_down_hold_s;
        return target;
    }
};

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

test "ProMotion quantizeRefreshRate snaps to LTPO and 60 Hz hardware divisors" {
    try std.testing.expectEqual(@as(u32, 0), quantizeRefreshRate(0, 120));
    try std.testing.expectEqual(@as(u32, 24), quantizeRefreshRate(18, 120));
    try std.testing.expectEqual(@as(u32, 24), quantizeRefreshRate(24, 120));
    try std.testing.expectEqual(@as(u32, 30), quantizeRefreshRate(30, 120));
    try std.testing.expectEqual(@as(u32, 40), quantizeRefreshRate(36, 120));
    try std.testing.expectEqual(@as(u32, 48), quantizeRefreshRate(45, 120));
    try std.testing.expectEqual(@as(u32, 60), quantizeRefreshRate(60, 120));
    try std.testing.expectEqual(@as(u32, 80), quantizeRefreshRate(72, 120));
    try std.testing.expectEqual(@as(u32, 120), quantizeRefreshRate(120, 120));

    try std.testing.expectEqual(@as(u32, 20), quantizeRefreshRate(18, 60));
    try std.testing.expectEqual(@as(u32, 30), quantizeRefreshRate(24, 60));
    try std.testing.expectEqual(@as(u32, 60), quantizeRefreshRate(48, 60));
    // Non-exact display modes (59.94/62/119/144/240 Hz) also quantize cleanly.
    try std.testing.expectEqual(@as(u32, 30), quantizeRefreshRate(24, 59));
    try std.testing.expectEqual(@as(u32, 30), quantizeRefreshRate(24, 62));
    try std.testing.expectEqual(@as(u32, 24), quantizeRefreshRate(24, 119));
    try std.testing.expectEqual(@as(u32, 24), quantizeRefreshRate(24, 144));
    try std.testing.expectEqual(@as(u32, 24), quantizeRefreshRate(24, 240));
}

test "FrameRateRange.forVelocity steps down smoothly and merges without throttling" {
    const fast = FrameRateRange.forVelocity(1400, 120);
    const read = FrameRateRange.forVelocity(220, 120);
    const slow = FrameRateRange.forVelocity(80, 120);
    const tail = FrameRateRange.forVelocity(20, 120);
    try std.testing.expectEqual(@as(u32, 120), fast.preferred);
    try std.testing.expectEqual(@as(u32, 120), read.preferred);
    try std.testing.expectEqual(@as(u32, 80), slow.preferred);
    try std.testing.expectEqual(@as(u32, 60), tail.preferred);
    // 60 Hz panels never drop active scroll below native 60 Hz.
    try std.testing.expectEqual(@as(u32, 60), FrameRateRange.forVelocity(5, 60).preferred);
    // High-refresh desktop displays (> 122 Hz) stay >= 120 Hz on deceleration tails.
    try std.testing.expectEqual(@as(u32, 250), FrameRateRange.forVelocity(400, 250).preferred);
    try std.testing.expectEqual(@as(u32, 120), FrameRateRange.forVelocity(30, 250).preferred);
    try std.testing.expectEqual(@as(u32, 160), FrameRateRange.forVelocity(200, 160).preferred);
    try std.testing.expectEqual(@as(u32, 120), FrameRateRange.forVelocity(30, 160).preferred);
    const combined = FrameRateRange.subtle(120).merge(fast);
    try std.testing.expectEqual(@as(u32, 120), combined.preferred);
    try std.testing.expectEqual(@as(u32, 80), combined.min);
}

test "ProMotionArbiter ramps up immediately, holds step-downs, drops to 0 at idle, and respects low power / focus" {
    var arbiter: ProMotionArbiter = .{};
    // Ramp up immediately from idle -> 24 Hz -> 120 Hz.
    const r0 = arbiter.resolve(FrameRateRange.subtle(120), 1.000, 120, false, true);
    try std.testing.expectEqual(@as(u32, 24), r0.preferred);
    const r1 = arbiter.resolve(FrameRateRange.interactive(120), 1.010, 120, false, true);
    try std.testing.expectEqual(@as(u32, 120), r1.preferred);
    // Demand drops to 60 Hz 190 ms later: hysteresis holds 120 Hz until 240 ms hold expires.
    const r2 = arbiter.resolve(FrameRateRange.forVelocity(20, 120), 1.200, 120, false, true);
    try std.testing.expectEqual(@as(u32, 120), r2.preferred);
    // Once hold expires (>= 240 ms), steps cleanly down to 60 Hz.
    const r3 = arbiter.resolve(FrameRateRange.forVelocity(20, 120), 1.260, 120, false, true);
    try std.testing.expectEqual(@as(u32, 60), r3.preferred);
    // Entering Low Power Mode caps immediately even inside hold window, and steps 30 Hz ambient -> 24 Hz.
    const r4 = arbiter.resolve(FrameRateRange.interactive(120), 1.300, 120, true, true);
    try std.testing.expectEqual(@as(u32, 60), r4.preferred);
    const r5 = arbiter.resolve(FrameRateRange.ambient(30, 120), 1.600, 120, true, true);
    try std.testing.expectEqual(@as(u32, 24), r5.preferred);
    // Unfocused-visible caps at 60 Hz and steps 30 Hz ambient -> 24 Hz.
    const r6 = arbiter.resolve(FrameRateRange.interactive(120), 1.900, 120, false, false);
    try std.testing.expectEqual(@as(u32, 60), r6.preferred);
    const r7 = arbiter.resolve(FrameRateRange.ambient(30, 120), 2.200, 120, false, false);
    try std.testing.expectEqual(@as(u32, 24), r7.preferred);
    // Going idle drops to 0 Hz immediately (no tail hold).
    const r8 = arbiter.resolve(.idle, 2.210, 120, false, true);
    try std.testing.expect(r8.isIdle());
}
