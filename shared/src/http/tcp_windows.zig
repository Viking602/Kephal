//! Windows std.Io.Threaded supplies AFD handles. An expired deadline
//! disconnects only its own socket, potentially in the middle of a read
//! or write. Handle the disconnect statuses on both paths inside std.Io.
const std = @import("std");
const Io = std.Io;
const Stream = Io.net.Stream;
const win = std.os.windows;
const AFD = win.AFD;

pub fn noDelay(io: Io, stream: Stream) Io.Cancelable!void {
    var value: c_int = 1;
    const fd = stream.socket.handle;
    // std.Io.Threaded creates AFD handles directly on Windows.
    const opt: win.AFD.SOCKOPT_INFO = .{
        .mode = .set,
        .level = win.ws2_32.IPPROTO.TCP,
        .optname = win.ws2_32.TCP.NODELAY,
        .optval = @ptrCast(&value),
        .optlen = @sizeOf(c_int),
    };
    _ = try io.operate(.{ .device_io_control = .{
        .file = .{ .handle = fd, .flags = .{ .nonblocking = true } },
        .code = win.IOCTL.AFD.SOCKOPT,
        .in = std.mem.asBytes(&opt),
    } });
}

fn createEvent(kind: win.EVENT_TYPE) ?win.HANDLE {
    const access: win.ACCESS_MASK = .{
        .SPECIFIC = .{ .bits = 2 }, // EVENT_MODIFY_STATE
        .STANDARD = .{ .SYNCHRONIZE = true },
    };
    var event: win.HANDLE = undefined;
    if (win.ntdll.NtCreateEvent(&event, access, null, kind, .FALSE) != .SUCCESS) return null;
    return event;
}

/// Keep the receive side open during a burst of simultaneous HTTP/2
/// responses. WebSocket sends can fill both directions before the caller
/// switches to receiving, so those may also ask for a larger send window.
/// AFD SET_INFORMATION can complete synchronously without queueing an APC.
/// Use a private event for pending operations, leaving the normal cancellable
/// read and write paths untouched. Tuning is best effort.
pub fn bulkWindows(stream: Stream, receive_bytes: u32, send_bytes: u32) void {
    for ([_]AFD.INFORMATION.TYPE{ .RECEIVE_WINDOW_SIZE, .SEND_WINDOW_SIZE }, [_]u32{ receive_bytes, send_bytes }) |kind, bytes| {
        if (bytes == 0) continue;
        const event = createEvent(.Synchronization) orelse return;
        defer win.CloseHandle(event);
        const info: AFD.INFORMATION = .{
            .InformationType = kind,
            .Information = .{ .Ulong = bytes },
        };
        var result: win.IO_STATUS_BLOCK = undefined;
        switch (win.ntdll.NtDeviceIoControlFile(stream.socket.handle, event, null, null, &result, win.IOCTL.AFD.SET_INFORMATION, &info, @sizeOf(AFD.INFORMATION), null, 0)) {
            .PENDING => {
                // Neither the event nor the stack buffers can be released
                // while the control request is outstanding.
                const status = win.ntdll.NtWaitForSingleObject(event, .FALSE, null);
                std.debug.assert(status == .SUCCESS);
            },
            else => {},
        }
    }
}

pub fn interrupt(socket: *Stream, io: Io) bool {
    // This HTTP/1 socket belongs exclusively to the expired request.
    // Abort pending reads and writes, including a blocked upload.
    const arg: win.AFD.PARTIAL_DISCONNECT_INFO = .{
        .DisconnectMode = .{ .ABORTIVE = true },
        .Timeout = 0,
    };
    const result = io.operate(.{ .device_io_control = .{
        .file = .{ .handle = socket.socket.handle, .flags = .{ .nonblocking = false } },
        .code = win.IOCTL.AFD.PARTIAL_DISCONNECT,
        .in = std.mem.asBytes(&arg),
    } }) catch return false;
    return result.device_io_control.u.Status == .SUCCESS;
}

const Connection = @import("../http_client.zig").Connection;

extern "kernel32" fn ResetEvent(handle: win.HANDLE) callconv(.winapi) i32;

/// One in-flight read and one in-flight write may overlap. Keep their
/// completion events separate, including during cancellation and shutdown.
pub const Events = struct {
    rx: ?win.HANDLE = null,
    tx: ?win.HANDLE = null,

    pub fn deinit(self: Events) void {
        if (self.rx) |event| win.CloseHandle(event);
        if (self.tx) |event| win.CloseHandle(event);
    }

    fn prepare(slot: *?win.HANDLE) ?win.HANDLE {
        if (slot.*) |event| return if (ResetEvent(event) != 0) event else null;
        slot.* = createEvent(.Notification);
        return slot.*;
    }
};

const completion = @import("wait_windows.zig");

pub fn install(c: *Connection) void {
    c.in.interface.vtable = &.{ .readVec = readVec, .stream = Connection.streamTo };
    c.out.interface.vtable = &.{ .drain = drain };
}

const Error = error{ ConnectionResetByPeer, ConnectionTimedOut, SystemResources, Unexpected } || Io.Cancelable;

fn awaitPending(io: Io, fd: win.HANDLE, event: win.HANDLE, result: *win.IO_STATUS_BLOCK) Error!void {
    completion.wait(io, event, null) catch |err| {
        // Disarming the wait does not cancel the I/O. Cancel only this
        // operation and drain even if it completed while cancelling.
        var canceled: win.IO_STATUS_BLOCK = undefined;
        _ = win.ntdll.NtCancelIoFileEx(fd, result, &canceled);
        const drained = win.ntdll.NtWaitForSingleObject(event, .FALSE, null);
        std.debug.assert(drained == .SUCCESS);
        return switch (err) {
            error.Timeout => unreachable, // no deadline
            else => |failure| failure,
        };
    };
}

fn transfer(tcp: anytype, code: win.CTL_CODE, args: anytype) Error!usize {
    const read = @TypeOf(tcp) == *Stream.Reader;
    const c: *Connection = @alignCast(@fieldParentPtr(if (read) "in" else "out", tcp));
    const io = tcp.io;
    const fd = tcp.stream.socket.handle;
    const slot = if (read) &c.events.rx else &c.events.tx;
    var result: win.IO_STATUS_BLOCK = undefined;
    if (Events.prepare(slot)) |event| {
        try io.checkCancel();
        switch (win.ntdll.NtDeviceIoControlFile(fd, event, null, null, &result, code, args, @sizeOf(@TypeOf(args.*)), null, 0)) {
            .PENDING => try awaitPending(io, fd, event, &result),
            .SUCCESS => {},
            else => |status| result.u.Status = status,
        }
    } else {
        // No event available. Use std.Io's regular APC completion path.
        var apc = args.*;
        apc.AfdFlags.NO_FAST_IO = true;
        result = (try io.operate(.{ .device_io_control = .{
            .file = .{ .handle = fd, .flags = .{ .nonblocking = true } },
            .code = code,
            .in = std.mem.asBytes(&apc),
        } })).device_io_control;
    }
    return switch (result.u.Status) {
        .SUCCESS => result.Information,
        .CANCELLED => error.Canceled,
        .CONNECTION_ABORTED, .PIPE_DISCONNECTED, .CONNECTION_RESET, .REMOTE_DISCONNECT, .LOCAL_DISCONNECT => error.ConnectionResetByPeer,
        .INSUFFICIENT_RESOURCES => error.SystemResources,
        .IO_TIMEOUT => error.ConnectionTimedOut,
        else => error.Unexpected,
    };
}

fn readVec(r: *Io.Reader, data: [][]u8) Io.Reader.Error!usize {
    const tcp: *Stream.Reader = @alignCast(@fieldParentPtr("interface", r));
    var vec: [8]AFD.WSABUF(.@"var") = undefined;
    const count, const direct = try r.writableVectorWsa(&vec, data);
    const n = transfer(tcp, win.IOCTL.AFD.RECEIVE, &AFD.RECV_INFO{
        .BufferArray = &vec,
        .BufferCount = @intCast(count),
        .AfdFlags = .{ .OVERLAPPED = true },
        .TdiFlags = .{ .NORMAL = true },
    }) catch |err| {
        tcp.err = err;
        return error.ReadFailed;
    };
    if (n == 0) return error.EndOfStream;
    r.end += n -| direct;
    return @min(direct, n);
}

fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
    const tcp: *Stream.Writer = @alignCast(@fieldParentPtr("interface", w));
    var vec: [8]AFD.WSABUF(.@"const") = undefined;
    const count = Connection.writeBuffers(w, data, splat, &vec);
    if (count == 0) return 0;
    const n = transfer(tcp, win.IOCTL.AFD.SEND, &AFD.SEND_INFO{
        .BufferArray = &vec,
        .BufferCount = count,
        .AfdFlags = .{ .OVERLAPPED = true },
        .TdiFlags = .{},
    }) catch |err| {
        tcp.err = err;
        return error.WriteFailed;
    };
    return w.consume(n);
}
