//! Small, versioned service announcements. A beacon is a routing hint only.
//! The application must independently authorize each direction of access.
const std = @import("std");
const builtin = @import("builtin");
const Map = @import("control/netmap.zig");
const ip = @import("netstack/ip.zig");
const Str = []const u8;
pub const magic = "KPH.D1";
pub const Kind = enum(u8) { query = 1, here, request, response };
pub const max_peers = 128;
pub const lifetime = 48;
pub const Header = extern struct {
    prefix: [magic.len]u8 = magic.*,
    tag: u8 = @backingInt(Kind.query),
    node: [32]u8,
    public: [32]u8,
    label: [64]u8 = @splat(0),

    pub fn init(id: Str, public: [32]u8, title: Str) !Header {
        if (id.len != 32) return error.BadIdentity;
        var h = Header{ .node = id[0..32].*, .public = public };
        var n = @min(title.len, h.label.len);
        while (n > 0 and !std.unicode.utf8ValidateSlice(title[0..n])) n -= 1;
        for (title[0..n], 0..) |c, i| h.label[i] = if (std.ascii.isControl(c)) ' ' else c;
        return h;
    }

    pub fn parse(data: Str) ?Header {
        if (data.len < @sizeOf(Header) or !std.mem.startsWith(u8, data, magic)) return null;
        const h = std.mem.bytesToValue(Header, data[0..@sizeOf(Header)]);
        const tag = std.enums.fromInt(Kind, h.tag) orelse return null;
        if ((tag == .query or tag == .here) != (data.len == @sizeOf(Header))) return null;
        for (h.node) |c| if (!std.ascii.isHex(c)) return null;
        for (h.name()) |c| if (std.ascii.isControl(c)) return null;
        if (!std.unicode.utf8ValidateSlice(h.name()) or std.mem.allEqual(u8, &h.public, 0)) return null;
        return h;
    }

    pub fn kind(h: Header) Kind {
        return @fromBackingInt(h.tag);
    }

    pub fn name(h: *const Header) Str {
        return std.mem.sliceTo(&h.label, 0);
    }
};

pub fn localAddress(addr: ip.Ip) bool {
    if (!addr.is4()) return false;
    const v = addr.raw[12..];
    return v[0] == 10 or (v[0] == 172 and v[1] >= 16 and v[1] <= 31) or
        (v[0] == 192 and v[1] == 168) or (v[0] == 169 and v[1] == 254) or
        (builtin.is_test and v[0] == 127);
}

/// LAN has no control plane. Learn only the source of a short announcement,
/// never an address from its payload. No routes or authorizations are added.
pub fn learn(map: *Map, a: std.mem.Allocator, addr: ip.Endpoint, h: Header, now: i64) !void {
    const me = map.local orelse return;
    if (h.kind() != .query and h.kind() != .here) return;
    if (std.mem.eql(u8, me.stable_id.slice(), &h.node) or !localAddress(addr.ip)) return;
    const id = std.hash.Wyhash.hash(0, &h.node);
    if (map.peers.getPtr(id)) |old| {
        if (!std.mem.eql(u8, old.stable_id.slice(), &h.node)) return;
    }
    // A DHCP lease may be reassigned. The IP lookup must never return two
    // possible peers or retain a stale identity for a new occupant.
    if (map.byIp(addr.ip)) |prior| {
        if (prior.id != id) _ = map.peers.remove(prior.id);
    }
    if (!map.peers.contains(id) and map.peers.count() >= max_peers) return;
    try map.peers.put(a, id, .{
        .id = id,
        .stable_id = try .from(&h.node),
        .name = try .from(h.name()),
        .key = h.public,
        .ipv4 = addr.ip,
        .online = true,
        .expires = now + lifetime,
    });
}

test "LAN service announcements accept private sources only, with a bounded lifetime" {
    const t = std.testing;
    const h = try Header.init("0123456789abcdef0123456789abcdef", @splat(7), "desk");
    try t.expect(Header.parse(std.mem.asBytes(&h)[0..40]) == null);
    try t.expectEqualStrings("desk", Header.parse(std.mem.asBytes(&h)).?.name());
    var map = Map{ .local = .{ .id = 1, .key = @splat(2), .stable_id = try .from("self") } };
    defer map.deinit(t.allocator);
    for ([_]Str{ "100.100.100.100", "203.0.113.1", "172.32.1.1", "224.0.0.1" }) |src|
        try learn(&map, t.allocator, .{ .ip = try .parse(src), .port = 1 }, h, 1);
    try t.expectEqual(0, map.peers.count());
    const src = try ip.Ip.parse("192.168.9.8");
    try learn(&map, t.allocator, .{ .ip = src, .port = 1 }, h, 1);
    try t.expect(map.byIp(src).?.usable(2));
    try t.expect(!map.byIp(src).?.usable(1 + lifetime));
    const laptop = try Header.init("abcdef0123456789abcdef0123456789", @splat(8), "laptop");
    try learn(&map, t.allocator, .{ .ip = src, .port = 1 }, laptop, 60);
    try t.expectEqual(1, map.peers.count());
    try t.expectEqualStrings(&laptop.node, map.byIp(src).?.stable_id.slice());
    const moved = try ip.Ip.parse("192.168.9.9");
    try learn(&map, t.allocator, .{ .ip = moved, .port = 1 }, laptop, 62);
    try t.expect(map.byIp(src) == null);
    try t.expectEqualStrings(&laptop.node, map.byIp(moved).?.stable_id.slice());
}
