//! One independent endpoint per LAN, system or embedded connection. They share neither peer tables, keys, sockets nor routes.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Key = @import("noise.zig").Key;
const Http = @import("shared").HttpClient;
const Channel = @import("control/channel.zig");
const deadline = @import("transport/deadline.zig");
const Control = @import("control/client.zig");
const Map = @import("control/netmap.zig");
const Identity = @import("identity.zig");
const Engine = @import("engine.zig");
const system = @import("system.zig");
const Relay = @import("transport/relay.zig");
const stun = @import("transport/stun.zig");
const disco = @import("transport/disco.zig");
const ip = @import("netstack/ip.zig");
const discovery = @import("discovery.zig");
const Node = @This();
const Clock = Engine.Clock;
const Socket = Io.net.Socket;
const Flag = std.atomic.Value(bool);

pub const Mode = enum { system, embedded, lan };
pub const State = enum { starting, login_required, approval_required, online, reconnecting, failed };
pub const Options = struct {
    mode: Mode,
    port: u16,
    sink: Engine.Sink,
    service: ?discovery.Header = null,
    lab_service_port: if (builtin.is_test) u16 else void = if (builtin.is_test) 0 else {},
    /// Must remain open until stop(). Used only by the embedded endpoint.
    dir: ?Io.Dir = null,
    hostname: Str = "kephal",
    origin: Str = Channel.default_origin,
    direct: bool = true,
    /// Loopback-only integration fixture. Absent from production builds.
    lab_derp: if (builtin.is_test) u16 else void = if (builtin.is_test) 0 else {},
    lab_system: if (builtin.is_test) ?*const fn (Allocator) anyerror!Map else void = if (builtin.is_test) null else {},
};

pub const Status = struct {
    mode: Mode,
    state: State,
    port: u16,
    domain: Str,
    local_id: Str,
    name: Str,
    ipv4: Str,
    ipv6: Str,
    login_url: Str,
    last_error: Str,
    home_derp: u16,
    relay_connected: bool,
    peers: []Device,
};

pub const Device = struct {
    id: Str,
    name: Str,
    ipv4: Str,
    ipv6: Str,
    online: ?bool,
    usable: bool,
    path: Engine.Path,
    service: ?discovery.Header = null,
    service_port: u16 = 0,

    fn less(_: void, a: Device, b: Device) bool {
        return std.mem.order(u8, a.id, b.id) == .lt;
    }
};

const Probe = struct { tx: stun.Id, addr: ip.Endpoint, region: u16, sent: u64, done: bool = false };
const Link = struct {
    group: Io.Group = .init,
    stop: Flag = .init(false),
    sockets: [2]?Socket = .{ null, null },
    relays: [16]?*Relay = @splat(null),
    home: u16 = 0,
    engine: Engine = undefined,
    probes: [96]Probe = undefined,
    count: usize = 0,
    fastest: ?u16 = null,
    rtt: u64 = std.math.maxInt(u64),
    candidates: disco.Candidates = .{},
    stream: ?Io.net.Stream = null,
    last_map_ms: u64 = 0,
};

a: Allocator,
io: Io,
opts: Options,
id: Identity = undefined,
mu: Io.Mutex = .init,
state: State = .starting,
last_error: Str = "",
login: ?[]u8 = null,
map: Map = .{},
group: Io.Group = .init,
stopping: Flag = .init(false),
active: ?*Link = null,

/// Caller supplies an Io that supports concurrency, including cancellation
/// of socket reads. A daemon can use the same Io as its subprocess runner.
pub fn start(a: Allocator, io: Io, opts: Options) !*Node {
    if (opts.port == 0) return error.BadPort;
    const n = try a.create(Node);
    errdefer a.destroy(n);
    n.* = .{ .a = a, .io = io, .opts = opts };
    n.opts.hostname = try a.dupe(u8, opts.hostname);
    errdefer a.free(n.opts.hostname);
    n.opts.origin = try a.dupe(u8, opts.origin);
    errdefer a.free(n.opts.origin);
    if (opts.mode == .embedded) {
        if (!Control.validHostname(opts.hostname)) return error.BadHostname;
        _ = try @import("transport/upgrade.zig").validateOrigin(opts.origin);
        if (builtin.is_test and opts.lab_derp != 0 and !std.mem.startsWith(u8, opts.origin, "http://127.0.0.1:")) return error.InvalidFixture;
        n.id = try Identity.loadOrCreate(io, opts.dir orelse return error.NoStateDirectory, opts.origin);
    }
    errdefer if (opts.mode == .embedded) n.id.wipe();
    try n.group.concurrent(io, main, .{n});
    return n;
}

pub fn stop(n: *Node) void {
    n.stopping.store(true, .release);
    n.mu.lockUncancelable(n.io);
    if (n.active) |l| n.interrupt(l);
    n.mu.unlock(n.io);
    n.group.cancel(n.io);
    n.clearLogin();
    n.map.deinit(n.a);
    if (n.opts.mode == .embedded) n.id.wipe();
    n.a.free(n.opts.hostname);
    n.a.free(n.opts.origin);
    n.a.destroy(n);
}

pub fn logout(a: Allocator, io: Io, dir: Io.Dir, origin: Str, hostname: Str) !void {
    var id = Identity.load(io, dir, origin) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer id.wipe();
    var http = Http.init(a, io, .{});
    defer http.deinit();
    const ctrl = try Control.init(&http, origin, hostname, &id);
    const res = try deadline.run(io, 15_000, Control.register, .{ &ctrl, a, .logout });
    defer res.deinit(a);
    try dir.deleteFile(io, "device.key");
}

fn clearLogin(n: *Node) void {
    if (n.login) |url| {
        std.crypto.secureZero(u8, url);
        n.a.free(url);
        n.login = null;
    }
}

fn set(n: *Node, state: State, detail: Str) void {
    n.mu.lockUncancelable(n.io);
    defer n.mu.unlock(n.io);
    n.clearLogin();
    n.state = state;
    n.last_error = detail;
}

fn fmtIp(a: Allocator, addr: ?ip.Ip) !Str {
    const value = addr orelse return "";
    const text = try std.fmt.allocPrint(a, "{f}", .{value.netAddress(0)});
    return if (value.is4()) text[0 .. text.len - 2] else text[1 .. text.len - 3];
}

/// Allocate the entire snapshot in the caller's scratch arena. Login URLs
/// are sensitive. Expose them only to local administrative callers.
pub fn status(n: *Node, a: Allocator, include_login: bool) !Status {
    n.mu.lockUncancelable(n.io);
    defer n.mu.unlock(n.io);
    const now = Clock.now(n.io);
    const peers = try a.alloc(Device, n.map.peers.count());
    var it = n.map.peers.valueIterator();
    var i: usize = 0;
    while (it.next()) |p| : (i += 1) {
        peers[i] = .{
            .id = try a.dupe(u8, p.stable_id.slice()),
            .name = try a.dupe(u8, p.name.slice()),
            .ipv4 = try fmtIp(a, p.ipv4),
            .ipv6 = try fmtIp(a, p.ipv6),
            .online = p.online,
            .usable = p.usable(now.wall) and p.stable_id.len > 0,
            .path = if (n.opts.mode == .lan) .direct else if (n.opts.mode == .system) .system else if (n.active) |l| l.engine.path(p.key, now.ms) else .unknown,
        };
    }
    std.mem.sort(Device, peers, {}, Device.less);
    const me = if (n.map.local) |*p| p else null;
    var connected = false;
    if (n.active) |l| for (l.relays) |r| if (r != null and r.?.home) {
        connected = r.?.connected.load(.acquire);
        break;
    };
    return .{
        .mode = n.opts.mode,
        .state = n.state,
        .port = n.opts.port,
        .last_error = n.last_error,
        .domain = try a.dupe(u8, n.map.domain.slice()),
        .local_id = if (me) |p| try a.dupe(u8, p.stable_id.slice()) else "",
        .name = if (me) |p| try a.dupe(u8, p.name.slice()) else "",
        .ipv4 = if (n.opts.mode == .lan) "" else if (me) |p| try fmtIp(a, p.ipv4) else "",
        .ipv6 = if (me) |p| try fmtIp(a, p.ipv6) else "",
        .home_derp = if (n.active) |l| l.home else 0,
        .relay_connected = connected,
        .login_url = if (include_login) try a.dupe(u8, n.login orelse "") else "",
        .peers = peers,
    };
}

pub fn resolve(n: *Node, stable_id: Str, port: u16) !Engine.Target {
    return n.resolveFor("", stable_id, port);
}

pub fn resolveFor(n: *Node, local_id: Str, stable_id: Str, port: u16) !Engine.Target {
    n.mu.lockUncancelable(n.io);
    defer n.mu.unlock(n.io);
    if (n.state != .online or n.map.local == null) return error.NotConnected;
    const me = &n.map.local.?;
    if (local_id.len != 0 and !std.mem.eql(u8, local_id, me.stable_id.slice())) return error.LocalIdentityChanged;
    const now = Clock.now(n.io);
    if (!me.usable(now.wall)) return error.NodeExpired;
    var it = n.map.peers.valueIterator();
    while (it.next()) |p| {
        if (stable_id.len == 0 or !std.mem.eql(u8, p.stable_id.slice(), stable_id)) continue;
        if (!p.usable(now.wall)) return error.PeerUnavailable;
        const dest = if (me.ipv4 != null and p.ipv4 != null) p.ipv4 else if (me.ipv6 != null) p.ipv6 else null;
        return .from(p, .{ .ip = dest orelse return error.AddressUnavailable, .port = port });
    }
    return error.UnknownPeer;
}

/// Recheck both identities and inbound UDP policy at the point of use.
/// Stateful reply traffic for an outgoing flow cannot authorize a server
/// request, even when both directions share one UDP port.
fn permittedLocked(n: *Node, local_id: Str, target: Engine.Target, server: bool, now: i64) bool {
    if (n.state != .online) return false;
    const me = &(n.map.local orelse return false);
    if (local_id.len != 0 and !std.mem.eql(u8, local_id, me.stable_id.slice())) return false;
    const peer = n.map.byIp(target.address.ip) orelse return false;
    if (!target.matches(peer) or !me.usable(now) or !peer.usable(now)) return false;
    const local = (if (target.address.ip.is4()) me.ipv4 else me.ipv6) orelse return false;
    return !server or n.opts.mode != .embedded or n.map.filter.allows(target.address, .{ .ip = local, .port = n.opts.port });
}

pub fn permitted(n: *Node, local_id: Str, target: Engine.Target, server: bool) bool {
    n.mu.lockUncancelable(n.io);
    defer n.mu.unlock(n.io);
    return n.permittedLocked(local_id, target, server, Clock.now(n.io).wall);
}

pub fn send(n: *Node, target: Engine.Target, bytes: Str) !void {
    return n.sendFor("", target, bytes, false);
}

pub fn sendFor(n: *Node, local_id: Str, target: Engine.Target, bytes: Str, server: bool) !void {
    if (bytes.len > ip.max_payload) return error.PacketTooLarge;
    n.mu.lockUncancelable(n.io);
    defer n.mu.unlock(n.io);
    const l = n.active orelse return error.NotConnected;
    if (n.state != .online or l.stop.load(.acquire)) return error.NotConnected;
    const clock = Clock.now(n.io);
    if (!n.permittedLocked(local_id, target, server, clock.wall)) return error.PeerChanged;
    if (n.opts.mode == .embedded) return l.engine.sendAs(target, bytes, clock, server);
    try n.udpSend(l, target.address, bytes);
}

fn udpSend(n: *Node, l: *Link, ep: ip.Endpoint, bytes: Str) !void {
    const s = l.sockets[if (ep.ip.is4()) @as(usize, 0) else 1] orelse return error.AddressUnavailable;
    try s.send(n.io, &ep.netAddress(), bytes);
}

fn main(n: *Node) void {
    var delay: u32 = 1;
    while (!n.stopping.load(.acquire)) {
        const since = Clock.now(n.io).ms;
        n.cycle() catch |err| {
            if (n.stopping.load(.acquire)) return;
            const fatal = switch (err) {
                error.NodeExpired, error.TailnetLockUnsupported, error.InvalidLoginURL, error.RegistrationRejected => true,
                else => false,
            };
            n.set(if (fatal) .failed else .reconnecting, @errorName(err));
            if (fatal) return;
        };
        if (n.stopping.load(.acquire)) return;
        if (Clock.now(n.io).ms -| since > 30000) delay = 1;
        Io.sleep(n.io, .fromSeconds(delay), .awake) catch return;
        delay = @min(delay * 2, 60);
    }
}

fn cycle(n: *Node) !void {
    var l: Link = .{};
    l.engine = .{ .a = n.a, .io = n.io, .id = &n.id, .map = &n.map, .port = n.opts.port, .sink = n.opts.sink, .sender = n, .emit = emit };
    {
        n.mu.lockUncancelable(n.io);
        defer n.mu.unlock(n.io);
        if (n.stopping.load(.acquire)) return;
        n.active = &l;
    }
    defer {
        n.mu.lockUncancelable(n.io);
        n.interrupt(&l);
        n.active = null;
        n.state = .reconnecting;
        n.clearLogin();
        n.map.deinit(n.a);
        n.mu.unlock(n.io);
        l.group.cancel(n.io);
        for (l.relays) |r| if (r) |ptr| n.a.destroy(ptr);
        for (l.sockets) |s| if (s) |sock| sock.close(n.io);
        l.engine.reset();
    }
    if (n.opts.mode == .lan) return n.lanLoop(&l);
    if (n.opts.mode == .system) return n.systemLoop(&l);
    return n.embeddedLoop(&l);
}

fn interrupt(n: *Node, l: *Link) void {
    l.stop.store(true, .release);
    if (l.stream) |s| s.shutdown(n.io, .both) catch {};
    for (l.relays) |r| if (r) |ptr| ptr.stop();
}

fn bind(n: *Node, l: *Link, addr: Io.net.IpAddress) !void {
    const sock = try addr.bind(n.io, .{ .mode = .dgram, .allow_broadcast = n.opts.mode == .lan, .protocol = .udp, .ip6_only = if (addr == .ip6) true else null });
    const i: usize = if (addr == .ip4) 0 else 1;
    n.mu.lockUncancelable(n.io);
    defer n.mu.unlock(n.io);
    l.sockets[i] = sock;
    try l.group.concurrent(n.io, udpRead, .{ n, l, sock });
}

fn lanLoop(n: *Node, l: *Link) !void {
    const h = n.opts.service orelse return error.NoService;
    const addr: Io.net.IpAddress = .{ .ip4 = if (builtin.is_test) .loopback(n.opts.port) else .unspecified(n.opts.port) };
    try n.bind(l, addr);
    {
        n.mu.lockUncancelable(n.io);
        defer n.mu.unlock(n.io);
        n.map.local = .{ .id = 1, .stable_id = try .from(&h.node), .key = h.public, .name = try .from(h.name()), .ipv4 = .fromNet(addr) };
        n.state = .online;
        n.last_error = "";
    }
    var first = true;
    while (!l.stop.load(.acquire)) {
        n.announceLan(if (first) .query else .here) catch {};
        first = false;
        try Io.sleep(n.io, .fromSeconds(15), .awake);
    }
}

pub fn announceLan(n: *Node, kind: discovery.Kind) !void {
    n.mu.lockUncancelable(n.io);
    defer n.mu.unlock(n.io);
    if (n.opts.mode != .lan or n.state != .online) return error.NotConnected;
    const l = n.active orelse return error.NotConnected;
    const now = Clock.now(n.io).wall;
    var it = n.map.peers.iterator();
    while (it.next()) |entry| if (!entry.value_ptr.usable(now)) n.map.peers.removeByPtr(entry.key_ptr);
    const dest: ip.Endpoint = .{
        .ip = try ip.Ip.parse(if (builtin.is_test) "127.0.0.1" else "255.255.255.255"),
        .port = if (builtin.is_test) n.opts.lab_service_port else n.opts.port,
    };
    var message = n.opts.service.?;
    message.tag = @backingInt(kind);
    if (dest.port != 0) try n.udpSend(l, dest, std.mem.asBytes(&message));
}

fn probeSystem(n: *Node) !Map {
    if (builtin.is_test) if (n.opts.lab_system) |probe| return probe(n.a);
    return system.probe(n.a, n.io);
}

fn systemLoop(n: *Node, l: *Link) !void {
    var first = true;
    while (!l.stop.load(.acquire)) {
        var next = try n.probeSystem();
        defer next.deinit(n.a);
        const local = next.local orelse return error.NoSelf;
        if (!local.usable(Clock.now(n.io).wall)) return error.NodeExpired;
        if (first) {
            // Bind only exact system-assigned tailnet addresses. No wildcard
            // listeners and no fallback to a LAN or public interface.
            if (local.ipv4) |v4| try n.bind(l, v4.netAddress(n.opts.port));
            if (local.ipv6) |v6| n.bind(l, v6.netAddress(n.opts.port)) catch |err| {
                if (local.ipv4 == null) return err;
            };
            first = false;
        }
        {
            n.mu.lockUncancelable(n.io);
            defer n.mu.unlock(n.io);
            if (n.map.local) |prev| if (!std.meta.eql(prev.ipv4, local.ipv4) or !std.meta.eql(prev.ipv6, local.ipv6) or
                !std.mem.eql(u8, &prev.key, &local.key)) return error.SystemIdentityChanged;
            n.map.deinit(n.a);
            n.map = next;
            next = .{};
            n.state = .online;
            n.last_error = "";
        }
        try Io.sleep(n.io, .fromSeconds(15), .awake);
    }
}

fn loginControl(n: *Node, ctrl: *const Control) !void {
    var reg = try deadline.run(n.io, 20_000, Control.register, .{ ctrl, n.a, .login });
    defer reg.deinit(n.a);
    while (!n.stopping.load(.acquire)) {
        const next = switch (reg) {
            .authorized => {
                n.set(.starting, "");
                return;
            },
            .approval => wait: {
                n.set(.approval_required, "");
                try Io.sleep(n.io, .fromSeconds(10), .awake);
                break :wait try deadline.run(n.io, 20_000, Control.register, .{ ctrl, n.a, .login });
            },
            .login => |url| wait: {
                {
                    n.mu.lockUncancelable(n.io);
                    defer n.mu.unlock(n.io);
                    n.clearLogin();
                    n.login = try n.a.dupe(u8, url);
                    n.state = .login_required;
                    n.last_error = "";
                }
                break :wait try deadline.run(n.io, 300_000, Control.register, .{ ctrl, n.a, .{ .follow = url } });
            },
        };
        reg.deinit(n.a);
        reg = next;
    }
    return error.Canceled;
}

const FirstMap = struct { channel: *Channel, bytes: []u8 };

fn openMap(n: *Node, ctrl: *const Control, kind: Control.Poll, region: u16) !FirstMap {
    const ch = try ctrl.poll(n.a, kind, region, &.{});
    errdefer ch.close();
    return .{ .channel = ch, .bytes = try ch.nextMap(n.a) };
}

fn embeddedLoop(n: *Node, l: *Link) !void {
    var http = Http.init(n.a, n.io, .{});
    defer http.deinit();
    const ctrl = try Control.init(&http, n.opts.origin, n.opts.hostname, &n.id);
    try n.loginControl(&ctrl);
    if (n.opts.direct) {
        n.bind(l, .{ .ip4 = .unspecified(0) }) catch {};
        n.bind(l, .{ .ip6 = .unspecified(0) }) catch {};
    }
    var seed: Map = .{};
    defer seed.deinit(n.a);
    {
        const init = try deadline.run(n.io, 30_000, openMap, .{ n, &ctrl, .initial, 0 });
        defer init.channel.close();
        defer n.a.free(init.bytes);
        try seed.apply(n.a, n.id.nodeKey(), init.bytes);
    }
    const region = for (seed.relays.items) |r| {
        if (r.preferred) break r.id;
    } else if (seed.relays.items.len > 0) seed.relays.items[0].id else return error.MissingDERPMap;
    try n.measure(l, seed.relays.items);
    {
        n.mu.lockUncancelable(n.io);
        defer n.mu.unlock(n.io);
        l.home = l.fastest orelse region;
        l.engine.endpoints = l.candidates;
    }
    try deadline.run(n.io, 20_000, announce, .{ n, &ctrl, l.home, l.engine.endpoints });
    const result = try deadline.run(n.io, 30_000, openMap, .{ n, &ctrl, .stream, l.home });
    const stream = result.channel;
    defer stream.close();
    {
        n.mu.lockUncancelable(n.io);
        defer n.mu.unlock(n.io);
        l.stream = stream.tcp.stream;
    }
    defer {
        n.mu.lockUncancelable(n.io);
        l.stream = null;
        n.mu.unlock(n.io);
    }
    var first = true;
    while (first or !l.stop.load(.acquire)) {
        const bytes = if (first) result.bytes else try stream.nextMap(n.a);
        defer n.a.free(bytes);
        n.mu.lockUncancelable(n.io);
        defer n.mu.unlock(n.io);
        if (l.stop.load(.acquire)) return;
        try n.map.apply(n.a, n.id.nodeKey(), bytes);
        const me = n.map.local orelse return error.NoSelf;
        const now = Clock.now(n.io);
        if (!me.usable(now.wall)) return error.NodeExpired;
        if (first) {
            if (n.map.relays.items.len == 0) std.mem.swap(@TypeOf(seed.relays), &n.map.relays, &seed.relays);
            seed.deinit(n.a);
            _ = try n.relay(l, l.home);
            try l.group.concurrent(n.io, maintenance, .{ n, l, ctrl.server });
            first = false;
        }
        l.engine.maintain(now);
        l.last_map_ms = now.ms;
        n.state = .online;
        n.last_error = "";
    }
}

fn announce(n: *Node, ctrl: *const Control, home: u16, candidates: disco.Candidates) !void {
    var storage: [disco.limit][80]u8 = undefined;
    var list: [disco.limit]Str = undefined;
    for (candidates.items(), 0..) |ep, i| list[i] = try std.fmt.bufPrint(&storage[i], "{f}", .{ep.netAddress()});
    const ch = try ctrl.poll(n.a, .endpoints, home, list[0..candidates.count]);
    defer ch.close();
    const response = try ch.readAll(n.a, 1 << 20);
    n.a.free(response);
}

fn measure(n: *Node, l: *Link, regions: []const Map.Relay) !void {
    {
        n.mu.lockUncancelable(n.io);
        defer n.mu.unlock(n.io);
        l.count = 0;
        l.rtt = std.math.maxInt(u64);
        l.candidates = .{};
        if (!n.opts.direct) return;
        var local_added = [_]bool{ false, false };
        for (regions) |r| {
            if (l.count == l.probes.len) break;
            if (!r.preferred) continue;
            for (l.sockets, 0..) |maybe_socket, family| {
                if (l.count == l.probes.len) break;
                const socket = maybe_socket orelse continue;
                const port = if (r.stun_port == 0) r.port else r.stun_port;
                const addr = ip.Endpoint.fromNet(if (family == 0)
                    .{ .ip4 = .{ .bytes = r.v4 orelse continue, .port = port } }
                else
                    .{ .ip6 = .{ .bytes = r.v6 orelse continue, .port = port } });
                if (!disco.routable(addr)) continue;
                if (!local_added[family]) {
                    if (@import("transport/route.zig").local(n.io, addr, socket.address.getPort())) |ep| {
                        l.candidates.add(ep);
                        local_added[family] = true;
                    }
                }
                if (r.stun_port == 0) continue;
                for (l.probes[0..l.count]) |probe| {
                    if (probe.region == r.id and probe.addr.ip.is4() == addr.ip.is4()) break;
                } else {
                    var tx: stun.Id = undefined;
                    try n.io.randomSecure(&tx);
                    l.probes[l.count] = .{ .tx = tx, .addr = addr, .region = r.id, .sent = Clock.now(n.io).ms };
                    n.udpSend(l, addr, &stun.request(tx)) catch continue;
                    l.count += 1;
                }
            }
        }
        if (l.count == 0) return;
    }
    // No STUN response is a normal condition. Keep DERP usable.
    try Io.sleep(n.io, .fromMilliseconds(350), .awake);
}

fn binding(l: *Link, src: ip.Endpoint, data: Str, ms: u64) void {
    for (l.probes[0..l.count]) |*p| {
        if (p.done or !p.addr.eql(src) or ms -| p.sent > 5000) continue;
        const candidate = stun.response(data, p.tx) catch continue;
        if (candidate.ip.is4() != src.ip.is4() or !disco.routable(candidate)) continue;
        p.done = true;
        l.candidates.add(candidate);
        if (ms -| p.sent < l.rtt) {
            l.rtt = ms -| p.sent;
            l.fastest = p.region;
        }
        return;
    }
}

fn maintenance(n: *Node, l: *Link, server: Key) void {
    var http = Http.init(n.a, n.io, .{});
    defer http.deinit();
    const ctrl = Control{ .client = &http, .origin = n.opts.origin, .hostname = n.opts.hostname, .server = server, .id = &n.id };
    var refreshed = Clock.now(n.io).ms;
    while (!l.stop.load(.acquire)) {
        Io.sleep(n.io, .fromSeconds(2), .awake) catch return;
        const now = Clock.now(n.io);
        var probes: [96]Map.Relay = undefined;
        var count: usize = 0;
        {
            n.mu.lockUncancelable(n.io);
            defer n.mu.unlock(n.io);
            if (l.stop.load(.acquire)) return;
            if (now.ms -| l.last_map_ms > 125000 or n.map.local == null or !n.map.local.?.usable(now.wall)) {
                n.state = .reconnecting;
                if (l.stream) |s| s.shutdown(n.io, .both) catch {};
                return;
            }
            for (l.relays) |r| if (r) |ptr| ptr.checkIdle(now.ms);
            l.engine.maintain(now);
            if (!n.opts.direct or now.ms -| refreshed < 24000) continue;
            refreshed = now.ms;
            // Recheck the home region on the original socket to refresh NAT.
            for (n.map.relays.items) |r| {
                if (r.id == l.home and (r.v4 != null or r.v6 != null)) {
                    probes[0] = r;
                    count = 1;
                    break;
                }
            }
        }
        if (count == 0) continue;
        n.measure(l, probes[0..count]) catch return;
        const next = blk: {
            n.mu.lockUncancelable(n.io);
            defer n.mu.unlock(n.io);
            if (l.stop.load(.acquire)) return;
            if (std.mem.eql(u8, std.mem.sliceAsBytes(l.candidates.items()), std.mem.sliceAsBytes(l.engine.endpoints.items()))) continue;
            break :blk l.candidates;
        };
        deadline.run(n.io, 20_000, announce, .{ n, &ctrl, l.home, next }) catch continue;
        n.mu.lockUncancelable(n.io);
        l.engine.endpoints = next;
        n.mu.unlock(n.io);
    }
}

fn relay(n: *Node, l: *Link, region: u16) !*Relay {
    if (l.stop.load(.acquire)) return error.Canceled;
    var empty: ?usize = null;
    for (l.relays, 0..) |entry, i| {
        if (entry) |r| {
            if (r.candidates[0].id == region) return r;
        } else if (empty == null) empty = i;
    }
    const slot = empty orelse return error.TooManyRelays;
    const r = try n.a.create(Relay);
    errdefer n.a.destroy(r);
    r.* = .{
        .a = n.a,
        .io = n.io,
        .home = region == l.home,
        .private = &n.id.node,
        .context = n,
        .packet = onRelay,
        .lab_port = if (builtin.is_test) n.opts.lab_derp else 0,
    };
    try r.start(&l.group, n.map.relays.items, region);
    l.relays[slot] = r;
    return r;
}

fn emit(ctx: *anyopaque, route: Engine.Route, key: Key, data: Str) !void {
    const n: *Node = @ptrCast(@alignCast(ctx));
    const l = n.active orelse return error.NotConnected;
    switch (route) {
        .direct => |ep| try n.udpSend(l, ep, data),
        .relay => |region| try (try n.relay(l, region)).enqueue(key, data),
    }
}

fn onRelay(ctx: *anyopaque, key: Key, data: Str) void {
    const n: *Node = @ptrCast(@alignCast(ctx));
    n.mu.lockUncancelable(n.io);
    defer n.mu.unlock(n.io);
    const l = n.active orelse return;
    if (n.state != .online or l.stop.load(.acquire)) return;
    l.engine.receive(.{ .relay = key }, data, Clock.now(n.io)) catch {};
}

fn udpRead(n: *Node, l: *Link, sock: Socket) void {
    var buffer: [2048]u8 = undefined;
    while (!l.stop.load(.acquire)) {
        const pkt = sock.receive(n.io, &buffer) catch |err| switch (err) {
            error.Canceled => return,
            else => {
                if (l.stop.load(.acquire)) return;
                Io.sleep(n.io, .fromMilliseconds(50), .awake) catch return;
                continue;
            },
        };
        const addr = ip.Endpoint.fromNet(pkt.from);
        n.mu.lockUncancelable(n.io);
        defer n.mu.unlock(n.io);
        if (l.stop.load(.acquire)) return;
        const clock = Clock.now(n.io);
        if (n.opts.mode == .embedded and stun.isResponse(pkt.data)) {
            binding(l, addr, pkt.data, clock.ms);
            continue;
        }
        if (n.state != .online) continue;
        if (n.opts.mode != .embedded) {
            if (n.opts.mode == .lan) {
                if (!discovery.localAddress(addr.ip) or (!builtin.is_test and addr.port != n.opts.port)) continue;
                if (discovery.Header.parse(pkt.data)) |h| {
                    if (std.mem.eql(u8, &h.node, &n.opts.service.?.node)) continue;
                    discovery.learn(&n.map, n.a, addr, h, clock.wall) catch continue;
                }
            }
            if (pkt.data.len > ip.max_payload or addr.port == 0) continue;
            const self = n.map.local orelse continue;
            const p = n.map.byIp(addr.ip) orelse continue;
            if (!self.usable(clock.wall) or !p.usable(clock.wall) or p.stable_id.len == 0) continue;
            n.opts.sink.receive(n.opts.sink.ctx, .from(p, addr), pkt.data);
        } else l.engine.receive(.{ .direct = addr }, pkt.data, clock) catch {};
    }
}
