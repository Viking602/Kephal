//! Tailscale STUN binding request and RFC 5389 response matching.
const std = @import("std");
const ip = @import("../netstack/ip.zig");
const read = std.mem.readInt;
const write = std.mem.writeInt;
const magic = "\x21\x12\xa4\x42";
pub const Id = [12]u8;

pub fn request(tx: Id) [40]u8 {
    var out: [40]u8 = undefined;
    out[0..8].* = "\x00\x01\x00\x14".* ++ magic.*;
    out[8..20].* = tx;
    out[20..36].* = "\x80\x22\x00\x08tailnode\x80\x28\x00\x04".*;
    write(u32, out[36..40], std.hash.Crc32.hash(out[0..32]) ^ 0x5354554e, .big);
    return out;
}

pub fn isResponse(bytes: []const u8) bool {
    return bytes.len >= 20 and read(u16, bytes[0..2], .big) == 0x0101 and std.mem.eql(u8, bytes[4..8], magic);
}

/// The caller also matches the source endpoint and probe expiry.
pub fn response(bytes: []const u8, tx: Id) !ip.Endpoint {
    if (!isResponse(bytes) or read(u16, bytes[2..4], .big) != bytes.len - 20 or
        !std.mem.eql(u8, bytes[8..20], &tx)) return error.InvalidBinding;
    var pos: usize = 20;
    var mapped: ?ip.Endpoint = null;
    while (pos < bytes.len) {
        if (bytes.len - pos < 4) return error.InvalidBinding;
        const typ = read(u16, bytes[pos..][0..2], .big);
        const len: usize = read(u16, bytes[pos + 2 ..][0..2], .big);
        pos += 4;
        const next = pos + std.mem.alignForward(usize, len, 4);
        if (next > bytes.len) return error.InvalidBinding;
        const data = bytes[pos..][0..len];
        pos = next;
        const coded = typ == 0x20 or typ == 0x8020;
        if (!coded and typ != 1) continue;
        if (len < 4 or data[0] != 0) return error.InvalidBinding;
        const n: usize = switch (data[1]) {
            1 => 4,
            2 => 16,
            else => return error.InvalidBinding,
        };
        if (len != 4 + n) return error.InvalidBinding;
        var port = read(u16, data[2..4], .big);
        if (coded) port ^= 0x2112;
        if (port == 0) return error.InvalidBinding;
        var raw: [16]u8 = @splat(0);
        if (n == 4) @memset(raw[10..12], 0xff);
        for (0..n) |i| raw[16 - n + i] = data[4 + i] ^ (if (coded) bytes[4 + i] else 0);
        mapped = .{ .ip = .{ .raw = raw }, .port = port };
        if (coded) return mapped.?;
    }
    return mapped orelse error.MissingAddress;
}

test "STUN transaction binding and IPv4 mapped address" {
    const id = "tailnet-test".*;
    const data = "\x01\x01\x00\x0c" ++ magic ++ "tailnet-test" ++ "\x00\x20\x00\x08\x00\x01\x01\x13\xe1\x12\xa6\x43";
    const addr = try response(data, id);
    try std.testing.expect(addr.ip.eql(try ip.Ip.parse("192.0.2.1")));
    try std.testing.expectEqual(0x2001, addr.port);
    try std.testing.expectError(error.InvalidBinding, response(data, @splat(0)));
    try std.testing.expectError(error.InvalidBinding, response(data[0..30], id));
    _ = request(id);
}

test "IPv6 STUN bindings include all transaction bytes in XOR-MAPPED-ADDRESS" {
    const id = "abcdefABCDEF".*;
    var data = "\x01\x01\x00\x18".* ++ magic.* ++ id ++ "\x00\x20\x00\x14\x00\x02\x32\x34".* ++ @as([16]u8, @splat(0));
    const addr = try ip.Ip.parse("2001:db8:5:7::1234");
    for (addr.raw, 0..) |b, i| data[i + 28] = b ^ data[4 + i];
    const binding = try response(&data, id);
    try std.testing.expect(binding.ip.eql(addr));
    try std.testing.expectEqual(0x1326, binding.port);
}
