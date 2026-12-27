//! Packet routing for the embedded user-space endpoint. All entry points
//! run under the node lock. Callbacks must not re-enter the node or wait on it.
const std = @import("std");
const ip = @import("netstack/ip.zig");
const disco = @import("transport/disco.zig");
const Wire = @import("transport/wireguard.zig");
const Map = @import("control/netmap.zig");
const Identity = @import("identity.zig");
const Key = @import("noise.zig").Key;
const Str = []const u8;
const Engine = @This();
const Allocator = std.mem.Allocator;
const Peer = Map.Peer;
const Endpoint = ip.Endpoint;
const max_links = 128;

pub const Route = union(enum) { direct: Endpoint, relay: u16 };
pub const Source = union(enum) { direct: Endpoint, relay: Key };
pub const Path = enum { system, direct, derp, unknown };
pub const Target = struct {
    stable_id: Map.Text,
    address: Endpoint,
    // A connection belongs to one transport incarnation. Restarting an
    // embedded peer rotates its disco key even when its IP stays the same.
    node_key: Key,
    disco_key: ?Key,

    pub fn from(peer: *const Peer, address: Endpoint) Target {
        return .{ .stable_id = peer.stable_id, .address = address, .node_key = peer.key, .disco_key = peer.disco };
    }

    pub fn sameTransport(x: *const Target, y: *const Target) bool {
        return x.address.eql(y.address) and std.mem.eql(u8, &x.node_key, &y.node_key) and std.meta.eql(x.disco_key, y.disco_key) and
            std.mem.eql(u8, x.stable_id.slice(), y.stable_id.slice());
    }

    pub fn matches(target: *const Target, peer: *const Peer) bool {
        return target.address.port != 0 and target.stable_id.len != 0 and
            std.mem.eql(u8, &target.node_key, &peer.key) and std.meta.eql(target.disco_key, peer.disco) and
            std.mem.eql(u8, target.stable_id.slice(), peer.stable_id.slice()) and peer.owns(target.address.ip);
    }
};

pub const Sink = struct {
    ctx: *anyopaque,
    /// Payload is valid until the function returns. The sink must enqueue or
    /// copy it, never issue synchronous RPCs on the transport's worker.
    receive: *const fn (*anyopaque, Target, Str) void,
};

const Link = struct {
    wg: Wire,
    disco_key: ?Key,
    path: disco.Path = .{},
    remote: disco.Candidates = .{},
    last_probe: ?u64 = null,
    last_call: ?u64 = null,
    last_activity: u64,
    last_tx: ?u64 = null,
    reply_port: u16 = 0,
    reply_until: u64 = 0,
    queued: [ip.mtu]u8 = undefined,
    queued_len: usize = 0,
    queued_at: u64 = 0,
};

pub const Clock = struct {
    ms: u64,
    wall: i64,

    pub fn now(io: std.Io) Clock {
        return .{
            .ms = @intCast(std.Io.Clock.awake.now(io).toMilliseconds()),
            .wall = std.Io.Clock.real.now(io).toSeconds(),
        };
    }
};

a: Allocator,
io: std.Io,
id: *const Identity,
map: *const Map,
port: u16,
sink: Sink,
sender: *anyopaque,
emit: *const fn (*anyopaque, Route, Key, Str) anyerror!void,
endpoints: disco.Candidates = .{},
links: std.AutoHashMapUnmanaged(Key, *Link) = .empty,
budget_at: u64 = 0,
budget: u32 = 80,

fn drop(self: *Engine, key: Key) void {
    const entry = self.links.fetchRemove(key) orelse return;
    entry.value.wg.wipe();
    std.crypto.secureZero(u8, &entry.value.queued);
    self.a.destroy(entry.value);
}

pub fn reset(self: *Engine) void {
    var it = self.links.valueIterator();
    while (it.next()) |link| {
        link.*.wg.wipe();
        std.crypto.secureZero(u8, &link.*.queued);
        self.a.destroy(link.*);
    }
    self.links.deinit(self.a);
    self.links = .empty;
}

pub fn path(self: *const Engine, key: Key, ms: u64) Path {
    const link = self.links.get(key) orelse return .unknown;
    if (link.path.direct(ms) != null) return .direct;
    return if (link.wg.canSend(ms)) .derp else .unknown;
}

fn peerLink(self: *Engine, p: *const Peer, clock: Clock) !*Link {
    if (!p.usable(clock.wall) or p.stable_id.len == 0) return error.PeerUnavailable;
    if (self.links.get(p.key)) |l| {
        if (!std.meta.eql(p.disco, l.disco_key)) {
            l.path = .{};
            l.remote = .{};
            // Forget old transport keys and unsent datagrams. Preserve the
            // timestamp guard and force a fresh handshake on the next send.
            l.wg.wipe();
            std.crypto.secureZero(u8, &l.queued);
            l.queued_len = 0;
            l.reply_until = 0;
            l.last_probe = null;
            l.last_call = null;
            l.disco_key = p.disco;
        }
        return l;
    }
    if (self.links.count() >= max_links) return error.TooManyLinks;
    const l = try self.a.create(Link);
    errdefer self.a.destroy(l);
    l.* = .{ .wg = .{ .remote = p.key }, .disco_key = p.disco, .last_activity = clock.ms };
    try self.links.put(self.a, p.key, l);
    return l;
}

fn newIndex(self: *Engine) !u32 {
    for (0..8) |_| {
        var i: u32 = undefined;
        try self.io.randomSecure(std.mem.asBytes(&i));
        if (i != 0 and self.byIndex(i) == null) return i;
    }
    return error.NoWireGuardIndex;
}

fn byIndex(self: *const Engine, i: u32) ?*Link {
    var it = self.links.valueIterator();
    while (it.next()) |link| if (link.*.wg.hasIndex(i)) return link.*;
    return null;
}

fn sendVia(self: *Engine, p: *const Peer, l: *Link, buf: Str, ms: u64) !void {
    if (l.path.direct(ms)) |addr| {
        if (self.emit(self.sender, .{ .direct = addr }, p.key, buf)) |_| return else |_| l.path.valid_until = 0;
    }
    if (p.home == 0) return error.NoRelay;
    try self.emit(self.sender, .{ .relay = p.home }, p.key, buf);
}

fn sendDisco(self: *Engine, p: *const Peer, route: Route, message: disco.Message) !void {
    var buf: [disco.max_size]u8 = undefined;
    const bytes = try disco.seal(self.io, &buf, self.id.disco, p.disco orelse return error.NoDiscoKey, message);
    try self.emit(self.sender, route, p.key, bytes);
}

fn probe(self: *Engine, p: *const Peer, l: *Link, addr: Endpoint, ms: u64) void {
    const tx = l.path.probe(self.io, addr, ms) catch return;
    self.sendDisco(p, .{ .direct = addr }, .{ .ping = .{ .tx = tx, .node = self.id.nodeKey() } }) catch {};
}

fn explore(self: *Engine, p: *const Peer, l: *Link, ms: u64) void {
    if (p.disco == null) return;
    if (l.last_probe) |at| if (ms -| at < 2000) return;
    l.last_probe = ms;
    if (l.path.direct(ms)) |ep| {
        self.probe(p, l, ep, ms);
        return;
    }
    var candidates = l.remote;
    for (p.endpoints[0..p.endpoint_count]) |addr| candidates.add(.fromNet(addr));
    for (candidates.items()) |addr| self.probe(p, l, addr, ms);
    if (p.home != 0 and self.endpoints.count > 0 and (l.last_call == null or ms -| l.last_call.? >= 10000)) {
        self.sendDisco(p, .{ .relay = p.home }, .{ .call = self.endpoints }) catch return;
        l.last_call = ms;
    }
}

fn secure(self: *Engine, p: *const Peer, l: *Link, packet: Str, ms: u64) !void {
    var wg: [Wire.max_size]u8 = undefined;
    try self.sendVia(p, l, try l.wg.seal(&wg, packet, ms), ms);
    l.last_tx = ms;
}

fn start(self: *Engine, p: *const Peer, l: *Link, ms: u64) !void {
    const init = try l.wg.initiate(self.io, self.id.node, try self.newIndex(), ms);
    try self.sendVia(p, l, &init, ms);
}

pub fn send(self: *Engine, target: Target, bytes: Str, clock: Clock) !void {
    return self.sendAs(target, bytes, clock, false);
}

pub fn sendAs(self: *Engine, target: Target, bytes: Str, clock: Clock, server: bool) !void {
    const me = self.map.local orelse return error.NotConnected;
    if (!me.usable(clock.wall)) return error.NodeExpired;
    const p = self.map.byIp(target.address.ip) orelse return error.UnknownPeer;
    if (!target.matches(p)) return error.PeerChanged;
    const source = (if (target.address.ip.is4()) me.ipv4 else me.ipv6) orelse return error.AddressUnavailable;
    var buf: [ip.mtu]u8 = undefined;
    const msg = try ip.encode(&buf, .{ .src = .{ .ip = source, .port = self.port }, .dst = target.address, .payload = bytes });
    const l = try self.peerLink(p, clock);
    l.last_activity = clock.ms;
    self.explore(p, l, clock.ms);
    if (l.wg.needsHandshake(clock.ms)) self.start(p, l, clock.ms) catch |err| {
        if (!l.wg.canSend(clock.ms)) return err;
    };
    if (!l.wg.canSend(clock.ms)) {
        // A single first datagram per peer suffices for the QUIC Initial.
        // Subsequent loss is handled by QUIC's own congestion and retry logic.
        if (l.queued_len != 0) return error.HandshakePending;
        @memcpy(l.queued[0..msg.len], msg);
        l.queued_len = msg.len;
        l.queued_at = clock.ms;
    } else try self.secure(p, l, msg, clock.ms);
    if (!server) {
        l.reply_port = target.address.port;
        l.reply_until = clock.ms + 30_000;
    }
}

fn flush(self: *Engine, p: *const Peer, l: *Link, ms: u64, confirm: bool) !void {
    if (l.queued_len != 0 and ms -| l.queued_at < 15000) {
        const msg = l.queued[0..l.queued_len];
        defer {
            std.crypto.secureZero(u8, msg);
            l.queued_len = 0;
        }
        const dg = try ip.decode(msg);
        if (!p.owns(dg.dst.ip) or !self.map.local.?.owns(dg.src.ip)) return error.PeerChanged;
        try self.secure(p, l, msg, ms);
    } else if (confirm) try self.secure(p, l, "", ms);
}

fn matches(src: Source, key: Key) bool {
    return src == .direct or std.mem.eql(u8, &src.relay, &key);
}

fn discovery(self: *Engine, src: Source, bytes: Str, key: Key, clock: Clock) !void {
    const p = if (src == .relay) self.map.byKey(src.relay) orelse return error.UnknownPeer else find: {
        var it = self.map.peers.valueIterator();
        while (it.next()) |p| if (p.disco) |k| {
            if (std.mem.eql(u8, &key, &k)) break :find p;
        };
        return error.UnknownPeer;
    };
    if (!p.usable(clock.wall)) return error.PeerUnavailable;
    const msg = try disco.open(bytes, self.id.disco, p.disco orelse return error.NoDiscoKey, p.key, src == .relay);
    const l = try self.peerLink(p, clock);
    switch (msg) {
        .ping => |q| {
            if (src == .direct) {
                try self.sendDisco(p, .{ .direct = src.direct }, .{ .pong = .{ .tx = q.tx, .observed = src.direct } });
                if (l.path.direct(clock.ms) == null) self.probe(p, l, src.direct, clock.ms);
            } else if (p.home != 0) {
                const fake = Endpoint{ .ip = try .parse("127.3.3.40"), .port = p.home };
                try self.sendDisco(p, .{ .relay = p.home }, .{ .pong = .{ .tx = q.tx, .observed = fake } });
            }
        },
        .pong => |q| if (src == .direct) {
            _ = l.path.confirm(q.tx, src.direct, clock.ms);
        },
        .call => |c| {
            l.remote = c;
            self.explore(p, l, clock.ms);
        },
    }
}

fn charge(self: *Engine, ms: u64) !void {
    if (ms -| self.budget_at >= 1000) {
        self.budget_at = ms;
        self.budget = 80;
    }
    if (self.budget == 0) return error.RateLimit;
    self.budget -= 1;
}

/// Drop malformed frames and control packets without surfacing them as user
/// data. The source is checked again against the *current* map for each packet.
pub fn receive(self: *Engine, src: Source, bytes: Str, clock: Clock) !void {
    const me = self.map.local orelse return error.NotConnected;
    if (!me.usable(clock.wall)) return error.NodeExpired;
    if (src == .direct and !disco.routable(src.direct)) return error.InvalidEndpoint;
    if (disco.sender(bytes)) |key| {
        try self.charge(clock.ms);
        return self.discovery(src, bytes, key, clock);
    }
    if (bytes.len < 12) return error.InvalidPacket;
    const kind = std.mem.readInt(u32, bytes[0..4], .little);
    if (kind == 1) {
        try self.charge(clock.ms);
        const init = try Wire.inspect(self.id.node, bytes);
        if (!matches(src, init.sender)) return error.UnknownPeer;
        const p = self.map.byKey(init.sender) orelse return error.UnknownPeer;
        const l = try self.peerLink(p, clock);
        const response = try l.wg.respond(self.io, init, try self.newIndex(), clock.ms);
        l.last_activity = clock.ms;
        if (src == .direct) {
            try self.emit(self.sender, .{ .direct = src.direct }, p.key, &response);
            self.probe(p, l, src.direct, clock.ms);
        } else try self.sendVia(p, l, &response, clock.ms);
        return;
    }
    if (kind < 2 or kind > 4) return error.InvalidPacket;
    const off: usize = if (kind == 2) 8 else 4;
    const l = self.byIndex(std.mem.readInt(u32, bytes[off..][0..4], .little)) orelse return error.UnknownIndex;
    if (!matches(src, l.wg.remote)) return error.UnknownPeer;
    const p = self.map.byKey(l.wg.remote) orelse return error.UnknownPeer;
    if (!p.usable(clock.wall)) return error.PeerUnavailable;
    switch (kind) {
        2 => {
            try self.charge(clock.ms);
            try l.wg.finish(self.id.node, bytes, clock.ms);
            try self.flush(p, l, clock.ms, true);
        },
        3 => try l.wg.consumeCookie(bytes, clock.ms),
        4 => {
            var buf: [ip.mtu]u8 = undefined;
            const plain = try l.wg.open(&buf, bytes, clock.ms);
            try self.flush(p, l, clock.ms, false);
            if (plain.len == 0) return;
            const msg = try ip.decode(plain);
            if (msg.dst.port != self.port or !p.owns(msg.src.ip) or !me.owns(msg.dst.ip)) return error.WrongEndpoint;
            const reply = msg.src.port == l.reply_port and clock.ms < l.reply_until;
            if (!reply and !self.map.filter.allows(msg.src, msg.dst)) return error.AccessDenied;
            l.last_activity = clock.ms;
            self.sink.receive(self.sink.ctx, .from(p, msg.src), msg.payload);
        },
        else => unreachable,
    }
}

/// Called on map changes and by the node's low-frequency maintenance task.
pub fn maintain(self: *Engine, clock: Clock) void {
    var dead: [max_links]Key = undefined;
    var n: usize = 0;
    var it = self.links.valueIterator();
    while (it.next()) |entry| {
        const l = entry.*;
        const peer = self.map.byKey(l.wg.remote);
        const idle = clock.ms -| l.last_activity;
        if (peer == null or !peer.?.usable(clock.wall) or idle >= 180_000) {
            dead[n] = l.wg.remote;
            n += 1;
            continue;
        }
        const p = peer.?;
        _ = self.peerLink(p, clock) catch continue;
        l.wg.expire(clock.ms);
        if (l.queued_len != 0) {
            if (clock.ms -| l.queued_at >= 15000) {
                std.crypto.secureZero(u8, l.queued[0..l.queued_len]);
                l.queued_len = 0;
            } else if (l.wg.needsHandshake(clock.ms)) self.start(p, l, clock.ms) catch {};
        }
        if (idle < 10000) self.explore(p, l, clock.ms);
        if (idle >= 10000 and idle < 12000 and l.wg.canSend(clock.ms) and
            (l.last_tx == null or l.last_tx.? < l.last_activity)) self.secure(p, l, "", clock.ms) catch {};
    }
    for (dead[0..n]) |key| self.drop(key);
}
