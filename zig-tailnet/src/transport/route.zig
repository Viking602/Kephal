//! Ask the OS which local interface would reach a discovery server.
//! UDP connect selects a route without transmitting a datagram. Advertise
//! only that interface and the real discovery socket's listening port.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Address = Io.net.IpAddress;
const ip = @import("../netstack/ip.zig");
const disco = @import("disco.zig");

pub fn local(io: Io, server: ip.Endpoint, port: u16) ?ip.Endpoint {
    if (port == 0 or !disco.routable(server)) return null;
    const peer = server.netAddress();
    const source = if (builtin.os.tag == .windows) winSource(peer) orelse return null else blk: {
        const udp = peer.connect(io, .{ .mode = .dgram, .protocol = .udp }) catch return null;
        defer udp.close(io);
        break :blk udp.socket.address;
    };
    const ep = ip.Endpoint{ .ip = ip.Ip.fromNet(source), .port = port };
    return if (disco.routable(ep) and server.ip.is4() == ep.ip.is4()) ep else null;
}

fn winSource(peer: Address) ?Address {
    // On Zig 0.17.1 the Windows threaded UDP connect implementation returns
    // the pre-connect wildcard bind. Query the selected address via Winsock.
    const ws = std.os.windows.ws2_32;
    const Win = struct {
        extern "ws2_32" fn WSAStartup(u16, *anyopaque) callconv(.winapi) i32;
        extern "ws2_32" fn WSACleanup() callconv(.winapi) i32;
        extern "ws2_32" fn WSASocketW(i32, i32, i32, ?*anyopaque, u32, u32) callconv(.winapi) usize;
        extern "ws2_32" fn closesocket(usize) callconv(.winapi) i32;
        extern "ws2_32" fn connect(usize, *const anyopaque, i32) callconv(.winapi) i32;
        extern "ws2_32" fn getsockname(usize, *anyopaque, *i32) callconv(.winapi) i32;
    };
    var data: [512]u8 align(8) = undefined;
    if (Win.WSAStartup(0x0202, &data) != 0) return null;
    defer _ = Win.WSACleanup();
    var addr: Io.Threaded.PosixAddress = undefined;
    const len = Io.Threaded.addressToPosix(&peer, &addr);
    const no_inherit = 0x80;
    const socket = Win.WSASocketW(addr.any.family, ws.SOCK.DGRAM, ws.IPPROTO.UDP, null, 0, no_inherit);
    if (socket == std.math.maxInt(usize)) return null;
    defer _ = Win.closesocket(socket);
    if (Win.connect(socket, &addr, @intCast(len)) != 0) return null;
    var local_len: i32 = @sizeOf(Io.Threaded.PosixAddress);
    if (Win.getsockname(socket, &addr, &local_len) != 0 or local_len < len) return null;
    return Io.Threaded.addressFromPosix(&addr);
}

test "select a local candidate without sending or changing the listening socket" {
    const t = std.testing;
    const loop = ip.Endpoint{ .ip = try .parse("127.0.0.1"), .port = 3478 };
    const selected = local(t.io, loop, 41197) orelse return error.NoLocalCandidate;
    try t.expect(selected.ip.eql(loop.ip));
    try t.expectEqual(41197, selected.port);
    try t.expect(local(t.io, .{ .ip = try .parse("100.64.1.1"), .port = 3478 }, 41197) == null);
}
