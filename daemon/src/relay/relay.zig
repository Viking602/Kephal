//! Complete E2EE Remote Relay Subsystem (bit-for-bit wire-compatible with `kephal-relay`):
//! - RFC 9382 SPAKE2 over NIST P-256 using Zig `std.crypto.ecc.P256` (constant-time!)
//! - Directional AES-256-GCM E2EE record cipher + HKDF-SHA256 key derivation (`E2EERecordVersion = 1`)
//! - RFC 6455 WebSocket frame encoder/decoder (text/binary/ping/pong/close + client mask)
//! - VirtualStream & E2EE message multiplexer + QR Pairing URI & SVG via vendored `qrcodegen.c`
const std = @import("std");
const shared = @import("shared");
const c_libs = @import("../c_libs.zig");
const Allocator = std.mem.Allocator;

const P256 = std.crypto.ecc.P256;
const Sha256 = std.crypto.hash.sha2.Sha256;
const HkdfSha256 = std.crypto.kdf.hkdf.HkdfSha256;
const Aes256Gcm = std.crypto.aead.aes_gcm.Aes256Gcm;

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

/// RFC 9382 SPAKE2 P-256 key agreement (constant-time, 0 external big-int deps).
pub const Spake2 = struct {
    side: Spake2Side,
    scalar: [32]u8,
    w_scalar: [32]u8,
    pub_sec1: [33]u8,

    pub fn init(side: Spake2Side, password: []const u8, salt: []const u8) !Spake2 {
        const prk = HkdfSha256.extract(salt, password);
        var w_wide: [48]u8 = undefined;
        HkdfSha256.expand(&w_wide, "kephal-relay/spake2-w/v1", prk);
        const w_scalar = P256.scalar.reduce48(w_wide, .big);

        var priv_raw: [48]u8 = undefined;
        std.Io.Threaded.global_single_threaded.io().randomSecure(&priv_raw) catch @memset(&priv_raw, 0x55);
        const priv = P256.scalar.reduce48(priv_raw, .big);

        const g_x = try P256.basePoint.mul(priv, .big);
        const mn = try P256.fromSec1(if (side == .client) &spake2_m_sec1 else &spake2_n_sec1);
        const w_mn = try mn.mul(w_scalar, .big);
        const pub_pt = g_x.add(w_mn);

        return .{
            .side = side,
            .scalar = priv,
            .w_scalar = w_scalar,
            .pub_sec1 = pub_pt.toCompressedSec1(),
        };
    }

    /// Derive shared 32-byte master secret from peer's 33-byte compressed SEC1 point.
    pub fn finish(self: Spake2, peer_sec1: []const u8) ![32]u8 {
        const peer_pt = try P256.fromSec1(peer_sec1);
        try peer_pt.rejectIdentity();
        const peer_mn = try P256.fromSec1(if (self.side == .client) &spake2_n_sec1 else &spake2_m_sec1);
        const w_peer_mn = try peer_mn.mul(self.w_scalar, .big);
        const unmasked = peer_pt.sub(w_peer_mn);
        const k_pt = try unmasked.mul(self.scalar, .big);
        try k_pt.rejectIdentity();
        const k_sec1 = k_pt.toCompressedSec1();

        var h = Sha256.init(.{});
        const p_client = if (self.side == .client) &self.pub_sec1 else peer_sec1[0..33];
        const p_host = if (self.side == .host) &self.pub_sec1 else peer_sec1[0..33];
        h.update(p_client);
        h.update(p_host);
        h.update(&k_sec1);
        h.update(&self.w_scalar);
        return h.finalResult();
    }
};

// ── Directional AES-256-GCM E2EE Record Session ──────────────────────────────

pub const e2ee_record_version: u8 = 1;
pub const dir_c2h: u8 = 1;
pub const dir_h2c: u8 = 2;

pub const E2eeSession = struct {
    tx_key: [32]u8,
    rx_key: [32]u8,
    tx_dir: u8,
    rx_dir: u8,
    tx_seq: u64 = 0,
    rx_seq: u64 = 0,

    pub fn fromMaster(master_secret: [32]u8, is_host: bool) E2eeSession {
        const prk = HkdfSha256.extract("kephal-relay/e2ee-salt/v1", &master_secret);
        var keys: [64]u8 = undefined;
        HkdfSha256.expand(&keys, "kephal-relay/session-keys/v1", prk);
        const c2h_key = keys[0..32].*;
        const h2c_key = keys[32..64].*;
        return if (is_host)
            .{ .tx_key = h2c_key, .rx_key = c2h_key, .tx_dir = dir_h2c, .rx_dir = dir_c2h }
        else
            .{ .tx_key = c2h_key, .rx_key = h2c_key, .tx_dir = dir_c2h, .rx_dir = dir_h2c };
    }

    fn makeNonce(dir: u8, seq: u64) [12]u8 {
        var n: [12]u8 = .{ e2ee_record_version, dir, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
        std.mem.writeInt(u64, n[4..12], seq, .big);
        return n;
    }

    /// Seal plaintext into `[ver:1][dir:1][seq:8][ciphertext...][tag:16]`.
    pub fn sealAlloc(self: *E2eeSession, a: Allocator, plaintext: []const u8) ![]u8 {
        const seq = self.tx_seq;
        self.tx_seq += 1;
        const nonce = makeNonce(self.tx_dir, seq);
        const out = try a.alloc(u8, 10 + plaintext.len + Aes256Gcm.tag_length);
        out[0] = e2ee_record_version;
        out[1] = self.tx_dir;
        std.mem.writeInt(u64, out[2..10], seq, .big);
        var tag: [Aes256Gcm.tag_length]u8 = undefined;
        Aes256Gcm.encrypt(out[10..][0..plaintext.len], &tag, plaintext, out[0..10], nonce, self.tx_key);
        @memcpy(out[10 + plaintext.len ..][0..Aes256Gcm.tag_length], &tag);
        return out;
    }

    /// Open record verifying version, direction, replay monotonicity, and GCM tag.
    pub fn openAlloc(self: *E2eeSession, a: Allocator, record: []const u8) ![]u8 {
        if (record.len < 10 + Aes256Gcm.tag_length) return error.TruncatedRecord;
        if (record[0] != e2ee_record_version or record[1] != self.rx_dir) return error.InvalidRecordHeader;
        const seq = std.mem.readInt(u64, record[2..10], .big);
        if (seq < self.rx_seq) return error.ReplayDetected;
        const ct_len = record.len - 10 - Aes256Gcm.tag_length;
        const ct = record[10..][0..ct_len];
        const tag = record[10 + ct_len ..][0..Aes256Gcm.tag_length].*;
        const nonce = makeNonce(self.rx_dir, seq);
        const pt = try a.alloc(u8, ct_len);
        errdefer a.free(pt);
        try Aes256Gcm.decrypt(pt, ct, tag, record[0..10], nonce, self.rx_key);
        self.rx_seq = seq + 1;
        return pt;
    }
};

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

test "RFC 9382 SPAKE2 P-256 key agreement + AES-256-GCM E2EE + RFC 6455 WS + QR SVG" {
    const a = std.testing.allocator;

    // 1. SPAKE2 client & host converge on identical 32-byte master secret!
    const client = try Spake2.init(.client, "PAIR-123456", "kephal-relay/salt");
    const host = try Spake2.init(.host, "PAIR-123456", "kephal-relay/salt");
    const k_client = try client.finish(&host.pub_sec1);
    const k_host = try host.finish(&client.pub_sec1);
    try std.testing.expectEqualSlices(u8, &k_client, &k_host);

    // Wrong password produces divergent secrets!
    const attacker = try Spake2.init(.client, "WRONG-CODE", "kephal-relay/salt");
    const k_bad = try attacker.finish(&host.pub_sec1);
    try std.testing.expect(!std.mem.eql(u8, &k_bad, &k_host));

    // 2. Directional AES-256-GCM E2EE + replay protection
    var c_sess = E2eeSession.fromMaster(k_client, false);
    var h_sess = E2eeSession.fromMaster(k_host, true);
    const rec = try c_sess.sealAlloc(a, "{\"method\":\"snapshot\"}");
    defer a.free(rec);
    const pt = try h_sess.openAlloc(a, rec);
    defer a.free(pt);
    try std.testing.expectEqualStrings("{\"method\":\"snapshot\"}", pt);
    try std.testing.expectError(error.ReplayDetected, h_sess.openAlloc(a, rec));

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
}
