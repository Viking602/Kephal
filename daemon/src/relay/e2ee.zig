//! 1-RTT authenticated ECDH handshake of Go `internal/relay/e2ee.go`.
//!
//! Client -> host: e2ee_hello {peerId, clientPub, clientNonce, clientProof}
//! Host -> client: e2ee_hello_ack {hostPub, hostNonce, hostProof, hostName}
//! Client -> host: e2ee_ready {clientFinish}
//! Both sides then hold a relay.E2eeSession with the same keys and SAS.
const std = @import("std");
const relay = @import("relay.zig");
const Allocator = std.mem.Allocator;
const P256 = std.crypto.ecc.P256;
const Sha256 = std.crypto.hash.sha2.Sha256;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// Go error text for the handshake errors of this file.
pub fn errorText(err: anyerror) []const u8 {
    return switch (err) {
        error.UnexpectedServerHello => "unexpected E2EE server hello frame",
        error.InvalidHostPublicKey => "invalid host P-256 public key",
        error.InvalidHostNonce => "invalid host nonce",
        error.InvalidHostProof => "invalid host proof",
        error.HostAuthFailed => "E2EE host authentication failed (possible MITM or wrong secret)",
        error.MalformedClientHello => "malformed E2EE client hello",
        error.UnknownPeer => "unknown or revoked peer",
        error.InvalidClientPublicKey => "invalid client P-256 public key",
        error.InvalidClientNonce => "invalid client nonce",
        error.InvalidClientProof => "invalid client proof",
        error.ClientAuthFailed => "E2EE client authentication failed",
        error.MalformedFinish => "malformed E2EE finish frame",
        error.InvalidClientFinish => "invalid E2EE client finish",
        error.FinishMacMismatch => "E2EE client finish MAC mismatch",
        else => @errorName(err),
    };
}

/// Per-peer pre-shared key (Go `DerivePSK`).
pub fn derivePsk(peer_id: []const u8, peer_secret: []const u8) [32]u8 {
    var info_buf: [512]u8 = undefined;
    const info = std.fmt.bufPrint(&info_buf, "kephal-relay/psk/{s}", .{peer_id}) catch "kephal-relay/psk/";
    var out: [32]u8 = undefined;
    relay.hkdfSha256(&out, peer_secret, "kephal-relay/e2ee-salt/v1", info);
    return out;
}

fn clientHelloMac(psk: [32]u8, peer_id: []const u8, client_pub: []const u8, client_nonce: []const u8) [32]u8 {
    return relay.hmacSha256(&psk, &.{ "client-hello|", peer_id, "|", client_pub, client_nonce });
}

fn transcriptHash(peer_id: []const u8, client_pub: []const u8, client_nonce: []const u8, host_pub: []const u8, host_nonce: []const u8) [32]u8 {
    var h = Sha256.init(.{});
    for ([_][]const u8{ "kephal-e2ee-v1|", peer_id, "|", client_pub, client_nonce, host_pub, host_nonce }) |p| h.update(p);
    return h.finalResult();
}

fn b64(a: Allocator, data: []const u8) ![]u8 {
    return relay.b64UrlEncodeAlloc(a, data);
}

/// ECDH shared secret: the x coordinate of priv * peer (Go crypto/ecdh P-256).
fn ecdh(priv: [32]u8, peer_pub: []const u8) ![32]u8 {
    const pt = try P256.fromSec1(peer_pub);
    const s = try pt.mul(priv, .big);
    return s.affineCoordinates().x.toBytes(.big);
}

/// Decodes a 65-byte uncompressed P-256 key, or null.
fn decodeUncompressed(a: Allocator, text: []const u8) ?[]u8 {
    const raw = relay.b64UrlDecodeAlloc(a, text) catch return null;
    if (raw.len != 65 or raw[0] != 0x04) {
        a.free(raw);
        return null;
    }
    _ = P256.fromSec1(raw) catch {
        a.free(raw);
        return null;
    };
    return raw;
}

const ServerHelloJson = struct {
    v: i64 = 0,
    t: []const u8 = "",
    hostPub: []const u8 = "",
    hostNonce: []const u8 = "",
    hostProof: []const u8 = "",
    hostName: []const u8 = "",
};

/// ServerHello as written by the host; hostName is omitted when empty (Go omitempty).
const ServerHelloOut = struct {
    v: i64,
    t: []const u8,
    hostPub: []const u8,
    hostNonce: []const u8,
    hostProof: []const u8,
    hostName: ?[]const u8 = null,
};

const ClientHelloJson = struct {
    v: i64 = 0,
    t: []const u8 = "",
    peerId: []const u8 = "",
    clientPub: []const u8 = "",
    clientNonce: []const u8 = "",
    clientProof: []const u8 = "",
};

const FinishJson = struct {
    v: i64 = 0,
    t: []const u8 = "",
    clientFinish: []const u8 = "",
};

/// Client side of the handshake (Go `E2EEClientHandshake`).
pub const ClientHandshake = struct {
    peer_id: []const u8,
    psk: [32]u8,
    priv: [32]u8,
    client_pub: [65]u8,
    client_nonce: [32]u8,

    /// peer_id is borrowed and must outlive the handshake. peer_secret is the raw secret.
    pub fn init(peer_id: []const u8, peer_secret: []const u8) !ClientHandshake {
        const priv = P256.scalar.random(io(), .big);
        const pub_pt = try P256.basePoint.mul(priv, .big);
        var nonce: [32]u8 = undefined;
        relay.randomFill(&nonce);
        return .{
            .peer_id = peer_id,
            .psk = derivePsk(peer_id, peer_secret),
            .priv = priv,
            .client_pub = pub_pt.toUncompressedSec1(),
            .client_nonce = nonce,
        };
    }

    pub fn helloJsonAlloc(self: *const ClientHandshake, a: Allocator) ![]u8 {
        const proof = clientHelloMac(self.psk, self.peer_id, &self.client_pub, &self.client_nonce);
        const pub_b64 = try b64(a, &self.client_pub);
        defer a.free(pub_b64);
        const nonce_b64 = try b64(a, &self.client_nonce);
        defer a.free(nonce_b64);
        const proof_b64 = try b64(a, &proof);
        defer a.free(proof_b64);
        return std.json.Stringify.valueAlloc(a, ClientHelloJson{
            .v = 1,
            .t = "e2ee_hello",
            .peerId = self.peer_id,
            .clientPub = pub_b64,
            .clientNonce = nonce_b64,
            .clientProof = proof_b64,
        }, .{});
    }

    pub const Result = struct {
        session: relay.E2eeSession,
        /// e2ee_ready frame to send to the host.
        finish_json: []u8,
        /// hostName of the ServerHello, "" when absent.
        host_name: []u8,

        pub fn deinit(self: *Result, a: Allocator) void {
            a.free(self.finish_json);
            a.free(self.host_name);
        }
    };

    /// Verifies the host's e2ee_hello_ack and returns the session and the finish frame.
    pub fn processServerHello(self: *const ClientHandshake, a: Allocator, ack_json: []const u8) !Result {
        const parsed = std.json.parseFromSlice(ServerHelloJson, a, ack_json, .{ .ignore_unknown_fields = true }) catch return error.UnexpectedServerHello;
        defer parsed.deinit();
        const ack = parsed.value;
        if (ack.v != 1 or !std.mem.eql(u8, ack.t, "e2ee_hello_ack")) return error.UnexpectedServerHello;
        const host_pub = decodeUncompressed(a, ack.hostPub) orelse return error.InvalidHostPublicKey;
        defer a.free(host_pub);
        const host_nonce = relay.b64UrlDecodeAlloc(a, ack.hostNonce) catch return error.InvalidHostNonce;
        defer a.free(host_nonce);
        if (host_nonce.len != 32) return error.InvalidHostNonce;
        const host_proof = relay.b64UrlDecodeAlloc(a, ack.hostProof) catch return error.InvalidHostProof;
        defer a.free(host_proof);
        const secret = ecdh(self.priv, host_pub) catch return error.InvalidHostPublicKey;
        const th = transcriptHash(self.peer_id, &self.client_pub, &self.client_nonce, host_pub, host_nonce);
        const keys = relay.E2eeKeys.derive(secret, self.psk, th);
        const expected = relay.hmacSha256(&keys.host_confirm_key, &.{&th});
        if (!relay.constantTimeEql(&expected, host_proof)) return error.HostAuthFailed;
        const finish_mac = relay.hmacSha256(&keys.client_confirm_key, &.{&th});
        const fin_b64 = try b64(a, &finish_mac);
        defer a.free(fin_b64);
        const finish_json = try std.json.Stringify.valueAlloc(a, FinishJson{ .v = 1, .t = "e2ee_ready", .clientFinish = fin_b64 }, .{});
        errdefer a.free(finish_json);
        return .{
            .session = relay.E2eeSession.init(keys, false),
            .finish_json = finish_json,
            .host_name = try a.dupe(u8, ack.hostName),
        };
    }
};

/// A peer that the host knows, as returned by the lookup callback.
pub const PeerAuth = struct {
    peer_id: []const u8,
    /// Raw (decoded) peer secret.
    peer_secret: []const u8,
    label: []const u8,
};

/// Host side of the handshake (Go `E2EEHostHandshake`).
pub const HostHandshake = struct {
    peer_id: []u8,
    peer_label: []u8,
    session: relay.E2eeSession,
    expected_finish: [32]u8,
    /// e2ee_hello_ack frame to send to the client.
    server_hello_json: []u8,

    pub fn deinit(self: *HostHandshake, a: Allocator) void {
        a.free(self.peer_id);
        a.free(self.peer_label);
        a.free(self.server_hello_json);
    }

    /// Answers a client hello. lookup returns the peer (secret decoded) or null when it is unknown;
    /// the strings of the PeerAuth are copied before respond returns.
    pub fn respond(
        a: Allocator,
        hello_json: []const u8,
        host_name: []const u8,
        lookup_ctx: *anyopaque,
        lookup: *const fn (ctx: *anyopaque, a: Allocator, peer_id: []const u8) anyerror!?PeerAuth,
        free_auth: *const fn (ctx: *anyopaque, a: Allocator, auth: PeerAuth) void,
    ) !HostHandshake {
        const parsed = std.json.parseFromSlice(ClientHelloJson, a, hello_json, .{ .ignore_unknown_fields = true }) catch return error.MalformedClientHello;
        defer parsed.deinit();
        const hello = parsed.value;
        if (hello.v != 1 or !std.mem.eql(u8, hello.t, "e2ee_hello") or hello.peerId.len == 0) return error.MalformedClientHello;
        const peer = (try lookup(lookup_ctx, a, hello.peerId)) orelse return error.UnknownPeer;
        defer free_auth(lookup_ctx, a, peer);
        const psk = derivePsk(peer.peer_id, peer.peer_secret);
        const client_pub = decodeUncompressed(a, hello.clientPub) orelse return error.InvalidClientPublicKey;
        defer a.free(client_pub);
        const client_nonce = relay.b64UrlDecodeAlloc(a, hello.clientNonce) catch return error.InvalidClientNonce;
        defer a.free(client_nonce);
        if (client_nonce.len != 32) return error.InvalidClientNonce;
        const client_proof = relay.b64UrlDecodeAlloc(a, hello.clientProof) catch return error.InvalidClientProof;
        defer a.free(client_proof);
        const expected_proof = clientHelloMac(psk, peer.peer_id, client_pub, client_nonce);
        if (!relay.constantTimeEql(&expected_proof, client_proof)) return error.ClientAuthFailed;

        const priv = P256.scalar.random(io(), .big);
        const host_pub = (try P256.basePoint.mul(priv, .big)).toUncompressedSec1();
        var host_nonce: [32]u8 = undefined;
        relay.randomFill(&host_nonce);
        const secret = ecdh(priv, client_pub) catch return error.InvalidClientPublicKey;
        const th = transcriptHash(peer.peer_id, client_pub, client_nonce, &host_pub, &host_nonce);
        const keys = relay.E2eeKeys.derive(secret, psk, th);
        const host_proof = relay.hmacSha256(&keys.host_confirm_key, &.{&th});

        const pub_b64 = try b64(a, &host_pub);
        defer a.free(pub_b64);
        const nonce_b64 = try b64(a, &host_nonce);
        defer a.free(nonce_b64);
        const proof_b64 = try b64(a, &host_proof);
        defer a.free(proof_b64);
        const ack = try std.json.Stringify.valueAlloc(a, ServerHelloOut{
            .v = 1,
            .t = "e2ee_hello_ack",
            .hostPub = pub_b64,
            .hostNonce = nonce_b64,
            .hostProof = proof_b64,
            .hostName = if (host_name.len > 0) host_name else null,
        }, .{ .emit_null_optional_fields = false });
        errdefer a.free(ack);
        const pid = try a.dupe(u8, peer.peer_id);
        errdefer a.free(pid);
        return .{
            .peer_id = pid,
            .peer_label = try a.dupe(u8, peer.label),
            .session = relay.E2eeSession.init(keys, true),
            .expected_finish = relay.hmacSha256(&keys.client_confirm_key, &.{&th}),
            .server_hello_json = ack,
        };
    }

    /// Checks the client's e2ee_ready frame. On success the session is ready.
    pub fn verifyFinish(self: *const HostHandshake, a: Allocator, finish_json: []const u8) !void {
        const parsed = std.json.parseFromSlice(FinishJson, a, finish_json, .{ .ignore_unknown_fields = true }) catch return error.MalformedFinish;
        defer parsed.deinit();
        if (parsed.value.v != 1 or !std.mem.eql(u8, parsed.value.t, "e2ee_ready")) return error.MalformedFinish;
        const got = relay.b64UrlDecodeAlloc(a, parsed.value.clientFinish) catch return error.InvalidClientFinish;
        defer a.free(got);
        if (!relay.constantTimeEql(&self.expected_finish, got)) return error.FinishMacMismatch;
    }
};

const TestPeers = struct {
    secret: []const u8,

    fn lookup(ctx: *anyopaque, a: Allocator, peer_id: []const u8) anyerror!?PeerAuth {
        const self: *TestPeers = @ptrCast(@alignCast(ctx));
        if (!std.mem.eql(u8, peer_id, "p_1")) return null;
        return .{ .peer_id = try a.dupe(u8, peer_id), .peer_secret = try a.dupe(u8, self.secret), .label = try a.dupe(u8, "Laptop") };
    }

    fn free(_: *anyopaque, a: Allocator, auth: PeerAuth) void {
        a.free(auth.peer_id);
        a.free(auth.peer_secret);
        a.free(auth.label);
    }
};

test "E2EE handshake: both sides agree, a wrong secret and an unknown peer fail" {
    const a = std.testing.allocator;
    var peers: TestPeers = .{ .secret = "0123456789abcdef0123456789abcdef" };

    const ch = try ClientHandshake.init("p_1", peers.secret);
    const hello = try ch.helloJsonAlloc(a);
    defer a.free(hello);
    try std.testing.expect(std.mem.indexOf(u8, hello, "\"t\":\"e2ee_hello\"") != null);
    var hh = try HostHandshake.respond(a, hello, "Desk", &peers, TestPeers.lookup, TestPeers.free);
    defer hh.deinit(a);
    try std.testing.expectEqualStrings("Laptop", hh.peer_label);
    var res = try ch.processServerHello(a, hh.server_hello_json);
    defer res.deinit(a);
    try std.testing.expectEqualStrings("Desk", res.host_name);
    try hh.verifyFinish(a, res.finish_json);
    try std.testing.expectEqualSlices(u8, &hh.session.sas, &res.session.sas);

    var cs = res.session;
    var hs = hh.session;
    const rec = try cs.sealAlloc(a, "hello host");
    defer a.free(rec);
    const pt = try hs.openAlloc(a, rec);
    defer a.free(pt);
    try std.testing.expectEqualStrings("hello host", pt);

    // A client with the wrong secret fails the host's proof check.
    const bad = try ClientHandshake.init("p_1", "ffffffffffffffffffffffffffffffff");
    const bad_hello = try bad.helloJsonAlloc(a);
    defer a.free(bad_hello);
    try std.testing.expectError(error.ClientAuthFailed, HostHandshake.respond(a, bad_hello, "Desk", &peers, TestPeers.lookup, TestPeers.free));
    try std.testing.expectEqualStrings("E2EE client authentication failed", errorText(error.ClientAuthFailed));

    const unknown = try ClientHandshake.init("p_2", peers.secret);
    const unknown_hello = try unknown.helloJsonAlloc(a);
    defer a.free(unknown_hello);
    try std.testing.expectError(error.UnknownPeer, HostHandshake.respond(a, unknown_hello, "Desk", &peers, TestPeers.lookup, TestPeers.free));

    // A tampered finish MAC is rejected.
    try std.testing.expectError(error.FinishMacMismatch, hh.verifyFinish(a, "{\"v\":1,\"t\":\"e2ee_ready\",\"clientFinish\":\"AAAA\"}"));
    try std.testing.expectError(error.UnexpectedServerHello, ch.processServerHello(a, "{\"v\":2}"));
}
