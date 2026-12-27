//! One bidirectional QUIC stream for commands and receipts, another for
//! bulk reads. Stream 0 remains compatible with single-stream endpoints.
const std = @import("std");
const quic = @import("shared").quic_codec;
const Tls = @import("tls.zig");
const Key = @import("../noise.zig").Key;
const Session = @This();
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Io = std.Io;
pub const mtu = @import("../netstack/ip.zig").max_payload;
pub const Cid = [12]u8;
const Conn = quic.Connection(.{
    .datagram_octets = mtu,
    .streams_max = 2,
    .stream_receive_octets = 128 << 10,
    .stream_send_octets = 128 << 10,
    .connection_receive_octets = 256 << 10,
    .sent_max = 160,
    .crypto_octets = 4096,
});
const handshake_ns = 15000 * std.time.ns_per_ms;

io: Io,
cid: Cid,
initial: Cid,
server: bool,
origin: u64,
tls: Tls,
conn: Conn = undefined,

pub const Header = struct {
    dest: Cid,
    initial: bool,
};

pub fn header(data: Str) !Header {
    const pkt = try quic.packet.parse(data, @sizeOf(Cid));
    const id = pkt.header.destination();
    if (id.bytes().len != @sizeOf(Cid)) return error.InvalidConnectionId;
    return .{ .dest = id.bytes()[0..@sizeOf(Cid)].*, .initial = pkt.header == .initial and data.len >= 1200 };
}

pub fn create(a: Allocator, io: Io, psk: Key, server_initial: ?Cid, now_ns: u64) !*Session {
    return createWithLimit(a, io, psk, server_initial, now_ns, 2);
}

fn createWithLimit(a: Allocator, io: Io, psk: Key, server_initial: ?Cid, now_ns: u64, server_bidi: u32) !*Session {
    const s = try a.create(Session);
    errdefer a.destroy(s);
    const server = server_initial != null;
    var src: Cid = undefined;
    var dest: Cid = undefined;
    try io.randomSecure(&src);
    if (server_initial) |id| dest = id else try io.randomSecure(&dest);
    s.* = .{ .io = io, .cid = src, .initial = dest, .server = server, .origin = now_ns, .tls = try .init(io, psk, server) };
    errdefer s.tls.wipe();
    const advertised = Conn.Advertised{
        .max_idle_timeout_ms = 60000,
        .max_streams_bidirectional = if (server) server_bidi else 0,
        .max_streams_unidirectional = 0,
        .streams_opened_max = if (server) 0 else 2,
    };
    if (server) {
        try s.conn.initServer(.{ .initial_destination = try .init(&dest), .source = try .init(&src), .advertised = advertised });
    } else {
        s.conn.initInPlace(.{ .side = .client, .original_destination = try .init(&dest), .source = try .init(&src), .advertised = advertised });
        try s.tls.clientHello(io, &s.conn);
    }
    return s;
}

pub fn destroy(s: *Session, a: Allocator) void {
    std.crypto.secureZero(u8, std.mem.asBytes(s));
    a.destroy(s);
}

pub fn matches(s: *const Session, h: Header) bool {
    return std.mem.eql(u8, &h.dest, &s.cid) or (s.server and h.initial and std.mem.eql(u8, &h.dest, &s.initial));
}

pub fn ready(s: *const Session) bool {
    return s.tls.stage == .done and s.conn.handshakeConfirmed() and !s.conn.isClosed();
}

fn check(s: *Session) !void {
    while (s.conn.poll()) |event| switch (event) {
        .closed, .stream_reset, .stream_stopped, .overflowed => return error.ConnectionClosed,
        .stream_readable => |id| if (id != 0 and id != 4) return error.UnexpectedStream,
        else => {},
    };
    if (s.conn.isClosed() or s.conn.state == .draining or s.conn.state == .closing) return error.ConnectionClosed;
}

pub fn receive(s: *Session, data: []u8, now_ns: u64) !void {
    const now = now_ns -| s.origin;
    if (data.len == 0 or data.len > mtu) return error.InvalidDatagram;
    var rest = data;
    while (rest.len != 0) {
        // A client must install Handshake keys between coalesced Initial and
        // Handshake packets. The server checks the size of the full datagram.
        const n = if (s.server or s.tls.stage == .done) rest.len else (try quic.packet.parse(rest, @sizeOf(Cid))).octets;
        if (n == 0 or n > rest.len) return error.InvalidDatagram;
        try s.conn.receive(rest[0..n], now);
        try s.tls.advance(s.io, &s.conn);
        try s.check();
        rest = rest[n..];
    }
}

pub fn deadline(s: *const Session) ?u64 {
    const timeout = s.conn.timeout();
    if (!s.ready()) return s.origin + @min(timeout orelse handshake_ns, handshake_ns);
    return if (timeout) |time| s.origin + time else null;
}

pub fn tick(s: *Session, now_ns: u64) !void {
    const now = now_ns -| s.origin;
    if (!s.ready() and now >= handshake_ns) return error.HandshakeTimeout;
    if (s.conn.timeout()) |time| if (now >= time) s.conn.onTimeout(now);
    try s.check();
}

pub fn send(s: *Session, out: *[mtu]u8, now_ns: u64) !Str {
    const n = try s.conn.send(out, now_ns -| s.origin);
    return out[0..n];
}

pub const Lane = enum(u1) {
    command,
    bulk,

    fn id(lane: Lane) u64 {
        return if (lane == .command) 0 else 4;
    }
};

pub fn supportsBulk(s: *const Session) bool {
    return s.ready() and (s.server or s.conn.streams.peer_streams_bidi >= 2);
}

/// Highest contiguous byte offset acknowledged by the remote endpoint.
/// This is transport progress only. A command still needs its own receipt.
pub fn acknowledged(s: *const Session, lane: Lane) u64 {
    const stream = s.conn.streams.findConst(lane.id()) orelse return 0;
    return stream.acked_to;
}

pub fn writeOn(s: *Session, lane: Lane, data: Str) !usize {
    if (!s.ready()) return 0;
    return s.conn.write(lane.id(), data, false);
}

pub fn readableOn(s: *Session, lane: Lane) Str {
    if (!s.ready()) return "";
    return s.conn.readable(lane.id());
}

pub fn consumeOn(s: *Session, lane: Lane, len: usize) !void {
    try s.conn.consume(lane.id(), len);
    if (s.conn.readableFin(lane.id())) return error.ConnectionClosed;
}

pub fn write(s: *Session, data: Str) !usize {
    return s.writeOn(.command, data);
}
pub fn readable(s: *Session) Str {
    return s.readableOn(.command);
}
pub fn consume(s: *Session, len: usize) !void {
    try s.consumeOn(.command, len);
}

pub fn close(s: *Session) void {
    s.conn.closeApplication(0);
}

const t = std.testing;
fn pump(from: *Session, to: *Session, now: u64, lose: *bool) !void {
    var datagram: [mtu]u8 = undefined;
    for (0..64) |_| {
        const pkt = try from.send(&datagram, now);
        if (pkt.len == 0) break;
        if (lose.*) {
            lose.* = false;
            continue;
        }
        try t.expect(to.matches(try header(pkt)));
        try to.receive(datagram[0..pkt.len], now);
    }
}

test "QUIC handshake binds the pair and streams survive loss and flow control" {
    const key: Key = @splat(11);
    const client = try create(t.allocator, t.io, key, null, 0);
    defer client.destroy(t.allocator);
    const server = try create(t.allocator, t.io, key, client.initial, 0);
    defer server.destroy(t.allocator);
    const payload = try t.allocator.alloc(u8, 400000);
    defer t.allocator.free(payload);
    try t.io.randomSecure(payload);
    var lose = true;
    var written: usize = 0;
    var got: usize = 0;
    var reply = false;
    for (1..12000) |i| {
        const now = i * std.time.ns_per_ms;
        try client.tick(now);
        try server.tick(now);
        if (written < payload.len) {
            if (written == 0 and client.ready()) lose = true;
            written += try client.write(payload[written..]);
        }
        try pump(client, server, now, &lose);
        while (server.readable().len != 0) {
            const bytes = server.readable();
            try t.expectEqualSlices(u8, payload[got..][0..bytes.len], bytes);
            got += bytes.len;
            try server.consume(bytes.len);
        }
        if (got == payload.len and !reply) {
            try t.expectEqual(3, try server.write("ack"));
            reply = true;
        }
        try pump(server, client, now, &lose);
        if (client.readable().len > 0) {
            try t.expectEqualStrings("ack", client.readable());
            try t.expectEqual(payload.len, got);
            return;
        }
    }
    return error.NotDelivered;
}

test "QUIC refuses an unpaired identity before accepting application data" {
    const client = try create(t.allocator, t.io, @splat(1), null, 0);
    defer client.destroy(t.allocator);
    const server = try create(t.allocator, t.io, @splat(2), client.initial, 0);
    defer server.destroy(t.allocator);
    var lose = false;
    try t.expectError(error.InvalidBinder, pump(client, server, 100, &lose));
    try t.expect(!server.ready());
    try t.expectEqual(0, server.readable().len);
}

test "a lost history datagram does not block command receipts on the other stream" {
    const psk: Key = @splat(33);
    const client = try create(t.allocator, t.io, psk, null, 0);
    defer client.destroy(t.allocator);
    const server = try create(t.allocator, t.io, psk, client.initial, 0);
    defer server.destroy(t.allocator);
    var drop_packet = false;
    for (1..250) |i| {
        const now = i * std.time.ns_per_ms;
        try pump(client, server, now, &drop_packet);
        try pump(server, client, now, &drop_packet);
        if (client.ready() and server.ready()) break;
    }
    try t.expect(client.supportsBulk() and server.supportsBulk());
    const now = 250 * std.time.ns_per_ms;
    try t.expectEqual(4, try client.writeOn(.bulk, "sync"));
    try t.expectEqual(4, try client.write("send"));
    try pump(client, server, now, &drop_packet);
    try t.expectEqualStrings("sync", server.readableOn(.bulk));
    try t.expectEqualStrings("send", server.readable());
    try server.consumeOn(.bulk, 4);
    try server.consume(4);
    try t.expectEqual(7, try server.writeOn(.bulk, "history"));
    drop_packet = true;
    try pump(server, client, now, &drop_packet);
    try t.expect(!drop_packet);
    try t.expectEqual(8, try server.write("accepted"));
    try pump(server, client, now, &drop_packet);
    try t.expectEqual(0, client.readableOn(.bulk).len);
    try t.expectEqualStrings("accepted", client.readable());
    try client.consume(8);
    for (251..6000) |i| {
        const at = i * std.time.ns_per_ms;
        try client.tick(at);
        try server.tick(at);
        try pump(client, server, at, &drop_packet);
        try pump(server, client, at, &drop_packet);
        if (client.readableOn(.bulk).len == 7) break;
    }
    try t.expectEqualStrings("history", client.readableOn(.bulk));
}

test {
    _ = @import("weak_link_test.zig");
}

test "a single-stream server negotiates the original command channel" {
    const psk: Key = @splat(27);
    const client = try create(t.allocator, t.io, psk, null, 0);
    defer client.destroy(t.allocator);
    const server = try createWithLimit(t.allocator, t.io, psk, client.initial, 0, 1);
    defer server.destroy(t.allocator);
    var lose = false;
    for (1..200) |i| {
        const now = i * std.time.ns_per_ms;
        try pump(client, server, now, &lose);
        try pump(server, client, now, &lose);
        if (client.ready() and server.ready()) break;
    }
    try t.expect(client.ready() and !client.supportsBulk());
    try t.expectEqual(4, try client.write("sync"));
    try pump(client, server, 200 * std.time.ns_per_ms, &lose);
    try t.expectEqualStrings("sync", server.readable());
}
