//! WireGuard v1, userspace peer state. The owner serializes calls, allocates
//! unique random indices across its peers and supplies a monotonic ms clock.
//! https://www.wireguard.com/protocol/
const std = @import("std");
const noise = @import("../noise.zig");
const Key = noise.Key;
const X = noise.X;
const H = noise.Handshake;
const Aead = noise.Aead;
const Str = []const u8;
const Tag = [16]u8;
const Time = [12]u8;
const write = std.mem.writeInt;
const read = std.mem.readInt;
const mtu = @import("../netstack/ip.zig").mtu;
pub const max_size = mtu + 32;
const reject_after_ms = 180_000;
const reject_after_messages = std.math.maxInt(u64) - 8192;
const Peer = @This();

remote: Key,
last_timestamp: Time = @splat(0),
last_accepted: ?u64 = null,
pending: ?Pending = null,
next: ?Session = null,
current: ?Session = null,
previous: ?Session = null,
mac: ?struct { index: u32, value: Tag } = null,
cookie: ?struct { value: Tag, time: u64 } = null,

const Pending = struct {
    ephemeral: Key,
    state: H,
    index: u32,
    time: u64,
};

const Window = struct {
    highest: u64 = 0,
    bits: [128]u64 = @splat(0),

    // Called only after authenticating the untrusted counter.
    fn accept(w: *Window, n: u64) bool {
        if (n >= reject_after_messages or w.highest -| n >= 8128) return false;
        const word = n / 64;
        if (n > w.highest) {
            const count = @min(word - w.highest / 64, 128);
            for (0..count) |i| w.bits[@intCast((word - i) % 128)] = 0;
            w.highest = n;
        }
        const mask = @as(u64, 1) << @truncate(n);
        const slot = &w.bits[@intCast(word % 128)];
        if (slot.* & mask != 0) return false;
        slot.* |= mask;
        return true;
    }
};

const Session = struct {
    tx: Key,
    rx: Key,
    local: u32,
    remote: u32,
    time: u64,
    initiator: bool,
    send_count: u64 = 0,
    replay: Window = .{},

    fn valid(s: *const Session, now: u64) bool {
        return now -| s.time < reject_after_ms;
    }
};

fn clear(opt: anytype) void {
    if (opt.*) |*v| std.crypto.secureZero(u8, std.mem.asBytes(v));
    opt.* = null;
}

pub fn wipe(self: *Peer) void {
    clear(&self.pending);
    clear(&self.current);
    clear(&self.previous);
    clear(&self.next);
    clear(&self.cookie);
    self.mac = null;
}

pub fn expire(self: *Peer, now: u64) void {
    if (self.pending) |*p| if (now -| p.time >= 90_000) {
        clear(&self.pending);
    };
    inline for (.{ &self.previous, &self.current, &self.next }) |slot| {
        if (slot.*) |*s| if (!s.valid(now)) {
            clear(slot);
        };
    }
    if (self.cookie) |c| if (now -| c.time >= 120_000) {
        clear(&self.cookie);
    };
}

pub fn canSend(self: *const Peer, now: u64) bool {
    const s = &(self.current orelse return false);
    return s.valid(now) and s.send_count < reject_after_messages;
}

pub fn needsHandshake(self: *const Peer, now: u64) bool {
    if (self.pending) |*p| if (now -| p.time < 5000) return false;
    if (!self.canSend(now)) return true;
    const s = &self.current.?;
    return (s.initiator and now -| s.time >= 120_000) or s.send_count >= 1 << 60;
}

pub fn hasIndex(self: *const Peer, index: u32) bool {
    if (self.pending) |*p| if (p.index == index) return true;
    inline for (.{ &self.previous, &self.current, &self.next }) |slot| {
        if (slot.*) |*s| if (s.local == index) return true;
    }
    return false;
}

fn initial(key: Key, ephemeral: Key) H {
    var s = H.init("Noise_IKpsk2_25519_ChaChaPoly_BLAKE2s", "WireGuard v1 zx2c4 Jason@zx2c4.com", key);
    mixEphemeral(&s, ephemeral);
    return s;
}

fn mixEphemeral(s: *H, ephemeral: Key) void {
    s.ck = noise.derive(1, s.ck, &ephemeral)[0];
    s.mix(&ephemeral);
}

fn mixPsk(s: *H) Key {
    const keys = noise.derive(3, s.ck, &@as(Key, @splat(0)));
    s.ck = keys[0];
    s.mix(&keys[1]);
    return keys[2];
}

fn tag(data: Str, key: Str) Tag {
    var out: Tag = undefined;
    std.crypto.hash.blake2.Blake2s128.hash(data, &out, .{ .key = key });
    return out;
}

fn checkMac(data: Str, key: Key) !void {
    const n = data.len - 32;
    const expected = tag(data[0..n], &noise.hash(&.{ "mac1----", &key }));
    if (!std.crypto.timing_safe.eql(Tag, expected, data[n..][0..16].*)) return error.InvalidMac;
}

fn addMacs(self: *Peer, data: []u8, now: u64) void {
    const n = data.len - 32;
    const m = tag(data[0..n], &noise.hash(&.{ "mac1----", &self.remote }));
    self.mac = .{ .index = read(u32, data[4..8], .little), .value = m };
    data[n..][0..16].* = m;
    @memset(data[n + 16 ..], 0);
    if (self.cookie) |c| if (now -| c.time < 120_000) {
        data[n + 16 ..][0..16].* = tag(data[0 .. n + 16], &c.value);
    };
}

pub fn consumeCookie(self: *Peer, data: Str, now: u64) !void {
    const m = self.mac orelse return error.UnknownIndex;
    if (data.len != 64 or read(u32, data[0..4], .little) != 3 or
        read(u32, data[4..8], .little) != m.index) return error.InvalidPacket;
    const key = noise.hash(&.{ "cookie--", &self.remote });
    var value: Tag = undefined;
    try std.crypto.aead.chacha_poly.XChaCha20Poly1305.decrypt(&value, data[32..48], data[48..64].*, &m.value, data[8..32].*, key);
    self.cookie = .{ .value = value, .time = now };
}

fn timestamp(io: std.Io) Time {
    const ns = std.Io.Timestamp.now(io, .real).toNanoseconds();
    var out: Time = undefined;
    write(u64, out[0..8], 0x400000000000000a + @as(u64, @intCast(@divFloor(ns, std.time.ns_per_s))), .big);
    write(u32, out[8..12], @as(u32, @intCast(@mod(ns, std.time.ns_per_s))) & 0xff000000, .big);
    return out;
}

pub fn initiate(self: *Peer, io: std.Io, private: Key, index: u32, now: u64) ![148]u8 {
    var out: [148]u8 = undefined;
    write(u32, out[0..4], 1, .little);
    write(u32, out[4..8], index, .little);
    const e = try noise.secret(io);
    out[8..40].* = X.recoverPublicKey(e);
    var s = initial(self.remote, out[8..40].*);
    const k = try s.dh(e, self.remote);
    s.encrypt(k, out[40..88], &X.recoverPublicKey(private));
    const k2 = try s.dh(private, self.remote);
    s.encrypt(k2, out[88..116], &timestamp(io));
    self.addMacs(&out, now);
    clear(&self.pending);
    self.pending = .{ .ephemeral = e, .state = s, .index = index, .time = now };
    return out;
}

pub const Initiation = struct {
    sender: Key,
    ephemeral: Key,
    stamp: Time,
    index: u32,
    state: H,
};

/// Decrypt before looking up the sender in the current control-plane map.
/// Never allocate peer state for an unknown or revoked key.
pub fn inspect(private: Key, data: Str) !Initiation {
    if (data.len != 148 or read(u32, data[0..4], .little) != 1) return error.InvalidPacket;
    const public = X.recoverPublicKey(private);
    try checkMac(data, public);
    const e = data[8..40].*;
    var s = initial(public, e);
    const k = try s.dh(private, e);
    var sender: Key = undefined;
    try s.decrypt(k, &sender, data[40..88]);
    const k2 = try s.dh(private, sender);
    var stamp: Time = undefined;
    try s.decrypt(k2, &stamp, data[88..116]);
    return .{ .sender = sender, .ephemeral = e, .stamp = stamp, .index = read(u32, data[4..8], .little), .state = s };
}

pub fn respond(self: *Peer, io: std.Io, init: Initiation, index: u32, now: u64) ![92]u8 {
    if (!std.mem.eql(u8, &self.remote, &init.sender)) return error.UnknownPeer;
    if (std.mem.order(u8, &init.stamp, &self.last_timestamp) != .gt) return error.Replay;
    if (self.last_accepted) |at| if (now -| at < 20) return error.TooFrequent;
    var out: [92]u8 = undefined;
    write(u32, out[0..4], 2, .little);
    write(u32, out[4..8], index, .little);
    write(u32, out[8..12], init.index, .little);
    var e = try noise.secret(io);
    defer std.crypto.secureZero(u8, &e);
    out[12..44].* = X.recoverPublicKey(e);
    var s = init.state;
    mixEphemeral(&s, out[12..44].*);
    _ = try s.dh(e, init.ephemeral);
    _ = try s.dh(e, self.remote);
    const k = mixPsk(&s);
    s.encrypt(k, out[44..60], "");
    const keys = s.split();
    self.addMacs(&out, now);
    self.last_timestamp = init.stamp;
    self.last_accepted = now;
    clear(&self.next);
    self.next = .{ .tx = keys[1], .rx = keys[0], .local = index, .remote = init.index, .time = now, .initiator = false };
    return out;
}

fn promote(self: *Peer, session: Session) void {
    clear(&self.previous);
    self.previous = self.current;
    self.current = session;
    clear(&self.next);
}

pub fn finish(self: *Peer, private: Key, data: Str, now: u64) !void {
    const p = self.pending orelse return error.UnknownIndex;
    if (now -| p.time >= 90_000) return error.Expired;
    if (data.len != 92 or read(u32, data[0..4], .little) != 2 or
        read(u32, data[8..12], .little) != p.index) return error.InvalidPacket;
    try checkMac(data, X.recoverPublicKey(private));
    var s = p.state;
    const e = data[12..44].*;
    mixEphemeral(&s, e);
    _ = try s.dh(p.ephemeral, e);
    _ = try s.dh(private, e);
    const k = mixPsk(&s);
    try s.decrypt(k, &.{}, data[44..60]);
    const keys = s.split();
    self.promote(.{ .tx = keys[0], .rx = keys[1], .local = p.index, .remote = read(u32, data[4..8], .little), .time = now, .initiator = true });
    clear(&self.pending);
}

pub fn seal(self: *Peer, out: []u8, payload: Str, now: u64) !Str {
    if (!self.canSend(now)) return error.NoSession;
    const s = &self.current.?;
    const len = std.mem.alignForward(usize, payload.len, 16);
    if (len > mtu or out.len < len + 32) return error.PacketTooLarge;
    write(u32, out[0..4], 4, .little);
    write(u32, out[4..8], s.remote, .little);
    write(u64, out[8..16], s.send_count, .little);
    s.send_count += 1;
    const nonce = @as([4]u8, @splat(0)) ++ out[8..16].*;
    const plain = out[16..][0..len];
    @memcpy(plain[0..payload.len], payload);
    @memset(plain[payload.len..], 0);
    Aead.encrypt(plain, out[16 + len ..][0..16], plain, "", nonce, s.tx);
    return out[0 .. len + 32];
}

/// Return authenticated padded IP packet. The UDP decoder checks IP length,
/// source ownership and checksums separately. An empty payload is a keepalive.
pub fn open(self: *Peer, out: []u8, data: Str, now: u64) !Str {
    if (data.len < 32 or data.len > max_size or read(u32, data[0..4], .little) != 4) return error.InvalidPacket;
    const len = data.len - 32;
    if (out.len < len) return error.PacketTooLarge;
    const index = read(u32, data[4..8], .little);
    const count = read(u64, data[8..16], .little);
    const nonce = @as([4]u8, @splat(0)) ++ data[8..16].*;
    inline for (.{ &self.next, &self.current, &self.previous }, 0..) |slot, i| {
        if (slot.*) |*s| if (s.local == index) {
            if (!s.valid(now) or count >= reject_after_messages) return error.Expired;
            try Aead.decrypt(out[0..len], data[16..][0..len], data[16 + len ..][0..16].*, "", nonce, s.rx);
            if (!s.replay.accept(count)) return error.Replay;
            if (i == 0) self.promote(s.*);
            return out[0..len];
        };
    }
    return error.UnknownIndex;
}

test "session confirmation, replay, authenticated reordering and key expiry" {
    const t = std.testing;
    const a = try noise.secret(t.io);
    const b = try noise.secret(t.io);
    var one = Peer{ .remote = X.recoverPublicKey(b) };
    defer one.wipe();
    var two = Peer{ .remote = X.recoverPublicKey(a) };
    defer two.wipe();
    const first = try one.initiate(t.io, a, 1, 10);
    const init = try inspect(b, &first);
    var second = try two.respond(t.io, init, 2, 20);
    try t.expectError(error.Replay, two.respond(t.io, init, 3, 50));
    try t.expect(!two.canSend(25));
    second[44] ^= 1;
    try t.expectError(error.InvalidMac, one.finish(a, &second, 30));
    second[44] ^= 1;
    try one.finish(a, &second, 30);
    var buf: [max_size]u8 = undefined;
    var other: [max_size]u8 = undefined;
    var out: [mtu]u8 = undefined;
    const p = try one.seal(&buf, "hello", 40);
    const q = try one.seal(&other, "", 50);
    try t.expectEqual(0, (try two.open(&out, q, 60)).len);
    buf[10] ^= 1;
    try t.expectError(error.AuthenticationFailed, two.open(&out, p, 61));
    buf[10] ^= 1;
    try t.expectEqualStrings("hello", (try two.open(&out, p, 70))[0..5]);
    try t.expectError(error.Replay, two.open(&out, p, 71));
    const r = try two.seal(&buf, "ack", 80);
    try t.expectEqualStrings("ack", (try one.open(&out, r, 90))[0..3]);
    try t.expect(one.needsHandshake(121000));
    one.expire(181000);
    try t.expect(!one.canSend(181000));
}

test "sliding replay window across word and ring boundaries" {
    const t = std.testing;
    var w: Window = .{};
    for ([_]u64{ 0, 63, 64, 100, 99, 8191, 8192, 65, 123456 }) |i| {
        try t.expect(w.accept(i));
        try t.expect(!w.accept(i));
    }
    try t.expect(!w.accept(99));
    try t.expect(!w.accept(reject_after_messages));
}
