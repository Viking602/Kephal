//! Each stream starts with an empty map and a deny-all filter. Retain only
//! host addresses, never routes. Apply updates under the owning node lock.
const std = @import("std");
const shared = @import("shared");
const Channel = @import("channel.zig");
const Policy = @import("../policy/filter.zig");
const ip = @import("../netstack/ip.zig");
const Key = @import("../noise.zig").Key;
const Map = @This();
const Str = []const u8;
const Allocator = std.mem.Allocator;
const Address = std.Io.net.IpAddress;

pub const Text = struct {
    bytes: [255]u8 = @splat(0),
    len: u8 = 0,

    pub fn from(s: Str) !Text {
        if (s.len > 255 or std.mem.indexOfAny(u8, s, "\r\n\x00") != null) return error.BadName;
        var b = Text{ .len = @intCast(s.len) };
        @memcpy(b.bytes[0..s.len], s);
        return b;
    }

    pub fn slice(t: *const Text) Str {
        return t.bytes[0..t.len];
    }
};

const Machine = struct {
    ID: u64,
    StableID: Str = "",
    Name: Str = "",
    Key: Str,
    KeyExpiry: Str = "",
    DiscoKey: Str = "",
    Addresses: ?[]const Str = null,
    AllowedIPs: ?[]const Str = null,
    Endpoints: ?[]const Str = null,
    HomeDERP: u16 = 0,
    DERP: Str = "",
    Expired: bool = false,
    Online: ?bool = null,
    UnsignedPeerAPIOnly: bool = false,
    IsJailed: bool = false,
    IsWireGuardOnly: bool = false,
};

const Patch = struct {
    NodeID: u64,
    Key: ?Str = null,
    KeyExpiry: ?Str = null,
    DiscoKey: ?Str = null,
    Endpoints: ?[]const Str = null,
    DERPRegion: u16 = 0,
    Online: ?bool = null,
};

pub fn expiry(text: Str) i64 {
    if (text.len == 0 or std.mem.eql(u8, text, "0001-01-01T00:00:00Z")) return std.math.maxInt(i64);
    return (shared.time.parse(text, .{}) orelse return 0).seconds;
}

pub const Peer = struct {
    id: u64,
    stable_id: Text = .{},
    name: Text = .{},
    key: Key,
    disco: ?Key = null,
    ipv4: ?ip.Ip = null,
    ipv6: ?ip.Ip = null,
    home: u16 = 0,
    online: ?bool = null,
    endpoints: [16]Address = undefined,
    endpoint_count: u8 = 0,
    expires: i64 = std.math.maxInt(i64),
    blocked: bool = false,

    pub fn usable(peer: *const Peer, now: i64) bool {
        return !peer.blocked and peer.expires > now and (peer.ipv4 != null or peer.ipv6 != null);
    }

    pub fn owns(peer: *const Peer, addr: ip.Ip) bool {
        const allowed = if (addr.is4()) peer.ipv4 else peer.ipv6;
        return allowed != null and allowed.?.eql(addr);
    }

    fn setEndpoints(peer: *Peer, list: []const Str) void {
        peer.endpoint_count = 0;
        for (list) |text| {
            if (peer.endpoint_count == peer.endpoints.len) break;
            const ep = Address.parseLiteral(text) catch continue;
            if (ep.getPort() == 0 or ip.Ip.fromNet(ep).isTailnet()) continue;
            peer.endpoints[peer.endpoint_count] = ep;
            peer.endpoint_count += 1;
        }
    }

    pub fn addIP(peer: *Peer, text: Str) void {
        const raw = std.mem.sliceTo(text, '/');
        const a = ip.Ip.parse(raw) catch return;
        if (!a.isTailnet()) return;
        if (text.len != raw.len and !std.mem.eql(u8, text[raw.len..], if (a.is4()) "/32" else "/128")) return;
        if (a.is4()) peer.ipv4 = a else peer.ipv6 = a;
    }

    fn from(m: Machine) !Peer {
        var p = Peer{
            .id = m.ID,
            .stable_id = try .from(m.StableID),
            .name = try .from(std.mem.trimEnd(u8, m.Name, ".")),
            .key = try Channel.parseKey(m.Key, "nodekey:"),
            .disco = Channel.parseKey(m.DiscoKey, "discokey:") catch null,
            .home = m.HomeDERP,
            .online = m.Online,
            .expires = expiry(m.KeyExpiry),
            .blocked = m.ID == 0 or m.Expired or m.UnsignedPeerAPIOnly or m.IsJailed or m.IsWireGuardOnly,
        };
        if (p.home == 0 and std.mem.startsWith(u8, m.DERP, "127.3.3.40:"))
            p.home = std.fmt.parseInt(u16, m.DERP["127.3.3.40:".len..], 10) catch 0;
        for (m.Addresses orelse &.{}) |addr| {
            if (m.AllowedIPs) |allowed| {
                for (allowed) |route| {
                    if (std.mem.eql(u8, addr, route)) break;
                } else continue;
            }
            p.addIP(addr);
        }
        p.setEndpoints(m.Endpoints orelse &.{});
        return p;
    }
};

const DerpNode = struct {
    HostName: Str,
    IPv4: Str = "",
    IPv6: Str = "",
    DERPPort: u16 = 0,
    STUNPort: i32 = 0,
    STUNOnly: bool = false,
    InsecureForTests: bool = false,
};

const Region = struct {
    RegionID: u16,
    Nodes: ?[]const DerpNode = null,
    Avoid: bool = false,
    NoMeasureNoHome: bool = false,
};

pub const Relay = struct {
    id: u16,
    host: Text,
    port: u16,
    stun_port: u16,
    v4: ?[4]u8 = null,
    v6: ?[16]u8 = null,
    preferred: bool,
};

const Update = struct {
    Node: ?Machine = null,
    Peers: ?[]const Machine = null,
    PeersRemoved: ?[]const u64 = null,
    PeersChanged: ?[]const Machine = null,
    PeersChangedPatch: ?[]const Patch = null,
    OnlineChange: ?std.json.ArrayHashMap(bool) = null,
    PacketFilter: ?[]const Policy.Rule = null,
    PacketFilters: ?Policy.Updates = null,
    DERPMap: ?struct { Regions: ?std.json.ArrayHashMap(Region) = null } = null,
    TKAInfo: ?struct { Disabled: bool = false } = null,
    Domain: Str = "",
};

local: ?Peer = null,
domain: Text = .{},
peers: std.AutoHashMapUnmanaged(u64, Peer) = .empty,
relays: std.ArrayList(Relay) = .empty,
filter: Policy = .{},

pub fn deinit(map: *Map, a: Allocator) void {
    map.peers.deinit(a);
    map.filter.deinit(a);
    map.relays.deinit(a);
    map.* = .{};
}

pub fn byKey(map: *const Map, key: Key) ?*const Peer {
    var it = map.peers.valueIterator();
    while (it.next()) |p| if (std.mem.eql(u8, &p.key, &key)) return p;
    return null;
}

pub fn byIp(map: *const Map, addr: ip.Ip) ?*const Peer {
    var it = map.peers.valueIterator();
    while (it.next()) |p| if (p.owns(addr)) return p;
    return null;
}

pub fn allows(map: *const Map, peer: *const Peer, src: ip.Endpoint, dst: ip.Endpoint, now: i64) bool {
    const local = &(map.local orelse return false);
    return local.usable(now) and local.owns(dst.ip) and peer.usable(now) and peer.owns(src.ip) and map.filter.allows(src, dst);
}

fn insert(map: *Map, a: Allocator, m: Machine) !void {
    if (map.peers.count() >= 65536) return error.PeerLimit;
    try map.peers.put(a, m.ID, try Peer.from(m));
}

pub fn apply(map: *Map, a: Allocator, local_key: Key, bytes: Str) !void {
    // Retaining a stale allow-list on a decode or allocation failure is unsafe.
    errdefer map.deinit(a);
    const resp = try std.json.parseFromSlice(Update, a, bytes, .{ .ignore_unknown_fields = true });
    defer resp.deinit();
    const m = resp.value;
    if (m.TKAInfo) |tka| if (!tka.Disabled) return error.TailnetLockUnsupported;
    if (m.Domain.len > 0) map.domain = try Text.from(m.Domain);
    if (m.Node) |node| {
        const local = try Peer.from(node);
        if (!std.mem.eql(u8, &local.key, &local_key) or local.blocked) return error.InvalidSelf;
        map.local = local;
    }
    if (m.Peers) |list| {
        map.peers.clearRetainingCapacity();
        for (list) |peer| try map.insert(a, peer);
    }
    for (m.PeersRemoved orelse &.{}) |id| _ = map.peers.remove(id);
    for (m.PeersChanged orelse &.{}) |peer| try map.insert(a, peer);
    for (m.PeersChangedPatch orelse &.{}) |update| {
        const peer = map.peers.getPtr(update.NodeID) orelse continue;
        if (update.Key) |key| peer.key = try Channel.parseKey(key, "nodekey:");
        if (update.DiscoKey) |key| peer.disco = Channel.parseKey(key, "discokey:") catch null;
        if (update.KeyExpiry) |time| peer.expires = expiry(time);
        if (update.DERPRegion != 0) peer.home = update.DERPRegion;
        if (update.Online) |on| peer.online = on;
        if (update.Endpoints) |list| peer.setEndpoints(list);
    }
    if (m.OnlineChange) |change| {
        var it = change.map.iterator();
        while (it.next()) |entry| {
            const id = try std.fmt.parseInt(u64, entry.key_ptr.*, 10);
            if (map.peers.getPtr(id)) |p| p.online = entry.value_ptr.*;
        }
    }
    if (m.DERPMap) |relays| if (relays.Regions) |regions| {
        map.relays.clearRetainingCapacity();
        for (regions.map.values()) |region| {
            for (region.Nodes orelse &.{}) |node| {
                if (node.STUNOnly or region.RegionID == 0 or node.HostName.len == 0) continue;
                if (node.InsecureForTests and !@import("builtin").is_test) continue;
                for (node.HostName) |c| {
                    if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '.') return error.BadRelayName;
                }
                const stun = std.math.cast(u16, node.STUNPort) orelse 0;
                try map.relays.append(a, .{
                    .id = region.RegionID,
                    .host = try .from(node.HostName),
                    .port = if (node.DERPPort == 0) 443 else node.DERPPort,
                    .stun_port = if (node.STUNPort == 0) 3478 else stun,
                    .v4 = if (std.Io.net.Ip4Address.parse(node.IPv4, 0)) |ip4| ip4.bytes else |_| null,
                    .v6 = if (std.Io.net.Ip6Address.parse(node.IPv6, 0)) |ip6| ip6.bytes else |_| null,
                    .preferred = !region.NoMeasureNoHome and !region.Avoid,
                });
            }
        }
    };
    try map.filter.update(a, m.PacketFilter, m.PacketFilters);
}

test "a revoked, expired or rekeyed peer cannot keep sending under its old identity" {
    const t = std.testing;
    const key: Key = @splat(0x12);
    const pubkey = "nodekey:".* ++ std.fmt.bytesToHex(key, .lower);
    const bytes = try std.json.Stringify.valueAlloc(t.allocator, .{
        .Peers = .{.{ .ID = 42, .Key = &pubkey, .Addresses = .{"100.64.0.4/32"} }},
        .PacketFilter = .{.{ .SrcIPs = .{"*"}, .DstPorts = .{.{ .IP = "*", .Ports = .{ .First = 0, .Last = 65535 } }} }},
    }, .{});
    defer t.allocator.free(bytes);
    const s = ip.Endpoint{ .ip = try .parse("100.64.0.4"), .port = 9000 };
    const d = ip.Endpoint{ .ip = try .parse("100.64.0.2"), .port = 9010 };
    var map: Map = .{ .local = .{ .id = 2, .key = @splat(1), .ipv4 = d.ip } };
    defer map.deinit(t.allocator);
    try map.apply(t.allocator, key, bytes);
    try t.expect(map.allows(map.byKey(key).?, s, d, 0));
    try t.expect(!map.allows(map.byKey(key).?, d, d, 0));
    try map.apply(t.allocator, key, "{\"PeersChangedPatch\":[{\"NodeID\":42,\"KeyExpiry\":\"1970-01-01T00:00:02Z\"}]}");
    try t.expect(!map.allows(map.byKey(key).?, s, d, 3));
    try map.apply(t.allocator, key, "{\"PeersRemoved\":[42]}");
    try t.expect(map.byKey(key) == null);
    try t.expectError(error.TailnetLockUnsupported, map.apply(t.allocator, key, "{\"TKAInfo\":{}}"));
    try t.expect(map.local == null);
}
