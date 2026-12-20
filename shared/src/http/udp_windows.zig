//! Connected UDP socket for Zig 0.17.1 on Windows. Winsock filters the peer
//! and preserves datagram boundaries. One reader drains the nonblocking socket
//! before sleeping on its cancellable FD_READ event.
const std = @import("std");
const Io = std.Io;
const ws = std.os.windows.ws2_32;
const Handle = std.os.windows.HANDLE;
const Udp = @This();

const invalid = std.math.maxInt(usize);
const would_block = 10035;
const fd_read = 1;
const completion = @import("wait_windows.zig");
const NetworkEvents = extern struct { flags: i32, errors: [10]i32 };
const udp_send_msg_size = 2;
const Buffer = extern struct { len: u32, buf: [*]u8 };
const Message = extern struct {
    addr: ?*anyopaque = null,
    addrlen: i32 = 0,
    buffers: [*]Buffer,
    count: u32 = 1,
    control: Buffer,
    flags: u32 = 0,
};
const Segment = extern struct {
    len: usize = @sizeOf(usize) + 3 * @sizeOf(u32),
    level: i32 = ws.IPPROTO.UDP,
    kind: i32 = udp_send_msg_size,
    size: u32,
};

const Win = struct {
    extern "ws2_32" fn getsockopt(usize, i32, i32, *anyopaque, *i32) callconv(.winapi) i32;
    extern "ws2_32" fn WSASendMsg(usize, *Message, u32, *u32, ?*anyopaque, ?*anyopaque) callconv(.winapi) i32;
    extern "ws2_32" fn WSAStartup(u16, *anyopaque) callconv(.winapi) i32;
    extern "ws2_32" fn WSACleanup() callconv(.winapi) i32;
    extern "ws2_32" fn WSAGetLastError() callconv(.winapi) i32;
    extern "ws2_32" fn WSASocketW(i32, i32, i32, ?*anyopaque, u32, u32) callconv(.winapi) usize;
    extern "ws2_32" fn closesocket(usize) callconv(.winapi) i32;
    extern "ws2_32" fn connect(usize, *const anyopaque, i32) callconv(.winapi) i32;
    extern "ws2_32" fn setsockopt(usize, i32, i32, *const anyopaque, i32) callconv(.winapi) i32;
    extern "ws2_32" fn send(usize, [*]const u8, i32, i32) callconv(.winapi) i32;
    extern "ws2_32" fn recv(usize, [*]u8, i32, i32) callconv(.winapi) i32;
    extern "ws2_32" fn WSACreateEvent() callconv(.winapi) ?Handle;
    extern "ws2_32" fn WSACloseEvent(Handle) callconv(.winapi) i32;
    extern "ws2_32" fn WSAEventSelect(usize, Handle, i32) callconv(.winapi) i32;
    extern "ws2_32" fn WSAEnumNetworkEvents(usize, Handle, *NetworkEvents) callconv(.winapi) i32;
};

socket: usize,
segmented: bool,
mtu: ?u32,
input: Handle,

pub fn open(peer: Io.net.IpAddress) !Udp {
    // WSADATA has different offsets on Win32 and Win64. No field is read.
    var data: [512]u8 align(8) = undefined;
    if (Win.WSAStartup(0x0202, &data) != 0) return error.NetworkDown;
    errdefer _ = Win.WSACleanup();
    var addr: Io.Threaded.PosixAddress = undefined;
    const len = Io.Threaded.addressToPosix(&peer, &addr);
    const no_handle_inherit = 0x80;
    const overlapped = 0x01;
    const socket = Win.WSASocketW(addr.any.family, ws.SOCK.DGRAM, ws.IPPROTO.UDP, null, 0, no_handle_inherit | overlapped);
    if (socket == invalid) return error.SystemResources;
    errdefer _ = Win.closesocket(socket);
    const capacity: i32 = 1 << 20;
    _ = Win.setsockopt(socket, ws.SOL.SOCKET, ws.SO.RCVBUF, &capacity, @sizeOf(i32));
    _ = Win.setsockopt(socket, ws.SOL.SOCKET, ws.SO.SNDBUF, &capacity, @sizeOf(i32));
    // ws2ipdef.h: IP[V6]_MTU_DISCOVER must be set before connect.
    const level: i32 = if (peer == .ip6) 41 else ws.IPPROTO.IP;
    const discover: u32 = 1; // IP_PMTUDISC_DO
    const enabled = Win.setsockopt(socket, level, 71, &discover, @sizeOf(u32)) == 0;
    if (!enabled) _ = Win.setsockopt(socket, level, 14, &discover, @sizeOf(u32)); // IP[V6]_DONTFRAG
    if (Win.connect(socket, &addr, @intCast(len)) != 0) return error.ConnectionRefused;
    var mtu: u32 = 0;
    var size: i32 = @sizeOf(u32);
    const known = enabled and Win.getsockopt(socket, level, if (peer == .ip6) 72 else 73, &mtu, &size) == 0 and size == @sizeOf(u32);
    const input = Win.WSACreateEvent() orelse return error.SystemResources;
    errdefer _ = Win.WSACloseEvent(input);
    if (Win.WSAEventSelect(socket, input, fd_read) != 0) return error.SystemResources;
    return .{ .socket = socket, .segmented = segmentation(socket), .mtu = if (known) mtu else null, .input = input };
}

pub fn close(self: Udp, _: Io) void {
    _ = Win.closesocket(self.socket);
    _ = Win.WSACloseEvent(self.input);
    _ = Win.WSACleanup();
}

pub fn send(self: Udp, _: Io, _: *const Io.net.IpAddress, bytes: []const u8) !void {
    const n = Win.send(self.socket, bytes.ptr, @intCast(bytes.len), 0);
    if (n == bytes.len) return;
    if (n == -1) switch (Win.WSAGetLastError()) {
        would_block => return error.SystemResources,
        10040 => return error.MessageOversize, // WSAEMSGSIZE
        else => {},
    };
    return error.WriteFailed;
}

pub fn sendBurst(self: *Udp, io: Io, peer: *const Io.net.IpAddress, data: []u8, messages: []const Io.net.OutgoingMessage) !void {
    var start: usize = 0;
    var i: usize = 0;
    while (i < messages.len) {
        const segment = messages[i].data_len;
        var end = start + segment;
        i += 1;
        while (i < messages.len and messages[i].data_len <= segment) {
            const n = messages[i].data_len;
            i += 1;
            end += n;
            if (n < segment) break;
        }
        try self.sendMany(io, peer, data[start..end], segment);
        start = end;
    }
    std.debug.assert(start == data.len);
}

fn segmentation(socket: usize) bool {
    var value: u32 = undefined;
    var len: i32 = @sizeOf(u32);
    return Win.getsockopt(socket, ws.IPPROTO.UDP, udp_send_msg_size, &value, &len) == 0;
}

/// Submit equal-sized datagrams with an optional shorter tail in one call.
/// The segment boundary is per send, never a sticky setting on the socket.
fn sendMany(self: *Udp, io: Io, peer: *const Io.net.IpAddress, bytes: []u8, segment: usize) !void {
    if (self.segmented and bytes.len > segment) {
        var buf: Buffer = .{ .len = @intCast(bytes.len), .buf = bytes.ptr };
        var control: Segment = .{ .size = @intCast(segment) };
        var msg: Message = .{
            .buffers = @ptrCast(&buf),
            .control = .{ .len = @sizeOf(Segment), .buf = @ptrCast(&control) },
        };
        var sent: u32 = undefined;
        if (Win.WSASendMsg(self.socket, &msg, 0, &sent, null, null) == 0) {
            if (sent != bytes.len) return error.WriteFailed;
            return;
        }
        // The provider can support the socket option but reject segmentation
        // on this route. A failed datagram send transferred no bytes.
        self.segmented = false;
    }
    var remaining: []const u8 = bytes;
    while (remaining.len != 0) {
        const size = @min(remaining.len, segment);
        try self.send(io, peer, remaining[0..size]);
        remaining = remaining[size..];
    }
}

pub fn tryReceive(self: Udp, buf: []u8) !?[]u8 {
    const n = Win.recv(self.socket, buf.ptr, @intCast(buf.len), 0);
    if (n >= 0) return buf[0..@intCast(n)];
    return switch (Win.WSAGetLastError()) {
        would_block => null,
        10054 => error.PortUnreachable,
        10040 => error.MessageOversize,
        else => error.ReadFailed,
    };
}

pub fn receive(self: Udp, io: Io, buf: []u8, timeout_ns: ?u64) ![]u8 {
    const end = if (timeout_ns) |ns| Io.Clock.awake.now(io).addDuration(.{ .nanoseconds = ns }) else null;
    while (true) {
        try io.checkCancel();
        if (try self.tryReceive(buf)) |data| {
            if (data.len != 0) return data;
            continue;
        }
        try completion.wait(io, self.input, end);
        var events: NetworkEvents = undefined;
        if (Win.WSAEnumNetworkEvents(self.socket, self.input, &events) != 0) return error.ReadFailed;
        if (events.flags & fd_read != 0 and events.errors[0] != 0) return error.ReadFailed;
    }
}
