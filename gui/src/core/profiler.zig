//! Zero-overhead opt-in per-phase CPU/GPU frame profiler with rolling 120-frame
//! percentile telemetry (mean / p50 / p95 / max) and cache-efficiency counters.
//! When `enabled == false`, every lap/counter call reduces to one predicted branch.
const std = @import("std");

pub const Phase = enum(u8) {
    drain,
    project,
    backdrop,
    titlebar,
    sidebar,
    chat,
    composer,
    workspace,
    overlays,
    scene_diff,
    scene_compile,
    gpu_submit,
    total,

    pub const count = std.enums.values(Phase).len;

    pub fn label(self: Phase) []const u8 {
        return switch (self) {
            .drain => "drain",
            .project => "project",
            .backdrop => "backdrop",
            .titlebar => "titlebar",
            .sidebar => "sidebar",
            .chat => "chat",
            .composer => "composer",
            .workspace => "workspace",
            .overlays => "overlays",
            .scene_diff => "scene.diff",
            .scene_compile => "scene.compile",
            .gpu_submit => "gpu.submit",
            .total => "cpu.total",
        };
    }
};

pub const WorkCounts = struct {
    text_shape_hits: u32 = 0,
    text_shape_misses: u32 = 0,
    text_layout_hits: u32 = 0,
    text_layout_misses: u32 = 0,
    flow_hits: u32 = 0,
    flow_misses: u32 = 0,
    island_hits: u32 = 0,
    island_misses: u32 = 0,
    scene_items: u32 = 0,
    scene_damage_rects: u32 = 0,
    scene_mode: u8 = 0,
};

pub const PhaseStats = struct {
    mean_us: f64 = 0,
    p50_us: f64 = 0,
    p95_us: f64 = 0,
    max_us: f64 = 0,
};

pub const Snapshot = struct {
    samples: usize = 0,
    fps: f64 = 0,
    phases: [Phase.count]PhaseStats = @splat(.{}),
    gpu: PhaseStats = .{},
    last_work: WorkCounts = .{},
    text_shape_hit_pct: f64 = 100,
    text_layout_hit_pct: f64 = 100,
    flow_hit_pct: f64 = 100,
    island_hit_pct: f64 = 100,
    over_budget_pct: f64 = 0,
};

pub const Profiler = struct {
    pub const window = 120;

    enabled: bool = false,
    tick_freq: i64 = 1_000_000_000,
    frame_start_tick: i64 = 0,
    last_present_tick: i64 = 0,
    pending_drain_ticks: i64 = 0,
    current_ns: [Phase.count]u64 = @splat(0),
    current_work: WorkCounts = .{},

    ring_ns: [window][Phase.count]u64 = @splat(@splat(0)),
    ring_gpu_ns: [window]u64 = @splat(0),
    ring_gap_ns: [window]u64 = @splat(0),
    ring_work: [window]WorkCounts = @splat(.{}),
    cursor: usize = 0,
    filled: usize = 0,

    pub fn setEnabled(self: *Profiler, on: bool) void {
        if (self.enabled == on) return;
        self.enabled = on;
        self.reset();
    }

    pub fn reset(self: *Profiler) void {
        self.frame_start_tick = 0;
        self.last_present_tick = 0;
        self.pending_drain_ticks = 0;
        self.current_ns = @splat(0);
        self.current_work = .{};
        self.cursor = 0;
        self.filled = 0;
    }

    /// Accumulate IPC/terminal/fs_watch drain ticks collected during `Desktop.tick()`
    /// before `beginFrame()`, so `beginFrame()` folds them into `Phase.drain`.
    pub inline fn addPendingDrainTicks(self: *Profiler, delta_ticks: i64) void {
        if (!self.enabled or delta_ticks <= 0) return;
        self.pending_drain_ticks +|= delta_ticks;
    }

    pub inline fn beginFrame(self: *Profiler, now_tick: i64, freq: i64) void {
        if (!self.enabled) return;
        self.tick_freq = if (freq > 0) freq else 1_000_000_000;
        self.frame_start_tick = now_tick;
        self.current_ns = @splat(0);
        if (self.pending_drain_ticks > 0) {
            self.current_ns[@backingInt(Phase.drain)] = self.ticksToNs(self.pending_drain_ticks);
            self.pending_drain_ticks = 0;
        }
        self.current_work = .{};
    }

    pub inline fn ticksToNs(self: *const Profiler, delta_ticks: i64) u64 {
        if (delta_ticks <= 0) return 0;
        const scaled: i128 = @divTrunc(@as(i128, delta_ticks) * 1_000_000_000, self.tick_freq);
        return std.math.lossyCast(u64, scaled);
    }

    pub inline fn addPhaseTicks(self: *Profiler, phase: Phase, delta_ticks: i64) void {
        if (!self.enabled) return;
        self.current_ns[@backingInt(phase)] +|= self.ticksToNs(delta_ticks);
    }

    pub inline fn addPhaseNs(self: *Profiler, phase: Phase, ns: u64) void {
        if (!self.enabled) return;
        self.current_ns[@backingInt(phase)] +|= ns;
    }

    pub fn finishFrame(self: *Profiler, now_tick: i64, gpu_ns: u64) void {
        if (!self.enabled) return;
        if (self.frame_start_tick != 0) {
            self.current_ns[@backingInt(Phase.total)] = self.ticksToNs(now_tick - self.frame_start_tick);
        }
        const gap_ns: u64 = if (self.last_present_tick != 0 and now_tick > self.last_present_tick)
            self.ticksToNs(now_tick - self.last_present_tick)
        else
            0;
        self.last_present_tick = now_tick;

        const slot = self.cursor;
        self.ring_ns[slot] = self.current_ns;
        self.ring_gpu_ns[slot] = gpu_ns;
        self.ring_gap_ns[slot] = gap_ns;
        self.ring_work[slot] = self.current_work;
        self.cursor = (slot + 1) % window;
        if (self.filled < window) self.filled += 1;
    }

    fn computeStats(values: []u64) PhaseStats {
        if (values.len == 0) return .{};
        var sum: u128 = 0;
        var max_v: u64 = 0;
        for (values) |v| {
            sum += v;
            if (v > max_v) max_v = v;
        }
        std.mem.sortUnstable(u64, values, {}, std.sort.asc(u64));
        const p50 = values[values.len / 2];
        const p95 = values[@min(values.len - 1, (values.len * 95) / 100)];
        return .{
            .mean_us = @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(values.len)) / 1000.0,
            .p50_us = @as(f64, @floatFromInt(p50)) / 1000.0,
            .p95_us = @as(f64, @floatFromInt(p95)) / 1000.0,
            .max_us = @as(f64, @floatFromInt(max_v)) / 1000.0,
        };
    }

    fn hitRate(hits: u64, misses: u64) f64 {
        const total = hits + misses;
        if (total == 0) return 100.0;
        return @as(f64, @floatFromInt(hits)) * 100.0 / @as(f64, @floatFromInt(total));
    }

    pub fn snapshot(self: *const Profiler, budget_us: f64) Snapshot {
        var out: Snapshot = .{ .samples = self.filled };
        if (self.filled == 0) return out;
        const n = self.filled;
        var scratch: [window]u64 = undefined;
        for (0..Phase.count) |pi| {
            for (0..n) |i| scratch[i] = self.ring_ns[i][pi];
            out.phases[pi] = computeStats(scratch[0..n]);
        }
        var gpu_count: usize = 0;
        for (0..n) |i| {
            if (self.ring_gpu_ns[i] > 0) {
                scratch[gpu_count] = self.ring_gpu_ns[i];
                gpu_count += 1;
            }
        }
        out.gpu = computeStats(scratch[0..gpu_count]);

        var gap_sum: u128 = 0;
        var gap_count: usize = 0;
        var over_budget: usize = 0;
        var sh_hit: u64 = 0;
        var sh_miss: u64 = 0;
        var lay_hit: u64 = 0;
        var lay_miss: u64 = 0;
        var fl_hit: u64 = 0;
        var fl_miss: u64 = 0;
        var isl_hit: u64 = 0;
        var isl_miss: u64 = 0;
        const budget_ns: u64 = @intFromFloat(@max(1.0, budget_us) * 1000.0);

        for (0..n) |i| {
            const g = self.ring_gap_ns[i];
            // Ignore idle gaps > 250ms when computing active presenting FPS.
            if (g > 0 and g < 250_000_000) {
                gap_sum += g;
                gap_count += 1;
            }
            if (self.ring_ns[i][@backingInt(Phase.total)] > budget_ns) over_budget += 1;
            const w = self.ring_work[i];
            sh_hit += w.text_shape_hits;
            sh_miss += w.text_shape_misses;
            lay_hit += w.text_layout_hits;
            lay_miss += w.text_layout_misses;
            fl_hit += w.flow_hits;
            fl_miss += w.flow_misses;
            isl_hit += w.island_hits;
            isl_miss += w.island_misses;
        }
        if (gap_count > 0 and gap_sum > 0) {
            const mean_gap_s = (@as(f64, @floatFromInt(gap_sum)) / @as(f64, @floatFromInt(gap_count))) / 1_000_000_000.0;
            out.fps = 1.0 / mean_gap_s;
        }
        const last_slot = (self.cursor + window - 1) % window;
        out.last_work = self.ring_work[last_slot];
        out.text_shape_hit_pct = hitRate(sh_hit, sh_miss);
        out.text_layout_hit_pct = hitRate(lay_hit, lay_miss);
        out.flow_hit_pct = hitRate(fl_hit, fl_miss);
        out.island_hit_pct = hitRate(isl_hit, isl_miss);
        out.over_budget_pct = @as(f64, @floatFromInt(over_budget)) * 100.0 / @as(f64, @floatFromInt(n));
        return out;
    }
};

test "Profiler computes rolling phase percentiles, FPS, and cache hit ratios" {
    var p: Profiler = .{};
    try std.testing.expectEqual(@as(usize, 0), p.snapshot(8333).samples);
    p.setEnabled(true);
    var t: i64 = 1_000_000_000;
    for (0..20) |i| {
        p.beginFrame(t, 1_000_000_000);
        const chat_ns: u64 = @intCast((i + 1) * 100_000); // 100..2000 us
        p.addPhaseNs(.chat, chat_ns);
        p.addPhaseNs(.scene_diff, 50_000);
        p.current_work.text_shape_hits = 90;
        p.current_work.text_shape_misses = 10;
        p.current_work.island_hits = 3;
        p.current_work.island_misses = 1;
        p.finishFrame(t + 500_000, 4_000);
        t += 8_333_333; // 120 Hz
    }
    const snap = p.snapshot(8333.0);
    try std.testing.expectEqual(@as(usize, 20), snap.samples);
    try std.testing.expectApproxEqAbs(@as(f64, 120.0), snap.fps, 0.5);
    try std.testing.expectApproxEqAbs(@as(f64, 2000.0), snap.phases[@backingInt(Phase.chat)].max_us, 1.0);
    try std.testing.expectApproxEqAbs(@as(f64, 90.0), snap.text_shape_hit_pct, 0.01);
    try std.testing.expectApproxEqAbs(@as(f64, 75.0), snap.island_hit_pct, 0.01);
    try std.testing.expectApproxEqAbs(@as(f64, 4.0), snap.gpu.p50_us, 0.01);
}
