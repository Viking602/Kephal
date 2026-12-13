//! Daemon side of the remote-host client (Go app/relay.go clientConnectByID and clientCallRPC):
//! one E2EE tunnel to a saved remote host, and Kephal RPCs forwarded over it on the
//! "kephal.rpc" message channel.
//!
//! Request:  MuxMsg channel "kephal.rpc", contentType "json", id <reqID>,
//!           body {"id", "method", "command_id", "params"}
//! Reply:    MuxMsg channel "kephal.rpc", replyTo <reqID>, body {"id", "result", "error"}
const std = @import("std");
const relay = @import("relay.zig");
const client_mod = @import("client.zig");
const pairing = @import("pairing.zig");
const Allocator = std.mem.Allocator;
const Diag = pairing.Diag;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn nowMs() i64 {
    return std.Io.Clock.awake.now(io()).toMilliseconds();
}

pub const rpc_channel = "kephal.rpc";
pub const rpc_timeout_ms: u64 = 35_000;

/// A Go domain.ID()-style request ID: 26 base32 characters.
pub fn newIdAlloc(a: Allocator) ![]u8 {
    const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";
    var raw: [26]u8 = undefined;
    relay.randomFill(&raw);
    const out = try a.alloc(u8, 26);
    for (out, raw) |*o, r| o.* = alphabet[r & 31];
    return out;
}

pub const ConnectInfo = struct {
    host_name: []u8,
    peer_id: []u8,
    sas: [6]u8,
    rtt_ms: i64,

    pub fn deinit(self: *ConnectInfo, a: Allocator) void {
        a.free(self.host_name);
        a.free(self.peer_id);
    }
};

const Pending = struct {
    done: bool = false,
    result: ?[]u8 = null,
    err: ?[]u8 = null,
};

/// The tunnel of the daemon to one remote host. Thread-safe.
pub const RemoteLink = struct {
    a: Allocator,
    mu: std.Io.Mutex = .init,
    cv: std.Io.Condition = .init,
    client: ?*client_mod.Client = null,
    pending: std.StringHashMapUnmanaged(*Pending) = .empty,

    pub fn init(a: Allocator) RemoteLink {
        return .{ .a = a };
    }

    pub fn deinit(self: *RemoteLink) void {
        self.disconnect();
        self.pending.deinit(self.a);
    }

    /// True while a tunnel is open.
    pub fn isConnected(self: *RemoteLink) bool {
        self.mu.lockUncancelable(io());
        defer self.mu.unlock(io());
        const cl = self.client orelse return false;
        return !cl.isDone();
    }

    /// Closes the current tunnel (Go "Switching host" / "Disconnected").
    pub fn disconnect(self: *RemoteLink) void {
        self.mu.lockUncancelable(io());
        const cl = self.client;
        self.client = null;
        self.mu.unlock(io());
        if (cl) |c| c.deinit();
    }

    /// Connects to the host of cred (closing the previous tunnel) and measures one ping.
    pub fn connect(self: *RemoteLink, cred: relay.PeerCredential, diag: ?*Diag) !ConnectInfo {
        self.disconnect();
        const cl = try client_mod.Client.connect(self.a, cred, .{ .timeout_ms = 20_000, .ctx = self, .on_message = onMessage }, diag);
        errdefer cl.deinit();
        const rtt = cl.ping(8_000, diag) catch 0;
        const host_name = try self.a.dupe(u8, cl.host_name);
        errdefer self.a.free(host_name);
        const info: ConnectInfo = .{ .host_name = host_name, .peer_id = try self.a.dupe(u8, cl.credential.peer_id), .sas = cl.sas, .rtt_ms = rtt };
        self.mu.lockUncancelable(io());
        const old = self.client;
        self.client = cl;
        self.mu.unlock(io());
        if (old) |o| o.deinit();
        return info;
    }

    fn onMessage(ctx: ?*anyopaque, msg: client_mod.Message) void {
        const self: *RemoteLink = @ptrCast(@alignCast(ctx.?));
        if (!std.mem.eql(u8, msg.channel, rpc_channel)) return;
        const parsed = std.json.parseFromSlice(std.json.Value, self.a, msg.data, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const obj = parsed.value.object;
        var key = msg.reply_to;
        if (key.len == 0) key = if (obj.get("id")) |v| (if (v == .string) v.string else "") else "";
        self.mu.lockUncancelable(io());
        defer self.mu.unlock(io());
        const p = self.pending.get(key) orelse return;
        if (p.done) return;
        if (obj.get("error")) |ev| if (ev == .string and ev.string.len > 0) {
            p.err = self.a.dupe(u8, ev.string) catch null;
        };
        if (p.err == null) {
            const result = obj.get("result") orelse std.json.Value.null;
            p.result = std.json.Stringify.valueAlloc(self.a, result, .{}) catch null;
        }
        p.done = true;
        self.cv.broadcast(io());
    }

    /// Forwards one Kephal RPC to the remote host and returns its result JSON (caller frees).
    /// params is raw JSON ("" sends no params). A host error is returned as error.RemoteRpcFailed
    /// with the host's message in diag.
    pub fn rpcAlloc(self: *RemoteLink, a: Allocator, method: []const u8, command_id: []const u8, params: []const u8, timeout_ms: u64, diag: ?*Diag) ![]u8 {
        const req_id = try newIdAlloc(self.a);
        defer self.a.free(req_id);
        var pend: Pending = .{};
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        var js: std.json.Stringify = .{ .writer = &out.writer };
        try js.beginObject();
        try js.objectField("id");
        try js.write(req_id);
        try js.objectField("method");
        try js.write(std.mem.trim(u8, method, " \t\r\n"));
        if (command_id.len > 0) {
            try js.objectField("command_id");
            try js.write(command_id);
        }
        const p = std.mem.trim(u8, params, " \t\r\n");
        if (p.len > 0) {
            try js.objectField("params");
            try js.beginWriteRaw();
            try js.writer.writeAll(p);
            js.endWriteRaw();
        }
        try js.endObject();

        // Hold self.mu while the client pointer is in use: disconnect() takes it before it frees
        // the client. The reader thread delivers replies under the same mutex.
        self.mu.lockUncancelable(io());
        defer self.mu.unlock(io());
        const cl = self.client orelse return pairing.fail(diag, error.RelayClientNotConnected, "not connected to any remote host", .{});
        if (cl.isDone()) return pairing.fail(diag, error.RelayClientNotConnected, "not connected to any remote host", .{});
        try self.pending.put(self.a, req_id, &pend);
        defer {
            _ = self.pending.remove(req_id);
            if (pend.result) |r| self.a.free(r);
            if (pend.err) |e| self.a.free(e);
        }
        cl.sendMessage(rpc_channel, "json", out.written(), req_id, "") catch |e| return pairing.fail(diag, e, "E2EE tunnel is closed", .{});

        const start = nowMs();
        while (!pend.done) {
            const cur = self.client;
            if (cur != cl or cl.isDone()) return pairing.fail(diag, error.RelayConnectionClosed, "relay connection closed", .{});
            if (nowMs() - start >= @as(i64, @intCast(timeout_ms))) return pairing.fail(diag, error.Timeout, "context deadline exceeded", .{});
            self.cv.waitTimeout(io(), &self.mu, .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } }) catch {};
        }
        if (pend.err) |m| return pairing.fail(diag, error.RemoteRpcFailed, "{s}", .{m});
        return a.dupe(u8, pend.result orelse "null");
    }
};

const RpcHost = struct {
    fn onMessage(_: ?*anyopaque, host: *@import("host.zig").Host, peer: @import("host.zig").PeerInfo, msg: @import("host.zig").Message) void {
        const a = std.testing.allocator;
        if (!std.mem.eql(u8, msg.channel, rpc_channel)) return;
        const Env = struct { id: []const u8 = "", method: []const u8 = "", command_id: []const u8 = "" };
        const env = std.json.parseFromSlice(Env, a, msg.data, .{ .ignore_unknown_fields = true }) catch return;
        defer env.deinit();
        const reply = if (std.mem.eql(u8, env.value.method, "ping"))
            std.json.Stringify.valueAlloc(a, .{ .id = env.value.id, .result = .{ .Backend = "kephal", .CommandID = env.value.command_id } }, .{}) catch return
        else
            std.json.Stringify.valueAlloc(a, .{ .id = env.value.id, .@"error" = "method \"shutdown\" is not permitted over relay" }, .{}) catch return;
        defer a.free(reply);
        host.sendMessage(peer.socket_id, rpc_channel, "json", reply, "", msg.id) catch {};
    }
};

test "relay.client.connect and relay.client.rpc forward Kephal RPCs over E2EE" {
    const builtin = @import("builtin");
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const FakeRelay = @import("fake_relay.zig").FakeRelay;
    const host_mod = @import("host.zig");
    const peerstore = @import("peerstore.zig");
    const fake = try FakeRelay.start(a);
    defer fake.stop();
    const url = try fake.urlAlloc(a);
    defer a.free(url);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io(), ".", a);
    defer a.free(dir);
    const store_path = try std.fs.path.join(a, &.{ dir, "host.json" });
    defer a.free(store_path);
    var store = try peerstore.FilePeerStore.init(a, store_path);
    defer store.deinit();
    var diag: Diag = .{};
    const host = try host_mod.Host.init(a, .{ .relay_url = url, .host_name = "Remote Desk", .store = &store, .events = .{ .on_message = RpcHost.onMessage } }, &diag);
    defer host.deinit();
    try host.start(&diag);
    const ident = host.tunnelIdentity().?;
    var cred = try pairing.createPeerCredential(a, host.relayUrl(), ident.routing_token, "Remote Desk", ident.host_fingerprint);
    defer cred.deinit(a);
    try store.savePeer(.{ .peer_id = cred.peer_id, .peer_secret = cred.peer_secret, .mode = @constCast("paired"), .created_at = cred.created_at });

    const rm = try relay.RelayManager.init(a, ":memory:", "{}");
    defer rm.deinit();
    try rm.client_state.hosts.append(a, .{ .id = try a.dupe(u8, "host_1"), .credential = try client_mod.cloneCredential(a, cred) });

    // Without a tunnel the RPC fails.
    try std.testing.expectError(error.RelayClientNotConnected, rm.clientRpcAlloc(a, "{\"method\":\"ping\"}"));

    const st = try rm.clientConnectAlloc(a, "{\"host_id\":\"host_1\"}");
    defer a.free(st);
    try std.testing.expect(std.mem.indexOf(u8, st, "\"connected\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, st, "\"host_name\":\"Remote Desk\"") != null);

    const out = try rm.clientRpcAlloc(a, "{\"method\":\"ping\",\"command_id\":\"c-9\",\"params\":null}");
    defer a.free(out);
    try std.testing.expectEqualStrings("{\"Backend\":\"kephal\",\"CommandID\":\"c-9\"}", out);
    try std.testing.expectError(error.RemoteRpcFailed, rm.clientRpcAlloc(a, "{\"method\":\"shutdown\"}"));
    try std.testing.expectError(error.InvalidParams, rm.clientRpcAlloc(a, "{}"));

    const unknown = try rm.clientConnectAlloc(a, "{\"host_id\":\"nope\"}");
    defer a.free(unknown);
    try std.testing.expect(std.mem.indexOf(u8, unknown, "saved remote host not found") != null);

    const off = try rm.clientDisconnectAlloc(a);
    defer a.free(off);
    try std.testing.expect(std.mem.indexOf(u8, off, "\"connected\":false") != null);
    try std.testing.expectError(error.RelayClientNotConnected, rm.clientRpcAlloc(a, "{\"method\":\"ping\"}"));
}
