pub const frame = @import("frame.zig");
pub const karc = @import("karc.zig");
pub const timeline_json = @import("timeline_json.zig");
pub const json_lines = @import("json_lines.zig");
pub const zstd = @import("zstd.zig");
pub const HttpClient = @import("network").HttpClient;
pub const json_raw = @import("json_raw.zig");
pub const model_name = @import("model_name.zig");
pub const agy_transcript = @import("agy_transcript.zig");
pub const protocol = @import("protocol.zig");
pub const session_reference = @import("session_reference.zig");
pub const shell_preview = @import("shell_preview.zig");
pub const shell_output = @import("shell_output.zig");
pub const token_rate = @import("token_rate.zig");
pub const shm_ring = @import("shm_ring.zig");
pub const transport = @import("transport.zig");
pub const local_stream = @import("local_stream.zig");
pub const transport_unix = @import("transport_unix.zig");
pub const transport_win = @import("transport_win.zig");
pub const gui_store_v2 = @import("gui_store_v2.zig");
pub const time = @import("network").time;
pub const fields = @import("fields.zig");
pub const origin = @import("origin.zig");
pub const attachment = @import("attachment.zig");
pub const account = @import("account.zig");

/// Zig 0.17.1 passes stack_size as NtCreateThreadEx's initial commit.
/// Leave the executable's stack reserve in place and let Windows grow it
/// on demand. On pthreads this option is the stack *limit*, so keep Zig's
/// default there, including for workers that parse deeply nested data.
pub const worker_thread: @import("std").Thread.SpawnConfig = switch (@import("builtin").os.tag) {
    .windows => .{ .stack_size = 64 * 1024 },
    else => .{},
};

test "worker stacks grow beyond the initial Windows commit" {
    const std = @import("std");
    if (@import("builtin").os.tag != .windows)
        return std.testing.expectEqual(std.Thread.SpawnConfig.default_stack_size, worker_thread.stack_size);
    const Probe = struct {
        noinline fn touch(pages: *volatile [320 * 1024]u8) void {
            for (0..80) |i| pages[i * 4096] = @intCast(i);
        }
        fn run(result: *u8) void {
            var pages: [320 * 1024]u8 = undefined;
            touch(&pages);
            result.* = pages[79 * 4096];
        }
    };
    var result: u8 = 0;
    const thread = try std.Thread.spawn(worker_thread, Probe.run, .{&result});
    thread.join();
    try std.testing.expectEqual(79, result);
}

test {
    _ = HttpClient;
    _ = time;
    _ = fields;
    _ = origin;
    _ = attachment;
    _ = account;
    _ = frame;
    _ = karc;
    _ = json_raw;
    _ = timeline_json;
    _ = json_lines;
    _ = model_name;
    _ = agy_transcript;
    _ = protocol;
    _ = session_reference;
    _ = shell_output;
    _ = shell_preview;
    _ = token_rate;
    _ = shm_ring;
    _ = transport;
    _ = local_stream;
    _ = transport_unix;
    _ = gui_store_v2;
}
