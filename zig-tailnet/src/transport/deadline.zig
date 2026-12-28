//! Bound a blocking protocol exchange, including DNS, TLS and the first
//! application response. Join the operation before releasing borrowed data.
const std = @import("std");
const Io = std.Io;

pub fn run(
    io: Io,
    ms: u32,
    comptime operation: anytype,
    args: std.meta.ArgsTuple(@TypeOf(operation)),
) anyerror!@typeInfo(@typeInfo(@TypeOf(operation)).@"fn".return_type.?).error_union.payload {
    const Work = struct {
        fn start(done: *Io.Event, context: Io, values: @TypeOf(args)) @typeInfo(@TypeOf(operation)).@"fn".return_type.? {
            defer done.set(context);
            return @call(.auto, operation, values);
        }
    };
    var done: Io.Event = .unset;
    var task = try io.concurrent(Work.start, .{ &done, io, args });
    done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(ms) } }) catch |err| {
        // Completion may race the timer. Preserve ownership of a successful
        // result, especially an allocated map or a live connection.
        const result = task.cancel(io) catch return err;
        if (err == error.Canceled) io.recancel();
        return result;
    };
    return task.await(io);
}

test "deadline cancels and joins stalled work without discarding a completed transfer" {
    const t = std.testing;
    const Fixture = struct {
        fn wait(io: Io, joined: *bool) !void {
            defer joined.* = true;
            try Io.sleep(io, .fromSeconds(30), .awake);
        }
        fn value() !u32 {
            return 123;
        }
    };
    var joined = false;
    try t.expectError(error.Timeout, run(t.io, 25, Fixture.wait, .{ t.io, &joined }));
    try t.expect(joined);
    try t.expectEqual(123, try run(t.io, 2000, Fixture.value, .{}));
}
