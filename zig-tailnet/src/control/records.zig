//! Tailscale controlbase transport. One stream, independently sequenced
//! directions. An invalid record permanently closes the receiving direction.
const std = @import("std");
const noise = @import("../noise.zig");
const Key = noise.Key;
const Aead = noise.Aead;
const X = noise.X;

pub const Handshake = struct {
    ephemeral: Key,
    state: noise.Handshake,
    initial: [101]u8,
    used: bool = false,

    pub fn start(io: std.Io, version: u16, machine: Key, server: Key) !Handshake {
        var buf: [64]u8 = undefined;
        const prologue = try std.fmt.bufPrint(&buf, "Tailscale Control Protocol v{d}", .{version});
        var h: Handshake = .{
            .ephemeral = try noise.secret(io),
            .state = .init("Noise_IK_25519_ChaChaPoly_BLAKE2s", prologue, server),
            .initial = undefined,
        };
        std.mem.writeInt(u16, h.initial[0..2], version, .big);
        h.initial[2..5].* = .{ 1, 0, 96 };
        h.initial[5..37].* = X.recoverPublicKey(h.ephemeral);
        h.state.mix(h.initial[5..37]);
        h.state.encrypt(try h.state.dh(h.ephemeral, server), h.initial[37..85], &X.recoverPublicKey(machine));
        h.state.encrypt(try h.state.dh(machine, server), h.initial[85..], "");
        return h;
    }

    pub fn finish(h: *Handshake, machine: Key, reply: *const [51]u8) !Session {
        if (h.used) return error.HandshakeReused;
        h.used = true;
        defer std.crypto.secureZero(u8, &h.ephemeral);
        defer std.crypto.secureZero(u8, &h.state.ck);
        if (!std.mem.eql(u8, reply[0..3], &.{ 2, 0, 48 })) return error.BadControlReply;
        const peer = reply[3..35].*;
        h.state.mix(&peer);
        _ = try h.state.dh(h.ephemeral, peer);
        try h.state.decrypt(try h.state.dh(machine, peer), &.{}, reply[35..]);
        const keys = h.state.split();
        return .{ .tx = .{ .key = keys[0] }, .rx = .{ .key = keys[1] } };
    }
};

const Direction = struct {
    key: Key,
    count: u64 = 0,
    const exhausted = std.math.maxInt(u64);

    fn next(d: *Direction) ![12]u8 {
        if (d.count == exhausted) return error.SessionClosed;
        var b: [12]u8 = @splat(0);
        std.mem.writeInt(u64, b[4..], d.count, .big);
        d.count += 1;
        return b;
    }
};

pub const Session = struct {
    tx: Direction,
    rx: Direction,
    input: [4096]u8 = undefined,
    start: usize = 0,
    end: usize = 0,

    pub fn deinit(s: *Session) void {
        std.crypto.secureZero(u8, std.mem.asBytes(s));
    }

    pub fn write(s: *Session, w: *std.Io.Writer, bytes: []const u8) !void {
        var buf: [4096]u8 = undefined;
        var data = bytes;
        errdefer s.tx.count = Direction.exhausted;
        while (data.len != 0) {
            const n: usize = @min(data.len, buf.len - 19);
            buf[0] = 4;
            std.mem.writeInt(u16, buf[1..3], @intCast(n + 16), .big);
            Aead.encrypt(buf[3..][0..n], buf[3 + n ..][0..16], data[0..n], "", try s.tx.next(), s.tx.key);
            try w.writeAll(buf[0 .. n + 19]);
            data = data[n..];
        }
    }

    fn receive(s: *Session, r: *std.Io.Reader) !void {
        if (s.rx.count == Direction.exhausted) return error.SessionClosed;
        errdefer s.rx.count = Direction.exhausted;
        if (try r.takeByte() != 4) return error.BadControlRecord;
        const len = try r.takeInt(u16, .big);
        if (len < 16 or len > 4093) return error.BadControlRecord;
        try r.readSliceAll(s.input[0..len]);
        const n = len - 16;
        try Aead.decrypt(s.input[0..n], s.input[0..n], s.input[n..][0..16].*, "", try s.rx.next(), s.rx.key);
        s.start = 0;
        s.end = n;
    }

    pub fn read(s: *Session, r: *std.Io.Reader, dest: []u8) !void {
        var out = dest;
        while (out.len != 0) {
            if (s.start == s.end) try s.receive(r);
            const n = @min(s.end - s.start, out.len);
            @memcpy(out[0..n], s.input[s.start..][0..n]);
            s.start += n;
            out = out[n..];
        }
    }
};

test "control records span boundaries and reject modified records" {
    var s: Session = .{ .tx = .{ .key = @splat(9) }, .rx = .{ .key = @splat(9) } };
    const msg: [9100]u8 = @splat(0x75);
    var buffer: [10000]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    try s.write(&out, &msg);
    var r = std.Io.Reader.fixed(out.buffered());
    var result: [msg.len]u8 = undefined;
    try s.read(&r, result[0..4050]);
    try s.read(&r, result[4050..]);
    try std.testing.expectEqualSlices(u8, &msg, &result);
    s.rx.count = 0;
    buffer[5] ^= 1;
    r = .fixed(out.buffered());
    try std.testing.expectError(error.AuthenticationFailed, s.read(&r, result[0..1]));
    try std.testing.expectError(error.SessionClosed, s.read(&r, result[0..1]));
}

test "control handshake fails closed on invalid peers" {
    const machine = try noise.secret(std.testing.io);
    try std.testing.expectError(error.IdentityElement, Handshake.start(std.testing.io, 120, machine, @splat(0)));
    var client = try Handshake.start(std.testing.io, 120, machine, X.recoverPublicKey(try noise.secret(std.testing.io)));
    try std.testing.expectError(error.BadControlReply, client.finish(machine, &@splat(0)));
    try std.testing.expectError(error.HandshakeReused, client.finish(machine, &@splat(0)));
}
