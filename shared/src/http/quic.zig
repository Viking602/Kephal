//! QUIC v1 transport. The library owns packet protection, flow control,
//! ACKs, loss recovery and congestion control. We supply time, UDP and TLS.
const std = @import("std");
const h3 = @import("h3");
const Client = @import("../http_client.zig");
const Tls = Client.Tls;
const net = std.Io.net;
const Io = std.Io;
const quic = h3.quic;
const Transport = @This();
const windows = @import("builtin").os.tag == .windows;
const linux = @import("builtin").os.tag == .linux;
const Socket = if (windows) @import("udp_windows.zig") else net.Socket;
const cid_len = 8;
pub const burst = 16;
pub const short_rtt = 2 * std.time.ns_per_ms;
pub const raw_outbound = stream_slots + 3 - incoming_bidi;
const incoming_bidi = 8;
pub const Direction = enum { bidirectional, unidirectional };
pub const Profile = union(enum) {
    http3,
    streams: struct { alpn: []const u8, handshake_ms: u32 },
};
pub const max_streams = 32;
// Allow the last handful of packets from the previous flight to await
// acknowledgement without delaying a new full batch.
pub const stream_slots = max_streams + 8;
const max_uni = 8;
pub const Connection = quic.Connection(.{
    .crypto_octets = 32 << 10,
    .streams_max = stream_slots + max_uni + 3,
    .stream_receive_octets = 80 << 10,
    // Leave room for HTTP/3 HEADERS, QPACK and DATA framing. An upload
    // that fills the body buffer should not wait for an ACK to send FIN.
    .stream_send_octets = (64 << 10) + 2048,
    // Leave ACKs room to advance between full flights of tiny streams.
    // One datagram for the entire flight can stall the next flight on the
    // peer's delayed ACK timer while all send slots are occupied.
    .streams_per_packet = if (linux) 16 else 8,
    // Leave capacity for live streams when siblings withhold credit.
    .connection_receive_octets = 8 << 20,
    .ack_ranges_max = 64,
    .sent_max = 256,
});

io: Io,
peer: net.IpAddress,
socket: Socket,
origin: Io.Timestamp,
handshake_timeout: u64,
ack_due: ?u64 = null,
resume_send: ?u64 = null,
write_until: ?Io.Timestamp = null,
last_input: ?u64 = null,
conn: *Connection,
params: []const u8 = &.{},
outgoing: [Connection.datagram_octets * burst]u8 = undefined,
incoming: [64 << 10]u8 = undefined,
pending: []u8 = &.{},
offload: if (linux) @import("udp_linux.zig") else void = if (linux) .{} else {},

const minimum_payload = quic.connection.initial_datagram_min;

fn payloadLimit(mtu: ?u32, v6: bool) u32 {
    const overhead: u32 = if (v6) 48 else 28; // IP and UDP
    const available = (mtu orelse return minimum_payload) -| overhead;
    // Leave room for options and avoid filling every packet right to the
    // peer's receive limit when the path supports Ethernet-sized packets.
    return std.math.clamp(available, minimum_payload, Connection.datagram_octets - 32);
}

fn pathMtu(self: *Transport) ?u32 {
    const socket = self.socket;
    const peer = &self.peer;
    if (windows) return socket.mtu;
    if (linux) return self.offload.pathMtu(socket, peer);
    if (@import("builtin").os.tag == .macos) {
        const v6 = peer.* == .ip6;
        const level: i32 = if (v6) std.posix.IPPROTO.IPV6 else std.posix.IPPROTO.IP;
        const one: u32 = 1;
        // Darwin IPV6_DONTFRAG and IP_DONTFRAG.
        std.posix.setsockopt(socket.handle, level, if (v6) 62 else 28, std.mem.asBytes(&one)) catch {};
    }
    return null;
}

test "QUIC path and peer send bounds do not reduce the receive capacity" {
    const t = std.testing;
    try t.expectEqual(1200, payloadLimit(null, true));
    try t.expectEqual(1200, payloadLimit(0, false));
    try t.expectEqual(1232, payloadLimit(1280, true));
    try t.expectEqual(1252, payloadLimit(1280, false));
    try t.expectEqual(1420, payloadLimit(65535, false));
    const conn = try t.allocator.create(Connection);
    defer t.allocator.destroy(conn);
    conn.path_payload_limit = payloadLimit(1500, true);
    conn.peer_max_udp_payload_size = 1350;
    try t.expectEqual(1350, conn.datagramLimit());
    conn.path_payload_limit = minimum_payload;
    try t.expectEqual(1200, conn.datagramLimit());
    try t.expectEqual(1350, conn.peer_max_udp_payload_size);
    try t.expectEqual(1452, Connection.datagram_octets);
}

// HTTP/3 reserves three local control streams. A raw QUIC owner can
// divide its remaining slots between both directions. Keep the space
// promised to peer-initiated streams available in either case.
fn full(self: *Transport, comptime kind: std.meta.Tag(Profile)) bool {
    const live = &self.conn.streams.live;
    return switch (kind) {
        .http3 => live[0] >= stream_slots,
        .streams => live[0] + live[2] >= raw_outbound,
    };
}

/// Return the next legal ID without consuming it. Only conn.write opens
/// the stream, after checking the peer's MAX_STREAMS credit.
pub fn nextStream(self: *Transport, comptime kind: std.meta.Tag(Profile), direction: Direction) !?u64 {
    if (self.full(kind)) {
        self.conn.streams.reclaimLocal();
        if (self.full(kind)) return null;
    }
    const low: u64 = if (direction == .unidirectional) 2 else 0;
    const ordinal = self.conn.streams.issued[low];
    if (ordinal >= 1 << 60) return error.StreamIdExhausted;
    return (ordinal << 2) | low;
}

pub fn connect(self: *Transport, client: *Client, route: Client.Route, profile: Profile) !void {
    const io = client.io;
    const peer = route.address orelse try Client.socks5.resolve(io, route.host, route.port);
    const local: net.IpAddress = switch (peer) {
        .ip4 => .{ .ip4 = .unspecified(0) },
        .ip6 => .{ .ip6 = .unspecified(0) },
    };
    const now = Io.Clock.real.now(io);
    try client.ensureCa(now);
    const socket = if (windows) try Socket.open(peer) else try local.bind(io, .{ .mode = .dgram, .protocol = .udp });
    errdefer socket.close(io);
    if (!windows) {
        const capacity: c_int = 1 << 20;
        const posix = std.posix;
        posix.setsockopt(socket.handle, posix.SOL.SOCKET, posix.SO.RCVBUF, std.mem.asBytes(&capacity)) catch {};
        posix.setsockopt(socket.handle, posix.SOL.SOCKET, posix.SO.SNDBUF, std.mem.asBytes(&capacity)) catch {};
    }
    const conn = try client.allocator.create(Connection);
    errdefer client.allocator.destroy(conn);
    self.* = .{
        .io = io,
        .peer = peer,
        .socket = socket,
        .conn = conn,
        .origin = .now(io, .awake),
        .handshake_timeout = switch (profile) {
            .http3 => 15 * std.time.ns_per_s,
            .streams => |opts| @as(u64, opts.handshake_ms) * std.time.ns_per_ms,
        },
    };
    var random: [2 * cid_len + Tls.Options.entropy_len]u8 = undefined;
    try io.randomSecure(&random);
    defer std.crypto.secureZero(u8, &random);
    conn.initInPlace(.{
        .side = .client,
        .original_destination = try quic.ConnectionId.init(random[0..cid_len]),
        .source = try quic.ConnectionId.init(random[cid_len .. 2 * cid_len]),
        .advertised = .{
            // HTTP/3 reserves every bidirectional stream for the client.
            // Give concurrent response headers a turn before a single body
            // fills the path. Http3.drive grants full windows immediately on
            // longer paths, tunnels and single requests.
            .initial_max_stream_data_bidi_local = if (linux and profile == .http3)
                (8 << 10) + 512
            else
                Connection.stream_receive_octets,
            .max_streams_bidirectional = if (profile == .http3) 0 else incoming_bidi,
            .max_streams_unidirectional = max_uni,
            .streams_opened_max = if (profile == .http3) stream_slots + 3 else raw_outbound,
            .max_idle_timeout_ms = @max(30_000, client.options.idle_ms),
        },
    });
    errdefer eraseKeys(conn);
    conn.path_payload_limit = payloadLimit(self.pathMtu(), peer == .ip6);
    var params: [512]u8 = undefined;
    self.params = try conn.localTransportParameters(&params);
    defer self.params = &.{};
    Tls.initQuic(self, .{
        .quic_alpn = if (profile == .http3) "h3" else profile.streams.alpn,
        .host = .{ .explicit = route.host.bytes },
        .ca = .{ .bundle = .{ .gpa = client.allocator, .io = io, .lock = &client.ca_lock, .bundle = &client.ca_bundle } },
        .realtime_now = now,
        .entropy = random[2 * cid_len ..],
        .read_buffer = &.{},
        .write_buffer = &.{},
    }) catch |err| {
        // QUIC carries fatal TLS alerts in a transport CONNECTION_CLOSE.
        // Release the peer's partial handshake instead of leaving it to PTO.
        const alert: std.crypto.tls.Alert.Description = switch (@as(anyerror, err)) {
            error.TlsCertificateNotVerified, error.CertificateIssuerNotFound => .unknown_ca,
            error.CertificateHostMismatch, error.CertificateSignatureInvalid => .bad_certificate,
            error.CertificateExpired => .certificate_expired,
            else => .handshake_failure,
        };
        conn.close(.fromAlert(@backingInt(alert)));
        self.flush() catch {};
        return err;
    };
    // A datagram may also contain a 1-RTT packet after the final Handshake.
    if (self.pending.len != 0) try conn.receive(self.pending, self.time());
    self.pending = &.{};
    if (linux) self.offload.enable(socket);
}

pub fn close(self: *Transport, client: *Client) void {
    self.closeWithCode(client, @backingInt(quic.error_code.Application.no_error));
}

pub fn closeWithCode(self: *Transport, client: *Client, code: u62) void {
    if (!self.conn.isClosed() and self.conn.state != .draining and self.conn.state != .closing) {
        self.conn.closeApplication(code);
        self.flush() catch {};
    }
    self.socket.close(client.io);
    eraseKeys(self.conn);
    client.allocator.destroy(self.conn);
}

fn eraseKeys(conn: *Connection) void {
    std.crypto.secureZero(u8, std.mem.asBytes(&conn.send_keys));
    std.crypto.secureZero(u8, std.mem.asBytes(&conn.receive_keys));
    std.crypto.secureZero(u8, std.mem.asBytes(&conn.one_rtt));
}

pub fn time(self: *const Transport) u64 {
    return @intCast(self.origin.durationTo(Io.Timestamp.now(self.io, .awake)).nanoseconds);
}

const Recovery = @FieldType(Connection, "recovery");

// In a long download the peer need not send an ACK in response to our
// ACK-only packets (RFC 9000 §13.2.1). The pinned codec records them in
// the same fixed table that admits new STREAM data. If that table fills
// with acknowledgments alone, there is no outstanding probe to free it.
// Only forget records with no congestion, RTT or retransmission work.
// Preserve packet numbers, ACK ranges, timers and the congestion window.
fn retireAcks(recovery: *Recovery) void {
    if (recovery.bytes_in_flight != 0) return;
    const space = &recovery.spaces[@backingInt(quic.packet_number.Space.application)];
    if (space.count < 16) return;
    for (recovery.recorded(.application)) |*record| {
        if (record.ack_eliciting or record.in_flight) return;
    }
    space.count = 0;
}

test "ACK-only downloads leave room for the next request without dropping data" {
    const t = std.testing;
    const recovery = try t.allocator.create(Recovery);
    defer t.allocator.destroy(recovery);
    recovery.* = .{};
    var packet: Recovery.Sent = .{
        .number = 0,
        .time_sent = 1,
        .octets = 46,
        .ack_eliciting = false,
        .in_flight = false,
        .context = .{ .level = .one_rtt },
    };
    // Use the actual admission limit, including the slots reserved for PTO.
    while (recovery.hasRoom(.application, false)) : (packet.number += 1)
        try recovery.onPacketSent(.application, packet);
    const window = recovery.congestion_window;
    retireAcks(recovery);
    try t.expect(recovery.hasRoom(.application, false));
    try t.expectEqual(window, recovery.congestion_window);
    packet.ack_eliciting = true;
    packet.in_flight = true;
    try recovery.onPacketSent(.application, packet);
    packet.ack_eliciting = false;
    packet.in_flight = false;
    for (0..24) |_| {
        packet.number += 1;
        try recovery.onPacketSent(.application, packet);
    }
    retireAcks(recovery);
    try t.expectEqual(25, recovery.recorded(.application).len);
    try t.expectEqual(packet.octets, recovery.bytes_in_flight);
}

const app_space = @backingInt(quic.packet_number.Space.application);

pub fn nextTimeout(self: *Transport) ?u64 {
    var timer = self.conn.timeout();
    if (self.ack_due) |ack| timer = @min(ack, timer orelse ack);
    if (self.resume_send) |at| timer = @min(at, timer orelse at);
    return timer;
}

pub fn onTimeout(self: *Transport, now: u64) void {
    if (self.conn.timeout()) |timer| if (timer <= now) {
        self.conn.onTimeout(now);
        // Some paths drop large datagrams without ICMP feedback. Probe
        // timeouts back off even if the OS still reports the original MTU.
        if (self.conn.recovery.pto_count >= 2) self.conn.path_payload_limit = minimum_payload;
    };
    self.ack_due = null;
}

/// Process ready datagrams together. HTTP/3 consumes stream data after
/// each packet. A direct QUIC owner collects ready events on return.
pub fn processBurst(self: *Transport, first: []u8, comptime on_events: anytype, args: anytype) !void {
    var data = first;
    const conn = self.conn;
    const ranges = &conn.spaces[app_space].received;
    // RFC 9000 §13.2.2 allows processing already available packets
    // together. Bound each burst to avoid starving writers and timers.
    const pending = self.ack_due != null;
    var received: usize = 0;
    var now = self.time();
    while (true) {
        const last = ranges.largest();
        try conn.receive(data, now);
        if (linux or windows) self.last_input = now;
        if (@TypeOf(on_events) == @TypeOf(null)) self.consumeTickets() else try @call(.auto, on_events, args);
        received += 1;
        // Send promptly on gaps, reordering, and during the handshake.
        if (!conn.handshakeConfirmed() or last == null or ranges.largest() != last.? + 1) {
            self.ack_due = null;
            break;
        }
        self.ack_due = if (received == 1 and !pending and ranges.ack_eliciting_pending)
            now + 2 * std.time.ns_per_ms
        else
            null;
        // A raw QUIC caller drains events between steps. Leave headroom
        // for a large delivery report in the next packet.
        if (received >= 128 or conn.events_count >= 16 or conn.isClosed()) break;
        // Datagrams split out of one Linux GRO receive share their
        // arrival time. Parsing earlier segments must not inflate RTT.
        const same_read = linux and self.offload.pending.len != 0;
        data = try self.nextPacket() orelse break;
        if (data.len == 0) break;
        if (!same_read) now = self.time();
    }
}

// wantsSend() includes the ACK itself. Only mask that one bit during this
// read-only query under the session mutex. QUIC still writes and commits
// every ACK, including the elapsed delay and packet ranges.
fn hasOtherOutput(self: *Transport) bool {
    const conn = self.conn;
    const flag = &conn.spaces[app_space].received.ack_eliciting_pending;
    if (!flag.*) return true;
    flag.* = false;
    defer flag.* = true;
    return conn.wantsSend();
}

/// Piggyback the first in-order 1-RTT ACK. Never hold back a request,
/// retransmission, flow-control update, reset or probe to wait for an ACK.
pub fn flushPending(self: *Transport, comptime kind: std.meta.Tag(Profile)) !void {
    if (self.ack_due == null or self.hasOtherOutput()) try self.emit(linux and kind == .http3);
}

fn sendBurst(self: *Transport, data: []u8, messages: []net.OutgoingMessage) !void {
    if (linux) {
        if (self.write_until) |end| {
            if (Io.Clock.awake.now(self.io).compare(.gte, end)) return error.Timeout;
        }
        // The connected send and UDP_SEGMENT both commit all or nothing.
        // When the socket is full, let Io handle waiting and cancellation.
        if (try self.offload.send(self.io, self.socket, &self.peer, data, messages)) return;
    }
    if (linux) if (self.write_until) |end| {
        const timeout: Io.Timeout = .{ .deadline = .{ .clock = .awake, .raw = end } };
        if (messages.len == 1) return self.socket.sendTimeout(self.io, &self.peer, data, timeout);
        var sent: usize = 0;
        while (sent < messages.len) {
            const err, const n = self.socket.sendManyTimeout(self.io, messages[sent..], .{}, timeout);
            if (err) |e| return e;
            sent += n;
        }
        return;
    };
    if (messages.len == 1) {
        try self.socket.send(self.io, &self.peer, data);
    } else if (windows) {
        try self.socket.sendBurst(self.io, &self.peer, data, messages);
    } else {
        try self.socket.sendMany(self.io, messages, .{});
    }
}

// On a short RTT, a busy sender can overrun a peer's UDP queue before
// processing any of the ACKs already waiting on the receive socket. Yield
// between GSO bursts. A packet wakes drive() immediately and the session
// timer bounds the pause even if the peer sends nothing. This never changes
// the congestion window, PTO, ACK policy or the explicit raw QUIC flush.
fn yieldAfterBurst(in_flight: u64, srtt: u64, probes: u32, bytes: usize) bool {
    return in_flight >= 208 << 10 and srtt <= short_rtt and probes == 0 and bytes > minimum_payload;
}

pub fn flush(self: *Transport) !void {
    try self.emit(false);
}

fn emit(self: *Transport, comptime paced: bool) !void {
    self.resume_send = null;
    self.ack_due = null;
    retireAcks(&self.conn.recovery);
    const now = self.time();
    var messages: [burst]net.OutgoingMessage = undefined;
    var cursor: Connection.SendCursor = .{};
    while (true) {
        var used: usize = 0;
        var count: usize = 0;
        var drained = false;
        while (count < messages.len) {
            const dst = self.outgoing[used..][0..Connection.datagram_octets];
            const n = try self.conn.sendNext(dst, now, &cursor);
            if (n == 0) {
                drained = true;
                break;
            }
            messages[count] = .{ .address = &self.peer, .data_ptr = dst.ptr, .data_len = n };
            used += n;
            count += 1;
            // Only the final segment may be short in UDP_SEGMENT. End a
            // train of full datagrams at that point and start a fresh one
            // for the next stream, instead of losing offload for both.
            if (linux and messages[0].data_len >= minimum_payload and n < messages[0].data_len) break;
        }
        if (count == 0) return;
        self.sendBurst(self.outgoing[0..used], messages[0..count]) catch |err| {
            // A send deadline belongs to the caller, not its siblings.
            // Sent history already owns every frame in this burst. Let
            // normal loss recovery requeue anything the socket missed.
            if (linux and err == error.Timeout and self.write_until != null) return;
            if (err != error.MessageOversize or self.conn.datagramLimit() <= minimum_payload) return err;
            // Recovery already tracks the packet numbers, including any
            // prefix sent successfully. Reframe lost ranges with new packet
            // numbers on the next loss or probe timer.
            self.conn.path_payload_limit = minimum_payload;
            return;
        };
        if (drained) return;
        if (paced) {
            const r = &self.conn.recovery;
            if (yieldAfterBurst(r.bytes_in_flight, r.smoothed_rtt, r.pto_count, used) and
                r.has_rtt_sample and self.conn.handshakeConfirmed() and self.conn.wantsSend())
            {
                self.resume_send = now + std.time.ns_per_ms;
                return;
            }
        }
    }
}

test "an upload yields only after a large flight on a short path" {
    const expect = std.testing.expect;
    const ms = std.time.ns_per_ms;
    try expect(yieldAfterBurst(208 << 10, ms, 0, 16 << 10));
    try expect(!yieldAfterBurst((208 << 10) - 1, ms, 0, 16 << 10));
    try expect(!yieldAfterBurst(64 << 10, ms, 0, 16 << 10));
    try expect(!yieldAfterBurst(256 << 10, 3 * ms, 0, 16 << 10));
    try expect(!yieldAfterBurst(256 << 10, ms, 1, 16 << 10));
    try expect(!yieldAfterBurst(256 << 10, ms, 0, 128));
}

pub fn nextPacket(self: *Transport) !?[]u8 {
    if (windows) return self.socket.tryReceive(&self.incoming);
    if (linux and self.offload.receive_enabled) return self.offload.receive(self.io, self.socket, &self.peer, &self.incoming, null);
    // The first datagram uses cancellable std.Io. Drain only packets
    // already queued on that socket while the session lock is held.
    var address: Io.Threaded.PosixAddress = undefined;
    var len: std.c.socklen_t = @sizeOf(Io.Threaded.PosixAddress);
    const n = std.c.recvfrom(self.socket.handle, &self.incoming, self.incoming.len, std.posix.MSG.DONTWAIT, &address.any, &len);
    if (n <= 0) return null;
    const from = Io.Threaded.addressFromPosix(&address);
    return if (from.eql(&self.peer)) self.incoming[0..@intCast(n)] else null;
}

/// Called only during an active burst. A missing packet always
/// returns control to the normal cancelable wait by the caller's deadline.
pub fn pollBurst(self: *Transport, deadline: Io.Timestamp) !?[]u8 {
    try self.io.checkCancel();
    for (0..512) |_| {
        if (try self.nextPacket()) |packet| return packet;
        if (Io.Timestamp.now(self.io, .awake).nanoseconds >= deadline.nanoseconds) break;
        for (0..16) |_| std.atomic.spinLoopHint();
    }
    return null;
}

/// Wait for one burst on the request task. A longer wait is handed
/// back to the session reader. The regular timer still runs independently.
pub fn receiveBriefly(self: *Transport, deadline: Io.Timestamp) !?[]u8 {
    const timeout: Io.Timeout = .{ .deadline = .{ .clock = .awake, .raw = deadline } };
    return self.offload.receive(self.io, self.socket, &self.peer, &self.incoming, timeout) catch |err| switch (err) {
        error.Timeout, error.ConcurrencyUnavailable => null,
        else => return err,
    };
}

pub fn receive(self: *Transport) ![]u8 {
    if (windows) return self.socket.receive(self.io, &self.incoming, null);
    if (linux and self.offload.receive_enabled) {
        while (true) {
            if (try self.offload.receive(self.io, self.socket, &self.peer, &self.incoming, .none)) |bytes| return bytes;
        }
    }
    while (true) {
        const message = try self.socket.receive(self.io, &self.incoming);
        if (message.from.eql(&self.peer) and !message.flags.trunc and message.data.len != 0) return message.data;
    }
}

pub fn receiveUntil(self: *Transport, ns: u64) ![]u8 {
    if (windows) return self.socket.receive(self.io, &self.incoming, ns);
    const timeout: Io.Timeout = .{ .duration = .{ .raw = .{ .nanoseconds = ns }, .clock = .awake } };
    if (linux and self.offload.receive_enabled)
        return try self.offload.receive(self.io, self.socket, &self.peer, &self.incoming, timeout) orelse &.{};
    const msg = try self.socket.receiveTimeout(self.io, &self.incoming, timeout);
    return if (msg.from.eql(&self.peer) and !msg.flags.trunc) msg.data else &.{};
}

// No early-data cache. Release post-handshake CRYPTO so session tickets
// cannot take up reassembly space indefinitely.
pub fn consumeTickets(self: *Transport) void {
    const tickets = self.conn.cryptoOut(.one_rtt);
    if (tickets.len != 0) self.conn.cryptoConsumed(.one_rtt, tickets.len);
}

pub fn parameters(self: *Transport) []const u8 {
    return self.params;
}

pub fn peerParameters(self: *Transport, bytes: []const u8) !void {
    try self.conn.transportParametersIn(bytes);
}

pub fn hello(self: *Transport, parts: []const []const u8) !void {
    for (parts) |bytes| try self.conn.cryptoIn(.initial, bytes);
}

pub fn finished(self: *Transport, bytes: []const u8) !void {
    try self.conn.cryptoIn(.handshake, bytes);
}

pub fn keys(self: *Transport, stage: enum { handshake, application }, cipher: std.crypto.tls.CipherSuite, tx: []const u8, rx: []const u8) !void {
    const suite: quic.crypto.Suite = switch (cipher) {
        .AES_128_GCM_SHA256 => .aes_128_gcm_sha256,
        .AES_256_GCM_SHA384 => .aes_256_gcm_sha384,
        .CHACHA20_POLY1305_SHA256 => .chacha20_poly1305_sha256,
        else => return error.TlsIllegalParameter,
    };
    const level: quic.crypto.Level = if (stage == .handshake) .handshake else .one_rtt;
    const send_secret = try quic.crypto.Secret.init(tx);
    const receive_secret = try quic.crypto.Secret.init(rx);
    try self.conn.installSecret(level, .send, &send_secret, suite);
    try self.conn.installSecret(level, .receive, &receive_secret, suite);
}

/// Deliver a complete authenticated TLS handshake message. Process coalesced
/// packets one at a time so the TLS handshake can install the next level's
/// keys before the next packet in the very same datagram is opened.
pub fn readMessage(self: *Transport, initial: bool, buf: []u8) ![]u8 {
    const level: quic.crypto.Level = if (initial) .initial else .handshake;
    while (true) {
        const bytes = self.conn.cryptoOut(level);
        if (bytes.len >= 4) {
            const len = 4 + @as(usize, std.mem.readInt(u24, bytes[1..4], .big));
            if (len > buf.len) return error.TlsRecordOverflow;
            if (bytes.len >= len) {
                @memcpy(buf[0..len], bytes[0..len]);
                self.conn.cryptoConsumed(level, len);
                return buf[0..len];
            }
        }
        const now = self.time();
        if (now >= self.handshake_timeout) return error.Timeout;
        if (self.conn.isClosed() or self.conn.state == .draining) return error.QuicHandshakeFailed;
        if (self.pending.len != 0) {
            const packet = quic.packet.parse(self.pending, cid_len) catch {
                self.pending = &.{};
                continue;
            };
            const data = self.pending[0..packet.octets];
            self.pending = self.pending[packet.octets..];
            try self.conn.receive(data, now);
            continue;
        }
        try self.flush();
        const at = @min(self.handshake_timeout, self.conn.timeout() orelse self.handshake_timeout);
        if (at <= now) {
            self.onTimeout(now);
            continue;
        }
        self.pending = self.receiveUntil(at - now) catch |err| switch (err) {
            error.Timeout => {
                self.onTimeout(self.time());
                continue;
            },
            else => return err,
        };
    }
}
