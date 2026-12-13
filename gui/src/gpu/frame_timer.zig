//! Test timing for a submitted frame. MoltenVK can return identical timestamps
//! on virtual GPUs. Time the entire submit-to-fence interval on macOS so both
//! halves of a cache benchmark always use the same clock.
const std = @import("std");
const use_fence = @import("builtin").os.tag == .macos;
pub const source = if (use_fence) "submit-to-fence" else "GPU";
const Timer = @This();
start_ns: i96,

pub fn start() Timer {
    return .{ .start_ns = if (use_fence) std.Io.Clock.awake.now(std.testing.io).nanoseconds else 0 };
}

pub fn finish(timer: Timer, renderer: anytype) !u64 {
    const gpu_ns = renderer.gpuTime(true);
    // A failed fence or query read leaves the measurement outstanding.
    try std.testing.expect(renderer.measured == null);
    if (use_fence) {
        const elapsed = std.Io.Clock.awake.now(std.testing.io).nanoseconds - timer.start_ns;
        try std.testing.expect(elapsed > 0);
        return @intCast(elapsed);
    }
    try std.testing.expect(gpu_ns > 0);
    return gpu_ns;
}
