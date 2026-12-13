//! E2EE Remote Relay primitives, wire-compatible with Go `internal/relay` (and `kephal-relay`):
//! - RFC 9382 SPAKE2 over NIST P-256 (Go spake2.go: transcript, confirmation MACs, SAS)
//! - Directional AES-256-GCM E2EE records + HKDF-SHA256 session keys (Go e2ee.go, `E2EERecordVersion = 1`)
//! - RFC 6455 WebSocket frame encoder/decoder (text/binary/ping/pong/close + client mask)
//! - QR pairing URI & SVG via vendored `qrcodegen.c`
//! The wire host, client, mux, pairing and peer store live in host.zig, client.zig, mux.zig,
//! pairing.zig, e2ee.zig and peerstore.zig next to this file.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
const c_libs = @import("../c_libs.zig");
const http = @import("../net/http.zig");
const remote = @import("remote_client.zig");
const client_mod = @import("client.zig");
const pairing_mod = @import("pairing.zig");
const Allocator = std.mem.Allocator;

const P256 = std.crypto.ecc.P256;
const Sha256 = std.crypto.hash.sha2.Sha256;
const HkdfSha256 = std.crypto.kdf.hkdf.HkdfSha256;
const Aes256Gcm = std.crypto.aead.aes_gcm.Aes256Gcm;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

// RFC 9382 official SPAKE2 P-256 generator points M and N (compressed SEC1)
const spake2_m_sec1 = [33]u8{
    0x02, 0x88, 0x6e, 0x2f, 0x97, 0xac, 0xe4, 0x6e, 0x55, 0xba, 0x9d, 0xd7, 0x24, 0x25, 0x79, 0xf2,
    0x99, 0x3b, 0x64, 0xe1, 0x6e, 0xf3, 0xdc, 0xab, 0x95, 0xaf, 0xd4, 0x97, 0x33, 0x3d, 0x8f, 0xa1, 0x2f,
};
const spake2_n_sec1 = [33]u8{
    0x03, 0xd8, 0xbb, 0xd6, 0xc6, 0x39, 0xc6, 0x29, 0x37, 0xb0, 0x4d, 0x99, 0x7f, 0x38, 0xc3, 0x77,
    0x07, 0x19, 0xc6, 0x29, 0xd7, 0x01, 0x4d, 0x49, 0xa2, 0x4b, 0x4f, 0x98, 0xba, 0xa1, 0x29, 0x2b, 0x49,
};

pub const Spake2Side = enum { client, host };

/// Context and identity strings of Go `relay.NewSpake2Session`.
pub const spake2_context = "kephal-relay-pair-v1";
pub const spake2_id_host = "kephal-host";
pub const spake2_id_client = "kephal-client";

/// Order n of the P-256 group.
const p256_order: u384 = 0xffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551;

/// Maps 48 uniform bytes to a scalar in [1, n-1], like Go `(x mod (n-1)) + 1`.
fn scalarFrom48(raw: [48]u8) [32]u8 {
    const x = std.mem.readInt(u384, &raw, .big);
    const s: u256 = @intCast(x % (p256_order - 1) + 1);
    var out: [32]u8 = undefined;
    std.mem.writeInt(u256, &out, s, .big);
    return out;
}

/// HKDF-SHA256 with the argument order of Go `hkdfSHA256(ikm, salt, info, len(out))`.
pub fn hkdfSha256(out: []u8, ikm: []const u8, salt: []const u8, info: []const u8) void {
    const prk = HkdfSha256.extract(salt, ikm);
    HkdfSha256.expand(out, info, prk);
}

/// HMAC-SHA256 over the concatenation of parts.
pub fn hmacSha256(key: []const u8, parts: []const []const u8) [32]u8 {
    var mac = HmacSha256.init(key);
    for (parts) |p| mac.update(p);
    var out: [32]u8 = undefined;
    mac.final(&out);
    return out;
}

/// Constant-time comparison of two byte strings (false when the lengths differ).
pub fn constantTimeEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var acc: u8 = 0;
    for (a, b) |x, y| acc |= x ^ y;
    return acc == 0;
}

/// 6-digit Short Authentication String of a transcript hash (Go `DeriveSASCode`).
pub fn deriveSasCode(hash: []const u8) [6]u8 {
    var out: [6]u8 = "000000".*;
    if (hash.len < 4) return out;
    const num = std.mem.readInt(u32, hash[0..4], .big) % 1_000_000;
    _ = std.fmt.bufPrint(&out, "{d:0>6}", .{num}) catch unreachable;
    return out;
}

pub const Spake2Result = struct {
    session_key: [32]u8,
    host_confirm: [32]u8,
    client_confirm: [32]u8,
    sas: [6]u8,
};

/// RFC 9382 SPAKE2 over P-256, wire-compatible with Go `relay.Spake2Session`.
/// The host is side A (mask M), the client is side B (mask N).
pub const Spake2 = struct {
    side: Spake2Side,
    scalar: [32]u8,
    w: [32]u8,
    pub_share: [33]u8,

    pub fn init(side: Spake2Side, password: []const u8) !Spake2 {
        var okm: [48]u8 = undefined;
        hkdfSha256(&okm, password, "kephal-relay/spake2-w/v1", spake2_context);
        const w = scalarFrom48(okm);
        var raw: [48]u8 = undefined;
        randomFill(&raw);
        const scalar = scalarFrom48(raw);
        const mask = try P256.fromSec1(if (side == .host) &spake2_m_sec1 else &spake2_n_sec1);
        const share = (try P256.basePoint.mul(scalar, .big)).add(try mask.mul(w, .big));
        share.rejectIdentity() catch return error.DegenerateShare;
        return .{ .side = side, .scalar = scalar, .w = w, .pub_share = share.toCompressedSec1() };
    }

    /// Completes the exchange with the peer's 33-byte compressed share.
    pub fn finish(self: Spake2, peer_share: []const u8) !Spake2Result {
        if (peer_share.len != 33 or (peer_share[0] != 0x02 and peer_share[0] != 0x03)) return error.InvalidPeerShare;
        const peer_pt = P256.fromSec1(peer_share) catch return error.InvalidPeerShare;
        const peer_mask = try P256.fromSec1(if (self.side == .host) &spake2_n_sec1 else &spake2_m_sec1);
        const unmasked = peer_pt.sub(try peer_mask.mul(self.w, .big));
        unmasked.rejectIdentity() catch return error.InvalidPeerShare;
        const shared_pt = unmasked.mul(self.scalar, .big) catch return error.InvalidSharedPoint;
        const k = shared_pt.toCompressedSec1();
        const own = self.pub_share;
        const p_a: []const u8 = if (self.side == .host) &own else peer_share;
        const p_b: []const u8 = if (self.side == .host) peer_share else &own;
        var h = Sha256.init(.{});
        for ([_][]const u8{ spake2_id_host, spake2_id_client, p_a, p_b, &k, &self.w }) |part| {
            var len_le: [8]u8 = undefined;
            std.mem.writeInt(u64, &len_le, part.len, .little);
            h.update(&len_le);
            h.update(part);
        }
        const tt = h.finalResult();
        var km: [96]u8 = undefined;
        hkdfSha256(&km, &tt, "kephal-relay/spake2-keys/v1", "session-and-confirmation");
        var r: Spake2Result = undefined;
        @memcpy(&r.session_key, km[0..32]);
        r.host_confirm = hmacSha256(km[32..64], &.{ "host-confirm:", &tt });
        r.client_confirm = hmacSha256(km[64..96], &.{ "client-confirm:", &tt });
        r.sas = deriveSasCode(&tt);
        return r;
    }
};

// -- Directional AES-256-GCM E2EE Record Session -----------------------------
pub const e2ee_record_version: u8 = 1;
pub const dir_c2h: u8 = 1;
pub const dir_h2c: u8 = 2;

/// Keys of one authenticated E2EE session (Go `deriveSessionKeys`).
pub const E2eeKeys = struct {
    c2h_key: [32]u8,
    c2h_iv: [12]u8,
    h2c_key: [32]u8,
    h2c_iv: [12]u8,
    host_confirm_key: [32]u8,
    client_confirm_key: [32]u8,
    sas: [6]u8,

    pub fn derive(ecdh_secret: [32]u8, psk: [32]u8, th: [32]u8) E2eeKeys {
        var ikm: [64]u8 = undefined;
        @memcpy(ikm[0..32], &ecdh_secret);
        @memcpy(ikm[32..64], &psk);
        var master: [32]u8 = undefined;
        hkdfSha256(&master, &ikm, &th, "kephal-relay/session-master/v1");
        var ex: [152]u8 = undefined;
        hkdfSha256(&ex, &master, &th, "kephal-relay/session-keys/v1");
        return .{
            .c2h_key = ex[0..32].*,
            .c2h_iv = ex[32..44].*,
            .h2c_key = ex[44..76].*,
            .h2c_iv = ex[76..88].*,
            .host_confirm_key = ex[88..120].*,
            .client_confirm_key = ex[120..152].*,
            .sas = deriveSasCode(&th),
        };
    }
};

/// Bidirectional AES-256-GCM record cipher with strict sequence numbers (Go `E2EESession`).
/// Record: `[ver:1][seq:8 BE][ciphertext][tag:16]`, AAD `[ver][dir][seq:8 BE]`,
/// nonce = IV base XOR seq in its last 8 bytes. Callers serialize seal and open.
pub const E2eeSession = struct {
    send_key: [32]u8,
    send_iv: [12]u8,
    send_dir: u8,
    send_seq: u64 = 0,
    recv_key: [32]u8,
    recv_iv: [12]u8,
    recv_dir: u8,
    recv_seq: u64 = 0,
    sas: [6]u8,

    pub fn init(keys: E2eeKeys, is_host: bool) E2eeSession {
        return if (is_host)
            .{ .send_key = keys.h2c_key, .send_iv = keys.h2c_iv, .send_dir = dir_h2c, .recv_key = keys.c2h_key, .recv_iv = keys.c2h_iv, .recv_dir = dir_c2h, .sas = keys.sas }
        else
            .{ .send_key = keys.c2h_key, .send_iv = keys.c2h_iv, .send_dir = dir_c2h, .recv_key = keys.h2c_key, .recv_iv = keys.h2c_iv, .recv_dir = dir_h2c, .sas = keys.sas };
    }

    fn makeNonce(iv: [12]u8, seq: u64) [12]u8 {
        var n = iv;
        var sb: [8]u8 = undefined;
        std.mem.writeInt(u64, &sb, seq, .big);
        for (0..8) |i| n[4 + i] ^= sb[i];
        return n;
    }

    fn makeAad(dir: u8, seq: u64) [10]u8 {
        var ad: [10]u8 = undefined;
        ad[0] = e2ee_record_version;
        ad[1] = dir;
        std.mem.writeInt(u64, ad[2..10], seq, .big);
        return ad;
    }

    pub fn sealAlloc(self: *E2eeSession, a: Allocator, plaintext: []const u8) ![]u8 {
        const seq = self.send_seq;
        const out = try a.alloc(u8, 9 + plaintext.len + Aes256Gcm.tag_length);
        out[0] = e2ee_record_version;
        std.mem.writeInt(u64, out[1..9], seq, .big);
        const ad = makeAad(self.send_dir, seq);
        var tag: [Aes256Gcm.tag_length]u8 = undefined;
        Aes256Gcm.encrypt(out[9..][0..plaintext.len], &tag, plaintext, &ad, makeNonce(self.send_iv, seq), self.send_key);
        @memcpy(out[9 + plaintext.len ..], &tag);
        self.send_seq += 1;
        return out;
    }

    pub fn openAlloc(self: *E2eeSession, a: Allocator, record: []const u8) ![]u8 {
        if (record.len < 9 + Aes256Gcm.tag_length) return error.TruncatedRecord;
        if (record[0] != e2ee_record_version) return error.InvalidRecordHeader;
        const seq = std.mem.readInt(u64, record[1..9], .big);
        if (seq != self.recv_seq) return error.ReplayDetected;
        const ct_len = record.len - 9 - Aes256Gcm.tag_length;
        const pt = try a.alloc(u8, ct_len);
        errdefer a.free(pt);
        const ad = makeAad(self.recv_dir, seq);
        try Aes256Gcm.decrypt(pt, record[9..][0..ct_len], record[9 + ct_len ..][0..Aes256Gcm.tag_length].*, &ad, makeNonce(self.recv_iv, seq), self.recv_key);
        self.recv_seq += 1;
        return pt;
    }
};

/// AES-256-GCM seal returning ciphertext||tag (Go `aesGCMEncrypt`).
pub fn aesGcmSealAlloc(a: Allocator, key: [32]u8, nonce: [12]u8, plaintext: []const u8, ad: []const u8) ![]u8 {
    const out = try a.alloc(u8, plaintext.len + Aes256Gcm.tag_length);
    var tag: [Aes256Gcm.tag_length]u8 = undefined;
    Aes256Gcm.encrypt(out[0..plaintext.len], &tag, plaintext, ad, nonce, key);
    @memcpy(out[plaintext.len..], &tag);
    return out;
}

/// AES-256-GCM open of ciphertext||tag (Go `aesGCMDecrypt`).
pub fn aesGcmOpenAlloc(a: Allocator, key: [32]u8, nonce: [12]u8, sealed: []const u8, ad: []const u8) ![]u8 {
    if (sealed.len < Aes256Gcm.tag_length) return error.TruncatedRecord;
    const ct_len = sealed.len - Aes256Gcm.tag_length;
    const out = try a.alloc(u8, ct_len);
    errdefer a.free(out);
    try Aes256Gcm.decrypt(out, sealed[0..ct_len], sealed[ct_len..][0..Aes256Gcm.tag_length].*, ad, nonce, key);
    return out;
}

// ── RFC 6455 WebSocket Frame Encoder / Decoder ───────────────────────────────

pub const WsOpcode = enum(u4) {
    cont = 0x0,
    text = 0x1,
    binary = 0x2,
    close = 0x8,
    ping = 0x9,
    pong = 0xA,
};

pub fn encodeWsFrameAlloc(a: Allocator, opcode: WsOpcode, payload: []const u8, mask_key: ?[4]u8) ![]u8 {
    const ext_len: usize = if (payload.len < 126) 0 else if (payload.len <= 65535) 2 else 8;
    const mask_len: usize = if (mask_key != null) 4 else 0;
    const out = try a.alloc(u8, 2 + ext_len + mask_len + payload.len);
    out[0] = 0x80 | @as(u8, @intFromEnum(opcode));
    const mbit: u8 = if (mask_key != null) 0x80 else 0;
    var pos: usize = 2;
    if (payload.len < 126) {
        out[1] = mbit | @as(u8, @intCast(payload.len));
    } else if (payload.len <= 65535) {
        out[1] = mbit | 126;
        std.mem.writeInt(u16, out[2..4], @intCast(payload.len), .big);
        pos = 4;
    } else {
        out[1] = mbit | 127;
        std.mem.writeInt(u64, out[2..10], @intCast(payload.len), .big);
        pos = 10;
    }
    if (mask_key) |mk| {
        @memcpy(out[pos..][0..4], &mk);
        pos += 4;
        for (payload, 0..) |b, i| out[pos + i] = b ^ mk[i & 3];
    } else {
        @memcpy(out[pos..][0..payload.len], payload);
    }
    return out;
}

pub const WsFrame = struct {
    opcode: WsOpcode,
    payload: []u8,
    consumed: usize,

    pub fn deinit(self: WsFrame, a: Allocator) void {
        a.free(self.payload);
    }
};

pub fn decodeWsFrameAlloc(a: Allocator, buf: []const u8) !WsFrame {
    if (buf.len < 2) return error.TruncatedFrame;
    const opcode = std.enums.fromInt(WsOpcode, @as(u4, @truncate(buf[0] & 0x0F))) orelse return error.InvalidOpcode;
    const masked = (buf[1] & 0x80) != 0;
    var len: u64 = buf[1] & 0x7F;
    var pos: usize = 2;
    if (len == 126) {
        if (buf.len < 4) return error.TruncatedFrame;
        len = std.mem.readInt(u16, buf[2..4], .big);
        pos = 4;
    } else if (len == 127) {
        if (buf.len < 10) return error.TruncatedFrame;
        len = std.mem.readInt(u64, buf[2..10], .big);
        pos = 10;
    }
    var mask: [4]u8 = .{ 0, 0, 0, 0 };
    if (masked) {
        if (buf.len < pos + 4) return error.TruncatedFrame;
        @memcpy(&mask, buf[pos..][0..4]);
        pos += 4;
    }
    const plen: usize = @intCast(len);
    if (buf.len < pos + plen) return error.TruncatedFrame;
    const out = try a.alloc(u8, plen);
    for (buf[pos..][0..plen], 0..) |b, i| {
        out[i] = if (masked) (b ^ mask[i & 3]) else b;
    }
    return .{ .opcode = opcode, .payload = out, .consumed = pos + plen };
}

/// Build `kephal-relay://pair?v=1&r=...&c=...&n=...` and render its standalone QR SVG.
pub fn buildPairQrSvgAlloc(a: Allocator, relay_url: []const u8, code: []const u8, host_name: []const u8) ![]u8 {
    const uri = try std.fmt.allocPrint(a, "kephal-relay://pair?v=1&r={s}&c={s}&n={s}", .{ relay_url, code, host_name });
    defer a.free(uri);
    return c_libs.qr.renderSvgAlloc(a, uri, 2);
}

// ── Relay Host Identity, Persistence, Outbound WS Tunnel & Manager ──────────

pub const relay_version = "0.1.0";
pub const relay_protocol: i64 = 3;
const crockford_alphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";

pub const RelayConfig = struct {
    enabled: bool = false,
    relay_url: []u8 = &.{},
    host_name: []u8 = &.{},
    registration_key: []u8 = &.{},

    pub fn deinit(self: *RelayConfig, a: Allocator) void {
        if (self.relay_url.len > 0) a.free(self.relay_url);
        if (self.host_name.len > 0) a.free(self.host_name);
        if (self.registration_key.len > 0) a.free(self.registration_key);
        self.* = .{};
    }

    pub fn clone(self: RelayConfig, a: Allocator) !RelayConfig {
        return .{
            .enabled = self.enabled,
            .relay_url = if (self.relay_url.len > 0) try a.dupe(u8, self.relay_url) else &.{},
            .host_name = if (self.host_name.len > 0) try a.dupe(u8, self.host_name) else &.{},
            .registration_key = if (self.registration_key.len > 0) try a.dupe(u8, self.registration_key) else &.{},
        };
    }
};

pub const HostTunnelIdentity = struct {
    version: i64 = 1,
    host_tunnel_secret: []u8 = &.{},
    routing_token: []u8 = &.{},
    token_hash: []u8 = &.{},
    host_fingerprint: []u8 = &.{},

    pub fn deinit(self: *HostTunnelIdentity, a: Allocator) void {
        if (self.host_tunnel_secret.len > 0) a.free(self.host_tunnel_secret);
        if (self.routing_token.len > 0) a.free(self.routing_token);
        if (self.token_hash.len > 0) a.free(self.token_hash);
        if (self.host_fingerprint.len > 0) a.free(self.host_fingerprint);
        self.* = .{};
    }

    pub fn clone(self: HostTunnelIdentity, a: Allocator) !HostTunnelIdentity {
        return .{
            .version = self.version,
            .host_tunnel_secret = if (self.host_tunnel_secret.len > 0) try a.dupe(u8, self.host_tunnel_secret) else &.{},
            .routing_token = if (self.routing_token.len > 0) try a.dupe(u8, self.routing_token) else &.{},
            .token_hash = if (self.token_hash.len > 0) try a.dupe(u8, self.token_hash) else &.{},
            .host_fingerprint = if (self.host_fingerprint.len > 0) try a.dupe(u8, self.host_fingerprint) else &.{},
        };
    }
};

pub const AuthorizedPeer = struct {
    peer_id: []u8 = &.{},
    peer_secret: []u8 = &.{},
    label: []u8 = &.{},
    mode: []u8 = &.{},
    created_at: []u8 = &.{},
    last_seen_at: []u8 = &.{},

    pub fn deinit(self: *AuthorizedPeer, a: Allocator) void {
        if (self.peer_id.len > 0) a.free(self.peer_id);
        if (self.peer_secret.len > 0) a.free(self.peer_secret);
        if (self.label.len > 0) a.free(self.label);
        if (self.mode.len > 0) a.free(self.mode);
        if (self.created_at.len > 0) a.free(self.created_at);
        if (self.last_seen_at.len > 0) a.free(self.last_seen_at);
        self.* = .{};
    }
};

pub const HostStateFile = struct {
    version: i64 = 1,
    identity: ?HostTunnelIdentity = null,
    peers: std.ArrayList(AuthorizedPeer) = .empty,

    pub fn deinit(self: *HostStateFile, a: Allocator) void {
        if (self.identity) |*id_val| id_val.deinit(a);
        for (self.peers.items) |*p| p.deinit(a);
        self.peers.deinit(a);
        self.* = .{};
    }
};

pub const PeerCredential = struct {
    version: i64 = 1,
    mode: []u8 = &.{},
    relay_url: []u8 = &.{},
    routing_token: []u8 = &.{},
    peer_id: []u8 = &.{},
    peer_secret: []u8 = &.{},
    host_name: []u8 = &.{},
    host_fingerprint: []u8 = &.{},
    created_at: []u8 = &.{},

    pub fn deinit(self: *PeerCredential, a: Allocator) void {
        if (self.mode.len > 0) a.free(self.mode);
        if (self.relay_url.len > 0) a.free(self.relay_url);
        if (self.routing_token.len > 0) a.free(self.routing_token);
        if (self.peer_id.len > 0) a.free(self.peer_id);
        if (self.peer_secret.len > 0) a.free(self.peer_secret);
        if (self.host_name.len > 0) a.free(self.host_name);
        if (self.host_fingerprint.len > 0) a.free(self.host_fingerprint);
        if (self.created_at.len > 0) a.free(self.created_at);
        self.* = .{};
    }
};

pub const SavedRemoteHost = struct {
    id: []u8 = &.{},
    credential: PeerCredential = .{},
    last_connected_at: []u8 = &.{},

    pub fn deinit(self: *SavedRemoteHost, a: Allocator) void {
        if (self.id.len > 0) a.free(self.id);
        self.credential.deinit(a);
        if (self.last_connected_at.len > 0) a.free(self.last_connected_at);
        self.* = .{};
    }
};

pub const ClientStateFile = struct {
    version: i64 = 1,
    hosts: std.ArrayList(SavedRemoteHost) = .empty,

    pub fn deinit(self: *ClientStateFile, a: Allocator) void {
        for (self.hosts.items) |*h| h.deinit(a);
        self.hosts.deinit(a);
        self.* = .{};
    }
};

const PairingState = struct {
    active: bool = false,
    kind: []u8 = &.{},
    pairing_code: []u8 = &.{},
    qr_uri: []u8 = &.{},
    qr_png_base64: []u8 = &.{},
    expires_at: []u8 = &.{},
    expires_epoch_s: i64 = 0,
    last_paired_peer: []u8 = &.{},
    last_paired_sas: []u8 = &.{},
    err: []u8 = &.{},
    pending_direct_peer_id: []u8 = &.{},

    fn deinit(self: *PairingState, a: Allocator) void {
        if (self.kind.len > 0) a.free(self.kind);
        if (self.pairing_code.len > 0) a.free(self.pairing_code);
        if (self.qr_uri.len > 0) a.free(self.qr_uri);
        if (self.qr_png_base64.len > 0) a.free(self.qr_png_base64);
        if (self.expires_at.len > 0) a.free(self.expires_at);
        if (self.last_paired_peer.len > 0) a.free(self.last_paired_peer);
        if (self.last_paired_sas.len > 0) a.free(self.last_paired_sas);
        if (self.err.len > 0) a.free(self.err);
        if (self.pending_direct_peer_id.len > 0) a.free(self.pending_direct_peer_id);
        self.* = .{};
    }
};

fn formatIsoEpochAlloc(a: Allocator, secs_i64: i64) ![]u8 {
    const secs: u64 = if (secs_i64 > 0) @intCast(secs_i64) else 0;
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const ed = es.getEpochDay();
    const yd = ed.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        yd.year,
        md.month.numeric(),
        md.day_index + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
    });
}

fn nowEpochSeconds() i64 {
    return std.Io.Clock.real.now(std.Io.Threaded.global_single_threaded.io()).toSeconds();
}

pub fn randomFill(buf: []u8) void {
    std.Io.Threaded.global_single_threaded.io().randomSecure(buf) catch {
        const ns: u64 = @truncate(@as(u96, @bitCast(std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io()).toNanoseconds())));
        var prng = std.Random.DefaultPrng.init(ns);
        prng.random().bytes(buf);
    };
}

pub fn b64UrlEncodeAlloc(a: Allocator, data: []const u8) ![]u8 {
    const enc = std.base64.url_safe_no_pad.Encoder;
    const out = try a.alloc(u8, enc.calcSize(data.len));
    _ = enc.encode(out, data);
    return out;
}

/// Decodes unpadded (or padded) URL-safe Base64 like Go `B64URLDecode`.
pub fn b64UrlDecodeAlloc(a: Allocator, text: []const u8) ![]u8 {
    const s = std.mem.trimEnd(u8, std.mem.trim(u8, text, " \t\r\n"), "=");
    const dec = std.base64.url_safe_no_pad.Decoder;
    const out = try a.alloc(u8, try dec.calcSizeForSlice(s));
    errdefer a.free(out);
    try dec.decode(out, s);
    return out;
}

pub fn sha256HexAlloc(a: Allocator, data: []const u8) ![]u8 {
    var digest: [32]u8 = undefined;
    Sha256.hash(data, &digest, .{});
    const hex_chars = "0123456789abcdef";
    const out = try a.alloc(u8, 64);
    for (digest, 0..) |b, i| {
        out[i * 2] = hex_chars[b >> 4];
        out[i * 2 + 1] = hex_chars[b & 0x0F];
    }
    return out;
}

fn appendQueryEncoded(a: Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    const hex_upper = "0123456789ABCDEF";
    for (text) |ch| {
        const unreserved = (ch >= 'A' and ch <= 'Z') or (ch >= 'a' and ch <= 'z') or
            (ch >= '0' and ch <= '9') or ch == '-' or ch == '_' or ch == '.' or ch == '~';
        if (unreserved) {
            try out.append(a, ch);
        } else if (ch == ' ') {
            try out.append(a, '+');
        } else {
            try out.appendSlice(a, &.{ '%', hex_upper[ch >> 4], hex_upper[ch & 0x0F] });
        }
    }
}

fn decodeQueryValueAlloc(a: Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '+') {
            try out.append(a, ' ');
            i += 1;
        } else if (text[i] == '%' and i + 2 < text.len) {
            const hi = std.fmt.charToDigit(text[i + 1], 16) catch {
                try out.append(a, text[i]);
                i += 1;
                continue;
            };
            const lo = std.fmt.charToDigit(text[i + 2], 16) catch {
                try out.append(a, text[i]);
                i += 1;
                continue;
            };
            try out.append(a, (hi << 4) | lo);
            i += 3;
        } else {
            try out.append(a, text[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(a);
}

pub fn normalizeRelayHttpUrlAlloc(a: Allocator, raw: []const u8) ![]u8 {
    const trimmed = std.mem.trimEnd(u8, std.mem.trim(u8, raw, " \t\r\n"), "/");
    if (trimmed.len == 0) return error.EmptyRelayUrl;
    const uri = std.Uri.parse(trimmed) catch return error.InvalidRelayUrl;
    const host_raw = switch (uri.host orelse return error.InvalidRelayUrl) {
        .raw => |s| s,
        .percent_encoded => |s| s,
    };
    if (host_raw.len == 0) return error.InvalidRelayUrl;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "wss")) {
        return std.fmt.allocPrint(a, "https{s}", .{trimmed[3..]});
    }
    if (std.ascii.eqlIgnoreCase(uri.scheme, "ws")) {
        return std.fmt.allocPrint(a, "http{s}", .{trimmed[2..]});
    }
    if (std.ascii.eqlIgnoreCase(uri.scheme, "https") or std.ascii.eqlIgnoreCase(uri.scheme, "http")) {
        return a.dupe(u8, trimmed);
    }
    return error.InvalidRelayUrl;
}

pub fn toRelayWsUrlAlloc(a: Allocator, http_url: []const u8, path: []const u8) ![]u8 {
    const norm = try normalizeRelayHttpUrlAlloc(a, http_url);
    defer a.free(norm);
    const sep = if (path.len > 0 and path[0] == '/') "" else "/";
    if (std.ascii.startsWithIgnoreCase(norm, "https://")) {
        return std.fmt.allocPrint(a, "wss://{s}{s}{s}", .{ norm[8..], sep, path });
    }
    if (std.ascii.startsWithIgnoreCase(norm, "http://")) {
        return std.fmt.allocPrint(a, "ws://{s}{s}{s}", .{ norm[7..], sep, path });
    }
    return error.InvalidRelayUrl;
}

pub fn generateHostTunnelIdentityAlloc(a: Allocator) !HostTunnelIdentity {
    var secret: [32]u8 = undefined;
    randomFill(&secret);
    const prk = HkdfSha256.extract("kephal-relay/tunnel-salt/v1", &secret);
    var routing_bytes: [32]u8 = undefined;
    HkdfSha256.expand(&routing_bytes, "kephal-relay/routing-token/v1", prk);

    const secret_b64 = try b64UrlEncodeAlloc(a, &secret);
    errdefer a.free(secret_b64);
    const routing_token = try b64UrlEncodeAlloc(a, &routing_bytes);
    errdefer a.free(routing_token);
    const token_hash = try sha256HexAlloc(a, routing_token);
    errdefer a.free(token_hash);
    const fp_full = try sha256HexAlloc(a, &secret);
    defer a.free(fp_full);
    const fp = try a.dupe(u8, fp_full[0..16]);

    return .{
        .version = 1,
        .host_tunnel_secret = secret_b64,
        .routing_token = routing_token,
        .token_hash = token_hash,
        .host_fingerprint = fp,
    };
}

pub fn generatePairingCodeAlloc(a: Allocator) ![]u8 {
    var rnd: [8]u8 = undefined;
    randomFill(&rnd);
    const out = try a.alloc(u8, 9);
    for (0..4) |i| out[i] = crockford_alphabet[rnd[i] & 31];
    out[4] = '-';
    for (0..4) |i| out[5 + i] = crockford_alphabet[rnd[4 + i] & 31];
    return out;
}

pub fn buildPairQrUriAlloc(a: Allocator, relay_url: []const u8, code: []const u8, host_name: []const u8) ![]u8 {
    const norm = try normalizeRelayHttpUrlAlloc(a, relay_url);
    defer a.free(norm);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "kephal-relay://pair?c=");
    try appendQueryEncoded(a, &out, code);
    if (std.mem.trim(u8, host_name, " \t").len > 0) {
        try out.appendSlice(a, "&n=");
        try appendQueryEncoded(a, &out, std.mem.trim(u8, host_name, " \t"));
    }
    try out.appendSlice(a, "&r=");
    try appendQueryEncoded(a, &out, norm);
    try out.appendSlice(a, "&v=1");
    return out.toOwnedSlice(a);
}

pub fn buildDirectCredQrUriAlloc(a: Allocator, cred: PeerCredential) ![]u8 {
    const norm = try normalizeRelayHttpUrlAlloc(a, cred.relay_url);
    defer a.free(norm);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "kephal-relay://cred?v=1&r=");
    try appendQueryEncoded(a, &out, norm);
    try out.appendSlice(a, "&rt=");
    try appendQueryEncoded(a, &out, cred.routing_token);
    try out.appendSlice(a, "&pid=");
    try appendQueryEncoded(a, &out, cred.peer_id);
    try out.appendSlice(a, "&ps=");
    try appendQueryEncoded(a, &out, cred.peer_secret);
    if (cred.host_name.len > 0) {
        try out.appendSlice(a, "&n=");
        try appendQueryEncoded(a, &out, cred.host_name);
    }
    if (cred.host_fingerprint.len > 0) {
        try out.appendSlice(a, "&fp=");
        try appendQueryEncoded(a, &out, cred.host_fingerprint);
    }
    return out.toOwnedSlice(a);
}

pub fn effectiveHostNameAlloc(a: Allocator, configured: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, configured, " \t\r\n");
    if (trimmed.len > 0) return a.dupe(u8, trimmed);
    var env = (std.process.Environ{
        .block = if (builtin.os.tag == .windows) .global else .{ .slice = std.mem.span(std.c.environ) },
    }).createMap(a) catch return a.dupe(u8, "Kephal Host");
    defer env.deinit();
    const raw = if (builtin.os.tag == .windows)
        (env.get("COMPUTERNAME") orelse env.get("HOSTNAME"))
    else
        (env.get("HOSTNAME") orelse env.get("HOST"));
    if (raw) |hn| {
        const t = std.mem.trim(u8, hn, " \t\r\n");
        if (t.len > 0) return a.dupe(u8, t);
    }
    return a.dupe(u8, "Kephal Host");
}

fn jsonObjStr(obj: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = obj.get(key) orelse return "";
    return if (v == .string) v.string else "";
}

fn jsonObjBool(obj: std.json.ObjectMap, key: []const u8, fallback: bool) bool {
    const v = obj.get(key) orelse return fallback;
    return if (v == .bool) v.bool else fallback;
}

/// Replaces an owned string field with a copy of value (keeps the old value when out of memory).
fn replaceStr(a: Allocator, field: *[]u8, value: []const u8) void {
    const copy = dupeOrEmpty(a, value) catch return;
    if (field.len > 0) a.free(field.*);
    field.* = copy;
}

fn dupeOrEmpty(a: Allocator, s: []const u8) ![]u8 {
    return if (s.len > 0) try a.dupe(u8, s) else &.{};
}

pub fn extractConfigFromSettingsAlloc(a: Allocator, settings_wrapper_json: []const u8) !RelayConfig {
    var out = RelayConfig{};
    errdefer out.deinit(a);
    const trimmed = std.mem.trim(u8, settings_wrapper_json, " \t\r\n");
    if (trimmed.len < 2) return out;
    const parsed = std.json.parseFromSlice(std.json.Value, a, trimmed, .{}) catch return out;
    defer parsed.deinit();
    if (parsed.value != .object) return out;
    const root_obj = if (parsed.value.object.get("settings")) |sv|
        (if (sv == .object) sv.object else parsed.value.object)
    else
        parsed.value.object;
    const rv = root_obj.get("relay") orelse return out;
    if (rv != .object) return out;
    out.enabled = jsonObjBool(rv.object, "enabled", false);
    const raw_url = std.mem.trimEnd(u8, std.mem.trim(u8, jsonObjStr(rv.object, "relay_url"), " \t\r\n"), "/");
    out.relay_url = try dupeOrEmpty(a, raw_url);
    out.host_name = try dupeOrEmpty(a, std.mem.trim(u8, jsonObjStr(rv.object, "host_name"), " \t\r\n"));
    out.registration_key = try dupeOrEmpty(a, std.mem.trim(u8, jsonObjStr(rv.object, "registration_key"), " \t\r\n"));
    return out;
}

pub fn serializeConfigJsonAlloc(a: Allocator, cfg: RelayConfig) ![]u8 {
    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    var first = true;
    try rb.beginObject(a);
    try rb.fieldBool(a, &first, "enabled", cfg.enabled);
    try rb.fieldString(a, &first, "relay_url", cfg.relay_url);
    try rb.fieldString(a, &first, "host_name", cfg.host_name);
    if (cfg.registration_key.len > 0) {
        try rb.fieldString(a, &first, "registration_key", cfg.registration_key);
    }
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

pub const RelayManager = struct {
    allocator: Allocator,
    data_dir: []u8,
    mu: std.Io.Mutex = .init,
    worker_cv: std.Io.Condition = .init,
    status_cv: std.Io.Condition = .init,
    cfg: RelayConfig = .{},
    host_state: HostStateFile = .{},
    client_state: ClientStateFile = .{},
    host_status: []const u8 = "disconnected",
    last_error: []u8 = &.{},
    host_gen: u64 = 0,
    active_ws: ?*http.WsConn = null,
    pairing: PairingState = .{},
    client_connected: bool = false,
    client_host_id: []u8 = &.{},
    client_host_name: []u8 = &.{},
    client_relay_url: []u8 = &.{},
    client_peer_id: []u8 = &.{},
    client_sas: []u8 = &.{},
    client_rtt_ms: i64 = 0,
    client_error: []u8 = &.{},
    stopping: std.atomic.Value(bool) = .init(false),
    worker_thread: ?std.Thread = null,
    /// The E2EE tunnel to the connected remote host (relay.client.connect / relay.client.rpc).
    link: remote.RemoteLink = undefined,

    pub fn init(a: Allocator, data_dir: []const u8, settings_wrapper_json: []const u8) !*RelayManager {
        const self = try a.create(RelayManager);
        errdefer a.destroy(self);
        const dir_copy = try a.dupe(u8, data_dir);
        errdefer a.free(dir_copy);
        const cfg = try extractConfigFromSettingsAlloc(a, settings_wrapper_json);
        self.* = .{
            .allocator = a,
            .data_dir = dir_copy,
            .cfg = cfg,
            .link = remote.RemoteLink.init(a),
        };
        if (!self.isInMemory()) {
            self.loadHostFileLocked();
            self.loadClientFileLocked();
            self.worker_thread = std.Thread.spawn(.{}, hostWorkerLoop, .{self}) catch null;
            if (self.cfg.enabled and self.cfg.relay_url.len > 0) {
                self.host_gen += 1;
                self.host_status = "connecting";
                self.worker_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
            }
        }
        return self;
    }

    pub fn deinit(self: *RelayManager) void {
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.stopping.store(true, .release);
        self.mu.lockUncancelable(io);
        self.host_gen +%= 1;
        if (self.active_ws) |ws| ws.signalClose();
        self.worker_cv.broadcast(io);
        self.status_cv.broadcast(io);
        const th = self.worker_thread;
        self.worker_thread = null;
        self.mu.unlock(io);

        if (th) |t| t.join();
        self.link.deinit();

        self.cfg.deinit(a);
        self.host_state.deinit(a);
        self.client_state.deinit(a);
        self.pairing.deinit(a);
        if (self.last_error.len > 0) a.free(self.last_error);
        if (self.client_host_id.len > 0) a.free(self.client_host_id);
        if (self.client_host_name.len > 0) a.free(self.client_host_name);
        if (self.client_relay_url.len > 0) a.free(self.client_relay_url);
        if (self.client_peer_id.len > 0) a.free(self.client_peer_id);
        if (self.client_sas.len > 0) a.free(self.client_sas);
        if (self.client_error.len > 0) a.free(self.client_error);
        a.free(self.data_dir);
        a.destroy(self);
    }

    fn isInMemory(self: *const RelayManager) bool {
        return self.data_dir.len == 0 or std.mem.eql(u8, self.data_dir, ":memory:");
    }

    fn setLastErrorLocked(self: *RelayManager, msg: []const u8) void {
        if (self.last_error.len > 0) self.allocator.free(self.last_error);
        self.last_error = if (msg.len > 0) (self.allocator.dupe(u8, msg) catch &.{}) else &.{};
    }

    fn setClientErrorLocked(self: *RelayManager, msg: []const u8) void {
        if (self.client_error.len > 0) self.allocator.free(self.client_error);
        self.client_error = if (msg.len > 0) (self.allocator.dupe(u8, msg) catch &.{}) else &.{};
    }

    fn loadHostFileLocked(self: *RelayManager) void {
        if (self.isInMemory()) return;
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        const path = std.fs.path.join(a, &.{ self.data_dir, "relay", "host.json" }) catch return;
        defer a.free(path);
        const raw = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(2 << 20)) catch return;
        defer a.free(raw);
        const parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;

        var next = HostStateFile{};
        errdefer next.deinit(a);
        if (parsed.value.object.get("version")) |vv| if (vv == .integer) {
            next.version = vv.integer;
        };
        if (parsed.value.object.get("identity")) |iv| if (iv == .object) {
            var ident = HostTunnelIdentity{};
            if (iv.object.get("version")) |vv| if (vv == .integer) {
                ident.version = vv.integer;
            };
            ident.host_tunnel_secret = dupeOrEmpty(a, jsonObjStr(iv.object, "hostTunnelSecret")) catch &.{};
            ident.routing_token = dupeOrEmpty(a, jsonObjStr(iv.object, "routingToken")) catch &.{};
            ident.token_hash = dupeOrEmpty(a, jsonObjStr(iv.object, "tokenHash")) catch &.{};
            ident.host_fingerprint = dupeOrEmpty(a, jsonObjStr(iv.object, "hostFingerprint")) catch &.{};
            if (ident.token_hash.len > 0 or ident.host_fingerprint.len > 0) {
                next.identity = ident;
            } else {
                ident.deinit(a);
            }
        };
        if (parsed.value.object.get("peers")) |pv| if (pv == .array) {
            for (pv.array.items) |item| {
                if (item != .object) continue;
                const pid = jsonObjStr(item.object, "peerId");
                if (pid.len == 0) continue;
                var peer = AuthorizedPeer{
                    .peer_id = dupeOrEmpty(a, pid) catch continue,
                    .peer_secret = dupeOrEmpty(a, jsonObjStr(item.object, "peerSecret")) catch &.{},
                    .label = dupeOrEmpty(a, jsonObjStr(item.object, "label")) catch &.{},
                    .mode = dupeOrEmpty(a, if (jsonObjStr(item.object, "mode").len > 0) jsonObjStr(item.object, "mode") else "paired") catch &.{},
                    .created_at = dupeOrEmpty(a, jsonObjStr(item.object, "createdAt")) catch &.{},
                    .last_seen_at = dupeOrEmpty(a, jsonObjStr(item.object, "lastSeenAt")) catch &.{},
                };
                next.peers.append(a, peer) catch {
                    peer.deinit(a);
                };
            }
        };
        self.host_state.deinit(a);
        self.host_state = next;
    }

    fn saveHostFileLocked(self: *RelayManager) void {
        if (self.isInMemory()) return;
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        const dir = std.fs.path.join(a, &.{ self.data_dir, "relay" }) catch return;
        defer a.free(dir);
        std.Io.Dir.cwd().createDirPath(io, dir) catch {};
        const path = std.fs.path.join(a, &.{ dir, "host.json" }) catch return;
        defer a.free(path);

        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(a);
        var f = true;
        rb.beginObject(a) catch return;
        rb.fieldInt(a, &f, "version", if (self.host_state.version > 0) self.host_state.version else 1) catch return;
        if (self.host_state.identity) |ident| {
            rb.fieldKey(a, &f, "identity") catch return;
            var fi = true;
            rb.beginObject(a) catch return;
            rb.fieldInt(a, &fi, "version", ident.version) catch return;
            rb.fieldString(a, &fi, "hostTunnelSecret", ident.host_tunnel_secret) catch return;
            rb.fieldString(a, &fi, "routingToken", ident.routing_token) catch return;
            rb.fieldString(a, &fi, "tokenHash", ident.token_hash) catch return;
            rb.fieldString(a, &fi, "hostFingerprint", ident.host_fingerprint) catch return;
            rb.endObject(a) catch return;
        } else {
            rb.fieldRaw(a, &f, "identity", "null") catch return;
        }
        rb.fieldKey(a, &f, "peers") catch return;
        rb.beginArray(a) catch return;
        for (self.host_state.peers.items, 0..) |peer, idx| {
            if (idx > 0) rb.appendByte(a, ',') catch return;
            var fp = true;
            rb.beginObject(a) catch return;
            rb.fieldString(a, &fp, "peerId", peer.peer_id) catch return;
            rb.fieldString(a, &fp, "peerSecret", peer.peer_secret) catch return;
            if (peer.label.len > 0) rb.fieldString(a, &fp, "label", peer.label) catch return;
            rb.fieldString(a, &fp, "mode", if (peer.mode.len > 0) peer.mode else "paired") catch return;
            rb.fieldString(a, &fp, "createdAt", peer.created_at) catch return;
            if (peer.last_seen_at.len > 0) rb.fieldString(a, &fp, "lastSeenAt", peer.last_seen_at) catch return;
            rb.endObject(a) catch return;
        }
        rb.endArray(a) catch return;
        rb.endObject(a) catch return;

        var file = std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true }) catch return;
        defer file.close(io);
        file.writeStreamingAll(io, rb.bytes()) catch {};
    }

    fn loadClientFileLocked(self: *RelayManager) void {
        if (self.isInMemory()) return;
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        const path = std.fs.path.join(a, &.{ self.data_dir, "relay", "client.json" }) catch return;
        defer a.free(path);
        const raw = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(2 << 20)) catch return;
        defer a.free(raw);
        const parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;

        var next = ClientStateFile{};
        errdefer next.deinit(a);
        if (parsed.value.object.get("hosts")) |hv| if (hv == .array) {
            for (hv.array.items) |item| {
                if (item != .object) continue;
                const hid = jsonObjStr(item.object, "id");
                const cv = item.object.get("credential") orelse continue;
                if (hid.len == 0 or cv != .object) continue;
                var rec = SavedRemoteHost{
                    .id = dupeOrEmpty(a, hid) catch continue,
                    .last_connected_at = dupeOrEmpty(a, jsonObjStr(item.object, "last_connected_at")) catch &.{},
                    .credential = .{
                        .version = 1,
                        .mode = dupeOrEmpty(a, if (jsonObjStr(cv.object, "mode").len > 0) jsonObjStr(cv.object, "mode") else "paired") catch &.{},
                        .relay_url = dupeOrEmpty(a, jsonObjStr(cv.object, "relayUrl")) catch &.{},
                        .routing_token = dupeOrEmpty(a, jsonObjStr(cv.object, "routingToken")) catch &.{},
                        .peer_id = dupeOrEmpty(a, jsonObjStr(cv.object, "peerId")) catch &.{},
                        .peer_secret = dupeOrEmpty(a, jsonObjStr(cv.object, "peerSecret")) catch &.{},
                        .host_name = dupeOrEmpty(a, jsonObjStr(cv.object, "hostName")) catch &.{},
                        .host_fingerprint = dupeOrEmpty(a, jsonObjStr(cv.object, "hostFingerprint")) catch &.{},
                        .created_at = dupeOrEmpty(a, jsonObjStr(cv.object, "createdAt")) catch &.{},
                    },
                };
                next.hosts.append(a, rec) catch {
                    rec.deinit(a);
                };
            }
        };
        self.client_state.deinit(a);
        self.client_state = next;
    }

    fn saveClientFileLocked(self: *RelayManager) void {
        if (self.isInMemory()) return;
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        const dir = std.fs.path.join(a, &.{ self.data_dir, "relay" }) catch return;
        defer a.free(dir);
        std.Io.Dir.cwd().createDirPath(io, dir) catch {};
        const path = std.fs.path.join(a, &.{ dir, "client.json" }) catch return;
        defer a.free(path);

        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(a);
        var f = true;
        rb.beginObject(a) catch return;
        rb.fieldInt(a, &f, "version", 1) catch return;
        rb.fieldKey(a, &f, "hosts") catch return;
        rb.beginArray(a) catch return;
        for (self.client_state.hosts.items, 0..) |rec, idx| {
            if (idx > 0) rb.appendByte(a, ',') catch return;
            var fh = true;
            rb.beginObject(a) catch return;
            rb.fieldString(a, &fh, "id", rec.id) catch return;
            rb.fieldKey(a, &fh, "credential") catch return;
            var fc = true;
            rb.beginObject(a) catch return;
            rb.fieldInt(a, &fc, "version", rec.credential.version) catch return;
            rb.fieldString(a, &fc, "mode", rec.credential.mode) catch return;
            rb.fieldString(a, &fc, "relayUrl", rec.credential.relay_url) catch return;
            rb.fieldString(a, &fc, "routingToken", rec.credential.routing_token) catch return;
            rb.fieldString(a, &fc, "peerId", rec.credential.peer_id) catch return;
            rb.fieldString(a, &fc, "peerSecret", rec.credential.peer_secret) catch return;
            if (rec.credential.host_name.len > 0) rb.fieldString(a, &fc, "hostName", rec.credential.host_name) catch return;
            if (rec.credential.host_fingerprint.len > 0) rb.fieldString(a, &fc, "hostFingerprint", rec.credential.host_fingerprint) catch return;
            rb.fieldString(a, &fc, "createdAt", rec.credential.created_at) catch return;
            rb.endObject(a) catch return;
            if (rec.last_connected_at.len > 0) rb.fieldString(a, &fh, "last_connected_at", rec.last_connected_at) catch return;
            rb.endObject(a) catch return;
        }
        rb.endArray(a) catch return;
        rb.endObject(a) catch return;

        var file = std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true }) catch return;
        defer file.close(io);
        file.writeStreamingAll(io, rb.bytes()) catch {};
    }

    fn ensureIdentityLocked(self: *RelayManager) !HostTunnelIdentity {
        if (self.host_state.identity) |ident| {
            if (ident.token_hash.len > 0 and ident.routing_token.len > 0) return ident;
        }
        const created = try generateHostTunnelIdentityAlloc(self.allocator);
        if (self.host_state.identity) |*old| old.deinit(self.allocator);
        self.host_state.identity = created;
        self.saveHostFileLocked();
        return self.host_state.identity.?;
    }

    fn hostWorkerLoop(self: *RelayManager) void {
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        var backoff_ms: i64 = 2000;
        var last_gen: u64 = 0;

        while (!self.stopping.load(.acquire)) {
            var gen: u64 = 0;
            var relay_url: []u8 = &.{};
            var host_name: []u8 = &.{};
            var reg_key: []u8 = &.{};
            var token_hash: []u8 = &.{};

            self.mu.lockUncancelable(io);
            while (!self.stopping.load(.acquire) and (!self.cfg.enabled or self.cfg.relay_url.len == 0)) {
                self.worker_cv.waitTimeout(io, &self.mu, .{
                    .duration = .{ .raw = .fromMilliseconds(500), .clock = .awake },
                }) catch {};
            }
            if (self.stopping.load(.acquire)) {
                self.mu.unlock(io);
                break;
            }
            gen = self.host_gen;
            if (gen != last_gen) {
                last_gen = gen;
                backoff_ms = 2000;
            }
            const ident = self.ensureIdentityLocked() catch {
                self.host_status = "disconnected";
                self.setLastErrorLocked("failed to initialize relay host identity");
                self.status_cv.broadcast(io);
                self.mu.unlock(io);
                std.Io.sleep(io, .fromMilliseconds(2000), .awake) catch {};
                continue;
            };
            relay_url = a.dupe(u8, self.cfg.relay_url) catch {
                self.mu.unlock(io);
                continue;
            };
            host_name = effectiveHostNameAlloc(a, self.cfg.host_name) catch {
                a.free(relay_url);
                self.mu.unlock(io);
                continue;
            };
            reg_key = dupeOrEmpty(a, self.cfg.registration_key) catch {
                a.free(relay_url);
                a.free(host_name);
                self.mu.unlock(io);
                continue;
            };
            token_hash = a.dupe(u8, ident.token_hash) catch {
                a.free(relay_url);
                a.free(host_name);
                if (reg_key.len > 0) a.free(reg_key);
                self.mu.unlock(io);
                continue;
            };
            self.host_status = "connecting";
            self.mu.unlock(io);

            defer {
                a.free(relay_url);
                a.free(host_name);
                if (reg_key.len > 0) a.free(reg_key);
                a.free(token_hash);
            }

            const auth_rejected = self.runHostSession(gen, relay_url, host_name, reg_key, token_hash);
            if (self.stopping.load(.acquire)) break;

            self.mu.lockUncancelable(io);
            const still_same = !self.stopping.load(.acquire) and self.host_gen == gen and self.cfg.enabled;
            if (!still_same) {
                self.mu.unlock(io);
                continue;
            }
            if (auth_rejected) {
                // Stop retry loop on explicit server rejection until user reconfigures.
                self.host_status = "disconnected";
                self.status_cv.broadcast(io);
                while (!self.stopping.load(.acquire) and self.host_gen == gen) {
                    self.worker_cv.waitTimeout(io, &self.mu, .{
                        .duration = .{ .raw = .fromMilliseconds(500), .clock = .awake },
                    }) catch {};
                }
                self.mu.unlock(io);
                continue;
            }
            self.host_status = "reconnecting";
            self.status_cv.broadcast(io);
            const wait_ms = backoff_ms;
            backoff_ms = @min(@as(i64, 15_000), backoff_ms * 2);
            self.worker_cv.waitTimeout(io, &self.mu, .{
                .duration = .{ .raw = .fromMilliseconds(wait_ms), .clock = .awake },
            }) catch {};
            self.mu.unlock(io);
        }
    }

    /// Runs one outbound WebSocket host registration & keepalive loop. Returns true if server explicitly rejected auth.
    fn runHostSession(self: *RelayManager, gen: u64, relay_url: []const u8, host_name: []const u8, reg_key: []const u8, token_hash: []const u8) bool {
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        const path = std.fmt.allocPrint(a, "/agent?th={s}", .{token_hash}) catch return false;
        defer a.free(path);
        const ws_url = toRelayWsUrlAlloc(a, relay_url, path) catch {
            self.mu.lockUncancelable(io);
            if (self.host_gen == gen) {
                self.host_status = "disconnected";
                self.setLastErrorLocked("invalid relay URL");
                self.status_cv.broadcast(io);
            }
            self.mu.unlock(io);
            return true;
        };
        defer a.free(ws_url);

        const ws = http.WsConn.connect(a, ws_url, &.{}, 12_000) catch |err| {
            self.mu.lockUncancelable(io);
            if (self.host_gen == gen) {
                self.host_status = "disconnected";
                const msg = std.fmt.allocPrint(a, "relay connect failed: {s}", .{@errorName(err)}) catch "relay connect failed";
                defer if (!std.mem.eql(u8, msg, "relay connect failed")) a.free(msg);
                self.setLastErrorLocked(msg);
                self.status_cv.broadcast(io);
            }
            self.mu.unlock(io);
            return false;
        };
        defer {
            self.mu.lockUncancelable(io);
            if (self.active_ws == ws) self.active_ws = null;
            self.mu.unlock(io);
            ws.destroy(a);
        }

        // Publish active_ws so stopHost()/deinit() can unblock us immediately.
        self.mu.lockUncancelable(io);
        if (self.stopping.load(.acquire) or self.host_gen != gen) {
            self.mu.unlock(io);
            return false;
        }
        self.active_ws = ws;
        self.mu.unlock(io);

        // Send registration frame matching Go `host.go:connectOnce`.
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(a);
        var f = true;
        rb.beginObject(a) catch return false;
        rb.fieldString(a, &f, "t", "register") catch return false;
        rb.fieldString(a, &f, "tokenHash", token_hash) catch return false;
        rb.fieldString(a, &f, "name", host_name) catch return false;
        rb.fieldString(a, &f, "ver", relay_version) catch return false;
        rb.fieldInt(a, &f, "proto", relay_protocol) catch return false;
        if (reg_key.len > 0) rb.fieldString(a, &f, "key", reg_key) catch return false;
        rb.endObject(a) catch return false;

        ws.sendText(rb.bytes()) catch |err| {
            self.mu.lockUncancelable(io);
            if (self.host_gen == gen) {
                self.host_status = "disconnected";
                const msg = std.fmt.allocPrint(a, "relay registration send failed: {s}", .{@errorName(err)}) catch "relay registration send failed";
                defer if (!std.mem.eql(u8, msg, "relay registration send failed")) a.free(msg);
                self.setLastErrorLocked(msg);
                self.status_cv.broadcast(io);
            }
            self.mu.unlock(io);
            return false;
        };

        var registered = false;
        while (!self.stopping.load(.acquire)) {
            const msg = ws.recvAlloc(a, 512 * 1024) catch |err| {
                if (err == error.Timeout and registered) {
                    ws.sendText("{\"t\":\"ping\"}") catch break;
                    continue;
                }
                if (!registered) {
                    self.mu.lockUncancelable(io);
                    if (self.host_gen == gen) {
                        self.host_status = "disconnected";
                        const emsg = std.fmt.allocPrint(a, "relay closed during registration: {s}", .{@errorName(err)}) catch "relay closed during registration";
                        defer if (!std.mem.eql(u8, emsg, "relay closed during registration")) a.free(emsg);
                        self.setLastErrorLocked(emsg);
                        self.status_cv.broadcast(io);
                    }
                    self.mu.unlock(io);
                }
                break;
            };
            defer msg.deinit(a);
            if (msg.is_binary) continue;

            const parsed = std.json.parseFromSlice(std.json.Value, a, msg.data, .{}) catch continue;
            defer parsed.deinit();
            if (parsed.value != .object) continue;
            const t = jsonObjStr(parsed.value.object, "t");
            if (std.mem.eql(u8, t, "registered")) {
                registered = true;
                self.mu.lockUncancelable(io);
                if (self.host_gen == gen) {
                    self.host_status = "connected";
                    self.setLastErrorLocked("");
                    self.status_cv.broadcast(io);
                }
                self.mu.unlock(io);
            } else if (std.mem.eql(u8, t, "ping")) {
                ws.sendText("{\"t\":\"pong\"}") catch break;
            } else if (std.mem.eql(u8, t, "error")) {
                const emsg = jsonObjStr(parsed.value.object, "message");
                self.mu.lockUncancelable(io);
                if (self.host_gen == gen) {
                    self.host_status = "disconnected";
                    self.setLastErrorLocked(if (emsg.len > 0) emsg else "relay registration failed");
                    self.status_cv.broadcast(io);
                }
                self.mu.unlock(io);
                return true;
            }
        }
        return false;
    }

    pub const ConfigUpdateResult = struct {
        clean_config_json: []u8,
        status_json: []u8,

        pub fn deinit(self: ConfigUpdateResult, a: Allocator) void {
            a.free(self.clean_config_json);
            a.free(self.status_json);
        }
    };

    pub fn updateConfigAlloc(self: *RelayManager, a: Allocator, params_json: []const u8) !ConfigUpdateResult {
        const io = std.Io.Threaded.global_single_threaded.io();
        const trimmed = std.mem.trim(u8, params_json, " \t\r\n");
        const parsed = try std.json.parseFromSlice(std.json.Value, a, if (trimmed.len > 0 and trimmed[0] == '{') trimmed else "{}", .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidParams;
        const obj = parsed.value.object;

        self.mu.lockUncancelable(io);
        var next = try self.cfg.clone(self.allocator);
        errdefer next.deinit(self.allocator);

        if (obj.get("enabled")) |ev| if (ev == .bool) {
            next.enabled = ev.bool;
        };
        if (obj.get("relay_url")) |uv| if (uv == .string) {
            if (next.relay_url.len > 0) self.allocator.free(next.relay_url);
            const cleaned = std.mem.trimEnd(u8, std.mem.trim(u8, uv.string, " \t\r\n"), "/");
            next.relay_url = try dupeOrEmpty(self.allocator, cleaned);
        };
        if (obj.get("host_name")) |hv| if (hv == .string) {
            if (next.host_name.len > 0) self.allocator.free(next.host_name);
            next.host_name = try dupeOrEmpty(self.allocator, std.mem.trim(u8, hv.string, " \t\r\n"));
        };
        if (obj.get("registration_key")) |kv| if (kv == .string) {
            if (next.registration_key.len > 0) self.allocator.free(next.registration_key);
            next.registration_key = try dupeOrEmpty(self.allocator, std.mem.trim(u8, kv.string, " \t\r\n"));
        };

        if (next.relay_url.len > 0) {
            const validated = normalizeRelayHttpUrlAlloc(a, next.relay_url) catch {
                self.mu.unlock(io);
                return error.InvalidRelayUrl;
            };
            a.free(validated);
        }
        if (next.enabled and next.relay_url.len == 0) {
            self.mu.unlock(io);
            return error.RelayUrlRequired;
        }

        const clean_json = try serializeConfigJsonAlloc(a, next);
        errdefer a.free(clean_json);

        self.cfg.deinit(self.allocator);
        self.cfg = next;
        self.host_gen +%= 1;
        const my_gen = self.host_gen;
        if (self.active_ws) |ws| ws.signalClose();
        self.pairing.deinit(self.allocator);

        if (self.cfg.enabled and self.cfg.relay_url.len > 0) {
            _ = self.ensureIdentityLocked() catch {};
            if (!self.isInMemory() and self.worker_thread != null) {
                self.host_status = "connecting";
                self.setLastErrorLocked("");
                self.worker_cv.broadcast(io);
                // Wait briefly for immediate WebSocket registration feedback before replying to GUI.
                const deadline_ms = std.Io.Clock.awake.now(io).toMilliseconds() + 3000;
                while (!self.stopping.load(.acquire) and self.host_gen == my_gen and std.mem.eql(u8, self.host_status, "connecting")) {
                    const now_ms = std.Io.Clock.awake.now(io).toMilliseconds();
                    if (now_ms >= deadline_ms) break;
                    self.status_cv.waitTimeout(io, &self.mu, .{
                        .duration = .{ .raw = .fromMilliseconds(@min(deadline_ms - now_ms, 250)), .clock = .awake },
                    }) catch {};
                }
            } else {
                self.host_status = "disconnected";
                self.setLastErrorLocked("");
            }
        } else {
            self.host_status = "disconnected";
            self.setLastErrorLocked("");
            self.worker_cv.broadcast(io);
        }
        self.mu.unlock(io);

        const st = try self.statusJsonAlloc(a);
        return .{ .clean_config_json = clean_json, .status_json = st };
    }

    pub fn startPairingAlloc(self: *RelayManager, a: Allocator, params_json: []const u8) ![]u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        var ttl_s: i64 = 300;
        const trimmed = std.mem.trim(u8, params_json, " \t\r\n");
        if (trimmed.len > 0 and trimmed[0] == '{') {
            if (std.json.parseFromSlice(std.json.Value, a, trimmed, .{})) |parsed| {
                defer parsed.deinit();
                if (parsed.value == .object) {
                    if (parsed.value.object.get("ttl_seconds")) |tv| if (tv == .integer and tv.integer > 0) {
                        ttl_s = @min(tv.integer, 3600);
                    };
                }
            } else |_| {}
        }

        self.mu.lockUncancelable(io);
        if (self.cfg.relay_url.len == 0) {
            self.mu.unlock(io);
            return error.RelayUrlRequired;
        }
        _ = try self.ensureIdentityLocked();
        const relay_url = try a.dupe(u8, self.cfg.relay_url);
        defer a.free(relay_url);
        const host_name = try effectiveHostNameAlloc(a, self.cfg.host_name);
        defer a.free(host_name);
        self.mu.unlock(io);

        const code = try generatePairingCodeAlloc(a);
        defer a.free(code);
        const uri = try buildPairQrUriAlloc(a, relay_url, code, host_name);
        defer a.free(uri);
        const qr_b64 = c_libs.qr.renderPngBase64Alloc(a, uri, 280) catch try a.alloc(u8, 0);
        defer a.free(qr_b64);
        const exp_epoch = nowEpochSeconds() + ttl_s;
        const exp_iso = try formatIsoEpochAlloc(a, exp_epoch);
        defer a.free(exp_iso);

        self.mu.lockUncancelable(io);
        self.pairing.deinit(self.allocator);
        self.pairing = .{
            .active = true,
            .kind = try dupeOrEmpty(self.allocator, "spake2"),
            .pairing_code = try dupeOrEmpty(self.allocator, code),
            .qr_uri = try dupeOrEmpty(self.allocator, uri),
            .qr_png_base64 = try dupeOrEmpty(self.allocator, qr_b64),
            .expires_at = try dupeOrEmpty(self.allocator, exp_iso),
            .expires_epoch_s = exp_epoch,
        };
        self.mu.unlock(io);
        return self.statusJsonAlloc(a);
    }

    pub fn createDirectInviteAlloc(self: *RelayManager, a: Allocator, params_json: []const u8) ![]u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        var label_buf: []u8 = &.{};
        defer if (label_buf.len > 0) a.free(label_buf);
        const trimmed = std.mem.trim(u8, params_json, " \t\r\n");
        if (trimmed.len > 0 and trimmed[0] == '{') {
            if (std.json.parseFromSlice(std.json.Value, a, trimmed, .{})) |parsed| {
                defer parsed.deinit();
                if (parsed.value == .object) {
                    const lbl = std.mem.trim(u8, jsonObjStr(parsed.value.object, "label"), " \t\r\n");
                    if (lbl.len > 0) label_buf = try a.dupe(u8, lbl);
                }
            } else |_| {}
        }

        self.mu.lockUncancelable(io);
        if (self.cfg.relay_url.len == 0) {
            self.mu.unlock(io);
            return error.RelayUrlRequired;
        }
        const ident = try self.ensureIdentityLocked();
        const relay_url = try a.dupe(u8, self.cfg.relay_url);
        defer a.free(relay_url);
        const host_name = try effectiveHostNameAlloc(a, self.cfg.host_name);
        defer a.free(host_name);
        const routing_tok = try a.dupe(u8, ident.routing_token);
        defer a.free(routing_tok);
        const fp = try a.dupe(u8, ident.host_fingerprint);
        defer a.free(fp);
        self.mu.unlock(io);

        var pid_rnd: [12]u8 = undefined;
        randomFill(&pid_rnd);
        const pid_b64 = try b64UrlEncodeAlloc(a, &pid_rnd);
        defer a.free(pid_b64);
        const peer_id = try std.fmt.allocPrint(a, "p_{s}", .{pid_b64});
        defer a.free(peer_id);

        var sec_rnd: [32]u8 = undefined;
        randomFill(&sec_rnd);
        const peer_secret = try b64UrlEncodeAlloc(a, &sec_rnd);
        defer a.free(peer_secret);

        const created_at = try formatIsoEpochAlloc(a, nowEpochSeconds());
        defer a.free(created_at);

        const cred = PeerCredential{
            .version = 1,
            .mode = @constCast("paired"),
            .relay_url = relay_url,
            .routing_token = routing_tok,
            .peer_id = peer_id,
            .peer_secret = peer_secret,
            .host_name = host_name,
            .host_fingerprint = fp,
            .created_at = created_at,
        };
        const uri = try buildDirectCredQrUriAlloc(a, cred);
        defer a.free(uri);
        const qr_b64 = c_libs.qr.renderPngBase64Alloc(a, uri, 280) catch try a.alloc(u8, 0);
        defer a.free(qr_b64);

        self.mu.lockUncancelable(io);
        if (self.pairing.pending_direct_peer_id.len > 0) {
            self.deletePeerLocked(self.pairing.pending_direct_peer_id);
        }
        var peer = AuthorizedPeer{
            .peer_id = try dupeOrEmpty(self.allocator, peer_id),
            .peer_secret = try dupeOrEmpty(self.allocator, peer_secret),
            .label = try dupeOrEmpty(self.allocator, if (label_buf.len > 0) label_buf else "Direct QR Peer"),
            .mode = try dupeOrEmpty(self.allocator, "paired"),
            .created_at = try dupeOrEmpty(self.allocator, created_at),
        };
        self.host_state.peers.append(self.allocator, peer) catch {
            peer.deinit(self.allocator);
            self.mu.unlock(io);
            return error.OutOfMemory;
        };
        self.saveHostFileLocked();
        self.pairing.deinit(self.allocator);
        self.pairing = .{
            .active = true,
            .kind = try dupeOrEmpty(self.allocator, "direct"),
            .qr_uri = try dupeOrEmpty(self.allocator, uri),
            .qr_png_base64 = try dupeOrEmpty(self.allocator, qr_b64),
            .pending_direct_peer_id = try dupeOrEmpty(self.allocator, peer_id),
        };
        self.mu.unlock(io);
        return self.statusJsonAlloc(a);
    }

    pub fn cancelPairingAlloc(self: *RelayManager, a: Allocator) ![]u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        if (self.pairing.pending_direct_peer_id.len > 0) {
            self.deletePeerLocked(self.pairing.pending_direct_peer_id);
            self.saveHostFileLocked();
        }
        self.pairing.deinit(self.allocator);
        self.mu.unlock(io);
        return self.statusJsonAlloc(a);
    }

    fn deletePeerLocked(self: *RelayManager, peer_id: []const u8) void {
        var i: usize = 0;
        while (i < self.host_state.peers.items.len) {
            if (std.mem.eql(u8, self.host_state.peers.items[i].peer_id, peer_id)) {
                var removed = self.host_state.peers.orderedRemove(i);
                removed.deinit(self.allocator);
                return;
            }
            i += 1;
        }
    }

    pub fn revokePeerAlloc(self: *RelayManager, a: Allocator, params_json: []const u8) ![]u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        const trimmed = std.mem.trim(u8, params_json, " \t\r\n");
        const parsed = try std.json.parseFromSlice(std.json.Value, a, if (trimmed.len > 0 and trimmed[0] == '{') trimmed else "{}", .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidParams;
        const pid = std.mem.trim(u8, jsonObjStr(parsed.value.object, "peer_id"), " \t\r\n");
        if (pid.len == 0) return error.InvalidParams;

        self.mu.lockUncancelable(io);
        self.deletePeerLocked(pid);
        self.saveHostFileLocked();
        if (std.mem.eql(u8, self.pairing.pending_direct_peer_id, pid)) {
            self.pairing.deinit(self.allocator);
        }
        self.mu.unlock(io);
        return self.statusJsonAlloc(a);
    }

    pub fn clientPairAlloc(self: *RelayManager, a: Allocator, params_json: []const u8) ![]u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        const trimmed = std.mem.trim(u8, params_json, " \t\r\n");
        const parsed = try std.json.parseFromSlice(std.json.Value, a, if (trimmed.len > 0 and trimmed[0] == '{') trimmed else "{}", .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidParams;

        const qr_uri = std.mem.trim(u8, jsonObjStr(parsed.value.object, "qr_uri"), " \t\r\n");
        const relay_url_in = std.mem.trim(u8, jsonObjStr(parsed.value.object, "relay_url"), " \t\r\n");
        const code_in = std.mem.trim(u8, jsonObjStr(parsed.value.object, "pairing_code"), " \t\r\n");

        if (qr_uri.len > 0 and std.ascii.startsWithIgnoreCase(qr_uri, "kephal-relay://cred?")) {
            const query = qr_uri["kephal-relay://cred?".len..];
            var r_val: []u8 = &.{};
            var rt_val: []u8 = &.{};
            var pid_val: []u8 = &.{};
            var ps_val: []u8 = &.{};
            var n_val: []u8 = &.{};
            var fp_val: []u8 = &.{};
            defer {
                if (r_val.len > 0) a.free(r_val);
                if (rt_val.len > 0) a.free(rt_val);
                if (pid_val.len > 0) a.free(pid_val);
                if (ps_val.len > 0) a.free(ps_val);
                if (n_val.len > 0) a.free(n_val);
                if (fp_val.len > 0) a.free(fp_val);
            }
            var it = std.mem.splitScalar(u8, query, '&');
            while (it.next()) |kv| {
                const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
                const k = kv[0..eq];
                const v = try decodeQueryValueAlloc(a, kv[eq + 1 ..]);
                if (std.mem.eql(u8, k, "r")) {
                    if (r_val.len > 0) a.free(r_val);
                    r_val = v;
                } else if (std.mem.eql(u8, k, "rt")) {
                    if (rt_val.len > 0) a.free(rt_val);
                    rt_val = v;
                } else if (std.mem.eql(u8, k, "pid")) {
                    if (pid_val.len > 0) a.free(pid_val);
                    pid_val = v;
                } else if (std.mem.eql(u8, k, "ps")) {
                    if (ps_val.len > 0) a.free(ps_val);
                    ps_val = v;
                } else if (std.mem.eql(u8, k, "n")) {
                    if (n_val.len > 0) a.free(n_val);
                    n_val = v;
                } else if (std.mem.eql(u8, k, "fp")) {
                    if (fp_val.len > 0) a.free(fp_val);
                    fp_val = v;
                } else {
                    a.free(v);
                }
            }
            if (r_val.len == 0 or rt_val.len == 0 or pid_val.len == 0 or ps_val.len == 0) {
                self.mu.lockUncancelable(io);
                self.setClientErrorLocked("invalid direct credential QR URI: missing required fields");
                self.mu.unlock(io);
                return self.statusJsonAlloc(a);
            }
            const created = try formatIsoEpochAlloc(a, nowEpochSeconds());
            defer a.free(created);
            var id_rnd: [8]u8 = undefined;
            randomFill(&id_rnd);
            const id_b64 = try b64UrlEncodeAlloc(a, &id_rnd);
            defer a.free(id_b64);
            const hid = try std.fmt.allocPrint(a, "host_{s}", .{id_b64});
            defer a.free(hid);

            self.mu.lockUncancelable(io);
            var rec = SavedRemoteHost{
                .id = try dupeOrEmpty(self.allocator, hid),
                .credential = .{
                    .version = 1,
                    .mode = try dupeOrEmpty(self.allocator, "paired"),
                    .relay_url = try dupeOrEmpty(self.allocator, r_val),
                    .routing_token = try dupeOrEmpty(self.allocator, rt_val),
                    .peer_id = try dupeOrEmpty(self.allocator, pid_val),
                    .peer_secret = try dupeOrEmpty(self.allocator, ps_val),
                    .host_name = try dupeOrEmpty(self.allocator, n_val),
                    .host_fingerprint = try dupeOrEmpty(self.allocator, fp_val),
                    .created_at = try dupeOrEmpty(self.allocator, created),
                },
            };
            self.client_state.hosts.append(self.allocator, rec) catch {
                rec.deinit(self.allocator);
                self.mu.unlock(io);
                return error.OutOfMemory;
            };
            self.saveClientFileLocked();
            self.setClientErrorLocked("");
            self.mu.unlock(io);
            return self.statusJsonAlloc(a);
        }

        self.mu.lockUncancelable(io);
        if (qr_uri.len == 0 and (relay_url_in.len == 0 or code_in.len == 0)) {
            self.setClientErrorLocked("provide a kephal-relay:// QR URI or both relay URL and pairing code");
        } else {
            self.setClientErrorLocked("interactive peer client pairing requires an active remote host session");
        }
        self.mu.unlock(io);
        return self.statusJsonAlloc(a);
    }

    pub fn clientConnectAlloc(self: *RelayManager, a: Allocator, params_json: []const u8) ![]u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        const trimmed = std.mem.trim(u8, params_json, " \t\r\n");
        const parsed = try std.json.parseFromSlice(std.json.Value, a, if (trimmed.len > 0 and trimmed[0] == '{') trimmed else "{}", .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidParams;
        const host_id = std.mem.trim(u8, jsonObjStr(parsed.value.object, "host_id"), " \t\r\n");
        if (host_id.len == 0) return error.InvalidParams;

        self.mu.lockUncancelable(io);
        var cred: ?PeerCredential = null;
        for (self.client_state.hosts.items) |rec| {
            if (std.mem.eql(u8, rec.id, host_id)) {
                cred = client_mod.cloneCredential(self.allocator, rec.credential) catch {
                    self.mu.unlock(io);
                    return error.OutOfMemory;
                };
                break;
            }
        }
        if (cred == null) {
            self.setClientErrorLocked("saved remote host not found");
            self.mu.unlock(io);
            return self.statusJsonAlloc(a);
        }
        self.client_connected = false;
        self.client_rtt_ms = 0;
        self.setClientErrorLocked("");
        self.mu.unlock(io);
        defer cred.?.deinit(self.allocator);

        // Connect outside the manager mutex: the E2EE handshake can take up to 20 s.
        var diag: pairing_mod.Diag = .{};
        var info = self.link.connect(cred.?, &diag) catch {
            self.mu.lockUncancelable(io);
            self.setClientErrorLocked(if (diag.len > 0) diag.text() else "remote host is not reachable over relay");
            self.mu.unlock(io);
            return self.statusJsonAlloc(a);
        };
        defer info.deinit(self.allocator);
        const now = pairing_mod.nowRfc3339NanoAlloc(self.allocator) catch "";
        defer if (now.len > 0) self.allocator.free(now);

        self.mu.lockUncancelable(io);
        replaceStr(self.allocator, &self.client_host_id, host_id);
        replaceStr(self.allocator, &self.client_host_name, info.host_name);
        replaceStr(self.allocator, &self.client_relay_url, cred.?.relay_url);
        replaceStr(self.allocator, &self.client_peer_id, info.peer_id);
        replaceStr(self.allocator, &self.client_sas, &info.sas);
        self.client_rtt_ms = info.rtt_ms;
        self.client_connected = true;
        self.setClientErrorLocked("");
        for (self.client_state.hosts.items) |*rec| {
            if (!std.mem.eql(u8, rec.id, host_id)) continue;
            replaceStr(self.allocator, &rec.last_connected_at, now);
            if (info.host_name.len > 0) replaceStr(self.allocator, &rec.credential.host_name, info.host_name);
        }
        self.saveClientFileLocked();
        self.mu.unlock(io);
        return self.statusJsonAlloc(a);
    }

    /// Forwards a Kephal RPC to the connected remote host (Go clientCallRPC).
    /// Params: {"method", "command_id", "params"}; returns the remote result JSON.
    pub fn clientRpcAlloc(self: *RelayManager, a: Allocator, params_json: []const u8) ![]u8 {
        const trimmed = std.mem.trim(u8, params_json, " \t\r\n");
        const parsed = try std.json.parseFromSlice(std.json.Value, a, if (trimmed.len > 0 and trimmed[0] == '{') trimmed else "{}", .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidParams;
        const method = std.mem.trim(u8, jsonObjStr(parsed.value.object, "method"), " \t\r\n");
        if (method.len == 0) return error.InvalidParams;
        const params: []u8 = if (parsed.value.object.get("params")) |pv| try std.json.Stringify.valueAlloc(a, pv, .{}) else &.{};
        defer if (params.len > 0) a.free(params);
        var diag: pairing_mod.Diag = .{};
        return self.link.rpcAlloc(a, method, jsonObjStr(parsed.value.object, "command_id"), params, remote.rpc_timeout_ms, &diag) catch |err| {
            std.log.debug("relay.client.rpc {s}: {s}", .{ method, diag.text() });
            return err;
        };
    }

    pub fn clientDisconnectAlloc(self: *RelayManager, a: Allocator) ![]u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.link.disconnect();
        self.mu.lockUncancelable(io);
        self.client_connected = false;
        self.client_rtt_ms = 0;
        self.setClientErrorLocked("");
        self.mu.unlock(io);
        return self.statusJsonAlloc(a);
    }

    pub fn clientRemoveHostAlloc(self: *RelayManager, a: Allocator, params_json: []const u8) ![]u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        const trimmed = std.mem.trim(u8, params_json, " \t\r\n");
        const parsed = try std.json.parseFromSlice(std.json.Value, a, if (trimmed.len > 0 and trimmed[0] == '{') trimmed else "{}", .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidParams;
        const host_id = std.mem.trim(u8, jsonObjStr(parsed.value.object, "host_id"), " \t\r\n");
        if (host_id.len == 0) return error.InvalidParams;

        self.mu.lockUncancelable(io);
        var i: usize = 0;
        while (i < self.client_state.hosts.items.len) {
            if (std.mem.eql(u8, self.client_state.hosts.items[i].id, host_id)) {
                var removed = self.client_state.hosts.orderedRemove(i);
                removed.deinit(self.allocator);
                self.saveClientFileLocked();
                break;
            }
            i += 1;
        }
        const drop = self.client_connected and std.mem.eql(u8, self.client_host_id, host_id);
        if (drop) {
            self.client_connected = false;
            self.client_rtt_ms = 0;
        }
        self.mu.unlock(io);
        if (drop) self.link.disconnect();
        return self.statusJsonAlloc(a);
    }

    pub fn statusJsonAlloc(self: *RelayManager, a: Allocator) ![]u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);

        if (self.pairing.active and self.pairing.expires_epoch_s > 0 and nowEpochSeconds() >= self.pairing.expires_epoch_s) {
            self.pairing.active = false;
        }

        const host_name = try effectiveHostNameAlloc(a, self.cfg.host_name);
        defer a.free(host_name);
        const fp = if (self.host_state.identity) |ident| ident.host_fingerprint else "";

        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);

        // config
        try rb.fieldKey(a, &f, "config");
        var fc = true;
        try rb.beginObject(a);
        try rb.fieldBool(a, &fc, "enabled", self.cfg.enabled);
        try rb.fieldString(a, &fc, "relay_url", self.cfg.relay_url);
        try rb.fieldString(a, &fc, "host_name", self.cfg.host_name);
        try rb.fieldString(a, &fc, "registration_key", self.cfg.registration_key);
        try rb.endObject(a);

        try rb.fieldString(a, &f, "status", self.host_status);
        try rb.fieldString(a, &f, "host_name", host_name);
        try rb.fieldString(a, &f, "host_fingerprint", fp);
        try rb.fieldInt(a, &f, "connected_count", 0);
        try rb.fieldString(a, &f, "last_error", self.last_error);

        // peers
        try rb.fieldKey(a, &f, "peers");
        try rb.beginArray(a);
        for (self.host_state.peers.items, 0..) |peer, idx| {
            if (idx > 0) try rb.appendByte(a, ',');
            var fp_peer = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &fp_peer, "peer_id", peer.peer_id);
            try rb.fieldString(a, &fp_peer, "label", peer.label);
            try rb.fieldString(a, &fp_peer, "mode", peer.mode);
            try rb.fieldString(a, &fp_peer, "created_at", peer.created_at);
            try rb.fieldString(a, &fp_peer, "last_seen_at", peer.last_seen_at);
            try rb.fieldBool(a, &fp_peer, "online", false);
            try rb.fieldString(a, &fp_peer, "sas", "");
            try rb.endObject(a);
        }
        try rb.endArray(a);

        // pairing
        try rb.fieldKey(a, &f, "pairing");
        var fpair = true;
        try rb.beginObject(a);
        try rb.fieldBool(a, &fpair, "active", self.pairing.active);
        try rb.fieldString(a, &fpair, "kind", self.pairing.kind);
        try rb.fieldString(a, &fpair, "pairing_code", self.pairing.pairing_code);
        try rb.fieldString(a, &fpair, "qr_uri", self.pairing.qr_uri);
        try rb.fieldString(a, &fpair, "qr_png_base64", self.pairing.qr_png_base64);
        try rb.fieldString(a, &fpair, "expires_at", self.pairing.expires_at);
        try rb.fieldString(a, &fpair, "last_paired_peer", self.pairing.last_paired_peer);
        try rb.fieldString(a, &fpair, "last_paired_sas", self.pairing.last_paired_sas);
        try rb.fieldString(a, &fpair, "error", self.pairing.err);
        try rb.endObject(a);

        // client
        try rb.fieldKey(a, &f, "client");
        var fcl = true;
        try rb.beginObject(a);
        try rb.fieldBool(a, &fcl, "connected", self.client_connected and self.link.isConnected());
        try rb.fieldString(a, &fcl, "host_id", self.client_host_id);
        try rb.fieldString(a, &fcl, "host_name", self.client_host_name);
        try rb.fieldString(a, &fcl, "relay_url", self.client_relay_url);
        try rb.fieldString(a, &fcl, "peer_id", self.client_peer_id);
        try rb.fieldString(a, &fcl, "sas", self.client_sas);
        try rb.fieldInt(a, &fcl, "rtt_ms", self.client_rtt_ms);
        try rb.fieldString(a, &fcl, "error", self.client_error);
        try rb.fieldKey(a, &fcl, "saved_hosts");
        try rb.beginArray(a);
        for (self.client_state.hosts.items, 0..) |rec, idx| {
            if (idx > 0) try rb.appendByte(a, ',');
            var fsh = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &fsh, "id", rec.id);
            try rb.fieldString(a, &fsh, "host_name", rec.credential.host_name);
            try rb.fieldString(a, &fsh, "relay_url", rec.credential.relay_url);
            try rb.fieldString(a, &fsh, "peer_id", rec.credential.peer_id);
            try rb.fieldString(a, &fsh, "host_fingerprint", rec.credential.host_fingerprint);
            try rb.fieldString(a, &fsh, "mode", rec.credential.mode);
            try rb.fieldString(a, &fsh, "created_at", rec.credential.created_at);
            try rb.fieldString(a, &fsh, "last_connected_at", rec.last_connected_at);
            try rb.endObject(a);
        }
        try rb.endArray(a);
        try rb.endObject(a);

        try rb.endObject(a);
        return rb.buf.toOwnedSlice(a);
    }
};

test "SPAKE2 P-256 agreement, E2EE records, WS frames and QR SVG" {
    const a = std.testing.allocator;

    // 1. SPAKE2: both sides derive the same key, confirmations and SAS.
    const client = try Spake2.init(.client, "7K4M9P2X");
    const host = try Spake2.init(.host, "7K4M9P2X");
    const rc = try client.finish(&host.pub_share);
    const rh = try host.finish(&client.pub_share);
    try std.testing.expectEqualSlices(u8, &rc.session_key, &rh.session_key);
    try std.testing.expectEqualSlices(u8, &rc.host_confirm, &rh.host_confirm);
    try std.testing.expectEqualSlices(u8, &rc.client_confirm, &rh.client_confirm);
    try std.testing.expectEqualSlices(u8, &rc.sas, &rh.sas);

    // A wrong code gives a different key.
    const attacker = try Spake2.init(.client, "WRONGCOD");
    const rb = try attacker.finish(&host.pub_share);
    try std.testing.expect(!std.mem.eql(u8, &rb.session_key, &rh.session_key));
    try std.testing.expectError(error.InvalidPeerShare, host.finish("short"));

    // 2. Directional AES-256-GCM records with strict sequence numbers.
    var th: [32]u8 = undefined;
    Sha256.hash("transcript", &th, .{});
    const keys = E2eeKeys.derive(rc.session_key, rh.session_key, th);
    var c_sess = E2eeSession.init(keys, false);
    var h_sess = E2eeSession.init(keys, true);
    const rec = try c_sess.sealAlloc(a, "{\"method\":\"snapshot\"}");
    defer a.free(rec);
    try std.testing.expectEqual(@as(usize, 9 + 21 + 16), rec.len);
    const pt = try h_sess.openAlloc(a, rec);
    defer a.free(pt);
    try std.testing.expectEqualStrings("{\"method\":\"snapshot\"}", pt);
    try std.testing.expectError(error.ReplayDetected, h_sess.openAlloc(a, rec));
    // A record sent by the host is not accepted back by the host.
    const back = try h_sess.sealAlloc(a, "x");
    defer a.free(back);
    var h2 = E2eeSession.init(keys, true);
    try std.testing.expectError(error.AuthenticationFailed, h2.openAlloc(a, back));

    // 3. RFC 6455 masked WebSocket frame roundtrip
    const wsf = try encodeWsFrameAlloc(a, .binary, rec, .{ 0x12, 0x34, 0x56, 0x78 });
    defer a.free(wsf);
    const dec = try decodeWsFrameAlloc(a, wsf);
    defer dec.deinit(a);
    try std.testing.expectEqual(WsOpcode.binary, dec.opcode);
    try std.testing.expectEqualSlices(u8, rec, dec.payload);

    // 4. Pairing QR SVG
    const svg = try buildPairQrSvgAlloc(a, "https://relay.kephal.dev", "ABCD1234", "MacBook");
    defer a.free(svg);
    try std.testing.expect(std.mem.startsWith(u8, svg, "<svg "));

    // 5. SAS and Base64 helpers
    try std.testing.expectEqualStrings("000000", &deriveSasCode("ab"));
    const raw = try b64UrlDecodeAlloc(a, "AQID");
    defer a.free(raw);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, raw);
}

test {
    _ = @import("mux.zig");
    _ = @import("pipe.zig");
    _ = @import("http1.zig");
    _ = @import("e2ee.zig");
    _ = @import("peerstore.zig");
    _ = @import("pairing.zig");
    _ = @import("host.zig");
    _ = @import("client.zig");
    _ = @import("wire_test.zig");
    _ = @import("remote_client.zig");
}
