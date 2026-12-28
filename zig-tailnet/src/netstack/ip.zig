//! Address and UDP support for an application endpoint. Only complete IP
//! datagrams addressed to this node are accepted. There is no IP forwarding,
//! fragmentation, extension-header processing or subnet routing here.
const std = @import("std");
const net = std.Io.net;
const Str = []const u8;

pub const Ip = struct {
    /// Four-octet addresses are stored with an IPv4-mapped IPv6 prefix.
    raw: [16]u8,
    const mapped = [12]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 255 };

    pub fn parse(text: Str) !Ip {
        const ip = try net.IpAddress.parse(text, 0);
        if (ip == .ip6 and net.Ip4Address.fromIp6(ip.ip6) != null) return error.MappedLiteral;
        return fromNet(ip);
    }

    pub fn fromNet(ip: net.IpAddress) Ip {
        return .{ .raw = net.Ip6Address.fromAny(ip).bytes };
    }

    pub fn is4(ip: Ip) bool {
        return std.mem.eql(u8, ip.raw[0..12], &mapped);
    }

    pub fn isTailnet(ip: Ip) bool {
        if (ip.is4()) return ip.raw[12] == 100 and (ip.raw[13] & 0xc0) == 64;
        return std.mem.eql(u8, ip.raw[0..6], &.{ 0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0 });
    }

    pub fn netAddress(ip: Ip, port: u16) net.IpAddress {
        if (ip.is4()) return .{ .ip4 = .{ .bytes = ip.raw[12..].*, .port = port } };
        return .{ .ip6 = .{ .bytes = ip.raw, .port = port } };
    }

    pub fn eql(ip: Ip, other: Ip) bool {
        return std.mem.eql(u8, &ip.raw, &other.raw);
    }

    pub fn matches(ip: Ip, range: Str) bool {
        if (std.mem.eql(u8, range, "*")) return true;
        if (std.mem.indexOfScalar(u8, range, '-')) |dash| {
            const first = parse(range[0..dash]) catch return false;
            const last = parse(range[dash + 1 ..]) catch return false;
            return first.is4() == ip.is4() and last.is4() == ip.is4() and
                std.mem.order(u8, &ip.raw, &first.raw) != .lt and std.mem.order(u8, &ip.raw, &last.raw) != .gt;
        }
        const i = std.mem.indexOfScalar(u8, range, '/') orelse return ip.eql(parse(range) catch return false);
        const network = parse(range[0..i]) catch return false;
        if (network.is4() != ip.is4()) return false;
        const bits = std.fmt.parseInt(u8, range[i + 1 ..], 10) catch return false;
        if (bits > @as(u8, if (ip.is4()) 32 else 128)) return false;
        const start: usize = if (ip.is4()) 12 else 0;
        const end = start + bits / 8;
        if (!std.mem.eql(u8, ip.raw[start..end], network.raw[start..end])) return false;
        if (bits % 8 == 0) return true;
        return (ip.raw[end] ^ network.raw[end]) >> @as(u3, @intCast(8 - bits % 8)) == 0;
    }
};

pub const Endpoint = struct {
    ip: Ip,
    port: u16,

    pub fn fromNet(address: net.IpAddress) Endpoint {
        return .{ .ip = .fromNet(address), .port = address.getPort() };
    }

    pub fn netAddress(ep: Endpoint) net.IpAddress {
        return ep.ip.netAddress(ep.port);
    }

    pub fn eql(a: Endpoint, b: Endpoint) bool {
        return a.port == b.port and a.ip.eql(b.ip);
    }
};

pub const Datagram = struct {
    src: Endpoint,
    dst: Endpoint,
    payload: Str,
};

pub const mtu = 1280;
pub const max_payload = mtu - 48;

fn sum(initial: u32, bytes: Str) u32 {
    var s = initial;
    var i: usize = 0;
    while (i + 1 < bytes.len) : (i += 2) s += std.mem.readInt(u16, bytes[i..][0..2], .big);
    if (i < bytes.len) s += @as(u32, bytes[i]) << 8;
    return s;
}

fn checksum(s: u32) u16 {
    var v = s;
    while (v > 65535) v = (v & 0xffff) + (v >> 16);
    return ~@as(u16, @intCast(v));
}

fn udpSum(packet: Str, off: usize) u16 {
    const addresses = if (off == 20) packet[12..20] else packet[8..40];
    return checksum(sum(sum(17 + @as(u32, @intCast(packet.len - off)), addresses), packet[off..]));
}

pub fn encode(out: []u8, msg: Datagram) ![]u8 {
    const v4 = msg.src.ip.is4();
    if (msg.dst.ip.is4() != v4 or msg.src.port == 0 or msg.dst.port == 0) return error.BadEndpoint;
    const off: usize = if (v4) 20 else 40;
    if (msg.payload.len > mtu - off - 8 or out.len < msg.payload.len + off + 8) return error.DatagramTooLarge;
    const packet = out[0 .. off + 8 + msg.payload.len];
    @memset(packet[0 .. off + 8], 0);
    if (v4) {
        packet[0] = 0x45;
        std.mem.writeInt(u16, packet[2..4], @intCast(packet.len), .big);
        packet[6] = 0x40;
        packet[8] = 64;
        packet[9] = 17;
        packet[12..16].* = msg.src.ip.raw[12..].*;
        packet[16..20].* = msg.dst.ip.raw[12..].*;
        std.mem.writeInt(u16, packet[10..12], checksum(sum(0, packet[0..20])), .big);
    } else {
        packet[0] = 0x60;
        std.mem.writeInt(u16, packet[4..6], @intCast(packet.len - off), .big);
        packet[6] = 17;
        packet[7] = 64;
        packet[8..24].* = msg.src.ip.raw;
        packet[24..40].* = msg.dst.ip.raw;
    }
    const udp = packet[off..];
    std.mem.writeInt(u16, udp[0..2], msg.src.port, .big);
    std.mem.writeInt(u16, udp[2..4], msg.dst.port, .big);
    std.mem.writeInt(u16, udp[4..6], @intCast(udp.len), .big);
    @memcpy(udp[8..], msg.payload);
    const check = udpSum(packet, off);
    std.mem.writeInt(u16, udp[6..8], if (check == 0) 0xffff else check, .big);
    return packet;
}

/// A WireGuard transport may include zero padding after the IP packet.
pub fn decode(bytes: Str) !Datagram {
    if (bytes.len < 28 or bytes.len > mtu) return error.InvalidPacket;
    var src: Ip = undefined;
    var dst: Ip = undefined;
    var off: usize = undefined;
    var n: usize = undefined;
    if (bytes[0] == 0x45) {
        if (bytes[9] != 17 or bytes[8] == 0 or (bytes[6] & 0xbf) != 0 or bytes[7] != 0 or
            checksum(sum(0, bytes[0..20])) != 0) return error.InvalidPacket;
        n = std.mem.readInt(u16, bytes[2..4], .big);
        off = 20;
        src = .{ .raw = Ip.mapped ++ bytes[12..16].* };
        dst = .{ .raw = Ip.mapped ++ bytes[16..20].* };
    } else if (bytes[0] >> 4 == 6 and bytes.len >= 48 and bytes[6] == 17 and bytes[7] > 0) {
        off = 40;
        n = off + std.mem.readInt(u16, bytes[4..6], .big);
        src = .{ .raw = bytes[8..24].* };
        dst = .{ .raw = bytes[24..40].* };
        if (src.is4() or dst.is4()) return error.InvalidPacket;
    } else return error.UnsupportedProtocol;
    if (n < off + 8 or n > bytes.len) return error.InvalidPacket;
    const udp = bytes[off..n];
    if (std.mem.readInt(u16, udp[4..6], .big) != udp.len) return error.InvalidPacket;
    if (std.mem.readInt(u16, udp[6..8], .big) != 0) {
        if (udpSum(bytes[0..n], off) != 0) return error.InvalidPacket;
    } else if (off != 20) return error.InvalidPacket;
    return .{
        .src = .{ .ip = src, .port = std.mem.readInt(u16, udp[0..2], .big) },
        .dst = .{ .ip = dst, .port = std.mem.readInt(u16, udp[2..4], .big) },
        .payload = udp[8..],
    };
}

test "UDP round trips with padding and verifies IP family, sizes and checksums" {
    const t = std.testing;
    for ([_]Str{ "100.64.1.2", "fd7a:115c:a1e0::42" }) |addr| {
        const ip = try Ip.parse(addr);
        const ep: Endpoint = .{ .ip = ip, .port = 5001 };
        var buf: [mtu]u8 = @splat(0);
        const packet = try encode(&buf, .{ .src = ep, .dst = ep, .payload = "hello" });
        const msg = try decode(buf[0 .. packet.len + 3]);
        try t.expect(msg.src.eql(ep) and msg.dst.eql(ep));
        try t.expectEqualStrings("hello", msg.payload);
        packet[packet.len - 1] ^= 1;
        try t.expectError(error.InvalidPacket, decode(packet));
        try t.expectError(error.InvalidPacket, decode(packet[0 .. packet.len - 1]));
    }
}

test "IPv4 and IPv6 ranges never mix" {
    const t = std.testing;
    const ip = try Ip.parse("100.127.1.2");
    try t.expect(ip.matches("100.64.0.0/10"));
    try t.expect(!ip.matches("100.64.0.0/11"));
    try t.expect(!ip.matches("::/0"));
    try t.expect(ip.matches("100.127.1.2-100.127.1.3"));
    try t.expect(!ip.matches("100.127.1.3-100.127.1.4"));
    try t.expect((try Ip.parse("fd7a:115c:a1e0::1")).matches("fd7a:115c:a1e0::/48"));
}
