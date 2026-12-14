//! End-to-end test of the Zig relay host and client through the in-process fake relay:
//! pair with a code, connect with the saved credential, ping, proxy HTTP to a local target,
//! reject an unknown peer, and serve the local proxy of `relay connect --listen`.
const std = @import("std");
const builtin = @import("builtin");
const relay = @import("relay.zig");
const host_mod = @import("host.zig");
const client_mod = @import("client.zig");
const pairing = @import("pairing.zig");
const peerstore = @import("peerstore.zig");
const http1 = @import("http1.zig");
const FakeRelay = @import("fake_relay.zig").FakeRelay;
const http = @import("../net/http.zig");
const Allocator = std.mem.Allocator;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// Echo target: "<METHOD> <path> <body>" with Content-Length, plus an X-Echo header.
pub const EchoTarget = struct {
    a: Allocator,
    server: std.Io.net.Server,
    port: u16,
    stopping: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    pub fn start(a: Allocator) !*EchoTarget {
        const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        const server = try addr.listen(io(), .{ .reuse_address = true });
        const self = try a.create(EchoTarget);
        self.* = .{ .a = a, .server = server, .port = server.socket.address.getPort() };
        self.thread = try std.Thread.spawn(.{}, loop, .{self});
        return self;
    }

    pub fn stop(self: *EchoTarget) void {
        self.stopping.store(true, .release);
        const wake: std.Io.net.IpAddress = .{ .ip4 = .loopback(self.port) };
        if (wake.connect(io(), .{ .mode = .stream })) |s| s.close(io()) else |_| {}
        if (self.thread) |t| t.join();
        self.server.deinit(io());
        self.a.destroy(self);
    }

    fn loop(self: *EchoTarget) void {
        while (!self.stopping.load(.acquire)) {
            const stream = self.server.accept(io()) catch continue;
            if (self.stopping.load(.acquire)) {
                stream.close(io());
                return;
            }
            self.handle(stream) catch {};
        }
    }

    fn handle(self: *EchoTarget, stream: std.Io.net.Stream) !void {
        const a = self.a;
        const conn = try http1.Conn.fromStream(a, stream);
        defer conn.close(a);
        var head = try http1.readHead(a, conn.r());
        defer head.deinit(a);
        var parts = std.mem.splitScalar(u8, head.start, ' ');
        const method = parts.next() orelse return;
        const target = parts.next() orelse return;
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(a);
        var br = http1.BodyReader.init(try http1.requestBodyKind(&head.headers));
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = try br.next(conn.r(), &buf);
            if (n == 0) break;
            try body.appendSlice(a, buf[0..n]);
        }
        const reply = try std.fmt.allocPrint(a, "{s} {s} {s}", .{ method, target, body.items });
        defer a.free(reply);
        const status: u16 = if (std.mem.startsWith(u8, target, "/missing")) 404 else 200;
        const w = conn.w();
        try w.print("HTTP/1.1 {d} {s}\r\nContent-Type: text/plain\r\nX-Echo: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ status, http1.statusText(status), head.headers.get("x-test") orelse "-", reply.len, reply });
        try w.flush();
    }
};

const Events = struct {
    mu: std.Io.Mutex = .init,
    connected: u32 = 0,
    disconnected: u32 = 0,
    last_label: [64]u8 = undefined,
    last_label_len: usize = 0,

    fn onConnected(ctx: ?*anyopaque, peer: host_mod.PeerInfo) void {
        const self: *Events = @ptrCast(@alignCast(ctx.?));
        self.mu.lockUncancelable(io());
        defer self.mu.unlock(io());
        self.connected += 1;
        const n = @min(peer.label.len, self.last_label.len);
        @memcpy(self.last_label[0..n], peer.label[0..n]);
        self.last_label_len = n;
    }

    fn onDisconnected(ctx: ?*anyopaque, _: host_mod.PeerInfo) void {
        const self: *Events = @ptrCast(@alignCast(ctx.?));
        self.mu.lockUncancelable(io());
        defer self.mu.unlock(io());
        self.disconnected += 1;
    }

    fn count(self: *Events, which: enum { connected, disconnected }) u32 {
        self.mu.lockUncancelable(io());
        defer self.mu.unlock(io());
        return if (which == .connected) self.connected else self.disconnected;
    }
};

fn readAll(a: Allocator, call: *client_mod.HttpCall) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    while (true) switch (call.readBody(10_000)) {
        .data => |d| {
            defer a.free(d);
            try out.appendSlice(a, d);
        },
        .eof => break,
        .failed => return error.BodyFailed,
        .timeout => return error.Timeout,
    };
    return out.toOwnedSlice(a);
}

fn waitFor(comptime f: anytype, args: anytype, timeout_ms: i64) bool {
    const start = std.Io.Clock.awake.now(io()).toMilliseconds();
    while (std.Io.Clock.awake.now(io()).toMilliseconds() - start < timeout_ms) {
        if (@call(.auto, f, args)) return true;
        std.Io.sleep(io(), .fromMilliseconds(20), .awake) catch {};
    }
    return false;
}

fn connectedAtLeast(ev: *Events, n: u32) bool {
    return ev.count(.connected) >= n;
}

fn disconnectedAtLeast(ev: *Events, n: u32) bool {
    return ev.count(.disconnected) >= n;
}

test "relay wire: pair, connect, ping and proxy HTTP through a fake relay" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const fake = try FakeRelay.start(a);
    defer fake.stop();
    const target = try EchoTarget.start(a);
    defer target.stop();
    const relay_url = try fake.urlAlloc(a);
    defer a.free(relay_url);
    const target_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{target.port});
    defer a.free(target_url);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io(), ".", a);
    defer a.free(dir);
    const store_path = try std.fs.path.join(a, &.{ dir, "relay", "host.json" });
    defer a.free(store_path);
    var store = try peerstore.FilePeerStore.init(a, store_path);
    defer store.deinit();

    var ev: Events = .{};
    var diag: pairing.Diag = .{};
    const host = try host_mod.Host.init(a, .{
        .relay_url = relay_url,
        .host_name = "Desk",
        .target_http_url = target_url,
        .store = &store,
        .events = .{ .ctx = &ev, .on_peer_connected = Events.onConnected, .on_peer_disconnected = Events.onDisconnected },
    }, &diag);
    defer host.deinit();
    host.start(&diag) catch |e| {
        std.debug.print("host start: {s}\n", .{diag.text()});
        return e;
    };
    try std.testing.expectEqual(host_mod.Status.connected, host.getStatus());
    try std.testing.expectEqual(@as(u32, 1), fake.registrations.load(.acquire));
    const ident = host.tunnelIdentity().?;
    try std.testing.expectEqual(@as(usize, 16), ident.host_fingerprint.len);

    // 1. Pair with the short code.
    const session = host.createPairingSession(60, "", null, &diag) catch |e| {
        std.debug.print("pairing session: {s}\n", .{diag.text()});
        return e;
    };
    defer session.deinit();
    try std.testing.expect(std.mem.startsWith(u8, session.qr_uri, "kephal-relay://pair?c="));
    var paired = pairing.pairWithCode(a, relay_url, session.pairing_code, "Test Phone", 10_000, &diag) catch |e| {
        std.debug.print("pair: {s}\n", .{diag.text()});
        return e;
    };
    defer paired.deinit(a);
    const outcome = session.wait(10_000);
    try std.testing.expect(outcome == .paired);
    try std.testing.expectEqualSlices(u8, &paired.sas, &outcome.paired.sas);
    try std.testing.expectEqualStrings("Test Phone", outcome.paired.peer.label);
    try std.testing.expectEqualStrings(outcome.paired.credential.peer_id, paired.credential.peer_id);
    try std.testing.expectEqualStrings("Desk", paired.credential.host_name);
    try std.testing.expectEqualStrings(ident.routing_token, paired.credential.routing_token);
    // The host saved the peer in the store file.
    var saved = (try store.getPeer(a, paired.credential.peer_id)).?;
    defer saved.deinit(a);
    try std.testing.expectEqualStrings(paired.credential.peer_secret, saved.peer_secret);

    // A wrong code never meets the host slot.
    try std.testing.expectError(error.PairingRejected, pairing.pairWithCode(a, relay_url, "ZZZZ-ZZZZ", "", 5_000, &diag));
    try std.testing.expectEqualStrings("NOT_FOUND: slot not found", diag.text());

    // 2. Connect with the saved credential and ping.
    const cl = client_mod.Client.connect(a, paired.credential, .{ .timeout_ms = 10_000 }, &diag) catch |e| {
        std.debug.print("connect: {s}\n", .{diag.text()});
        return e;
    };
    defer cl.deinit();
    try std.testing.expectEqualStrings("Desk", cl.host_name);
    try std.testing.expect(waitFor(connectedAtLeast, .{ &ev, 1 }, 5_000));
    try std.testing.expectEqualStrings("Test Phone", ev.last_label[0..ev.last_label_len]);
    try std.testing.expectEqual(@as(usize, 1), host.connectedCount());
    const rtt = try cl.ping(5_000, &diag);
    try std.testing.expect(rtt >= 0);

    // 3. HTTP through E2EE to the target: POST with a streamed body, then a 404.
    {
        var hdrs: http1.Headers = .{};
        defer hdrs.deinit(a);
        try hdrs.add(a, "X-Test", "yes");
        const call = try cl.startHttp("post", "/echo?x=1", &hdrs, true, &diag);
        defer call.deinit();
        try call.writeBody("hello ");
        try call.writeBody("world");
        try call.endBody();
        try call.waitHead(10_000, &diag);
        try std.testing.expectEqual(@as(u16, 200), call.status);
        try std.testing.expectEqualStrings("yes", call.headers.get("x-echo").?);
        const body = try readAll(a, call);
        defer a.free(body);
        try std.testing.expectEqualStrings("POST /echo?x=1 hello world", body);
    }
    {
        const empty: http1.Headers = .{};
        const call = try cl.startHttp("GET", "/missing", &empty, false, &diag);
        defer call.deinit();
        try call.waitHead(10_000, &diag);
        try std.testing.expectEqual(@as(u16, 404), call.status);
        const body = try readAll(a, call);
        defer a.free(body);
        try std.testing.expectEqualStrings("GET /missing ", body);
    }

    // 4. The local proxy of relay connect --listen.
    {
        const proxy = try client_mod.LocalProxy.start(a, cl, "127.0.0.1:0", &diag);
        defer proxy.stop();
        const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/via-proxy?q=2", .{proxy.port()});
        defer a.free(url);
        const resp = try http.fetch(a, .{ .method = "POST", .url = url, .body = "abc", .headers = &.{.{ .name = "X-Test", .value = "p" }}, .timeout_ms = 10_000 });
        defer resp.deinit(a);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expectEqualStrings("POST /via-proxy?q=2 abc", resp.body);
        try std.testing.expect(std.mem.indexOf(u8, resp.headers, "X-Echo: p") != null);
    }

    // 5. An unknown peer is refused with the Go error text.
    {
        var bad = try client_mod.cloneCredential(a, paired.credential);
        defer bad.deinit(a);
        a.free(bad.peer_id);
        bad.peer_id = try a.dupe(u8, "p_unknown");
        try std.testing.expectError(error.Rejected, client_mod.Client.connect(a, bad, .{ .timeout_ms = 10_000 }, &diag));
        try std.testing.expectEqualStrings("E2EE_ERROR: unknown or revoked peer", diag.text());
    }

    // 6. Closing the client ends the peer session on the host.
    cl.close(1000, "Done");
    try std.testing.expect(waitFor(disconnectedAtLeast, .{ &ev, 1 }, 5_000));
}

test "relay wire: a host without target answers 501 and stream opens fail" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const fake = try FakeRelay.start(a);
    defer fake.stop();
    const relay_url = try fake.urlAlloc(a);
    defer a.free(relay_url);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io(), ".", a);
    defer a.free(dir);
    const store_path = try std.fs.path.join(a, &.{ dir, "host.json" });
    defer a.free(store_path);
    var store = try peerstore.FilePeerStore.init(a, store_path);
    defer store.deinit();
    var diag: pairing.Diag = .{};
    const host = try host_mod.Host.init(a, .{ .relay_url = relay_url, .host_name = "NoTarget", .store = &store }, &diag);
    defer host.deinit();
    try host.start(&diag);

    // Add a peer directly, as a direct invite would.
    const ident = host.tunnelIdentity().?;
    var cred = try pairing.createPeerCredential(a, host.relayUrl(), ident.routing_token, "NoTarget", ident.host_fingerprint);
    defer cred.deinit(a);
    try store.savePeer(.{ .peer_id = cred.peer_id, .peer_secret = cred.peer_secret, .mode = @constCast("paired"), .created_at = cred.created_at });

    const cl = try client_mod.Client.connect(a, cred, .{ .timeout_ms = 10_000 }, &diag);
    defer cl.deinit();
    const empty: http1.Headers = .{};
    const call = try cl.startHttp("GET", "/", &empty, false, &diag);
    defer call.deinit();
    try call.waitHead(10_000, &diag);
    try std.testing.expectEqual(@as(u16, 501), call.status);
    try std.testing.expectEqualStrings("application/json", call.headers.get("content-type").?);
    const body = try readAll(a, call);
    defer a.free(body);
    try std.testing.expectEqualStrings("{\"error\":\"No HTTP target or handler configured on Host\"}", body);

    // A revoked peer cannot connect again.
    try std.testing.expect(try store.deletePeer(cred.peer_id));
    try std.testing.expectError(error.Rejected, client_mod.Client.connect(a, cred, .{ .timeout_ms = 10_000 }, &diag));
}
