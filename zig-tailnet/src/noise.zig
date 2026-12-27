//! Noise IK transcript operations used by the TS2021 client and WireGuard.
//! Protocols supply their own prologue, pattern and transport counter format.
//! All cryptographic primitives are Zig standard library implementations.
const std = @import("std");
pub const Key = [32]u8;
pub const X = std.crypto.dh.X25519;
pub const Aead = std.crypto.aead.chacha_poly.ChaCha20Poly1305;
const Hash = std.crypto.hash.blake2.Blake2s256;
const Kdf = std.crypto.kdf.hkdf.Hkdf(std.crypto.auth.hmac.Hmac(Hash));

pub fn secret(io: std.Io) !Key {
    var k: Key = undefined;
    try io.randomSecure(&k);
    // The wire representation of a Tailscale private key is already clamped.
    k[0] &= 248;
    k[31] = (k[31] & 127) | 64;
    return k;
}

pub fn hash(parts: []const []const u8) Key {
    var h = Hash.init(.{});
    for (parts) |part| h.update(part);
    return h.finalResult();
}

pub fn derive(comptime n: usize, ck: Key, input: []const u8) [n]Key {
    var out: [n]Key = undefined;
    var prk = Kdf.extract(&ck, input);
    defer std.crypto.secureZero(u8, &prk);
    Kdf.expand(std.mem.asBytes(&out), "", prk);
    return out;
}

pub const Handshake = struct {
    h: Key,
    ck: Key,

    pub fn init(comptime name: []const u8, prologue: []const u8, remote: Key) Handshake {
        const ck = hash(&.{name});
        var s = Handshake{ .h = ck, .ck = ck };
        s.mix(prologue);
        s.mix(&remote);
        return s;
    }

    pub fn mix(self: *Handshake, b: []const u8) void {
        self.h = hash(&.{ &self.h, b });
    }

    pub fn dh(self: *Handshake, priv: Key, pubkey: Key) !Key {
        var value = try X.scalarmult(priv, pubkey);
        defer std.crypto.secureZero(u8, &value);
        const keys = derive(2, self.ck, &value);
        self.ck = keys[0];
        return keys[1];
    }

    pub fn encrypt(self: *Handshake, k: Key, dest: []u8, data: []const u8) void {
        const n = data.len;
        std.debug.assert(dest.len == n + Aead.tag_length);
        Aead.encrypt(dest[0..n], dest[n..][0..16], data, &self.h, @splat(0), k);
        self.mix(dest);
    }

    pub fn decrypt(self: *Handshake, k: Key, dest: []u8, data: []const u8) !void {
        const n = dest.len;
        if (data.len != n + Aead.tag_length) return error.InvalidLength;
        try Aead.decrypt(dest, data[0..n], data[n..][0..16].*, &self.h, @splat(0), k);
        self.mix(data);
    }

    pub fn split(self: *const Handshake) [2]Key {
        return derive(2, self.ck, "");
    }
};
