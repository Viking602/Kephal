//! Authenticated endpoint discovery. CallMeMaybe is accepted only over
//! DERP. Only a fresh, matching, direct Pong can promote an endpoint.
const std = @import("std");
const noise = @import("../noise.zig");
const Key = noise.Key;
const Box = std.crypto.nacl.Box;
const ip = @import("../netstack/ip.zig");
const Endpoint = ip.Endpoint;
const Str = []const u8;
const magic = "TS\xf0\x9f\x92\xac";
pub const Tx = [12]u8;
pub const limit = 16;
pub const Candidates = struct {
    list: [limit]Endpoint = undefined,
    count: u8 = 0,

    pub fn items(c: *const Candidates) []const Endpoint {
        return c.list[0..c.count];
    }

    pub fn add(c: *Candidates, ep: Endpoint) void {
        if (c.count == limit or !routable(ep)) return;
        for (c.items()) |other| if (ep.eql(other)) return;
        c.list[c.count] = ep;
        c.count += 1;
    }
};

/// Never let a peer use discovery packets to reach local or overlay services.
pub fn routable(ep: Endpoint) bool {
    if (ep.port == 0 or ep.ip.isTailnet()) return false;
    if (ep.ip.is4()) {
        const a = ep.ip.raw[12..];
        return a[0] != 0 and a[0] < 224 and !(a[0] == 169 and a[1] == 254) and
            (a[0] != 127 or @import("builtin").is_test);
    }
    const a = ep.ip.raw;
    return (a[0] & 0xe0 == 0x20 or a[0] & 0xfe == 0xfc);
}

pub const Message = union(enum) {
    ping: struct { tx: Tx, node: ?Key },
    pong: struct { tx: Tx, observed: Endpoint },
    call: Candidates,
};

pub fn sender(data: Str) ?Key {
    if (data.len < 80 or !std.mem.startsWith(u8, data, magic)) return null;
    return data[6..38].*;
}

fn putEndpoint(out: *[18]u8, ep: Endpoint) void {
    out[0..16].* = ep.ip.raw;
    std.mem.writeInt(u16, out[16..18], ep.port, .big);
}

fn endpoint(data: *const [18]u8) Endpoint {
    return .{ .ip = .{ .raw = data[0..16].* }, .port = std.mem.readInt(u16, data[16..18], .big) };
}

pub const max_size = 80 + limit * 18;

pub fn seal(io: std.Io, out: *[max_size]u8, private: Key, remote: Key, message: Message) !Str {
    var body: [2 + limit * 18]u8 = undefined;
    body[1] = 0;
    const n: usize = switch (message) {
        .ping => |p| len: {
            body[0] = 1;
            body[2..14].* = p.tx;
            if (p.node) |node| body[14..46].* = node;
            break :len if (p.node == null) 14 else 46;
        },
        .pong => |p| len: {
            body[0] = 2;
            body[2..14].* = p.tx;
            putEndpoint(body[14..32], p.observed);
            break :len 32;
        },
        .call => |c| len: {
            body[0] = 3;
            for (c.items(), 0..) |ep, i| putEndpoint(body[2 + i * 18 ..][0..18], ep);
            break :len 2 + @as(usize, c.count) * 18;
        },
    };
    out[0..6].* = magic.*;
    out[6..38].* = noise.X.recoverPublicKey(private);
    try io.randomSecure(out[38..62]);
    try Box.seal(out[62 .. 78 + n], body[0..n], out[38..62].*, remote, private);
    return out[0 .. 78 + n];
}

/// Call only after resolving the advertised discovery key to a current peer.
pub fn open(bytes: Str, private: Key, remote: Key, node: Key, via_relay: bool) !Message {
    const key = sender(bytes) orelse return error.MalformedDisco;
    if (bytes.len > 1500 or !std.mem.eql(u8, &key, &remote)) return error.UnknownPeer;
    var buf: [1500]u8 = undefined;
    const p = buf[0 .. bytes.len - 78];
    try Box.open(p, bytes[62..], bytes[38..62].*, key, private);
    if (p[1] != 0) return error.UnsupportedDisco;
    switch (p[0]) {
        1 => {
            if (p.len < 14) return error.MalformedDisco;
            var claimed: ?Key = null;
            if (p.len >= 46 and !std.mem.allEqual(u8, p[14..46], 0)) {
                if (!std.mem.eql(u8, p[14..46], &node)) return error.UnknownPeer;
                claimed = p[14..46].*;
            }
            return .{ .ping = .{ .tx = p[2..14].*, .node = claimed } };
        },
        2 => {
            if (p.len < 32) return error.MalformedDisco;
            return .{ .pong = .{ .tx = p[2..14].*, .observed = endpoint(p[14..32]) } };
        },
        3 => {
            if (!via_relay or (p.len - 2) % 18 != 0) return error.MalformedDisco;
            var c: Candidates = .{};
            for (0..(p.len - 2) / 18) |i| c.add(endpoint(p[2 + i * 18 ..][0..18]));
            return .{ .call = c };
        },
        else => return error.UnsupportedDisco,
    }
}

pub const Path = struct {
    const Probe = struct { tx: Tx, addr: Endpoint, sent: u64 };
    probes: [limit]?Probe = @splat(null),
    index: usize = 0,
    verified: ?Endpoint = null,
    rtt: u64 = 0,
    valid_until: u64 = 0,

    pub fn probe(self: *Path, io: std.Io, ep: Endpoint, now: u64) !Tx {
        if (!routable(ep)) return error.InvalidEndpoint;
        for (self.probes) |probe_item| if (probe_item) |p| {
            if (ep.eql(p.addr) and now -| p.sent < 500) return error.PendingProbe;
        };
        var tx: Tx = undefined;
        try io.randomSecure(&tx);
        self.probes[self.index] = .{ .tx = tx, .addr = ep, .sent = now };
        self.index = (self.index + 1) % limit;
        return tx;
    }

    pub fn confirm(self: *Path, tx: Tx, ep: Endpoint, now: u64) bool {
        for (&self.probes) |*slot| {
            const p = slot.* orelse continue;
            if (!ep.eql(p.addr) or !std.mem.eql(u8, &p.tx, &tx)) continue;
            slot.* = null;
            const latency = now -| p.sent;
            if (latency > 4000) return false;
            if (self.direct(now) == null or self.verified.?.eql(ep) or latency < self.rtt) {
                self.verified = ep;
                self.rtt = latency;
                self.valid_until = now + 6500;
            }
            return true;
        }
        return false;
    }

    pub fn direct(self: *const Path, now: u64) ?Endpoint {
        return if (now < self.valid_until) self.verified else null;
    }
};

test "path promotion requires the correct source, nonce and deadline" {
    const t = std.testing;
    const one = Endpoint{ .ip = try .parse("192.0.2.1"), .port = 1234 };
    const two = Endpoint{ .ip = try .parse("192.0.2.2"), .port = 1234 };
    var path: Path = .{};
    const tx = try path.probe(t.io, one, 70);
    try t.expect(!path.confirm(tx, two, 80));
    try t.expect(path.direct(90) == null);
    try t.expect(path.confirm(tx, one, 100));
    try t.expect(!path.confirm(tx, one, 120));
    try t.expect(path.direct(150).?.eql(one));
    try t.expect(path.direct(6700) == null);
    const late = try path.probe(t.io, two, 6900);
    try t.expect(!path.confirm(late, two, 12000));
}

test "disco messages are peer-bound and CallMeMaybe requires DERP" {
    const t = std.testing;
    const a = try noise.secret(t.io);
    const b = try noise.secret(t.io);
    const remote = noise.X.recoverPublicKey(b);
    const local = noise.X.recoverPublicKey(a);
    var buf: [max_size]u8 = undefined;
    const ping = try seal(t.io, &buf, a, remote, .{ .ping = .{ .tx = @splat(1), .node = local } });
    try t.expectError(error.UnknownPeer, open(ping, b, local, remote, false));
    try t.expect((try open(ping, b, local, local, false)) == .ping);
    var c: Candidates = .{};
    c.add(.{ .ip = try .parse("192.0.2.11"), .port = 2345 });
    c.add(.{ .ip = try .parse("100.100.100.100"), .port = 2345 });
    const call = try seal(t.io, &buf, a, remote, .{ .call = c });
    try t.expectError(error.MalformedDisco, open(call, b, local, local, false));
    const reply = try open(call, b, local, local, true);
    try t.expectEqual(1, reply.call.count);
    try t.expect(reply.call.items()[0].eql(c.items()[0]));
}
