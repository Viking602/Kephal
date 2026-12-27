//! Narrow, symmetric TLS 1.3 profile for Kephal-to-Kephal QUIC.
//! RFC 8446 §§4.2.11, 4.4, 7.1 and RFC 9001 §4. Only external 256-bit
//! random PSKs, psk_dhe_ke, X25519, AES_128_GCM_SHA256 and one ALPN.
//! No plaintext fallback, tickets, early data or replayable 0-RTT commands.
//! The peer must use this exact profile. Never use a password as a PSK.
const std = @import("std");
const quic = @import("shared").quic_codec;
const noise = @import("../noise.zig");
const Key = noise.Key;
const Crypto = std.crypto;
const Hash = Crypto.hash.sha2.Sha256;
const Hmac = Crypto.auth.hmac.sha2.HmacSha256;
const Kdf = Crypto.kdf.hkdf.HkdfSha256;
const Str = []const u8;
const Tls = @This();
const zero: Key = @splat(0);
const alpn = "kephal-rpc/1";
const alpn_encoded = "\x00\x10\x00\x0f\x00\x0d\x0c" ++ alpn;
const version = "\x03\x03";
const key_share = "\x00\x1d\x00\x20";
const client_prefix = "\x00\x00\x02\x13\x01\x01\x00";
const client_versions = "\x00\x2b\x00\x03\x02\x03\x04" ++
    "\x00\x0a\x00\x04\x00\x02\x00\x1d" ++
    "\x00\x0d\x00\x08\x00\x06\x08\x07\x04\x03\x08\x04" ++
    "\x00\x33\x00\x26\x00\x24" ++ key_share;
const client_psk = "\x00\x2d\x00\x02\x01\x01" ++
    "\x00\x29\x00\x3b\x00\x16\x00\x10";
const server_versions = "\x00\x2b\x00\x02\x03\x04\x00\x33\x00\x24" ++ key_share;
const chosen_psk = "\x00\x29\x00\x02\x00\x00";
const empty_hash = blk: {
    @setEvalBranchQuota(10000);
    break :blk hash("");
};

stage: enum { client_hello, server_hello, extensions, server_finished, client_finished, done },
ephemeral: Key,
early: Key,
identity: [16]u8,
transcript: Hash = Hash.init(.{}),
handshake: Key = zero,
client_hs: Key = zero,
server_hs: Key = zero,
client_ap: Key = zero,
server_ap: Key = zero,

fn hash(bytes: Str) Key {
    var result: Key = undefined;
    Hash.hash(bytes, &result, .{});
    return result;
}

fn derive(k: Key, label: Str, context: Str) Key {
    return Crypto.tls.hkdfExpandLabel(Kdf, k, label, context, 32);
}

fn finished(k: Key, transcript_hash: Key) Key {
    return Crypto.tls.hmac(Hmac, &transcript_hash, derive(k, "finished", ""));
}

fn digest(self: *const Tls) Key {
    var copy = self.transcript;
    return copy.finalResult();
}

fn binder(self: *const Tls, truncated: Str) Key {
    return finished(derive(self.early, "ext binder", &empty_hash), hash(truncated));
}

pub fn init(io: std.Io, psk: Key, server: bool) !Tls {
    if (std.mem.allEqual(u8, &psk, 0)) return error.MissingIdentity;
    const early = Kdf.extract(&zero, &psk);
    return .{
        .stage = if (server) .client_hello else .server_hello,
        .ephemeral = try noise.secret(io),
        .early = early,
        .identity = derive(early, "kephal identity", "")[0..16].*,
    };
}

pub fn wipe(self: *Tls) void {
    std.crypto.secureZero(u8, std.mem.asBytes(self));
    self.stage = .done;
}

fn install(conn: anytype, level: quic.crypto.Level, tx: Key, rx: Key) !void {
    const send = try quic.crypto.Secret.init(&tx);
    const recv = try quic.crypto.Secret.init(&rx);
    try conn.installSecret(level, .send, &send, .aes_128_gcm_sha256);
    try conn.installSecret(level, .receive, &recv, .aes_128_gcm_sha256);
}

fn handshakeKeys(self: *Tls, conn: anytype, pubkey: Key, server: bool) !void {
    var shared = try noise.X.scalarmult(self.ephemeral, pubkey);
    defer std.crypto.secureZero(u8, &shared);
    self.handshake = Kdf.extract(&derive(self.early, "derived", &empty_hash), &shared);
    std.crypto.secureZero(u8, &self.early);
    std.crypto.secureZero(u8, &self.ephemeral);
    const h = self.digest();
    self.client_hs = derive(self.handshake, "c hs traffic", &h);
    self.server_hs = derive(self.handshake, "s hs traffic", &h);
    if (server) try install(conn, .handshake, self.server_hs, self.client_hs) else try install(conn, .handshake, self.client_hs, self.server_hs);
}

fn applicationKeys(self: *Tls) void {
    var master = Kdf.extract(&derive(self.handshake, "derived", &empty_hash), &zero);
    defer std.crypto.secureZero(u8, &master);
    const h = self.digest();
    self.client_ap = derive(master, "c ap traffic", &h);
    self.server_ap = derive(master, "s ap traffic", &h);
}

// Only local data with QUIC parameters bounded by the codec is encoded.
const Builder = struct {
    buf: [2048]u8 = undefined,
    len: usize = 4,
    extensions: usize = 0,

    fn add(b: *Builder, data: Str) void {
        @memcpy(b.buf[b.len..][0..data.len], data);
        b.len += data.len;
    }

    fn hello(b: *Builder, io: std.Io, fields: Str) !void {
        b.add(version);
        try io.randomSecure(b.buf[b.len..][0..32]);
        b.len += 32;
        b.add(fields);
        b.begin();
    }

    fn begin(b: *Builder) void {
        b.extensions = b.len;
        b.len += 2;
    }

    fn params(b: *Builder, raw: Str) void {
        std.debug.assert(raw.len <= 1024);
        b.add(alpn_encoded);
        b.add("\x00\x39");
        std.mem.writeInt(u16, b.buf[b.len..][0..2], @intCast(raw.len), .big);
        b.len += 2;
        b.add(raw);
    }

    fn end(b: *Builder, kind: u8) []u8 {
        b.buf[0] = kind;
        std.mem.writeInt(u24, b.buf[1..4], @intCast(b.len - 4), .big);
        if (b.extensions != 0) std.mem.writeInt(u16, b.buf[b.extensions..][0..2], @intCast(b.len - b.extensions - 2), .big);
        return b.buf[0..b.len];
    }
};

const Reader = struct {
    rest: Str,

    fn take(r: *Reader, comptime len: usize) ![len]u8 {
        if (r.rest.len < len) return error.MalformedHandshake;
        const v = r.rest[0..len].*;
        r.rest = r.rest[len..];
        return v;
    }

    fn expect(r: *Reader, bytes: Str) !void {
        if (!std.mem.startsWith(u8, r.rest, bytes)) return error.UnexpectedHandshake;
        r.rest = r.rest[bytes.len..];
    }

    fn list(r: *Reader) !Str {
        const n = std.mem.readInt(u16, &try r.take(2), .big);
        if (r.rest.len < n) return error.MalformedHandshake;
        const bytes = r.rest[0..n];
        r.rest = r.rest[n..];
        return bytes;
    }

    fn begin(r: *Reader) !void {
        const ext = try r.list();
        try r.end();
        r.rest = ext;
    }

    fn hello(r: *Reader, fields: Str) !void {
        try r.expect(version);
        _ = try r.take(32);
        try r.expect(fields);
        try r.begin();
    }

    fn params(r: *Reader) !Str {
        try r.expect(alpn_encoded ++ "\x00\x39");
        return r.list();
    }

    fn end(r: *Reader) !void {
        if (r.rest.len != 0) return error.TrailingHandshakeData;
    }
};

fn queue(self: *Tls, conn: anytype, level: quic.crypto.Level, bytes: Str) !void {
    try conn.cryptoIn(level, bytes);
    self.transcript.update(bytes);
}

pub fn clientHello(self: *Tls, io: std.Io, conn: anytype) !void {
    var b: Builder = .{};
    try b.hello(io, client_prefix);
    b.add(client_versions);
    b.add(&noise.X.recoverPublicKey(self.ephemeral));
    var storage: [1024]u8 = undefined;
    b.params(try conn.localTransportParameters(&storage));
    b.add(client_psk);
    b.add(&self.identity);
    b.add("\x00\x00\x00\x00");
    const partial = b.len;
    b.add("\x00\x21\x20");
    b.add(&zero);
    const packet = b.end(1);
    packet[partial + 3 ..][0..32].* = self.binder(packet[0..partial]);
    try self.queue(conn, .initial, packet);
}

fn sendFinished(self: *Tls, conn: anytype, k: Key) !void {
    var b: Builder = .{};
    b.add(&finished(k, self.digest()));
    try self.queue(conn, .handshake, b.end(20));
}

fn verifyFinished(self: *Tls, r: *Reader, k: Key) !void {
    const mac = try r.take(32);
    try r.end();
    if (!Crypto.timing_safe.eql(Key, mac, finished(k, self.digest()))) return error.InvalidFinished;
}

fn process(self: *Tls, io: std.Io, conn: anytype, bytes: Str) !void {
    var r = Reader{ .rest = bytes[4..] };
    switch (self.stage) {
        .client_hello => {
            if (bytes[0] != 1) return error.UnexpectedHandshake;
            try r.hello(client_prefix);
            try r.expect(client_versions);
            const pubkey = try r.take(32);
            const params = try r.params();
            try r.expect(client_psk);
            const identity = try r.take(16);
            try r.expect("\x00\x00\x00\x00\x00\x21\x20");
            const mac = try r.take(32);
            try r.end();
            if (!Crypto.timing_safe.eql([16]u8, self.identity, identity) or
                !Crypto.timing_safe.eql(Key, mac, self.binder(bytes[0 .. bytes.len - 35]))) return error.InvalidBinder;
            try conn.transportParametersIn(params);
            self.transcript.update(bytes);
            var hello: Builder = .{};
            try hello.hello(io, "\x00\x13\x01\x00");
            hello.add(server_versions);
            hello.add(&noise.X.recoverPublicKey(self.ephemeral));
            hello.add(chosen_psk);
            try self.queue(conn, .initial, hello.end(2));
            try self.handshakeKeys(conn, pubkey, true);
            var ext: Builder = .{};
            ext.begin();
            var storage: [1024]u8 = undefined;
            ext.params(try conn.localTransportParameters(&storage));
            try self.queue(conn, .handshake, ext.end(8));
            try self.sendFinished(conn, self.server_hs);
            self.applicationKeys();
            self.stage = .client_finished;
        },
        .server_hello => {
            if (bytes[0] != 2) return error.UnexpectedHandshake;
            try r.hello("\x00\x13\x01\x00");
            try r.expect(server_versions);
            const pubkey = try r.take(32);
            try r.expect(chosen_psk);
            try r.end();
            self.transcript.update(bytes);
            try self.handshakeKeys(conn, pubkey, false);
            self.stage = .extensions;
        },
        .extensions => {
            if (bytes[0] != 8) return error.UnexpectedHandshake;
            try r.begin();
            const params = try r.params();
            try r.end();
            try conn.transportParametersIn(params);
            self.transcript.update(bytes);
            self.stage = .server_finished;
        },
        .server_finished => {
            if (bytes[0] != 20) return error.UnexpectedHandshake;
            try self.verifyFinished(&r, self.server_hs);
            self.transcript.update(bytes);
            self.applicationKeys();
            try self.sendFinished(conn, self.client_hs);
            try install(conn, .one_rtt, self.client_ap, self.server_ap);
            self.wipe();
        },
        .client_finished => {
            if (bytes[0] != 20) return error.UnexpectedHandshake;
            try self.verifyFinished(&r, self.client_hs);
            try install(conn, .one_rtt, self.server_ap, self.client_ap);
            conn.confirmHandshake();
            self.wipe();
        },
        .done => return error.UnexpectedHandshake,
    }
}

/// Advance by complete handshake messages. Consume the old level *before*
/// installing higher secrets, per RFC 9001 §4.1.3.
pub fn advance(self: *Tls, io: std.Io, conn: anytype) !void {
    while (self.stage != .done) {
        const level: quic.crypto.Level = switch (self.stage) {
            .client_hello, .server_hello => .initial,
            else => .handshake,
        };
        const bytes = conn.cryptoOut(level);
        if (bytes.len < 4) return;
        const n: usize = 4 + @as(usize, std.mem.readInt(u24, bytes[1..4], .big));
        if (n > 2048) return error.MessageTooLarge;
        if (bytes.len < n) return;
        var buf: [2048]u8 = undefined;
        @memcpy(buf[0..n], bytes[0..n]);
        conn.cryptoConsumed(level, n);
        try self.process(io, conn, buf[0..n]);
    }
}
