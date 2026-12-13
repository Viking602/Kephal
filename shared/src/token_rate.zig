//! Output throughput. The token count and elapsed time must cover the same work.
const std = @import("std");

pub const Scope = enum {
    provider,
    turn,
    legacy_thread,

    pub fn resolve(runtime: []const u8, scope: []const u8, has_cache_field: bool) Scope {
        if (std.mem.eql(u8, scope, "turn")) return .turn;
        if (!std.mem.eql(u8, runtime, "codex")) return .provider;
        // Before turn-scoped usage, canonical Codex events included cache_known
        // but reported the cumulative output of the entire thread.
        if (scope.len == 0 and has_cache_field) return .legacy_thread;
        return .turn;
    }

    pub fn rate(self: Scope, output: i64, duration_ms: i64, stream_ms: i64, reported: f64) f64 {
        return switch (self) {
            // Older builds also saved a rate derived from visible text spans.
            // Those spans exclude parts of the turn's output, such as tool calls.
            .turn => perSecond(output, duration_ms, 0),
            .legacy_thread => 0,
            .provider => perSecond(output, if (stream_ms > 0) stream_ms else duration_ms, reported),
        };
    }
};

pub fn perSecond(output: i64, elapsed_ms: i64, reported: f64) f64 {
    if (output <= 0 or elapsed_ms < 0 or (elapsed_ms > 0 and elapsed_ms <= 500)) return 0;
    if (reported > 0 and std.math.isFinite(reported)) return reported;
    if (elapsed_ms == 0) return 0;
    return 1000 * @as(f64, @floatFromInt(output)) / @as(f64, @floatFromInt(elapsed_ms));
}

/// Combine rates by time so a short burst does not outweigh a long turn.
pub const Average = struct {
    tokens: f64 = 0,
    seconds: f64 = 0,

    pub fn add(self: *Average, output: i64, rate: f64) void {
        if (output <= 0 or rate <= 0 or !std.math.isFinite(rate)) return;
        const count: f64 = @floatFromInt(output);
        self.tokens += count;
        self.seconds += count / rate;
    }

    pub fn value(self: Average) f64 {
        return if (self.seconds > 0) self.tokens / self.seconds else 0;
    }
};

test "rates ignore missing or short samples and weight valid samples by time" {
    const t = std.testing;
    try t.expectEqual(0, perSecond(1000, 500, 2000));
    try t.expectEqual(0, perSecond(10, 0, 0));
    try t.expectEqual(20, perSecond(10, 0, 20));
    var avg: Average = .{};
    avg.add(500, perSecond(500, 10000, 0));
    avg.add(50, perSecond(50, 2000, 0));
    avg.add(1000, 0);
    try t.expectApproxEqAbs(@as(f64, 550.0 / 12.0), avg.value(), 0.001);
}
