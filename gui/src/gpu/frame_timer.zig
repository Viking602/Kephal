//! All three native backends expose GPU timestamps after completion.
const std = @import("std");
pub const source = "GPU";
const Timer = @This();

pub fn start() Timer {
    return .{};
}

pub fn finish(_: Timer, renderer: anytype) !u64 {
    const gpu_ns = renderer.gpuTime(true);
    try std.testing.expect(renderer.measured == null);
    try std.testing.expect(gpu_ns > 0);
    return gpu_ns;
}
