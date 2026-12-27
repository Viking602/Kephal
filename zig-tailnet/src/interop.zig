//! Opt-in tests against an isolated upstream testcontrol.Server.
const std = @import("std");
const lab = @import("lab");
const Client = @import("shared").HttpClient;
const Channel = @import("control/channel.zig");
const noise = @import("noise.zig");
const t = std.testing;

test "control upgrade and framed netmap" {
    if (lab.origin.len == 0) return error.SkipZigTest;
    try t.expect(std.mem.startsWith(u8, lab.origin, "http://127.0.0.1:"));
    const a = t.allocator;
    var client = Client.init(a, t.io, .{});
    defer client.deinit();
    var profile = try @import("identity.zig").generate(t.io);
    defer profile.wipe();
    const control = try @import("control/client.zig").init(&client, lab.origin, "kephal-test", &profile);
    const reg = try control.register(a, .login);
    defer reg.deinit(a);
    try t.expect(reg == .authorized);
    const ch = try control.poll(a, .initial, 1, &.{});
    defer ch.close();
    const map = try ch.nextMap(a);
    defer a.free(map);
    try t.expect(std.mem.indexOf(u8, map, &profile.nodeText()) != null);
    var netmap: @import("control/netmap.zig") = .{};
    defer netmap.deinit(a);
    try netmap.apply(a, profile.nodeKey(), map);
    try t.expect(netmap.local.?.ipv4 != null and netmap.peers.count() != 0 and netmap.relays.items.len != 0);
}

const Derp = @import("transport/derp.zig");
const derp_url = std.fmt.comptimePrint("http://127.0.0.1:{d}", .{lab.derp});

test "DERP authentication, liveness and packet routing" {
    if (lab.derp == 0) return error.SkipZigTest;
    var client = Client.init(t.allocator, t.io, .{});
    defer client.deinit();
    const src = try noise.secret(t.io);
    const dst = try noise.secret(t.io);
    var one = try Derp.connect(&client, derp_url, src, true);
    defer one.close();
    var two = try Derp.connect(&client, derp_url, dst, true);
    defer two.close();
    try one.ping("testping".*);
    var buf: [4096]u8 = undefined;
    try t.expectEqualStrings("testping", &(try one.next(&buf)).pong);
    try one.send(noise.X.recoverPublicKey(dst), "test data");
    const packet = (try two.next(&buf)).packet;
    try t.expectEqual(noise.X.recoverPublicKey(src), packet.from);
    try t.expectEqualStrings("test data", packet.data);
}

const WireGuard = @import("transport/wireguard.zig");
const ip = @import("netstack/ip.zig");
fn fromPeer(d: *Derp, buf: []u8, node: noise.Key, kind: u8) ![]const u8 {
    for (0..32) |_| switch (try d.next(buf)) {
        .packet => |p| if (std.mem.eql(u8, &p.from, &node) and p.data.len != 0 and p.data[0] == kind) return p.data,
        .ping => |x| try d.pong(x),
        .gone => |k| if (std.mem.eql(u8, &k, &node)) return error.ReferenceDisconnected,
        else => {},
    };
    return error.MissingPacket;
}

test "UDP through DERP and WireGuard to an upstream tsnet echo service" {
    if (lab.origin.len == 0 or lab.derp == 0) return error.SkipZigTest;
    const a = t.allocator;
    var client = Client.init(a, t.io, .{});
    defer client.deinit();
    var profile = try @import("identity.zig").generate(t.io);
    defer profile.wipe();
    const control = try @import("control/client.zig").init(&client, lab.origin, "kephal-udp", &profile);
    const reg = try control.register(a, .login);
    defer reg.deinit(a);
    try t.expect(reg == .authorized);
    var derp = try Derp.connect(&client, derp_url, profile.node, true);
    defer derp.close();
    var netmap: @import("control/netmap.zig") = .{};
    defer netmap.deinit(a);
    const ch = try control.poll(a, .initial, 1, &.{});
    defer ch.close();
    const bytes = try ch.nextMap(a);
    defer a.free(bytes);
    try netmap.apply(a, profile.nodeKey(), bytes);
    const dst = try ip.Ip.parse("100.64.0.1");
    const peer = netmap.byIp(dst) orelse return error.ReferenceNotRegistered;
    const stream = try control.poll(a, .stream, 1, &.{});
    defer stream.close();
    const first = try stream.nextMap(a);
    defer a.free(first);
    try std.Io.sleep(t.io, .fromMilliseconds(250), .awake);
    var link = WireGuard{ .remote = peer.key };
    defer link.wipe();
    var recvbuf: [4096]u8 = undefined;
    const init = try link.initiate(t.io, profile.node, 42, 0);
    try derp.send(peer.key, &init);
    try link.finish(profile.node, try fromPeer(&derp, &recvbuf, peer.key, 2), 100);
    var plain: [ip.mtu]u8 = undefined;
    var wg: [WireGuard.max_size]u8 = undefined;
    const msg = try ip.encode(&plain, .{
        .src = .{ .ip = netmap.local.?.ipv4.?, .port = 32811 },
        .dst = .{ .ip = dst, .port = 32109 },
        .payload = "kephal zig to tsnet",
    });
    try derp.send(peer.key, try link.seal(&wg, msg, 200));
    for (0..4) |_| {
        const data = try link.open(&plain, try fromPeer(&derp, &recvbuf, peer.key, 4), 300);
        if (data.len == 0) continue;
        // tsnet announces its disco key via TSMP before UDP data.
        if (data.len > 10 and data[9] == 99) continue;
        const echo = try ip.decode(data);
        try t.expect(netmap.allows(peer, echo.src, echo.dst, std.Io.Clock.real.now(t.io).toSeconds()));
        try t.expectEqual(32109, echo.src.port);
        try t.expectEqual(32811, echo.dst.port);
        try t.expectEqualStrings("kephal zig to tsnet", echo.payload);
        if (lab.stun != 0) try directEcho(&derp, &profile, peer, &link, netmap.local.?.ipv4.?);
        return;
    }
    return error.MissingEcho;
}

const disco = @import("transport/disco.zig");
const stun = @import("transport/stun.zig");
fn directEcho(derp: *Derp, profile: *const @import("identity.zig"), peer: *const @import("control/netmap.zig").Peer, link: *WireGuard, src: ip.Ip) !void {
    const loop = try ip.Ip.parse("127.0.0.1");
    const udp = try loop.netAddress(0).bind(t.io, .{ .mode = .dgram, .protocol = .udp });
    defer udp.close(t.io);
    var buf: [2048]u8 = undefined;
    var id: stun.Id = undefined;
    try t.io.randomSecure(&id);
    try udp.send(t.io, &loop.netAddress(lab.stun), &stun.request(id));
    const binding = try udp.receive(t.io, &buf);
    try t.expectEqual(udp.address.getPort(), (try stun.response(binding.data, id)).port);
    const remote = for (peer.endpoints[0..peer.endpoint_count]) |addr| {
        const ep = ip.Endpoint.fromNet(addr);
        if (ep.ip.eql(loop)) break ep;
    } else return error.ReferenceNotLocal;
    var path: disco.Path = .{};
    const tx = try path.probe(t.io, remote, 0);
    var out: [disco.max_size]u8 = undefined;
    const ping = try disco.seal(t.io, &out, profile.disco, peer.disco.?, .{ .ping = .{ .tx = tx, .node = profile.nodeKey() } });
    var candidates: disco.Candidates = .{};
    candidates.add(ip.Endpoint.fromNet(udp.address));
    var callbuf: [disco.max_size]u8 = undefined;
    try derp.send(peer.key, try disco.seal(t.io, &callbuf, profile.disco, peer.disco.?, .{ .call = candidates }));
    var asked = false;
    var plain: [ip.mtu]u8 = undefined;
    var wg: [WireGuard.max_size]u8 = undefined;
    for (0..30) |_| {
        const pkt = try udp.receive(t.io, &buf);
        const from = ip.Endpoint.fromNet(pkt.from);
        if (!from.eql(remote)) continue;
        if (disco.sender(pkt.data) != null) {
            const msg = try disco.open(pkt.data, profile.disco, peer.disco.?, peer.key, false);
            switch (msg) {
                .ping => |q| {
                    try udp.send(t.io, &pkt.from, try disco.seal(t.io, &callbuf, profile.disco, peer.disco.?, .{ .pong = .{ .tx = q.tx, .observed = from } }));
                    if (!asked) {
                        try udp.send(t.io, &remote.netAddress(), ping);
                        asked = true;
                    }
                },
                .pong => |p| {
                    if (!path.confirm(p.tx, from, 100)) continue;
                    const payload = try ip.encode(&plain, .{
                        .src = .{ .ip = src, .port = 32811 },
                        .dst = .{ .ip = peer.ipv4.?, .port = 32109 },
                        .payload = "direct",
                    });
                    try udp.send(t.io, &path.direct(100).?.netAddress(), try link.seal(&wg, payload, 500));
                },
                .call => unreachable,
            }
        } else if (pkt.data.len >= 32 and pkt.data[0] == 4) {
            const data = try link.open(&plain, pkt.data, 600);
            if (data.len == 0 or (data.len > 10 and data[9] == 99)) continue;
            const reply = try ip.decode(data);
            try t.expectEqualStrings("direct", reply.payload);
            try t.expect(path.direct(7000) == null);
            return;
        }
    }
    return error.NotDirect;
}

test "read system Tailscale status without changing it" {
    if (!lab.system) return error.SkipZigTest;
    var map = try @import("system.zig").probe(t.allocator, t.io);
    defer map.deinit(t.allocator);
    try t.expect(map.local.?.usable(std.Io.Clock.real.now(t.io).toSeconds()));
}

const Node = @import("node.zig");
const Engine = @import("engine.zig");
const Receiver = struct {
    event: std.Io.Event = .unset,
    expected: []const u8,
    source: ?Engine.Target = null,

    fn offer(ctx: *anyopaque, sender: Engine.Target, data: []const u8) void {
        const self: *Receiver = @ptrCast(@alignCast(ctx));
        if (!self.event.isSet() and std.mem.eql(u8, self.expected, data)) {
            self.source = sender;
            self.event.set(t.io);
        }
    }

    fn sink(self: *Receiver) Engine.Sink {
        return .{ .ctx = self, .receive = offer };
    }

    fn wait(self: *Receiver) !void {
        try self.event.waitTimeout(t.io, .{ .duration = .{ .raw = .fromSeconds(6), .clock = .awake } });
    }
};

fn online(node: *Node) !@import("control/netmap.zig").Text {
    for (0..180) |i| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const status = try node.status(arena.allocator(), false);
        if (status.state == .online and (status.mode == .system or status.relay_connected)) return .from(status.local_id);
        if (status.state == .failed or i == 179) {
            std.debug.print("node {s} {s}\n", .{ @tagName(status.state), status.last_error });
            return error.NodeDidNotStart;
        }
        try std.Io.sleep(t.io, .fromMilliseconds(50), .awake);
    }
    unreachable;
}

test "independent node lifecycle, DERP fallback, tsnet echo and identity reuse" {
    if (lab.origin.len == 0 or lab.derp == 0) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var recv = Receiver{ .expected = "node-echo" };
    var first: ?@import("control/netmap.zig").Text = null;
    for ([_]bool{ false, true }) |direct| {
        const node = try Node.start(t.allocator, t.io, .{
            .mode = .embedded,
            .sink = recv.sink(),
            .port = 32111,
            .dir = tmp.dir,
            .hostname = "zig-node",
            .origin = lab.origin,
            .direct = direct,
            .lab_derp = lab.derp,
        });
        defer node.stop();
        const stable = try online(node);
        if (first) |id| try t.expectEqualStrings(id.slice(), stable.slice());
        first = stable;
        const target = try node.resolve("TESTCTRL00000001", 32109);
        try std.Io.sleep(t.io, .fromMilliseconds(200), .awake);
        recv.event.reset();
        try node.send(target, recv.expected);
        try recv.wait();
        try t.expectEqualStrings(target.stable_id.slice(), recv.source.?.stable_id.slice());
        try t.expect(target.address.eql(recv.source.?.address));
    }
}

test "system listener starts and cancels while idle" {
    if (!lab.system) return error.SkipZigTest;
    var receiver = Receiver{ .expected = "never" };
    const node = try Node.start(t.allocator, t.io, .{ .mode = .system, .sink = receiver.sink(), .port = 39984 });
    defer node.stop();
    _ = try online(node);
}

test "two independent listeners follow peer additions, exchange messages and stop" {
    if (lab.origin.len == 0 or lab.derp == 0) return error.SkipZigTest;
    var left = t.tmpDir(.{});
    defer left.cleanup();
    var right = t.tmpDir(.{});
    defer right.cleanup();
    var inbox_a = Receiver{ .expected = "from B" };
    var inbox_b = Receiver{ .expected = "from A" };
    const a = try Node.start(t.allocator, t.io, .{
        .mode = .embedded,
        .sink = inbox_a.sink(),
        .port = 32140,
        .dir = left.dir,
        .hostname = "left",
        .origin = lab.origin,
        .direct = false,
        .lab_derp = lab.derp,
    });
    defer a.stop();
    const aid = try online(a);
    const b = try Node.start(t.allocator, t.io, .{
        .mode = .embedded,
        .sink = inbox_b.sink(),
        .port = 32140,
        .dir = right.dir,
        .hostname = "right",
        .origin = lab.origin,
        .direct = false,
        .lab_derp = lab.derp,
    });
    defer b.stop();
    const bid = try online(b);
    const dst = for (0..60) |_| {
        if (a.resolve(bid.slice(), 32140)) |target| break target else |_| {}
        try std.Io.sleep(t.io, .fromMilliseconds(50), .awake);
    } else return error.PeerDidNotAppear;
    try std.Io.sleep(t.io, .fromMilliseconds(150), .awake);
    var wrong = dst;
    wrong.stable_id = aid;
    try t.expectError(error.PeerChanged, a.send(wrong, "wrong host"));
    try a.send(dst, inbox_b.expected);
    try inbox_b.wait();
    try t.expectEqualStrings(aid.slice(), inbox_b.source.?.stable_id.slice());
    try b.send(inbox_b.source.?, inbox_a.expected);
    try inbox_a.wait();
    try t.expectEqualStrings(bid.slice(), inbox_a.source.?.stable_id.slice());
}

const Rpc = @import("quic/rpc.zig");
const Inbox = struct {
    seen: std.Io.Event = .unset,
    req: Rpc.Request = undefined,
    valid: bool = false,

    fn receive(ctx: *anyopaque, req: Rpc.Request, data: []const u8) bool {
        const self: *Inbox = @ptrCast(@alignCast(ctx));
        self.valid = std.mem.eql(u8, data, "snapshot");
        self.req = req;
        self.seen.set(t.io);
        return true;
    }

    fn handler(self: *Inbox) Rpc.Handler {
        return .{ .ctx = self, .request = receive };
    }
};

test "QUIC RPC on two isolated tailnet nodes, concurrent caller, deny, reply and revoke" {
    if (lab.origin.len == 0 or lab.derp == 0) return error.SkipZigTest;
    var left = t.tmpDir(.{});
    defer left.cleanup();
    var right = t.tmpDir(.{});
    defer right.cleanup();
    var inbox_a: Inbox = .{};
    var inbox_b: Inbox = .{};
    const a = try Rpc.create(t.allocator, t.io, inbox_a.handler());
    defer a.destroy();
    const b = try Rpc.create(t.allocator, t.io, inbox_b.handler());
    defer b.destroy();
    try a.start(.{ .mode = .embedded, .sink = undefined, .port = 32041, .dir = left.dir, .hostname = "rpc-client", .origin = lab.origin, .direct = false, .lab_derp = lab.derp });
    const aid = try online(a.node.?);
    try b.start(.{ .mode = .embedded, .sink = undefined, .port = 32042, .dir = right.dir, .hostname = "rpc-host", .origin = lab.origin, .direct = false, .lab_derp = lab.derp });
    const bid = try online(b.node.?);
    try std.Io.sleep(t.io, .fromMilliseconds(300), .awake);
    try t.expectError(error.Unpaired, a.call(t.allocator, bid.slice(), "snapshot", 1));
    var key: noise.Key = undefined;
    try t.io.randomSecure(&key);
    try a.grant(aid.slice(), bid.slice(), key, 32042, true);
    try b.grant(bid.slice(), aid.slice(), key, 32041, false);
    var result = try t.io.concurrent(Rpc.call, .{ a, t.allocator, bid.slice(), "snapshot", 15000 });
    defer if (result.cancel(t.io)) |v| t.allocator.free(v) else |_| {};
    try inbox_b.seen.waitTimeout(t.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(6) } });
    try t.expect(inbox_b.valid and b.current(inbox_b.req));
    var data: [80000]u8 = undefined;
    try t.io.randomSecure(&data);
    try b.reply(inbox_b.req, &data);
    const received = try result.await(t.io);
    try t.expectEqualSlices(u8, &data, received);
    b.revoke(aid.slice(), false);
    try t.expect(!b.current(inbox_b.req));
    try t.expectError(error.Disconnected, b.reply(inbox_b.req, "late"));
    a.revoke(bid.slice(), true);
    try t.expectError(error.Unpaired, a.call(t.allocator, bid.slice(), "snapshot", 1));
}

test "independent browser login URL, follow-up authorization and logout" {
    if (lab.auth.len == 0 or lab.auth_derp == 0) return error.SkipZigTest;
    try t.expect(std.mem.startsWith(u8, lab.auth, "http://127.0.0.1:"));
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var receiver = Receiver{ .expected = "unused" };
    {
        const n = try Node.start(t.allocator, t.io, .{
            .mode = .embedded,
            .sink = receiver.sink(),
            .port = 32111,
            .dir = tmp.dir,
            .hostname = "interactive",
            .origin = lab.auth,
            .direct = false,
            .lab_derp = lab.auth_derp,
        });
        defer n.stop();
        for (0..90) |_| {
            var arena = std.heap.ArenaAllocator.init(t.allocator);
            defer arena.deinit();
            const info = try n.status(arena.allocator(), true);
            if (info.state == .login_required) {
                try t.expect(std.mem.startsWith(u8, info.login_url, lab.auth ++ "/auth/"));
                try t.expectEqual(0, (try n.status(arena.allocator(), false)).login_url.len);
                var client = Client.init(t.allocator, t.io, .{});
                defer client.deinit();
                const res = try client.fetch(t.allocator, .{ .url = info.login_url, .timeout_ms = 3000 });
                defer res.deinit(t.allocator);
                try t.expectEqual(200, res.status);
                break;
            }
            try std.Io.sleep(t.io, .fromMilliseconds(40), .awake);
        } else return error.LoginNeverPrompted;
        _ = try online(n);
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        try t.expectEqual(0, (try n.status(arena.allocator(), true)).login_url.len);
    }
    try Node.logout(t.allocator, t.io, tmp.dir, lab.auth, "interactive");
    try t.expectError(error.FileNotFound, @import("identity.zig").load(t.io, tmp.dir, lab.auth));
}

test "a system listener remains available when an independent login starts, changes and stops on the same port" {
    if (!lab.system or lab.origin.len == 0 or lab.auth.len == 0) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var system_rx = Receiver{ .expected = "never" };
    var remote_rx = Receiver{ .expected = "embedded only" };
    const system_node = try Node.start(t.allocator, t.io, .{ .mode = .system, .sink = system_rx.sink(), .port = 39985 });
    defer system_node.stop();
    const stable = try online(system_node);
    {
        var pending = t.tmpDir(.{});
        defer pending.cleanup();
        const login = try Node.start(t.allocator, t.io, .{
            .mode = .embedded,
            .sink = remote_rx.sink(),
            .port = 39985,
            .dir = pending.dir,
            .hostname = "cancel-login",
            .origin = lab.auth,
            .direct = false,
            .lab_derp = lab.auth_derp,
        });
        defer login.stop();
        for (0..100) |_| {
            var arena = std.heap.ArenaAllocator.init(t.allocator);
            defer arena.deinit();
            if ((try login.status(arena.allocator(), false)).state == .login_required) break;
            try std.Io.sleep(t.io, .fromMilliseconds(40), .awake);
        } else return error.LoginNeverPrompted;
        try t.expectEqualStrings(stable.slice(), (try online(system_node)).slice());
    }
    {
        const other = try Node.start(t.allocator, t.io, .{
            .mode = .embedded,
            .sink = remote_rx.sink(),
            .port = 39985,
            .dir = tmp.dir,
            .hostname = "independent",
            .origin = lab.origin,
            .direct = false,
            .lab_derp = lab.derp,
        });
        defer other.stop();
        const other_id = try online(other);
        try t.expect(!std.mem.eql(u8, stable.slice(), other_id.slice()));
        try std.Io.sleep(t.io, .fromMilliseconds(200), .awake);
        try other.send(try other.resolve("TESTCTRL00000001", 32109), remote_rx.expected);
        try remote_rx.wait();
    }
    try t.expectEqualStrings(stable.slice(), (try online(system_node)).slice());
    try t.expect(!system_rx.event.isSet());
}

const PathTrace = struct {
    ctx: *anyopaque,
    transmit: @FieldType(Engine, "emit"),
    direct: std.atomic.Value(usize) = .init(0),
    relayed: std.atomic.Value(usize) = .init(0),
    block: std.atomic.Value(bool) = .init(false),

    fn emit(ctx: *anyopaque, route: Engine.Route, key: noise.Key, bytes: []const u8) !void {
        const trace: *PathTrace = @ptrCast(@alignCast(ctx));
        if (route == .direct and trace.block.load(.acquire)) return error.NetworkUnreachable;
        // Do not count discovery probes, handshakes, or empty keepalives.
        if (bytes.len > 32 and std.mem.readInt(u32, bytes[0..4], .little) == 4) {
            _ = (if (route == .direct) &trace.direct else &trace.relayed).fetchAdd(1, .monotonic);
        }
        try trace.transmit(trace.ctx, route, key, bytes);
    }
};

test "a confirmed direct path falls back to DERP when its UDP route disappears" {
    if (lab.origin.len == 0 or lab.derp == 0 or lab.stun == 0) return error.SkipZigTest;
    var left = t.tmpDir(.{});
    defer left.cleanup();
    var right = t.tmpDir(.{});
    defer right.cleanup();
    var inbox_a = Receiver{ .expected = "from B" };
    var inbox_b = Receiver{ .expected = "path-check" };
    var trace: PathTrace = undefined;
    const a = try Node.start(t.allocator, t.io, .{
        .mode = .embedded,
        .sink = inbox_a.sink(),
        .port = 32220,
        .dir = left.dir,
        .hostname = "direct-a",
        .origin = lab.origin,
        .lab_derp = lab.derp,
    });
    defer a.stop();
    const aid = try online(a);
    const b = try Node.start(t.allocator, t.io, .{
        .mode = .embedded,
        .sink = inbox_b.sink(),
        .port = 32220,
        .dir = right.dir,
        .hostname = "direct-b",
        .origin = lab.origin,
        .lab_derp = lab.derp,
    });
    defer b.stop();
    const bid = try online(b);
    const target = for (0..100) |_| {
        if (a.resolve(bid.slice(), 32220)) |dst| break dst else |_| {}
        try std.Io.sleep(t.io, .fromMilliseconds(40), .awake);
    } else return error.PeerDidNotAppear;
    {
        a.mu.lockUncancelable(t.io);
        defer a.mu.unlock(t.io);
        const engine = &a.active.?.engine;
        trace = .{ .ctx = engine.sender, .transmit = engine.emit };
        engine.sender = &trace;
        engine.emit = PathTrace.emit;
    }
    try t.expect(!a.permitted(bid.slice(), target, true));
    try t.expect(a.permitted(aid.slice(), target, true));
    try a.send(target, inbox_b.expected);
    try inbox_b.wait();
    for (0..120) |_| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const info = try a.status(arena.allocator(), false);
        for (info.peers) |p| {
            if (std.mem.eql(u8, p.id, bid.slice()) and p.path == .direct) break;
        } else {
            try std.Io.sleep(t.io, .fromMilliseconds(50), .awake);
            continue;
        }
        break;
    } else return error.NotDirect;
    inbox_b.event.reset();
    try a.send(target, inbox_b.expected);
    try inbox_b.wait();
    try t.expect(trace.direct.load(.acquire) > 0);
    const before = trace.relayed.load(.acquire);
    trace.block.store(true, .release);
    inbox_b.event.reset();
    try a.send(target, inbox_b.expected);
    try inbox_b.wait();
    try t.expect(trace.relayed.load(.acquire) > before);
    // A policy update takes effect on the existing path. UDP reply tracking
    // does not turn into a grant to start a new inbound application request.
    {
        a.mu.lockUncancelable(t.io);
        defer a.mu.unlock(t.io);
        a.map.filter.deinit(t.allocator);
    }
    try t.expect(!a.permitted(aid.slice(), target, true));
    try t.expect(a.permitted(aid.slice(), target, false));
}

test "TS2021 and DERP over authenticated TLS upgrades" {
    if (lab.tls_control == 0 and lab.tls_derp == 0 and lab.tls_ca.len == 0) return error.SkipZigTest;
    try t.expect(lab.tls_control != 0 and lab.tls_derp != 0 and std.fs.path.isAbsolute(lab.tls_ca));
    const origin = std.fmt.comptimePrint("https://localhost:{d}", .{lab.tls_control});
    const relay = std.fmt.comptimePrint("https://localhost:{d}", .{lab.tls_derp});
    const a = t.allocator;
    var client = Client.init(a, t.io, .{});
    defer client.deinit();
    try client.ca_bundle.addCertsFromFilePathAbsolute(a, t.io, std.Io.Clock.real.now(t.io), lab.tls_ca);
    client.ca_ready = true;
    var profile = try @import("identity.zig").generate(t.io);
    defer profile.wipe();
    const control = try @import("control/client.zig").init(&client, origin, "kephal-tls-test", &profile);
    const reg = try control.register(a, .login);
    defer reg.deinit(a);
    try t.expect(reg == .authorized);
    const ch = try control.poll(a, .initial, 1, &.{});
    defer ch.close();
    const map = try ch.nextMap(a);
    defer a.free(map);
    try t.expect(std.mem.indexOf(u8, map, &profile.nodeText()) != null);
    var derp = try Derp.connect(&client, relay, profile.node, true);
    defer derp.close();
    try derp.ping("testping".*);
    var buf: [4096]u8 = undefined;
    try t.expectEqualStrings("testping", &(try derp.next(&buf)).pong);
}
