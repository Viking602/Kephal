//! Linux UDP offloads are negotiated per socket. The fallback sends
//! ordinary datagrams and preserves both the peer and message boundaries.
const std = @import("std");
const Io = std.Io;
const net = Io.net;
const posix = std.posix;
const linux = std.os.linux;
const Offload = @This();
const endian = @import("builtin").cpu.arch.endian();

connected: bool = false,
send_enabled: bool = true,
receive_enabled: bool = false,
receive_ahead: ?u64 = null,
pending: []u8 = &.{},
stride: usize = 0,

/// Pin the same peer Transport checks on receive. IP_MTU/IPV6_MTU
/// require a connected datagram socket.
pub fn pathMtu(self: *Offload, socket: net.Socket, peer: *const net.IpAddress) ?u32 {
    const v6 = peer.* == .ip6;
    const level: i32 = if (v6) linux.IPPROTO.IPV6 else linux.IPPROTO.IP;
    const discover: u32 = if (v6) linux.IPV6.PMTUDISC_DO else linux.IP.PMTUDISC_DO;
    posix.setsockopt(socket.handle, level, if (v6) linux.IPV6.MTU_DISCOVER else linux.IP.MTU_DISCOVER, std.mem.asBytes(&discover)) catch return null;
    var address: Io.Threaded.PosixAddress = undefined;
    const len = Io.Threaded.addressToPosix(peer, &address);
    if (std.c.connect(socket.handle, &address.any, len) != 0) return null;
    self.connected = true;
    var mtu: u32 = 0;
    var size: std.c.socklen_t = @sizeOf(u32);
    if (std.c.getsockopt(socket.handle, level, if (v6) linux.IPV6.MTU else linux.IP.MTU, &mtu, &size) != 0 or size != @sizeOf(u32)) return null;
    return mtu;
}

/// Enable GRO only after the final coalesced handshake packet is consumed.
/// During the handshake Transport uses a separate receive path with a timeout.
pub fn enable(self: *Offload, socket: net.Socket) void {
    const one: c_int = 1;
    posix.setsockopt(socket.handle, linux.IPPROTO.UDP, linux.UDP.GRO, std.mem.asBytes(&one)) catch return;
    self.receive_enabled = true;
    // Linux caps the requested size. SO_RCVBUF includes bookkeeping, so
    // leave space for overhead before rounding down.
    var size: c_int = 0;
    var len: std.c.socklen_t = @sizeOf(c_int);
    if (std.c.getsockopt(socket.handle, posix.SOL.SOCKET, posix.SO.RCVBUF, &size, &len) == 0 and size > 0) {
        const available: u64 = @intCast(size);
        self.receive_ahead = @max(128 << 10, std.mem.alignBackward(u64, available -| (16 << 10), 64 << 10));
    }
}

/// A UDP_SEGMENT message carries equal segments followed by an optional
/// shorter tail. A failed atomic send is safe to retry without offload.
pub fn send(self: *Offload, io: Io, socket: net.Socket, peer: *const net.IpAddress, data: []const u8, messages: []const net.OutgoingMessage) !bool {
    if (messages.len == 1) {
        if (!self.connected) return false;
        try io.checkCancel();
        const n = std.c.send(socket.handle, data.ptr, data.len, posix.MSG.DONTWAIT | posix.MSG.NOSIGNAL);
        if (n == data.len) return true;
        if (n >= 0) return error.WriteFailed;
        switch (posix.errno(n)) {
            .AGAIN, .INTR, .NOBUFS => return false,
            .MSGSIZE => return error.MessageOversize,
            .CONNREFUSED => return error.ConnectionRefused,
            .CONNRESET => return error.ConnectionResetByPeer,
            .HOSTUNREACH => return error.HostUnreachable,
            .NETUNREACH => return error.NetworkUnreachable,
            .NETDOWN => return error.NetworkDown,
            .ACCES => return error.AccessDenied,
            else => return error.WriteFailed,
        }
    }
    if (!self.send_enabled) return false;
    const first = messages[0].data_len;
    if (messages[messages.len - 1].data_len > first) return false;
    for (messages[1 .. messages.len - 1]) |msg| if (msg.data_len != first) return false;

    try io.checkCancel();
    var control: [net.cmsg.space(2)]u8 align(net.cmsg_align) = @splat(0);
    const cmsg: *align(net.cmsg_align) posix.cmsghdr = @ptrCast(&control);
    cmsg.* = .{ .len = net.cmsg.len(2), .level = linux.IPPROTO.UDP, .type = linux.UDP.SEGMENT };
    std.mem.writeInt(u16, net.cmsg.data(cmsg)[0..2], @intCast(first), endian);
    var address: Io.Threaded.PosixAddress = undefined;
    var iov: posix.iovec_const = .{ .base = data.ptr, .len = data.len };
    const header: posix.msghdr_const = .{
        .name = &address.any,
        .namelen = Io.Threaded.addressToPosix(peer, &address),
        .iov = (&iov)[0..1],
        .iovlen = 1,
        .control = &control,
        .controllen = control.len,
        .flags = 0,
    };
    const sent = std.c.sendmsg(socket.handle, &header, posix.MSG.DONTWAIT | posix.MSG.NOSIGNAL);
    if (sent == data.len) return true;
    if (sent >= 0) return error.WriteFailed;
    switch (posix.errno(sent)) {
        .AGAIN, .INTR, .NOBUFS => {},
        else => self.send_enabled = false,
    }
    return false;
}

fn take(self: *Offload) []u8 {
    const n = @min(self.pending.len, self.stride);
    const packet = self.pending[0..n];
    self.pending = self.pending[n..];
    return packet;
}

fn unpack(self: *Offload, data: []u8, control: []align(net.cmsg_align) u8) []u8 {
    var it: net.cmsg.Iterator = .{ .control = control };
    while (it.next()) |cmsg| {
        if (cmsg.header.level != linux.IPPROTO.UDP or cmsg.header.type != linux.UDP.GRO or cmsg.data.len < 4) continue;
        const size = std.mem.readInt(u32, cmsg.data[0..4], endian);
        if (size == 0 or size >= data.len) continue;
        self.stride = size;
        self.pending = data;
        return self.take();
    }
    return data;
}

/// The caller keeps the receive buffer alive until pending is empty. Only
/// the reader accesses pending. The sender uses its own independent flag.
pub fn receive(self: *Offload, io: Io, socket: net.Socket, peer: *const net.IpAddress, buf: []u8, wait: ?Io.Timeout) !?[]u8 {
    if (self.pending.len != 0) return self.take();
    var control: [net.cmsg.space(4)]u8 align(net.cmsg_align) = undefined;
    if (wait) |timeout| {
        var msg: net.IncomingMessage = .init;
        msg.control = &control;
        const op: Io.Operation = .{ .net_receive = .{
            .socket_handle = socket.handle,
            .message_buffer = (&msg)[0..1],
            .data_buffer = buf,
            .flags = .{},
        } };
        const err, const count = (if (timeout == .none) try io.operate(op) else try io.operateTimeout(op, timeout)).net_receive;
        if (err) |e| return e;
        if (count != 1 or !msg.from.eql(peer) or msg.flags.trunc or msg.flags.ctrunc or msg.data.len == 0) return null;
        return self.unpack(msg.data, @alignCast(msg.control));
    }
    var address: Io.Threaded.PosixAddress = undefined;
    var iov: posix.iovec = .{ .base = buf.ptr, .len = buf.len };
    var msg: posix.msghdr = .{
        .name = &address.any,
        .namelen = @sizeOf(Io.Threaded.PosixAddress),
        .iov = (&iov)[0..1],
        .iovlen = 1,
        .control = &control,
        .controllen = control.len,
        .flags = 0,
    };
    const n = std.c.recvmsg(socket.handle, &msg, posix.MSG.DONTWAIT);
    if (n <= 0 or msg.flags & (posix.MSG.TRUNC | posix.MSG.CTRUNC) != 0 or !Io.Threaded.addressFromPosix(&address).eql(peer)) return null;
    return self.unpack(buf[0..@intCast(n)], control[0..msg.controllen]);
}

test "GRO separates a short final datagram without copying" {
    var state: Offload = .{};
    var control: [net.cmsg.space(4)]u8 align(net.cmsg_align) = @splat(0);
    const cmsg: *align(net.cmsg_align) posix.cmsghdr = @ptrCast(&control);
    cmsg.* = .{ .len = net.cmsg.len(4), .level = linux.IPPROTO.UDP, .type = linux.UDP.GRO };
    std.mem.writeInt(u32, net.cmsg.data(cmsg)[0..4], 3, endian);
    var bytes = "abcdefg".*;
    try std.testing.expectEqualStrings("abc", state.unpack(&bytes, &control));
    try std.testing.expectEqualStrings("def", state.take());
    try std.testing.expectEqualStrings("g", state.take());
    try std.testing.expectEqual(@as(usize, 0), state.pending.len);
    try std.testing.expectEqualStrings(&bytes, state.unpack(&bytes, &.{}));
}

/// One-shot notification for the HTTP/3 writer. A caller joining a group
/// can disarm the notification and flush the entire queue immediately.
/// Otherwise a single expiration starts the writer, even if no caller
/// ever awaits a result. No timer runs while the queue is empty.
pub const SubmitTimer = struct {
    file: Io.File,

    pub fn init(io: Io) ?SubmitTimer {
        const fd = linux.timerfd_create(.MONOTONIC, .{ .CLOEXEC = true });
        if (linux.errno(fd) != .SUCCESS) return null;
        const timer: SubmitTimer = .{ .file = .{
            .handle = @intCast(fd),
            .flags = .{ .nonblocking = false },
        } };
        // Fall back to the portable event when a sandbox filters settime.
        timer.set(0) catch {
            timer.file.close(io);
            return null;
        };
        return timer;
    }

    fn set(timer: SubmitTimer, ns: u32) !void {
        const rc = linux.timerfd_settime(timer.file.handle, .{}, &.{
            .it_interval = .{ .sec = 0, .nsec = 0 },
            .it_value = .{ .sec = 0, .nsec = @intCast(ns) },
        }, null);
        if (linux.errno(rc) != .SUCCESS) return error.SystemResources;
    }

    pub fn arm(timer: SubmitTimer, us: u8) !void {
        // A zero it_value would disarm the timer.
        try timer.set(@max(1, @as(u32, us) * std.time.ns_per_us));
    }

    pub fn disarm(timer: SubmitTimer) void {
        // A stale expiration is harmless. The writer checks the queue
        // under the lock, even if a new submission has already arrived.
        timer.set(0) catch {};
    }

    pub fn wait(timer: SubmitTimer, io: Io) !void {
        var count: u64 = undefined;
        const n = try timer.file.readStreaming(io, &.{std.mem.asBytes(&count)});
        if (n != @sizeOf(u64)) return error.Unexpected;
    }
};
