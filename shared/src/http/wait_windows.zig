//! Cancellable wait on a manual-reset event used by TCP and QUIC.
//! Disarm and join any callback before the event or the stack context
//! can be reused. The caller still owns the associated socket operation.
const std = @import("std");
const Io = std.Io;
const win = std.os.windows;
const LongWait = @This();

io: Io,
ready: Io.Event = .unset,

const Wait = opaque {};
const Callback = *const fn (*anyopaque, *LongWait, *Wait, u32) callconv(.winapi) void;
extern "kernel32" fn CreateThreadpoolWait(Callback, *LongWait, ?*anyopaque) callconv(.winapi) ?*Wait;
extern "kernel32" fn SetThreadpoolWait(*Wait, ?win.HANDLE, ?*const win.FILETIME) callconv(.winapi) void;
extern "kernel32" fn WaitForThreadpoolWaitCallbacks(*Wait, win.BOOL) callconv(.winapi) void;
extern "kernel32" fn CloseThreadpoolWait(*Wait) callconv(.winapi) void;

fn complete(_: *anyopaque, self: *LongWait, _: *Wait, _: u32) callconv(.winapi) void {
    self.ready.set(self.io);
}

pub fn wait(io: Io, event: win.HANDLE, end: ?Io.Timestamp) (Io.Event.WaitTimeoutError || error{SystemResources})!void {
    // Give a local transfer one short kernel wait. On a slower path
    // switch to a cancelable wait with the same absolute deadline.
    const ns: i64 = if (end) |deadline| blk: {
        const left = Io.Clock.awake.now(io).durationTo(deadline).nanoseconds;
        if (left <= 0) return error.Timeout;
        break :blk @intCast(@min(left, std.time.ns_per_ms));
    } else std.time.ns_per_ms;
    const brief: win.LARGE_INTEGER = -@divTrunc(ns + 99, 100);
    switch (win.ntdll.NtWaitForSingleObject(event, .FALSE, &brief)) {
        .SUCCESS => return,
        .TIMEOUT => {},
        else => unreachable,
    }
    const timeout: Io.Timeout = if (end) |deadline| blk: {
        if (Io.Clock.awake.now(io).compare(.gte, deadline)) return error.Timeout;
        break :blk .{ .deadline = .{ .clock = .awake, .raw = deadline } };
    } else .none;

    var ctx: LongWait = .{ .io = io };
    const waiter = CreateThreadpoolWait(complete, &ctx, null) orelse return error.SystemResources;
    defer {
        SetThreadpoolWait(waiter, null, null);
        WaitForThreadpoolWaitCallbacks(waiter, .TRUE);
        CloseThreadpoolWait(waiter);
    }
    SetThreadpoolWait(waiter, event, null);
    try ctx.ready.waitTimeout(io, timeout);
}
