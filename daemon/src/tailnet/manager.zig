//! One transport per login. Local administrative RPCs never traverse a
//! peer connection. Incoming calls are admitted by device, app, pairing,
//! direction and method, then handed to an isolated bounded worker pool.
const std = @import("std");
const builtin = @import("builtin");
const net = @import("tailnet");
const shared = @import("shared");
const wire = shared.protocol.Tailnet;
const Daemon = @import("../core/actor.zig").Daemon;
const gateway = @import("../core/rpc/tailnet.zig");
const workspace = @import("../workspace/workspace.zig");
const Vault = @import("state.zig");
const Matching = @import("matching.zig");
const Outbox = @import("outbox.zig");
const Manager = @This();
const eq = Vault.eq;
const A = std.mem.Allocator;
const Str = []const u8;
const Io = std.Io;
const Mode = wire.Mode;
const Rpc = net.Rpc;
const max_request = 512 << 10;
const ttl = 600;

const Envelope = struct {
    version: u8 = 1,
    host: Str,
    caller: Str,
    peer_id: Str,
    method: Str,
    command_id: Str = "",
    body: Str = "{}",
};

const Reply = struct {
    version: u8 = 1,
    host: Str,
    caller: Str,
    peer_id: Str,
    code: Str = "",
    body: Str = "",
};

const Job = struct {
    endpoint: *Endpoint,
    req: Rpc.Request = undefined,
    match_peer: ?net.NetMap.Text = null,
    data: []u8,
};

const Endpoint = struct {
    manager: *Manager,
    kind: Mode,
    rpc: ?*Rpc = null,
    last_error: Str = "",
    joining: bool = false,
    matching: Matching = .{},

    fn enqueueMatch(ctx: *anyopaque, peer: net.NetMap.Text, bytes: Str) void {
        const ep: *Endpoint = @ptrCast(@alignCast(ctx));
        const m = ep.manager;
        if (m.closed.load(.acquire)) return;
        const copy = m.a.dupe(u8, bytes) catch return;
        const job = Job{ .endpoint = ep, .match_peer = peer, .data = copy };
        if ((m.match_jobs.putUncancelable(m.io, &.{job}, 0) catch 0) == 0) m.a.free(copy);
    }

    fn enqueue(ctx: *anyopaque, req: Rpc.Request, bytes: Str) bool {
        const ep: *Endpoint = @ptrCast(@alignCast(ctx));
        const m = ep.manager;
        if (bytes.len > max_request or m.closed.load(.acquire)) return false;
        const copy = m.a.dupe(u8, bytes) catch return false;
        const job = Job{ .endpoint = ep, .req = req, .data = copy };
        const queue = if (req.lane == .bulk) &m.read_jobs else &m.jobs;
        const admitted = queue.putUncancelable(m.io, &.{job}, 0) catch 0;
        if (admitted == 0) m.a.free(copy);
        return admitted != 0;
    }

    fn grant(ep: *Endpoint, g: Vault.Grant) !void {
        const r = ep.rpc orelse return error.Offline;
        var key = try g.secret();
        defer std.crypto.secureZero(u8, &key);
        try r.grant(g.local_id, g.peer.device_id, key, g.port, g.peer.outgoing);
    }

    fn restart(ep: *Endpoint) !void {
        const m = ep.manager;
        const d = m.vault.data;
        const settings = d.mode(ep.kind);
        if (ep.rpc) |r| r.disconnect();
        ep.matching.reset();
        ep.last_error = "";
        if (!settings.enabled) return;
        try m.workers();
        const name = try @import("../relay/host.zig").hostNameAlloc(m.a, "");
        defer m.a.free(name);
        try ep.matching.start(m.io, d.node_id, if (ep.kind == .lan) name else "");
        if (ep.rpc == null) ep.rpc = try Rpc.create(m.a, m.io, .{ .ctx = ep, .request = enqueue, .matching = enqueueMatch });
        const r = ep.rpc.?;
        errdefer r.disconnect();
        try r.start(.{
            .mode = switch (ep.kind) {
                .system => .system,
                .embedded => .embedded,
                .lan => .lan,
            },
            .service = ep.matching.header,
            .lab_service_port = if (builtin.is_test) m.lab.service_port else {},
            .port = settings.port,
            .dir = m.vault.dir,
            .hostname = d.hostname,
            .direct = d.direct,
            .origin = m.origin(),
            .lab_derp = if (builtin.is_test) m.lab.port else {},
            .lab_system = if (builtin.is_test) m.lab.system else {},
            .sink = undefined,
        });
        for (d.grants) |g| if (g.peer.mode == ep.kind and !g.expired(m.now())) try ep.grant(g);
    }

    fn refresh(ep: *Endpoint) void {
        defer ep.manager.delivery_changed.broadcast(ep.manager.io);
        ep.restart() catch |err| {
            ep.last_error = @errorName(err);
        };
    }

    fn status(ep: *Endpoint, a: A, login: bool, discover: bool) !wire.Network {
        const cfg = ep.manager.vault.data;
        const mode = cfg.mode(ep.kind);
        var out = wire.Network{
            .mode = ep.kind,
            .enabled = mode.enabled,
            .port = mode.port,
            .last_error = ep.last_error,
            .state = if (mode.enabled) "failed" else "disabled",
            .hostname = if (ep.kind == .embedded) cfg.hostname else "",
            .direct = if (ep.kind == .embedded) cfg.direct else true,
        };
        if (!mode.enabled) return out;
        const r = ep.rpc orelse return out;
        const status_value = (try r.status(a, login)) orelse return out;
        if (discover) r.discover(status_value, wire.default_port);
        out.state = @tagName(status_value.state);
        out.name = status_value.name;
        out.domain = status_value.domain;
        out.local_id = status_value.local_id;
        out.ipv4 = status_value.ipv4;
        out.ipv6 = status_value.ipv6;
        out.home_derp = status_value.home_derp;
        out.relay_connected = status_value.relay_connected;
        out.login_url = status_value.login_url;
        out.last_error = status_value.last_error;
        const peers = try a.alloc(wire.Device, status_value.peers.len);
        for (status_value.peers, 0..) |*device, i| peers[i] = .{
            .id = device.id,
            .node_id = if (device.service) |*h| &h.node else "",
            .name = device.name,
            .ipv4 = device.ipv4,
            .ipv6 = device.ipv6,
            .usable = device.usable,
            .online = device.online,
            .path = @tagName(device.path),
        };
        out.peers = peers;
        return out;
    }

    fn online(ep: *Endpoint, a: A) !wire.Network {
        const st = try ep.status(a, false, false);
        if (!eq(st.state, "online") or !Vault.deviceId(st.local_id)) return error.Offline;
        return st;
    }
};

a: A,
io: Io,
daemon: *Daemon,
vault: Vault,
endpoints: [3]Endpoint = undefined,
mu: Io.Mutex = .init,
closed: std.atomic.Value(bool) = .init(false),
storage: [16]Job = undefined,
match_storage: [8]Job = undefined,
match_jobs: Io.Queue(Job) = undefined,
read_storage: [32]Job = undefined,
read_jobs: Io.Queue(Job) = undefined,
jobs: Io.Queue(Job) = undefined,
pool: Io.Group = .init,
workers_started: u8 = 0,
outbox: Outbox,
senders: u8 = 0,
delivery_changed: Io.Condition = .init,
calls: usize = 0,
drained: Io.Condition = .init,
logging_out: bool = false,
lab: if (builtin.is_test) struct {
    url: Str = net.Channel.default_origin,
    port: u16 = 0,
    service_port: u16 = 0,
    lost_ack: bool = false,
    offline: bool = false,
    system: ?*const fn (A) anyerror!net.NetMap = null,
} else void = if (builtin.is_test) .{} else {},

fn origin(m: *Manager) Str {
    return if (builtin.is_test) m.lab.url else net.Channel.default_origin;
}
fn now(m: *Manager) i64 {
    return Io.Clock.real.now(m.io).toSeconds();
}
fn endpoint(m: *Manager, mode: Mode) *Endpoint {
    return &m.endpoints[@backingInt(mode)];
}

pub fn init(d: *Daemon) !*Manager {
    const a = d.allocator;
    const io = workspace.sharedProcIo();
    const m = try a.create(Manager);
    errdefer a.destroy(m);
    m.* = .{ .a = a, .io = io, .daemon = d, .vault = try Vault.init(a, io, d.data_dir), .outbox = .{ .daemon = d } };
    m.jobs = .init(&m.storage);
    m.match_jobs = .init(&m.match_storage);
    m.read_jobs = .init(&m.read_storage);
    m.endpoints = .{ .{ .manager = m, .kind = .system }, .{ .manager = m, .kind = .embedded }, .{ .manager = m, .kind = .lan } };
    return m;
}

/// Called only after the actor has installed its local runtime router.
pub fn startConfigured(m: *Manager) void {
    m.mu.lockUncancelable(m.io);
    defer m.mu.unlock(m.io);
    for (&m.endpoints) |*ep| if (m.vault.data.mode(ep.kind).enabled) ep.refresh();
}

fn workers(m: *Manager) !void {
    // Keep two workers available for commands and receipts even when
    // several devices have long polls outstanding.
    while (m.workers_started < 9) : (m.workers_started += 1) {
        const jobs = if (m.workers_started < 2) &m.jobs else if (m.workers_started == 8) &m.match_jobs else &m.read_jobs;
        try m.pool.concurrent(m.io, work, .{ m, jobs });
    }
    while (m.senders < 2) : (m.senders += 1) try m.pool.concurrent(m.io, deliver, .{m});
}

pub fn deinit(m: *Manager) void {
    m.closed.store(true, .release);
    m.jobs.close(m.io);
    m.match_jobs.close(m.io);
    m.read_jobs.close(m.io);
    m.mu.lockUncancelable(m.io);
    m.delivery_changed.broadcast(m.io);
    for (&m.endpoints) |*ep| if (ep.rpc) |r| r.disconnect();
    while (m.calls != 0) m.drained.waitUncancelable(m.io, &m.mu);
    m.mu.unlock(m.io);
    m.pool.cancel(m.io);
    while (m.jobs.getOneUncancelable(m.io)) |job| m.a.free(job.data) else |_| {}
    while (m.read_jobs.getOneUncancelable(m.io)) |job| m.a.free(job.data) else |_| {}
    while (m.match_jobs.getOneUncancelable(m.io)) |job| m.a.free(job.data) else |_| {}
    for (&m.endpoints) |*ep| {
        ep.matching.reset();
        if (ep.rpc) |r| r.destroy();
    }
    m.vault.deinit();
    m.a.destroy(m);
}

fn work(m: *Manager, queue: *Io.Queue(Job)) void {
    while (queue.getOne(m.io)) |job| {
        defer m.a.free(job.data);
        if (m.closed.load(.acquire)) return;
        var arena = std.heap.ArenaAllocator.init(m.a);
        defer arena.deinit();
        if (job.match_peer) |peer| {
            m.handleMatch(arena.allocator(), job.endpoint, peer.slice(), job.data) catch {};
        } else m.serve(arena.allocator(), job) catch {};
    } else |_| {}
}

fn stringify(a: A, value: anytype) !Str {
    return std.json.Stringify.valueAlloc(a, value, .{ .emit_null_optional_fields = false });
}

fn parse(comptime T: type, a: A, bytes: Str) !T {
    return std.json.parseFromSliceLeaky(T, a, if (bytes.len == 0 or eq(bytes, "null")) "{}" else bytes, .{}) catch return error.InvalidParams;
}

fn clone(a: A, value: anytype) !@TypeOf(value) {
    return std.json.parseFromSliceLeaky(@TypeOf(value), a, try stringify(a, value), .{});
}

fn findDevice(network: wire.Network, id: Str) !wire.Device {
    if (!Vault.deviceId(id)) return error.BadDevice;
    for (network.peers) |peer| if (eq(id, peer.id) and peer.usable) return peer;
    return error.UnknownPeer;
}

fn status(m: *Manager, a: A, login: bool) !Str {
    return m.statusWith(a, .{ .include_login = login });
}

fn statusWith(m: *Manager, a: A, params: wire.StatusParams) !Str {
    const d = m.vault.data;
    var networks: [3]wire.Network = undefined;
    var matches: std.ArrayList(wire.Match) = .empty;
    for (&m.endpoints, &networks) |*ep, *network| {
        network.* = try ep.status(a, ep.kind == .embedded and params.include_login, params.discover);
        try ep.matching.append(a, ep.kind, m.now(), &matches);
        if (params.discover) for (&ep.matching.pending) |*slot| {
            const p = if (slot.*) |*v| v else continue;
            if (!p.outgoing or p.denied or m.now() - p.last_sent < 2) continue;
            if (ep.rpc) |r| ep.matching.transmit(a, m.io, r, p, d, m.now()) catch {};
        };
    }
    var peers: std.ArrayList(wire.Peer) = .empty;
    for (d.grants) |g| if (!g.expired(m.now())) try peers.append(a, g.peer);
    return stringify(a, wire.Status{ .node_id = d.node_id, .networks = &networks, .peers = peers.items, .matches = matches.items });
}

fn config(m: *Manager, a: A, p: wire.Config) !Str {
    if (p.include_system and (p.mode != .lan or !p.enabled)) return error.InvalidParams;
    const start_system = p.include_system and !m.vault.data.system.enabled;
    if (start_system and m.endpoint(.system).joining) return error.Busy;
    const ep = m.endpoint(p.mode);
    if (ep.joining or (p.mode == .embedded and m.logging_out)) return error.Busy;
    var d = m.vault.data;
    if (p.mode != .embedded and (p.hostname != null or p.direct != null)) return error.InvalidParams;
    if (p.hostname) |name| {
        if (!net.Control.validHostname(name)) return error.BadHostname;
        d.hostname = name;
    }
    if (p.direct) |direct| d.direct = direct;
    const mode = switch (p.mode) {
        .system => &d.system,
        .embedded => &d.embedded,
        .lan => &d.lan,
    };
    if (p.port) |port| {
        if (port == 0) return error.BadPort;
        mode.port = port;
    }
    mode.enabled = p.enabled;
    if (start_system) d.system.enabled = true;
    if (d.node_id.len == 0) d.node_id = try Vault.randomHex(a, m.io, 16);
    try m.vault.save(d);
    ep.refresh();
    if (start_system) m.endpoint(.system).refresh();
    if (p.enabled) try m.outbox.wakeMode(p.mode);
    if (start_system) try m.outbox.wakeMode(.system);
    return m.status(a, p.mode == .embedded and p.enabled);
}

fn logout(m: *Manager, a: A) !Str {
    const ep = m.endpoint(.embedded);
    if (m.logging_out or ep.joining) return error.Busy;
    var cfg = m.vault.data;
    if (cfg.node_id.len == 0) return m.status(a, false);
    cfg.embedded.enabled = false;
    try m.vault.save(cfg);
    ep.refresh();
    const name = try a.dupe(u8, m.vault.data.hostname);
    m.logging_out = true;
    {
        m.mu.unlock(m.io);
        defer {
            m.mu.lockUncancelable(m.io);
            m.logging_out = false;
        }
        try net.Node.logout(a, m.io, m.vault.dir, m.origin(), name);
    }
    // The old embedded identity cannot be used after logout.
    var d = m.vault.data;
    var kept: std.ArrayList(Vault.Grant) = .empty;
    for (d.grants) |g| if (g.peer.mode != .embedded) try kept.append(a, g);
    d.grants = kept.items;
    try m.vault.save(d);
    try m.outbox.purgeEmbedded();
    return m.status(a, false);
}

fn issue(m: *Manager, a: A, p: wire.InviteParams, bound_node: Str) !Vault.Token {
    if (!p.validScope()) return error.InvalidParams;
    const ep = m.endpoint(p.mode);
    const network = try ep.online(a);
    const target = try findDevice(network, p.device_id);
    if (p.thread_id.len > 0) {
        const io = Io.Threaded.global_single_threaded.io();
        m.daemon.actor_mu.lockUncancelable(io);
        defer m.daemon.actor_mu.unlock(io);
        const thread = (try m.daemon.store.getThreadJsonAlloc(p.thread_id)) orelse return error.NotFound;
        m.a.free(thread);
    }
    const d = m.vault.data;
    const token = Vault.Token{ .peer_id = try Vault.randomHex(a, m.io, 16), .key = try Vault.randomHex(a, m.io, 32), .expires = m.now() + ttl, .host = try a.dupe(u8, d.node_id), .device = network.local_id, .target = target.id, .port = network.port, .thread_id = p.thread_id, .control = p.control, .approve = p.approve };
    const grant = Vault.Grant{
        .local_id = network.local_id,
        .key = token.key,
        .port = network.port,
        .peer = .{ .peer_id = token.peer_id, .mode = p.mode, .device_id = target.id, .node_id = bound_node, .name = target.name, .pending = true, .expires = token.expires, .thread_id = p.thread_id, .control = p.control, .approve = p.approve },
    };
    const old = d.byDevice(p.mode, target.id, false, m.now());
    if (old != null and !old.?.peer.pending) return error.AlreadyPaired;
    const data = try d.change(a, if (old) |g| g.peer.peer_id else "", grant, m.now());
    try m.vault.save(data);
    try ep.grant(grant);
    return token;
}

fn invite(m: *Manager, a: A, p: wire.InviteParams) !Str {
    const token = try m.issue(a, p, "");
    const code = try token.encode(a);
    return stringify(a, wire.Invite{ .peer_id = token.peer_id, .code = code, .expires = token.expires });
}

fn service(st: net.Node.Status, device: Str, node: Str) !net.Node.Device {
    if (st.state != .online or !Vault.deviceId(device) or !Vault.appId(node)) return error.PeerUnavailable;
    for (st.peers) |p| {
        if (!p.usable or !eq(p.id, device)) continue;
        const h = p.service orelse return error.PeerUnavailable;
        if (!eq(&h.node, node)) return error.WrongTarget;
        return p;
    }
    return error.PeerUnavailable;
}

fn match(m: *Manager, a: A, args: wire.MatchParams) !Str {
    const ep = m.endpoint(args.mode);
    const r = ep.rpc orelse return error.Offline;
    const now_s = m.now();
    const s = &ep.matching;
    const outgoing = args.action == .request or args.action == .cancel;
    const existing = s.find(args.device_id, args.node_id, outgoing, now_s);
    if (args.action == .cancel) {
        const slot = existing orelse return error.InvitationExpired;
        const p = &slot.*.?;
        if (!eq(&p.id, args.request_id)) return error.WrongTarget;
        if (ep.joining) return error.Busy;
        // Drop the local request even if the other machine went offline.
        if (!p.denied) {
            p.denied = true;
            s.transmit(a, m.io, r, p, m.vault.data, now_s) catch {};
        }
        slot.* = null;
        return m.status(a, false);
    }
    const st = (try r.status(a, false)) orelse return error.Offline;
    const target = try service(st, args.device_id, args.node_id);
    if (args.action == .request) {
        if (args.request_id.len != 0 or ep.joining) return error.Busy;
        if (m.vault.data.byDevice(args.mode, args.device_id, true, now_s) != null) return error.AlreadyPaired;
        if (existing) |slot| {
            if (!slot.*.?.denied) return m.status(a, false);
            slot.* = null;
        }
        const p = try s.add(st, target, try Vault.randomHex(a, m.io, 16), true, now_s);
        errdefer p.expires = 0;
        try s.transmit(a, m.io, r, p, m.vault.data, now_s);
    } else {
        const slot = existing orelse return error.InvitationExpired;
        const p = &slot.*.?;
        if (p.denied or p.allowed != null or !eq(&p.id, args.request_id) or !eq(p.local.slice(), st.local_id) or
            !std.meta.eql(p.remote, target.service.?)) return error.WrongTarget;
        if (args.action == .allow) {
            // The simplified flow never overrides an existing manual invitation.
            if (m.vault.data.byDevice(args.mode, args.device_id, false, now_s) != null) return error.AlreadyPaired;
            const token = try m.issue(a, .{ .mode = args.mode, .device_id = target.id, .control = true, .all_threads = true }, args.node_id);
            p.allowed = token.peer_id[0..32].*;
        } else p.denied = true;
        // A repeat of this same request can retrieve a lost decision.
        try s.transmit(a, m.io, r, p, m.vault.data, now_s);
    }
    return m.status(a, false);
}

/// Only a change in pending access wakes local windows. The journal carries
/// no host, request, fingerprint or secret.
fn notifyMatch(m: *Manager) void {
    const d = m.daemon;
    const io = Io.Threaded.global_single_threaded.io();
    d.actor_mu.lockUncancelable(io);
    defer d.actor_mu.unlock(io);
    if (d.stopping.load(.acquire)) return;
    _ = d.store.emitEvent("TailnetMatchChanged", "tailnet", "", "", 0, null) catch return;
    d.event_cv.broadcast(io);
}

fn handleMatch(m: *Manager, a: A, ep: *Endpoint, device: Str, packet: Str) !void {
    m.mu.lockUncancelable(m.io);
    defer m.mu.unlock(m.io);
    if (m.closed.load(.acquire)) return;
    const r = ep.rpc orelse return;
    const h = net.Discovery.Header.parse(packet) orelse return;
    const s = &ep.matching;
    const st = (try r.status(a, false)) orelse return;
    const peer = try service(st, device, &h.node);
    if (!eq(&h.public, &peer.service.?.public)) return;
    const msg = try s.receive(a, h, packet);
    const now_s = m.now();
    const existing = s.find(device, msg.from, h.kind() == .response, now_s);
    if (msg.action == .cancel) {
        const slot = existing orelse return;
        const p = &slot.*.?;
        if (p.denied or p.allowed != null or !eq(&p.id, msg.request) or !std.meta.eql(p.remote, peer.service.?)) return;
        // Keep a tombstone so a delayed datagram cannot reopen the prompt.
        p.denied = true;
        m.notifyMatch();
        return;
    }
    if (msg.action == .request) {
        if (existing) |slot| {
            const p = &slot.*.?;
            if (eq(&p.id, msg.request)) {
                if (!std.meta.eql(p.remote, peer.service.?)) return;
                if ((p.denied or p.allowed != null) and p.last_sent < now_s)
                    try s.transmit(a, m.io, r, p, m.vault.data, now_s);
                return;
            }
            if (!p.denied and std.meta.eql(p.remote, peer.service.?)) return;
            slot.* = null;
        }
        if (m.vault.data.byDevice(ep.kind, device, false, now_s) != null) return;
        _ = try s.add(st, peer, msg.request, false, now_s);
        m.notifyMatch();
        return;
    }
    const slot = existing orelse return;
    const p = &slot.*.?;
    if (p.denied or !eq(&p.id, msg.request) or !eq(p.local.slice(), st.local_id) or !std.meta.eql(p.remote, peer.service.?)) return;
    if (msg.action == .deny) {
        p.denied = true;
        m.notifyMatch();
        return;
    }
    // Use the ordinary pairing handshake to bind both app identities,
    // verify the exact permissions and persist the outgoing grant.
    const token = Vault.Token{
        .host = msg.from,
        .device = device,
        .target = st.local_id,
        .port = peer.service_port,
        .peer_id = msg.peer_id,
        .key = msg.key,
        .expires = msg.expires,
        .control = true,
    };
    _ = try m.pair(a, .{ .mode = ep.kind, .code = try token.encode(a) });
    if (slot.*) |after| if (eq(&after.id, msg.request)) {
        slot.* = null;
    };
    m.notifyMatch();
}

fn revoke(m: *Manager, a: A, p: wire.RevokeParams) !Str {
    const d = m.vault.data;
    const g = d.byId(p.peer_id) orelse return error.NotFound;
    const ep = m.endpoint(g.peer.mode);
    const remote = try a.dupe(u8, g.peer.device_id);
    const outgoing = g.peer.outgoing;
    try m.vault.save(try d.change(a, p.peer_id, null, m.now()));
    for (&ep.matching.pending) |*slot| {
        const pending = slot.* orelse continue;
        if (pending.allowed) |grant| if (eq(&grant, p.peer_id)) {
            slot.* = null;
        };
    }
    if (ep.rpc) |r| r.revoke(remote, outgoing);
    if (outgoing) try m.outbox.purge(p.peer_id);
    m.delivery_changed.broadcast(m.io);
    return m.status(a, false);
}

/// Snapshot the route before leaving the lock. Configuration changes can
/// disconnect this Rpc but never redirect the outstanding request.
fn exchange(m: *Manager, a: A, ep: *Endpoint, remote: Str, msg: Envelope, timeouts: Rpc.Timeouts) !Str {
    if (builtin.is_test and m.lab.offline) return error.NotConnected;
    const r = ep.rpc orelse return error.Offline;
    const data = try stringify(a, msg);
    if (data.len > max_request) return error.RequestTooLarge;
    const dest = try a.dupe(u8, remote);
    const copied = try parse(Envelope, a, data);
    m.mu.unlock(m.io);
    defer m.mu.lockUncancelable(m.io);
    const bulk = wire.bulkRead(copied.method);
    const bytes = try r.callTimed(a, dest, data, timeouts, if (bulk) .bulk else .command);
    const resp = try parse(Reply, a, try unpack(a, bytes, bulk));
    if (resp.version != 1 or !eq(resp.host, copied.host) or !eq(resp.caller, copied.caller) or !eq(resp.peer_id, copied.peer_id))
        return error.WrongTarget;
    if (resp.code.len > 0) {
        inline for (.{ error.Forbidden, error.InvalidParams, error.NotFound, error.CommandConflict, error.CommandIdRequired, error.Conflict, error.InvalidDecision, error.InvitationExpired, error.WrongTarget, error.Busy, error.ResponseTooLarge, error.Unpaired, error.DeliveryUnknown, error.TextTooLarge, error.DaemonStopping, error.DaemonRestarting }) |err| {
            if (eq(resp.code, @errorName(err))) return err;
        }
        return error.RemoteFailure;
    }
    if (resp.body.len == 0 or !try std.json.validate(a, resp.body)) return error.InvalidResponse;
    return resp.body;
}

fn pair(m: *Manager, a: A, p: wire.PairParams) !Str {
    const token = try Vault.Token.decode(a, p.code, m.now());
    const ep = m.endpoint(p.mode);
    if (ep.joining) return error.Busy;
    const network = try ep.online(a);
    if (!eq(network.local_id, token.target)) return error.WrongTarget;
    const host = try findDevice(network, token.device);
    const d = m.vault.data;
    if (eq(token.host, d.node_id)) return error.WrongTarget;
    if (d.byDevice(p.mode, host.id, true, m.now()) != null or d.byId(token.peer_id) != null) return error.AlreadyPaired;
    if (d.grants.len >= Vault.limit) return error.TooManyPeers;
    ep.joining = true;
    defer ep.joining = false;
    const g = Vault.Grant{
        .local_id = network.local_id,
        .key = token.key,
        .port = token.port,
        .peer = .{ .peer_id = token.peer_id, .mode = p.mode, .device_id = host.id, .node_id = token.host, .name = host.name, .outgoing = true, .thread_id = token.thread_id, .control = token.control, .approve = token.approve },
    };
    try ep.grant(g);
    errdefer ep.rpc.?.revoke(host.id, true);
    const msg = Envelope{ .host = token.host, .caller = d.node_id, .peer_id = token.peer_id, .method = "pair.accept" };
    const ack = try m.exchange(a, ep, host.id, msg, .{ .idle_ms = 15_000, .limit_ms = 15_000 });
    const permissions = try parse(struct { thread_id: Str, control: bool, approve: bool }, a, ack);
    if (!eq(permissions.thread_id, token.thread_id) or permissions.control != token.control or permissions.approve != token.approve) return error.InvalidInvitation;
    if (m.closed.load(.acquire) or !eq((try ep.online(a)).local_id, network.local_id)) return error.Offline;
    const next = try m.vault.data.change(a, "", g, m.now());
    const response = try stringify(a, g.peer);
    try m.vault.save(next);
    return response;
}

// The second client-initiated stream opts into bounded zstd replies. The
// original stream always uses the v1 JSON format, including on older peers.
const compressed = "KZ01";
fn pack(a: A, raw: Str) !Str {
    if (raw.len < 1024) return raw;
    const payload = try shared.zstd.compressAlloc(a, raw, 1);
    defer a.free(payload);
    if (payload.len + compressed.len + 64 >= raw.len) return raw;
    return std.mem.concat(a, u8, &.{ compressed, payload });
}
fn unpack(a: A, bytes: Str, bulk: bool) !Str {
    if (!std.mem.startsWith(u8, bytes, compressed)) return bytes;
    if (!bulk or bytes.len <= compressed.len) return error.InvalidResponse;
    return shared.zstd.decompressAlloc(a, bytes[compressed.len..], Rpc.max_frame) catch return error.InvalidResponse;
}

// An unscoped sidebar catalog has no long poll or transcript. Reconnect
// quickly when the peer is silent, but keep the normal budget once the
// response starts, even for a large project list on a slow link.
fn catalogOnly(p: wire.Call, scope: Str) bool {
    if (scope.len != 0 or !eq(p.method, "snapshot")) return false;
    if (p.params == .null) return true;
    if (p.params != .object) return false;
    const thread = p.params.object.get("ThreadID") orelse return true;
    return thread == .string and thread.string.len == 0;
}

test "tailnet short first reply wait is limited to unscoped device catalogs" {
    const t = std.testing;
    var p = wire.Call{ .peer_id = "desk", .method = "snapshot" };
    try t.expect(catalogOnly(p, ""));
    try t.expect(!catalogOnly(p, "restricted"));
    const body = try std.json.parseFromSlice(std.json.Value, t.allocator, "{\"ThreadID\":\"chat\"}", .{});
    defer body.deinit();
    p.params = body.value;
    try t.expect(!catalogOnly(p, ""));
    p.params = .null;
    p.method = "sync";
    try t.expect(!catalogOnly(p, ""));
}

fn call(m: *Manager, a: A, p: wire.Call, command_id: Str) !Str {
    if (!gateway.allowed(p.method)) return error.Forbidden;
    const mutation = gateway.mutation(p.method);
    const id = if (p.command_id.len != 0) p.command_id else command_id;
    if (mutation and (!Vault.deviceId(id) or id.len > 128)) return error.CommandIdRequired;
    const body = try stringify(a, p.params);
    // Re-read the grant on each attempt. exchange releases the manager lock,
    // so a concurrent logout or revoke may have freed the old credentials.
    const start = Io.Clock.awake.now(m.io).toMilliseconds();
    for (0..2) |attempt| {
        if (m.closed.load(.acquire)) return error.DaemonStopping;
        const g = m.vault.data.byId(p.peer_id) orelse return error.Unpaired;
        if (!g.peer.outgoing or g.peer.pending) return error.Forbidden;
        const msg = Envelope{
            .host = g.peer.node_id,
            .caller = m.vault.data.node_id,
            .peer_id = p.peer_id,
            .method = p.method,
            .command_id = id,
            .body = body,
        };
        // Both attempts share one total deadline. A stalled read still
        // stops after the short idle timeout, even on a busy connection.
        const elapsed = Io.Clock.awake.now(m.io).toMilliseconds() -| start;
        const remaining: u32 = @intCast(std.math.clamp(wire.read_limit_ms - elapsed, 1, wire.read_limit_ms));
        const limit = if (mutation) 25_000 else if (wire.bulkRead(p.method)) remaining else wire.read_idle_ms;
        const result = m.exchange(a, m.endpoint(g.peer.mode), g.peer.device_id, msg, .{
            .first_ms = if (catalogOnly(p, g.peer.thread_id)) 4000 else null,
            .idle_ms = if (mutation) 25_000 else wire.read_idle_ms,
            .limit_ms = limit,
        }) catch |err| {
            if (!mutation and attempt == 0 and err == error.DeliveryUnknown and Io.Clock.awake.now(m.io).toMilliseconds() -| start < 28_000) continue;
            return err;
        };
        if (m.vault.data.byId(p.peer_id) == null) return error.Unpaired;
        if (m.outbox.reachable(p.peer_id, m.nowMs()) catch false) m.delivery_changed.broadcast(m.io);
        return result;
    }
    unreachable;
}

fn local(m: *Manager, a: A, method: Str, command_id: Str, params: Str) !Str {
    const names = wire.Methods;
    if (eq(method, names.status)) return m.statusWith(a, try parse(wire.StatusParams, a, params));
    if (eq(method, names.match)) return m.match(a, try parse(wire.MatchParams, a, params));
    if (eq(method, names.config)) return m.config(a, try parse(wire.Config, a, params));
    if (eq(method, names.login)) return m.config(a, .{ .mode = .embedded, .enabled = true });
    if (eq(method, names.logout)) return m.logout(a);
    if (eq(method, names.invite)) return m.invite(a, try parse(wire.InviteParams, a, params));
    if (eq(method, names.pair)) return m.pair(a, try parse(wire.PairParams, a, params));
    if (eq(method, names.revoke)) return m.revoke(a, try parse(wire.RevokeParams, a, params));
    if (eq(method, names.enqueue)) {
        const p = try parse(wire.EnqueueParams, a, params);
        const item = try m.outbox.enqueue(a, m.vault.data, p, m.nowMs());
        m.delivery_changed.broadcast(m.io);
        return stringify(a, item);
    }
    if (eq(method, names.outbox)) {
        const p = try parse(wire.OutboxParams, a, params);
        const view = try m.outbox.list(a, m.vault.data, p, m.nowMs());
        if (p.action != .list) m.delivery_changed.broadcast(m.io);
        return stringify(a, view);
    }
    if (eq(method, names.call)) return m.call(a, try parse(wire.Call, a, params), command_id);
    return error.MethodNotFound;
}

/// Local IPC only. Must run outside actor_mu; a network call can block.
pub fn dispatch(m: *Manager, method: Str, command_id: Str, params: Str) ![]u8 {
    if (params.len > max_request) return error.RequestTooLarge;
    var arena = std.heap.ArenaAllocator.init(m.a);
    defer arena.deinit();
    m.mu.lockUncancelable(m.io);
    defer m.mu.unlock(m.io);
    if (m.closed.load(.acquire)) return error.DaemonStopping;
    m.calls += 1;
    defer {
        m.calls -= 1;
        if (m.calls == 0) m.drained.broadcast(m.io);
    }
    const response = try m.local(arena.allocator(), method, command_id, params);
    return m.a.dupe(u8, response);
}

fn accept(m: *Manager, a: A, grant: Vault.Grant, q: Envelope) !Str {
    var g = grant;
    if (g.peer.pending) {
        if (g.expired(m.now())) return error.InvitationExpired;
        if (g.peer.node_id.len != 0 and !eq(g.peer.node_id, q.caller)) return error.WrongTarget;
        g.peer.pending = false;
        g.peer.node_id = q.caller;
        g.peer.expires = 0;
        try m.vault.save(try m.vault.data.change(a, q.peer_id, g, m.now()));
    } else if (!eq(g.peer.node_id, q.caller)) return error.WrongTarget;
    const saved = m.vault.data.byId(q.peer_id) orelse return error.Unpaired;
    return stringify(a, .{ .thread_id = saved.peer.thread_id, .control = saved.peer.control, .approve = saved.peer.approve });
}

fn incoming(m: *Manager, a: A, job: Job, q: Envelope) !Str {
    m.mu.lockUncancelable(m.io);
    defer m.mu.unlock(m.io);
    if (m.closed.load(.acquire)) return error.DaemonStopping;
    const r = job.endpoint.rpc orelse return error.Offline;
    if (!r.current(job.req)) return error.Unpaired;
    const d = m.vault.data;
    if (q.version != 1 or !Vault.appId(q.caller) or !eq(q.host, d.node_id) or eq(q.caller, d.node_id)) return error.WrongTarget;
    const g = d.byId(q.peer_id) orelse return error.Unpaired;
    if (g.peer.outgoing or g.peer.mode != job.endpoint.kind or !eq(g.peer.device_id, job.req.peer.slice())) return error.Forbidden;
    if (job.req.lane == .bulk and !wire.bulkRead(q.method)) return error.Forbidden;
    if (eq(q.method, "pair.accept")) return m.accept(a, g, q);
    if (g.peer.pending or !eq(g.peer.node_id, q.caller)) return error.Forbidden;
    const auth = gateway.Access{ .host = q.host, .peer_id = q.peer_id, .thread_id = try a.dupe(u8, g.peer.thread_id), .control = g.peer.control, .approve = g.peer.approve };
    if (gateway.mutation(q.method)) return gateway.dispatch(m.daemon, a, auth, q.method, q.command_id, q.body);
    // A long poll must never block revoke, shutdown, or other peers' sends.
    m.mu.unlock(m.io);
    defer m.mu.lockUncancelable(m.io);
    return gateway.dispatch(m.daemon, a, auth, q.method, q.command_id, q.body);
}

fn serve(m: *Manager, a: A, job: Job) !void {
    const q = try parse(Envelope, a, job.data);
    var reply = Reply{ .host = q.host, .caller = q.caller, .peer_id = q.peer_id };
    if (m.incoming(a, job, q)) |result| {
        reply.body = result;
    } else |err| reply.code = @errorName(err);
    var buf = try stringify(a, reply);
    if (buf.len > Rpc.max_frame) {
        reply.code = "ResponseTooLarge";
        reply.body = "";
        buf = try stringify(a, reply);
    }
    if (m.closed.load(.acquire)) return;
    const r = job.endpoint.rpc orelse return;
    if (!r.current(job.req)) return;
    const encoded = if (job.req.lane == .bulk) pack(a, buf) catch buf else buf;
    try r.reply(job.req, encoded);
}

test {
    _ = @import("tests.zig");
}

fn nowMs(m: *Manager) i64 {
    return Io.Clock.real.now(m.io).toMilliseconds();
}

fn deliver(m: *Manager) void {
    m.mu.lockUncancelable(m.io);
    defer m.mu.unlock(m.io);
    while (!m.closed.load(.acquire)) {
        var arena = std.heap.ArenaAllocator.init(m.a);
        defer arena.deinit();
        const a = arena.allocator();
        var wake: ?i64 = null;
        const task = m.outbox.take(a, m.vault.data, m.nowMs(), &wake) catch blk: {
            wake = m.nowMs() + 2000;
            break :blk null;
        };
        if (task) |job| {
            const result = m.attemptDelivery(a, job) catch |err| deliveryFailure(job, err);
            // A local disk failure may occur after the host committed. Only
            // retry the local write. Crash recovery will verify the receipt.
            while (!m.closed.load(.acquire)) {
                m.outbox.finish(job, result, m.nowMs()) catch {
                    m.mu.unlock(m.io);
                    defer m.mu.lockUncancelable(m.io);
                    Io.sleep(m.io, .fromSeconds(1), .awake) catch return;
                    continue;
                };
                break;
            }
            m.delivery_changed.broadcast(m.io);
            continue;
        }
        const timeout: Io.Timeout = if (wake) |w|
            .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(@max(1, w - m.nowMs())) } }
        else
            .none;
        m.delivery_changed.waitTimeout(m.io, &m.mu, timeout) catch |err| {
            if (err == error.Canceled) return;
        };
    }
}

fn deliveryFailure(job: Outbox.Work, err: anyerror) Outbox.Result {
    const name = @errorName(err);
    const ambiguous = job.check or job.record.item.uncertain;
    switch (err) {
        error.Forbidden, error.InvalidParams, error.WrongTarget, error.CommandIdRequired, error.CommandConflict, error.RequestTooLarge, error.TextTooLarge, error.InvalidGrant, error.LocalIdentityChanged, error.NotFound, error.Unpaired, error.Conflict => return if (ambiguous) .{ .unknown = name } else .{ .rejected = name },
        error.Offline, error.NotConnected, error.PeerUnavailable, error.Backpressure, error.UnknownPeer, error.AddressUnavailable, error.DaemonRestarting, error.DaemonStopping, error.SessionLimit, error.NodeExpired, error.Busy => if (!job.check) return .{ .retry = name },
        else => {},
    }
    return .{ .verify = name };
}

fn attemptDelivery(m: *Manager, a: A, job: Outbox.Work) !Outbox.Result {
    const g = try Outbox.allowed(a, m.vault.data, job);
    const item = job.record.item;
    const msg = Envelope{
        .host = g.peer.node_id,
        .caller = m.vault.data.node_id,
        .peer_id = item.peer_id,
        .method = if (job.check) "command.receipt" else "run.send",
        .command_id = if (job.check) "" else item.command_id,
        .body = if (job.check)
            try stringify(a, wire.ReceiptParams{ .CommandID = item.command_id })
        else
            try stringify(a, wire.RunParams{ .ThreadID = item.thread_id, .Text = item.text }),
    };
    const remaining: u32 = @intCast(std.math.clamp(item.expires_ms -| m.nowMs(), 1, 120_000));
    const bytes = try m.exchange(a, m.endpoint(g.peer.mode), g.peer.device_id, msg, .{
        .idle_ms = if (job.check) 6000 else 10_000,
        .limit_ms = if (job.check) 6000 else remaining,
    });
    _ = try Outbox.allowed(a, m.vault.data, job);
    if (builtin.is_test and !job.check and m.lab.lost_ack) {
        m.lab.lost_ack = false;
        return error.DeliveryUnknown;
    }
    const receipt = try parse(wire.Receipt, a, bytes);
    if (!eq(receipt.command_id, item.command_id)) return error.InvalidResponse;
    if (job.check and eq(receipt.state, "missing")) return .{ .retry = "NotDelivered" };
    if (!eq(receipt.method, "run.send") or !eq(receipt.thread_id, item.thread_id)) return error.InvalidResponse;
    if (eq(receipt.state, "accepted") and receipt.run_id.len != 0) return .{ .accepted = receipt.run_id };
    if (eq(receipt.state, "rejected")) return .{ .rejected = receipt.detail };
    return .{ .unknown = "DeliveryUnknown" };
}

test "tailnet compressed history is bounded and the original command stream stays JSON" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const repeated: [50000]u8 = @splat('a');
    const raw: Str = &repeated;
    const buf = try pack(a, raw);
    try t.expect(buf.len < raw.len / 10);
    try t.expectEqualStrings(raw, try unpack(a, buf, true));
    try t.expectEqualStrings("{}", try pack(a, "{}"));
    try t.expectEqualStrings(raw, try unpack(a, raw, false));
    try t.expectError(error.InvalidResponse, unpack(a, buf, false));
    try t.expectError(error.InvalidResponse, unpack(a, "KZ01bad", true));
}
